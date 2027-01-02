import ComposableArchitecture
import Foundation
import Testing

@testable import graphcode

/// An update that needs a newer macOS than this Mac has must leave the running app alone:
/// the swap deletes it, and the new one would not open.
@Suite
struct UpdateSystemTests {
  private func release(_ tag: String, notes: String? = nil) throws -> UpdateRelease {
    UpdateRelease(
      tagName: tag, htmlURL: try #require(URL(string: "https://example.com/\(tag)")),
      assets: [
        .init(
          name: "graphcode-macos-arm64.dmg",
          browserDownloadURL: try #require(URL(string: "https://example.com/\(tag).dmg")))
      ], body: notes)
  }

  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("update-system-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func app(_ version: String, needs: String?, in folder: URL) throws -> URL {
    let app = folder.appendingPathComponent("graphcode.app")
    let contents = app.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    var info = ["CFBundleShortVersionString": version]
    info["LSMinimumSystemVersion"] = needs
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: contents.appendingPathComponent("Info.plist"))
    return app
  }

  private func installed(in folder: URL) -> String? {
    NSDictionary(
      contentsOf: folder.appendingPathComponent("graphcode.app/Contents/Info.plist"))?[
        "CFBundleShortVersionString"] as? String
  }

  @Test(arguments: [
    ("26.0", "15.7.1", false), ("26.0", "26.0.0", true), ("15.0", "15.0.0", true),
    ("15.0", "26.7.3", true), ("26.4", "26.3.9", false), ("26", "26.0.0", true),
    ("26.0", "27.3.1", true), ("unreadable", "15.7.1", true),
  ])
  func theMinimumIsComparedAsNumbers(minimum: String, system: String, runs: Bool) {
    #expect(SystemRequirement.isMet(minimum, by: system) == runs)
  }

  @Test
  func anAppThatWouldNotOpenDoesNotReplaceTheInstalledOne() async throws {
    let (applications, image) = (try folder(), try folder())
    defer { for url in [applications, image] { try? FileManager.default.removeItem(at: url) } }
    _ = try app("0.1.95", needs: "15.0", in: applications)
    let new = try app("0.2.0", needs: "26.0", in: image)

    await #expect(throws: UpdateInstallFailure.self) {
      try await UpdateInstallClient.swap(new, into: applications, system: "15.7.1")
    }
    #expect(installed(in: applications) == "0.1.95")
    #expect(try FileManager.default.contentsOfDirectory(atPath: applications.path).count == 1)
  }

  @Test(arguments: ["15.0", nil])
  func anAppThatOpensHereReplacesTheInstalledOne(needs: String?) async throws {
    let (applications, image) = (try folder(), try folder())
    defer { for url in [applications, image] { try? FileManager.default.removeItem(at: url) } }
    _ = try app("0.1.95", needs: "15.0", in: applications)
    let new = try app("0.2.0", needs: needs, in: image)

    try await UpdateInstallClient.swap(new, into: applications, system: "15.7.1")
    #expect(installed(in: applications) == "0.2.0")
  }

  @Test(arguments: [
    ("- A fix\n\nRequires macOS 26 or later", "26"), ("**Requires macOS 26.1 or later.**", "26.1"),
    ("requires macos 26", "26"), ("- The glass bar requires macOS 26 or later", nil),
    ("Requires macOS 26 or later for the glass bar", nil), ("A fix", nil),
  ])
  func onlyALineOfItsOwnNamesTheMinimum(notes: String, minimum: String?) throws {
    #expect(try release("v0.2.0", notes: notes).minimumSystem == minimum)
  }

  @MainActor
  private func store(
    _ state: AppFeature.State = AppFeature.State(), current: String = "0.1.95",
    releases: [UpdateRelease]
  ) -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.updateClient.systemVersion = { "15.7.1" }
      $0.updateClient.currentVersion = { current }
      $0.updateClient.latestRelease = { try #require(releases.first) }
      $0.updateClient.allReleases = { releases }
    }
    store.exhaustivity = .off
    return store
  }

  @Test
  @MainActor
  func theCheckSaysWhatIsNeededAndOffersNothing() async throws {
    let store = store(releases: [
      try release("v0.2.0", notes: "Requires macOS 26 or later")
    ])
    await store.send(.checkForUpdatesTapped)
    await store.receive(\.updateCheckCompleted)
    #expect(store.state.availableUpdate == nil)
    #expect(store.state.offeredUpdate == nil)
    #expect(store.state.updateNotice?.title == "GraphCode 0.2.0 needs macOS 26")
    #expect(
      store.state.updateNotice?.message
        == "This Mac has macOS 15.7.1. GraphCode 0.1.95 stays installed.")
  }

  @Test
  @MainActor
  func theCheckAtLaunchRaisesNoBanner() async throws {
    let store = store(releases: [
      try release("v0.2.0", notes: "Requires macOS 26 or later")
    ])
    await store.send(.checkForUpdatesInBackground)
    await store.receive(\.updateFoundInBackground)
    #expect(store.state.offeredUpdate == nil)
    #expect(store.state.updateNotice == nil)
  }

  @Test
  @MainActor
  func ofSeveralBetasTheNewestThatOpensHereIsOffered() async throws {
    let store = store(
      current: "0.1.96-beta1",
      releases: [
        try release("0.1.96-beta3", notes: "Requires macOS 26 or later"),
        try release("0.1.96-beta2"),
      ])
    await store.send(.checkForUpdatesTapped)
    await store.receive(\.updateCheckCompleted)
    #expect(store.state.availableUpdate?.version == "0.1.96-beta2")
  }

  @Test
  @MainActor
  func aReleaseCutAfterTheOfferIsNotTakenWhenItWouldNotOpen() async throws {
    let offered = try release("v0.1.96")
    var state = AppFeature.State()
    state.offeredUpdate = AppUpdate.available(current: "0.1.95", release: offered)
    let store = store(
      state, releases: [try release("v0.2.0", notes: "Requires macOS 26 or later")])
    store.dependencies.updateInstallClient.install = { dmg, _ in
      #expect(dmg == offered.dmgDownloadURL)
    }
    await store.send(.updateInstallConfirmed)
    await store.receive(\.updateInstallFinished)
    #expect(store.state.offeredUpdate?.version == "0.1.96")
  }

  @Test
  @MainActor
  func aDownloadedAppThatWouldNotOpenIsExplainedWithoutTheBrowserDownload() async throws {
    let offered = try release("v0.2.0")
    var state = AppFeature.State()
    state.offeredUpdate = AppUpdate.available(current: "0.1.95", release: offered)
    let store = store(state, releases: [offered])
    store.dependencies.updateInstallClient.install = { _, _ in
      throw UpdateInstallFailure.systemTooOld(needs: "26.0", has: "15.7.1")
    }
    await store.send(.updateInstallConfirmed)
    await store.receive(\.updateInstallFinished)
    #expect(store.state.updateInstallFailure == nil)
    #expect(!store.state.isUpdateReadyToRelaunch)
    #expect(store.state.offeredUpdate == nil)
    #expect(store.state.updateNotice?.title == "GraphCode 0.2.0 needs macOS 26.0")
  }
}

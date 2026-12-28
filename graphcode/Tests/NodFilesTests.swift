import AppKit
import ComposableArchitecture
import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// A small project on disk, for answers that name its files and show its pictures.
struct NodSampleProject {
  let root: URL
  let index: NodFileIndex

  static let paths = [
    "README.md", "NodRuntime/PROTOCOL.md", "NodRuntime/README.md", "Sources/App/Commands.swift",
    "Sources/Nod/Pane.swift", "Sources/Nod/Style.swift", "docs/before.png", "docs/after.png",
    "docs/tall.png", "docs/small.png",
  ]

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("nod-files-\(UUID().uuidString.prefix(6))/graphcode")
    for path in Self.paths {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Self.content(path).write(to: url)
    }
    index = NodFileIndex(directory: root.path, paths: Self.paths)
  }

  var facts: NodFileFacts { NodFileFacts(directory: root.path, index: index) }

  func remove() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

  static let document = """
    # Nod protocol, version 1

    Source of truth: `Style.swift`. Change both together.

    Each event and command is one JSON object on one line. Unknown fields are ignored.

    ## Launch

    graphcode starts `graphcode-nod` inside the loop's session:

    ```text
    graphcode-nod --node <uuid> [--cwd <dir>]
    ```

    - `NOD_STATE` is always set.
    - `--resume` is the conversation of an earlier session.

    ## Files

    | File | Writer | Reader |
    |---|---|---|
    | `events.jsonl` | runtime | app, daemon |
    """

  private static func content(_ path: String) -> Data {
    switch path {
    case "NodRuntime/PROTOCOL.md": return Data(document.utf8)
    case "docs/before.png": return picture(1600, 1000, .systemIndigo)
    case "docs/after.png": return picture(1600, 1000, .systemTeal)
    case "docs/tall.png": return picture(800, 3200, .systemPurple)
    case "docs/small.png": return picture(256, 128, .systemOrange)
    default:
      return Data((1...40).map { "let line\($0) = \"\(path)\"" }.joined(separator: "\n").utf8)
    }
  }

  private static func picture(_ width: Int, _ height: Int, _ colour: NSColor) -> Data {
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)
    else { return Data() }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    colour.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSColor.white.withAlphaComponent(0.5).setFill()
    for step in stride(from: 40, to: height, by: 120) {
      NSRect(x: 40, y: step, width: width / 2, height: 30).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:]) ?? Data()
  }

  func log() -> NodLog {
    var log = NodLog(startingAt: Date().addingTimeInterval(-120))
    log.session()
    log.user("Read `PROTOCOL.md` and make the column wider.", id: "u1")
    log.turn(1)
    log.tool("r1", turn: 1, tool: "Read", title: "Read NodRuntime/PROTOCOL.md", summary: "20 lines")
    log.tool("r2", turn: 1, tool: "Read", title: "Read README.md", summary: "40 lines")
    log.hunk(
      "h1", turn: 1, file: "Sources/Nod/Style.swift", header: "@@ -1,2 +1,3 @@",
      diff: "-let a = 1\n+let a = 2\n+let b = 3", added: 2, removed: 1, auto: true)
    log.hunk(
      "h2", turn: 1, file: "Sources/App/Commands.swift", header: "@@ -3,0 +4,3 @@",
      diff: "+a\n+b\n+c", added: 3, removed: 0, auto: true)
    log.hunk(
      "h3", turn: 1, file: "NodRuntime/PROTOCOL.md", header: "@@ -0,0 +1,20 @@",
      diff: "+# Nod protocol", added: 20, removed: 0, auto: true)
    log.say(Self.answer, turn: 1, id: "m1")
    log.endTurn(1, files: 3, added: 25, removed: 1)
    return log
  }

  static let answer = """
    The width is set in `Sources/Nod/Style.swift:12`, and `Pane.swift` reads it. `Sources/Nod` \
    holds both. `Gone.swift:4` is not there any more, `~/.zshrc` was not touched, and \
    `PROTOCOL.md#Launch` says how it starts.

    See https://graphcode.app/shortcuts, [the pull request](https://github.com/scgopi/GraphCode/pull/1167), \
    [graphcode.app](https://example.com/login), [write to us](mailto:hello@example.com) and \
    [a bad one](javascript:alert(1)).

    | Screen | Picture |
    |---|---|
    | Small | ![Small](docs/small.png) |

    ![The pane at 940 points](docs/before.png)

    ![Before: 680 px](docs/before.png)
    ![After: 860 px](docs/after.png)

    Four of them:

    ![One](docs/before.png)
    ![Two](docs/after.png)
    ![Three](docs/small.png)
    ![Four](docs/tall.png)
    ![Five](docs/after.png)

    And one that is tall:

    ![The whole page](docs/tall.png)

    One that is gone:

    ![Gone](docs/gone.png)

    One from the web:

    ![A chart](https://example.com/chart.png)
    """
}

@MainActor
@Suite
struct NodFilesTests {
  private func addresses(_ text: String, _ facts: NodFileFacts) -> [String] {
    NodMarkdown(text, style: NodMarkdownStyle(), files: facts).blocks.flatMap { block -> [String] in
      guard case .prose(let prose) = block.content else { return [] }
      var found: [String] = []
      prose.enumerateAttribute(.nodFile, in: NSRange(location: 0, length: prose.length)) {
        value, _, _ in
        if let value = value as? String, found.last != value { found.append(value) }
      }
      return found
    }
  }

  @Test
  func filesThatExistBecomeChipsAndCodeStaysCode() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let root = project.root.path
    #expect(
      addresses("`Style.swift:3-5`, `README.md`, `git status`, `a.b`", project.facts)
        == ["file://\(root)/Sources/Nod/Style.swift#L3-L5", "file://\(root)/README.md"])
    #expect(addresses("`Sources/Nod`", project.facts) == ["file://\(root)/Sources/Nod/"])
    #expect(addresses("`Nowhere.swift`", project.facts).isEmpty)
  }

  @Test
  func aFileIsFoundOrSaidToBeElsewhere() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let facts = project.facts
    #expect(facts.find(code: "Gone.swift:4")?.place == .missing)
    #expect(facts.find(code: "~/.zshrc")?.place == .outside)
    #expect(facts.find(code: "../other/x.swift")?.place == .outside)
    #expect(facts.find(code: "PROTOCOL.md#Launch")?.section == "Launch")
    #expect(facts.shown("NodRuntime/README.md") == "NodRuntime/README.md")
    #expect(facts.shown("Sources/Nod/Pane.swift") == "Pane.swift")
  }

  @Test
  func aTurnsEditsAreAddedUpAndRefusedOnesLeftOut() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    var log = project.log()
    log.turn(2)
    for id in ["x1", "x2"] {
      log.hunk(
        id, turn: 2, file: project.root.path + "/README.md", header: "@@ -1 +1 @@", diff: "+a",
        added: 1, removed: 0, auto: true)
    }
    log.hunk(
      "x3", turn: 2, file: "docs/no.md", header: "@@ -1 +1 @@", diff: "+a", added: 1, removed: 0)
    log.add("hunkResolved", ["hunkID": "x3", "decision": "reject"])
    let turns = log.transcript.turns
    #expect(project.facts.changes(in: turns[0]).map(\.isNew) == [false, false, true])
    let second = project.facts.changes(in: turns[1])
    #expect(second.map(\.path) == ["README.md"])
    #expect(second.first?.added == 2)
    #expect(project.facts.read(in: turns) == ["README.md", "NodRuntime/PROTOCOL.md"])
  }

  @Test
  func aPressGoesWhereTheThingLives() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let links = NodLinkHandler()
    links.facts = project.facts
    links.changes = {
      [NodFileChange(path: "Sources/Nod/Style.swift", added: 1, removed: 0, isNew: false)]
    }
    var shown: [NodLinkTarget] = []
    var asked: [NodLinkQuestion] = []
    var pictures: [String] = []
    links.show = { shown.append($0) }
    links.ask = { asked.append($0) }
    links.showPicture = { pictures.append($0.name) }
    func press(_ code: String) {
      links.open(project.facts.find(code: code)?.address ?? code, elsewhere: false)
    }
    let root = project.root.path
    press("Style.swift")
    press("Style.swift:12")
    press("Pane.swift")
    press("Sources/Nod")
    press("docs/small.png")
    press("https://graphcode.app")
    #expect(
      shown == [
        .diff("Sources/Nod/Style.swift"),
        .file(path: root + "/Sources/Nod/Style.swift", lines: 12...12, section: nil),
        .file(path: root + "/Sources/Nod/Pane.swift", lines: nil, section: nil),
        .folder(root + "/Sources/Nod"), .page(try #require(URL(string: "https://graphcode.app"))),
      ])
    #expect(pictures == ["small.png"])
    #expect(asked.isEmpty)
    press("Gone.swift:4")
    press("~/.zshrc")
    #expect(asked.count == 2)
    links.open("javascript:alert(1)", elsewhere: false)
    #expect(shown.count == 5)
  }

  @Test
  func wordsThatNameAnotherSiteAreAskedAbout() throws {
    let markdown = NodMarkdown(
      "[graphcode.app](https://example.com/login)", style: NodMarkdownStyle())
    guard case .prose(let text)? = markdown.blocks.first?.content else {
      Issue.record("expected prose")
      return
    }
    let links = NodLinkHandler()
    var asked: [NodLinkQuestion] = []
    links.ask = { asked.append($0) }
    links.open(try #require(text.nodAddress(at: 0)), elsewhere: false)
    #expect(
      asked == [
        .misleading(
          says: "graphcode.app", try #require(URL(string: "https://example.com/login")))
      ])
  }

  @Test
  func picturesFromTheWebWaitToBeAskedFor() async throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let url = try #require(URL(string: "https://example.com/a.png"))
    #expect(project.facts.picture(alt: "", address: url.absoluteString).source == .web(url))
    #expect(project.facts.picture(alt: "", address: "/etc/x.png").source == .outside("/etc/x.png"))
    let small = project.facts.picture(alt: "", address: "docs/small.png")
    #expect(small.points == CGSize(width: 128, height: 64))
    let defaults = try #require(UserDefaults(suiteName: "nod-pictures-\(UUID())"))
    let bytes = try Data(contentsOf: project.root.appendingPathComponent("docs/small.png"))
    let store = NodPictureStore(defaults: defaults) { _ in bytes }
    #expect(!store.isAllowed(url))
    await store.load(url)
    #expect(store.web[url] != nil)
    store.allow(url)
    #expect(store.isAllowed(url))
    #expect(!store.isAllowed(try #require(URL(string: "https://sub.example.com/a.png"))))
  }

  @Test
  func beforeAndAfterStandTogether() {
    let picture = { NodPicture(alt: $0, source: .missing($0)) }
    let pair = NodPicture.pair(in: [picture("After: 860"), picture("Before: 680")])
    #expect(pair?.before.alt == "Before: 680")
    #expect(NodPicture.pair(in: [picture("Beforehand"), picture("After")]) == nil)
  }

  @Test
  func aMarkedAreaIsCutOutInThePicturesOwnPixels() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let cut = NodPictureViewer.cut(
      CGRect(x: 10, y: 10, width: 100, height: 50), of: CGSize(width: 400, height: 250),
      from: project.root.appendingPathComponent("docs/before.png"))
    #expect(cut?.size == CGSize(width: 400, height: 200))
  }

  @Test
  func theFilesTabListsTheChatThenTheProject() async throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    var facts = project.facts
    let turns = project.log().transcript.turns
    facts.changes = turns.flatMap(facts.changes(in:))
    let store = TestStore(initialState: SideFilesFeature.State()) {
      SideFilesFeature()
    } withDependencies: {
      $0.sideFileClient = SideFileClient { SideFileClient.content(of: $0) }
    }
    store.exhaustivity = .off
    await store.send(.factsChanged(facts, read: facts.read(in: turns)))
    let rows = store.state.rows
    #expect(
      rows.filter { $0.id.section == .chat }.map(\.name)
        == ["PROTOCOL.md", "Commands.swift", "Style.swift", "README.md"])
    #expect(rows.first { $0.id.section == .all }?.name == "docs")
    await store.send(.folderShown("Sources/Nod"))
    #expect(
      store.state.rows.contains { $0.path == "Sources/Nod/Style.swift" && $0.note == "edited" })
    await store.send(.searched("Pane"))
    #expect(store.state.rows.map(\.path) == ["Sources/Nod/Pane.swift"])
    let page = project.root.appendingPathComponent("NodRuntime/PROTOCOL.md").path
    await store.send(.opened(path: page, lines: nil, section: "Launch"))
    await store.receive(\.loaded)
    #expect(store.state.page?.content == .text(NodSampleProject.document))
    await store.send(.backTapped)
    #expect(store.state.page == nil)
  }

  @Test
  func aLineOfTheSourceIsFoundOnThePage() {
    let markdown = NodMarkdown(NodSampleProject.document, style: NodMarkdownStyle())
    #expect(markdown.place(ofHeading: "launch") != nil)
    #expect(markdown.place(ofLines: 5...5, in: NodSampleProject.document)?.block == 0)
    let marked = markdown.marking(lines: 5...5, of: NodSampleProject.document)
    guard case .prose(let text) = marked.blocks[0].content else {
      Issue.record("expected prose")
      return
    }
    let place = (text.string as NSString).range(of: "Each event").location
    #expect(text.attribute(.nodMarked, at: place, effectiveRange: nil) != nil)
    #expect(text.attribute(.nodMarked, at: 0, effectiveRange: nil) == nil)
  }

  @Test
  func filesThatCannotBeReadSayWhy() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let odd = project.root.appendingPathComponent("odd.bin")
    try Data([1, 0, 2]).write(to: odd)
    #expect(SideFileClient.content(of: odd.path) == .other("This file is not text."))
    #expect(
      SideFileClient.content(of: project.root.path + "/docs/small.png") == .picture)
    #expect(
      SideFileClient.content(of: project.root.path + "/no")
        == .other(
          "This file is not there any more."))
  }

  @Test
  func aQuoteSaysWhichFileItCameFrom() {
    let quote = NodQuote(title: "A.md", text: "one\ntwo", file: "docs/A.md")
    #expect(quote.markdown == "From `docs/A.md`:\n> one\n> two")
  }

  @Test
  func editorsThatKnowLinesOpenAtTheLine() {
    let url = URL(fileURLWithPath: "/tmp/a b.swift")
    #expect(
      NodEditor.link(url, line: 7, editor: "com.microsoft.VSCode")?.absoluteString
        == "vscode://file/tmp/a%20b.swift:7")
    #expect(NodEditor.link(url, line: 7, editor: "com.apple.TextEdit") == nil)
  }
}

/// A click on a file shows it. It never runs it, whatever the file is.
@MainActor
@Suite
struct NodEditorTests {
  private final class Watched {
    var opened: [(url: URL, app: String)] = []
    var links: [URL] = []
    var revealed: [String] = []
  }

  private static let terminal = "com.apple.Terminal"

  /// `apps` are the programs macOS offers for text, its default first.
  private func watching(
    _ apps: [String] = [terminal, "com.apple.ScriptEditor2", "com.apple.TextEdit"],
    _ body: (Watched) throws -> Void
  ) rethrows {
    let watched = Watched()
    let desk = NodEditor.desk
    defer { NodEditor.desk = desk }
    let place = { (name: String) in URL(fileURLWithPath: "/Applications/\(name).app") }
    NodEditor.desk = NodEditor.Desk(
      open: { watched.opened.append(($0, $1.deletingPathExtension().lastPathComponent)) },
      openLink: { watched.links.append($0) }, reveal: { watched.revealed.append($0.path) },
      app: { _ in apps.first.map(place) }, apps: { _ in apps.map(place) },
      appWithIdentifier: { apps.contains($0) ? place($0) : nil },
      identifier: { $0.deletingPathExtension().lastPathComponent })
    try body(watched)
  }

  private func handler(_ project: NodSampleProject) -> (NodLinkHandler, () -> [NodLinkQuestion]) {
    let handler = NodLinkHandler()
    handler.facts = project.facts
    var asked: [NodLinkQuestion] = []
    handler.ask = { asked.append($0) }
    return (handler, { asked })
  }

  @Test(arguments: ["run.command", "run.tool", "run.sh", "run.jar"])
  func aScriptIsShownInAnEditorAndNotRun(_ name: String) throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let file = project.root.appendingPathComponent(name)
    try Data("#!/bin/sh\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    let (links, _) = handler(project)
    let chip = try #require(project.facts.find(NodFileReference(path: name)))
    watching { watched in
      links.open(chip.address, elsewhere: true)
      links.open(chip, elsewhere: true)
      links.open(file.absoluteString, elsewhere: true)
      #expect(watched.opened.map(\.app) == Array(repeating: "com.apple.TextEdit", count: 3))
      #expect(watched.opened.allSatisfy { $0.url.lastPathComponent == name })
      #expect(watched.links.isEmpty && watched.revealed.isEmpty)
    }
    watching([Self.terminal, "com.apple.ScriptEditor2"]) { watched in
      links.open(chip.address, elsewhere: true)
      #expect(watched.opened.isEmpty)
      #expect(watched.revealed.count == 1, "no editor: only shown in Finder")
    }
    watching(["com.microsoft.VSCode"]) { watched in
      links.open(file.absoluteString + "#L3", elsewhere: true)
      #expect(watched.opened.map(\.app) == ["com.microsoft.VSCode"])
      #expect(watched.opened.first?.url.scheme == "vscode")
      #expect(watched.links.isEmpty)
    }
  }

  @Test
  func anAppIsOnlyRevealed() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let app = project.root.appendingPathComponent("Tool.app")
    try FileManager.default.createDirectory(
      at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    let link = project.root.appendingPathComponent("notes.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
    let (links, _) = handler(project)
    let chip = try #require(project.facts.find(NodFileReference(path: "Tool.app")))
    watching { watched in
      links.open(chip.address, elsewhere: true)
      links.open(app.absoluteString, elsewhere: true)
      links.open(link.absoluteString, elsewhere: true)
      NodEditor.open(app, line: nil)
      NodEditor.open(link, line: 2)
      NodEditor.preview(app)
      #expect(watched.opened.isEmpty && watched.links.isEmpty)
      #expect(watched.revealed.count == 6)
    }
  }

  @Test
  func aPictureOpensInPreviewOrIsRevealed() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let picture = project.root.appendingPathComponent("docs/small.png")
    watching(["com.apple.Preview"]) { watched in
      NodEditor.preview(picture)
      #expect(watched.opened.map(\.app) == ["com.apple.Preview"])
    }
    watching([Self.terminal]) { watched in
      NodEditor.preview(picture)
      #expect(watched.opened.isEmpty && watched.links.isEmpty)
      #expect(watched.revealed.count == 1)
    }
  }

  @Test
  func onlyWebAndMailAddressesGoToTheirOwnApps() throws {
    try watching { watched in
      for address in ["file:///tmp/run.command", "ssh://host", "x-apple.systempreferences:"] {
        NodEditor.openOutside(try #require(URL(string: address)))
      }
      #expect(watched.links.isEmpty)
      NodEditor.openOutside(try #require(URL(string: "https://example.com")))
      #expect(watched.links.count == 1)
    }
  }

  @Test
  func aLinkThatLeadsOutOfTheProjectIsAskedAbout() throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let files = FileManager.default
    let outside = project.root.deletingLastPathComponent().appendingPathComponent("outside")
    try files.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: outside.appendingPathComponent("run.sh"))
    let inside = { project.root.appendingPathComponent($0) }
    try files.createSymbolicLink(
      at: inside("safe.sh"), withDestinationURL: outside.appendingPathComponent("run.sh"))
    try files.createSymbolicLink(at: inside("folder"), withDestinationURL: outside)
    try files.createSymbolicLink(
      at: inside("gone.sh"), withDestinationURL: outside.appendingPathComponent("gone.sh"))
    try files.createSymbolicLink(
      at: inside("near.swift"), withDestinationURL: inside("Sources/Nod/Style.swift"))
    try files.createSymbolicLink(at: inside("a.sh"), withDestinationURL: inside("b.sh"))
    try files.createSymbolicLink(at: inside("b.sh"), withDestinationURL: inside("a.sh"))

    let facts = project.facts
    for path in ["safe.sh", "folder/run.sh", "folder/new.sh", "gone.sh", "a.sh"] {
      #expect(facts.find(NodFileReference(path: path))?.place == .outside, "\(path)")
      #expect(facts.find(code: path)?.place == .outside, "\(path) in inline code")
    }
    #expect(facts.find(NodFileReference(path: "near.swift"))?.place == .project)
    #expect(facts.find(NodFileReference(path: "Sources/Nod/Style.swift"))?.place == .project)

    let (links, asked) = handler(project)
    var shown: [NodLinkTarget] = []
    links.show = { shown.append($0) }
    let chip = try #require(facts.find(NodFileReference(path: "safe.sh")))
    watching { watched in
      links.open(chip.address, elsewhere: true)
      links.open(chip, elsewhere: false)
      links.open(inside("safe.sh").absoluteString, elsewhere: true)
      links.open(inside("folder/run.sh").absoluteString, elsewhere: false)
      #expect(watched.opened.isEmpty && watched.links.isEmpty && watched.revealed.isEmpty)
    }
    #expect(shown.isEmpty)
    #expect(asked().count == 4)
    guard case .outside(let file, inEditor: true)? = asked().first else {
      Issue.record("expected the question")
      return
    }
    #expect(file.path.hasSuffix("/outside/run.sh"), "the question names the real file")
  }
}

/// Pictures for review, written as in `NodChatRenderTests`.
@MainActor
@Suite
struct NodFilesRenderTests {
  private func render<V: View>(_ name: String, _ width: CGFloat, _ height: CGFloat, _ view: V)
    async throws
  {
    let host = NSHostingView(
      rootView: view.frame(width: width, height: height).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    for _ in 0..<4 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(150))
    }
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    #expect(
      await eventually {
        host.cacheDisplay(in: host.bounds, to: rep)
        return NodSetupRenderTests.distinctColours(rep) > 3
      })
    let folder = URL(fileURLWithPath: "/tmp/nod-chat-renders")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    try #require(rep.representation(using: .png, properties: [:]))
      .write(to: folder.appendingPathComponent("files-\(name).png"))
  }

  @Test(arguments: [("wide", 1000, 3300), ("narrow", 400, 3900)])
  func everyFileLinkAndPicture(_ name: String, _ width: Int, _ height: Int) async throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let log = project.log()
    var state = NodChatFeature.State(nodeID: UUID(), loopTitle: "Files", loopType: .goalBased)
    state.transcript = log.transcript
    state.directory = project.root.path
    state.files = project.index
    let store = Store(initialState: state) {
      NodChatFeature()
    } withDependencies: {
      $0.nodClient = .replaying(log.records)
      $0.nodFiles.list = { _ in NodSampleProject.paths }
      $0.date.now = Date()
    }
    try await render(
      name, CGFloat(width), CGFloat(height),
      NodChatPaneView(store: store, projectName: "graphcode"))
  }

  @Test
  func thePictureOpenedLarge() async throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    let pictures = ["before", "after", "small"].map {
      NodPicture(alt: "The pane, \($0)", path: project.root.path + "/docs/\($0).png")
    }
    try await render(
      "picture", 1240, 760,
      NodPictureViewer(pictures: pictures, index: 1, onAsk: { _, _ in }, onClose: {}))
  }

  @Test
  func theFilesTabAndItsPages() async throws {
    let project = try NodSampleProject()
    defer { project.remove() }
    var facts = project.facts
    let turns = project.log().transcript.turns
    facts.changes = turns.flatMap(facts.changes(in:))
    var state = SideFilesFeature.State(facts: facts, read: facts.read(in: turns))
    state.open(through: "Sources/Nod")
    state.selected = state.rows.first?.id
    let document = project.root.path + "/NodRuntime/PROTOCOL.md"
    let code = project.root.path + "/Sources/Nod/Style.swift"
    func view(_ page: SideFilesFeature.Page?) -> some View {
      var state = state
      state.page = page
      return SideFilesView(
        store: Store(initialState: state) { SideFilesFeature() }, actions: NodContentActions()
      )
      .frame(width: 600)
      .background(NodStyle.paneBackground)
    }
    try await render(
      "tab", 1803, 760,
      HStack(spacing: 1) {
        view(nil)
        view(.init(path: document, lines: 5...5, content: SideFileClient.content(of: document)))
        view(.init(path: code, lines: 12...14, content: SideFileClient.content(of: code)))
      })
  }
}

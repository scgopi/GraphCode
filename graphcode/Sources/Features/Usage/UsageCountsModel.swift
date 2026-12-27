import Foundation
import GraphcodeKit
import Observation

/// The notice's and Settings' view of the usage counts, and the loop that sends them.
@MainActor
@Observable
final class UsageCountsModel {
  static let shared = UsageCountsModel(
    reporter: .live, block: UsageBlock.current)

  static let publicPage = URL(string: "https://graphcode.app/usage-counts")!

  let block: UsageBlock?
  private let reporter: UsageReporter
  private(set) var consent: UsageConsent?
  private var reporting: Task<Void, Never>?

  init(reporter: UsageReporter, block: UsageBlock?) {
    self.reporter = reporter
    self.block = block
    consent = UsageConsent.load(from: reporter.home)
  }

  /// False in every build made before the Worker is deployed.
  var isOffered: Bool { reporter.endpoint != nil }

  var needsNotice: Bool { isOffered && block == nil && UsageConsent.needsNotice(consent) }

  var isOn: Bool { block == nil && consent?.allowsCounts == true }

  var previewJSON: String {
    (try? reporter.preview().json(pretty: true)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  /// Another workspace's window may have answered meanwhile.
  func reload() { consent = UsageConsent.load(from: reporter.home) }

  func answer(isOn: Bool) {
    try? UsageConsent(isOn: isOn).save(to: reporter.home)
    // Both ways: what was counted before an off must not turn up after a later on.
    if consent?.allowsCounts != isOn { reporter.clearCounts() }
    // What the disk holds is what the daemon and the reporter go by.
    reload()
    if isOn { Task { [reporter] in _ = await reporter.reportIfDue() } }
  }

  /// Hourly rather than daily, for an app that stays open for days and a Mac that sleeps.
  func startReporting() {
    guard isOffered, reporting == nil else { return }
    reporting = Task.detached(priority: .background) { [reporter] in
      try? await Task.sleep(for: .seconds(30))
      while !Task.isCancelled {
        _ = await reporter.reportIfDue()
        try? await Task.sleep(for: .seconds(3600))
      }
    }
  }
}

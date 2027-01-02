import Foundation
import GraphcodeKit
import SwiftUI
import Testing

@testable import graphcode

/// Draws the notice and the Settings section to `.build/nod-renders` for review.
@MainActor
@Suite struct UsageCountsRenderTests {
  @Test func noticeAndSettings() throws {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent("usage-render-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    try UsageConsent(isOn: true).save(to: home)
    let reporter = UsageReporter(
      endpoint: URL(string: "https://usage.example"), isBlocked: false, home: home,
      workspaces: { [home] }, version: "0.1.94", os: "macos-26", channel: { .stable },
      now: { Date() }, send: { _ in 204 })
    let model = UsageCountsModel(reporter: reporter, block: nil)
    try NodSetupRenderTests.render(
      UsageNoticeView { _ in }, "usage-notice", size: CGSize(width: 500, height: 470))
    try NodSetupRenderTests.render(
      Form { UsageCountsSettingsSection(model: model) }.formStyle(.grouped), "usage-settings",
      size: CGSize(width: 580, height: 460))
  }
}

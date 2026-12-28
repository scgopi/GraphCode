import AppKit
import SwiftUI
import Testing

@testable import graphcode

@MainActor
struct NodMenuAlignmentTests {
  @Test
  func everyKindOfRowBeginsItsTextAtTheSamePlace() throws {
    let model = try textStart(NodChoiceRow(title: "HHH", isOn: true) {})
    let group = try textStart(
      NodMenuRow(symbol: "chevron.right", title: Text("HHH").font(NodMenuMetrics.choiceFont)) {})
    #expect(model == group)
    #expect(model >= Int(NodMenuMetrics.textInset) * 2)
  }

  /// The first column of the text, in half points: what follows the last wide gap.
  private func textStart(_ row: some View) throws -> Int {
    let size = CGSize(width: 90, height: 34)
    let host = NSHostingView(
      rootView: row.frame(width: size.width, height: size.height)
        .background(NodStyle.paneBackground).environment(\.colorScheme, .dark))
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = CGRect(origin: .zero, size: size)
    host.layoutSubtreeIfNeeded()
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 180, pixelsHigh: 68, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    let lit = (0..<rep.pixelsWide).filter { column in
      (0..<rep.pixelsHigh).contains { line in
        (rep.colorAt(x: column, y: line)?.brightnessComponent ?? 0) > 0.6
      }
    }
    let start = lit.indices.dropFirst().last { lit[$0] - lit[$0 - 1] > 10 }
    return lit[try #require(start)]
  }
}

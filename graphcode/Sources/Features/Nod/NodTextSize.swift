import SwiftUI

/// The size the chat is read at, chosen with ⌘+ and ⌘−. One for the whole app, kept between
/// starts. Everything in a chat grows and shrinks with the text of an answer.
@MainActor
@Observable
final class NodTextSize {
  static let shared = NodTextSize(
    // The test host has the app's name, and would change the size this person reads in.
    defaults: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
      ? .standard : nil
  )
  static let key = "nodTextSize"
  static let usual = NodTokens.Typography.body.size

  private let defaults: UserDefaults?

  private(set) var points: CGFloat {
    didSet { defaults?.set(Double(points), forKey: Self.key) }
  }

  var scale: CGFloat { points / Self.usual }

  func scaled(_ size: CGFloat) -> CGFloat { size.nodScaled(by: scale) }

  init(defaults: UserDefaults?) {
    self.defaults = defaults
    let kept = CGFloat(defaults?.double(forKey: Self.key) ?? 0)
    points = NodMarkdownStyle.bodyRange.contains(kept) ? kept : Self.usual
  }

  func step(by points: CGFloat) {
    let range = NodMarkdownStyle.bodyRange
    self.points = min(max(self.points + points, range.lowerBound), range.upperBound)
  }

  func reset() { points = Self.usual }
}

extension Font {
  /// A size from the design, at the size the person reads in.
  @MainActor
  static func nod(
    size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default
  ) -> Font {
    .system(size: NodTextSize.shared.scaled(size), weight: weight, design: design)
  }
}

extension CGFloat {
  /// A size from the design at `scale`. Words stop at 12 points, and what the design draws
  /// smaller, as an icon, stops at its own size.
  func nodScaled(by scale: CGFloat) -> CGFloat {
    Swift.max(self * scale, Swift.min(self, NodTokens.Typography.smallest))
  }
}

extension NodTokens.TextStyle {
  func scaled(by scale: CGFloat) -> Self {
    guard scale != 1 else { return self }
    var style = self
    style.size = size.nodScaled(by: scale)
    style.lineHeight = (lineHeight * style.size / size).rounded()
    return style
  }

  @MainActor var scaledFont: Font { scaled(by: NodTextSize.shared.scale).font }
  @MainActor var scaledLineSpacing: CGFloat { scaled(by: NodTextSize.shared.scale).lineSpacing }
}

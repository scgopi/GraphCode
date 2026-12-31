import GraphcodeKit
import SwiftUI

/// Opens the model menu, and says what is in use without it.
struct NodModelButton: View {
  let choice: NodModelChoice
  let name: String
  /// The pick, when `name` is another model.
  var picked: String?
  let level: NodEffort?
  /// "Used up until 5:25 PM".
  var problem: String?
  var isCompact = false
  let isOpen: Bool
  let action: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var isFocused: Bool

  var body: some View {
    Button(action: action) {
      HStack(spacing: 7) {
        HStack(spacing: 0) {
          Text("\(choice.engine.tabName) · ").foregroundStyle(NodStyle.secondary).fixedSize()
          Text(Self.shown(name, on: choice.engine, isCompact: isCompact)).truncationMode(.tail)
          if problem == nil, let level { Text(", \(level.title)").fixedSize() }
        }
        .lineLimit(1)
        if let problem {
          Circle().fill(NodStyle.attention).frame(width: 6, height: 6)
          Text(problem).foregroundStyle(NodStyle.attentionInk).lineLimit(1).layoutPriority(1)
        }
        Image(systemName: "chevron.down").font(.nod(size: 8, weight: .medium))
          .foregroundStyle(NodStyle.secondary)
          .rotationEffect(.degrees(isOpen ? 180 : 0))
          .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOpen)
      }
      .font(.nod(size: 12.5))
      .foregroundStyle(isOpen ? NodStyle.ink : NodStyle.body)
      .padding(.horizontal, 8)
      .frame(minHeight: 28)
    }
    .buttonStyle(
      NodPickerFill(
        normal: isOpen ? NodTokens.Palette.surfaceTinted : .clear,
        hover: isOpen ? NodTokens.Palette.surfaceTinted : NodTokens.Palette.surfaceControl,
        radius: 6,
        hasRing: isFocused)
    )
    .focused($isFocused)
    .focusEffectDisabled()
    .help(help)
    .accessibilityLabel("Model: \(words), from \(choice.engine.title)")
    .accessibilityHint(picked.map { "Picked: \($0)" } ?? "")
  }

  var help: String {
    let lines = [
      words, "From \(choice.engine.title), on \(bill)", picked.map { "Picked: \($0)" },
    ]
    return lines.compactMap(\.self).joined(separator: "\n")
  }

  private var words: String {
    [name, level?.title, problem].compactMap(\.self).joined(separator: ", ")
  }

  private var bill: String { NodPickerWords.inlineBilled(choice.engine) }

  /// In a narrow pane the maker's name goes first; the provider stands before it.
  static func shown(_ name: String, on engine: NodEngine, isCompact: Bool) -> String {
    guard isCompact, engine != .claudeAgentSDK else { return name }
    return name.replacing(#/^(Auto \()?Claude /#) { $0.output.1 ?? "" }
  }
}

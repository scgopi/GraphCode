import SwiftUI

/// One helper of the chat, in the panel: what it wrote, as it writes it.
struct SideHelperView: View {
  let helper: NodTranscript.Helper?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        if let helper {
          Text(state(helper)).font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
          ForEach(Array(helper.texts.enumerated()), id: \.offset) { _, text in
            NodMarkdownView(
              markdown: NodMarkdown(
                text, style: NodMarkdownStyle(isNarrow: true, scale: NodTextSize.shared.scale)))
          }
        } else {
          Text("This helper is not in the chat any more.")
            .font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        }
      }
      .frame(maxWidth: NodTokens.Width.paragraph, alignment: .leading)
      .padding(20)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func state(_ helper: NodTranscript.Helper) -> String {
    switch helper.status {
    case .running: return helper.line.map { "Working: \($0)" } ?? "Working"
    case .done: return "Finished"
    case .failed: return "Failed"
    case .stopped: return "Stopped"
    }
  }
}

extension NodTranscript {
  func helper(id: String) -> Helper? {
    for turn in turns.reversed() {
      for case .helpers(let group) in turn.items {
        if let helper = group.helpers.first(where: { $0.id == id }) { return helper }
      }
    }
    return nil
  }
}

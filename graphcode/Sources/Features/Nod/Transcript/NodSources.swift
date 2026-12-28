import Foundation
import SwiftUI

/// A page of the web an answer rests on.
struct NodSource: Equatable, Identifiable {
  var number: Int
  var title: String
  var url: URL

  var id: String { url.absoluteString }
  var site: String { url.host() ?? "" }

  /// The pages the answer links to, numbered as they come, then the ones Nod only opened.
  /// Nothing for a turn that did not use the web.
  static func all(in turn: NodTranscript.Turn) -> [NodSource] {
    var opened: [String] = []
    var usedWeb = false
    for case .tool(let card) in turn.items where card.status == .ok {
      switch NodToolVerb(card.call) {
      case .web: usedWeb = true
      case .fetch:
        usedWeb = true
        opened.append(NodStepText(card.call).subject)
      default: break
      }
    }
    guard usedWeb else { return [] }
    var found: [NodSource] = []
    func add(_ address: String, _ title: String?) {
      guard let url = URL(string: address), ["http", "https"].contains(url.scheme),
        url.host() != nil, !found.contains(where: { $0.url == url })
      else { return }
      found.append(
        NodSource(number: found.count + 1, title: title ?? NodLinkText.short(url), url: url))
    }
    for case .text(let message) in turn.items where message.isFinal {
      for match in message.text.matches(
        of: /\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)[^)\n]*\)|(https?:\/\/[^\s<>)\]]+)/)
      {
        if let address = match.2 {
          add(String(address), match.1.map(String.init))
        } else if let bare = match.3 {
          add(String(bare).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?'\"`*")), nil)
        }
      }
    }
    for address in opened { add(address, nil) }
    return found
  }
}

/// The pages behind an answer, in one line that opens.
struct NodSourcesView: View {
  let sources: [NodSource]
  let isOpen: Bool
  let onToggle: () -> Void

  @Environment(\.nodContentActions) private var actions

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodFoldLine(
        text: "\(sources.count) source\(sources.count == 1 ? "" : "s")", isOpen: isOpen,
        onToggle: onToggle)
      if isOpen {
        ForEach(sources) { source in
          HStack(spacing: 8) {
            Text("\(source.number)").monospacedDigit().foregroundStyle(NodStyle.muted)
              .frame(minWidth: 14, alignment: .trailing)
            Button {
              actions.links.open(source.url.absoluteString)
            } label: {
              Text(source.title).underline()
            }
            .buttonStyle(NodLinkButtonStyle())
            .help(source.url.absoluteString)
            .layoutPriority(1)
            Text(source.site).foregroundStyle(NodStyle.muted)
            Spacer(minLength: 0)
          }
          .lineLimit(1)
          .font(NodTokens.Typography.activity.scaledFont)
          .frame(minHeight: 24)
          .padding(.leading, 18)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

import AppKit
import ComposableArchitecture
import SwiftUI

/// The question of a turn, or all that came after it.
struct NodMessagePart: Equatable {
  var turn: Int
  var isPrompt: Bool
}

/// The one set of buttons in the chat, over the list and not in a row: at the right above
/// the question or above its answer, for whichever of the two the pointer is on.
@MainActor
final class NodFloatingBar {
  let host = NSHostingView(rootView: AnyView(EmptyView()))
  var make: (NodRow) -> AnyView = { _ in AnyView(EmptyView()) }
  var forking: String?
  private(set) var row: NodRow?

  init() { host.isHidden = true }

  func show(_ next: NodRow?) {
    if let next, next != row {
      row = next
      host.rootView = AnyView(make(next).environment(\.colorScheme, .dark).id(next.id))
    }
    if host.isHidden != (next == nil) { host.isHidden = next == nil }
  }
}

extension NodMessageListController {
  func addBar() {
    scroll.addSubview(bar.host, positioned: .above, relativeTo: scroll.contentView)
    scroll.addTrackingArea(
      NSTrackingArea(
        rect: .zero,
        options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
        owner: self))
    followModel()
  }

  private func followModel() {
    withObservationTracking {
      _ = (model.hovered, model.keyRow, model.pinnedHeight)
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        self?.placeBar()
        self?.followModel()
      }
    }
  }

  // MARK: The pointer

  @objc(mouseMoved:) func mouseMoved(with event: NSEvent) { point(at: event.locationInWindow) }
  @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { point(at: event.locationInWindow) }
  @objc(mouseExited:) func mouseExited(with event: NSEvent) { hover(nil) }

  private func point(at place: NSPoint) { hover(part(at: table.convert(place, from: nil))) }

  func barFollowsPage() {
    if model.hovered != nil, let window = scroll.window {
      point(at: window.mouseLocationOutsideOfEventStream)
    }
    placeBar()
  }

  func hover(_ part: NodMessagePart?) {
    if model.hovered != part { model.hovered = part }
  }

  func part(at place: NSPoint) -> NodMessagePart? {
    let index = table.row(at: NSPoint(x: 1, y: place.y))
    guard rows.indices.contains(index) else { return nil }
    let part = rows[index].part
    // The answer's buttons stand here, so on the way to them, or back, nothing changes.
    if part.isPrompt, let now = model.hovered, now.turn == part.turn,
      place.y > table.rect(ofRow: index).maxY - NodPromptBand.barHeight
    {
      return now
    }
    return part
  }

  // MARK: Its place

  private var barRow: Int? {
    if let id = bar.forking {
      return rows.lastIndex {
        switch $0.content {
        case .prompt(let message, _, _, _, _): return message.id == id
        case .answerActions(let answer): return answer.message.id == id
        default: return false
        }
      }
    }
    if let hovered = model.hovered {
      return rows.firstIndex { $0.turn == hovered.turn && $0.hasBar && $0.part == hovered }
    }
    guard let key = model.keyRow else { return nil }
    return rows.firstIndex { $0.id == key && $0.hasBar }
  }

  func placeBar() {
    guard let index = barRow, !isInbound(rows[index]) else { return bar.show(nil) }
    bar.show(rows[index])
    let size = bar.host.fittingSize
    let span = span(of: index, height: size.height)
    let shown = scroll.contentView.bounds
    let top = min(
      max(span.top, shown.minY + model.pinnedHeight + 6), span.bottom - size.height,
      shown.maxY - size.height - 6)
    guard top + size.height > shown.minY else { return bar.show(nil) }
    let place = NSRect(
      x: trailingEdge - size.width, y: top, width: size.width, height: size.height)
    let frame = scroll.convert(place, from: table)
    if bar.host.frame != frame { bar.host.frame = frame }
  }

  /// Where the buttons may stand: from their usual place to the end of the message.
  private func span(of index: Int, height: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
    let own = table.rect(ofRow: index)
    if rows[index].part.isPrompt {
      let top = own.minY + rows[index].gap - NodPromptBand.barInset - height
      return (top, top + height)
    }
    var first = index
    while first > 0, rows[first - 1].part == rows[index].part { first -= 1 }
    let start = table.rect(ofRow: first).minY
    let hasRoomAbove =
      first > 0 && rows[first - 1].turn == rows[index].turn && !isInbound(rows[first - 1])
    return (hasRoomAbove ? start - height : start + NodTokens.Space.xs, own.maxY)
  }

  /// A message from another loop is drawn by the graph layer, with buttons of its own.
  private func isInbound(_ row: NodRow) -> Bool {
    guard case .prompt(let message, let origin, _, _, _) = row.content else { return false }
    return model.slots.inboundMessage?(message, origin) != nil
  }
}

extension NodRow {
  var hasBar: Bool {
    switch content {
    case .prompt, .answerActions: return true
    default: return false
    }
  }
}

/// The buttons for one row.
struct NodRowBar: View {
  let row: NodRow
  let store: StoreOf<NodChatFeature>
  let list: NodListModel
  let style: NodMarkdownStyle

  var body: some View {
    switch row.content {
    case .prompt(let message, _, let text, let sentAt, _):
      if store.editingMessage?.turn != row.turn {
        NodPromptActions(
          sentAt: sentAt, markdown: text, source: message.text, link: link(message.id),
          isForking: isForking(message.id),
          onEdit: store.state.canEdit(row.turn)
            ? { store.send(.message(.editTapped(turn: row.turn))) } : nil,
          onFork: store.side == nil && store.transcript.forkPlace(message.id) != nil
            ? { store.send(.forkChosen(messageID: message.id, asSibling: true)) } : nil)
      }
    case .answerActions(let answer):
      NodAnswerActions(
        answer: answer, isSideChat: store.side != nil, link: link(answer.message.id),
        isForking: isForking(answer.message.id),
        markdown: { NodMarkdown(answer.message.text, style: style) },
        tableState: list.tableState,
        onAddToMain: { store.send(.delegate(.addToMainChat(answer.message.text))) },
        onAskOnSide: { store.send(.delegate(.sideChat(question: ""))) },
        onFork: { store.send(.forkChosen(messageID: answer.message.id, asSibling: true)) })
    default: EmptyView()
    }
  }

  private func link(_ messageID: String) -> String {
    NodMessageLink(loop: store.nodeID, message: messageID).address
  }

  private func isForking(_ messageID: String) -> Binding<Bool> {
    Binding(
      get: { store.forkMenuMessageID == messageID },
      set: { isOpen in
        if isOpen != (store.forkMenuMessageID == messageID) {
          store.send(.forkMenuToggled(messageID: messageID))
        }
      })
  }
}

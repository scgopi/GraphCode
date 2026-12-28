import AppKit
import GraphcodeKit
import SwiftUI
import UniformTypeIdentifiers

/// The panel's tabs, and what is done with the panel as a whole.
struct SidePanelStrip: View {
  let side: SidePanel
  let title: (SidePanelTab) -> String
  let isBusy: (SidePanelTab) -> Bool
  /// The panel covers the chat in a narrow window, so the way back is in front.
  var coversChat = false
  let onOpen: (SidePanelTab.Kind) -> Void
  let onReopen: (UUID) -> Void
  let send: (SidePanelAction) -> Void

  @State private var isMenuOpen = false
  @State private var width: CGFloat = 600
  @State private var dragged: UUID?

  /// The tabs that fit, always with the selected one, and the rest.
  static func fit(_ tabs: [SidePanelTab], selected: UUID?, widths: [CGFloat], in room: CGFloat)
    -> (shown: [SidePanelTab], rest: [SidePanelTab])
  {
    var shown: [SidePanelTab] = []
    var used: CGFloat = 0
    for (tab, width) in zip(tabs, widths) {
      guard used + width <= room || shown.isEmpty else { break }
      used += width
      shown.append(tab)
    }
    if let selected, !shown.contains(where: { $0.id == selected }),
      let tab = tabs.first(where: { $0.id == selected })
    {
      shown[shown.count - 1] = tab
    }
    let kept = Set(shown.map(\.id))
    return (shown, tabs.filter { !kept.contains($0.id) })
  }

  private func tabWidth(_ tab: SidePanelTab) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    let text = (title(tab) as NSString).size(withAttributes: [.font: font]).width
    return min(text, 140) + (tab.id == side.selectedTab?.id ? 58 : 44)
  }

  var body: some View {
    let room = width - (coversChat ? 82 : 0) - 34 - 34 - 72
    let fitted = Self.fit(
      side.tabs, selected: side.selectedTab?.id, widths: side.tabs.map(tabWidth), in: room)
    HStack(spacing: 2) {
      if coversChat {
        Button {
          send(.toggled)
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "chevron.left").font(.system(size: 11, weight: .medium))
            Text("Chat").font(.system(size: 13))
          }
          .foregroundStyle(NodStyle.ink)
          .padding(.horizontal, 8)
          .frame(height: 28)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to chat")
        Rectangle().fill(NodTokens.Palette.lineStrong).frame(width: 1, height: 18)
          .padding(.horizontal, 5)
      }
      ForEach(fitted.shown) { tab in pill(tab) }
      if !fitted.rest.isEmpty { more(fitted.rest) }
      SidePanelButton(symbol: "plus", name: "Add a panel tab", size: 28) { isMenuOpen = true }
        .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
          SidePanelMenu(closedChats: side.closedChats, listensForKeys: true) { kind in
            isMenuOpen = false
            onOpen(kind)
          } onReopen: { id in
            isMenuOpen = false
            onReopen(id)
          }
          .frame(width: 220)
          .padding(6)
          .background(NodTokens.Palette.surfaceMenu)
        }
      Spacer(minLength: 0)
      if !coversChat {
        SidePanelButton(symbol: "arrow.left.and.right", name: "Widen panel", size: 28) {
          send(.widened)
        }
        SidePanelButton(symbol: "xmark", name: "Close panel, Option-Command-B", size: 28) {
          send(.toggled)
        }
      }
    }
    .padding(.horizontal, 8)
    .frame(height: 40)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
  }

  private func pill(_ tab: SidePanelTab) -> some View {
    SidePanelTabPill(
      tab: tab, title: title(tab), isSelected: tab.id == side.selectedTab?.id,
      isBusy: isBusy(tab), onSelect: { send(.tabSelected(tab.id)) },
      onClose: { send(.tabClosed(tab.id)) }
    )
    .opacity(dragged == tab.id ? 0.4 : 1)
    .onDrag {
      dragged = tab.id
      return NSItemProvider(object: tab.id.uuidString as NSString)
    }
    .onDrop(
      of: [.text],
      delegate: SidePanelTabDrop(
        place: side.tabs.firstIndex { $0.id == tab.id } ?? 0, dragged: $dragged,
        onMove: { send(.tabMoved($0, to: $1)) }))
  }

  private func more(_ tabs: [SidePanelTab]) -> some View {
    Menu {
      ForEach(tabs) { tab in
        Button {
          send(.tabSelected(tab.id))
        } label: {
          Label(title(tab), systemImage: tab.kind.symbol)
        }
      }
    } label: {
      Text("\(tabs.count) more").font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
  }
}

private struct SidePanelTabDrop: DropDelegate {
  let place: Int
  @Binding var dragged: UUID?
  let onMove: (UUID, Int) -> Void

  func validateDrop(info _: DropInfo) -> Bool { dragged != nil }
  func dropEntered(info _: DropInfo) { if let dragged { onMove(dragged, place) } }
  func dropUpdated(info _: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
  func performDrop(info _: DropInfo) -> Bool {
    dragged = nil
    return true
  }
}

private struct SidePanelTabPill: View {
  let tab: SidePanelTab
  let title: String
  let isSelected: Bool
  let isBusy: Bool
  let onSelect: () -> Void
  let onClose: () -> Void

  @State private var isHovering = false

  var body: some View {
    HStack(spacing: 4) {
      Button(action: onSelect) {
        HStack(spacing: 7) {
          if isBusy {
            ProgressView().controlSize(.mini)
          } else {
            Image(systemName: tab.kind.symbol).font(.system(size: 12))
          }
          Text(title).lineLimit(1)
        }
        .frame(maxWidth: 170)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
      if isSelected {
        Button(action: onClose) {
          Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
            .foregroundStyle(NodStyle.secondary)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Close tab")
        .accessibilityLabel("Close \(title)")
      }
    }
    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
    .foregroundStyle(isSelected || isHovering ? NodStyle.ink : NodStyle.secondary)
    .padding(.leading, 9)
    .padding(.trailing, isSelected ? 6 : 10)
    .frame(height: 28)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.button)
        .fill(isSelected ? NodTokens.Palette.surfaceMenu : .clear)
    )
    .onHover { isHovering = $0 }
    .contextMenu { Button("Close Tab", action: onClose) }
  }
}

/// A shell beside the chat, with a way to bring what it printed into the message.
struct SideTerminalFoot: View {
  let folder: String
  let onAdd: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Text("\(shell), in \(folder)")
        .font(.system(size: 12)).foregroundStyle(NodStyle.muted).lineLimit(1)
      Spacer(minLength: 8)
      NodToolButton(title: "Add output to message", symbol: "arrow.right", action: onAdd)
    }
    .padding(.leading, 18)
    .padding(.trailing, 10)
    .frame(height: 34)
    .overlay(alignment: .top) { Rectangle().fill(NodStyle.hairline).frame(height: 1) }
  }

  private var shell: String {
    let path = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    return (path as NSString).lastPathComponent
  }

  static let mostLines = 200

  static func message(_ output: String) -> String? {
    var lines = output.components(separatedBy: "\n").map {
      $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }
    while lines.last?.isEmpty == true { lines.removeLast() }
    while lines.first?.isEmpty == true { lines.removeFirst() }
    guard !lines.isEmpty else { return nil }
    let text = lines.suffix(mostLines).joined(separator: "\n")
    let longest = text.matches(of: /`+/).map(\.output.count).max() ?? 0
    let fence = String(repeating: "`", count: max(3, longest + 1))
    return "From the terminal:\n\n\(fence)text\n\(text)\n\(fence)"
  }
}

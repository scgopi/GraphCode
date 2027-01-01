import SwiftUI

/// The bar's + in a Nod loop, where a new tab can be a chat or a shell.
struct NodNewTabButton: View {
  /// Which of the two ⌘T opens now.
  let opensChat: Bool
  let onChat: () -> Void
  let onTerminal: () -> Void

  @State private var isMenuOpen = false

  var body: some View {
    Button {
      isMenuOpen = true
    } label: {
      Image(systemName: "plus").foregroundStyle(.secondary)
    }
    .help("New chat or terminal")
    .accessibilityLabel("New tab")
    .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
      NodNewTabMenu(opensChat: opensChat) {
        isMenuOpen = false
        onChat()
      } onTerminal: {
        isMenuOpen = false
        onTerminal()
      }
    }
  }
}

struct NodNewTabMenu: View {
  let opensChat: Bool
  let onChat: () -> Void
  let onTerminal: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodSideChatMenuRow(
        symbol: "bubble.left", title: "New chat", detail: opensChat ? "⌘T" : "", action: onChat)
      NodSideChatMenuRow(
        symbol: "terminal", title: "New terminal", detail: opensChat ? "" : "⌘T",
        action: onTerminal)
    }
    .padding(6)
    .frame(width: 220)
    .background(NodTokens.Palette.surfaceMenu)
  }
}

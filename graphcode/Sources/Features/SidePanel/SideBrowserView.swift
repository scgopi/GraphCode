import SwiftUI

struct SideBrowserView: View {
  let page: SideBrowserPage
  /// Local servers the chat has named.
  let suggestions: [String]
  let onFocused: () -> Void

  @State private var typed = ""
  @State private var isUnreadable = false
  @FocusState private var isEditing: Bool

  var body: some View {
    VStack(spacing: 0) {
      toolbar
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      if page.isPicking {
        strip("Click an element to add it to the chat. Esc cancels.", ink: NodStyle.actionInk)
      }
      if isUnreadable { strip("That isn't a web address.", ink: NodStyle.attentionInk) }
      if let error = page.error { strip(error, ink: NodStyle.attentionInk) }
      ZStack {
        SideWebHost(webView: page.webView).opacity(page.address.isEmpty ? 0 : 1)
        if page.address.isEmpty { start }
      }
    }
    .onAppear {
      typed = page.address
      page.webView.onClicked = onFocused
      if page.address.isEmpty { isEditing = true }
    }
    .onChange(of: page.address) { _, address in if !isEditing { typed = address } }
    .onChange(of: isEditing) { _, editing in
      if editing { onFocused() } else { typed = page.address }
    }
  }

  private var toolbar: some View {
    HStack(spacing: 4) {
      button("chevron.left", "Back", isOn: page.canGoBack) { page.webView.goBack() }
      button("chevron.right", "Forward", isOn: page.canGoForward) { page.webView.goForward() }
      if page.isLoading {
        button("xmark", "Stop loading", action: page.stop)
      } else {
        button("arrow.clockwise", "Reload", isOn: !page.address.isEmpty, action: page.reload)
      }
      TextField("localhost:3000 or a web address", text: $typed)
        .textFieldStyle(.plain)
        .font(.system(size: 12))
        .focused($isEditing)
        .onSubmit(go)
        .onChange(of: typed) { isUnreadable = false }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.07)))
      button(
        "cursorarrow.rays", "Pick an element for the chat", isOn: !page.address.isEmpty,
        isActive: page.isPicking, action: page.togglePicking)
      button("arrow.up.right.square", "Open in your browser", isOn: !page.address.isEmpty) {
        if let url = URL(string: page.address), SideBrowserAddress.mayOpen(url) {
          NSWorkspace.shared.open(url)
        }
      }
    }
    .padding(.horizontal, 8)
    .frame(height: 34)
  }

  private func go() {
    guard let url = SideBrowserAddress.url(from: typed) else {
      isUnreadable = true
      return
    }
    page.open(url)
    isEditing = false
  }

  private func button(
    _ symbol: String, _ name: String, isOn: Bool = true, isActive: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(isActive ? NodStyle.actionInk : NodStyle.secondary)
        .frame(width: 24, height: 24)
        .background(
          RoundedRectangle(cornerRadius: 5)
            .fill(isActive ? NodStyle.action.opacity(0.25) : .clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!isOn)
    .opacity(isOn ? 1 : 0.4)
    .help(name)
    .accessibilityLabel(name)
  }

  private func strip(_ text: String, ink: Color) -> some View {
    Text(text)
      .font(.system(size: 11.5))
      .foregroundStyle(ink)
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(NodStyle.cardBackground)
  }

  private var start: some View {
    VStack(spacing: 10) {
      Text(suggestions.isEmpty ? "Type an address above." : "Servers from this chat")
        .font(.system(size: 12.5)).foregroundStyle(NodStyle.muted)
      ForEach(suggestions, id: \.self) { address in
        Button(address) { if let url = URL(string: address) { page.open(url) } }
          .buttonStyle(NodButtonStyle())
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Borrows the live page for as long as the tab is on screen.
private struct SideWebHost: NSViewRepresentable {
  let webView: SideWebView

  func makeNSView(context _: Context) -> NSView { NSView() }

  func updateNSView(_ host: NSView, context _: Context) {
    guard webView.superview !== host else { return }
    webView.removeFromSuperview()
    webView.frame = host.bounds
    webView.autoresizingMask = [.width, .height]
    host.addSubview(webView)
  }
}

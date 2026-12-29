import Dependencies
import SwiftUI

struct SideBrowserView: View {
  let page: SideBrowserPage
  /// Local servers the chat has named.
  let suggestions: [String]
  /// Who a terminal session belongs to, by its number.
  var sessionName: (UUID) -> String? = { _ in nil }
  let onFocused: () -> Void
  /// Leads back from a file of this Mac to its text.
  var onSource: (() -> Void)?

  @State private var typed = ""
  @State private var isUnreadable = false
  @State private var servers: [SideServer] = []
  @Dependency(\.sideServersClient) private var client
  @FocusState private var isEditing: Bool

  var body: some View {
    VStack(spacing: 0) {
      toolbar
      Rectangle().fill(NodStyle.hairline).frame(height: 1)
      if page.isPicking {
        strip("Click an element to add it to the chat. Esc cancels.", ink: NodStyle.actionInk)
      }
      if isUnreadable { strip("That isn't a web address.", ink: NodStyle.attentionInk) }
      if page.file?.readsFolder == false {
        strip(
          "Only this file is loaded. Its folder may hold private files, so nothing beside it is.",
          ink: NodStyle.secondary)
      }
      if let error = page.error { strip(error, ink: NodStyle.attentionInk) }
      ZStack {
        SideWebHost(webView: page.webView).opacity(page.address.isEmpty ? 0 : 1)
        if page.address.isEmpty { start }
        if let pick = page.picked {
          GeometryReader { pane in
            NodPickFrame(radius: 3)
              .frame(width: pick.area.width, height: pick.area.height)
              .offset(x: pick.area.minX, y: pick.area.minY)
              .allowsHitTesting(false)
            SidePickCard(
              pick: pick, onAdd: { page.addPicked($0) }, onCancel: { page.picked = nil }
            )
            .id(pick.selector)
            .offset(Self.place(pick.area, in: pane.size))
          }
          .clipped()
        }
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
    HStack(spacing: 2) {
      if onSource == nil {
        SidePanelButton(symbol: "chevron.left", name: "Back") { page.webView.goBack() }
          .disabled(!page.canGoBack)
        SidePanelButton(symbol: "chevron.right", name: "Forward") { page.webView.goForward() }
          .disabled(!page.canGoForward)
      }
      if page.isLoading {
        SidePanelButton(symbol: "xmark", name: "Stop loading", action: page.stop)
      } else {
        SidePanelButton(symbol: "arrow.clockwise", name: "Reload", action: page.reload)
          .disabled(page.address.isEmpty)
      }
      HStack(spacing: 8) {
        if onSource != nil {
          Image(systemName: "doc").font(.system(size: 12)).foregroundStyle(NodStyle.secondary)
          Text(page.address).font(.system(size: 13)).foregroundStyle(NodStyle.ink)
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          Image(systemName: "globe").font(.system(size: 12)).foregroundStyle(NodStyle.secondary)
          TextField("localhost:3000 or a web address", text: $typed)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(NodStyle.ink)
            .focused($isEditing)
            .onSubmit(go)
            .onChange(of: typed) { isUnreadable = false }
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 28)
      .background(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .fill(NodTokens.Palette.surfaceRaised)
      )
      .overlay(
        RoundedRectangle(cornerRadius: NodTokens.Radius.button)
          .stroke(NodStyle.typing, lineWidth: isEditing ? 1 : 0)
      )
      .padding(.horizontal, 4)
      Button(action: page.togglePicking) {
        HStack(spacing: 6) {
          Image(systemName: "cursorarrow.rays").font(.system(size: 12))
          Text("Pick")
        }
      }
      .buttonStyle(NodButtonStyle(weight: page.isPicking ? .primary : .secondary))
      .disabled(page.address.isEmpty)
      .opacity(page.address.isEmpty ? 0.4 : 1)
      .help("Pick an element for the chat")
      if let onSource {
        Button("Show source", action: onSource)
          .buttonStyle(NodButtonStyle(weight: .secondary)).fixedSize()
      } else {
        more
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 42)
  }

  private var more: some View {
    Menu {
      Button("Open in \(NodEditor.browserName)") {
        if let url = URL(string: page.address), SideBrowserAddress.mayOpen(url) {
          NodEditor.openOutside(url)
        }
      }
      Button("Copy Address") { NodClipboard.copy(page.address) }
    } label: {
      Image(systemName: "ellipsis").font(.system(size: 12))
        .foregroundStyle(NodStyle.secondary)
        .frame(width: 26, height: 26).contentShape(Rectangle())
    }
    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    .disabled(page.address.isEmpty)
    .accessibilityLabel("More")
  }

  /// Under the element, or over it when there is no room below.
  static func place(_ area: CGRect, in pane: CGSize) -> CGSize {
    let size = CGSize(width: 400, height: 82)
    let left = min(max(area.minX, 8), max(pane.width - size.width - 8, 0))
    let below = area.maxY + 10
    let top = below + size.height > pane.height ? area.minY - size.height - 10 : below
    return CGSize(width: left, height: min(max(top, 8), max(pane.height - size.height - 8, 0)))
  }

  private func go() {
    guard let url = SideBrowserAddress.url(from: typed) else {
      isUnreadable = true
      return
    }
    page.open(url)
    isEditing = false
  }

  private func strip(_ text: String, ink: Color) -> some View {
    Text(text)
      .font(.system(size: 12))
      .foregroundStyle(ink)
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(NodStyle.cardBackground)
  }

  private var start: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 8) {
        if !shownServers.isEmpty {
          Text("Running on this Mac")
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(NodStyle.ink)
            .padding(.bottom, 4)
          ForEach(shownServers) { server in
            SideServerRow(server: server, note: note(server)) {
              if let url = server.url { page.open(url) }
            }
          }
          Text("Or type an address above.")
            .font(.system(size: 13)).foregroundStyle(NodStyle.secondary).padding(.top, 8)
        } else {
          Text("Type an address above.")
            .font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(24)
    }
    .task {
      while !Task.isCancelled {
        servers = await client.running()
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  /// What a loop started, and what this chat named. Anything else on the Mac is noise.
  private var shownServers: [SideServer] {
    let named = Set(suggestions.compactMap { URL(string: $0)?.port })
    return servers.filter { server in
      server.session.flatMap(sessionName) != nil || named.contains(server.port)
        || Self.usual.contains(server.port)
    }
  }

  private static let usual: Set<Int> = [
    3000, 3001, 4000, 4200, 4321, 5000, 5173, 5174, 8000, 8080, 8081, 8787, 8888,
  ]

  private func note(_ server: SideServer) -> String {
    guard let name = server.session.flatMap(sessionName) else { return server.program }
    return "\(server.program), started by \(name)"
  }
}

private struct SideServerRow: View {
  let server: SideServer
  let note: String
  let onOpen: () -> Void

  var body: some View {
    Button(action: onOpen) {
      HStack(spacing: 14) {
        Image(systemName: "globe").font(.system(size: 13)).foregroundStyle(NodStyle.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: "localhost:\(server.port)")
            .font(.system(size: 13)).foregroundStyle(NodStyle.ink)
          Text(note).font(.system(size: 13)).foregroundStyle(NodStyle.secondary).lineLimit(1)
        }
        Spacer(minLength: 8)
        Text(server.ageLabel).font(.system(size: 13)).foregroundStyle(NodStyle.muted)
      }
      .padding(.horizontal, 14)
      .frame(height: 56)
      .background(RoundedRectangle(cornerRadius: 8).fill(NodTokens.Palette.surfaceRaised))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

/// The element somebody picked, with room to say what to do about it.
struct SidePickCard: View {
  let pick: SideBrowserPick
  let onAdd: (String) -> Void
  let onCancel: () -> Void

  @State private var note = ""
  @FocusState private var isFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(label).font(.system(size: 12.5)).foregroundStyle(NodStyle.secondary)
        .lineLimit(1).truncationMode(.middle)
      HStack(spacing: 8) {
        TextField("What should change here?", text: $note)
          .textFieldStyle(.plain)
          .font(.system(size: 13))
          .foregroundStyle(NodStyle.ink)
          .focused($isFocused)
          .onSubmit { onAdd(note) }
        Button("Add to message") { onAdd(note) }
          .buttonStyle(NodButtonStyle(weight: .primary))
      }
    }
    .padding(.horizontal, 15)
    .padding(.vertical, 12)
    .frame(width: 400)
    .background(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card).fill(NodTokens.Palette.surfaceMenu)
    )
    .overlay(
      RoundedRectangle(cornerRadius: NodTokens.Radius.card)
        .stroke(NodTokens.Palette.lineStrong, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.6), radius: 16, y: 12)
    .onAppear { isFocused = true }
    .onExitCommand(perform: onCancel)
  }

  private var label: AttributedString {
    var name = AttributedString(pick.selector)
    name.font = .system(size: 12.5, design: .monospaced)
    name.foregroundColor = NodStyle.ink
    return name
      + AttributedString(", \(Int(pick.area.width)) × \(Int(pick.area.height))")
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

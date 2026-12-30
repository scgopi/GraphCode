import AppKit
import CryptoKit
import Dependencies
import GraphcodeKit
import Observation
import WebKit

/// An element a person picked on a page.
struct SideBrowserPick: Equatable, Sendable {
  var url: String
  var selector: String
  var text: String
  var html: String
  /// A picture of the element, when one could be taken.
  var imagePath: String?
  /// Where it is on the page as it is scrolled now.
  var area = CGRect.zero
  /// What the person wants done with it.
  var note = ""

  /// What goes into the chat's draft, for the person to finish and send.
  var draft: String {
    let name = text.isEmpty ? "" : " (“\(text)”)"
    let ask = note.isEmpty ? "" : "\(note)\n\n"
    return "\(ask)On \(url), the element `\(selector)`\(name):\n```html\n\(html)\n```\n"
  }
}

/// One live page of the side panel.
@MainActor
@Observable
final class SideBrowserPage: NSObject {
  private(set) var webView: SideWebView
  private(set) var address = ""
  private(set) var title = ""
  private(set) var isLoading = false
  private(set) var canGoBack = false
  private(set) var canGoForward = false
  private(set) var error: String?
  private(set) var isPicking = false
  /// Chosen, and waiting for the person's words.
  var picked: SideBrowserPick?
  /// Set for a file of this Mac. Its view shows nothing else, ever.
  private(set) var file: SideFilePage?

  @ObservationIgnored var onMoved: ((URL, String?) -> Void)?
  /// A person followed a link from a file to the web.
  @ObservationIgnored var onWebLink: ((URL) -> Void)?
  @ObservationIgnored var onPicked: ((SideBrowserPick) -> Void)?
  @ObservationIgnored private var observations: [NSKeyValueObservation] = []
  @ObservationIgnored private let pictures: URL
  @ObservationIgnored private var opening: Task<Void, Never>?

  private static let world = WKContentWorld.world(name: "graphcode")
  private static let pickMessage = "picked"
  private static let pressMessage = "pressed"
  /// The link a person pressed, from when the page got the press: on its way there it can wait
  /// longer than it stays good.
  @ObservationIgnored private var pressed: (link: String, at: TimeInterval)?

  init(dataStore: WKWebsiteDataStore, pictures: URL) {
    self.pictures = pictures
    webView = Self.view(dataStore)
    super.init()
    follow(webView)
  }

  private static func view(_ dataStore: WKWebsiteDataStore) -> SideWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = dataStore
    return SideWebView(frame: .zero, configuration: configuration)
  }

  private func follow(_ webView: SideWebView) {
    let content = webView.configuration.userContentController
    for name in [Self.pickMessage, Self.pressMessage] {
      content.add(Relay(self), contentWorld: Self.world, name: name)
    }
    content.addUserScript(
      WKUserScript(
        source: Self.pressScript, injectionTime: .atDocumentStart, forMainFrameOnly: false,
        in: Self.world))
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    webView.isInspectable = true
    observations = [
      webView.observe(\.url) { [weak self] _, _ in self?.refresh() },
      webView.observe(\.title) { [weak self] _, _ in self?.refresh() },
      webView.observe(\.isLoading) { [weak self] _, _ in self?.refresh() },
      webView.observe(\.canGoBack) { [weak self] _, _ in self?.refresh() },
      webView.observe(\.canGoForward) { [weak self] _, _ in self?.refresh() },
    ]
  }

  /// A view keeps what it was once allowed to read.
  private func startOver() {
    let old = webView
    observations = []
    old.stopLoading()
    old.navigationDelegate = nil
    old.uiDelegate = nil
    let new = Self.view(.nonPersistent())
    new.frame = old.frame
    new.autoresizingMask = old.autoresizingMask
    new.onClicked = old.onClicked
    old.superview?.replaceSubview(old, with: new)
    webView = new
    follow(new)
  }

  /// WebKit changes these on the main thread, which key-value observing cannot say.
  private nonisolated func refresh() {
    MainActor.assumeIsolated {
      let moved = file?.name ?? webView.url?.absoluteString ?? address
      let named = webView.title ?? ""
      let isNew = moved != address || named != title
      address = moved
      title = named
      isLoading = webView.isLoading
      canGoBack = webView.canGoBack
      canGoForward = webView.canGoForward
      if isNew, let url = webView.url { onMoved?(url, named.isEmpty ? nil : named) }
    }
  }

  func open(_ url: URL) {
    error = nil
    address = url.absoluteString
    webView.load(URLRequest(url: url))
  }

  /// WebKit gives a page its whole folder even when asked for the one file, and a view keeps what
  /// it was once given. So a page that may not read its folder is loaded as text, and every file
  /// gets a view of its own.
  func openFile(_ path: String) {
    error = nil
    address = (path as NSString).lastPathComponent
    opening?.cancel()
    opening = Task {
      let (page, data) = await Task.detached {
        let page = SideFilePage(path: path)
        return (page, page.readsFolder ? nil : try? Data(contentsOf: page.file))
      }.value
      let rule = page.readsFolder ? await SideFilePage.hiddenFilesRule() : nil
      guard !Task.isCancelled else { return }
      let before = file
      file = page
      if before?.readsFolder == true {
        if before == page, webView.url != nil {
          webView.reload()
          return
        }
        startOver()
      }
      if page.readsFolder, let rule {
        webView.configuration.userContentController.add(rule)
        webView.loadFileURL(
          page.file, allowingReadAccessTo: page.file.deletingLastPathComponent())
      } else if let data, let nowhere = URL(string: "about:blank") {
        // Without a name for the encoding WebKit goes by what the page says.
        webView.load(data, mimeType: "text/html", characterEncodingName: "", baseURL: nowhere)
      } else {
        error = "This file could not be opened as a page."
      }
    }
  }

  func reload() {
    error = nil
    if let file { return openFile(file.path) }
    if webView.url == nil, let url = URL(string: address) { open(url) } else { webView.reload() }
  }

  func stop() { webView.stopLoading() }

  func togglePicking() {
    isPicking.toggle()
    picked = nil
    let script = isPicking ? Self.pickScript : "window.__graphcodeStopPicking?.()"
    webView.evaluateJavaScript(script, in: nil, in: Self.world) { [weak self] result in
      if case .failure = result { self?.isPicking = false }
    }
    if isPicking { webView.window?.makeFirstResponder(webView) }
  }

  fileprivate func received(_ body: Any) {
    isPicking = false
    guard let body = body as? [String: Any], let selector = body["selector"] as? String else {
      return
    }
    let url = file?.path ?? webView.url.flatMap(SideBrowserAddress.storable) ?? address
    var pick = SideBrowserPick(
      url: url, selector: selector, text: body["text"] as? String ?? "",
      html: body["html"] as? String ?? "")
    let area = CGRect(
      x: body["x"] as? Double ?? 0, y: body["y"] as? Double ?? 0,
      width: body["width"] as? Double ?? 0, height: body["height"] as? Double ?? 0
    )
    pick.area = area
    Task {
      pick.imagePath = await picture(of: area.insetBy(dx: -8, dy: -8).intersection(webView.bounds))
      picked = pick
    }
  }

  private func picture(of area: CGRect) async -> String? {
    guard !area.isEmpty else { return nil }
    let configuration = WKSnapshotConfiguration()
    configuration.rect = area
    guard let image = try? await webView.takeSnapshot(configuration: configuration),
      let tiff = image.tiffRepresentation,
      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    else { return nil }
    let file = pictures.appendingPathComponent("element-\(UUID().uuidString.prefix(8)).png")
    do {
      try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
      try png.write(to: file, options: .atomic)
      return file.path
    } catch {
      return nil
    }
  }

  /// The content controller holds its handler for good, which would keep the page alive.
  private final class Relay: NSObject, WKScriptMessageHandler {
    weak var page: SideBrowserPage?
    init(_ page: SideBrowserPage) { self.page = page }
    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
      if message.name == SideBrowserPage.pressMessage {
        guard let link = message.body as? String else { return }
        page?.pressed = (link, ProcessInfo.processInfo.systemUptime)
      } else {
        page?.received(message.body)
      }
    }
  }

  /// Return on a link is a click as well. Only a person's click is trusted.
  private static let pressScript = """
    addEventListener("click", (e) => {
      const link = e.isTrusted && e.composedPath().find((each) =>
        each instanceof Element && each.matches("a, area") && each.href);
      if (!link) return;
      // Only an HTML link spells its address as WebKit will open it.
      const to = document.createElement("a");
      to.href = link.href.baseVal ?? link.href;
      webkit.messageHandlers.\(pressMessage).postMessage(to.href);
    }, true);
    """

  /// Whether a person pressed this very link just now. One press opens it once.
  private func takePress(of url: URL) -> Bool {
    guard let pressed, pressed.link == url.absoluteString else { return false }
    self.pressed = nil
    return ProcessInfo.processInfo.systemUptime - pressed.at < 1
  }

  /// Runs in a world the page cannot reach. Scripts, typed values and anything named like a
  /// secret are left out of what is sent on.
  private static let pickScript = """
    (() => {
      window.__graphcodeStopPicking?.();
      const box = document.createElement("div");
      box.style.cssText = "position:fixed;z-index:2147483647;pointer-events:none;" +
        "border:2px solid #0a84ff;background:rgba(10,132,255,.15);border-radius:3px;display:none";
      document.documentElement.append(box);
      const at = (e) => e.composedPath()[0] instanceof Element ? e.composedPath()[0] : e.target;
      const move = (e) => {
        const r = at(e).getBoundingClientRect();
        Object.assign(box.style, { display: "block", left: r.left + "px", top: r.top + "px",
          width: r.width + "px", height: r.height + "px" });
      };
      const name = (el) => {
        if (el.id) return "#" + CSS.escape(el.id);
        const parts = [];
        for (let n = el; n instanceof Element && parts.length < 4; n = n.parentElement) {
          if (n.id) { parts.unshift("#" + CSS.escape(n.id)); break; }
          const kin = n.parentElement
            ? [...n.parentElement.children].filter((c) => c.tagName === n.tagName) : [n];
          const place = kin.length > 1 ? `:nth-of-type(${kin.indexOf(n) + 1})` : "";
          parts.unshift(n.tagName.toLowerCase() + place);
        }
        return parts.join(" > ");
      };
      const html = (el) => {
        const copy = el.cloneNode(true);
        copy.querySelectorAll("script,style,noscript").forEach((n) => n.remove());
        for (const n of [copy, ...copy.querySelectorAll("*")]) {
          if (n.matches("input,textarea")) { n.removeAttribute("value"); n.textContent = ""; }
          for (const a of [...n.attributes]) {
            if (/token|secret|csrf|nonce|auth|password|api-?key/i.test(a.name + n.getAttribute("name"))
              || a.value.length > 300) n.removeAttribute(a.name);
          }
        }
        return copy.outerHTML.replace(/`{3,}/g, "").slice(0, 1500);
      };
      const stop = () => {
        box.remove();
        removeEventListener("mousemove", move, true);
        for (const t of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"])
          removeEventListener(t, press, true);
        removeEventListener("keydown", key, true);
        delete window.__graphcodeStopPicking;
      };
      const post = (body) => webkit.messageHandlers.picked.postMessage(body);
      const press = (e) => {
        if (!e.isTrusted) return;
        e.preventDefault();
        e.stopImmediatePropagation();
        if (e.type !== "click") return;
        const el = at(e), r = el.getBoundingClientRect();
        stop();
        post({
          selector: name(el), html: html(el),
          text: (el.innerText ?? "").trim().replace(/\\s+/g, " ").slice(0, 80),
          x: r.left, y: r.top, width: r.width, height: r.height });
      };
      const key = (e) => {
        if (e.key !== "Escape" || !e.isTrusted) return;
        e.preventDefault();
        e.stopImmediatePropagation();
        stop();
        post({});
      };
      addEventListener("mousemove", move, true);
      for (const t of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"])
        addEventListener(t, press, true);
      addEventListener("keydown", key, true);
      window.__graphcodeStopPicking = stop;
    })()
    """
}

extension SideBrowserPage: WKNavigationDelegate, WKUIDelegate {
  func webView(_: WKWebView, didStartProvisionalNavigation _: WKNavigation?) {
    error = nil
    isPicking = false
    picked = nil
  }

  func addPicked(_ note: String) {
    guard var pick = picked else { return }
    pick.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    picked = nil
    onPicked?(pick)
  }

  func webView(_: WKWebView, didFail _: WKNavigation?, withError error: Error) { failed(error) }

  func webView(
    _: WKWebView, didFailProvisionalNavigation _: WKNavigation?, withError error: Error
  ) { failed(error) }

  private func failed(_ failure: Error) {
    let failure = failure as NSError
    let isReplacedLoad = failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled
    let isRefusedLoad = failure.domain == "WebKitErrorDomain" && failure.code == 102
    if !isReplacedLoad, !isRefusedLoad { error = failure.localizedDescription }
  }

  func webViewWebContentProcessDidTerminate(_: WKWebView) {
    error = "This page stopped working. Reload it to continue."
  }

  func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    guard let url = action.request.url else { return .cancel }
    // Frames also load `data:`, `blob:` and `srcdoc`, which never leave the page.
    if action.targetFrame?.isMainFrame == false { return .allow }
    if let file { return follow(url, from: file, action) }
    return SideBrowserAddress.mayOpen(url) ? .allow : .cancel
  }

  /// The file itself and places in it. A link to the web opens in the browser, when a person
  /// followed it: a script can press links too.
  private func follow(_ url: URL, from file: SideFilePage, _ action: WKNavigationAction)
    -> WKNavigationActionPolicy
  {
    let isSamePage =
      file.readsFolder
      ? url.isFileURL && url.path == file.file.path
      : url.absoluteString.prefix { $0 != "#" } == "about:blank"
    if isSamePage, action.targetFrame != nil { return .allow }
    guard action.navigationType == .linkActivated, takePress(of: url) else { return .cancel }
    if ["http", "https"].contains(url.scheme?.lowercased()), SideBrowserAddress.mayOpen(url) {
      onWebLink?(url)
    } else {
      error = "A page from this Mac cannot open other files. Open them from Files."
    }
    return .cancel
  }

  func webView(_: WKWebView, decidePolicyFor response: WKNavigationResponse) async
    -> WKNavigationResponsePolicy
  {
    if response.canShowMIMEType { return .allow }
    if response.isForMainFrame { error = "This is a download. Open it in your own browser." }
    return .cancel
  }

  /// A link meant for a new window opens here. A window a script opens by itself does not.
  func webView(
    _ webView: WKWebView, createWebViewWith _: WKWebViewConfiguration,
    for action: WKNavigationAction, windowFeatures _: WKWindowFeatures
  ) -> WKWebView? {
    if action.navigationType == .linkActivated, let url = action.request.url,
      SideBrowserAddress.mayOpen(url)
    {
      webView.load(action.request)
    }
    return nil
  }

  /// The app may use the microphone for terminals. A page must not borrow that.
  func webView(
    _: WKWebView, decideMediaCapturePermissionsFor _: WKSecurityOrigin,
    initiatedBy _: WKFrameInfo, type _: WKMediaCaptureType
  ) async -> WKPermissionDecision { .deny }

  func webView(
    _: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async { _ = await ask(message, from: frame, canCancel: false) }

  func webView(
    _: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async -> Bool { await ask(message, from: frame, canCancel: true) }

  private func ask(_ message: String, from frame: WKFrameInfo, canCancel: Bool) async -> Bool {
    guard let window = webView.window else { return false }
    let alert = NSAlert()
    alert.messageText = "\(file?.name ?? frame.securityOrigin.host) says"
    alert.informativeText = String(message.prefix(2000))
    alert.addButton(withTitle: "OK")
    if canCancel { alert.addButton(withTitle: "Cancel") }
    return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
  }

  func webView(
    _: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame _: WKFrameInfo
  ) async -> [URL]? {
    guard let window = webView.window else { return nil }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.canChooseDirectories = parameters.allowsDirectories
    return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
  }
}

/// WebKit takes the keyboard whenever a page's script focuses a field, also while someone types
/// in the chat. The keyboard goes back unless a click or a key asked for it.
final class SideWebView: WKWebView {
  var onClicked: (() -> Void)?

  private weak var lastHolder: NSResponder?
  private var focusWatch: NSKeyValueObservation?

  /// Watched from the window: by the time `becomeFirstResponder` runs, whoever had the
  /// keyboard has already lost it.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    lastHolder = nil
    focusWatch = window?.observe(\.firstResponder, options: [.initial, .new]) {
      [weak self] window, _ in
      MainActor.assumeIsolated { self?.focusMoved(in: window) }
    }
  }

  private func focusMoved(in window: NSWindow) {
    guard let holder = window.firstResponder, holder !== window else { return }
    guard (holder as? NSView)?.isDescendant(of: self) == true else {
      // A text field types through an editor the window lends it; the field is what lasts.
      let editor = (holder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate : nil }
      lastHolder = (editor as? NSResponder) ?? holder
      return
    }
    guard let lastHolder, !Self.isAskedFor(NSApp.currentEvent) else { return }
    DispatchQueue.main.async { [weak self, weak lastHolder] in
      guard let self, let lastHolder, let window = self.window,
        (window.firstResponder as? NSView)?.isDescendant(of: self) == true
      else { return }
      window.makeFirstResponder(lastHolder)
    }
  }

  static func isAskedFor(_ event: NSEvent?) -> Bool {
    switch event?.type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown: return true
    case .keyDown: return event?.keyCode == 48
    default: return false
    }
  }

  override func mouseDown(with event: NSEvent) {
    onClicked?()
    super.mouseDown(with: event)
  }
}

/// Owns the live pages, as `TerminalSurfaceStore` owns terminals: a page keeps its place and
/// what was typed in it while another tab or loop is on screen.
@MainActor
final class SideBrowserStore {
  static let shared = SideBrowserStore()
  static let capacity = 6

  private var pages: [UUID: SideBrowserPage] = [:]
  /// Least recently shown first.
  private var order: [UUID] = []

  /// The page of a tab, made and sent to `url` the first time it is asked for.
  func page(for id: UUID, projectPath: String, url: String?, pictures: URL) -> SideBrowserPage {
    order.removeAll { $0 == id }
    order.append(id)
    if let page = pages[id] { return page }
    let page = SideBrowserPage(dataStore: Self.dataStore(for: projectPath), pictures: pictures)
    pages[id] = page
    if let url = url.flatMap(URL.init(string:)), SideBrowserAddress.mayOpen(url) { page.open(url) }
    evict()
    return page
  }

  /// A file a person opened as a page. It shares no cookies or sign-ins with any other page.
  func page(for id: UUID, file path: String, pictures: URL) -> SideBrowserPage {
    order.removeAll { $0 == id }
    order.append(id)
    if let page = pages[id] { return page }
    let page = SideBrowserPage(dataStore: .nonPersistent(), pictures: pictures)
    pages[id] = page
    page.openFile(path)
    evict()
    return page
  }

  func retire(_ ids: [UUID]) {
    for id in ids {
      order.removeAll { $0 == id }
      guard let page = pages.removeValue(forKey: id) else { continue }
      if page.webView.window?.firstResponder === page.webView {
        page.webView.window?.makeFirstResponder(nil)
      }
      page.webView.stopLoading()
      page.webView.removeFromSuperview()
    }
  }

  var liveIDs: Set<UUID> { Set(pages.keys) }

  private func evict() {
    while pages.count > Self.capacity,
      let oldest = order.dropLast().first(where: { pages[$0]?.webView.window == nil })
    {
      retire([oldest])
    }
  }

  /// A store of its own for each project: cookies do not tell local ports apart, so one shared
  /// store would sign one project's server in with another's.
  static func dataStore(for projectPath: String) -> WKWebsiteDataStore {
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
      return .nonPersistent()
    }
    return WKWebsiteDataStore(forIdentifier: identifier(for: projectPath))
  }

  static func identifier(for projectPath: String) -> UUID {
    let bytes = Array(SHA256.hash(data: Data("side-browser:\(projectPath)".utf8)).prefix(16))
    return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
  }
}

struct SideBrowserClient: Sendable {
  var retire: @Sendable ([UUID]) -> Void
}

extension SideBrowserClient: DependencyKey {
  static let liveValue = SideBrowserClient { ids in
    guard !ids.isEmpty else { return }
    DispatchQueue.main.async {
      MainActor.assumeIsolated { SideBrowserStore.shared.retire(ids) }
    }
  }
  static let testValue = SideBrowserClient { _ in }
}

extension DependencyValues {
  var sideBrowserClient: SideBrowserClient {
    get { self[SideBrowserClient.self] }
    set { self[SideBrowserClient.self] = newValue }
  }
}

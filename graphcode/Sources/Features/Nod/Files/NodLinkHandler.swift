import AppKit
import SwiftUI

/// Something to open in the panel beside the chat.
enum NodLinkTarget: Equatable, Sendable {
  case page(URL)
  case file(path: String, lines: ClosedRange<Int>?, section: String?)
  case folder(String)
  case search(String)
  /// `nil` shows every change.
  case diff(String?)
  case loop(URL)
}

/// Asked before anything opens.
enum NodLinkQuestion: Equatable {
  case misleading(says: String, URL)
  case outside(NodFoundFile, inEditor: Bool)
  case missing(NodFoundFile)
}

/// What a click, a right click or a rest of the pointer does on a file or link in the chat.
@MainActor
final class NodLinkHandler {
  var facts = NodFileFacts()
  /// Every file this chat changed, looked up when something is pressed.
  var changes: () -> [NodFileChange] = { [] }
  var show: (NodLinkTarget) -> Void = { _ in }
  var ask: (NodLinkQuestion) -> Void = { _ in }
  var showPicture: (NodPicture) -> Void = { _ in }
  var goToHeading: (String) -> Void = { _ in }
  var addToMessage: (String) -> Void = { _ in }

  /// Set where selected text can become a quote in the message box.
  var quote: ((String) -> Void)?

  private var hover: DispatchWorkItem?
  private var card: NSPopover?
  private var hovered: String?

  func open(_ address: String) {
    open(address, elsewhere: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
  }

  func open(_ address: String, elsewhere: Bool) {
    closeCard()
    guard let link = NodLink(address) else { return }
    facts.changes = changes()
    switch link {
    case .web(let url): elsewhere ? NodEditor.openOutside(url) : show(.page(url))
    case .mail(let url): NodEditor.openOutside(url)
    case .app(let url): show(.loop(url))
    case .heading(let name): goToHeading(name)
    case .misleading(let says, let url): ask(.misleading(says: says, url))
    case .file(let reference):
      if let file = facts.find(reference) {
        open(file, elsewhere: elsewhere)
      } else {
        ask(
          .missing(
            NodFoundFile(
              path: reference.path, shown: reference.name, kind: .code, place: .missing)))
      }
    }
  }

  func open(_ file: NodFoundFile, elsewhere: Bool, isAllowed: Bool = false) {
    switch file.place {
    case .missing:
      ask(.missing(file))
      return
    case .outside where !isAllowed:
      ask(.outside(file, inEditor: elsewhere))
      return
    default: break
    }
    switch file.kind {
    case .folder:
      elsewhere ? NodEditor.reveal(file.url) : show(.folder(file.path))
    case .image:
      if elsewhere {
        NodEditor.preview(file.url)
      } else {
        showPicture(NodPicture(file: file))
      }
    case .code, .document:
      if elsewhere {
        NodEditor.open(file.url, line: file.lines?.lowerBound)
      } else if let change = file.change, !change.isNew, file.lines == nil, file.section == nil {
        show(.diff(change.path))
      } else {
        show(.file(path: file.path, lines: file.lines, section: file.section))
      }
    }
  }

  // MARK: Right click

  func menu(for address: String) -> NSMenu? {
    guard let link = NodLink(address) else { return nil }
    let menu = NSMenu()
    menu.autoenablesItems = false
    func add(_ title: String, _ action: @escaping () -> Void) {
      menu.addItem(NodMenuItem(title: title, run: action))
    }
    switch link {
    case .web(let url):
      add("Open Here") { [self] in show(.page(url)) }
      add("Open in \(NodEditor.browserName)") { NodEditor.openOutside(url) }
      menu.addItem(.separator())
      add("Copy Link") { NodClipboard.copy(url.absoluteString) }
    case .misleading(let says, let url):
      add("Open \(url.host() ?? "Link")…") { [self] in ask(.misleading(says: says, url)) }
      add("Copy Link") { NodClipboard.copy(url.absoluteString) }
    case .mail(let url):
      add("Write a Message") { NodEditor.openOutside(url) }
      add("Copy Address") {
        NodClipboard.copy(url.absoluteString.replacingOccurrences(of: "mailto:", with: ""))
      }
    case .app(let url):
      add("Open Loop") { [self] in show(.loop(url)) }
      add("Copy Link") { NodClipboard.copy(url.absoluteString) }
    case .heading: return nil
    case .file(let reference):
      guard let file = facts.find(reference) else { return nil }
      fileMenu(file, menu, add)
    }
    return menu
  }

  private func fileMenu(
    _ file: NodFoundFile, _ menu: NSMenu, _ add: (String, @escaping () -> Void) -> Void
  ) {
    let path = facts.inProject(file.path) ?? file.path
    guard file.place != .missing else {
      add("Look for It") { [self] in show(.search(file.name)) }
      add("Copy Path") { NodClipboard.copy(path) }
      return
    }
    add("Open") { [self] in open(file, elsewhere: false) }
    switch file.kind {
    case .folder: add("Open in Finder") { [self] in open(file, elsewhere: true) }
    case .image: add("Open in Preview") { [self] in open(file, elsewhere: true) }
    default: add("Open in Your Editor") { [self] in open(file, elsewhere: true) }
    }
    menu.addItem(.separator())
    add("Copy Path") { NodClipboard.copy(path) }
    if file.kind == .folder { return }
    if file.kind == .image {
      add("Copy Image") { NodEditor.copyPicture(file.url) }
      add("Save As…") { NodEditor.save(file.url) }
    }
    if file.kind == .document, file.place == .project {
      add("Copy as Markdown") {
        if let text = try? String(contentsOf: file.url, encoding: .utf8) {
          NodClipboard.copy(text)
        }
      }
    }
    add("Reveal in Finder") { NodEditor.reveal(file.url) }
    menu.addItem(.separator())
    add("Add to Message") { [self] in addToMessage("`\(path)\(Self.lines(file))`") }
  }

  static func lines(_ file: NodFoundFile) -> String {
    NodFileReference(path: file.path, lines: file.lines).lineLabel ?? ""
  }

  // MARK: Resting on a link

  /// Half a second on the same file or link shows a look at it. Moving away closes it.
  func rest(on address: String?, at rect: NSRect, in view: NSView) {
    guard address != hovered else { return }
    hovered = address
    hover?.cancel()
    closeCard()
    guard let address, NSEvent.pressedMouseButtons == 0 else { return }
    let work = DispatchWorkItem { [weak self, weak view] in
      MainActor.assumeIsolated {
        guard let self, let view, view.window != nil, self.hovered == address,
          let content = self.look(at: address)
        else { return }
        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .semitransient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = NSHostingController(rootView: content)
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
        self.card = popover
      }
    }
    hover = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  /// The pointer may go into the card to press something there.
  func leave(_ view: NSView) {
    hover?.cancel()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        if let window = self.card?.contentViewController?.view.window,
          window.frame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
        {
          return
        }
        self.hovered = nil
        self.closeCard()
      }
    }
  }

  /// The two things to do with words selected in a file.
  func offer(_ text: String, at rect: NSRect, in view: NSView) {
    guard let quote, !text.allSatisfy(\.isWhitespace) else { return }
    closeCard()
    let popover = NSPopover()
    popover.animates = false
    popover.behavior = .transient
    popover.appearance = NSAppearance(named: .darkAqua)
    popover.contentViewController = NSHostingController(
      rootView: NodSelectionOffer(
        onQuote: { [weak self] in
          self?.closeCard()
          quote(text)
        },
        onCopy: { [weak self] in
          self?.closeCard()
          NodClipboard.copy(text)
        }))
    popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    card = popover
  }

  private func closeCard() {
    card?.close()
    card = nil
  }

  func look(at address: String) -> AnyView? {
    switch NodLink(address) {
    case .web(let url)?, .misleading(_, let url)?:
      return AnyView(
        NodLinkLook(
          url: url, isMisleading: NodLinkText.misleading(address) != nil,
          onOpen: { [self] in open(address, elsewhere: false) },
          onOutside: { [self] in
            closeCard()
            NodEditor.openOutside(url)
          }))
    case .file(let reference)?:
      guard let file = facts.find(reference), file.place == .project,
        file.kind == .code || file.kind == .document
      else { return nil }
      return AnyView(
        NodFileLook(
          file: file, folder: folder(of: file),
          excerpt: NodExcerpt(path: file.path, around: file.lines),
          onOpen: { [self] in open(file, elsewhere: false) },
          onEditor: { [self] in open(file, elsewhere: true) },
          onAdd: { [self] in
            closeCard()
            addToMessage("`\(facts.inProject(file.path) ?? file.path)\(Self.lines(file))`")
          }))
    default: return nil
    }
  }

  func folder(of file: NodFoundFile) -> String {
    let path = facts.inProject(file.path) ?? file.path
    return ((path as NSString).deletingLastPathComponent as NSString).pathComponents.suffix(2)
      .joined(separator: "/")
  }
}

private final class NodMenuItem: NSMenuItem {
  private let run: () -> Void

  init(title: String, run: @escaping () -> Void) {
    self.run = run
    super.init(title: title, action: #selector(chosen), keyEquivalent: "")
    target = self
  }

  required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

  @objc private func chosen() { run() }
}

/// The programs outside GraphCode that a file or link can go to.
@MainActor
enum NodEditor {
  static var browserName: String {
    guard let url = URL(string: "https://graphcode.app"),
      let app = NSWorkspace.shared.urlForApplication(toOpen: url)
    else { return "Your Browser" }
    return app.deletingPathExtension().lastPathComponent
  }

  static func openOutside(_ url: URL) { NSWorkspace.shared.open(url) }

  static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

  static func preview(_ url: URL) {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview")
    else { return openOutside(url) }
    NSWorkspace.shared.open(
      [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
  }

  /// Editors whose own links open a file at a line.
  private static let schemes = [
    "com.microsoft.VSCode": "vscode", "com.microsoft.VSCodeInsiders": "vscode-insiders",
    "com.todesktop.230313mzl4w4u92": "cursor", "dev.zed.Zed": "zed",
    "com.exafunction.windsurf": "windsurf",
  ]

  static func open(_ url: URL, line: Int?) {
    if let line, let link = link(url, line: line, editor: editor(for: url)) {
      NSWorkspace.shared.open(link)
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  private static func editor(for url: URL) -> String? {
    NSWorkspace.shared.urlForApplication(toOpen: url).flatMap {
      Bundle(url: $0)?.bundleIdentifier
    }
  }

  static func link(_ url: URL, line: Int, editor: String?) -> URL? {
    guard let scheme = editor.flatMap({ schemes[$0] }) else { return nil }
    return URL(string: "\(scheme)://file\(url.path(percentEncoded: true)):\(line)")
  }

  static func copyPicture(_ url: URL) {
    guard let image = NSImage(contentsOf: url) else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([image])
  }

  static func save(_ url: URL) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = url.lastPathComponent
    guard panel.runModal() == .OK, let target = panel.url else { return }
    try? Data(contentsOf: url).write(to: target)
  }
}

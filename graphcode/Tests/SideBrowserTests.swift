import AppKit
import Foundation
import Testing
import WebKit

@testable import graphcode

@MainActor
@Suite(.serialized)
struct SideBrowserTests {
  @Test
  func readsWhatPeopleType() {
    let cases = [
      ("3000", "http://localhost:3000"), ("localhost:5173/a?b=1", "http://localhost:5173/a?b=1"),
      ("127.0.0.1:80", "http://127.0.0.1:80"), ("example.com/x", "https://example.com/x"),
      ("http://example.com", "http://example.com"), (" app.localhost:1 ", "http://app.localhost:1"),
    ]
    for (typed, address) in cases {
      #expect(SideBrowserAddress.url(from: typed)?.absoluteString == address, "\(typed)")
    }
    for typed in [
      "", "hello", "two words", "javascript:alert(1)", "file:///etc/passwd", "ftp://a.b",
    ] {
      #expect(SideBrowserAddress.url(from: typed) == nil, "\(typed)")
    }
  }

  @Test
  func keepsNothingPrivateInASavedAddress() throws {
    let site = try #require(URL(string: "https://me:pw@example.com/a?token=1#x"))
    #expect(SideBrowserAddress.storable(site) == "https://example.com/a")
    let local = try #require(URL(string: "http://localhost:3000/a?tab=2"))
    #expect(SideBrowserAddress.storable(local) == "http://localhost:3000/a?tab=2")
  }

  @Test
  func findsServersNewestFirst() {
    #expect(
      SideBrowserAddress.localServers(in: [
        "old http://localhost:3000/", "ready on http://0.0.0.0:8080 and http://localhost:3000",
        "see https://example.com:443",
      ]) == ["http://localhost:3000", "http://localhost:8080"])
  }

  @Test
  func projectsDoNotShareCookies() {
    #expect(SideBrowserStore.identifier(for: "/a") == SideBrowserStore.identifier(for: "/a"))
    #expect(SideBrowserStore.identifier(for: "/a") != SideBrowserStore.identifier(for: "/b"))
  }

  private func until(_ what: String, _ holds: () async -> Bool) async throws {
    for _ in 0..<200 {
      if await holds() { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("timed out: \(what)")
  }

  private func page(_ html: String) async throws -> (SideBrowserPage, NSWindow) {
    let pictures = FileManager.default.temporaryDirectory
      .appendingPathComponent("side-pages-\(UUID())", isDirectory: true)
    let page = SideBrowserPage(dataStore: .nonPersistent(), pictures: pictures)
    let window = NSWindow(
      contentRect: CGRect(x: -3000, y: -3000, width: 400, height: 300), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // The closing animation holds a thread for as long as the display is off.
    window.animationBehavior = .none
    page.webView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    window.contentView?.addSubview(page.webView)
    // A page in no visible window is not sent clicks. This one is off every screen.
    window.orderFrontRegardless()
    page.webView.loadHTMLString(html, baseURL: URL(string: "http://localhost:3000/"))
    // The empty page before this one is "complete" too.
    try await until("loaded") {
      (try? await page.webView.evaluateJavaScript(
        "document.readyState === 'complete' && document.querySelector('[id]') !== null")) as? Bool
        == true
    }
    return (page, window)
  }

  @Test
  func pickingSendsTheElementAndNotThePagesClick() async throws {
    let (page, window) = try await page(
      """
      <body style="margin:0"><button id="pay" data-token="s3cret" onclick="window.hit=1"
      style="position:absolute;left:0;top:0;width:200px;height:100px">Pay  now</button>
      """)
    defer { window.close() }
    var picked: SideBrowserPick?
    page.onPicked = { picked = $0 }
    page.togglePicking()
    #expect(page.isPicking)
    try await until("ready to pick") {
      (try? await page.webView.evaluateJavaScript(
        "document.documentElement.lastElementChild.style.zIndex")) as? String == "2147483647"
    }

    let place = page.webView.convert(NSPoint(x: 50, y: 50), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: place, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
      if type == .leftMouseDown {
        page.webView.mouseDown(with: event)
      } else {
        page.webView.mouseUp(with: event)
      }
    }
    try await until("picked") { page.picked != nil }
    #expect(picked == nil, "it waits for the person's words")
    #expect(page.picked?.area == CGRect(x: 0, y: 0, width: 200, height: 100))
    page.addPicked(" Make it wider ")
    #expect(page.picked == nil)
    let pick = try #require(picked)
    #expect(pick.note == "Make it wider")
    #expect(pick.selector == "#pay")
    #expect(pick.text == "Pay now")
    #expect(pick.url == "http://localhost:3000/")
    #expect(!pick.html.contains("s3cret"))
    #expect(pick.imagePath.map(FileManager.default.fileExists(atPath:)) == true)
    #expect(!page.isPicking)
    #expect(try await page.webView.evaluateJavaScript("window.hit ?? 0") as? Int == 0)
  }

  @Test
  func aPageCannotTakeTheKeyboardFromTheChat() async throws {
    let (page, window) = try await page("<input id=a>")
    defer { window.close() }
    let composer = NSTextView(frame: CGRect(x: 0, y: 0, width: 50, height: 20))
    window.contentView?.addSubview(composer)
    #expect(window.makeFirstResponder(composer))
    #expect(window.makeFirstResponder(page.webView))
    try await until("given back") { window.firstResponder === composer }
    #expect(window.firstResponder === composer)
  }
}

import Foundation

/// `graphcode://loop/<id>/message/<id>`: a place in a chat, or a loop when it names no
/// message. Copied from a message, and followed when it is pressed in a chat.
struct NodMessageLink: Equatable {
  var loop: UUID
  var message: String?

  init(loop: UUID, message: String? = nil) {
    self.loop = loop
    self.message = message
  }

  init?(_ url: URL) {
    let parts = url.pathComponents.filter { $0 != "/" }
    guard url.scheme == "graphcode", url.host() == "loop", let first = parts.first,
      let loop = UUID(uuidString: first)
    else { return nil }
    self.loop = loop
    message = parts.count == 3 && parts[1] == "message" ? parts[2] : nil
  }

  var address: String {
    "graphcode://loop/\(loop.uuidString)"
      + (message.map {
        "/message/" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0)
      } ?? "")
  }
}

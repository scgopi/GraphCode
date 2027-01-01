import GraphcodeKit
import MailroomKit

/// What the rail needs to know about the board without building a view to find out.
enum MailroomPresentation {
  /// Whether this graph's board has anything to show. Absent while empty, for the
  /// reason the whole rail is absent while empty: a panel that is permanently blank
  /// teaches people to stop looking at the one beside it.
  ///
  /// The gate is the same bit the daemon enforces, read by the caller rather than here
  /// so the render path never touches the settings file.
  static func hasContent(graph: LoopGraph, enabled: Bool) -> Bool {
    enabled && !graph.mailroom.isEmpty
  }

  /// Everything somebody wrote, newest last — the direction the summary and the
  /// terminal beside it already run. Notices to the room and the loop-to-loop letters
  /// mirrored from `node send` and payload-carrying edges, which are the same act: a
  /// loop chose those words for somebody to read.
  ///
  /// The split used to be `kind`, and `kind` is a budget — which put a root-cause
  /// correction between two loops in the one place on the board nobody reads (#273).
  static func posts(in graph: LoopGraph) -> [MailroomPost] {
    graph.mailroom.filter(\.wasWritten)
  }

  /// The bookkeeping half of the mirrored traffic: a handoff that carried no payload,
  /// an edge whose whole message is that the upstream finished. That two loops spoke is
  /// all a reader needs from these, so they roll up rather than take a row each.
  static func receipts(in graph: LoopGraph) -> [MailroomPost] {
    graph.mailroom.filter { !$0.wasWritten }
  }

  /// How many messages have a dot: those newer than the last visit that were not opened since.
  /// Receipts never have one, and neither has what the person wrote.
  static func unreadCount(
    graph: LoopGraph, seenPostID: Int?, opened: Set<Int> = []
  ) -> Int {
    Mailroom.unread(in: posts(in: graph), since: seenPostID).count {
      !opened.contains($0.id) && !($0.authorID == nil && $0.author == SidebarMessage.person)
    }
  }
}

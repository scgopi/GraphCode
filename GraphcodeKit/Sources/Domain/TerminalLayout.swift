import Foundation
import IdentifiedCollections

/// Which zmx session backs one terminal surface, and what it launches — see
/// docs/07-roadmap.md's per-loop terminal workspace follow-up. `id` doubles as the
/// zmx session name's unique suffix (`"graphcode-\(id.uuidString)"`), so there's no
/// separate identity to keep in sync.
public struct SurfaceRef: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  /// True only for a loop's original surface — its actual Claude Code agent session.
  /// Every surface added afterward (a new tab, a split) starts a plain shell instead;
  /// the human decides what to run there.
  public var launchesClaudeCode: Bool

  public init(id: UUID, launchesClaudeCode: Bool) {
    self.id = id
    self.launchesClaudeCode = launchesClaudeCode
  }

  public var zmxSessionName: String { "graphcode-\(id.uuidString)" }

  public static let zmxSessionPrefix = "graphcode-"

  /// Which node a `zmx` session name belongs to — the inverse of `zmxSessionName`.
  ///
  /// This is what lets a running loop identify *itself*: `zmx` injects `ZMX_SESSION` into
  /// every session's environment, and graphcode names its sessions after the node id. So
  /// the `graphcode` CLI, invoked from inside a loop, can work out which loop invoked it
  /// without the agent being told to pass anything.
  public static func nodeID(fromZmxSessionName name: String) -> UUID? {
    guard name.hasPrefix(zmxSessionPrefix) else { return nil }
    return UUID(uuidString: String(name.dropFirst(zmxSessionPrefix.count)))
  }
}

public enum SplitDirection: Codable, Equatable, Sendable {
  case horizontal
  case vertical
}

/// How one tab's panes are arranged: a leaf is a single terminal, a split is two or more
/// children laid out along one axis, and a child may itself be a split.
///
/// A tab used to hold a `primary` and one optional `secondary`, which is why ⌘D worked
/// exactly once per tab and then went quiet. Recursion is what a terminal's split actually
/// is — splitting a pane replaces *that pane* with a row of two, wherever it sits — and it
/// is what lets ⌘D, ⌘⇧D, ⌘D again build the layout you asked for instead of the first
/// third of it.
public indirect enum SplitNode: Equatable, Sendable {
  case leaf(SurfaceRef)
  /// Always two or more children — `removing(_:)` collapses a container the moment it
  /// would be left with one, so "a split with a single pane in it" never exists.
  case split(direction: SplitDirection, children: [SplitNode])
}

extension SplitNode {
  /// Every pane in this subtree, in the order they appear on screen (left to right, top to
  /// bottom). That ordering is what makes "focus the pane that took over the space" a
  /// plain index step after a close.
  public var surfaces: [SurfaceRef] {
    switch self {
    case .leaf(let surface): [surface]
    case .split(_, let children): children.flatMap(\.surfaces)
    }
  }

  /// This subtree's first pane. Non-optional because a node always bottoms out in a leaf —
  /// which is what lets `TabLayout.primary` stay non-optional too.
  public var firstSurface: SurfaceRef {
    switch self {
    case .leaf(let surface): surface
    case .split(_, let children): children[0].firstSurface
    }
  }

  /// Whether this tab is showing more than one pane.
  public var isSplit: Bool {
    if case .split = self { true } else { false }
  }

  /// Splits the pane named by `targetID`, putting `addition` immediately after it. Returns
  /// the tree unchanged if no pane here has that id.
  public func splitting(
    _ targetID: UUID, with addition: SurfaceRef, direction: SplitDirection
  ) -> SplitNode {
    switch self {
    case .leaf(let surface):
      guard surface.id == targetID else { return self }
      return .split(direction: direction, children: [.leaf(surface), .leaf(addition)])

    case .split(let existing, let children):
      // A pane split again along the axis it already sits on joins its siblings instead of
      // nesting inside its own half of the row. That is what makes ⌘D three times give
      // three equal panes rather than 1/2, 1/4, 1/4 — and it's why no split ever ends up
      // directly inside another of the same direction.
      if existing == direction,
        let index = children.firstIndex(where: { $0.leafSurfaceID == targetID })
      {
        var siblings = children
        siblings.insert(.leaf(addition), at: index + 1)
        return .split(direction: existing, children: siblings)
      }
      return .split(
        direction: existing,
        children: children.map { $0.splitting(targetID, with: addition, direction: direction) })
    }
  }

  /// Drops one pane. `nil` means the tree was just that pane — the caller's tab has nothing
  /// left to show and should close.
  public func removing(_ surfaceID: UUID) -> SplitNode? {
    switch self {
    case .leaf(let surface):
      return surface.id == surfaceID ? nil : self

    case .split(let direction, let children):
      let remaining = children.compactMap { $0.removing(surfaceID) }
      guard let survivor = remaining.first else { return nil }
      // Down to one child, a container stops being a split: the survivor takes the whole
      // space the row occupied, however deep it was nested.
      guard remaining.count > 1 else { return survivor }
      return .split(direction: direction, children: remaining)
    }
  }

  /// This node's own surface, if it is a leaf — how a container recognises which of its
  /// direct children is the pane being split.
  private var leafSurfaceID: UUID? {
    if case .leaf(let surface) = self { surface.id } else { nil }
  }
}

extension SplitNode: Identifiable {
  /// A node is identified by its first pane, which is unique across the whole tree (surface
  /// ids are) and stable for as long as that pane exists. `ForEach` needs sibling rows to
  /// be told apart by something that isn't their index, so removing a pane doesn't look
  /// like every pane after it changing into its neighbour.
  public var id: UUID { firstSurface.id }
}

extension SplitNode: Codable {
  private enum CodingKeys: String, CodingKey {
    case surface
    case direction
    case children
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let surface = try container.decodeIfPresent(SurfaceRef.self, forKey: .surface) {
      self = .leaf(surface)
      return
    }
    self = .split(
      direction: try container.decode(SplitDirection.self, forKey: .direction),
      children: try container.decode([SplitNode].self, forKey: .children))
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .leaf(let surface):
      try container.encode(surface, forKey: .surface)
    case .split(let direction, let children):
      try container.encode(direction, forKey: .direction)
      try container.encode(children, forKey: .children)
    }
  }
}

/// One tab in a loop's terminal workspace, and the panes it is showing.
public struct TabLayout: Equatable, Sendable, Identifiable {
  public var id: UUID
  /// This tab's panes — a lone leaf until the first split, a tree of any depth after that.
  public var root: SplitNode

  /// Which of this tab's panes has the keyboard.
  ///
  /// A split tab has several live terminals and only one of them can be typed into, so
  /// something has to say which — and it has to be *this*, not AppKit's first responder.
  /// Both are real, and when they disagree you get the failure this fixes: every pane
  /// drawing a filled cursor, with no way to tell which one your keystrokes are going to.
  /// It is also which pane ⌘D splits, so a third pane lands beside the one you were
  /// working in rather than always beside the first. The view
  /// derives everything from this value (cursor, dimming, first responder), so there is
  /// one answer rather than two that have to be kept in step.
  ///
  /// Optional because it is also the "not decided yet" state: a layout persisted before
  /// this existed decodes with no value, and nothing should be dimmed until a pane has
  /// actually been chosen. Read it through `focusedSurface`, which resolves both that case
  /// and an id left pointing at a pane that has since been closed.
  public var focusedSurfaceID: UUID?

  /// Set for a tab that shows a Nod chat of its own instead of terminals. Its one pane has the
  /// chat's id and no zmx session. `TerminalLayout` saves it apart from the tabs with terminals.
  public var chat: SidePanelTab?

  public init(chat: SidePanelTab) {
    self.init(id: chat.id, primary: SurfaceRef(id: chat.id, launchesClaudeCode: false))
    self.chat = chat
  }

  public init(id: UUID = UUID(), root: SplitNode, focusedSurfaceID: UUID? = nil) {
    self.id = id
    self.root = root
    self.focusedSurfaceID = focusedSurfaceID
  }

  /// A tab that starts as a single pane, which is how every tab starts.
  public init(id: UUID = UUID(), primary: SurfaceRef, focusedSurfaceID: UUID? = nil) {
    self.init(id: id, root: .leaf(primary), focusedSurfaceID: focusedSurfaceID)
  }

  /// This tab's first pane — for the tab a loop was opened in, its Claude Code session.
  /// Splitting and closing rearrange the tree around it, so this is a position rather than
  /// a fixed surface: whatever is leftmost/topmost now.
  public var primary: SurfaceRef { root.firstSurface }

  /// Every pane in this tab, in on-screen order.
  public var surfaces: [SurfaceRef] { root.surfaces }

  /// Whether this tab is showing more than one pane.
  public var isSplit: Bool { root.isSplit }

  /// The pane with the keyboard, falling back to `primary`.
  ///
  /// Self-healing rather than trusting the stored id: closing a pane can leave
  /// `focusedSurfaceID` naming one that no longer exists — which would leave *no* pane
  /// focused, so the tab would take no keystrokes at all. Resolving against the panes that
  /// are actually here means the worst case is focus landing on `primary`, never nowhere.
  public var focusedSurface: SurfaceRef {
    guard let focusedSurfaceID,
      let focused = surfaces.first(where: { $0.id == focusedSurfaceID })
    else { return primary }
    return focused
  }
}

extension TabLayout: Codable {
  private enum CodingKeys: String, CodingKey {
    case id
    case root
    case focusedSurfaceID
    /// The pre-tree shape: one pane, one optional second, and the axis between them.
    case primary
    case secondary
    case splitDirection
  }

  /// Reads both shapes, because a layout persisted by an earlier build is on disk for
  /// anyone already using graphcode — and a tab that failed to decode is a tab whose
  /// terminals are still running with nothing on screen pointing at them.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    focusedSurfaceID = try container.decodeIfPresent(UUID.self, forKey: .focusedSurfaceID)

    if let root = try container.decodeIfPresent(SplitNode.self, forKey: .root) {
      self.root = root
      return
    }
    let primary = try container.decode(SurfaceRef.self, forKey: .primary)
    guard let secondary = try container.decodeIfPresent(SurfaceRef.self, forKey: .secondary)
    else {
      root = .leaf(primary)
      return
    }
    let direction =
      try container.decodeIfPresent(SplitDirection.self, forKey: .splitDirection) ?? .horizontal
    root = .split(direction: direction, children: [.leaf(primary), .leaf(secondary)])
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(root, forKey: .root)
    try container.encodeIfPresent(focusedSurfaceID, forKey: .focusedSurfaceID)
  }
}

/// One tab of the panel beside a loop's chat.
public struct SidePanelTab: Codable, Equatable, Sendable, Identifiable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    case files
    case browser
    case terminal
    case diff
    case chat
    /// The loop itself: what it is wired to, its summary and its board.
    case loop
    /// What a helper of the chat wrote. `url` is the helper's id.
    case helper
  }

  /// A terminal's zmx session, a side chat's state directory, a browser's live page.
  public var id: UUID
  public var kind: Kind
  /// Where a browser tab was last, without anything private in the address.
  public var url: String?
  public var title: String?
  /// When a side chat began, which is how much of the main chat it knows. `nil` for a chat that
  /// was started empty.
  public var startedAt: Date?
  /// When a side chat was last opened or closed.
  public var usedAt: Date?
  /// The main chat's turn that was newest when a side chat began.
  public var fromTurn: Int?
  /// How much was said in a side chat, as of when it was closed.
  public var messages: Int?
  public enum Work: String, Codable, Sendable {
    /// Closed in the middle of an answer, which goes on.
    case underWay
    /// Its runtime ended before the answer did.
    case cutShort
  }
  public var work: Work?

  public init(
    id: UUID = UUID(), kind: Kind, url: String? = nil, title: String? = nil,
    startedAt: Date? = nil, usedAt: Date? = nil, fromTurn: Int? = nil, messages: Int? = nil
  ) {
    self.id = id
    self.kind = kind
    self.url = url
    self.title = title
    self.startedAt = startedAt
    self.usedAt = usedAt
    self.fromTurn = fromTurn
    self.messages = messages
  }
}

/// A commit or pull request made from the Diff tab, and the turn it came after.
public struct NodGitNote: Codable, Equatable, Identifiable, Sendable {
  public enum Kind: String, Codable, Sendable { case commit, pullRequest }

  public var id: UUID
  public var kind: Kind
  public var turn: Int?
  public var at: Date
  public var files: Int
  public var branch: String
  public var isPushed: Bool
  public var title: String
  public var url: String?
  public var isDraft: Bool

  public init(
    id: UUID = UUID(), kind: Kind, turn: Int? = nil, at: Date, files: Int = 0,
    branch: String = "", isPushed: Bool = false, title: String = "", url: String? = nil,
    isDraft: Bool = false
  ) {
    self.id = id
    self.kind = kind
    self.turn = turn
    self.at = at
    self.files = files
    self.branch = branch
    self.isPushed = isPushed
    self.title = title
    self.url = url
    self.isDraft = isDraft
  }
}

/// The panel beside a loop's chat: a browser, a terminal, the diff and side chats, as tabs.
public struct SidePanel: Equatable, Sendable {
  public var tabs: [SidePanelTab]
  public var selectedTabID: UUID?
  public var isVisible: Bool
  /// `nil` until a drag sets it.
  public var width: Double?
  /// Side chats whose tab was closed. The conversation is kept, so it can be opened again.
  public var closedChats: [SidePanelTab]
  /// The side chat that shares the workspace with the main chat, while the panel is hidden.
  public var splitChat: SidePanelTab?
  /// What was committed from here, oldest first.
  public var gitNotes: [NodGitNote] = []
  /// How far the edge between the two chats is from the middle, to the left. `nil` is half.
  public var splitOffset: Double?

  public init(
    tabs: [SidePanelTab] = [], selectedTabID: UUID? = nil, isVisible: Bool = false,
    width: Double? = nil, closedChats: [SidePanelTab] = [], splitChat: SidePanelTab? = nil,
    splitOffset: Double? = nil
  ) {
    self.tabs = tabs
    self.selectedTabID = selectedTabID
    self.isVisible = isVisible
    self.width = width
    self.closedChats = closedChats
    self.splitChat = splitChat
    self.splitOffset = splitOffset
  }

  /// Every side chat that is open, wherever it is shown.
  public var openChats: [SidePanelTab] {
    tabs.filter { $0.kind == .chat } + (splitChat.map { [$0] } ?? [])
  }

  /// The side chat somebody used last, open or closed.
  public var latestChat: SidePanelTab? {
    (openChats.reversed() + closedChats).enumerated().max {
      let left = $0.element.usedAt ?? .distantPast
      let right = $1.element.usedAt ?? .distantPast
      return left == right ? $0.offset > $1.offset : left < right
    }?.element
  }

  public var selectedTab: SidePanelTab? {
    tabs.first { $0.id == selectedTabID } ?? tabs.first
  }

  public var terminals: [SurfaceRef] {
    tabs.filter { $0.kind == .terminal }.map { SurfaceRef(id: $0.id, launchesClaudeCode: false) }
  }
}

extension SidePanel: Codable {
  private enum CodingKeys: String, CodingKey {
    case tabs, selectedTabID, isVisible, width, closedChats, splitChat, splitOffset, gitNotes
  }

  /// A tab of a kind this build does not know is left out, and the rest are kept.
  private struct KnownTab: Decodable {
    let tab: SidePanelTab?
    init(from decoder: Decoder) throws { tab = try? SidePanelTab(from: decoder) }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      tabs: (try container.decodeIfPresent([KnownTab].self, forKey: .tabs) ?? [])
        .compactMap(\.tab),
      selectedTabID: try container.decodeIfPresent(UUID.self, forKey: .selectedTabID),
      isVisible: try container.decodeIfPresent(Bool.self, forKey: .isVisible) ?? false,
      width: try container.decodeIfPresent(Double.self, forKey: .width),
      closedChats: (try container.decodeIfPresent([KnownTab].self, forKey: .closedChats) ?? [])
        .compactMap(\.tab),
      splitChat: try container.decodeIfPresent(KnownTab.self, forKey: .splitChat)?.tab,
      splitOffset: try container.decodeIfPresent(Double.self, forKey: .splitOffset))
    gitNotes = (try? container.decodeIfPresent([NodGitNote].self, forKey: .gitNotes)) ?? []
  }
}

/// A loop's whole terminal workspace: its tabs, and which one is showing. Persisted by
/// `TerminalLayoutStore` so it looks exactly the same the next time this loop is
/// opened — including after the app quits, since every surface's actual content lives
/// in its own long-running `zmx` session, not in this layout.
public struct TerminalLayout: Equatable, Sendable {
  public var tabs: IdentifiedArrayOf<TabLayout>
  public var selectedTabID: UUID
  public var side = SidePanel()

  /// Every terminal of this workspace, the side panel's too: whatever has a zmx session.
  public var terminals: [SurfaceRef] {
    tabs.filter { $0.chat == nil }.flatMap(\.surfaces) + side.terminals
  }

  /// The chats that have a tab of their own, in the order of the tabs.
  public var chatTabs: [SidePanelTab] { tabs.compactMap(\.chat) }

  /// Every chat beside the main one, open or closed.
  public var chats: [SidePanelTab] { chatTabs + side.openChats + side.closedChats }

  /// The selected tab's focused pane — the one the keyboard is in, and the one ⌘W
  /// closes. `nil` only when there are no tabs, which the workspace never allows.
  public var focusedSurface: SurfaceRef? {
    tabs[id: selectedTabID]?.focusedSurface
  }

  public init(tabs: IdentifiedArrayOf<TabLayout>, selectedTabID: UUID) {
    self.tabs = tabs
    self.selectedTabID = selectedTabID
  }

  /// A brand-new loop's starting workspace: one tab, one surface, launching Claude
  /// Code — and that surface's id is the node's own id, not a fresh one, so it reuses
  /// exactly the zmx session name graphcode has always used for a loop's terminal.
  /// Already-running sessions from before per-loop workspaces existed aren't orphaned.
  public static func defaultLayout(forNode nodeID: UUID) -> TerminalLayout {
    let tab = TabLayout(primary: SurfaceRef(id: nodeID, launchesClaudeCode: true))
    return TerminalLayout(tabs: [tab], selectedTabID: tab.id)
  }

  /// The layout a node's workspace should open with: the saved one, with the node's own
  /// surface — the agent pane every layout starts with — put back at the front if the
  /// saved layout lost it. A tab (or split pane) can be closed like any other now, and a
  /// layout persisted without the agent surface would otherwise reopen a running loop as
  /// shells-only, with its live session attached to nothing on screen.
  ///
  /// Repaired rather than replaced: the shell tabs a saved layout carries have live zmx
  /// sessions of their own, and dropping them from the layout would not end those
  /// sessions — only hide them, which is the leak `killSessions` exists to close. The
  /// only layout thrown away is the one that was never saved.
  public static func opening(forNode nodeID: UUID, saved: TerminalLayout?) -> TerminalLayout {
    guard var layout = saved, !layout.tabs.isEmpty else { return .defaultLayout(forNode: nodeID) }
    guard !layout.tabs.contains(where: { tab in tab.surfaces.contains { $0.id == nodeID } })
    else { return layout }
    let agentTab = TabLayout(primary: SurfaceRef(id: nodeID, launchesClaudeCode: true))
    layout.tabs.insert(agentTab, at: 0)
    // A selection naming a tab that is still here is the human's and stays theirs; one
    // left dangling by whatever removed the agent tab lands on the tab just restored.
    if layout.tabs[id: layout.selectedTabID] == nil {
      layout.selectedTabID = agentTab.id
    }
    return layout
  }
}

extension TerminalLayout: Codable {
  private enum CodingKeys: String, CodingKey {
    case tabs, selectedTabID, side, chatTabs, selectedChatID
  }

  private struct PlacedChat: Codable {
    var place: Int
    var chat: SidePanelTab
  }

  private struct KnownChat: Decodable {
    let placed: PlacedChat?
    init(from decoder: Decoder) throws { placed = try? PlacedChat(from: decoder) }
  }

  /// The side panel's terminals are written among `tabs` as well. A build without the panel
  /// then shows them as shell tabs, and does not reap their sessions as nobody's.
  ///
  /// A chat in a tab must not be among `tabs`: a build that does not know it would start a shell
  /// in its place. Such a build finds it among the closed side chats instead.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    let sideTabs = side.terminals.map { TabLayout(id: $0.id, primary: $0) }
    let terminalTabs = tabs.filter { $0.chat == nil }
    try container.encode(Array(terminalTabs) + sideTabs, forKey: .tabs)

    let isChatSelected = tabs[id: selectedTabID]?.chat != nil
    let agentTab = terminalTabs.first { $0.surfaces.contains(where: \.launchesClaudeCode) }
    let otherTab = agentTab ?? terminalTabs.first
    try container.encode(
      isChatSelected ? otherTab?.id ?? selectedTabID : selectedTabID, forKey: .selectedTabID)

    var side = side
    side.closedChats = chatTabs.filter { $0.title != nil } + side.closedChats
    if side != SidePanel() { try container.encode(side, forKey: .side) }

    let placed = tabs.enumerated().compactMap { place, tab in
      tab.chat.map { PlacedChat(place: place, chat: $0) }
    }
    if !placed.isEmpty { try container.encode(placed, forKey: .chatTabs) }
    if isChatSelected { try container.encode(selectedTabID, forKey: .selectedChatID) }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    var side = (try? container.decodeIfPresent(SidePanel.self, forKey: .side)) ?? SidePanel()
    let sideTabs = Set(side.terminals.map(\.id))
    let saved = try container.decode([TabLayout].self, forKey: .tabs)
    var tabs = IdentifiedArray(
      saved.filter { !sideTabs.contains($0.id) }, uniquingIDsWith: { first, _ in first })
    let chats = ((try? container.decodeIfPresent([KnownChat].self, forKey: .chatTabs)) ?? [])
      .compactMap(\.placed)
    for placed in chats.sorted(by: { $0.place < $1.place }) {
      tabs.insert(TabLayout(chat: placed.chat), at: min(max(placed.place, 0), tabs.count))
    }
    let open = Set(chats.map(\.chat.id))
    side.closedChats.removeAll { open.contains($0.id) }

    var selected = try container.decode(UUID.self, forKey: .selectedTabID)
    if let chat = try? container.decodeIfPresent(UUID.self, forKey: .selectedChatID),
      tabs[id: chat] != nil
    {
      selected = chat
    }
    self.init(tabs: tabs, selectedTabID: selected)
    self.side = side
  }
}

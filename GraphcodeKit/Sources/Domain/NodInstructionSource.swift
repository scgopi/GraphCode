/// Whose instruction files Nod can send along with a chat, in the order it loads them.
/// `instructionSources` in NodRuntime/src/instructionChoice.ts is the same list.
public enum NodInstructionSource: String, CaseIterable, Sendable {
  case graphcode, claude, copilot, codex, gemini, project

  /// The provider whose chats alone get it.
  public var onlyWith: NodEngine? {
    switch self {
    case .codex: .codex
    case .gemini: .antigravity
    case .graphcode, .claude, .copilot, .project: nil
    }
  }
}

extension NodSettings {
  public func loads(_ source: NodInstructionSource) -> Bool {
    instructions[source.rawValue] != "off"
  }

  public mutating func setLoads(_ source: NodInstructionSource, _ isOn: Bool) {
    instructions[source.rawValue] = isOn ? nil : "off"
  }

  /// Without the words of a newer build, which may be anything.
  var knownInstructions: [String: String] {
    instructions.filter {
      NodInstructionSource(rawValue: $0.key) != nil && $0.value == "off"
    }
  }
}

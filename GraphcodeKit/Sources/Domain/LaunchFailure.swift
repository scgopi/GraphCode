/// Why the daemon stopped a loop whose session it could not start.
import Foundation

public struct LaunchFailure: Codable, Equatable, Sendable {
  public var executable: String
  public var backend: CLISessionBackendKind
  public var occurredAt: Date
  /// Set when the agent cannot run where the loop is, so there is nothing to install.
  public var reason: String?
  /// Set when the loop has a conversation that did not open, and that a restart tries again.
  public var keepsConversation: Bool?

  public init(
    executable: String, backend: CLISessionBackendKind, occurredAt: Date = Date(),
    reason: String? = nil, keepsConversation: Bool? = nil
  ) {
    self.executable = executable
    self.backend = backend
    self.occurredAt = occurredAt
    self.reason = reason
    self.keepsConversation = keepsConversation
  }

  public var title: String {
    if let reason { return reason }
    if executable == "zsh" {
      return "zsh is required and not on your PATH"
    }
    return "\(executable) is not on your PATH"
  }

  public var message: String {
    if keepsConversation == true {
      return "Its conversation is kept, and nothing was started in its place. Restart the loop to "
        + "try again."
    }
    if reason != nil {
      return "It was stopped instead of left looking as if it runs. To do this work here, make "
        + "a new loop with another agent."
    }
    if executable == "zsh" {
      return
        "GraphCode requires zsh to run loops, but no executable zsh was found at /bin/zsh or on "
        + "PATH. Install zsh and ensure it is on PATH, then restart the loop."
    }
    #if os(Windows)
      return
        "GraphCode couldn't find \(executable), the \(backend.displayName) command-line tool, "
        + "so the loop was stopped instead of left running without an agent. Install "
        + "\(backend.displayName), add the folder containing \(executable) to your user PATH, "
        + "then restart the loop."
    #else
      return
        "GraphCode couldn't find \(executable), the \(backend.displayName) command-line tool, so "
        + "the loop was stopped instead of left running without an agent. Loops start their "
        + "agent from a login shell (/bin/zsh -i -l): install \(backend.displayName), or add "
        + "the folder containing \(executable) to PATH in ~/.zshrc or ~/.zprofile, then "
        + "restart the loop."
    #endif
  }
}

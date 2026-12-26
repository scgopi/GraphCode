import ComposableArchitecture
import Foundation
import GraphcodeKit

extension HandoverState {
  /// What became of a person's wish to call a handover off. The daemon takes it without an
  /// answer, and it takes effect when the step under way ends.
  enum CallOff: Equatable {
    case asked
    /// Nothing was heard for a while. It may still take effect, and asking again does no harm.
    case unanswered
    case refused
  }
}

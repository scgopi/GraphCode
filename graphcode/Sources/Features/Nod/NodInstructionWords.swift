import Foundation
import GraphcodeKit

/// Which of the person's own files go along with a chat, and what is wrong with one.
enum NodInstructionWords {
  private static let mostNames = 4

  static func lines(_ files: [NodEvent.Instructions]) -> [String] {
    var names = files.filter { $0.isUnused != true }.map { name($0.path) }
    if names.count > mostNames {
      names = names.prefix(mostNames - 1) + ["\(names.count - mostNames + 1) more"]
    }
    let used = names.isEmpty ? [] : ["Uses your instructions: \(names.joined(separator: ", "))"]
    return used + files.compactMap { file in file.problem.map { "\(name(file.path)): \($0)" } }
  }

  /// The home folder may be one on another machine.
  static func name(_ path: String) -> String {
    path.replacingOccurrences(
      of: "^/(Users/[^/]+|home/[^/]+|root)(?=/)", with: "~", options: .regularExpression)
  }
}

import Foundation
import GraphcodeKit

/// Which of the person's own files go along with a chat, and what is wrong with one.
enum NodInstructionWords {
  private static let mostNames = 4
  private static let mostProblems = 4

  static func lines(_ files: [NodEvent.Instructions]) -> [String] {
    var names = files.filter { $0.isUnused != true }.map { name($0.path) }
    if names.count > mostNames {
      names = names.prefix(mostNames - 1) + ["\(names.count - mostNames + 1) more"]
    }
    let used = names.isEmpty ? [] : ["Uses your instructions: \(names.joined(separator: ", "))"]
    let problems = files.compactMap { file in file.problem.map { "\(name(file.path)): \($0)" } }
    guard problems.count > mostProblems else { return used + problems }
    return used + problems.prefix(mostProblems - 1)
      + ["\(problems.count - mostProblems + 1) more files are cut or left out."]
  }

  /// The home folder may be one on another machine.
  static func name(_ path: String) -> String {
    path.replacingOccurrences(
      of: "^/(Users/[^/]+|home/[^/]+|root)(?=/)", with: "~", options: .regularExpression)
  }
}

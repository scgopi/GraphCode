import Foundation

/// Copilot's models as the model menu shows them: Auto, the newest of each line, then the rest.
/// Only the three lines of a maker with the highest versions count as newest.
///
/// Only for looking at. Which model a loop starts on comes from `NodModelCatalog.models(for:)`,
/// whose order this leaves alone.
public struct NodCopilotMenu: Equatable, Sendable {
  private static let linesOfAMaker = 3

  public private(set) var auto: [NodModel] = []
  public private(set) var newest: [NodModel] = []
  public private(set) var older: [NodModel] = []

  public init(_ models: [NodModel]) {
    auto = models.filter { $0.id == "auto" }
    var lines: [[Release]] = []
    var places: [String: Int] = [:]
    for model in models where model.id != "auto" {
      let release = Release(model)
      if let place = places[release.line] {
        lines[place].append(release)
      } else {
        places[release.line] = lines.count
        lines.append([release])
      }
    }
    // `sorted` does not promise to keep equal ones in place, so the place is compared too.
    let sorted = lines.map { $0.sorted { $0.isNewer(than: $1) } }
      .enumerated().sorted {
        ($0.element[0].model.menuRank, $0.offset) < ($1.element[0].model.menuRank, $1.offset)
      }.map(\.element)
    let numbered = sorted.map { $0[0] }.enumerated().filter { !$0.element.version.isEmpty }
    let top = Dictionary(grouping: numbered, by: \.element.maker).values.flatMap { lines in
      lines.sorted {
        Release.compare($0.element.version, $1.element.version) ?? ($0.offset < $1.offset)
      }.prefix(Self.linesOfAMaker).map(\.element.line)
    }
    for line in sorted {
      let isNewest = top.contains(line[0].line)
      if isNewest { newest.append(line[0].model) }
      older += line.dropFirst(isNewest ? 1 : 0).map(\.model)
    }
  }

  /// `claude-opus-4.8-fast` is 4.8 of the line "claude opus". An id that says nothing of the kind
  /// is a line of its own.
  struct Release {
    let model: NodModel
    private(set) var line: String
    private(set) var version: [Int] = []
    /// The faster or unfinished form of a model that has a plain one.
    private(set) var isVariant = false
    /// A date or a build after the version.
    private var build: [Int] = []

    /// "gpt" of "gpt sol".
    var maker: Substring { line.prefix { $0 != " " } }

    init(_ model: NodModel) {
      self.model = model
      var words: [String] = []
      var isAfterVersion = false
      for word in model.id.lowercased().split(separator: "-") {
        let followsVersion = isAfterVersion
        isAfterVersion = false
        if ["fast", "preview"].contains(word) {
          isVariant = true
        } else if let (before, numbers, after) = Self.numbered(word) {
          if version.isEmpty {
            version = numbers
            words += [before, after].filter { !$0.isEmpty }
            isAfterVersion = after.isEmpty
          } else if !before.isEmpty || !after.isEmpty {
            words.append(String(word))
          } else if followsVersion, word.count <= 2 {
            version += numbers
            isAfterVersion = true
          } else {
            build += numbers
          }
        } else {
          words.append(String(word))
        }
      }
      line = words.joined(separator: " ")
    }

    /// `k2.7` is "k", 2.7 and nothing; `nil` for a word without a number.
    private static func numbered(_ word: Substring) -> (String, [Int], String)? {
      func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }
      guard let start = word.firstIndex(where: isDigit) else { return nil }
      let number = word[start...].prefix { isDigit($0) || $0 == "." }
      return (
        String(word[..<start]), number.split(separator: ".").compactMap { Int($0) },
        String(word[number.endIndex...])
      )
    }

    func isNewer(than other: Release) -> Bool {
      if let first = Self.compare(version, other.version) { return first }
      if isVariant != other.isVariant { return other.isVariant }
      return Self.compare(build, other.build) ?? false
    }

    /// 5.10 is after 5.9, and 5 is 5.0; `nil` when they are the same.
    fileprivate static func compare(_ one: [Int], _ other: [Int]) -> Bool? {
      for place in 0..<max(one.count, other.count) {
        let (left, right) = (
          place < one.count ? one[place] : 0, place < other.count ? other[place] : 0
        )
        if left != right { return left > right }
      }
      return nil
    }
  }
}

extension NodModel {
  /// Powerful, versatile, lightweight: as Copilot says, or else as the name says.
  fileprivate var menuRank: Int {
    switch category ?? tier {
    case .capable: 0
    case .standard: 1
    case .fast: 2
    }
  }
}

import Foundation
import GraphcodeKit

/// Where GraphCode keeps its settings. The same rule as `holdsOneOf` in NodRuntime, where a
/// provider's Auto stays on Ask in a project that holds one of these.
enum NodOwnFolders {
  static func lie(
    in project: String, home: String = NSHomeDirectory(),
    support: String = SupportDirectory.url.path
  ) -> Bool {
    guard let wanted = identity(project) else { return false }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
    let homes = names.filter {
      $0.lowercased() == ".graphcode" || $0.lowercased().hasPrefix(".graphcode-")
    }
    let own = [support] + homes.map { (home as NSString).appendingPathComponent($0) }
    let places = own.flatMap { folder in
      ["", "nod", "nod/codex", "nod/antigravity", "nod/claude"].map {
        (folder as NSString).appendingPathComponent($0)
      }
    }
    // A link in the project counts as well: who can change it decides where it leads.
    return places.contains { place in
      [place, real(place)].contains { above($0).contains { identity($0) == wanted } }
    }
  }

  private struct Identity: Equatable {
    var disk: dev_t
    var number: ino_t
  }

  private static func identity(_ path: String) -> Identity? {
    var found = stat()
    return stat(path, &found) == 0 ? Identity(disk: found.st_dev, number: found.st_ino) : nil
  }

  private static func real(_ path: String) -> String {
    guard let found = realpath(path, nil) else { return path }
    defer { free(found) }
    return String(cString: found)
  }

  private static func above(_ path: String) -> [String] {
    var each = path
    var all = [each]
    while each != "/", !each.isEmpty {
      each = (each as NSString).deletingLastPathComponent
      all.append(each)
    }
    return all
  }
}

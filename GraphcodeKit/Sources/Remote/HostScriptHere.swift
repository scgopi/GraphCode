import Foundation

extension HostSetupScript {
  /// Runs a verb on this machine instead of over ssh, for the host's own processes.
  ///
  /// The script works on `~/.graphcode` whatever this process uses, so it is refused to one
  /// that uses another folder: a test, or a second workspace.
  static func runHere(_ arguments: [String], limit: Duration) async -> HostSetupAnswer? {
    #if os(Windows)
      return nil
    #else
      let home = FileManager.default.homeDirectoryForCurrentUser
      guard
        SupportDirectory.url.resolvingSymlinksInPath().path
          == home.appendingPathComponent(".graphcode").resolvingSymlinksInPath().path
      else { return nil }
      let result = try? await FoundationProcessRunner().run(
        ProcessRequest(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", command(arguments)],
          standardInput: Data()),
        timeout: limit)
      return result.map { HostSetupAnswer($0.standardOutput) }
    #endif
  }
}

extension ProjectOwnership {
  /// The projects this machine owns by a record that reads without doubt.
  static func ownedByHost(in supportDirectory: URL) -> [ProjectOwnership] {
    let directory = directory(in: supportDirectory)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.sorted().compactMap { name in
      guard name.hasSuffix(".json"),
        let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
        let path = (try? JSONDecoder().decode(ProjectOwnership.self, from: data))?.path,
        let record = try? read(path: path, in: supportDirectory), record.owner == .host
      else { return nil }
      return record
    }
  }
}

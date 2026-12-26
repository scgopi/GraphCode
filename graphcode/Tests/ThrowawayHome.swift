import Foundation

struct NotThrowaway: Error {
  let path: String
}

/// `home`, or an error that fails the test when it is, or is inside, the real one: a test
/// must never write to the human's `~/.graphcode`.
func throwawayHome(_ home: URL) throws -> URL {
  let real = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
  let path = home.standardizedFileURL.resolvingSymlinksInPath().path
  guard path != real, !path.hasPrefix(real + "/") else { throw NotThrowaway(path: path) }
  return home
}

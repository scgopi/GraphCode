import Foundation

/// A host whose `zmx` is a script: it lists `listing`, and `run`/`attach` do `launch`.
final class ScriptedHost {
  let home: URL
  let nodeID = UUID()

  init() throws {
    home = FileManager.default.temporaryDirectory
      .appendingPathComponent("remote-restart-\(UUID().uuidString)", isDirectory: true)
    for path in ["bin", ".graphcode/sessions", ".graphcode/boots"] {
      try FileManager.default.createDirectory(
        at: home.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    try set(listing: "", launch: "exit 0")
  }

  deinit { try? FileManager.default.removeItem(at: home) }

  var name: String { "graphcode-\(nodeID.uuidString)" }
  var id: String? { read(".graphcode/sessions/\(nodeID.uuidString).id") }
  var launches: [String] {
    (read("launches") ?? "").split(separator: "\n").map(String.init)
  }

  func read(_ path: String) -> String? {
    try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)
  }

  func write(_ text: String, to path: String) throws {
    try text.write(
      to: home.appendingPathComponent(path), atomically: true, encoding: .utf8)
  }

  func bank(_ id: String) throws {
    try write(id, to: ".graphcode/sessions/\(nodeID.uuidString).id")
  }

  func set(listing: String, launch: String) throws {
    try write(listing, to: "listing")
    try write(
      """
      #!/bin/sh
      case $1 in
      ls) cat "$HOME/listing";;
      get) [ -e "$HOME/alive" ]; exit $?;;
      history) cat "$HOME/words" 2>/dev/null;;
      kill) echo kill >>"$HOME/launches"; : >"$HOME/listing";;
      run|attach) case "$*" in *--resume*) echo resume;; *) echo fresh;; esac >>"$HOME/launches"
        \(launch);;
      esac
      """, to: "bin/zmx")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755],
      ofItemAtPath: home.appendingPathComponent("bin/zmx").path)
  }

  var claims: [String] {
    (try? FileManager.default.contentsOfDirectory(
      atPath: home.appendingPathComponent(".graphcode/launching").path)) ?? []
  }

  /// `input` is typed once the script has said `question`: a shell started in between
  /// throws away what was typed before it. `script` can pass the end of its input on ahead
  /// of the input itself, so that comes last.
  func runInTerminal(
    _ script: String, input: Data = Data(), after question: String? = nil
  ) throws -> Int32 {
    try write(script, to: "script")
    let (process, stdin) = try start(
      "exec script -q /dev/null zsh -i -c \"$(cat \"$HOME/script\")\" >\"$HOME/said\"")
    if let question {
      for _ in 0..<200 where process.isRunning && read("said")?.contains(question) != true {
        Thread.sleep(forTimeInterval: 0.05)
      }
    }
    stdin.write(input + Data("\n".utf8))
    if question == nil { try stdin.close() }
    process.waitUntilExit()
    return process.terminationStatus
  }

  /// `zmx attach` runs what it was given, and the agent it reaches exits so.
  func setAgent(exitCode: Int) throws {
    try set(listing: "", launch: #"shift 2; "$@"; exit 0"#)
    try write("PATH=\"$HOME/bin:$PATH\"\n", to: ".zshrc")
    try write("#!/bin/sh\nexit \(exitCode)\n", to: "bin/claude")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755],
      ofItemAtPath: home.appendingPathComponent("bin/claude").path)
  }

  /// The row a resume launched just now and already over leaves behind.
  func husk(exitCode: Int = 1) -> String {
    "  name=\(name)\tpid=1\tclients=0\tended=\(Int(Date().timeIntervalSince1970) + 1)"
      + "\texit_code=\(exitCode)\n"
  }

  @discardableResult
  func run(_ script: String, input: Data = Data()) throws -> Int32 {
    let (process, stdin) = try start(script)
    stdin.write(input + Data("\n".utf8))
    try stdin.close()
    process.waitUntilExit()
    return process.terminationStatus
  }

  func start(_ script: String) throws -> (Process, FileHandle) {
    let process = Process()
    let stdin = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    process.environment = [
      "HOME": home.path,
      "PATH": home.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin",
    ]
    process.standardInput = stdin
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    return (process, stdin.fileHandleForWriting)
  }
}

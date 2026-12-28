import Foundation
import GraphcodeKit

// Drives HostSetup for Tools/linux/tests/host-setup.test.sh. Not part of any release.
// usage: host-setup-driver ssh://user@host/path check|install FOLDER VERSION|start ID|update FOLDER VERSION|nod FOLDER ID|delegate|restart|status|remove|owner
//        host-setup-driver ssh://… own|raise mac|host NUMBER ATTEMPT|seen NUMBER|mac-check|ask|unrecord ATTEMPT

func finish(_ text: String, _ code: Int32) -> Never {
  print(text)
  exit(code)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2, let location = RemoteProjectLocation.parse(projectPath: arguments[0])
else { finish("usage: host-setup-driver ssh://user@host/path STEP …", 2) }
let setup = HostSetup(location: location)

func show(_ answer: HostSetupAnswer) {
  for (key, value) in answer.values.sorted(by: { $0.key < $1.key }) { print("\(key)=\(value)") }
}

do {
  switch (arguments[1], arguments.count) {
  case ("check", 2):
    let check = try await setup.check()
    show(check.answer)
    print("refusal=\(check.refusal?.explanation ?? "")")
  case ("install", 4):
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    let files = FolderHostFiles(folder: folder, version: arguments[3])
    print("id=\(try await setup.install(files))")
  case ("start", 3): show(try await setup.start(arguments[2]))
  case ("update", 4):
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    show(
      try await setup.update(
        to: FolderHostFiles(folder: folder, version: arguments[3]),
        replacing: try await setup.status()["healthy"]))
  case ("nod", 4):
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    try await setup.addNod(from: FolderHostFiles(folder: folder, version: "0"), to: arguments[3])
    print("added=yes")
  case ("delegate", 2): try DelegatedProjects().add(macName: arguments[0])
  case ("restart", 2): show(try await setup.restart())
  case ("status", 2): show(try await setup.status())
  case ("remove", 2): show(try await setup.remove())
  case ("owner", 2):
    let record = try await setup.owner()
    print("record=\(record.map { "\($0.owner.rawValue) \($0.number)" } ?? "none")")
    if let attempt = record?.attempt { print("by=\(attempt.uuidString)") }
  case ("own", 5), ("raise", 5):
    guard let owner = ProjectOwnership.Owner(rawValue: arguments[2]),
      let number = Int(arguments[3]), let attempt = UUID(uuidString: arguments[4])
    else { finish("bad arguments", 2) }
    let record =
      arguments[1] == "own"
      ? try await setup.setOwner(owner, expecting: number, attempt: attempt)
      : try await setup.raiseNumber(of: owner, expecting: number, attempt: attempt)
    print("record=\(record.owner.rawValue) \(record.number)")
  case ("unrecord", 3):
    guard let attempt = UUID(uuidString: arguments[2]) else { finish("bad arguments", 2) }
    try await setup.removeRecord(madeBy: attempt)
    print("record=none")
  case ("seen", 3):
    try SeenOwnership().record(Int(arguments[2]) ?? 0, forMacName: arguments[0])
  case ("ask", 2):
    let answer = await ProjectOwnership.askHost(
      location, try? SeenOwnership().number(ofMacName: arguments[0]))
    print("may=\(answer.map(String.init) ?? "no answer")")
  case ("mac-check", 2): print(ProjectOwnership.macCheckFragment(at: location))
  default: finish("unknown step", 2)
  }
} catch let error as HostSetupError {
  if case .failed(let failure) = error {
    if let answer = failure.answer { show(answer) }
    print("code=\(failure.code)")
  }
  finish("error=\(error.localizedDescription)", 1)
} catch {
  finish("error=\(error)", 1)
}

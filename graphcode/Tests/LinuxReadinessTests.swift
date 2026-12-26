import Darwin
import Foundation
import Testing

@testable import GraphcodeKit

@Suite
struct LinuxReadinessTests {
  // MARK: - (a) ZmxLocator login-shell PATH fallback (gated on RemoteDaemons.isRampedOn)

  @Test
  func zmxLocatorStaysSupportDirOnlyWhenFlagIsOff() {
    let supportBin = URL(fileURLWithPath: "/tmp/gc-support/bin", isDirectory: true)
    var loginLookups = 0
    var pathLookups = 0

    let resolved = ZmxLocator.resolveUnix(
      supportBinDirectory: supportBin,
      rampedOn: false,
      isExecutable: { $0 == "/usr/local/bin/zmx" },
      loginShellLookup: {
        loginLookups += 1
        return "/usr/local/bin/zmx"
      },
      processPathLookup: {
        pathLookups += 1
        return "/usr/local/bin/zmx"
      })

    #expect(resolved.path == "/tmp/gc-support/bin/zmx")
    #expect(loginLookups == 0)
    #expect(pathLookups == 0)
  }

  @Test
  func zmxLocatorPrefersSupportDirWhenPresentAndFlagIsOn() {
    let supportBin = URL(fileURLWithPath: "/tmp/gc-support/bin", isDirectory: true)
    var loginLookups = 0

    let resolved = ZmxLocator.resolveUnix(
      supportBinDirectory: supportBin,
      rampedOn: true,
      isExecutable: { $0 == "/tmp/gc-support/bin/zmx" || $0 == "/usr/local/bin/zmx" },
      loginShellLookup: {
        loginLookups += 1
        return "/usr/local/bin/zmx"
      },
      processPathLookup: { "/usr/local/bin/zmx" })

    #expect(resolved.path == "/tmp/gc-support/bin/zmx")
    #expect(loginLookups == 0)
  }

  @Test
  func zmxLocatorFallsBackToLoginShellPathWhenSupportDirHasNoneAndFlagIsOn() {
    let supportBin = URL(fileURLWithPath: "/tmp/gc-support/bin", isDirectory: true)

    let resolved = ZmxLocator.resolveUnix(
      supportBinDirectory: supportBin,
      rampedOn: true,
      isExecutable: { $0 == "/opt/tools/bin/zmx" },
      loginShellLookup: { "/opt/tools/bin/zmx" },
      processPathLookup: { nil })

    #expect(resolved.path == "/opt/tools/bin/zmx")
  }

  @Test
  func zmxLocatorFallsBackToProcessPathIfLoginShellFindsNothing() {
    let supportBin = URL(fileURLWithPath: "/tmp/gc-support/bin", isDirectory: true)
    var loginLookups = 0

    let resolved = ZmxLocator.resolveUnix(
      supportBinDirectory: supportBin,
      rampedOn: true,
      isExecutable: { $0 == "/usr/bin/zmx" },
      loginShellLookup: {
        loginLookups += 1
        return nil
      },
      processPathLookup: { "/usr/bin/zmx" })

    #expect(resolved.path == "/usr/bin/zmx")
    #expect(loginLookups == 0)
  }

  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
  func zmxLocatorTimeoutKillsInteractiveZshWithSigkill() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-zmx-slow-\(UUID().uuidString)", isDirectory: true)
    let zdotDir = root.appendingPathComponent("zdot", isDirectory: true)
    let pidFile = root.appendingPathComponent("shell.pid")
    try FileManager.default.createDirectory(at: zdotDir, withIntermediateDirectories: true)
    defer {
      if let text = try? String(contentsOf: pidFile, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
      {
        _ = kill(pid, SIGKILL)
      }
      try? FileManager.default.removeItem(at: root)
    }

    try Data("zmodload zsh/zselect\necho $$ > '\(pidFile.path)'\nzselect -t 3000\n".utf8)
      .write(to: zdotDir.appendingPathComponent(".zshrc"))

    let found = ZmxLocator.loginShellZmxPath(
      zshPath: "/bin/zsh",
      environment: [
        "HOME": root.path,
        "ZDOTDIR": zdotDir.path,
        "PATH": "/usr/bin:/bin",
      ],
      timeout: 0.5,
      isExecutable: { _ in false })

    #expect(found == nil)
    let pidText = try String(contentsOf: pidFile, encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let pid = try #require(Int32(pidText))
    usleep(100_000)
    let alive = kill(pid, 0) == 0
    #expect(!alive, "timed-out interactive zsh pid \(pid) survived timeout")
  }

  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
  func zmxLocatorReturnsNilPromptlyWhenBackgroundJobHoldsPipeOpenAndZmxIsMissing() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-zmx-bgmiss-\(UUID().uuidString)", isDirectory: true)
    let zdotDir = root.appendingPathComponent("zdot", isDirectory: true)
    let bgPidFile = root.appendingPathComponent("bg.pid")
    try FileManager.default.createDirectory(at: zdotDir, withIntermediateDirectories: true)
    defer {
      if let text = try? String(contentsOf: bgPidFile, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
      {
        _ = kill(pid, SIGKILL)
      }
      try? FileManager.default.removeItem(at: root)
    }

    let zshrc = """
      sleep 20 &
      echo $! > '\(bgPidFile.path)'
      """
    try Data(zshrc.utf8).write(to: zdotDir.appendingPathComponent(".zshrc"))

    let started = Date()
    let found = ZmxLocator.loginShellZmxPath(
      zshPath: "/bin/zsh",
      environment: [
        "HOME": root.path,
        "ZDOTDIR": zdotDir.path,
        "PATH": "/usr/bin:/bin",
      ],
      isExecutable: { _ in false })
    let elapsed = Date().timeIntervalSince(started)

    #expect(found == nil)
    #expect(elapsed < 2.0, "loginShellZmxPath waited \(elapsed)s after shell exit")
  }

  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
  func zmxLocatorReturnsMarkerEvenWhenZshrcStartsBackgroundJobHoldingPipeOpen() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-zmx-bg-\(UUID().uuidString)", isDirectory: true)
    let binDir = root.appendingPathComponent("bin", isDirectory: true)
    let zdotDir = root.appendingPathComponent("zdot", isDirectory: true)
    let bgPidFile = root.appendingPathComponent("bg.pid")
    try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: zdotDir, withIntermediateDirectories: true)
    defer {
      if let text = try? String(contentsOf: bgPidFile, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
      {
        _ = kill(pid, SIGKILL)
      }
      try? FileManager.default.removeItem(at: root)
    }

    let fakeZmx = binDir.appendingPathComponent("zmx")
    try Data("#!/bin/sh\necho fake\n".utf8).write(to: fakeZmx)
    try FileManager.default.setAttributes(
      [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakeZmx.path)

    let zshrc = """
      sleep 20 &
      echo $! > '\(bgPidFile.path)'
      export PATH="\(binDir.path):$PATH"
      """
    try Data(zshrc.utf8).write(to: zdotDir.appendingPathComponent(".zshrc"))

    let started = Date()
    let found = ZmxLocator.loginShellZmxPath(
      zshPath: "/bin/zsh",
      environment: [
        "HOME": root.path,
        "ZDOTDIR": zdotDir.path,
        "PATH": "/usr/bin:/bin",
      ])
    let elapsed = Date().timeIntervalSince(started)

    #expect(found == fakeZmx.path)
    #expect(elapsed < 2.0, "loginShellZmxPath waited \(elapsed)s for background job EOF")
  }

  @Test
  func zmxLocatorCacheKeepsExecutablePathForeverAndNeverReplacesWithFailure() {
    let cache = ZmxLocator.FallbackCache()
    var executable = true
    var probes = 0
    let t0 = Date(timeIntervalSince1970: 1_000)

    let first = cache.lookup(
      cacheKey: "k", now: t0,
      isExecutable: { $0 == "/opt/zmx" && executable },
      compute: {
        probes += 1
        return "/opt/zmx"
      })
    #expect(first == "/opt/zmx")
    #expect(probes == 1)

    // Well past the old 60s TTL: still executable, so must keep cached path without re-probing.
    let later = cache.lookup(
      cacheKey: "k", now: t0.addingTimeInterval(3_600),
      isExecutable: { $0 == "/opt/zmx" && executable },
      compute: {
        probes += 1
        return nil
      })
    #expect(later == "/opt/zmx")
    #expect(probes == 1)

    // Once the binary is removed, re-probing runs and updates the cache.
    executable = false
    let afterRemoval = cache.lookup(
      cacheKey: "k", now: t0.addingTimeInterval(3_601),
      isExecutable: { $0 == "/opt/zmx" && executable },
      compute: {
        probes += 1
        return nil
      })
    #expect(afterRemoval == nil)
    #expect(probes == 2)
  }

  @Test
  func zmxLocatorCacheSerializesConcurrentProbesIntoASingleRun() async {
    let cache = ZmxLocator.FallbackCache()
    let lock = NSLock()
    var probes = 0

    let results = await withTaskGroup(of: String?.self) { group in
      for _ in 0..<6 {
        group.addTask {
          cache.lookup(
            cacheKey: "concurrent",
            isExecutable: { $0 == "/opt/zmx" },
            compute: {
              lock.lock()
              probes += 1
              lock.unlock()
              usleep(150_000)
              return "/opt/zmx"
            })
        }
      }
      var collected: [String?] = []
      for await value in group {
        collected.append(value)
      }
      return collected
    }

    #expect(probes == 1)
    #expect(results == Array(repeating: "/opt/zmx", count: 6))
  }

  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
  func zmxLocatorLoginShellProbeFindsExecutableIgnoringZshrcChatter() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-zmx-probe-\(UUID().uuidString)", isDirectory: true)
    let binDir = root.appendingPathComponent("custom-bin", isDirectory: true)
    let zdotDir = root.appendingPathComponent("zdot", isDirectory: true)
    try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: zdotDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeZmx = binDir.appendingPathComponent("zmx")
    try Data("#!/bin/sh\necho fake-zmx\n".utf8).write(to: fakeZmx)
    try FileManager.default.setAttributes(
      [.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: fakeZmx.path)

    let zshrc = zdotDir.appendingPathComponent(".zshrc")
    try Data(
      "echo 'noisy banner from zshrc'\nexport PATH=\"\(binDir.path):$PATH\"\n".utf8
    ).write(to: zshrc)

    let found = ZmxLocator.loginShellZmxPath(
      zshPath: "/bin/zsh",
      environment: [
        "HOME": root.path,
        "ZDOTDIR": zdotDir.path,
        "PATH": "/usr/bin:/bin",
      ])
    #expect(found == fakeZmx.path)
  }
}

extension LinuxReadinessTests {
  // MARK: - (b) ZshLocator PATH lookup and missing-zsh error (gated on RemoteDaemons.isRampedOn)

  @Test
  func zshLocatorFindsBinZshThenPathThenFallbackOrReturnsNil() {
    let binZsh = ZshLocator.binaryPath(
      environment: ["PATH": "/custom/bin:/usr/bin"],
      isExecutable: { $0 == "/bin/zsh" || $0 == "/custom/bin/zsh" })
    #expect(binZsh == "/bin/zsh")

    let onPath = ZshLocator.binaryPath(
      environment: ["PATH": "/custom/bin:/usr/bin"],
      isExecutable: { $0 == "/custom/bin/zsh" })
    #expect(onPath == "/custom/bin/zsh")

    let fallbackUsrBin = ZshLocator.binaryPath(
      environment: ["PATH": "/empty"],
      isExecutable: { $0 == "/usr/bin/zsh" })
    #expect(fallbackUsrBin == "/usr/bin/zsh")

    let missing = ZshLocator.binaryPath(
      environment: ["PATH": "/empty:/also-empty"],
      isExecutable: { _ in false })
    #expect(missing == nil)

    #expect(throws: ZshLocator.ZshError.self) {
      _ = try ZshLocator.requireExecutablePath(
        environment: ["PATH": "/empty"],
        isExecutable: { _ in false })
    }
  }

  @Test
  func zmxSessionLauncherUsesResolvedZshOnlyWhenFlagIsOn() {
    ZshLocator.$pathOverrideForTesting.withValue(.some("/usr/bin/zsh")) {
      let flagOff = RemoteDaemons.$rampOverride.withValue(false) {
        ZmxSessionLauncher.loginShellInvocation(of: "claude", arguments: ["hello"])
      }
      #expect(flagOff.first == "/bin/zsh")

      let flagOn = RemoteDaemons.$rampOverride.withValue(true) {
        ZmxSessionLauncher.loginShellInvocation(of: "claude", arguments: ["hello"])
      }
      #expect(flagOn.first == "/usr/bin/zsh")

      let attachOff = RemoteDaemons.$rampOverride.withValue(false) {
        ZmxSessionLauncher.waitingAttachCommand(
          zmxPath: "/usr/local/bin/zmx", sessionName: "graphcode-test", agent: nil)
      }
      #expect(attachOff.first == "/bin/zsh")

      let attachOn = RemoteDaemons.$rampOverride.withValue(true) {
        ZmxSessionLauncher.waitingAttachCommand(
          zmxPath: "/usr/local/bin/zmx", sessionName: "graphcode-test", agent: nil)
      }
      #expect(attachOn.first == "/usr/bin/zsh")
    }
  }

  @Test
  func zmxSessionLauncherStartResultReportsClearErrorWhenZshIsMissingAndFlagIsOn() async {
    let node = LoopNode(title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "test"))
    let result = await RemoteDaemons.$rampOverride.withValue(true) {
      await ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        await ZmxSessionLauncher.startResult(node)
      }
    }
    guard case .failure(.unavailable(let message)) = result else {
      Issue.record("expected unavailable error when zsh is missing, got \(result)")
      return
    }
    #expect(message.lowercased().contains("zsh"))
  }

  @Test
  func zmxSessionLauncherKeepsRemoteInvocationAtDefaultZshWhenFlagIsOn() {
    let node = LoopNode(title: "Worker", loopType: .goalBased, goal: GoalSpec(summary: "test"))
    ZshLocator.$pathOverrideForTesting.withValue(.some("/usr/bin/zsh")) {
      let localOn = RemoteDaemons.$rampOverride.withValue(true) {
        ZmxSessionLauncher.arguments(forNode: node, projectPath: "/tmp")
      }
      #expect(localOn?.contains("/usr/bin/zsh") == true)

      let remoteOn = RemoteDaemons.$rampOverride.withValue(true) {
        ZmxSessionLauncher.arguments(forNode: node, projectPath: "ssh://example-host/~/repo")
      }
      #expect(remoteOn?.contains("/bin/zsh") == true)
      #expect(remoteOn?.contains("/usr/bin/zsh") == false)
    }
  }

  @Test
  func providerPathUsesResolvedZshAndReportsMissingZshOnlyWhenFlagIsOn() async {
    ZshLocator.$pathOverrideForTesting.withValue(.some("/usr/bin/zsh")) {
      let off = RemoteDaemons.$rampOverride.withValue(false) {
        ProviderPath.probeInvocation(for: "claude")
      }
      #expect(off.first == "/bin/zsh")

      let on = RemoteDaemons.$rampOverride.withValue(true) {
        ProviderPath.probeInvocation(for: "claude")
      }
      #expect(on.first == "/usr/bin/zsh")
    }

    let node = LoopNode(title: "Worker", backend: .claudeCode)
    let failure = await RemoteDaemons.$rampOverride.withValue(true) {
      await ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        await ProviderPath.missingProvider(for: node, projectPath: "/tmp/proj")
      }
    }
    #expect(failure?.executable == "zsh")
    #expect(failure?.title.lowercased().contains("zsh") == true)
    #expect(failure?.message.lowercased().contains("zsh") == true)

    let probeWhenMissing = await RemoteDaemons.$rampOverride.withValue(true) {
      await ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        await ProviderPath.isOnPath("graphcode-probe-missing-zsh-\(UUID().uuidString)")
      }
    }
    #expect(probeWhenMissing == nil)
  }

  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")))
  func ptyProcessSessionResolvesZshAndThrowsClearErrorWhenMissingAndFlagIsOn() async throws {
    let err = RemoteDaemons.$rampOverride.withValue(true) {
      ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) { () -> Error? in
        do {
          _ = try PTYProcessSession(arguments: ["-c", "echo hi"])
          return nil
        } catch {
          return error
        }
      }
    }
    guard let sessionError = err as? PTYProcessSession.SessionError,
      case .missingShell(let message) = sessionError
    else {
      Issue.record(
        "expected PTYProcessSession.SessionError.missingShell, got \(String(describing: err))")
      return
    }
    #expect(message.lowercased().contains("zsh"))

    let flagOffSession = try RemoteDaemons.$rampOverride.withValue(false) {
      try ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        try PTYProcessSession(arguments: ["-c", "echo pty-flag-off"])
      }
    }
    let flagOffResult = await flagOffSession.waitCollectingOutput()
    #expect(flagOffResult.succeeded)
    #expect(flagOffResult.output.contains("pty-flag-off"))

    let symlinkDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("gc-zsh-link-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: symlinkDir) }
    let altZsh = symlinkDir.appendingPathComponent("zsh")
    try FileManager.default.createSymbolicLink(atPath: altZsh.path, withDestinationPath: "/bin/zsh")

    let flagOnSession = try RemoteDaemons.$rampOverride.withValue(true) {
      try ZshLocator.$pathOverrideForTesting.withValue(.some(altZsh.path)) {
        try PTYProcessSession(arguments: ["-c", "echo pty-flag-on"])
      }
    }
    let flagOnResult = await flagOnSession.waitCollectingOutput()
    #expect(flagOnResult.succeeded)
    #expect(flagOnResult.output.contains("pty-flag-on"))
  }

  @Test
  func shellPredicateEvaluatorUsesResolvedZshAndFailsClearlyWhenMissingAndFlagIsOn() async throws {
    try ZshLocator.$pathOverrideForTesting.withValue(.some("/usr/bin/zsh")) {
      let off = try RemoteDaemons.$rampOverride.withValue(false) {
        try ShellPredicateEvaluator.shellExecutableURL()
      }
      #expect(off.path == "/bin/zsh")

      let on = try RemoteDaemons.$rampOverride.withValue(true) {
        try ShellPredicateEvaluator.shellExecutableURL()
      }
      #expect(on.path == "/usr/bin/zsh")
    }

    RemoteDaemons.$rampOverride.withValue(true) {
      ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        #expect(throws: ZshLocator.ZshError.self) {
          _ = try ShellPredicateEvaluator.shellExecutableURL()
        }
      }
    }

    let evaluated = await RemoteDaemons.$rampOverride.withValue(true) {
      await ZshLocator.$pathOverrideForTesting.withValue(.some(nil)) {
        await ShellPredicateEvaluator.evaluate(
          ShellPredicate(command: "true", workingDirectory: nil))
      }
    }
    #expect(evaluated == false)
  }

  // MARK: - (c) A host that keeps serving after the flag went off

  /// Its zsh may not be at /bin/zsh, and its loops were started with the one on the PATH.
  @Test
  func aServingHostFindsItsZshWithTheFlagOff() async throws {
    try await onAServingHost(zsh: "/opt/zsh/bin/zsh") {
      #expect(ZshLocator.executablePath == "/opt/zsh/bin/zsh")
      #expect(
        ZmxSessionLauncher.loginShellInvocation(of: "claude", arguments: []).first
          == "/opt/zsh/bin/zsh")
      #expect(ProviderPath.probeInvocation(for: "claude").first == "/opt/zsh/bin/zsh")
      let predicateShell = try ShellPredicateEvaluator.shellExecutableURL()
      #expect(predicateShell.path == "/opt/zsh/bin/zsh")
    }
  }

  @Test
  func aServingHostWithoutZshSaysSoWithTheFlagOff() async throws {
    let node = LoopNode(title: "Worker", backend: .claudeCode)
    try await onAServingHost(zsh: nil) {
      #expect(throws: (any Error).self) { try PTYProcessSession(arguments: ["-c", "true"]) }
      let missing = await ProviderPath.missingProvider(for: node, projectPath: "/tmp/proj")
      #expect(missing?.executable == "zsh")
      let probed = await ProviderPath.isOnPath("graphcode-probe-\(UUID().uuidString)")
      #expect(probed == nil)
    }
  }

  private func onAServingHost(zsh: String?, _ body: () async throws -> Void) async throws {
    try await RemoteDaemons.$rampOverride.withValue(false) {
      try await RemoteDaemons.$servingOverride.withValue(true) {
        try await ZshLocator.$pathOverrideForTesting.withValue(.some(zsh)) { try await body() }
      }
    }
  }
}

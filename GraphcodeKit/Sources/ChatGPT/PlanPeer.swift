#if os(macOS)
  import Foundation
  import Security

  /// Whether the program at the other end of a socket is GraphCode's own Nod.
  ///
  /// In a signed build the signature decides. It proves which program asks, not what it was
  /// told to do: a program built with Bun runs other code when asked to. A build without a team
  /// has only the place of the file to go by, which any program of the person's could replace.
  enum PlanPeer {
    static let program = "graphcode-nod"
    static let app = "dev.graphcode.app"

    static func isNod(_ descriptor: Int32) -> Bool {
      guard let code = ownPersonsCode(of: descriptor) else { return false }
      if let ownTeam { return isSigned(code, by: ownTeam, as: program) }
      return path(of: code).map { $0 == NodRuntimeLocator.binaryURL()?.resolvingSymlinksInPath() }
        ?? false
    }

    /// GraphCode itself, which alone may sign in and out. A build without a team has only the
    /// name to go by, which any program of the person's could take.
    static func isApp(_ descriptor: Int32) -> Bool {
      guard let code = ownPersonsCode(of: descriptor) else { return false }
      if let ownTeam { return isSigned(code, by: ownTeam, as: app) }
      return signing(of: code)?[kSecCodeInfoIdentifier] as? String == app
    }

    private static func ownPersonsCode(of descriptor: Int32) -> SecCode? {
      var user = uid_t.max
      var group = gid_t.max
      guard getpeereid(descriptor, &user, &group) == 0, user == getuid() else { return nil }
      return code(of: descriptor)
    }

    /// By the audit token: a process id can belong to another program a moment later.
    static func code(of descriptor: Int32) -> SecCode? {
      var token = audit_token_t()
      var size = socklen_t(MemoryLayout<audit_token_t>.size)
      guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
        size == MemoryLayout<audit_token_t>.size
      else { return nil }
      let audit = withUnsafeBytes(of: &token) { Data($0) }
      var code: SecCode?
      let status = SecCodeCopyGuestWithAttributes(
        nil, [kSecGuestAttributeAudit: audit] as CFDictionary, [], &code)
      return status == errSecSuccess ? code : nil
    }

    static func isSigned(_ code: SecCode, by team: String, as program: String) -> Bool {
      let words =
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        + " and identifier \"\(program)\""
      var requirement: SecRequirement?
      guard SecRequirementCreateWithString(words as CFString, [], &requirement) == errSecSuccess,
        let requirement
      else { return false }
      return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// The team this process is signed by. `nil` in a development build.
    static let ownTeam: String? = {
      var own: SecCode?
      guard SecCodeCopySelf([], &own) == errSecSuccess, let own else { return nil }
      return team(of: own)
    }()

    static func team(of code: SecCode) -> String? {
      signing(of: code)?[kSecCodeInfoTeamIdentifier] as? String
    }

    private static func signing(of code: SecCode) -> [CFString: Any]? {
      var file: SecStaticCode?
      var information: CFDictionary?
      guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
        SecCodeCopySigningInformation(
          file, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
      else { return nil }
      return information as? [CFString: Any]
    }

    static func path(of code: SecCode) -> URL? {
      var file: SecStaticCode?
      var path: CFURL?
      guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
        SecCodeCopyPath(file, [], &path) == errSecSuccess
      else { return nil }
      return (path as URL?)?.resolvingSymlinksInPath()
    }
  }
#endif

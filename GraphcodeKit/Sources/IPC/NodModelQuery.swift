import Foundation

/// What somebody asked a new Nod loop to run on, as typed.
public struct NodWish: Codable, Equatable, Sendable {
  public var provider: String?
  /// An exact id, or a `ModelTier`.
  public var model: String?
  public var level: String?
  public var loopType: LoopType

  public init(
    provider: String? = nil, model: String? = nil, level: String? = nil, loopType: LoopType
  ) {
    self.provider = provider
    self.model = model
    self.level = level
    self.loopType = loopType
  }
}

/// The answer to `DaemonCommand.nodModels`. Strings where a newer daemon may know more.
public struct NodModelAnswer: Codable, Equatable, Sendable {
  public struct Provider: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// Runs the loops nobody chose a provider for.
    public var isDefault: Bool
    /// Why no loop can start on it now.
    public var problem: String?
    /// `nil` while nobody has looked.
    public var isSignedIn: Bool?
    public var models: [Model]
    /// Those the person's account has switched off. Absent from daemons up to 0.1.94-beta8.
    public var switchedOff: [Model]?
    /// What a person has to know about the list. Absent from daemons up to 0.1.94-beta10.
    public var note: String?
  }

  public struct Model: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// Empty when it has none, `nil` when nobody has said.
    public var levels: [String]?
  }

  public var providers: [Provider]
  /// What the wish comes to, always with a model.
  public var pick: NodPick?
  public var refusal: String?
  public var warnings: [String]
}

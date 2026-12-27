import GraphcodeKit

/// Lets a stubbed delivery answer `true` for typed and `false` for not typed.
// swift-format-ignore: AvoidRetroactiveConformances
extension MessageDelivery: @retroactive ExpressibleByBooleanLiteral {
  public init(booleanLiteral value: Bool) { self = value ? .typed : .notTyped }
  init(_ isTyped: Bool) { self = isTyped ? .typed : .notTyped }
}

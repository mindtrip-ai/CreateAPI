import XCTest
@testable import create_api

final class GenerateTests: GenerateTestCase {
    func testPestore() throws {
        try snapshot(
            spec: .petstore,
            name: "petstore-default"
        )
    }
    
    func testEdgecases() throws {
        try snapshot(
            spec: .edgecases,
            name: "edgecases-default"
        )
    }

    func testInlining() throws {
        try snapshot(
            spec: .inlining,
            name: "inlining-default",
            configuration: """
            entities:
              inlineReferencedSchemas: true
              typeOverrides:
                Letter: finalClass
            """
        )
    }

    /// Regression: an `anyOf`/`oneOf` of a single `$ref` plus `{type: null}` is a
    /// nullable reference and must generate as an optional of the inner type, not
    /// throw `null` is not supported.
    func testNullableComposition() throws {
        try snapshot(
            spec: .nullableComposition,
            name: "nullable-composition"
        )
    }

    /// Regression: array items typed `[T, "null"]` must generate as `[T?]` so null
    /// elements decode, and a required nullable property must encode an explicit
    /// `null` (`encode`, not `encodeIfPresent`), in entities and request bodies.
    func testNullableRequired() throws {
        try snapshot(
            spec: .nullableRequired,
            name: "nullable-required"
        )
    }

    /// An object with declared properties and a typed `additionalProperties` generates as an entity whose
    /// undeclared keys decode into `additionalProperties` and encode back as top-level keys. Untyped
    /// additional properties add nothing.
    func testAdditionalProperties() throws {
        try snapshot(
            spec: .additionalProperties,
            name: "additional-properties"
        )
    }

    /// Regression: a deprecated type used by a non-deprecated type (here, a `oneOf`
    /// member) must not get `@available(*, deprecated)`, or the referencing type
    /// emits deprecation warnings from its own declaration, decoder, and encoder.
    func testDeprecatedReferences() throws {
        try snapshot(
            spec: .deprecatedReferences,
            name: "deprecated-references"
        )
    }

    func testDiscriminator() throws {
        try snapshot(
            spec: .discriminator,
            name: "discriminator"
        )
    }

    func testAbstractProtocol() throws {
        try snapshot(
            spec: .abstractProtocol,
            name: "abstract-protocol",
            configuration: """
            entities:
              generateProtocolFromAbstract:
                - AbstractMessage
                - BaseTransitPoint
            """
        )
    }

    /// Tests that rename.entities correctly propagates to type references
    /// (e.g. GetMessageResponse.message should use the renamed type).
    func testAbstractProtocolRenameOnly() throws {
        try snapshot(
            spec: .abstractProtocol,
            name: "abstract-protocol-rename-only",
            configuration: """
            rename:
              entities:
                Message: AnyMessage
            """
        )
    }

    /// Tests that a single user rename (Message -> ServerMessage) produces AnyServerMessage,
    /// since no other oneOf claims the "Message" name via rename.
    func testAbstractProtocolRenameWithProtocol() throws {
        try snapshot(
            spec: .abstractProtocol,
            name: "abstract-protocol-rename-with-protocol",
            configuration: """
            rename:
              entities:
                Message: ServerMessage
            entities:
              generateProtocolFromAbstract:
                - AbstractMessage
                - BaseTransitPoint
            """
        )
    }

    /// Tests the rename-swap scenario: UiMessage -> Message, Message -> ServerMessage,
    /// ServerMessage excluded. The UiMessage oneOf should become AnyMessage (its post-rename
    /// name "Message" matches baseName), not AnyUiMessage.
    func testAbstractProtocolRenameSwap() throws {
        try snapshot(
            spec: .abstractProtocol,
            name: "abstract-protocol-rename-swap",
            configuration: """
            rename:
              entities:
                Message: ServerMessage
                UiMessage: Message
            entities:
              exclude:
                - ServerMessage
              generateProtocolFromAbstract:
                - AbstractMessage
                - BaseTransitPoint
            """
        )
    }

    /// Regression: when overlapping oneOf enums all conform to the shared protocol
    /// (via excludeUnknownCase), their generated `toAny*` conversions must not recurse.
    /// Subset -> superset uses a direct switch; superset -> subset is omitted.
    func testAbstractProtocolOverlappingEnums() throws {
        try snapshot(
            spec: .abstractProtocol,
            name: "abstract-protocol-overlapping-enums",
            configuration: """
            entities:
              generateProtocolFromAbstract:
                - AbstractMessage
                - BaseTransitPoint
              excludeUnknownCase:
                - AnyMessage
                - AnyUiMessage
                - AnyPriorityMessage
                - AnyTransitPoint
            """
        )
    }

    
    func testGitHub() throws {
        try snapshot(
            spec: .github,
            name: "OctoKit",
            arguments: [
                "--strict"
            ],
            configuration: """
            vendor: github
            paths:
              overriddenResponses:
                accepted: "Void"
              overriddenBodyTypes:
                application/octocat-stream: String
            entities:
              inlineReferencedSchemas: false
            rename:
              enumCases:
                reactions-+1: "reactionsPlusOne"
                reactions--1: "reactionsMinusOne"
            """
        )
    }

    func testCookpad() throws {
        try snapshot(
            spec: .cookpad,
            name: "cookpad"
        )
    }
}

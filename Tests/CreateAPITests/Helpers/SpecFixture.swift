import Foundation

struct SpecFixture {
    let name: String
    let ext: String

    static let abstractProtocol = SpecFixture(name: "abstract-protocol", ext: "yaml")
    static let cookpad = SpecFixture(name: "cookpad", ext: "json")
    static let discriminator = SpecFixture(name: "discriminator", ext: "yaml")
    static let edgecases = SpecFixture(name: "edgecases", ext: "yaml")
    static let github = SpecFixture(name: "github", ext: "yaml")
    static let inlining = SpecFixture(name: "inlining", ext: "yaml")
    static let nullableComposition = SpecFixture(name: "nullable-composition", ext: "yaml")
    static let nullableRequired = SpecFixture(name: "nullable-required", ext: "yaml")
    static let additionalProperties = SpecFixture(name: "additional-properties", ext: "yaml")
    static let deprecatedReferences = SpecFixture(name: "deprecated-references", ext: "yaml")
    static let petstore = SpecFixture(name: "petstore", ext: "yaml")
    static let stripParentNameNestedObjects = SpecFixture(name: "strip-parent-name-nested-objects", ext: "yaml")
    static let testQueryParameters = SpecFixture(name: "test-query-parameters", ext: "yaml")

    var path: String {
        URL(fileURLWithPath: #filePath)
            .appendingPathComponent("..")
            .appendingPathComponent("..")
            .appendingPathComponent("..")
            .appendingPathComponent("Support")
            .appendingPathComponent("Specs")
            .appendingPathComponent(name)
            .appendingPathExtension(ext)
            .resolvingSymlinksInPath()
            .path
    }
}

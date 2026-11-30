import CreateOptions
import OpenAPIKit
import Foundation

// TODO: When parsing additionalProperties remove known keys
final class Templates {
    
    let options: GenerateOptions

    var access: String {
        guard options.access != .internal else { return ""}
        return options.access.rawValue + " "
    }

    init(options: GenerateOptions) {
        self.options = options
    }

    // MARK: Entity

    /// Generates an entity declaration:
    ///
    ///     public struct <name>: Decodable {
    ///         <contents>
    ///     }
    func entity(name: TypeName, contents: [String], protocols: Protocols) -> String {
        switch options.entities.preferredType(of: name.rawValue) {
        case .struct:
            return self.struct(name: name, contents: contents, protocols: protocols)
        case .class:
            return self.class(name: name, isFinal: false, contents: contents, protocols: protocols)
        case .finalClass:
            return self.class(name: name, isFinal: true, contents: contents, protocols: protocols)
        }
    }

    func `struct`(name: TypeName, contents: [String], protocols: Protocols) -> String {
        let access = options.access == .internal ? "" : options.access.rawValue
        let lhs = [access, "struct", name.rawValue].filter { !$0.isEmpty }
        let rhs = protocols.sorted()
        return declaration(lhs: lhs, rhs: rhs, contents: contents)
    }

    func `class`(name: TypeName, isFinal: Bool, contents: [String], protocols: Protocols) -> String {
        let type = isFinal ? "final class" : "class"
        let access = options.access == .internal ? "" : options.access.rawValue
        let lhs = [access, type, name.rawValue].filter { !$0.isEmpty }
        let rhs = ([options.entities.baseClass] + protocols.sorted()).compactMap { $0 }
        return declaration(lhs: lhs, rhs: rhs, contents: contents)
    }

    private func declaration(lhs: [String], rhs: [String], contents: [String]) -> String {
        let lhs = lhs.joined(separator: " ")
        let rhs = rhs.joined(separator: ", ")
        return """
        \(rhs.isEmpty ? lhs : "\(lhs): \(rhs)") {
        \(contents.joined(separator: "\n\n").indented)
        }
        """
    }

    func codingKeys(for properties: [Property]) -> String? {
        guard properties.contains(where: { $0.name.rawValue != $0.key }) else {
            return nil
        }
        let cases: [String] = properties.map { self.case(name: $0.name.rawValue, value: $0.key) }
        return """
        private enum CodingKeys: String, CodingKey {
        \(cases.joined(separator: "\n").indented)
        }
        """
    }

    // MARK: Enum

    func enumOneOf(name: TypeName, contents: [String], protocols: Protocols) -> String {
        return """
        \(access)enum \(name): \(protocols.sorted().joined(separator: ", ")) {
        \(contents.joined(separator: "\n\n").indented)
        }
        """
    }

    func enumOneOfUnknownAssociatedValue(name: TypeName, protocols: Protocols) -> String {
        var protocols = protocols
        protocols.insert("UnknownOneOfCase")
        return """
        \(access)struct \(name): \(protocols.sorted().joined(separator: ", ")) {
          \(access)enum `Type`: String, Codable, CaseIterable, Sendable {
            case unknown
          }
          \(access)var type: `Type` = .unknown
          \(access)var discriminatorValue: String
          \(access)init(discriminatorValue: String) {
            self.discriminatorValue = discriminatorValue
          }
        }
        """
    }

    func enumOneOfIsUnknownCase(name: TypeName) -> String {
        return """
        \(access)var isUnknownCase: Bool {
          if case .unknown = self {
            true
          } else {
            false
          }
        }
        """
    }

    func `case`(property: Property) -> String {
        "case \(property.name)(\(property.type))"
    }

    func `case`(name: String, value: String) -> String {
        if name.trimmingCharacters(in: CharacterSet.ticks) != value {
            let value = value.isEscapingNeeded ? "#\"\(value)\"#" : "\"\(value)\""
            return "case \(name) = \(value)"
        } else {
            return "case \(name)"
        }
    }

    func enumOfStrings(name: TypeName, contents: String) -> String {
        return """
        \(access)enum \(name): String, Codable, CaseIterable, Sendable {
        \(contents.indented)
        }
        """
    }

    // MARK: Query Parameters

    func asQuery(properties: [Property]) -> String {
        """
        \(access)var asQuery: [(String, String?)] {
        \(asQueryContents(properties).indented)
        }
        """
    }

    private func asQueryContents(_ properties: [Property]) -> String {
        var encoderParameters: [String] = []
        // Instead of passing `explode: false` too all individual calls,
        // try to set it once on an URLQueryEncoder itself
        if properties.filter({ !$0.explode }).count >= 2 &&
            properties.allSatisfy({ !$0.explode || $0.type.isBuiltin }) {
            encoderParameters.append("explode: false")
        }
        let statements = properties.map { asQuery($0, encoderParameters: encoderParameters) }
        return """
        let encoder = URLQueryEncoder(\(encoderParameters.joined(separator: ", ")))
        \(statements.joined(separator: "\n"))
        return encoder.items
        """
    }

    private func asQuery(_ property: Property) -> String {
        asQuery(property, encoderParameters: [])
    }

    private func asQuery(_ property: Property, encoderParameters: [String] = []) -> String {
        var parameters: [String] = []
        if !property.explode && !encoderParameters.contains("explode: false") { parameters.append("explode: false") }
        switch property.style {
        case .pipeDelimited: parameters.append("delimiter: \"|\"")
        case .spaceDelimited: parameters.append("delimiter: \" \"")
        case .deepObject: parameters.append("isDeepObject: true")
        default: break // Do nothing
        }
        parameters = [property.name.rawValue, "forKey: \"\(property.key)\""] + parameters
        return "encoder.encode(\(parameters.joined(separator: ", ")))"
    }

    private func delimeter(for style: OpenAPI.Parameter.SchemaContext.Style?) -> String {
        switch style {
        case .pipeDelimited: return "|"
        case .spaceDelimited: return " "
        default: return ","
        }
    }

    func enumAsQuery(properties: [Property]) -> String {
        let statements: [String] = properties.map {
            var property = $0
            property.key = "value"
            property.name = PropertyName("value")
            return "case .\($0.name)(let value): \(asQuery(property))"
        }
        let contents = """
        switch self {
        \(statements.joined(separator: "\n"))
        }
        """
        return """
        \(access)var asQuery: [(String, String?)] {
            let encoder = URLQueryEncoder()
        \(contents.indented)
            return encoder.items
        }
        """
    }

    /// Example:
    ///
    ///     private func makeGetQuery(_ perPage: Int?, _ page: Int?) -> [(String, String?)] {
    ///         [("per_page", perPage?.asQueryValue), ("page", page?.asQueryValue)]
    ///     }
    func asQueryInline(name: String, properties: [Property], isStatic: Bool) -> String {
        let arguments = properties.map { "_ \($0.name): \($0.type)\($0.isOptional ? "?" : "")" }.joined(separator: ", ")
        return """
        private \(isStatic ? "static " : "" )func \(name)(\(arguments)) -> [(String, String?)] {
        \(asQueryContents(properties).indented)
        }
        """
    }

    /// Example:
    ///
    ///     [("token": accessToken)]
    func asKeyValuePairs(_ properties: [Property]) -> String {
        let pairs: [String] = properties.map {
            let value = $0.type.isString ? $0.name.rawValue : "String(\($0.name))"
            return "(\"\($0.key)\", \(value))"
        }
        return "[\(pairs.joined(separator: ", "))]"
    }

    func asURLEncodedBody(name: String, _ isOptional: Bool) -> String {
        if isOptional {
            return "\(name).map(URLQueryEncoder.encode)?.percentEncodedQuery"
        } else {
            return "URLQueryEncoder.encode(\(name)).percentEncodedQuery"
        }
    }

    // MARK: Init

    func initializer(properties: [Property]) -> String {
        guard !properties.isEmpty else {
            return "public init() {}"
        }
        let statements = properties.map {
            let defaultValue = ($0.isOptional && $0.defaultValue != nil) ? " ?? \($0.defaultValue!)" : ""
            return "self.\($0.name.accessor) = \($0.name)\(defaultValue)"
        }.joined(separator: "\n")
        let arguments = properties.map {
            "\($0.name): \($0.type)\($0.isAdditionalProperties ? " = [:]" : $0.isOptional ? "? = nil" : "")"
        }.joined(separator: ", ")
        return """
        \(access)init(\(arguments)) {
        \(statements.indented)
        }
        """
    }

    /// Generates a static factory method where all parameters are required (no `= nil` defaults).
    func factoryMethod(properties: [Property]) -> String {
        guard !properties.isEmpty else {
            return """
            \(access)static func makeRequiringAllProperties() -> Self {
                Self()
            }
            """
        }
        let arguments = properties.map {
            "\($0.name): \($0.type)\($0.isOptional ? "?" : "")"
        }.joined(separator: ", ")
        let callArguments = properties.map {
            "\($0.name.accessor): \($0.name)"
        }.joined(separator: ", ")
        return """
        \(access)static func makeRequiringAllProperties(\(arguments)) -> Self {
            Self(\(callArguments))
        }
        """
    }

    // MARK: Decodable

    func decode(properties: [Property], isUsingCodingKeys: Bool) -> String {
        properties
            .map {
                $0.isAdditionalProperties
                    ? decodeAdditionalProperties($0, declaredKeys: properties.filter { !$0.isAdditionalProperties }.map(\.key))
                    : decode(property: $0, isUsingCodingKeys: isUsingCodingKeys)
            }
            .joined(separator: "\n")
    }

    /// Decodes every key the object doesn't declare into its additional properties.
    ///
    ///     self.additionalProperties = try values.allKeys.filter { !["id"].contains($0.stringValue) }
    ///         .reduce(into: [:]) { $0[$1.stringValue] = try values.decode(String.self, forKey: $1) }
    func decodeAdditionalProperties(_ property: Property, declaredKeys: [String]) -> String {
        guard case .dictionary(_, let value) = property.type else { return "" }
        let keys = declaredKeys.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        self.\(property.name.accessor) = try values.allKeys.filter { ![\(keys)].contains($0.stringValue) }
            .reduce(into: [:]) { $0[$1.stringValue] = try values.decode(\(value).self, forKey: $1) }
        """
    }

    /// Generates a decode statement.
    ///
    ///     self.id = values.decode(Int.self, forKey: "id")
    func decode(property: Property, isUsingCodingKeys: Bool) -> String {
        let decode = property.isOptional ? "decodeIfPresent" : "decode"
        let key = isUsingCodingKeys ? ".\(property.name)" : "\"\(property.key)\""
        let defaultValue = (property.isOptional && property.defaultValue != nil) ? " ?? \(property.defaultValue!)" : ""
        return "self.\(property.name.accessor) = try values.\(decode)(\(property.type).self, forKey: \(key))\(defaultValue)"
    }

    func defaultValue(for property: Property) -> String {
        guard let value = property.defaultValue, !value.isEmpty, property.isOptional else {
            return ""
        }
        return " ?? \(value)"
    }

    /// Generated decoding of the directly inlined nested object.
    ///
    ///     self.animal = try Animal(from: decoder)
    func decodeFromDecoder(property: Property) -> String {
        "self.\(property.name.accessor) = try \(property.type)(from: decoder)"
    }

    func initFromDecoder(properties: [Property], isUsingCodingKeys: Bool) -> String {
        initFromDecoder(contents: decode(properties: properties, isUsingCodingKeys: isUsingCodingKeys), isUsingCodingKeys: isUsingCodingKeys)
    }

    func initFromDecoder(contents: String, needsValues: Bool = true, isUsingCodingKeys: Bool) -> String {
        let codingKeys = isUsingCodingKeys ? "CodingKeys.self" : "StringCodingKey.self"
        let values = needsValues ? "let values = try decoder.container(keyedBy: \(codingKeys))\n" : ""
        return """
        \(access)init(from decoder: Decoder) throws {
        \((values + contents).indented)
        }
        """
    }

    func initFromDecoderAnyOf(properties: [Property]) -> String {
        let contents = properties.map {
            let defaultValue = self.defaultValue(for: $0)
            if defaultValue.isEmpty {
                return "self.\($0.name.accessor) = try? container.decode(\($0.type).self)"
            } else {
                return "self.\($0.name.accessor) = (try? container.decode(\($0.type).self))\(defaultValue)"
            }
        }.joined(separator: "\n")
        return """
        \(access)init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
        \(contents.indented)
        }
        """
    }

    func initFromDecoderEnumOfStrings() -> String {
        return """
        \(access)init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(String.self)
            self = Self(rawValue: rawValue) ?? .unknown
        }
        """
    }

    func initFromDecoderOneOf(properties: [Property]) -> String {
        var statements = ""
        for property in properties {
            statements += """
            if let value = try? container.decode(\(property.type).self) {
                self = .\(property.name)(value)
            } else
            """
            statements += " "
        }

        let typesList = properties.map(\.type.name.rawValue).joined(separator: ", ")
        statements += """
        {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Data could not be decoded as any of the expected types (\(typesList))."
            )
        }
        """

        return """
        \(access)init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
        \(statements.indented)
        }
        """
    }

    func initFromDecoderOneOfWithDiscriminator(properties: [Property], discriminator: Discriminator, hasUnknownCase: Bool) -> String {
        var expectedValues: [String] = []
        var statements = ""
        for property in properties {
            let correspondingMappings = discriminator.correspondingMappings(for: property)
            for mapping in correspondingMappings {
                expectedValues.append(mapping.key)
                statements += """
                case \"\(mapping.key)\": self = .\(property.name)(try container.decode(\(property.type).self))

                """
            }
        }

        let valuesList = expectedValues.joined(separator: ", ")
        if hasUnknownCase {
            statements += #"""
            default: self = .unknown(.init(discriminatorValue: discriminatorValue))
            """#
        } else {
            statements += #"""
            default:
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Discriminator value '\(discriminatorValue)' does not match any expected values (\#(valuesList))."
                )
            """#
        }

        return """
        \(access)init(from decoder: Decoder) throws {

            struct Discriminator: Decodable {
                let \(discriminator.propertyName): String
            }

            let container = try decoder.singleValueContainer()
            let discriminatorValue = try container.decode(Discriminator.self).\(discriminator.propertyName)

            switch discriminatorValue {
        \(statements.indented)
            }
        }
        """
    }

    func encodeOneOf(properties: [Property], hasUnknownCase: Bool) -> String {
        var statements: [String] = properties.map {
            "case .\($0.name)(let value): try container.encode(value)"
        }
        if hasUnknownCase {
            statements.append("case .unknown(let value): try container.encode(value)")
        }

        return """
        \(access)func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
        \(statements.joined(separator: "\n").indented)
            }
        }
        """
    }

    func encodeAnyOf(properties: [Property]) -> String {
        let statements = properties.map {
            "if let value = \($0.name) { try container.encode(value) }"
        }
        return """
        \(access)func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
        \(statements.joined(separator: "\n").indented)
        }
        """
    }

    // MARK: Encodable

    func encode(properties: [Property]) -> String {
        let contents = properties.map {
            if $0.isAdditionalProperties {
                return "for (key, value) in \($0.name.rawValue) { try values.encode(value, forKey: StringCodingKey(string: key)) }"
            }
            let encode = $0.isOptional && !$0.isRequired ? "encodeIfPresent" : "encode"
            let getter = $0.name.rawValue == "values" ? "self.values" : $0.name.rawValue
            return "try values.\(encode)(\(getter), forKey: \"\($0.key)\")"
        }.joined(separator: "\n")

        return """
        \(access)func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: StringCodingKey.self)
        \(contents.indented)
        }
        """
    }

    // MARK: Properties

    /// Generates a list of properties.
    func properties(_ properties: [Property], isReadonly: Bool) -> String {
        properties
            .map { property($0, isReadonly: isReadonly) }
            .joined(separator: "\n")
    }

    /// Generates a property with comments and everything.
    ///
    ///     public var files: [Files]?
    func property(_ property: Property, isReadonly: Bool) -> String {
        var output = ""
        if let metadata = property.metadata {
            output += comments(for: metadata, name: property.name.rawValue, isProperty: true)
        }
        let isOptional = property.isOptional && property.defaultValue == nil
        if property.isIndirect {
            output += "@Indirect "
        }
        output += "\(access)\(isReadonly && !property.isIndirect ? "let" : "var") \(property.name): \(property.type)\(isOptional ? "?" : "")"
        return output
    }

    // MARK: Typealias

    func `typealias`(name: DeclarationName, type: DeclarationName) -> String {
        "\(access)typealias \(name) = \(type)"
    }

    // MARK: Comments

    /// Generates inline comments for a declaration containing a title, description, and examples.
    func comments(for metadata: DeclarationMetadata, name: String, isProperty: Bool = false, isReferencedByNonDeprecatedType: Bool = false) -> String {
        guard options.commentsEnabled else { return "" }
        let options = options.commentOptions
        var output = ""

        var title = metadata.title ?? ""
        var description = metadata.description ?? ""
        if title == description && options.contains(.title) && options.contains(.description) {
            description = ""
        }
        if title.components(separatedBy: .whitespaces).joined(separator: "").caseInsensitiveCompare(name) == .orderedSame {
            title = ""
        }

        if options.contains(.title), !title.isEmpty {
            let title = options.contains(.capitalized) ? title.capitalizingFirstLetter() : title
            for line in title.lines {
                output += "/// \(line)\n"
            }
        }
        if options.contains(.description), !description.isEmpty, description != metadata.title {
            if !output.isEmpty {
                output += "///\n"
            }
            let description = options.contains(.capitalized) ? description.capitalizingFirstLetter() : description
            for line in description.lines {
                output += "/// \(line)\n"
            }
        }
      if options.contains(.example), let example = metadata.examples?.first?.value {
            let value: String

            if let example = example as? String, !example.hasPrefix("\"") {
                value = "\"\(example)\""
            } else if let example = example as? [String] {
                value = "\(example)"
            } else if let example = example as? [Int] {
                value = "\(example)"
            } else if let example = example as? [Bool] {
                value = "\(example)"
            } else if JSONSerialization.isValidJSONObject(example) {
                let data = try? JSONSerialization.data(withJSONObject: example, options: [.prettyPrinted, .sortedKeys])
                value = String(data: data ?? Data(), encoding: .utf8) ?? ""
            } else {
                value = "\(example)"
            }
            if value.count > 1 { // Only display if it's something substantial
                if !output.isEmpty {
                    output += "///\n"
                }
                let lines = value.lines
                if lines.count == 1 {
                    output += "/// Example: \(value)\n"
                } else {
                    output += "/// Example:\n///\n"
                    for line in lines {
                        output += "/// \(line)\n"
                    }
                }
            }
        }
        if options.contains(.externalDocumentation), let docsURL = metadata.externalDocsURL {
            if !output.isEmpty {
                output += "///\n"
            }
            // I tried to use `seealso`, but Xcode doesn't render it
            output += "/// [\(metadata.externalDocsDescription ?? "External Documentation")](\(docsURL.absoluteString))\n"
        }
        if self.options.annotateDeprecations, metadata.isDeprecated {
            // We can't mark properties deprecated because then initialier and
            // encoder will start throwing warnings. The same goes for types used
            // by a non-deprecated type.
            if isProperty || isReferencedByNonDeprecatedType {
                if !output.isEmpty {
                    output += "///\n"
                }
                output += "/// - warning: Deprecated.\n"
            } else {
                output += deprecated
            }
        }
        return output
    }

    // MARK: Method

    func methodOrProperty(name: String, parameters: [String] = [], returning type: String, contents: String, isStatic: Bool) -> String {
        if parameters.isEmpty {
            return property(name: name, returning: type, contents: contents, isStatic: isStatic)
        } else {
            return method(name: name, parameters: parameters, returning: type, contents: contents, isStatic: isStatic)
        }
    }

    func method(name: String, parameters: [String] = [], returning type: String, contents: String, isStatic: Bool) -> String {
        """
        \(isStatic ? "static " : "")\(access)func \(name)(\(parameters.joined(separator: ", "))) -> \(type) {
        \(contents.indented)
        }
        """
    }

    func property(name: String, returning type: String, contents: String, isStatic: Bool) -> String {
        """
        \(isStatic ? "static " : "")\(access)var \(name): \(type) {
        \(contents.indented)
        }
        """
    }

    // MARK: Headers

    func headers(name: String, contents: String) -> String {
        """
        \(access)enum \(name) {
        \(contents.indented)
        }
        """
    }

    func header(for property: Property, header: OpenAPI.Header) -> String {
        var name = property.name.rawValue
        if property.key.hasPrefix("x-") || property.key.hasPrefix("X-") {
            name = PropertyName(processing: String(property.key.dropFirst(2)), options: options).rawValue
        }
        var output = ""
        if options.commentsEnabled, options.commentOptions.contains(.description),
           let description = header.description, !description.isEmpty {
            let description = options.commentOptions.contains(.capitalized) ? description.capitalizingFirstLetter() : description
            for line in description.lines {
                output += "/// \(line)\n"
            }
        }
        if options.annotateDeprecations, header.deprecated {
            output += deprecated
        }
        output += """
        \(access)static let \(name) = HTTPHeader<\(property.type)>(field: \"\(property.key)\")
        """
        return output
    }

    // MARK: Paths

    func pathEntity(name: String, subpath: String, operations: [String]) -> String {
        let contents = ["""
        /// Path: `\(subpath)`
        \(access)let path: String
        """] + operations
        return """
        \(access)struct \(name) {
        \(contents.joined(separator: "\n\n").indented)
        }
        """
    }

    func pathExtension(of extensionOf: String, component: String, type: TypeName, isTopLevel: Bool, path: String, parameter: PathParameter?, contents: String) -> String {
        let stat = isTopLevel ? "static " : ""
        if let parameter = parameter {
            let componentWithId = component.replacingOccurrences(of: "{\(parameter.key)}", with: "\\(" + parameter.name.rawValue + ")")
            let path = (isTopLevel ? "\"/" : #""\(path)/"#) + componentWithId + "\""
            return """
            extension \(extensionOf) {
                \(access)\(stat)func \(parameter.name)(_ \(parameter.name): \(parameter.type)) -> \(type) {
                    \(type)(path: \(path))
                }

            \(contents.indented)
            }
            """
        } else {
            return """
            extension \(extensionOf) {
                \(access)\(stat)var \(PropertyName(processing: type.rawValue, options: options)): \(type) {
                    \(type)(path: \(isTopLevel ? "\"\(path)\"" : ("path + \"/\(component)\"")))
                }

            \(contents.indented)
            }
            """
        }
    }

    func extensionOf(_ type: String, contents: String) -> String {
        """
        extension \(type) {
        \(contents.indented)
        }
        """
    }

    // MARK: Protocol from Abstract

    /// Generates a protocol declaration from abstract schema properties.
    /// Adds a `toAnyFoo: AnyFoo { get }` requirement for each enum.
    func protocolDeclaration(name: String, enumNames: [String], properties: [Property]) -> String {
        var requirements = properties.map { property -> String in
            let isOptional = property.isOptional && property.defaultValue == nil
            return "var \(property.name): \(property.type)\(isOptional ? "?" : "") { get }"
        }
        for enumName in enumNames {
            requirements.append("var to\(enumName): \(enumName) { get }")
        }
        return """
        \(access)protocol \(name) {
        \(requirements.joined(separator: "\n").indented)
        }
        """
    }

    /// Generates a conformance extension for a concrete type to the protocol.
    func protocolConformanceExtension(
        typeName: String,
        protocolName: String,
        enumNames: [String],
        declareConformance: Bool
    ) -> String {
        let header = declareConformance
            ? "extension \(typeName): \(protocolName)"
            : "extension \(typeName)"
        let properties = enumNames.map { enumName in
            "\(access)var to\(enumName): \(enumName) { \(enumName)(self) }"
        }
        return """
        \(header) {
        \(properties.joined(separator: "\n").indented)
        }
        """
    }

    /// Generates convenience initializers on the enum for each concrete type and the protocol.
    /// When `protocolHasToAny` is true, the protocol init delegates via `value.toAnyX`.
    /// When false (enum has a subset of conformers), it uses `as?` downcasting.
    func protocolEnumInits(
        enumName: String,
        protocolName: String,
        cases: [(caseName: String, typeName: String)],
        protocolHasToAny: Bool
    ) -> String {
        let concreteInits = cases.map { casePair in
            "\(access)init(_ value: \(casePair.typeName)) { self = .\(casePair.caseName)(value) }"
        }

        let protocolInit: String
        if protocolHasToAny {
            protocolInit = "\(access)init(_ value: any \(protocolName)) { self = value.to\(enumName) }"
        } else {
            var castBranches = ["if let v = value as? \(enumName) { self = v }"]
            castBranches += cases.map { casePair in
                "else if let v = value as? \(casePair.typeName) { self = .\(casePair.caseName)(v) }"
            }
            let castChain = castBranches.joined(separator: " ")
                + " else { fatalError(\"Unknown \\(\(protocolName).self) conformer: \\(type(of: value))\") }"
            protocolInit = """
            \(access)init(_ value: any \(protocolName)) {
                \(castChain)
            }
            """
        }

        let allInits = concreteInits + [protocolInit]
        return """
        extension \(enumName) {
        \(allInits.joined(separator: "\n").indented)
        }
        """
    }

    /// Generates the enum's conformance to the protocol by delegating through a wrapped property.
    /// When `hasUnknownCase` is true, the enum does NOT conform to the protocol; wrapped is optional
    /// and all delegated properties become optional to avoid crashes on unknown cases.
    /// `otherEnums` lists the other enums sharing this protocol (with their cases, so we can emit
    /// total, non-recursive `toOther` conversions only when `self`'s cases are a subset of `other`'s).
    func protocolEnumConformance(
        enumName: String,
        protocolName: String,
        otherEnums: [(name: String, cases: [(caseName: String, typeName: String)])],
        properties: [Property],
        cases: [(caseName: String, typeName: String)],
        hasUnknownCase: Bool
    ) -> String {
        let wrappedName = "wrapped\(protocolName)"

        if hasUnknownCase {
            // Enum does NOT conform — wrapped is optional, properties are optional
            var switchLines = cases.map { "case .\($0.caseName)(let v): v" }
            switchLines.append("case .unknown: nil")
            let wrappedProperty = """
            \(access)var \(wrappedName): (any \(protocolName))? {
                switch self {
            \(switchLines.joined(separator: "\n").indented)
                }
            }
            """

            let delegatedProperties = properties.map { property -> String in
                let type = property.type
                let isAlreadyOptional = property.isOptional && property.defaultValue == nil
                if isAlreadyOptional {
                    return "\(access)var \(property.name): \(type)? { \(wrappedName)?.\(property.name) }"
                } else {
                    return "\(access)var \(property.name): \(type)? { \(wrappedName)?.\(property.name) }"
                }
            }

            var toEnumProperties = ["\(access)var to\(enumName): \(enumName) { self }"]

            let allMembers = [
                wrappedProperty,
                "",
            ] + toEnumProperties + [
                "",
            ] + delegatedProperties

            return """
            extension \(enumName) {
            \(allMembers.joined(separator: "\n").indented)
            }
            """
        } else {
            // Enum conforms to protocol — non-optional wrapped, direct delegation
            let switchLines = cases.map { "case .\($0.caseName)(let v): v" }
            let wrappedProperty = """
            \(access)var \(wrappedName): any \(protocolName) {
                switch self {
            \(switchLines.joined(separator: "\n").indented)
                }
            }
            """

            let delegatedProperties = properties.map { property -> String in
                let isOptional = property.isOptional && property.defaultValue == nil
                return "\(access)var \(property.name): \(property.type)\(isOptional ? "?" : "") { \(wrappedName).\(property.name) }"
            }

            // Emit `toOther` only when self's cases are a subset of other's cases.
            // Subset -> superset is total and non-recursive (direct switch).
            // Superset -> subset is partial; omit to avoid the old recursive/fatalError emission.
            let selfTypes = Set(cases.map(\.typeName))
            var toEnumProperties: [String] = []
            for other in otherEnums {
                let otherTypes = Set(other.cases.map(\.typeName))
                guard selfTypes.isSubset(of: otherTypes) else { continue }
                // Match cases by typeName so renamed case labels still convert correctly.
                let otherCaseByType = Dictionary(uniqueKeysWithValues: other.cases.map { ($0.typeName, $0.caseName) })
                // Manually prefix each switch case line with 4 spaces so that, once wrapped
                // inside `switch self { ... }` below (itself 4 spaces in the template body),
                // cases land at the correct 8-space depth within the multi-line string.
                // Avoids `.indented` chains, whose underlying `lines` trims leading whitespace
                // off the joined string and corrupts the first case's indentation.
                let switchBody = cases.map { selfCase -> String in
                    let otherCaseName = otherCaseByType[selfCase.typeName] ?? selfCase.caseName
                    return "    case .\(selfCase.caseName)(let v): .\(otherCaseName)(v)"
                }.joined(separator: "\n")
                let body = """
                \(access)var to\(other.name): \(other.name) {
                    switch self {
                \(switchBody)
                    }
                }
                """
                toEnumProperties.append(body)
            }
            toEnumProperties.append("\(access)var to\(enumName): \(enumName) { self }")

            let allMembers = [
                wrappedProperty,
                "",
            ] + toEnumProperties + [
                "",
            ] + delegatedProperties

            return """
            extension \(enumName): \(protocolName) {
            \(allMembers.joined(separator: "\n").indented)
            }
            """
        }
    }

    // MARK: Misc

    func namespace(_ name: String) -> String {
        "\(access)enum \(name) {}"
    }

    var deprecated: String {
        #"@available(*, deprecated, message: "Deprecated")"# + "\n"
    }

    var anyJSON: String {
        """
        \(access)enum AnyJSON: Equatable, Codable {
            case string(String)
            case number(Double)
            case object([String: AnyJSON])
            case array([AnyJSON])
            case bool(Bool)

            var value: Any {
                switch self {
                case .string(let string): return string
                case .number(let double): return double
                case .object(let dictionary): return dictionary
                case .array(let array): return array
                case .bool(let bool): return bool
                }
            }

            \(access)func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .array(array): try container.encode(array)
                case let .object(object): try container.encode(object)
                case let .string(string): try container.encode(string)
                case let .number(number): try container.encode(number)
                case let .bool(bool): try container.encode(bool)
                }
            }

            \(access)init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let object = try? container.decode([String: AnyJSON].self) {
                    self = .object(object)
                } else if let array = try? container.decode([AnyJSON].self) {
                    self = .array(array)
                } else if let string = try? container.decode(String.self) {
                    self = .string(string)
                } else if let bool = try? container.decode(Bool.self) {
                    self = .bool(bool)
                } else if let number = try? container.decode(Double.self) {
                    self = .number(number)
                } else {
                    throw DecodingError.dataCorrupted(
                        .init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON value.")
                    )
                }
            }
        }
        """
    }
}

extension String {
    var indented: String {
        indented(count: 1)
    }

    func indented(count: Int) -> String {
        lines
            .map { $0.isEmpty ? $0 : String(repeating: " ", count: count * 4) + $0 }
            .joined(separator: "\n")
    }
}

extension String {
    var lines: [String] {
        self.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
    }
}

let stringCodingKey = """
struct StringCodingKey: CodingKey, ExpressibleByStringLiteral {
    private let string: String
    private var int: Int?

    var stringValue: String { return string }

    init(string: String) {
        self.string = string
    }

    init?(stringValue: String) {
        self.string = stringValue
    }

    var intValue: Int? { return int }

    init?(intValue: Int) {
        self.string = String(describing: intValue)
        self.int = intValue
    }

    init(stringLiteral value: String) {
        self.string = value
    }
}
"""

let indirect = """
/// Stores a value in an immutable heap box, so the property is pointer-sized whatever the size of the value.
/// Setting the value replaces the box, so copies of the enclosing struct never share changes.
@propertyWrapper
public struct Indirect<Value> {
    private final class Box {
        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    private var box: Box

    public init(wrappedValue: Value) {
        box = Box(wrappedValue)
    }

    public var wrappedValue: Value {
        get { box.value }
        set { box = Box(newValue) }
    }
}

// The box is never mutated after it's made.
extension Indirect: @unchecked Sendable where Value: Sendable {}

extension Indirect: Equatable where Value: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.box === rhs.box || lhs.wrappedValue == rhs.wrappedValue
    }
}

extension Indirect: Hashable where Value: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(wrappedValue)
    }
}
"""

let oneOfEnum = """
import Foundation

public protocol OneOfEnum {
  var isUnknownCase: Bool { get }
}

public protocol UnknownOneOfCase {
  var discriminatorValue: String { get }
}

extension OneOfEnum {
  public func fatalUnknownAccess(_ message: @autoclosure () -> String = String(), file: StaticString = #file, line: UInt = #line) -> Never {
    fatalError(message(), file: file, line: line)
  }
}

extension UnknownOneOfCase {
  public func fatalUnknownAccess(_ message: @autoclosure () -> String = String(), file: StaticString = #file, line: UInt = #line) -> Never {
    fatalError(message(), file: file, line: line)
  }
}

extension Swift.Collection where Element: OneOfEnum {
  public var excludingUnknown: [Element] {
    filter { !$0.isUnknownCase }
  }
}
"""

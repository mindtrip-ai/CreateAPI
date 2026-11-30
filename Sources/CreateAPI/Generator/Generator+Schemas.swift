import OpenAPIKit
import Foundation
import GrammaticalNumber

// TODO: Add Read-Only and Write-Only Properties support
// TODO: stirng with format "binary"?
// TODO: Add an option to convert optional arrays to empty arrays
// TODO: Add support for more default values, strings, arrays?
// TODO: `Rename.entities` to support nested types
// TODO: Add `Rename.enums`
// TODO: Add an option to hide `anyJSON`
// TODO: Generate IDs with phantom types
// TODO: Add `byte` and `binary` string formats support
// TODO: Clarify intentions behind `properties` mixed with `anyOf` https://github.com/github/rest-api-description/discussions/805
// TODO: `typeOverrides` - add support for nesting
// TODO: Remove StringCodingKeys when they are not needed

extension Generator {
    func schemas() throws -> GeneratorOutput {
        let benchmark = Benchmark(name: "Generating entities")
        defer { benchmark.stop() }
        return try _schemas()
    }

    private func _schemas() throws -> GeneratorOutput {
        let jobs = try makeJobs()
        var declarations = [Result<Declaration, Error>?](repeating: nil, count: jobs.count)
        topLevelTypes = Set(jobs.map(\.name))
        let lock = NSLock()

        concurrentPerform(on: jobs, parallel: arguments.isParallel) { index, job in
            let job = jobs[index]

            do {
                if let decl = try makeDeclaration(job: job) {
                    lock.sync {
                        declarations[index] = .success(decl)
                    }
                }
            } catch {
                if arguments.isIgnoringErrors {
                    print("ERROR: Failed to generate entity for \(job.name.rawValue): \(error)")
                } else {
                    lock.sync { declarations[index] = .failure(error) }
                }
            }
        }

        // Preprocess before rendering.
        try preprocess(declarations: declarations.compactMap { $0 })

        // Render entities as a final phase
        var files: [GeneratedFile] = try zip(jobs, declarations).map { job, result in
            guard let entity = try result?.get() else { return nil }
            return GeneratedFile(name: job.name.rawValue, contents: try render(entity))
        }.compactMap { $0 }

        // Generate protocol files from abstract schemas
        files += makeProtocolsFromAbstract()

        return GeneratorOutput(
            header: makeHeader(imports: options.entities.imports),
            files: files,
            extensions: makeExtensions()
        )
    }

    private func preprocess(declarations: [Result<Declaration, Error>]) throws {
        // Create an index of all generated entities.
        for result in declarations {
            let entity = try result.get()
            generatedSchemas[entity.name] = entity as? EntityDeclaration
        }
        // A deprecated type referenced by a non-deprecated one isn't annotated either,
        // so its own references count too. Repeat until the set stops growing.
        let declarations = try declarations.map { try $0.get() }
        var referenced = Set<TypeName>()
        while true {
            var next = Set<TypeName>()
            for decl in declarations {
                collectTypeReferences(from: decl, annotatedAsNotDeprecated: referenced, into: &next)
            }
            if next == referenced { break }
            referenced = next
        }
        typesReferencedByNonDeprecatedEntities = referenced
    }

    private func collectTypeReferences(from decl: Declaration, annotatedAsNotDeprecated: Set<TypeName>, into names: inout Set<TypeName>) {
        switch decl {
        case let entity as EntityDeclaration:
            guard !entity.metadata.isDeprecated || annotatedAsNotDeprecated.contains(entity.name) else { return }
            for property in entity.properties {
                collectTypeNames(from: property.type, into: &names)
                if let nested = property.nested {
                    collectTypeReferences(from: nested, annotatedAsNotDeprecated: annotatedAsNotDeprecated, into: &names)
                }
            }
        case let alias as TypealiasDeclaration:
            collectTypeNames(from: alias.type, into: &names)
            if let nested = alias.nested {
                collectTypeReferences(from: nested, annotatedAsNotDeprecated: annotatedAsNotDeprecated, into: &names)
            }
        default:
            break
        }
    }

    private func collectTypeNames(from type: TypeIdentifier, into names: inout Set<TypeName>) {
        switch type {
        case .builtin:
            break
        case .userDefined(let name):
            names.insert(name)
        case .array(let element):
            collectTypeNames(from: element, into: &names)
        case .dictionary(let key, let value):
            collectTypeNames(from: key, into: &names)
            collectTypeNames(from: value, into: &names)
        case .optional(let wrapped):
            collectTypeNames(from: wrapped, into: &names)
        }
    }

    private func makeJobs() throws -> [Job] {
        var jobs: [Job] = []
        var encountered = Set<TypeName>()
        for (key, schema) in spec.components.schemas {
            guard let name = getTypeName(for: key) else {
                continue
            }

            guard shouldGenerate(name: name.rawValue) else {
                verbose("Skipping entity named: \(name.rawValue)")
                continue
            }

            let job = Job(name: name, schema: schema)
            if encountered.contains(job.name) {
                try handle(warning: "Duplicated type name: \(job.name), skipping")
            } else {
                encountered.insert(job.name)
                jobs.append(job)
            }
        }
        return jobs
    }

    private func shouldGenerate(name: String) -> Bool {
        if !options.entities.include.isEmpty {
            return options.entities.include.contains(name)
        }
        if !options.entities.exclude.isEmpty {
            return !options.entities.exclude.contains { $0.name == name && $0.property == nil }
        }
        return true
    }

    private struct Job {
        let name: TypeName
        let schema: JSONSchema
    }

    private func makeExtensions() -> [GeneratedFile] {
        var extensions: [GeneratedFile] = []

        extensions.append(GeneratedFile(name: "AnyJSON", contents: templates.anyJSON))
        extensions.append(GeneratedFile(name: "StringCodingKey", contents: stringCodingKey))
        extensions.append(GeneratedFile(name: "OneOfEnum", contents: oneOfEnum))
        if !options.entities.indirectProperties.isEmpty {
            extensions.append(GeneratedFile(name: "Indirect", contents: indirect))
        }

        return extensions
    }

    private func makeProtocolsFromAbstract() -> [GeneratedFile] {
        options.entities.generateProtocolFromAbstract.compactMap { schemaName in
            // Derive names: AbstractMessage -> protocol "Message"
            let baseName: String
            if schemaName.hasPrefix("Abstract") {
                baseName = String(schemaName.dropFirst("Abstract".count))
            } else if schemaName.hasPrefix("Base") {
                baseName = String(schemaName.dropFirst("Base".count))
            } else {
                baseName = schemaName
            }
            let protocolName = baseName

            let schemaTypeName = TypeName(schemaName)

            guard let abstractEntity = generatedSchemas[schemaTypeName] else {
                print("WARNING: generateProtocolFromAbstract: schema '\(schemaName)' not found in generated schemas")
                return nil
            }

            // Find all oneOf enums that reference this abstract base
            let enumNames = abstractToEnumNames[schemaName] ?? ["Any\(baseName)"]

            // Resolve each enum name to its generated entity
            var enumInfos: [(enumName: String, cases: [(caseName: String, typeName: String)], hasUnknownCase: Bool)] = []
            for enumName in enumNames {
                let enumTypeName = TypeName(enumName)
                guard let enumEntity = generatedSchemas[enumTypeName], enumEntity.type == .oneOf else {
                    print("WARNING: generateProtocolFromAbstract: enum '\(enumName)' not found or is not a oneOf type")
                    continue
                }
                let cases: [(caseName: String, typeName: String)] = enumEntity.properties.map {
                    (caseName: $0.name.rawValue, typeName: $0.type.name.rawValue)
                }
                let hasUnknownCase = !options.entities.excludeUnknownCase.contains {
                    $0.name == enumName
                }
                enumInfos.append((enumName: enumName, cases: cases, hasUnknownCase: hasUnknownCase))
            }

            guard !enumInfos.isEmpty else {
                print("WARNING: generateProtocolFromAbstract: no oneOf enums found for '\(schemaName)'")
                return nil
            }

            let properties = abstractEntity.properties
            let allEnumNames = enumInfos.map(\.enumName)

            // Collect all concrete type names across all enums
            let allConcreteTypes = Set(enumInfos.flatMap { $0.cases.map(\.typeName) })

            // An enum is "universal" if every concrete type is one of its cases.
            // Only universal enums can be protocol requirements (all conformers can provide them).
            let universalEnumNames = allEnumNames.filter { enumName in
                let enumCaseTypes = Set(
                    enumInfos.first { $0.enumName == enumName }!.cases.map(\.typeName)
                )
                return allConcreteTypes.isSubset(of: enumCaseTypes)
            }

            // 1. Protocol declaration with toAny* for universal enums only
            let protocolDecl = templates.protocolDeclaration(
                name: protocolName,
                enumNames: universalEnumNames,
                properties: properties
            )

            // Build a map of concrete type -> ordered list of enums it belongs to
            var concreteTypeEnums: [(typeName: String, enumNames: [String])] = []
            var seen = Set<String>()
            for info in enumInfos {
                for casePair in info.cases where !seen.contains(casePair.typeName) {
                    seen.insert(casePair.typeName)
                    let enums = enumInfos
                        .filter { ei in ei.cases.contains { $0.typeName == casePair.typeName } }
                        .map(\.enumName)
                    concreteTypeEnums.append((typeName: casePair.typeName, enumNames: enums))
                }
            }

            // 2. Conformance extensions for each concrete type (with all toAny* properties)
            let conformances = concreteTypeEnums.map { entry in
                templates.protocolConformanceExtension(
                    typeName: entry.typeName,
                    protocolName: protocolName,
                    enumNames: entry.enumNames,
                    declareConformance: true
                )
            }

            var allSections = [protocolDecl] + conformances

            // 3-4. Per-enum: initializers and enum conformance
            let universalSet = Set(universalEnumNames)
            for info in enumInfos {
                let isUniversal = universalSet.contains(info.enumName)

                let enumInits = templates.protocolEnumInits(
                    enumName: info.enumName,
                    protocolName: protocolName,
                    cases: info.cases,
                    protocolHasToAny: isUniversal
                )

                let otherEnums = enumInfos
                    .filter { $0.enumName != info.enumName }
                    .map { (name: $0.enumName, cases: $0.cases) }

                let enumConformance = templates.protocolEnumConformance(
                    enumName: info.enumName,
                    protocolName: protocolName,
                    otherEnums: otherEnums,
                    properties: properties,
                    cases: info.cases,
                    hasUnknownCase: info.hasUnknownCase
                )

                allSections += [enumInits, enumConformance]
            }

            let contents = allSections.joined(separator: "\n\n")

            return GeneratedFile(name: protocolName, contents: contents)
        }
    }

    /// Scans the spec to find oneOf schemas whose variants extend a configured abstract base,
    /// then auto-renames the oneOf to `Any{BaseName}` and adds it to `excludeUnknownCase`.
    func computeAbstractProtocolRenames() {
        let abstractSchemaNames = options.entities.generateProtocolFromAbstract
        guard !abstractSchemaNames.isEmpty else { return }

        // Build a set of raw schema keys for the abstract bases (before renaming)
        // e.g. "AbstractMessage" -> we need to find the raw key "abstract_message"
        var abstractRawKeys = Set<String>()
        for (key, _) in spec.components.schemas {
            let typeName = makeTypeName(key.rawValue)
            if abstractSchemaNames.contains(typeName.rawValue) {
                abstractRawKeys.insert(key.rawValue)
            }
        }

        // For each oneOf schema, check if its variants allOf-reference any abstract base.
        // When a variant allOf's multiple abstract bases, pick the most specific one
        // (the one that isn't itself a parent of another matching abstract base).
        for (key, schema) in spec.components.schemas {
            guard case .one(let variants, _) = schema.value, variants.count > 1 else { continue }

            // Collect all matching abstract base keys from any variant's allOf
            var allMatches = Set<String>()
            for variant in variants {
                guard case .reference(let ref, _) = variant.value, let refName = ref.name else { continue }
                guard let refKey = OpenAPI.ComponentKey(rawValue: refName),
                      let refSchema = spec.components.schemas[refKey] else { continue }
                if case .all(let allOfSchemas, _) = refSchema.value {
                    for allOfSchema in allOfSchemas {
                        if case .reference(let allOfRef, _) = allOfSchema.value,
                           let allOfRefName = allOfRef.name,
                           abstractRawKeys.contains(allOfRefName) {
                            allMatches.insert(allOfRefName)
                        }
                    }
                }
                if !allMatches.isEmpty { break }
            }

            guard !allMatches.isEmpty else { continue }

            // If multiple abstract bases matched, pick the most specific one.
            // 1. Remove parents: an abstract base is a parent if another matching
            //    base allOf-references it.
            if allMatches.count > 1 {
                var parents = Set<String>()
                for matchKey in allMatches {
                    guard let matchSchemaKey = OpenAPI.ComponentKey(rawValue: matchKey),
                          let matchSchema = spec.components.schemas[matchSchemaKey] else { continue }
                    if case .all(let allOfSchemas, _) = matchSchema.value {
                        for allOfSchema in allOfSchemas {
                            if case .reference(let allOfRef, _) = allOfSchema.value,
                               let allOfRefName = allOfRef.name,
                               allMatches.contains(allOfRefName) {
                                parents.insert(allOfRefName)
                            }
                        }
                    }
                }
                allMatches.subtract(parents)
            }

            // 2. If still ambiguous, pick the one whose baseName appears in the
            //    oneOf's type name (e.g. "DetailedPlace" in "AnyDetailedPlace").
            let oneOfName = makeTypeName(key.rawValue).rawValue
            if allMatches.count > 1 {
                let bestMatch = allMatches.first { rawKey in
                    let typeName = makeTypeName(rawKey)
                    let bn: String
                    if typeName.rawValue.hasPrefix("Abstract") {
                        bn = String(typeName.rawValue.dropFirst("Abstract".count))
                    } else if typeName.rawValue.hasPrefix("Base") {
                        bn = String(typeName.rawValue.dropFirst("Base".count))
                    } else {
                        bn = typeName.rawValue
                    }
                    return oneOfName.contains(bn)
                }
                if let bestMatch {
                    allMatches = [bestMatch]
                }
            }

            let abstractKey = allMatches.first!

            // Derive the base name from the abstract schema: AbstractMessage -> Message
            let abstractTypeName = makeTypeName(abstractKey)
            let baseName: String
            if abstractTypeName.rawValue.hasPrefix("Abstract") {
                baseName = String(abstractTypeName.rawValue.dropFirst("Abstract".count))
            } else if abstractTypeName.rawValue.hasPrefix("Base") {
                baseName = String(abstractTypeName.rawValue.dropFirst("Base".count))
            } else {
                baseName = abstractTypeName.rawValue
            }

            // Derive the target name using the post-rename name. User renames signal intent:
            // e.g. "UiMessage -> Message" means UiMessage is the real Message, so its
            // effectiveName "Message" matches baseName and it becomes "AnyMessage".
            // Meanwhile "Message -> ServerMessage" has effectiveName "ServerMessage" which
            // doesn't match, so it becomes "AnyServerMessage".
            let oneOfTypeName = makeTypeName(key.rawValue)
            let existingRename = options.rename.entities[oneOfTypeName.rawValue]
            let effectiveName = existingRename ?? oneOfTypeName.rawValue

            let anyName: String
            if effectiveName == baseName {
                anyName = "Any\(baseName)"
            } else {
                anyName = "Any\(effectiveName)"
            }

            // Only inject a rename if it's not already correctly named
            if effectiveName != anyName {
                additionalEntityRenames[effectiveName] = anyName
            }

            // Record the mapping from abstract schema -> enum name
            abstractToEnumNames[abstractTypeName.rawValue, default: []].append(anyName)
        }
    }

    /// Return `nil` to skip generation.
    private func getTypeName(for key: OpenAPI.ComponentKey) -> TypeName? {
        var name: String? {
            if options.vendor == .github {
                // This makes sense only for the GitHub API spec where types like
                // `simple-user` and `nullable-simple-user` exist which are duplicate
                // and the only different is that the latter is nullable.
                if key.rawValue.hasPrefix("nullable-") {
                    let counterpart = key.rawValue.replacingOccurrences(of: "nullable-", with: "")
                    if let counterpartKey = OpenAPI.ComponentKey(rawValue: counterpart),
                       spec.components.schemas[counterpartKey] != nil {
                        return nil
                    } else {
                        // Some types in GitHub specs are only defined once as Nullable
                        return counterpart
                    }
                }
            }
            var name = key.rawValue
            let typeName = makeTypeName(name)
            if !options.rename.entities.isEmpty, let mapped = options.rename.entities[typeName.rawValue] {
                name = mapped
            }
            let effectiveName = (name == key.rawValue) ? typeName.rawValue : name
            if let mapped = additionalEntityRenames[effectiveName] {
                name = mapped
            }
            return name
        }
        if let name = name {
            return makeTypeName(Template(options.entities.nameTemplate).substitute(name))
        } else {
            return nil
        }
    }

    // MARK: - Declarations

    private func makeDeclaration(job: Job) throws -> Declaration? {
        let context = Context(parents: [])
        return try makeDeclaration(name: job.name, schema: job.schema, context: context)
    }

    func makeDeclaration(name: TypeName, schema: JSONSchema, context: Context) throws -> Declaration? {
        let declaration = try _makeDeclaration(name: name, schema: schema, context: context)
        if options.inlineTypealiases, let alias = declaration as? TypealiasDeclaration {
            return alias.nested
        }
        return declaration
    }

    /// Recursively a type declaration: struct, class, enum, typealias, etc.
    func _makeDeclaration(name: TypeName, schema: JSONSchema, context: Context) throws -> Declaration {
        switch schema.value {
        case .boolean:
            return TypealiasDeclaration(name: name, type: .builtin("Bool"))
        case .number(let info, _):
            return TypealiasDeclaration(name: name, type: numberType(for: info.format))
        case .integer(let info, _):
            return TypealiasDeclaration(name: name, type: integerType(for: info.format))
        case .string(let info, _):
            if isEnum(info) {
                return try makeStringEnum(name: name, info: info)
            } else {
                return TypealiasDeclaration(name: name, type: stringType(for: info.format))
            }
        case .object(let info, let details):
            return try makeObject(name: name, info: info, details: details, context: context)
        case .array(let info, let details):
            return try makeTypealiasArray(name: name, info: info, details: details, context: context)
        case .all(let schemas, _) where schemas.count == 1, // unnest allOf/oneOf/anyOf when only a single schema is present
             .one(let schemas, _) where schemas.count == 1,
             .any(let schemas, _) where schemas.count == 1:
            return try _makeDeclaration(name: name, schema: schemas[0], context: context)
        case .all(let schemas, let info):
            return try makeAllOf(name: name, schemas: schemas, info: info, context: context)
        case .one(let schemas, let info):
            return try makeOneOf(name: name, schemas: schemas, info: info, context: context)
        case .any(let schemas, let info):
            return try makeAnyOf(name: name, schemas: schemas, info: info, context: context)
        case .not:
            throw GeneratorError("`not` is not supported: \(name)")
        case .null:
          throw GeneratorError("`null` is not supported: \(name)")
        case .reference(let info, _):
            guard let ref = info.name, !ref.isEmpty else {
                throw GeneratorError("Reference name is missing")
            }
            let type = try getReferenceType(info, context: context)
            return TypealiasDeclaration(name: name, type: type)
        case .fragment:
            return TypealiasDeclaration(name: name, type: .anyJSON)
        }
    }

    func getTypeIdentifier(for name: TypeName, schema: JSONSchema, context: Context) throws -> TypeIdentifier? {
        var context = context
        context.isInlinableTypeCheck = true
        let decl = try _makeDeclaration(name: name, schema: schema, context: context)
        return (decl as? TypealiasDeclaration)?.type
    }

    private func getReferenceType(_ reference: JSONReference<JSONSchema>, context: Context) throws -> TypeIdentifier {
        switch reference {
        case .internal(let ref):
            return try getReferenceType(ref, context: context)
        case .external(let url):
            throw GeneratorError("External references are not supported: \(url)")
        }
    }

    private func getReferenceType(_ ref: JSONReference<JSONSchema>.InternalReference, context: Context) throws -> TypeIdentifier {
        if options.vendor == .github, let name = ref.name, name.hasPrefix("nullable-") {
            let replacement = makeTypeName(name.replacingOccurrences(of: "nullable-", with: ""))
            return .userDefined(name: replacement.namespace(context.namespace))
        }
        // Note: while dereferencing, it does it recursively.
        // So if you have `typealias Pets = [Pet]`, it'll dereference
        // `Pet` to an `.object`, not a `.reference`.
        if options.inlineTypealiases, let name = ref.name {
            // Check if the schema can be expanded into a type identifier
            let type = makeTypeName(name)
            if let key = OpenAPI.ComponentKey(rawValue: name),
               let schema = spec.components.schemas[key] {
                // If there is a cycle, it can't be a primitive value (and we must stop recursion)
                if context.encountered.contains(key) {
                    return .userDefined(name: makeTypeName(name).namespace(context.namespace))
                }
                var context = context
                context.encountered.insert(key)

                // No retain cycle - check the reference
                if let type = try getTypeIdentifier(for: type, schema: schema, context: context) {
                    return type
                }
            }
        }
        guard let referenceName = ref.name else {
            throw GeneratorError("Internal reference name is missing: \(ref)")
        }
        var name = referenceName
        // Check if the entity is missing
        if let key = OpenAPI.ComponentKey(rawValue: name) {
            if spec.components.schemas[key] == nil {
                try handle(warning: "A reference \"\(name)\" is missing.")
                return .anyJSON
            }
        }
        // Apply entity renames using the type name (not the raw reference name)
        let typeName = makeTypeName(name)
        if !options.rename.entities.isEmpty {
            if let mapped = options.rename.entities[typeName.rawValue] {
                name = mapped
            }
        }
        name = Template(options.entities.nameTemplate).substitute(name)
        let finalTypeName = makeTypeName(name)
        if let mapped = additionalEntityRenames[finalTypeName.rawValue] {
            return .userDefined(name: makeTypeName(mapped).namespace(context.namespace))
        }
        return .userDefined(name: finalTypeName.namespace(context.namespace))
    }

    // MARK: - Object

    private func makeObject(name: TypeName, info: JSONSchema.CoreContext<JSONTypeFormat.ObjectFormat>, details: JSONSchema.ObjectContext, context: Context) throws -> Declaration {
        if let dictionary = try makeDictionary(key: name.rawValue, info: info, details: details, context: context) {
            return TypealiasDeclaration(name: name, type: dictionary.type, nested: dictionary.nested)
        }
        guard !context.isInlinableTypeCheck else { return AnyDeclaration.empty }

        var (entity, context) = makeEntity(name: name, type: .object, info: info, context: context)
        context.objectSchema = details
        entity.properties = try makeInlineProperties(for: name, object: details, context: context)
            .filter { !$0.type.isVoid }
            .removingDuplicates(by: \.name) // Sometimes Swifty bool names create dups
        if let additional = try makeAdditionalProperties(key: name.rawValue, details: details, context: context) {
            entity.properties.append(Property(
                name: PropertyName("additionalProperties"),
                type: .dictionary(value: additional.type),
                isOptional: false,
                key: "",
                nested: additional.nested,
                isAdditionalProperties: true
            ))
        }
        entity.protocols = getProtocols(for: entity, context: context)

        return entity
    }

    private func getProtocols(for entity: EntityDeclaration, context: Context) -> Protocols {
        var protocols = Protocols(options.entities.protocols)
        let isDecodable = protocols.isDecodable && (context.isDecodableNeeded || !options.entities.skipRedundantProtocols)
        let isEncodable = protocols.isEncodable && (context.isEncodableNeeded || !options.entities.skipRedundantProtocols)
        if !isDecodable { protocols.removeDecodable() }
        if !isEncodable { protocols.removeEncodable() }

        if options.entities.includeIdentifiableConformance {
            let isIdentifiable = entity.properties.contains { $0.name.rawValue == "id" && $0.type.isBuiltin }
            if isIdentifiable { protocols.insert("Identifiable") }
        }

        return protocols
    }

    private func makeInlineProperties(for type: TypeName, object: JSONSchema.ObjectContext, context: Context) throws -> [Property] {
        let excludedProperties = options.entities.exclude
            .filter { $0.name == type.rawValue }
            .compactMap { $0.property }
        let unknownProperties = Set(excludedProperties).subtracting(object.properties.keys)
        
        for diff in unknownProperties {
            try handle(warning: "Invalid entity exclude '\(type.rawValue).\(diff)'. Property '\(diff) does not exist on schema '\(type.rawValue)'")
        }
        
        var keys = object.properties.keys.filter { !excludedProperties.contains($0) }
        if options.entities.sortPropertiesAlphabetically { keys.sort() }
        return try keys.compactMap { key in
            let schema = object.properties[key]!
            let isRequired = object.requiredProperties.contains(key)
            do {
                return try makeProperty(key: key, schema: schema, isRequired: isRequired, in: context, isInlined: true)
            } catch {
                return try handle(error: "Failed to generate property \"\(key)\" in \"\(type)\". \(error).")
            }
        }
    }

    private func makeNestedElementTypeName(for key: String, context: Context) -> TypeName {
        if let name = options.rename.collectionElements[key] {
            return TypeName(name)
        }
        let name = makeTypeName(key)
        // Some know words that the library doesn't handle well
        if name.rawValue == "Environments" { return TypeName("Environment") }
        let words = name.rawValue.trimmingCharacters(in: CharacterSet.ticks).words
        if words.last?.singularized() != words.last {
            let sing = (words.dropLast() + [words.last?.singularized()])
                .compactMap { $0?.capitalizingFirstLetter() }
                .joined(separator: "")
            if context.parents.isEmpty && !topLevelTypes.contains(TypeName(sing)) {
                return makeTypeName(sing)
            }
            if !context.parents.isEmpty && !hasConflict(name: TypeName(sing), context: context.objectSchema) {
                return makeTypeName(sing)
            }
        }
        return name.appending("Item")
    }

    // TODO: This take inlining into account
    private func hasConflict(name: TypeName, context: JSONSchema.ObjectContext?) -> Bool {
        guard let context = context else {
            return false
        }
        return context.properties.contains { key, value in
            switch value.value {
            case .object, .all, .any, .one:
                return makeTypeName(key) == name
            default:
                return false
            }
        }
    }

    private struct AdditionalProperties {
        let type: TypeIdentifier
        let info: JSONSchemaContext
        var nested: Declaration?
    }

    // Creates a dictionary, e.g. `[ String: AnyJSON]`, `[String: [String: String]]`,
    // `[String: CustomNestedType]`. Returns `Void` if no properties are allowed.
    private func makeDictionary(key: String, info: JSONSchemaContext, details: JSONSchema.ObjectContext, context: Context) throws -> AdditionalProperties? {
        let additionalProperties = details.additionalProperties ?? .a(true)
        switch additionalProperties {
        case .a(let allowed):
            if !allowed && details.properties.isEmpty {
                return AdditionalProperties(type: .builtin("Void"), info: info)
            }
            if !details.properties.isEmpty {
                return nil
            }
            return AdditionalProperties(type: .dictionary(value: .anyJSON), info: info)
        case .b(let schema):
            // When the object also has declared properties, its other keys go in the entity's `additionalProperties`.
            if try makeAdditionalProperties(key: key, details: details, context: context) != nil {
                return nil
            }
            let nestedTypeName = makeNestedElementTypeName(for: key, context: context)
            let decl = try _makeDeclaration(name: nestedTypeName, schema: schema, context: context)
            switch decl {
            case let alias as TypealiasDeclaration:
                return AdditionalProperties(type: .dictionary(value: alias.type), info: info)
            default:
                return AdditionalProperties(type: .dictionary(value: .userDefined(name: nestedTypeName)), info: info, nested: decl)
            }
        }
    }

    /// Objects with both properties and a typed `additionalProperties` schema generate as an entity whose undeclared
    /// keys decode into an `additionalProperties` dictionary. This needs the generated `init(from:)` and
    /// `encode(to:)` over `StringCodingKey`, so with other coding options they still generate as a dictionary.
    private var supportsAdditionalPropertiesOnEntities: Bool {
        options.entities.optimizeCodingKeys
            && options.entities.alwaysIncludeDecodableImplementation
            && options.entities.alwaysIncludeEncodableImplementation
    }

    /// The value type of an object's typed `additionalProperties`, when it has declared properties too. An untyped
    /// `additionalProperties` (`true` or `{}`) adds nothing, since its values would be `AnyJSON`.
    private func makeAdditionalProperties(key: String, details: JSONSchema.ObjectContext, context: Context) throws -> (type: TypeIdentifier, nested: Declaration?)? {
        guard supportsAdditionalPropertiesOnEntities, !details.properties.isEmpty,
              case .b(let schema) = details.additionalProperties else {
            return nil
        }
        let nestedTypeName = makeNestedElementTypeName(for: key, context: context)
        let decl = try _makeDeclaration(name: nestedTypeName, schema: schema, context: context)
        let additional: (type: TypeIdentifier, nested: Declaration?) = switch decl {
        case let alias as TypealiasDeclaration: (alias.type, alias.nested)
        default: (.userDefined(name: nestedTypeName), decl)
        }
        return additional.type == .anyJSON ? nil : additional
    }

    private func makeDiscriminator(info: JSONSchemaContext, context: Context) throws -> Discriminator? {
        try info.discriminator.flatMap { discriminator in
            Discriminator(
                propertyName: discriminator.propertyName,
                mapping: try discriminator.schemaMapping?.mapValues({ try getReferenceType($0, context: context) }) ?? [:]
            )
        }
    }

    // MARK: - oneOf/anyOf/allOf

    private func makeEntity(name: TypeName, type: EntityType, info: JSONSchemaContext, context: Context) -> (EntityDeclaration, Context) {
        let entity = EntityDeclaration(
            name: name,
            type: type,
            metadata: DeclarationMetadata(info),
            isForm: context.isFormEncoding,
            parent: context.parents.last
        )
        let context = context.map { $0.parents.append(entity) }
        return (entity, context)
    }

    private func makeOneOf(name: TypeName, schemas: [JSONSchema], info: JSONSchemaContext, context: Context) throws -> Declaration {
        let (entity, context) = makeEntity(name: name, type: .oneOf, info: info, context: context)

        entity.properties = try makeProperties(for: schemas, context: context).map {
            // TODO: Generalize this and add better naming for nested types.
            // E.g. enum of strings should become "StringValue", not "Object"
            var property = $0
            if property.name.rawValue == "isBool" {
                property.name = PropertyName("bool")
            }
            return property
        }.removingDuplicates { $0.type }

        entity.protocols = {
            var protocols = getProtocols(for: entity, context: context)
            let hashable = Set(["String", "Bool", "URL", "Int", "Double"]) // TODO: Add support for more types
            let isHashable = entity.properties.allSatisfy { hashable.contains($0.type.builtinTypeName ?? "") }
            if isHashable { protocols.insert("Hashable") }
            return protocols
        }()

        entity.discriminator = try makeDiscriminator(info: info, context: context)

        // Covers a weird case encountered in open-banking.yaml spec (xml-sct schema)
        // TODO: We can potentially inline this instead of creating a typealias
        if entity.properties.count == 1, entity.properties[0].nested == nil {
            return TypealiasDeclaration(name: name, type: entity.properties[0].type, nested: entity.properties[0].nested)
        }

        return entity
    }

    private func makeAnyOf(name: TypeName, schemas: [JSONSchema], info: JSONSchemaContext, context: Context) throws -> Declaration {
        guard !context.isInlinableTypeCheck else { return AnyDeclaration.empty }

        let (entity, context) = makeEntity(name: name, type: .anyOf, info: info, context: context)

        var properties = try makeProperties(for: schemas, context: context)
        // `anyOf` where one type is off just means optional response
        if let index = properties.firstIndex(where: { $0.type.isVoid }) {
            properties.remove(at: index)
        }
        entity.properties = properties
        entity.protocols = getProtocols(for: entity, context: context)
        return entity
    }

    private func makeAllOf(name: TypeName, schemas: [JSONSchema], info: JSONSchemaContext, context: Context) throws -> Declaration {
        let (entity, context) = makeEntity(name: name, type: .allOf, info: info, context: context)

        let types = makeTypeNames(for: schemas, context: context)
        let properties: [Property] = try zip(types, schemas).flatMap { type, schema -> [Property] in
            switch schema.value {
            case .object(_, let details):
                // Inline properties for nested objects (different from other OpenAPI constructs)
                return try makeInlineProperties(for: name, object: details, context: context)
            case .reference(let info, _ ):
                if options.entities.inlineReferencedSchemas,
                   let schema = getSchema(for: info),
                   case .object(_, let details) = schema.value {
                    return try makeInlineProperties(for: name, object: details, context: context)
                } else {
                    return [try makeProperty(key: type, schema: schema, isRequired: true, in: context)]
                }
            default:
                return [try makeProperty(key: type, schema: schema, isRequired: true, in: context, isInlined: true)]
            }
        }.removingDuplicates(by: \.name)

        guard !context.isInlinableTypeCheck else { return AnyDeclaration.empty }

        entity.properties = properties
        entity.protocols = getProtocols(for: entity, context: context)
        return entity
    }

    private func makeProperties(for schemas: [JSONSchema], context: Context) throws -> [Property] {
        try zip(makeTypeNames(for: schemas, context: context), schemas).map { type, schema in
            try makeProperty(key: type, schema: schema, isRequired: false, in: context)
        }
    }

    // TODO: Refactor, this is a mess
    /// Generate type names for anonyous objects that are sometimes needed for `oneOf` or `anyOf`
    /// constructs.
    private func makeTypeNames(for schemas: [JSONSchema], context: Context) -> [String] {
        var types = [TypeName?](repeating: nil, count: schemas.count)

        // Assign known types (references, primitive)
        for (index, schema) in schemas.enumerated() {
            types[index] = (try? getTypeIdentifier(for: TypeName("placeholder"), schema: schema, context: context))?.name
        }

        // Generate names for anonymous nested objects
        let unnamedCount = types.filter { $0 == nil }.count
        if unnamedCount == types.count && types.count > 1 {
            var next = "a"
            func makeNextGenericName() -> TypeName {
                defer { next = next.nextLetter ?? "a" }
                return TypeName(next)
            }
            for (index, _) in schemas.enumerated() {
                if types[index] == nil {
                    types[index] = makeNextGenericName()
                }
            }
        } else {
            var genericCount = 1
            func makeNextGenericName() -> TypeName {
                defer { genericCount += 1 }
                return TypeName("Object\((unnamedCount == 1 && genericCount == 1) ? "" : "\(genericCount)")")
            }
            for (index, _) in schemas.enumerated() {
                if types[index] == nil {
                    types[index] = makeNextGenericName()
                }
            }
        }

        // Disambiguate arrays
        func parameter(for type: String) -> String {
            let name: String
            if type == "[String: AnyJSON]" {
                name = "object"
            } else {
                name = makePropertyName(type.components(separatedBy: ".").last ?? "").rawValue
            }
            guard options.pluralizeProperties else { return name }
            let isArray = type.starts(with: "[") && !type.contains( ":") // TODO: Refactor
            return isArray ? name.pluralized() : name
        }

        // TODO: Find a better way to dismabiguate this (test it on Soundcloud spec)
        return types.map { parameter(for: $0!.description) }.disambiguateDuplicateNames()
    }

    // MARK: - Typealiases

    private func makeTypealiasArray(name: TypeName, info: JSONSchema.CoreContext<JSONTypeFormat.ArrayFormat>, details: JSONSchema.ArrayContext, context: Context) throws -> Declaration {
        guard var item = details.items else {
            throw GeneratorError("Missing array item type")
        }
        // Nullable items (`type: [T, "null"]`, or `anyOf` of one schema plus
        // `{type: null}`) generate as `[T?]` so `null` elements decode.
        var isNullableItem = item.nullable
        if let inner = nullableCompositionInnerSchema(item) {
            item = inner
            isNullableItem = true
        }
        func element(_ type: TypeIdentifier) -> TypeIdentifier {
            isNullableItem ? type.asOptional() : type
        }
        let itemName = TypeIdentifier.userDefined(name: makeNestedElementTypeName(for: name.rawValue, context: context))
        let decl = try _makeDeclaration(name: itemName.name, schema: item, context: context)
        switch decl {
        case let decl as TypealiasDeclaration:
            return TypealiasDeclaration(name: name, type: element(decl.type).asArray(), nested: decl.nested)
        default:
            return TypealiasDeclaration(name: name, type: element(itemName).asArray(), nested: decl)
        }
    }

    // MARK: - Enums

    func makeStringEnum(name: TypeName, info: JSONSchemaContext) throws -> Declaration {
        let values = (info.allowedValues ?? []).map(\.value).compactMap { $0 as? String }
        guard !values.isEmpty else {
            throw GeneratorError("Enum \"\(name)\" has no values")
        }

        let caseNames: [PropertyName] = values.map {
            if !options.rename.enumCases.isEmpty {
                if let name = options.rename.enumCases["\(name.rawValue).\($0)"] {
                    return makePropertyName(name)
                }
                if let name = options.rename.enumCases[$0] {
                    return makePropertyName(name)
                }
            }
            let name = sanitizeEnumCaseName($0)
                .trimmingCharacters(in: .whitespaces)
            // TODO: Is this expected behavior? Or does it mean "nullable"?
            return name.isEmpty ? PropertyName("empty") : makePropertyName(name)
        }
        var deduplicator = NameDeduplicator()
        let cases: [EnumOfStringsDeclaration.Case] = zip(values, caseNames).map { value, name in
            let caseName = deduplicator.add(name: name.rawValue)
            return EnumOfStringsDeclaration.Case(name: caseName, key: value)
        }
        return EnumOfStringsDeclaration(name: name, cases: cases, metadata: .init(info))
    }

    private func isEnum(_ info: JSONSchemaContext) -> Bool {
        options.generate.contains(.enums) && info.allowedValues != nil
    }

    // MARK: - Property

    func makeProperty(key: String, schema: JSONSchema, isRequired: Bool, in context: Context, isInlined: Bool? = nil) throws -> Property {
        func rename(key: String) -> String {
            if !options.rename.properties.isEmpty {
                let names = context.parents.map { $0.name.rawValue } + [key]
                for i in names.indices {
                    if let name = options.rename.properties[names[i...].joined(separator: ".")] {
                        return name
                    }
                }
            }
            
            return key
        }

        /**
        Strips the parent name of enum cases within objects that are `oneOf` / `allOf` / `anyOf` of 
        nested references.

        Given:

        ```
        Parent
        ├── ParentA
        └── ParentB
        ```

        Disabled:

        ```swift
        public enum Parent: Codable {
            case parentA(ParentA)
            case parentB(ParentB)
        }
        ``` 

        Enabled:

        ```swift
        public enum Parent: Codable {
            case a(ParentA)
            case b(ParentB)
        }
        ``` 

        */
        
        var propertyIdentifier = key
        
        if options.entities.stripParentNameInNestedObjects,
            case .reference(let ref, _) = schema.value,
            let parentName = context.parents.first?.name.rawValue,
            let ownName = ref.name {
            let prefix = ownName.commonPrefix(with: parentName)

            propertyIdentifier = String(ownName.dropFirst(prefix.count))
        }
        
        let propertyName = makePropertyName(rename(key: propertyIdentifier))

        func property(type: TypeIdentifier, info: JSONSchemaContext?, nested: Declaration? = nil) -> Property {
            let nullable = info?.nullable ?? false
            let isOptional = !isRequired || nullable
            var type = type
            if context.isPatch && isOptional && options.paths.makeOptionalPatchParametersDoubleOptional {
                type = type.asPatchParameter()
            }
            var defaultValue: String?
            if options.entities.includeDefaultValues {
                if type.isBool {
                    defaultValue = (info?.defaultValue?.value as? Bool).map { $0 ? "true" : "false" }
                }
            }
            
            var propertyName = propertyName
            
            if type.isBool && options.useSwiftyPropertyNames {
                propertyName = propertyName.asBoolean(options)
            }
            
            return Property(name: propertyName,
                            type: type,
                            isOptional: isOptional,
                            key: key,
                            defaultValue: defaultValue,
                            metadata: .init(info),
                            nested: nested,
                            isInlined: isInlined,
                            isRequired: isRequired)
        }

        // TOOD: This can be done faster for primitive types (no makeTypeName)
        func makeSimpleProperty() throws -> Property {
            let decl = try _makeDeclaration(name: makeTypeName(key), schema: schema, context: context)
            switch decl {
            case let alias as TypealiasDeclaration:
                return property(type: alias.type, info: schema.coreContext, nested: alias.nested)
            default:
                return property(type: .userDefined(name: decl.name), info: schema.coreContext, nested: decl)
            }
        }

        func makeReference(reference: JSONReference<JSONSchema>, details: JSONSchema.ReferenceContext) throws -> Property {
            // TODO: Refactor (changed it to `null` to avoid issue with cycles)
            // Maybe remove dereferencing entirely?
            let info = getSchema(for: reference)?.coreContext
            let type = try getTypeIdentifier(for: makeTypeName(key), schema: schema, context: context) ?? .userDefined(name: TypeName(reference.name ?? ""))
            return property(type: type, info: info, nested: nil)
        }

        // `anyOf`/`oneOf` of a single non-null schema plus one or more `{type: null}`
        // members is just a nullable version of that schema (e.g. a nullable `$ref`,
        // which can't be expressed via a `type: [..., "null"]` array). Collapse it to
        // an optional of the sole non-null member so it generates as `T?` rather than
        // hitting the unsupported `.null` case.
        if let nullableInner = nullableCompositionInnerSchema(schema) {
            var property = try makeProperty(key: key, schema: nullableInner, isRequired: false, in: context, isInlined: isInlined)
            property.isRequired = isRequired
            return property.makingOptional()
        }

        switch schema.value {
        case .reference(let ref, let details): return try makeReference(reference: ref, details: details)
        default: return try makeSimpleProperty()
        }
    }

    /// If `schema` is an `anyOf`/`oneOf` composed of exactly one non-null member and
    /// one or more `{type: null}` members, returns that single non-null member. This is
    /// the OpenAPI 3.1 way to express a nullable `$ref` (a `type: [..., "null"]` array
    /// can't hold a reference), and it should generate as an optional of the inner type.
    private func nullableCompositionInnerSchema(_ schema: JSONSchema) -> JSONSchema? {
        let schemas: [JSONSchema]
        switch schema.value {
        case .any(let of, _), .one(let of, _):
            schemas = of
        default:
            return nil
        }
        guard schemas.contains(where: { $0.isNull }) else { return nil }
        let nonNull = schemas.filter { !$0.isNull }
        guard nonNull.count == 1 else { return nil }
        return nonNull[0]
    }

    private func getSchema(for reference: JSONReference<JSONSchema>) -> JSONSchema? {
        guard let key = OpenAPI.ComponentKey(rawValue: reference.name ?? "") else {
            return nil
        }
        // We don't need to dereference the whole thing (including all properties).
        return spec.components.schemas[key]
    }
}

private extension OpenAPI.Discriminator {
    var schemaMapping: [String: JSONReference<JSONSchema>]? {
        get throws {
            try mapping?.mapValues { value in
                if value.hasPrefix("#") {
                    return .internal(.path(.init(rawValue: value)))
                } else if let url = URL(string: value) {
                    return .external(url)
                } else {
                    throw GeneratorError("Expected mapping value '\(value)' to be a valid reference")
                }
            }
        }
    }
}

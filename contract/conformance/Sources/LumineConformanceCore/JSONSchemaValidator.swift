import Foundation

/// Pure-Swift JSON Schema Draft 2020-12 validator covering all keywords used in `contract/schemas/`.
public enum JSONSchemaValidator {
    public static func validate(
        _ instance: JSONValue,
        against schema: JSONValue,
        rootSchema: JSONValue? = nil,
        path: String = "$"
    ) -> [String] {
        let root = rootSchema ?? schema
        guard case .object(let schemaObj) = schema else {
            if case .bool(let allowed) = schema {
                return allowed ? [] : ["\(path): value disallowed by false schema"]
            }
            return ["\(path): invalid schema node"]
        }

        var errors: [String] = []

        if let ref = schemaObj["$ref"]?.stringValue {
            do {
                let target = try resolveRef(ref, in: root)
                return validate(instance, against: target, rootSchema: root, path: path)
            } catch {
                return ["\(path): \(error)"]
            }
        }

        if let typeNode = schemaObj["type"] {
            let expectedTypes: [String]
            switch typeNode {
            case .string(let s):
                expectedTypes = [s]
            case .array(let arr):
                expectedTypes = arr.compactMap { $0.stringValue }
            default:
                expectedTypes = []
            }
            if !expectedTypes.contains(where: { matchesType(instance, $0) }) {
                errors.append("\(path): expected type \(expectedTypes), got \(instance.jsonTypeName) (\(instance))")
                return errors
            }
        }

        if let expectedConst = schemaObj["const"] {
            if !instance.jsonEquals(expectedConst) {
                errors.append("\(path): expected const \(expectedConst), got \(instance)")
            }
        }

        if let enumValues = schemaObj["enum"]?.arrayValue {
            if !enumValues.contains(where: { instance.jsonEquals($0) }) {
                errors.append("\(path): value \(instance) not in enum \(enumValues)")
            }
        }

        if case .string(let str) = instance {
            if let minLen = schemaObj["minLength"]?.intValue, str.count < minLen {
                errors.append("\(path): string length \(str.count) < minLength \(minLen)")
            }
            if let maxLen = schemaObj["maxLength"]?.intValue, str.count > maxLen {
                errors.append("\(path): string length \(str.count) > maxLength \(maxLen)")
            }
            if let pattern = schemaObj["pattern"]?.stringValue {
                do {
                    let regex = try NSRegularExpression(pattern: pattern, options: [])
                    let range = NSRange(str.startIndex..<str.endIndex, in: str)
                    if regex.firstMatch(in: str, options: [], range: range) == nil {
                        errors.append("\(path): string \(str.debugDescription) does not match pattern \(pattern.debugDescription)")
                    }
                } catch {
                    errors.append("\(path): invalid regex pattern \(pattern.debugDescription): \(error)")
                }
            }
        }

        if let numVal = instance.doubleValue {
            if let minVal = schemaObj["minimum"]?.doubleValue, numVal < minVal {
                errors.append("\(path): \(numVal) < minimum \(minVal)")
            }
            if let maxVal = schemaObj["maximum"]?.doubleValue, numVal > maxVal {
                errors.append("\(path): \(numVal) > maximum \(maxVal)")
            }
            if let exMin = schemaObj["exclusiveMinimum"]?.doubleValue, numVal <= exMin {
                errors.append("\(path): \(numVal) <= exclusiveMinimum \(exMin)")
            }
            if let exMax = schemaObj["exclusiveMaximum"]?.doubleValue, numVal >= exMax {
                errors.append("\(path): \(numVal) >= exclusiveMaximum \(exMax)")
            }
        }

        if case .array(let arr) = instance {
            if let minItems = schemaObj["minItems"]?.intValue, arr.count < minItems {
                errors.append("\(path): array length \(arr.count) < minItems \(minItems)")
            }
            if let maxItems = schemaObj["maxItems"]?.intValue, arr.count > maxItems {
                errors.append("\(path): array length \(arr.count) > maxItems \(maxItems)")
            }

            var prefixCount = 0
            if let prefixItems = schemaObj["prefixItems"]?.arrayValue {
                prefixCount = prefixItems.count
                for (idx, subSchema) in prefixItems.enumerated() where idx < arr.count {
                    errors.append(contentsOf: validate(arr[idx], against: subSchema, rootSchema: root, path: "\(path)[\(idx)]"))
                }
            }

            if let itemsSchema = schemaObj["items"] {
                switch itemsSchema {
                case .bool(false):
                    if arr.count > prefixCount {
                        errors.append("\(path): unexpected extra array items beyond index \(prefixCount - 1)")
                    }
                case .bool(true):
                    break
                case .object:
                    if prefixCount < arr.count {
                        for idx in prefixCount..<arr.count {
                            errors.append(contentsOf: validate(arr[idx], against: itemsSchema, rootSchema: root, path: "\(path)[\(idx)]"))
                        }
                    }
                default:
                    break
                }
            }
        }

        if case .object(let dict) = instance {
            if let requiredKeys = schemaObj["required"]?.arrayValue {
                for req in requiredKeys {
                    if let key = req.stringValue, dict[key] == nil {
                        errors.append("\(path): missing required property '\(key)'")
                    }
                }
            }

            let props = schemaObj["properties"]?.objectValue ?? [:]
            let addl = schemaObj["additionalProperties"]

            for key in dict.keys.sorted() {
                let val = dict[key]!
                let childPath = "\(path).\(key)"
                if let propSchema = props[key] {
                    errors.append(contentsOf: validate(val, against: propSchema, rootSchema: root, path: childPath))
                } else if let addl = addl {
                    switch addl {
                    case .bool(false):
                        errors.append("\(path): additional property '\(key)' is not allowed")
                    case .bool(true):
                        break
                    case .object:
                        errors.append(contentsOf: validate(val, against: addl, rootSchema: root, path: childPath))
                    default:
                        break
                    }
                }
            }
        }

        if let anyOf = schemaObj["anyOf"]?.arrayValue {
            let anyPassed = anyOf.contains { validate(instance, against: $0, rootSchema: root, path: path).isEmpty }
            if !anyPassed {
                errors.append("\(path): value failed all anyOf branches")
            }
        }

        if let oneOf = schemaObj["oneOf"]?.arrayValue {
            let matchCount = oneOf.filter { validate(instance, against: $0, rootSchema: root, path: path).isEmpty }.count
            if matchCount != 1 {
                errors.append("\(path): expected exactly 1 matching oneOf branch, got \(matchCount)")
            }
        }

        if let ifSchema = schemaObj["if"] {
            let condPassed = validate(instance, against: ifSchema, rootSchema: root, path: path).isEmpty
            if condPassed, let thenSchema = schemaObj["then"] {
                errors.append(contentsOf: validate(instance, against: thenSchema, rootSchema: root, path: path))
            } else if !condPassed, let elseSchema = schemaObj["else"] {
                errors.append(contentsOf: validate(instance, against: elseSchema, rootSchema: root, path: path))
            }
        }

        return errors
    }

    private static func matchesType(_ value: JSONValue, _ expected: String) -> Bool {
        switch expected {
        case "null":
            return value.isNull
        case "boolean":
            if case .bool = value { return true }
            return false
        case "integer":
            switch value {
            case .integer:
                return true
            case .double(let d):
                return d.isFinite && d.rounded(.towardZero) == d
            default:
                return false
            }
        case "number":
            switch value {
            case .integer, .double:
                return true
            default:
                return false
            }
        case "string":
            if case .string = value { return true }
            return false
        case "array":
            if case .array = value { return true }
            return false
        case "object":
            if case .object = value { return true }
            return false
        default:
            return false
        }
    }

    private static func resolveRef(_ ref: String, in root: JSONValue) throws -> JSONValue {
        guard ref.hasPrefix("#/") else {
            throw ConformanceError("Unsupported external $ref: \(ref)")
        }
        let segments = ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
        var node = root
        for rawSeg in segments {
            let key = String(rawSeg)
                .replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            guard let next = node[key] else {
                throw ConformanceError("Unresolved $ref segment '\(key)' in \(ref)")
            }
            node = next
        }
        return node
    }
}

import CoreFoundation
import Foundation

/// Strict Sendable JSON AST preserving Boolean vs Integer vs Floating-Point distinction.
public indirect enum JSONValue: Sendable, Equatable, CustomStringConvertible {
    case null
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public static func parse(data: Data) throws -> JSONValue {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return try fromFoundation(raw)
    }

    public static func parse(string: String) throws -> JSONValue {
        guard let data = string.data(using: .utf8) else {
            throw ConformanceError("Invalid UTF-8 string")
        }
        return try parse(data: data)
    }

    public static func fromFoundation(_ value: Any) throws -> JSONValue {
        if value is NSNull {
            return .null
        }
        if let str = value as? String {
            return .string(str)
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let objCType = String(cString: num.objCType)
            if objCType == "d" || objCType == "f" {
                return .double(num.doubleValue)
            }
            return .integer(num.int64Value)
        }
        if let arr = value as? [Any] {
            return .array(try arr.map { try fromFoundation($0) })
        }
        if let dict = value as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = try fromFoundation(v)
            }
            return .object(out)
        }
        throw ConformanceError("Unsupported JSON value type: \(type(of: value))")
    }

    public func toFoundation() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let b):
            return NSNumber(value: b)
        case .integer(let i):
            return NSNumber(value: i)
        case .double(let d):
            return NSNumber(value: d)
        case .string(let s):
            return s
        case .array(let a):
            return a.map { $0.toFoundation() }
        case .object(let o):
            var dict: [String: Any] = [:]
            dict.reserveCapacity(o.count)
            for (k, v) in o {
                dict[k] = v.toFoundation()
            }
            return dict
        }
    }

    public func toJSONData(sortedKeys: Bool = true) throws -> Data {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed]
        if sortedKeys {
            options.insert(.sortedKeys)
        }
        return try JSONSerialization.data(withJSONObject: toFoundation(), options: options)
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .integer(let i):
            return Int(exactly: i)
        case .double(let d):
            if d.isFinite && d.rounded(.towardZero) == d {
                return Int(exactly: d)
            }
            return nil
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .integer(let i):
            return Double(i)
        case .double(let d):
            return d
        default:
            return nil
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard case .array(let arr) = self, index >= 0, index < arr.count else { return nil }
        return arr[index]
    }

    /// JSON Schema equality: numbers are equal by numeric value, never equal to booleans.
    public func jsonEquals(_ other: JSONValue) -> Bool {
        switch (self, other) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.integer(let a), .integer(let b)):
            return a == b
        case (.integer(let a), .double(let b)):
            return Double(a) == b
        case (.double(let a), .integer(let b)):
            return a == Double(b)
        case (.double(let a), .double(let b)):
            return a == b
        case (.string(let a), .string(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.jsonEquals($1) }
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for (k, v) in a {
                guard let bv = b[k], v.jsonEquals(bv) else { return false }
            }
            return true
        default:
            return false
        }
    }

    public var jsonTypeName: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .integer: return "integer"
        case .double: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    public var description: String {
        if let data = try? toJSONData(sortedKeys: true), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "<JSONValue>"
    }
}

public struct ConformanceError: Error, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

import Foundation

public struct ParsedActionOutput: Sendable, Equatable {
    public let thought: String?
    public let dx: Int
    public let dy: Int
    public let wheel: Int
    public let keySlices: [[String]]

    public init(thought: String?, dx: Int, dy: Int, wheel: Int, keySlices: [[String]]) {
        self.thought = thought
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.keySlices = keySlices
    }
}

/// Validates Lumine 2 action & optional thought outputs per ML-ADR-0002.
public enum ActionGrammar {
    public static let stopIDs: [Int] = [248078, 248046]
    public static let actionStart = "<|action_start|>"
    public static let actionEnd = "<|action_end|>"
    public static let actionSep = "<|action_sep|>"
    public static let thoughtStart = "<|thought_start|>"
    public static let thoughtEnd = "<|thought_end|>"
    public static let forbiddenNativeThink: [String] = ["<think>", "</think>"]
    public static let maxMouseDelta = 10_000
    public static let maxWheelDelta = 120

    public static let validKeysLowercased: Set<String> = [
        "lb", "rb", "mb", "lmb", "rmb", "mmb",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
        "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
        "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
        "caps", "capslock", "esc", "escape",
        "alt", "ctrl", "shift", "lalt", "lctrl", "lshift",
        "ralt", "rctrl", "rshift", "altright", "ctrlright", "shiftright",
        "space", "tab", "backspace", "enter", "printscreen", "insert", "delete",
        "pageup", "pagedown", "end", "home", "left", "up", "right", "down",
        ";", "=", ",", "-", ".", "/", "`", "[", "\\", "]", "'",
    ]

    public static func parseAndValidate(
        _ content: String,
        requireExactSixSlices: Bool = true,
        forbidThought: Bool = false
    ) throws -> ParsedActionOutput {
        guard !content.isEmpty else {
            throw ConformanceError("Assistant content must be a non-empty string")
        }
        for bad in forbiddenNativeThink {
            if content.contains(bad) {
                throw ConformanceError("Forbidden Qwen3.5 native thinking marker '\(bad)' found in output")
            }
        }
        guard countOccurrences(of: actionStart, in: content) == 1,
              countOccurrences(of: actionEnd, in: content) == 1
        else {
            throw ConformanceError("Output must contain exactly one <|action_start|>...<|action_end|> block")
        }

        guard let startRange = content.range(of: actionStart),
              let endRange = content.range(of: actionEnd),
              startRange.upperBound <= endRange.lowerBound
        else {
            throw ConformanceError("Malformed <|action_start|>/<|action_end|> boundaries")
        }

        let prefix = String(content[..<startRange.lowerBound])
        let actionBody = String(content[startRange.upperBound..<endRange.lowerBound])
        let trailing = String(content[endRange.upperBound...])
        if !trailing.isEmpty {
            throw ConformanceError("Output must end with <|action_end|> and no trailing characters")
        }

        var thought: String? = nil
        if !prefix.isEmpty {
            if forbidThought {
                throw ConformanceError("Thought block is forbidden in action_only / instant mode")
            }
            guard prefix.hasPrefix(thoughtStart), prefix.hasSuffix(thoughtEnd),
                  countOccurrences(of: thoughtStart, in: prefix) == 1,
                  countOccurrences(of: thoughtEnd, in: prefix) == 1
            else {
                throw ConformanceError("Prefix before <|action_start|> must be enclosed in <|thought_start|>...<|thought_end|>")
            }
            let innerStart = prefix.index(prefix.startIndex, offsetBy: thoughtStart.count)
            let innerEnd = prefix.index(prefix.endIndex, offsetBy: -thoughtEnd.count)
            thought = String(prefix[innerStart..<innerEnd])
        } else if content.contains(thoughtStart) || content.contains(thoughtEnd) {
            throw ConformanceError("Thought markers may not appear inside action block")
        }

        let parts = actionBody.components(separatedBy: actionSep)
        guard !parts.isEmpty else {
            throw ConformanceError("Empty action body")
        }

        let mouseTokens = parts[0].split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard mouseTokens.count == 3 else {
            throw ConformanceError("Mouse block must have 3 integers (dx dy wheel), got '\(parts[0])'")
        }
        let mouseInts = try mouseTokens.map { tok -> Int in
            guard isStrictSignedInteger(tok), let val = Int(tok) else {
                throw ConformanceError("Invalid mouse integer token '\(tok)'")
            }
            return val
        }
        let (dx, dy, wheel) = (mouseInts[0], mouseInts[1], mouseInts[2])
        if abs(dx) > maxMouseDelta || abs(dy) > maxMouseDelta || abs(wheel) > maxWheelDelta {
            throw ConformanceError("Mouse/wheel values out of protocol bounds: (\(dx), \(dy), \(wheel))")
        }

        let rawSlices = Array(parts.dropFirst())
        if requireExactSixSlices {
            guard rawSlices.count == 6 else {
                throw ConformanceError("Expected exactly 6 action slices (30 Hz / 200 ms), got \(rawSlices.count)")
            }
        } else {
            guard (1...6).contains(rawSlices.count) else {
                throw ConformanceError("Expected 1..6 action slices, got \(rawSlices.count)")
            }
        }

        var keySlices: [[String]] = []
        keySlices.reserveCapacity(rawSlices.count)
        for (idx, slice) in rawSlices.enumerated() {
            let keys = slice.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            for k in keys {
                if !validKeysLowercased.contains(k.lowercased()) {
                    throw ConformanceError("Unsupported key '\(k)' in slice \(idx)")
                }
            }
            keySlices.append(keys)
        }

        return ParsedActionOutput(thought: thought, dx: dx, dy: dy, wheel: wheel, keySlices: keySlices)
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    private static func isStrictSignedInteger(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        var idx = token.startIndex
        if token[idx] == "+" || token[idx] == "-" {
            idx = token.index(after: idx)
            if idx == token.endIndex { return false }
        }
        return token[idx...].allSatisfy { $0.isASCII && $0.isNumber }
    }
}

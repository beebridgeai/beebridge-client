import Foundation
import TOMLDecoder
#if SWIFT_PACKAGE
import CredentialVault
#endif

// Number lexemes in JSON are kept verbatim. TOML numbers keep their native integer or float type.
indirect enum RouteValue: Codable, Equatable {
    case object([String: RouteValue])
    case array([RouteValue])
    case string(String)
    case bool(Bool)
    case number(String)
    case temporal(String)
    case null

    var string: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    var object: [String: RouteValue]? {
        if case .object(let values) = self { return values }
        return nil
    }

    func value(at path: [String]) throws -> RouteValue? {
        var current = self
        for key in path {
            guard let values = current.object else { throw RouteProblem.invalid }
            guard let child = values[key] else { return nil }
            current = child
        }
        return current
    }

    mutating func set(_ value: RouteValue?, at path: ArraySlice<String>) throws {
        guard let key = path.first, var values = object else { throw RouteProblem.invalid }
        if path.count == 1 {
            values[key] = value
        } else if values[key] != nil || value != nil {
            var child = values[key] ?? .object([:])
            try child.set(value, at: path.dropFirst())
            values[key] = child
        }
        self = .object(values)
    }

    static func parse(_ data: Data, for tool: ClientTool) throws -> RouteValue {
        guard let source = String(data: data, encoding: .utf8) else { throw RouteProblem.invalid }
        if source.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return .object([:]) }
        do {
            if tool == .codex {
                try checkTOMLNesting(source)
                return try fromTOML([String: Any](TOMLTable(source: source)))
            }
            var parser = RouteJSONParser(bytes: Array(data))
            return try parser.parse()
        } catch {
            // Parser diagnostics can include settings values and lines with credentials.
            throw RouteProblem.invalid
        }
    }

    func encode(for tool: ClientTool) throws -> Data {
        guard let dictionary = object else { throw RouteProblem.invalid }
        let text: String
        if tool == .codex {
            var sections = [String]()
            appendTOMLSections(dictionary, path: [], to: &sections)
            text = sections.joined(separator: "\n")
        } else {
            text = jsonText(depth: 0) + "\n"
        }
        let bytes = Data(text.utf8)
        guard bytes.count <= RouteDirectory.configLimit, try Self.parse(bytes, for: tool) == self else {
            throw RouteProblem("无法无损合并此配置，请检查文件中的自定义设置。")
        }
        return bytes
    }

    /// Patch verified root string assignments and preserve the rest of the TOML verbatim.
    static func editCodexRoute(_ data: Data, fields: [RouteField], expecting document: RouteValue) throws -> Data {
        let bytes = Array(data)
        var keys = Set(fields.filter { $0.before != nil }.map { $0.path[0] })
        let newline = bytes.firstIndex(of: 10).map { $0 > 0 && bytes[$0 - 1] == 13 ? "\r\n" : "\n" } ?? "\n"
        var result = Data()
        for field in fields {
            if let value = field.after { result.append(contentsOf: "\(field.path[0]) = \(value.tomlText)\(newline)".utf8) }
        }
        var start = 0, retained = 0, index = 0, depth = 0
        var equals: Int?
        func finishAssignment(at end: Int) {
            defer { start = end; equals = nil }
            guard let equals else { return }
            let key = String(decoding: bytes[start..<equals], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let name: String
            if key.first == "\"" || key.first == "'" {
                guard let decoded = try? TOMLTable(source: key + " = ''"), let first = decoded.keys.first else { return }
                name = first
            } else { name = key }
            guard keys.remove(name) != nil else { return }
            result.append(contentsOf: bytes[retained..<start])
            retained = end
        }

        root: while index < bytes.count && !keys.isEmpty {
            let byte = bytes[index]
            switch byte {
            case 34, 39: index = endOfTOMLString(bytes, from: index); continue
            case 35:
                while index < bytes.count, bytes[index] != 10 { index += 1 }
                continue
            case 91 where depth == 0 && equals == nil: break root
            case 91, 123: depth += 1
            case 93, 125: depth -= 1
            case 61 where depth == 0 && equals == nil: equals = index
            case 10 where depth == 0: finishAssignment(at: index + 1)
            default: break
            }
            index += 1
        }
        if index == bytes.count { finishAssignment(at: index) }
        result.append(contentsOf: bytes[retained...])
        guard keys.isEmpty, result.count <= RouteDirectory.configLimit, try parse(result, for: .codex) == document else {
            throw RouteProblem("无法无损合并当前 Codex 路由。请检查顶层设置。")
        }
        return result
    }

    private static func quote(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 34: result += "\\\""
            case 92: result += "\\\\"
            case 0...31, 127: result += String(format: "\\u%04X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    private var tomlText: String {
        switch self {
        case .object(let values):
            return "{" + values.keys.sorted().map { Self.tomlKey($0) + " = " + values[$0]!.tomlText }.joined(separator: ", ") + "}"
        case .array(let values): return "[" + values.map(\.tomlText).joined(separator: ", ") + "]"
        case .string(let value): return Self.quote(value)
        case .bool(let value): return String(value)
        case .number(let value), .temporal(let value): return value
        case .null: return "null"
        }
    }

    private static func tomlKey(_ key: String) -> String {
        let bare = !key.isEmpty && key.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
        return bare ? key : quote(key)
    }

    private func appendTOMLSections(_ values: [String: RouteValue], path: [String], to sections: inout [String]) {
        let keys = values.keys.sorted()
        var lines = path.isEmpty ? [] : ["[" + path.map(Self.tomlKey).joined(separator: ".") + "]"]
        for key in keys {
            let value = values[key]!
            if value.object == nil { lines.append(Self.tomlKey(key) + " = " + value.tomlText) }
        }
        if !lines.isEmpty { sections.append(lines.joined(separator: "\n") + "\n") }
        for key in keys {
            if let child = values[key]?.object { appendTOMLSections(child, path: path + [key], to: &sections) }
        }
    }

    private func jsonText(depth: Int) -> String {
        switch self {
        case .object(let values):
            if values.isEmpty { return "{}" }
            let nested = String(repeating: "  ", count: depth + 1)
            let current = String(repeating: "  ", count: depth)
            let entries = values.keys.sorted().map { key in
                nested + Self.quote(key) + ": " + values[key]!.jsonText(depth: depth + 1)
            }
            return "{\n" + entries.joined(separator: ",\n") + "\n" + current + "}"
        case .array(let values): return "[" + values.map { $0.jsonText(depth: depth + 1) }.joined(separator: ", ") + "]"
        case .string(let value): return Self.quote(value)
        case .bool(let value): return String(value)
        case .number(let value), .temporal(let value): return value
        case .null: return "null"
        }
    }

    private static func fromTOML(_ value: Any) throws -> RouteValue {
        switch value {
        case let value as [String: Any]: return .object(try value.mapValues(fromTOML))
        case let value as [Any]: return .array(try value.map(fromTOML))
        case let value as String: return .string(value)
        case let value as Bool: return .bool(value)
        case let value as Int64: return .number(String(value))
        case let value as Double: return .number(String(value))
        case let value as OffsetDateTime: return .temporal(value.description)
        case let value as LocalDateTime: return .temporal(value.description)
        case let value as LocalDate: return .temporal(value.description)
        case let value as LocalTime: return .temporal(value.description)
        default: throw RouteProblem.invalid
        }
    }

    /// Bound both container recursion and dotted-key depth before passing text to the parser.
    /// Quoted strings, including multiline forms, and comments are opaque to this resource check.
    private static func checkTOMLNesting(_ source: String) throws {
        let bytes = Array(source.utf8)
        var index = 0
        var depth = 0
        var dots = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case 34, 39:
                index = endOfTOMLString(bytes, from: index - 1)
            case 35:
                while index < bytes.count, bytes[index] != 10 { index += 1 }
            case 91, 123: depth += 1
            case 93, 125: depth = max(0, depth - 1)
            case 46: dots += 1
            case 10, 44, 61: dots = 0
            default: break
            }
            if depth > 64 || dots > 64 { throw RouteProblem.invalid }
        }
    }

    private static func endOfTOMLString(_ bytes: [UInt8], from start: Int) -> Int {
        let quote = bytes[start]
        var index = start + 1
        let multiline = index + 1 < bytes.count && bytes[index] == quote && bytes[index + 1] == quote
        if multiline { index += 2 }
        while index < bytes.count {
            let next = bytes[index]
            index += 1
            if next == 92 && quote == 34 { index = min(bytes.count, index + 1); continue }
            guard next == quote else { continue }
            if !multiline { break }
            if index + 1 < bytes.count, bytes[index] == quote, bytes[index + 1] == quote {
                index += 2
                while index < bytes.count, bytes[index] == quote { index += 1 }
                break
            }
        }
        return index
    }
}

// Foundation JSONSerialization discards duplicate keys and can round large numbers. This
// scan keeps exact number tokens and rejects duplicate keys before any settings are changed.
private struct RouteJSONParser {
    let bytes: [UInt8]
    private var index = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func parse() throws -> RouteValue {
        let value = try value(depth: 0)
        guard value.object != nil, peek() == nil else { throw RouteProblem.invalid }
        return value
    }

    private mutating func peek() -> UInt8? {
        while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
        return index < bytes.count ? bytes[index] : nil
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek() == byte else { return false }
        index += 1
        return true
    }

    private mutating func value(depth: Int) throws -> RouteValue {
        guard depth <= 64 else { throw RouteProblem.invalid }
        guard let token = peek() else { throw RouteProblem.invalid }
        switch token {
        case 123:
            index += 1
            var values = [String: RouteValue]()
            if take(125) { return .object(values) }
            repeat {
                let key = try string()
                guard values[key] == nil, take(58) else { throw RouteProblem.invalid }
                values[key] = try value(depth: depth + 1)
            } while take(44)
            guard take(125) else { throw RouteProblem.invalid }
            return .object(values)
        case 91:
            index += 1
            var values = [RouteValue]()
            if take(93) { return .array(values) }
            repeat { values.append(try value(depth: depth + 1)) } while take(44)
            guard take(93) else { throw RouteProblem.invalid }
            return .array(values)
        case 34: return .string(try string())
        case 116: try literal("true"); return .bool(true)
        case 102: try literal("false"); return .bool(false)
        case 110: try literal("null"); return .null
        case 45, 48...57: return .number(try number())
        default: throw RouteProblem.invalid
        }
    }

    private mutating func literal(_ expected: String) throws {
        guard bytes[index...].starts(with: expected.utf8) else { throw RouteProblem.invalid }
        index += expected.utf8.count
    }

    private mutating func string() throws -> String {
        guard take(34) else { throw RouteProblem.invalid }
        let start = index - 1
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 92 {
                guard index < bytes.count else { throw RouteProblem.invalid }
                index += 1
            } else if byte == 34 {
                return try JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
            } else if byte < 32 {
                throw RouteProblem.invalid
            }
        }
        throw RouteProblem.invalid
    }

    private mutating func number() throws -> String {
        let start = index
        if bytes[index] == 45 { index += 1 }
        if index < bytes.count, bytes[index] == 48 {
            index += 1
        } else {
            try digits()
        }
        if index < bytes.count, bytes[index] == 46 {
            index += 1
            try digits()
        }
        if index < bytes.count, bytes[index] == 69 || bytes[index] == 101 {
            index += 1
            if index < bytes.count, bytes[index] == 43 || bytes[index] == 45 { index += 1 }
            try digits()
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func digits() throws {
        let start = index
        while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
        guard index > start else { throw RouteProblem.invalid }
    }
}

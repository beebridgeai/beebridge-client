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
        try editCodexRoute(data, fields: fields, expecting: document, prependRoot: true)
    }

    static func editManagedCodexRoute(_ data: Data, fields: [RouteField], removing parents: [[String]] = [],
                                      expecting document: RouteValue, provider: CodexProvider = .standard) throws -> Data {
        try editCodexRoute(data, fields: fields, removing: parents, expecting: document, prependRoot: false, provider: provider)
    }

    private static func editCodexRoute(_ data: Data, fields: [RouteField], removing parents: [[String]] = [],
                                       expecting document: RouteValue, prependRoot: Bool,
                                       provider: CodexProvider = .standard) throws -> Data {
        let bytes = Array(data)
        let newline = tomlNewline(bytes)
        let changed = fields.filter { $0.before != $0.after }
        let remaining = changed.filter { $0.before == nil }
        do {
            let statements = try codexRouteStatements(bytes)
            let scopes = Set(statements.lazy.filter(\.isHeader).map(\.scope)).union([[]])
            var additions = [[String]: [RouteField]]()
            for field in remaining {
                let scope = scopes.filter { field.path.count > $0.count && field.path.starts(with: $0) }
                    .max { $0.count < $1.count } ?? []
                additions[scope, default: []].append(field)
            }
            let inlinePaths = statements.compactMap { statement -> [String]? in
                guard let start = statement.valueStart, bytes[start] == 123 else { return nil }
                return statement.path
            }
            var result = Data()
            var handled = Set(remaining.filter { field in inlinePaths.contains { field.path.starts(with: $0) } }.map(\.path))
            var anchored = false
            func addFields(in scope: [String]) {
                for field in additions[scope] ?? [] where !handled.contains(field.path) {
                    if result.last != nil && result.last != 10 { result.append(contentsOf: newline.utf8) }
                    let key = field.path.dropFirst(scope.count).map(tomlKey).joined(separator: ".")
                    if let value = field.after { result.append(contentsOf: "\(key) = \(value.tomlText)\(newline)".utf8) }
                    handled.insert(field.path)
                }
            }
            if prependRoot {
                for field in changed {
                    if let value = field.after { result.append(contentsOf: "\(field.path[0]) = \(value.tomlText)\(newline)".utf8) }
                }
                anchored = true
            }

            for statement in statements {
                if statement.isHeader {
                    if !anchored { addFields(in: []); anchored = true }
                    if parents.contains(statement.scope) {
                        if let comment = statement.comment { result.append(contentsOf: bytes[comment..<statement.range.upperBound]) }
                    } else {
                        result.append(contentsOf: bytes[statement.range])
                        addFields(in: statement.scope)
                    }
                } else if let path = statement.path, let start = statement.valueStart,
                          let field = changed.first(where: { $0.path == path }) {
                    if !prependRoot {
                        let end = bytes[start..<statement.range.upperBound].lastIndex(where: { !tomlWhitespace($0) })
                        let valueEnd = statement.comment.map { comment in
                            bytes[start..<comment].lastIndex(where: { !tomlWhitespace($0) })
                        } ?? end
                        guard let valueEnd else { throw RouteProblem.invalid }
                        if let value = field.after {
                            result.append(contentsOf: bytes[statement.range.lowerBound..<start])
                            result.append(contentsOf: value.tomlText.utf8)
                            result.append(contentsOf: bytes[(valueEnd + 1)..<statement.range.upperBound])
                        } else if statement.comment != nil {
                            result.append(contentsOf: bytes[(valueEnd + 1)..<statement.range.upperBound])
                        }
                    }
                } else if let path = statement.path, let start = statement.valueStart, bytes[start] == 123,
                          parents.contains(path) || changed.contains(where: { $0.path.starts(with: path) }) {
                    let end = try tomlValueEnd(bytes, from: start + 1, stoppingAt: [125])
                    guard bytes.indices.contains(end) else { throw RouteProblem.invalid }
                    if !parents.contains(path) {
                        let replacement = try patchInlineCodexTable(bytes, content: (start + 1)..<end, path: path, fields: changed, parents: parents)
                        result.append(contentsOf: bytes[statement.range.lowerBound...start])
                        result.append(replacement)
                        result.append(contentsOf: bytes[end..<statement.range.upperBound])
                    } else if statement.comment != nil {
                        result.append(contentsOf: bytes[(end + 1)..<statement.range.upperBound])
                    }
                } else {
                    result.append(contentsOf: bytes[statement.range])
                }
            }
            if !anchored { addFields(in: []) }
            // Dotted keys can create parent tables implicitly. Keep an empty table from the baseline.
            if let parent = try RoutePolicy(tool: .codex, provider: provider).parentPaths.first(where: {
                try !parents.contains($0) && document.value(at: $0) == .object([:])
            }), try parse(result, for: .codex).value(at: parent) == nil {
                if result.last != nil && result.last != 10 { result.append(contentsOf: newline.utf8) }
                result.append(contentsOf: "[\(parent.map(tomlKey).joined(separator: "."))]\(newline)".utf8)
            }
            guard result.count <= RouteDirectory.configLimit, try parse(result, for: .codex) == document else {
                throw RouteProblem.invalid
            }
            return result
        } catch {
            throw RouteProblem("无法无损合并当前 Codex 路由。请检查顶层设置。")
        }
    }

    private struct CodexStatement {
        let range: Range<Int>
        let scope: [String]
        let isHeader: Bool
        let path: [String]?
        let valueStart: Int?
        let comment: Int?
    }

    private static func codexRouteStatements(_ bytes: [UInt8]) throws -> [CodexStatement] {
        var statements = [CodexStatement]()
        var scope: [String]? = []
        var start = 0
        while start < bytes.count {
            let split = try tomlValueEnd(bytes, from: start, stoppingAt: [61, 35, 10])
            let isAssignment = bytes.indices.contains(split) && bytes[split] == 61
            let valueStart = isAssignment ? bytes[(split + 1)...].firstIndex(where: { !tomlWhitespace($0) }) : nil
            let suffix = try isAssignment ? tomlValueEnd(bytes, from: split + 1, stoppingAt: [35, 10]) : split
            let comment = bytes.indices.contains(suffix) && bytes[suffix] == 35 ? suffix : nil
            let end = bytes[suffix...].firstIndex(of: 10).map { $0 + 1 } ?? bytes.count
            let first = bytes[start..<split].firstIndex(where: { !tomlWhitespace($0) })
            let isHeader = first.map { bytes[$0] == 91 } ?? false
            if isHeader, let first {
                // Array-of-table headers cannot contain the managed route.
                let text = String(decoding: bytes[first..<split], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                scope = text.hasPrefix("[[") ? nil : try codexPath(text)
            }
            let path: [String]?
            if let scope, isAssignment, let first {
                path = scope + (try codexPath(String(decoding: bytes[first..<split], as: UTF8.self) + " = true"))
            } else {
                path = nil
            }
            statements.append(.init(range: start..<end, scope: scope ?? [""], isHeader: isHeader,
                                    path: path, valueStart: valueStart, comment: comment))
            start = end
        }
        return statements
    }

    private static func patchInlineCodexTable(_ bytes: [UInt8], content: Range<Int>, path: [String],
                                               fields: [RouteField], parents: [[String]]) throws -> Data {
        var kept = [Data]()
        var covered = [[String]]()
        var start = content.lowerBound
        while let first = bytes[start..<content.upperBound].firstIndex(where: { !tomlWhitespace($0) }) {
            let equals = try tomlValueEnd(bytes, from: first, stoppingAt: [61, 125])
            guard equals < content.upperBound, bytes[equals] == 61,
                  let value = bytes[(equals + 1)..<content.upperBound].firstIndex(where: { !tomlWhitespace($0) }) else {
                throw RouteProblem.invalid
            }
            let end = try tomlValueEnd(bytes, from: value, stoppingAt: [44, 125])
            guard end <= content.upperBound else { throw RouteProblem.invalid }
            let member = path + (try codexPath(String(decoding: bytes[first..<equals], as: UTF8.self) + " = true"))
            if let field = fields.first(where: { $0.path == member }) {
                if let after = field.after, let last = bytes[value..<end].lastIndex(where: { !tomlWhitespace($0) }) {
                    kept.append(Data(bytes[start..<value]) + Data(after.tomlText.utf8) + Data(bytes[(last + 1)..<end]))
                }
            } else if bytes[value] == 123, !parents.contains(member), fields.contains(where: { $0.path.starts(with: member) }) {
                let close = try tomlValueEnd(bytes, from: value + 1, stoppingAt: [125])
                let patched = try patchInlineCodexTable(bytes, content: (value + 1)..<close, path: member, fields: fields, parents: parents)
                kept.append(Data(bytes[start...value]) + patched + Data(bytes[close..<end]))
            } else if !parents.contains(member) {
                kept.append(Data(bytes[start..<end]))
            }
            covered.append(member)
            start = end == content.upperBound ? end : end + 1
        }
        for field in fields where field.before == nil && field.path.starts(with: path) &&
            !covered.contains(where: { field.path.starts(with: $0) }) {
            if let value = field.after {
                let key = field.path.dropFirst(path.count).map(tomlKey).joined(separator: ".")
                kept.append(Data(" \(key) = \(value.tomlText)".utf8))
            }
        }
        let rendered = Data(kept.joined(separator: [44]))
        let trailingStart = bytes[content].lastIndex(where: { !tomlWhitespace($0) }).map { $0 + 1 }
        // Preserve the spacing of an empty table when adding or removing its only route entries.
        if trailingStart == nil || kept.isEmpty { return rendered + Data(bytes[(trailingStart ?? content.lowerBound)..<content.upperBound]) }
        return rendered
    }

    private static func tomlValueEnd(_ bytes: [UInt8], from start: Int, stoppingAt stops: [UInt8]) throws -> Int {
        var index = start
        var depth = 0
        while index < bytes.count {
            let byte = bytes[index]
            if depth == 0, stops.contains(byte) { break }
            switch byte {
            case 34, 39: index = endOfTOMLString(bytes, from: index); continue
            case 35:
                while index < bytes.count, bytes[index] != 10 { index += 1 }
                continue
            case 91, 123: depth += 1
            case 93, 125: depth -= 1
            default: break
            }
            index += 1
        }
        guard depth == 0 else { throw RouteProblem.invalid }
        return index
    }

    private static func tomlWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    private static func codexPath(_ text: String) throws -> [String] {
        var table = try [String: Any](TOMLTable(source: text))
        var path = [String]()
        while table.count == 1, let (key, value) = table.first {
            path.append(key)
            if let nested = value as? [String: Any] { table = nested }
            else { break }
        }
        return path
    }

    private static func tomlNewline(_ bytes: [UInt8]) -> String {
        bytes.firstIndex(of: 10).map { $0 > 0 && bytes[$0 - 1] == 13 ? "\r\n" : "\n" } ?? "\n"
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

    var jsonFragment: Data { Data(jsonText(depth: 0).utf8) }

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
struct RouteJSONParser {
    let bytes: [UInt8]
    private var index = 0
    private let trackedArray: String?
    private(set) var arrayStart: Int?
    private(set) var elements = [Range<Int>]()

    init(bytes: [UInt8], tracking trackedArray: String? = nil) {
        self.bytes = bytes
        self.trackedArray = trackedArray
    }

    mutating func parse() throws -> RouteValue {
        let rootArray = trackedArray != nil && peek() == 91
        let value = try value(depth: 0, track: rootArray)
        guard (rootArray || value.object != nil), peek() == nil else { throw RouteProblem.invalid }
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

    private mutating func value(depth: Int, track: Bool = false) throws -> RouteValue {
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
                values[key] = try value(depth: depth + 1, track: depth == 0 && key == trackedArray)
            } while take(44)
            guard take(125) else { throw RouteProblem.invalid }
            return .object(values)
        case 91:
            index += 1
            if track { arrayStart = index }
            var values = [RouteValue]()
            if take(93) { return .array(values) }
            repeat {
                _ = peek()
                let start = index
                values.append(try value(depth: depth + 1))
                if track { elements.append(start..<index) }
            } while take(44)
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

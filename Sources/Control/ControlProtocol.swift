import Foundation

/// External command control (docs/AI_CONTROL_PLAN_en.md): JSON-RPC 2.0 over a
/// Unix domain socket, one message per line. Values are plain JSON objects
/// (`[String: Any]` from JSONSerialization), so commands read their
/// parameters with the helpers below.
public enum ControlProtocol {
    /// Bumped when a command's parameters or results change incompatibly.
    public static let version = 1

    /// `~/Library/Application Support/MyDAW/control.sock`.
    public static var socketURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("MyDAW", isDirectory: true)
            .appendingPathComponent("control.sock")
    }
}

/// Why a command failed. `reason` is what clients branch on; `message` is
/// for people (and the AI) to read.
public struct ControlError: Error {
    public enum Reason: String {
        case noProject = "NO_PROJECT"
        case notFound = "NOT_FOUND"
        case invalidParams = "INVALID_PARAMS"
        case engineRunning = "ENGINE_RUNNING"
        case recording = "RECORDING"
        case needsConfirmation = "NEEDS_CONFIRMATION"
        case busy = "BUSY"
        case disabled = "DISABLED"
        case methodNotFound = "METHOD_NOT_FOUND"
        case parseError = "PARSE_ERROR"
        case internalError = "INTERNAL"
    }

    public let reason: Reason
    public let message: String
    public var field: String?
    public var hint: String?
    public var data: [String: Any] = [:]

    public init(_ reason: Reason, _ message: String, field: String? = nil, hint: String? = nil, data: [String: Any] = [:]) {
        self.reason = reason
        self.message = message
        self.field = field
        self.hint = hint
        self.data = data
    }

    /// JSON-RPC error code: the standard ones where they fit, else -32001.
    var code: Int {
        switch reason {
        case .parseError: return -32700
        case .methodNotFound: return -32601
        case .invalidParams: return -32602
        case .internalError: return -32603
        default: return -32001
        }
    }

    var json: [String: Any] {
        var details = data
        details["reason"] = reason.rawValue
        if let field { details["field"] = field }
        if let hint { details["hint"] = hint }
        return ["code": code, "message": message, "data": details]
    }

    static func missing(_ field: String) -> ControlError {
        ControlError(.invalidParams, "Missing parameter '\(field)'.", field: field)
    }

    static func invalid(_ field: String, _ expected: String) -> ControlError {
        ControlError(.invalidParams, "Parameter '\(field)' must be \(expected).", field: field)
    }
}

/// A command's parameters with typed accessors that throw INVALID_PARAMS.
public struct ControlParams {
    public let values: [String: Any]

    public init(_ values: [String: Any]) {
        self.values = values
    }

    public func has(_ key: String) -> Bool {
        guard let value = values[key] else { return false }
        return !(value is NSNull)
    }

    public func raw(_ key: String) -> Any? {
        has(key) ? values[key] : nil
    }

    public func string(_ key: String) throws -> String? {
        guard let value = raw(key) else { return nil }
        guard let string = value as? String else { throw ControlError.invalid(key, "a string") }
        return string
    }

    public func requiredString(_ key: String) throws -> String {
        guard let value = try string(key) else { throw ControlError.missing(key) }
        return value
    }

    public func double(_ key: String) throws -> Double? {
        guard let value = raw(key) else { return nil }
        if let number = value as? NSNumber, !Self.isBool(number), number.doubleValue.isFinite { return number.doubleValue }
        // "nan" and "inf" are numbers to Double(String).
        if let string = value as? String, let number = Double(string), number.isFinite { return number }
        throw ControlError.invalid(key, "a number")
    }

    public func int(_ key: String) throws -> Int? {
        guard let value = try double(key) else { return nil }
        guard value.rounded() == value, abs(value) < 1e15 else { throw ControlError.invalid(key, "a whole number") }
        return Int(value)
    }

    public func bool(_ key: String) throws -> Bool? {
        guard let value = raw(key) else { return nil }
        if let number = value as? NSNumber, Self.isBool(number) { return number.boolValue }
        throw ControlError.invalid(key, "true or false")
    }

    public func object(_ key: String) throws -> [String: Any]? {
        guard let value = raw(key) else { return nil }
        guard let object = value as? [String: Any] else { throw ControlError.invalid(key, "an object") }
        return object
    }

    public func array(_ key: String) throws -> [Any]? {
        guard let value = raw(key) else { return nil }
        guard let array = value as? [Any] else { throw ControlError.invalid(key, "an array") }
        return array
    }

    /// `confirm: true`, required by destructive commands.
    public var isConfirmed: Bool {
        (try? bool("confirm")) == true
    }

    static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

/// Encoding and decoding of one line.
enum ControlJSON {
    static func decode(_ line: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
    }

    /// One line of JSON (no newline inside: JSONSerialization never writes
    /// raw newlines, it escapes them in strings).
    static func encode(_ object: Any) -> Data {
        let sanitized = sanitize(object)
        // Anything else would raise an exception `try?` cannot catch.
        if JSONSerialization.isValidJSONObject(sanitized),
           let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys, .withoutEscapingSlashes]) {
            return data
        }
        return Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Could not encode the result."}}"#.utf8)
    }

    /// Replaces values JSON cannot hold (infinite or NaN numbers, UUIDs,
    /// URLs) with ones it can.
    static func sanitize(_ value: Any) -> Any {
        // An optional stored in [String: Any] (`"folder": track.folderID`)
        // would make JSONSerialization throw an exception: unwrap it.
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first?.value else { return NSNull() }
            return sanitize(wrapped)
        }
        switch value {
        case let dictionary as [String: Any]:
            return dictionary.mapValues { sanitize($0) }
        case let array as [Any]:
            return array.map { sanitize($0) }
        case let number as Double:
            if number.isNaN { return NSNull() }
            if number.isInfinite { return number > 0 ? "inf" : "-inf" }
            return number
        case let number as Float:
            return sanitize(Double(number))
        case let uuid as UUID:
            return uuid.uuidString
        case let url as URL:
            return url.path
        default:
            return value
        }
    }
}

// mydaw-mcp: the relay between AI clients and MyDAW
// (docs/AI_CONTROL_PLAN_en.md §2).
//
// Without arguments it is an MCP server on stdin/stdout (MCPServer.swift),
// as AI clients start it:
//   claude mcp add mydaw -- /Applications/MyDAW.app/Contents/Helpers/mydaw-mcp
//
// With arguments it is the CLI (mydawctl):
//
//   mydaw-mcp ping
//   mydaw-mcp list [domain]
//   mydaw-mcp call <method> ['<json params>']
//   mydaw-mcp state [full]
//
// It talks JSON-RPC 2.0 over MyDAW's Unix domain socket, one line per message.
// Foundation only.

import Darwin
import Foundation

enum RelayError: Error, CustomStringConvertible {
    case notRunning(String)
    case io(String)
    case usage(String)

    var description: String {
        switch self {
        case .notRunning(let message), .io(let message), .usage(let message): return message
        }
    }
}

let socketPath: String = {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return support.appendingPathComponent("MyDAW/control.sock").path
}()

/// One connection to MyDAW.
final class MyDAWConnection {
    private let fd: Int32
    private var buffer = Data()
    private var nextID = 1

    init() throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RelayError.io("socket() failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes.prefix(raw.count - 1))
            raw[min(bytes.count, raw.count - 1)] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            throw RelayError.notRunning(
                "MyDAW is not accepting commands. Start MyDAW and turn on Settings > External Control (AI)."
            )
        }
    }

    deinit { close(fd) }

    /// Sends one request and returns the whole response object.
    func request(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw RelayError.io("Could not send to MyDAW: \(String(cString: strerror(errno)))")
                }
                offset += written
            }
        }
        while true {
            let line = try readLine()
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let responseID = object["id"] as? Int, responseID == id { return object }
        }
    }

    private func readLine() throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                throw RelayError.io("MyDAW closed the connection.")
            }
        }
    }
}

func printJSON(_ value: Any) {
    let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let data = try? JSONSerialization.data(withJSONObject: value, options: options.union(.fragmentsAllowed)),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

/// Prints the result, or the error to stderr with exit status 1.
func finish(_ response: [String: Any]) -> Int32 {
    if let error = response["error"] {
        FileHandle.standardError.write(Data("error: ".utf8))
        if let data = try? JSONSerialization.data(withJSONObject: error, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardError.write(data)
            FileHandle.standardError.write(Data("\n".utf8))
        }
        return 1
    }
    printJSON(response["result"] ?? NSNull())
    return 0
}

let usage = """
usage: mydaw-mcp <command>      (no command: MCP server on stdin/stdout)
  mcp                        MCP server (same as no command)
  ping                       check that MyDAW answers
  list [domain]              list commands (optionally one domain, e.g. transport)
  call <method> [json]       run a command, e.g. call transport.play '{"from":"9:1:0"}'
  state [full]               project.get_state
"""

func runCLI(_ arguments: [String]) -> Int32 {
    guard let command = arguments.first else {
        print(usage)
        return 2
    }
    do {
        let connection = try MyDAWConnection()
        switch command {
        case "ping":
            return finish(try connection.request("system.ping"))
        case "list":
            var params: [String: Any] = [:]
            if arguments.count > 1 { params["domain"] = arguments[1] }
            let response = try connection.request("system.list_commands", params)
            if let result = response["result"] as? [String: Any],
               let commands = result["commands"] as? [[String: Any]] {
                for entry in commands {
                    let name = entry["name"] as? String ?? ""
                    let summary = entry["summary"] as? String ?? ""
                    print("\(name.padding(toLength: max(24, name.count + 1), withPad: " ", startingAt: 0))\(summary)")
                }
                return 0
            }
            return finish(response)
        case "call":
            guard arguments.count >= 2 else { throw RelayError.usage(usage) }
            var params: [String: Any] = [:]
            if arguments.count >= 3 {
                guard let data = arguments[2].data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw RelayError.usage("The parameters must be a JSON object, e.g. '{\"to\":\"9:1:0\"}'.")
                }
                params = object
            }
            return finish(try connection.request(arguments[1], params))
        case "state":
            let params: [String: Any] = arguments.count > 1 && arguments[1] == "full" ? ["detail": "full"] : [:]
            return finish(try connection.request("project.get_state", params))
        default:
            throw RelayError.usage(usage)
        }
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        return 1
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || arguments == ["mcp"] {
    if arguments.isEmpty && isatty(STDIN_FILENO) != 0 {
        // Started by hand in a terminal: say how to use it instead of
        // waiting for MCP messages.
        print(usage)
        exit(2)
    }
    exit(MCPServer().run())
}
exit(runCLI(arguments))

import Foundation
import Network
import os.log

private let log = Logger(subsystem: "camfx.app", category: "mcp")

// MARK: - Minimal HTTP/1.1 server on the loopback interface

/// Serves one request per connection on 127.0.0.1 only.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request {
        var method: String
        var path: String
        /// Lower-cased names.
        var headers: [String: String]
        var body: Data
    }

    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()

        static func json(_ object: Any, status: Int = 200) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
            return Response(status: status, headers: ["Content-Type": "application/json"], body: data)
        }

        static func text(_ text: String, status: Int) -> Response {
            Response(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
        }
    }

    let port: UInt16
    private let handler: @Sendable (Request) async -> Response
    private let queue = DispatchQueue(label: "camfx.mcp.http")
    private var listener: NWListener?
    private let maxRequestSize = 4 * 1024 * 1024

    /// Called (on the server queue) with nil once listening, or with an error message.
    var onStateChange: (@Sendable (String?) -> Void)?

    init(port: UInt16, handler: @escaping @Sendable (Request) async -> Response) {
        self.port = port
        self.handler = handler
    }

    func start() {
        stop()
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    log.notice("listening on 127.0.0.1:\(self?.port ?? 0)")
                    self?.onStateChange?(nil)
                case .failed(let error):
                    log.error("listener failed: \(error.localizedDescription, privacy: .public)")
                    self?.onStateChange?(error.localizedDescription)
                default: break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onStateChange?(error.localizedDescription)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch Self.parse(buffer, limit: maxRequestSize) {
            case .request(let request):
                let handler = handler
                Task {
                    let response = await handler(request)
                    self.send(response, on: connection)
                }
            case .invalid(let status):
                send(.text("Bad request", status: status), on: connection)
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    receive(connection, buffer: buffer)
                }
            }
        }
    }

    private func send(_ response: Response, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private enum ParseResult {
        case incomplete
        case invalid(Int)
        case request(Request)
    }

    private static func parse(_ data: Data, limit: Int) -> ParseResult {
        guard data.count <= limit else { return .invalid(413) }
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return .invalid(400) }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .invalid(400) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return .invalid(411) }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= limit else { return .invalid(length < 0 ? 400 : 413) }
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return .incomplete }
        var path = String(requestLine[1])
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        return .request(Request(method: String(requestLine[0]), path: path, headers: headers, body: Data(body.prefix(length))))
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        default: "Error"
        }
    }
}

// MARK: - MCP (Streamable HTTP transport, JSON responses only, tools only)

struct MCPTool {
    var name: String
    var description: String
    var inputSchema: [String: Any]
    /// Returns MCP content blocks. Throwing reports the error to the agent as a tool error.
    var call: @MainActor ([String: Any]) async throws -> [[String: Any]]
}

struct MCPToolError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class MCPServer: @unchecked Sendable {
    static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private let tools: [MCPTool]
    private let instructions: String
    private let token: String
    private var http: LoopbackHTTPServer!

    var port: UInt16 { http.port }
    var onStateChange: (@Sendable (String?) -> Void)? {
        get { http.onStateChange }
        set { http.onStateChange = newValue }
    }

    init(port: UInt16, token: String, instructions: String, tools: [MCPTool]) {
        self.token = token
        self.instructions = instructions
        self.tools = tools
        http = LoopbackHTTPServer(port: port) { [weak self] request in
            await self?.handle(request) ?? .text("Unavailable", status: 503)
        }
    }

    func start() { http.start() }
    func stop() { http.stop() }

    private func handle(_ request: LoopbackHTTPServer.Request) async -> LoopbackHTTPServer.Response {
        // Browsers send Origin; agents don't. Refusing it keeps web pages from driving the server.
        if let origin = request.headers["origin"], !Self.isLoopback(origin) {
            return .text("Forbidden origin", status: 403)
        }
        // Guards against DNS rebinding: the Host must be the loopback address we listen on.
        if let host = request.headers["host"], !Self.isLoopback("http://" + host) {
            return .text("Forbidden host", status: 403)
        }
        guard request.path == "/mcp" else { return .text("Not found. The MCP endpoint is /mcp.", status: 404) }
        guard request.headers["authorization"] == "Bearer \(token)" else {
            return .text("Missing or wrong bearer token (see CamFX Settings → Agents)", status: 401)
        }
        guard request.method == "POST" else {
            return LoopbackHTTPServer.Response(status: 405, headers: ["Allow": "POST"])
        }
        guard request.headers["content-type"]?.lowercased().hasPrefix("application/json") == true else {
            return .text("Content-Type must be application/json", status: 415)
        }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) else {
            return .json(Self.error(id: NSNull(), code: -32700, message: "Parse error"), status: 400)
        }

        if let batch = message as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for item in batch {
                if let reply = await respond(to: item) { replies.append(reply) }
            }
            return replies.isEmpty ? LoopbackHTTPServer.Response(status: 202) : .json(replies)
        }
        guard let object = message as? [String: Any] else {
            return .json(Self.error(id: NSNull(), code: -32600, message: "Invalid request"), status: 400)
        }
        guard let reply = await respond(to: object) else { return LoopbackHTTPServer.Response(status: 202) }
        return .json(reply)
    }

    /// Returns nil for notifications and responses (messages without a method + id).
    private func respond(to message: [String: Any]) async -> [String: Any]? {
        guard let id = message["id"], let method = message["method"] as? String else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            let info = Bundle.main.infoDictionary
            return Self.result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "camfx", "version": info?["CFBundleShortVersionString"] as? String ?? "0"],
                "instructions": instructions,
            ])
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": tools.map {
                ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema]
            }])
        case "tools/call":
            guard let name = params["name"] as? String, let tool = tools.first(where: { $0.name == name }) else {
                return Self.error(id: id, code: -32602, message: "Unknown tool")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let content = try await tool.call(arguments)
                return Self.result(id: id, ["content": content, "isError": false])
            } catch {
                log.notice("tool \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                return Self.result(id: id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func isLoopback(_ origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "[::1]" || host == "::1"
    }
}

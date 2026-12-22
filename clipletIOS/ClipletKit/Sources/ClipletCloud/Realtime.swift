import Foundation

/// Listens for the space's "something changed" notices (Supabase Realtime, protocol 1.0.0). They
/// carry no data, only the table's name: the changes are then fetched over REST.
enum Realtime {
    static let topic = "realtime:space"
    static let heartbeatSeconds = 25.0

    static func changes(project: ProjectConfig, session: URLSession) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                var delay = 1.0
                while !Task.isCancelled {
                    let started = Date()
                    try? await listen(project, session) { continuation.yield() }
                    // Back off while it keeps failing; start over after a connection that lasted.
                    delay = Date().timeIntervalSince(started) > 60 ? 1 : min(delay * 2, 60)
                    try? await Task.sleep(for: .seconds(delay))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private struct Message: Decodable {
        struct Payload: Decodable { var event: String?; var status: String? }
        var topic: String
        var event: String
        var payload: Payload?
    }

    static func endpoint(_ project: ProjectConfig) -> URL? {
        guard var parts = URLComponents(url: project.url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "http" ? "ws" : "wss"
        parts.path = "/realtime/v1/websocket"
        parts.queryItems = [URLQueryItem(name: "apikey", value: project.apiKey), URLQueryItem(name: "vsn", value: "1.0.0")]
        return parts.url
    }

    private static func listen(_ project: ProjectConfig, _ session: URLSession,
                               _ changed: @escaping @Sendable () -> Void) async throws {
        guard let url = endpoint(project) else { return }
        let socket = session.webSocketTask(with: url)
        socket.resume()
        try await withTaskCancellationHandler {
            defer { socket.cancel(with: .goingAway, reason: nil) }
            try await socket.send(.string("""
                {"topic":"\(topic)","event":"phx_join","ref":"1","join_ref":"1","payload":{"config":\
                {"broadcast":{"ack":false,"self":false},"presence":{"enabled":false},"private":false}}}
                """))
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var ref = 1
                    while true {
                        try await Task.sleep(for: .seconds(heartbeatSeconds))
                        ref += 1
                        try await socket.send(.string(
                            #"{"topic":"phoenix","event":"heartbeat","ref":"\#(ref)","payload":{}}"#))
                    }
                }
                group.addTask {
                    while true {
                        guard case .string(let text) = try await socket.receive(),
                              let m = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)),
                              m.topic == topic else { continue }
                        switch m.event {
                        case "phx_reply":
                            guard m.payload?.status == "ok" else { throw CloudError.badResponse }
                            changed() // catch up on what happened while not listening
                        case "broadcast" where m.payload?.event == "changed": changed()
                        case "phx_close", "phx_error": throw CloudError.badResponse
                        default: break
                        }
                    }
                }
                try await group.next()
                group.cancelAll()
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}

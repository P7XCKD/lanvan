import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket

public enum WebSocketEndpointKind: Sendable {
    case fileEvents
    case clipboard
    case uploadStatus(uploadId: String?)
    case uiEvents(clientId: String?)

    public static func match(uri: String) -> WebSocketEndpointKind? {
        let parts = uri.split(separator: "?", maxSplits: 1)
        let path = parts.first.map(String.init) ?? ""
        let queryString = parts.count > 1 ? String(parts[1]) : ""
        let query = Router.parseFormURLEncoded(queryString)

        switch path {
        case "/ws/file_events", "/ws/file-events":
            return .fileEvents
        case "/ws/clipboard":
            return .clipboard
        case "/ws/upload-status":
            return .uploadStatus(uploadId: nil)
        case "/ws/ui-events":
            return .uiEvents(clientId: query["client_id"])
        default:
            if path.hasPrefix("/ws/upload-status/") {
                let rawId = String(path.dropFirst("/ws/upload-status/".count))
                let decoded = rawId.removingPercentEncoding ?? rawId
                return decoded.isEmpty ? nil : .uploadStatus(uploadId: decoded)
            }
            return nil
        }
    }
}

/// Thread-safe, memory-bounded WebSocket connection manager for all 4 Lanvan live channels:
/// `/ws/file_events` (`/ws/file-events`), `/ws/clipboard`, `/ws/upload-status`, and `/ws/ui-events`.
public final class WebSocketHub: @unchecked Sendable {
    private struct ClientEntry {
        let id: String
        let kind: WebSocketEndpointKind
        let channel: Channel
        var lastActivity: Double
        var subscribedUploads: Set<String>
    }

    private struct UploadSession {
        var status: String
        var progress: Double
        var totalSize: Int64
        var uploadedSize: Int64
        var lastBroadcastAt: Double
        var updatedAt: Double
    }

    private let lock = NSRecursiveLock()
    private var fileEventClients: [String: ClientEntry] = [:]
    private var clipboardClients: [String: ClientEntry] = [:]
    private var uploadStatusClients: [String: ClientEntry] = [:]
    private var uiEventClients: [String: ClientEntry] = [:]

    private var uploadSessions: [String: UploadSession] = [:]
    private var uploadSubscribers: [String: Set<String>] = [:] // uploadId -> Set<connId>

    private let maxClientsPerChannel = 100
    private let maxUploadSessions = 200
    private let progressThrottleSeconds: Double = 0.1

    public init() {}

    // MARK: - SwiftNIO Upgrade Helper

    public func makeServerUpgrader(onUpgrade: @escaping (Channel) -> Void) -> NIOWebSocketServerUpgrader {
        NIOWebSocketServerUpgrader(
            maxFrameSize: 1 * 1024 * 1024,
            shouldUpgrade: { channel, head in
                guard head.method == .GET,
                      let kind = WebSocketEndpointKind.match(uri: head.uri) else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                if !self.canAcceptClient(for: kind) {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
            },
            upgradePipelineHandler: { channel, head in
                onUpgrade(channel)
                let kind = WebSocketEndpointKind.match(uri: head.uri) ?? .uiEvents(clientId: nil)
                let handler = WebSocketSessionHandler(hub: self, kind: kind)
                return channel.pipeline.addHandler(handler)
            }
        )
    }

    private func canAcceptClient(for kind: WebSocketEndpointKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch kind {
        case .fileEvents: return fileEventClients.count < maxClientsPerChannel
        case .clipboard: return clipboardClients.count < maxClientsPerChannel
        case .uploadStatus: return uploadStatusClients.count < 50
        case .uiEvents: return uiEventClients.count < maxClientsPerChannel
        }
    }

    // MARK: - Registration

    fileprivate func registerClient(kind: WebSocketEndpointKind, channel: Channel) -> String {
        let connId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let now = Date().timeIntervalSince1970

        lock.lock()
        let entry = ClientEntry(
            id: connId,
            kind: kind,
            channel: channel,
            lastActivity: now,
            subscribedUploads: []
        )
        switch kind {
        case .fileEvents:
            fileEventClients[connId] = entry
        case .clipboard:
            clipboardClients[connId] = entry
        case .uploadStatus(let uploadId):
            uploadStatusClients[connId] = entry
            if let uploadId, !uploadId.isEmpty {
                subscribeLocked(connId: connId, uploadId: uploadId)
            }
        case .uiEvents:
            uiEventClients[connId] = entry
        }
        let initialSession = { () -> UploadSession? in
            if case .uploadStatus(let uploadId) = kind, let uploadId {
                return uploadSessions[uploadId]
            }
            return nil
        }()
        lock.unlock()

        if case .uploadStatus(let uploadId) = kind, let uploadId, let session = initialSession {
            let msg: [String: Any] = [
                "type": "upload_status",
                "upload_id": uploadId,
                "data": [
                    "status": session.status,
                    "progress": session.progress,
                    "total_size": session.totalSize,
                    "uploaded_size": session.uploadedSize
                ]
            ]
            if let text = Self.encodeJSON(msg) {
                sendText(text, to: channel, connId: connId, kind: kind)
            }
        }

        return connId
    }

    fileprivate func unregisterClient(connId: String, kind: WebSocketEndpointKind) {
        lock.lock()
        defer { lock.unlock() }
        switch kind {
        case .fileEvents:
            fileEventClients.removeValue(forKey: connId)
        case .clipboard:
            clipboardClients.removeValue(forKey: connId)
        case .uploadStatus:
            if let entry = uploadStatusClients.removeValue(forKey: connId) {
                for uid in entry.subscribedUploads {
                    uploadSubscribers[uid]?.remove(connId)
                    if uploadSubscribers[uid]?.isEmpty == true {
                        uploadSubscribers.removeValue(forKey: uid)
                    }
                }
            }
        case .uiEvents:
            uiEventClients.removeValue(forKey: connId)
        }
    }

    fileprivate func touchClient(connId: String, kind: WebSocketEndpointKind) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        switch kind {
        case .fileEvents: fileEventClients[connId]?.lastActivity = now
        case .clipboard: clipboardClients[connId]?.lastActivity = now
        case .uploadStatus: uploadStatusClients[connId]?.lastActivity = now
        case .uiEvents: uiEventClients[connId]?.lastActivity = now
        }
    }

    fileprivate func subscribe(connId: String, uploadId: String) {
        lock.lock()
        subscribeLocked(connId: connId, uploadId: uploadId)
        lock.unlock()
    }

    private func subscribeLocked(connId: String, uploadId: String) {
        guard Self.isValidUploadId(uploadId) else { return }
        guard let existingCount = uploadStatusClients[connId]?.subscribedUploads.count,
              existingCount < 50 else { return }
        uploadStatusClients[connId]?.subscribedUploads.insert(uploadId)
        var set = uploadSubscribers[uploadId] ?? []
        set.insert(connId)
        uploadSubscribers[uploadId] = set
        if uploadSessions[uploadId] == nil {
            let now = Date().timeIntervalSince1970
            uploadSessions[uploadId] = UploadSession(
                status: "started",
                progress: 0,
                totalSize: 0,
                uploadedSize: 0,
                lastBroadcastAt: 0,
                updatedAt: now
            )
            trimUploadSessionsLocked()
        }
    }

    private static func isValidUploadId(_ uploadId: String) -> Bool {
        guard !uploadId.isEmpty, uploadId.count <= 256,
              !uploadId.contains(".."),
              !uploadId.contains("\0") else {
            return false
        }
        return true
    }

    private func trimUploadSessionsLocked() {
        guard uploadSessions.count > maxUploadSessions else { return }
        let completed = uploadSessions
            .filter { $0.value.status == "completed" || $0.value.status == "error" }
            .sorted { $0.value.updatedAt < $1.value.updatedAt }
        var excess = uploadSessions.count - maxUploadSessions
        for (uid, _) in completed.prefix(excess) {
            uploadSessions.removeValue(forKey: uid)
            uploadSubscribers.removeValue(forKey: uid)
            excess -= 1
        }
        if excess > 0 {
            let oldest = uploadSessions.sorted { $0.value.updatedAt < $1.value.updatedAt }
            for (uid, _) in oldest.prefix(excess) {
                uploadSessions.removeValue(forKey: uid)
                uploadSubscribers.removeValue(forKey: uid)
            }
        }
    }

    // MARK: - Public Broadcast APIs (Match Python Contracts)

    public func broadcastFileEvent(action: String, targetDir: String = "", path: String = "") {
        let payload: [String: Any] = [
            "type": "file_change",
            "action": action,
            "target_dir": targetDir,
            "path": path,
            "timestamp": Date().timeIntervalSince1970
        ]
        guard let text = Self.encodeJSON(payload) else { return }
        lock.lock()
        let snapshot = Array(fileEventClients.values)
        lock.unlock()
        for entry in snapshot {
            sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func broadcastClipboardRefresh() {
        lock.lock()
        let snapshot = Array(clipboardClients.values)
        lock.unlock()
        for entry in snapshot {
            sendText("refresh", to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func updateUploadProgress(uploadId: String, progressData: [String: Any]) {
        let now = Date().timeIntervalSince1970
        let progressVal = (progressData["progress"] as? Double) ?? Double((progressData["progress"] as? Int) ?? 0)
        let totalSize = (progressData["total_size"] as? Int64) ?? Int64((progressData["total_size"] as? Int) ?? 0)
        let uploadedSize = (progressData["uploaded_size"] as? Int64) ?? Int64((progressData["uploaded_size"] as? Int) ?? 0)

        lock.lock()
        var session = uploadSessions[uploadId] ?? UploadSession(
            status: "uploading",
            progress: 0,
            totalSize: totalSize,
            uploadedSize: 0,
            lastBroadcastAt: 0,
            updatedAt: now
        )
        if progressVal < 100.0 && (now - session.lastBroadcastAt) < progressThrottleSeconds {
            session.progress = progressVal
            session.uploadedSize = uploadedSize
            if totalSize > 0 { session.totalSize = totalSize }
            session.updatedAt = now
            uploadSessions[uploadId] = session
            lock.unlock()
            return
        }
        session.status = (progressData["status"] as? String) ?? "uploading"
        session.progress = progressVal
        session.uploadedSize = uploadedSize
        if totalSize > 0 { session.totalSize = totalSize }
        session.lastBroadcastAt = now
        session.updatedAt = now
        uploadSessions[uploadId] = session
        trimUploadSessionsLocked()

        let subIds = uploadSubscribers[uploadId] ?? []
        let targets = subIds.compactMap { uploadStatusClients[$0] }
        lock.unlock()

        guard !targets.isEmpty,
              let text = Self.encodeJSON([
                "type": "upload_progress",
                "upload_id": uploadId,
                "data": progressData
              ]) else { return }

        for entry in targets {
            sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func completeUpload(uploadId: String, finalData: [String: Any] = [:], files: [String]? = nil) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        var session = uploadSessions[uploadId] ?? UploadSession(
            status: "completed",
            progress: 100,
            totalSize: 0,
            uploadedSize: 0,
            lastBroadcastAt: now,
            updatedAt: now
        )
        session.status = "completed"
        session.progress = 100
        session.updatedAt = now
        uploadSessions[uploadId] = session

        let subIds = uploadSubscribers[uploadId] ?? []
        let subTargets = subIds.compactMap { uploadStatusClients[$0] }
        lock.unlock()

        if !subTargets.isEmpty,
           let text = Self.encodeJSON([
            "type": "upload_complete",
            "upload_id": uploadId,
            "data": finalData
           ]) {
            for entry in subTargets {
                sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
            }
        }

        notifyFileListUpdated(files: files ?? [uploadId])
    }

    public func failUpload(uploadId: String, message: String) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        var session = uploadSessions[uploadId] ?? UploadSession(
            status: "error",
            progress: 0,
            totalSize: 0,
            uploadedSize: 0,
            lastBroadcastAt: now,
            updatedAt: now
        )
        session.status = "error"
        session.updatedAt = now
        uploadSessions[uploadId] = session
        let subIds = uploadSubscribers[uploadId] ?? []
        let subTargets = subIds.compactMap { uploadStatusClients[$0] }
        lock.unlock()

        guard !subTargets.isEmpty,
              let text = Self.encodeJSON([
                "type": "upload_error",
                "upload_id": uploadId,
                "data": ["status": "error", "msg": message]
              ]) else { return }

        for entry in subTargets {
            sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func notifyFileListUpdated(files: [String] = []) {
        guard let text = Self.encodeJSON([
            "type": "file_list_updated",
            "files": files,
            "timestamp": Date().timeIntervalSince1970
        ]) else { return }

        lock.lock()
        let snapshot = Array(uploadStatusClients.values)
        lock.unlock()
        for entry in snapshot {
            sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func broadcastUIEvent(type: String, payload: [String: Any] = [:], excludeConnectionId: String? = nil) {
        guard !type.isEmpty else { return }
        let envelope: [String: Any] = [
            "version": 1,
            "type": type,
            "timestamp": Int(Date().timeIntervalSince1970),
            "payload": payload
        ]
        guard let text = Self.encodeJSON(envelope) else { return }

        lock.lock()
        let snapshot = Array(uiEventClients.values)
        lock.unlock()
        for entry in snapshot where entry.id != excludeConnectionId {
            sendText(text, to: entry.channel, connId: entry.id, kind: entry.kind)
        }
    }

    public func connectionStats() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "file_events": fileEventClients.count,
            "clipboard": clipboardClients.count,
            "upload_status": uploadStatusClients.count,
            "ui_events": uiEventClients.count
        ]
    }

    // MARK: - Shutdown

    private func drainAllClientsForShutdown() -> [ClientEntry] {
        lock.lock()
        defer { lock.unlock() }
        let allEntries = Array(fileEventClients.values)
            + Array(clipboardClients.values)
            + Array(uploadStatusClients.values)
            + Array(uiEventClients.values)
        fileEventClients.removeAll()
        clipboardClients.removeAll()
        uploadStatusClients.removeAll()
        uiEventClients.removeAll()
        uploadSubscribers.removeAll()
        return allEntries
    }

    public func shutdown() async {
        broadcastUIEvent(type: "server_shutdown", payload: ["reason": "Server shutting down", "graceful_time": 1.0])

        let allEntries = drainAllClientsForShutdown()

        for entry in allEntries {
            let channel = entry.channel
            let promise = channel.eventLoop.makePromise(of: Void.self)
            channel.eventLoop.execute {
                var closeBuf = channel.allocator.buffer(capacity: 2)
                closeBuf.writeInteger(UInt16(1001)) // Going Away
                let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: closeBuf)
                channel.writeAndFlush(frame).whenComplete { _ in
                    channel.close(promise: promise)
                }
            }
            try? await promise.futureResult.get()
        }
    }

    // MARK: - Internal Send Helper

    fileprivate func sendText(_ text: String, to channel: Channel, connId: String, kind: WebSocketEndpointKind) {
        channel.eventLoop.execute { [weak self] in
            guard channel.isActive else {
                self?.unregisterClient(connId: connId, kind: kind)
                return
            }
            var buffer = channel.allocator.buffer(capacity: text.utf8.count)
            buffer.writeString(text)
            let frame = WebSocketFrame(fin: true, opcode: .text, data: buffer)
            channel.writeAndFlush(frame).whenFailure { [weak self] _ in
                self?.unregisterClient(connId: connId, kind: kind)
                channel.close(promise: nil)
            }
        }
    }

    fileprivate static func encodeJSON(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }
}

// MARK: - Per-Channel WebSocket Session Handler

private final class WebSocketSessionHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let hub: WebSocketHub
    private let kind: WebSocketEndpointKind
    private var connId: String?
    private var awaitingClose = false
    private var fragmentedBuffer = Data()
    private var collectingTextFragments = false
    private let maxTextMessageBytes = 64 * 1024

    init(hub: WebSocketHub, kind: WebSocketEndpointKind) {
        self.hub = hub
        self.kind = kind
    }

    func handlerAdded(context: ChannelHandlerContext) {
        connId = hub.registerClient(kind: kind, channel: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let connId {
            hub.unregisterClient(connId: connId, kind: kind)
            self.connId = nil
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if let connId {
            hub.unregisterClient(connId: connId, kind: kind)
            self.connId = nil
        }
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if let connId {
            hub.touchClient(connId: connId, kind: kind)
        }

        switch frame.opcode {
        case .text:
            var payload = frame.unmaskedData
            let bytes = payload.readBytes(length: payload.readableBytes) ?? []
            if frame.fin {
                fragmentedBuffer.removeAll(keepingCapacity: false)
                collectingTextFragments = false
                if let text = String(bytes: bytes, encoding: .utf8) {
                    handleTextMessage(text, context: context)
                }
            } else if bytes.count <= maxTextMessageBytes {
                fragmentedBuffer = Data(bytes)
                collectingTextFragments = true
            }

        case .continuation:
            guard collectingTextFragments else { break }
            var payload = frame.unmaskedData
            let bytes = payload.readBytes(length: payload.readableBytes) ?? []
            if fragmentedBuffer.count + bytes.count > maxTextMessageBytes {
                fragmentedBuffer.removeAll(keepingCapacity: false)
                collectingTextFragments = false
                break
            }
            fragmentedBuffer.append(contentsOf: bytes)
            if frame.fin {
                let completed = fragmentedBuffer
                fragmentedBuffer.removeAll(keepingCapacity: false)
                collectingTextFragments = false
                if let text = String(data: completed, encoding: .utf8) {
                    handleTextMessage(text, context: context)
                }
            }

        case .binary:
            // Binary frames are not used by Lanvan WS channels; ignore safely
            break

        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)

        case .pong:
            break

        case .connectionClose:
            if !awaitingClose {
                awaitingClose = true
                var closeData = context.channel.allocator.buffer(capacity: 2)
                closeData.writeInteger(UInt16(1000))
                let closeFrame = WebSocketFrame(fin: true, opcode: .connectionClose, data: closeData)
                context.writeAndFlush(wrapOutboundOut(closeFrame)).whenComplete { _ in
                    context.close(promise: nil)
                }
            } else {
                context.close(promise: nil)
            }

        default:
            break
        }
    }

    private func handleTextMessage(_ text: String, context: ChannelHandlerContext) {
        guard let connId else { return }

        switch kind {
        case .fileEvents, .clipboard:
            if text == "ping" {
                var buf = context.channel.allocator.buffer(capacity: 4)
                buf.writeString("pong")
                let frame = WebSocketFrame(fin: true, opcode: .text, data: buf)
                context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
            }

        case .uploadStatus:
            guard let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            if (json["type"] as? String) == "subscribe",
               let uploadId = json["upload_id"] as? String,
               !uploadId.isEmpty {
                hub.subscribe(connId: connId, uploadId: uploadId)
            }

        case .uiEvents:
            guard let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            if (json["type"] as? String) == "ping" {
                let pong: [String: Any] = [
                    "version": 1,
                    "type": "pong",
                    "timestamp": Int(Date().timeIntervalSince1970),
                    "payload": [:]
                ]
                if let encoded = encodeJSON(pong) {
                    var buf = context.channel.allocator.buffer(capacity: encoded.utf8.count)
                    buf.writeString(encoded)
                    let frame = WebSocketFrame(fin: true, opcode: .text, data: buf)
                    context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
                }
            }
        }
    }

    private func encodeJSON(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }
}

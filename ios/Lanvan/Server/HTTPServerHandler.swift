import Foundation
import NIOCore
import NIOHTTP1
import NIOFoundationCompat

/// NIOHTTP1 channel handler that dispatches routing & file I/O off the NIO event loop onto `ioQueue`
/// and streams responses in bounded 512 KB chunks with deterministic handle cleanup.
final class HTTPServerHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: Router
    private let ioQueue: DispatchQueue
    private var requestHead: HTTPRequestHead?
    private var bodyBuffer = Data()
    private var activeFileHandle: FileHandle?
    private var pendingDeleteURL: URL?
    private var isClosed = false

    private let streamChunkSize = 512 * 1024
    private let maxBufferedBodyBytes = 4 * 1024 * 1024 // Stage 2 metadata/form body cap (Stage 3 streams uploads)

    init(router: Router, ioQueue: DispatchQueue = DispatchQueue(label: "com.probz.lanvan.file-io", qos: .userInitiated, attributes: .concurrent)) {
        self.router = router
        self.ioQueue = ioQueue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            self.requestHead = head
            self.bodyBuffer.removeAll(keepingCapacity: true)
        case .body(var buffer):
            if bodyBuffer.count + buffer.readableBytes <= maxBufferedBodyBytes,
               let bytes = buffer.readBytes(length: buffer.readableBytes) {
                bodyBuffer.append(contentsOf: bytes)
            }
        case .end:
            guard let head = requestHead else { return }
            let capturedBody = bodyBuffer
            self.requestHead = nil
            self.bodyBuffer.removeAll(keepingCapacity: false)

            // Dispatch routing and disk operations off the NIO event loop.
            ioQueue.async { [weak self] in
                guard let self else { return }
                let response = self.router.handle(
                    method: head.method,
                    uri: head.uri,
                    headers: head.headers,
                    body: capturedBody
                )
                context.eventLoop.execute {
                    guard !self.isClosed else {
                        if case .fileRange(_, _, _, _, _, _, let delURL) = response, let delURL {
                            try? FileManager.default.removeItem(at: delURL)
                        }
                        return
                    }
                    self.writeResponse(response, version: head.version, keepAlive: head.isKeepAlive, context: context)
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        isClosed = true
        cleanupResources()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        isClosed = true
        cleanupResources()
        context.close(promise: nil)
    }

    private func cleanupResources() {
        if let handle = activeFileHandle {
            try? handle.close()
            activeFileHandle = nil
        }
        if let delURL = pendingDeleteURL {
            try? FileManager.default.removeItem(at: delURL)
            pendingDeleteURL = nil
        }
    }

    private func writeResponse(
        _ response: RouteResponse,
        version: HTTPVersion,
        keepAlive: Bool,
        context: ChannelHandlerContext
    ) {
        switch response {
        case .data(let status, let contentType, let body, let extraHeaders):
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: contentType)
            headers.add(name: "Content-Length", value: "\(body.count)")
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
            for (k, v) in extraHeaders {
                headers.replaceOrAdd(name: k, value: v)
            }

            let head = HTTPResponseHead(version: version, status: status, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if !body.isEmpty {
                var buffer = context.channel.allocator.buffer(capacity: body.count)
                buffer.writeBytes(body)
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
            let writePromise = context.eventLoop.makePromise(of: Void.self)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: writePromise)
            if !keepAlive {
                writePromise.futureResult.whenComplete { _ in
                    context.close(promise: nil)
                }
            }

        case .file(let status, let contentType, let fileURL, let size, let extraHeaders):
            streamFileRange(
                status: status,
                contentType: contentType,
                fileURL: fileURL,
                offset: 0,
                length: size,
                extraHeaders: extraHeaders,
                deleteAfterSend: nil,
                version: version,
                keepAlive: keepAlive,
                context: context
            )

        case .fileRange(let status, let contentType, let fileURL, let offset, let length, let extraHeaders, let deleteAfterSend):
            streamFileRange(
                status: status,
                contentType: contentType,
                fileURL: fileURL,
                offset: offset,
                length: length,
                extraHeaders: extraHeaders,
                deleteAfterSend: deleteAfterSend,
                version: version,
                keepAlive: keepAlive,
                context: context
            )
        }
    }

    private func streamFileRange(
        status: HTTPResponseStatus,
        contentType: String,
        fileURL: URL,
        offset: Int64,
        length: Int64,
        extraHeaders: [(String, String)],
        deleteAfterSend: URL?,
        version: HTTPVersion,
        keepAlive: Bool,
        context: ChannelHandlerContext
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "Content-Length", value: "\(length)")
        headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
        for (k, v) in extraHeaders {
            headers.replaceOrAdd(name: k, value: v)
        }

        let head = HTTPResponseHead(version: version, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)

        self.pendingDeleteURL = deleteAfterSend

        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            if offset > 0 {
                try handle.seek(toOffset: UInt64(offset))
            }
            self.activeFileHandle = handle
            streamNextChunk(handle: handle, remaining: length, context: context, keepAlive: keepAlive)
        } catch {
            cleanupResources()
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                context.close(promise: nil)
            }
        }
    }

    private func streamNextChunk(
        handle: FileHandle,
        remaining: Int64,
        context: ChannelHandlerContext,
        keepAlive: Bool
    ) {
        guard remaining > 0 else {
            cleanupResources()
            let endPromise = context.eventLoop.makePromise(of: Void.self)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: endPromise)
            if !keepAlive {
                endPromise.futureResult.whenComplete { _ in
                    context.close(promise: nil)
                }
            }
            return
        }

        let toRead = Int(min(Int64(streamChunkSize), remaining))
        ioQueue.async { [weak self] in
            guard let self else { return }
            let chunkData: Data?
            do {
                chunkData = try handle.read(upToCount: toRead)
            } catch {
                context.eventLoop.execute {
                    self.cleanupResources()
                    context.close(promise: nil)
                }
                return
            }

            context.eventLoop.execute {
                guard !self.isClosed, let chunkData, !chunkData.isEmpty else {
                    self.cleanupResources()
                    let endPromise = context.eventLoop.makePromise(of: Void.self)
                    context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: endPromise)
                    if !keepAlive {
                        endPromise.futureResult.whenComplete { _ in
                            context.close(promise: nil)
                        }
                    }
                    return
                }

                var buffer = context.channel.allocator.buffer(capacity: chunkData.count)
                buffer.writeBytes(chunkData)
                let nextRemaining = remaining - Int64(chunkData.count)
                context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer)))).whenComplete { result in
                    switch result {
                    case .success:
                        self.streamNextChunk(handle: handle, remaining: nextRemaining, context: context, keepAlive: keepAlive)
                    case .failure:
                        self.cleanupResources()
                        context.close(promise: nil)
                    }
                }
            }
        }
    }
}

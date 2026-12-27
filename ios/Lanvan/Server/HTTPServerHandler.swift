import Foundation
import NIOCore
import NIOHTTP1
import NIOFoundationCompat

/// NIOHTTP1 channel handler that streams `multipart/form-data` bodies directly to disk off the NIO event loop,
/// dispatches routing/I/O onto `ioQueue`, and streams file responses in bounded 512 KB chunks.
final class HTTPServerHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: Router
    private let tempChunksDir: URL
    private let ioQueue: DispatchQueue
    private let streamParseQueue = DispatchQueue(label: "com.probz.lanvan.multipart-stream")

    private var requestHead: HTTPRequestHead?
    private var bodyBuffer = Data()
    private var bodyOverflow = false
    private var requestHeaderError: RouteResponse?
    private var multipartParser: MultipartStreamParser?
    private var streamParseError: Error?
    private let parseLock = NSLock()
    private var pendingParseBytes: Int = 0

    private var activeFileHandle: FileHandle?
    private var pendingDeleteURL: URL?
    private var isClosed = false
    private var isPausedForWritability = false
    private var pendingStreamContext: ChannelHandlerContext?
    private var pendingStreamRemaining: Int64 = 0
    private var pendingStreamKeepAlive: Bool = false

    private let streamChunkSize = 256 * 1024
    private let maxBufferedBodyBytes = 4 * 1024 * 1024
    private let highWaterParseBytes = 4 * 1024 * 1024
    private let lowWaterParseBytes = 1 * 1024 * 1024

    init(
        router: Router,
        tempChunksDir: URL,
        ioQueue: DispatchQueue = DispatchQueue(label: "com.probz.lanvan.file-io", qos: .userInitiated, attributes: .concurrent)
    ) {
        self.router = router
        self.tempChunksDir = tempChunksDir
        self.ioQueue = ioQueue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            self.requestHead = head
            self.bodyBuffer.removeAll(keepingCapacity: true)
            self.bodyOverflow = false
            self.requestHeaderError = nil
            self.multipartParser = nil
            self.streamParseError = nil
            parseLock.lock()
            self.pendingParseBytes = 0
            parseLock.unlock()

            if let clStr = head.headers.first(name: "content-length") {
                guard let clVal = Int64(clStr.trimmingCharacters(in: .whitespaces)), clVal >= 0 else {
                    self.requestHeaderError = RouteResponse.data(
                        status: .badRequest,
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"status\":\"error\",\"msg\":\"Invalid Content-Length header\"}".utf8)
                    )
                    return
                }
                if head.headers.first(name: "content-type")?.lowercased().contains("multipart/form-data") != true,
                   clVal > Int64(maxBufferedBodyBytes) {
                    self.requestHeaderError = RouteResponse.data(
                        status: .payloadTooLarge,
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"status\":\"error\",\"msg\":\"Request body too large\"}".utf8)
                    )
                    return
                }
            }

            if head.method == .POST,
               let ct = head.headers.first(name: "content-type"),
               ct.lowercased().contains("multipart/form-data") {
                if let boundary = MultipartStreamParser.extractBoundary(from: ct) {
                    do {
                        self.multipartParser = try MultipartStreamParser(boundary: boundary, tempDir: tempChunksDir)
                    } catch {
                        self.streamParseError = error
                    }
                } else {
                    self.requestHeaderError = RouteResponse.data(
                        status: .badRequest,
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"status\":\"error\",\"msg\":\"Missing multipart boundary\"}".utf8)
                    )
                }
            }

        case .body(var buffer):
            if requestHeaderError != nil { return }
            guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
            let chunk = Data(bytes)

            if let parser = self.multipartParser {
                parseLock.lock()
                self.pendingParseBytes += chunk.count
                let shouldPauseRead = self.pendingParseBytes >= highWaterParseBytes
                parseLock.unlock()

                if shouldPauseRead {
                    _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
                }

                streamParseQueue.async { [weak self] in
                    guard let self else { return }
                    defer {
                        self.parseLock.lock()
                        self.pendingParseBytes = max(0, self.pendingParseBytes - chunk.count)
                        let shouldResume = self.pendingParseBytes <= self.lowWaterParseBytes
                        self.parseLock.unlock()
                        if shouldResume {
                            context.eventLoop.execute {
                                guard !self.isClosed else { return }
                                _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
                            }
                        }
                    }

                    guard self.streamParseError == nil else { return }
                    do {
                        try autoreleasepool {
                            try parser.feed(chunk)
                        }
                    } catch {
                        self.streamParseError = error
                        parser.cleanupTempFiles()
                    }
                }
            } else if bodyBuffer.count + chunk.count <= maxBufferedBodyBytes {
                bodyBuffer.append(chunk)
            } else {
                bodyOverflow = true
                bodyBuffer.removeAll(keepingCapacity: false)
            }

        case .end:
            guard let head = requestHead else { return }
            let capturedBody = bodyBuffer
            let capturedOverflow = bodyOverflow
            let headerErr = requestHeaderError
            let parser = multipartParser
            self.requestHead = nil
            self.bodyBuffer.removeAll(keepingCapacity: false)
            self.bodyOverflow = false
            self.requestHeaderError = nil
            self.multipartParser = nil

            if let headerErr {
                parser?.cancel()
                streamParseQueue.async {
                    parser?.cleanupTempFiles()
                }
                self.writeResponse(headerErr, version: head.version, keepAlive: false, context: context)
                return
            }

            if capturedOverflow {
                let errResp = RouteResponse.data(
                    status: .payloadTooLarge,
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"status\":\"error\",\"msg\":\"Request body too large\"}".utf8)
                )
                self.writeResponse(errResp, version: head.version, keepAlive: false, context: context)
                return
            }

            if let parser {
                streamParseQueue.async { [weak self] in
                    guard let self else { return }
                    if let err = self.streamParseError {
                        self.streamParseError = nil
                        parser.cleanupTempFiles()
                        let errResp = RouteResponse.data(
                            status: .badRequest,
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"status\":\"error\",\"msg\":\"Malformed multipart upload: \(err.localizedDescription)\"}".utf8)
                        )
                        context.eventLoop.execute {
                            guard !self.isClosed else { return }
                            _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
                            self.writeResponse(errResp, version: head.version, keepAlive: false, context: context)
                        }
                        return
                    }

                    do {
                        let parsed = try parser.finish()
                        // Check closed state on eventLoop before transferring ownership to ioQueue
                        context.eventLoop.execute {
                            guard !self.isClosed else {
                                self.streamParseQueue.async {
                                    parser.cleanupTempFiles()
                                }
                                return
                            }
                            _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
                            parser.markOwnershipTransferred()
                            self.ioQueue.async {
                                let response = self.router.handle(
                                    method: head.method,
                                    uri: head.uri,
                                    headers: head.headers,
                                    body: Data(),
                                    multipart: parsed
                                )
                                context.eventLoop.execute {
                                    guard !self.isClosed else { return }
                                    self.writeResponse(response, version: head.version, keepAlive: head.isKeepAlive, context: context)
                                }
                            }
                        }
                    } catch {
                        parser.cleanupTempFiles()
                        let errResp = RouteResponse.data(
                            status: .badRequest,
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"status\":\"error\",\"msg\":\"Incomplete multipart upload\"}".utf8)
                        )
                        context.eventLoop.execute {
                            guard !self.isClosed else { return }
                            _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
                            self.writeResponse(errResp, version: head.version, keepAlive: false, context: context)
                        }
                    }
                }
            } else {
                ioQueue.async { [weak self] in
                    guard let self else { return }
                    let response = self.router.handle(
                        method: head.method,
                        uri: head.uri,
                        headers: head.headers,
                        body: capturedBody,
                        multipart: nil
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
    }

    func channelInactive(context: ChannelHandlerContext) {
        isClosed = true
        if let parser = multipartParser {
            parser.cancel()
            streamParseQueue.async {
                parser.cleanupTempFiles()
            }
            multipartParser = nil
        }
        cleanupResources()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        isClosed = true
        if let parser = multipartParser {
            parser.cancel()
            streamParseQueue.async {
                parser.cleanupTempFiles()
            }
            multipartParser = nil
        }
        cleanupResources()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable,
           isPausedForWritability,
           !isClosed,
           let handle = activeFileHandle,
           let ctx = pendingStreamContext {
            isPausedForWritability = false
            pendingStreamContext = nil
            streamNextChunk(handle: handle, remaining: pendingStreamRemaining, context: ctx, keepAlive: pendingStreamKeepAlive)
        }
        context.fireChannelWritabilityChanged()
    }

    private func cleanupResources() {
        isPausedForWritability = false
        pendingStreamContext = nil
        pendingStreamRemaining = 0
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
        guard !isClosed else {
            cleanupResources()
            return
        }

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

        if !context.channel.isWritable {
            isPausedForWritability = true
            pendingStreamContext = context
            pendingStreamRemaining = remaining
            pendingStreamKeepAlive = keepAlive
            return
        }

        let toRead = Int(min(Int64(streamChunkSize), remaining))
        ioQueue.async { [weak self] in
            guard let self else { return }
            var chunkData: Data?
            var readFailed = false
            autoreleasepool {
                do {
                    chunkData = try handle.read(upToCount: toRead)
                } catch {
                    readFailed = true
                }
            }
            if readFailed {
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
                    context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: endPromise)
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
                context.writeAndFlush(self.wrapOutboundOut(.body(.byteBuffer(buffer)))).whenComplete { result in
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

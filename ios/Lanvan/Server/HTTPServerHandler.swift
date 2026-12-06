import Foundation
import NIOCore
import NIOHTTP1
import NIOFoundationCompat

/// NIOHTTP1 channel handler that dispatches requests to `Router` and streams file responses in bounded chunks.
final class HTTPServerHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let router: Router
    private var requestHead: HTTPRequestHead?
    private var activeFileHandle: FileHandle?
    private let streamChunkSize = 512 * 1024

    init(router: Router) {
        self.router = router
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            self.requestHead = head
        case .body:
            // Stage 1 handles GET/HEAD; streaming multipart upload body handling is added in Stage 3.
            break
        case .end:
            guard let head = requestHead else { return }
            self.requestHead = nil
            let response = router.handle(method: head.method, uri: head.uri, headers: head.headers)
            writeResponse(response, version: head.version, keepAlive: head.isKeepAlive, context: context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        closeActiveFileHandle()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        closeActiveFileHandle()
        context.close(promise: nil)
    }

    private func closeActiveFileHandle() {
        if let handle = activeFileHandle {
            try? handle.close()
            activeFileHandle = nil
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
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: contentType)
            headers.add(name: "Content-Length", value: "\(size)")
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
            for (k, v) in extraHeaders {
                headers.replaceOrAdd(name: k, value: v)
            }

            let head = HTTPResponseHead(version: version, status: status, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)

            do {
                let handle = try FileHandle(forReadingFrom: fileURL)
                self.activeFileHandle = handle
                streamNextChunk(handle: handle, context: context, keepAlive: keepAlive)
            } catch {
                context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                    context.close(promise: nil)
                }
            }
        }
    }

    private func streamNextChunk(handle: FileHandle, context: ChannelHandlerContext, keepAlive: Bool) {
        let chunkData: Data?
        do {
            chunkData = try handle.read(upToCount: streamChunkSize)
        } catch {
            closeActiveFileHandle()
            context.close(promise: nil)
            return
        }

        guard let chunkData, !chunkData.isEmpty else {
            closeActiveFileHandle()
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
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer)))).whenComplete { result in
            switch result {
            case .success:
                self.streamNextChunk(handle: handle, context: context, keepAlive: keepAlive)
            case .failure:
                self.closeActiveFileHandle()
                context.close(promise: nil)
            }
        }
    }
}

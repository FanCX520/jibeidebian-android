import Foundation
import Network

/// Minimal HTTP/1.1 server for the bundled `www` directory.
///
/// Why not `file://`? iOS 27 removed the private `allowFileAccessFromFileURLs` switch from
/// WKPreferences — setting it raises NSUnknownKeyException and the app aborts during launch
/// (the very crash this file exists to avoid). Without that switch a file:// page cannot XHR
/// its own scenario files, so the web app is served over loopback HTTP instead: same origin
/// semantics as the Android build, and `<video>` gets real byte-range support.
final class AssetServer {

    enum ServerError: Error {
        case notReady
    }

    private let root: URL
    private let queue = DispatchQueue(label: "jp.sukune.kyokuhoku.assets")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(root: URL) {
        self.root = root
    }

    func start(preferredPort: UInt16 = 18788) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        var chosen: NWListener
        if let wanted = NWEndpoint.Port(rawValue: preferredPort),
           let fixed = try? NWListener(using: parameters, on: wanted) {
            chosen = fixed
        } else {
            chosen = try NWListener(using: parameters, on: .any)
        }
        listener = chosen

        let ready = DispatchSemaphore(value: 0)
        chosen.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = chosen.port?.rawValue ?? 0
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        chosen.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        chosen.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        if port == 0 {
            throw ServerError.notReady
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        receive(connection, accumulated: Data())
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data = data {
                buffer.append(data)
            }
            if let separator = buffer.range(of: Data([13, 10, 13, 10])) {
                self.respond(connection, head: buffer.subdata(in: 0..<separator.lowerBound))
                return
            }
            if error != nil || isComplete || buffer.count > 131072 {
                connection.cancel()
                return
            }
            self.receive(connection, accumulated: buffer)
        }
    }

    private func respond(_ connection: NWConnection, head: Data) {
        let text = String(decoding: head, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            fail(connection, 400)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            fail(connection, 400)
            return
        }
        let method = String(parts[0]).uppercased()

        var path = String(parts[1])
        if let query = path.firstIndex(of: "?") {
            path = String(path[path.startIndex..<query])
        }
        path = path.removingPercentEncoding ?? path
        if path.isEmpty || path == "/" {
            path = "/index.html"
        }
        if path.contains("..") {
            fail(connection, 403)
            return
        }

        var hasRange = false
        var rangeStart: Int64 = 0
        var rangeEnd: Int64 = -1
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            let value = String(line.drop(while: { $0 != ":" }).dropFirst())
                .trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("bytes=") else { continue }
            let spec = String(value.dropFirst("bytes=".count))
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard bounds.count == 2 else { continue }
            let first = String(bounds[0]).trimmingCharacters(in: .whitespaces)
            let second = String(bounds[1]).trimmingCharacters(in: .whitespaces)
            if first.isEmpty {
                if let suffix = Int64(second), suffix > 0 {
                    rangeStart = -suffix
                    hasRange = true
                }
            } else if let start = Int64(first) {
                rangeStart = start
                if !second.isEmpty, let end = Int64(second) {
                    rangeEnd = end
                }
                hasRange = true
            }
        }

        let fileURL = root.appendingPathComponent(String(path.dropFirst()))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            fail(connection, 404)
            return
        }

        let contentType = AssetServer.mimeType(for: fileURL)

        if size <= 0 {
            let response = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: 0\r\n"
                + "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if hasRange {
            if rangeStart < 0 {
                start = max(0, size + rangeStart)
                partial = true
            } else if rangeStart < size {
                start = rangeStart
                if rangeEnd >= 0 {
                    end = min(rangeEnd, size - 1)
                }
                partial = true
            } else {
                let response = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
                return
            }
        }

        let length = end - start + 1
        var response = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        response += "Content-Type: \(contentType)\r\n"
        response += "Content-Length: \(length)\r\n"
        response += "Accept-Ranges: bytes\r\n"
        if partial {
            response += "Content-Range: bytes \(start)-\(end)/\(size)\r\n"
        }
        response += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"

        if method == "HEAD" {
            connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            fail(connection, 500)
            return
        }
        if start > 0 {
            handle.seek(toFileOffset: UInt64(start))
        }
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil {
                handle.closeFile()
                connection.cancel()
                return
            }
            self?.stream(connection, handle: handle, remaining: length)
        })
    }

    private func stream(_ connection: NWConnection, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            handle.closeFile()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let chunkSize = Int(min(262144, remaining))
        let data = handle.readData(ofLength: chunkSize)
        if data.isEmpty {
            handle.closeFile()
            connection.cancel()
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                handle.closeFile()
                connection.cancel()
                return
            }
            self?.stream(connection, handle: handle, remaining: remaining - Int64(data.count))
        })
    }

    private func fail(_ connection: NWConnection, _ code: Int) {
        let title: String
        switch code {
        case 403: title = "Forbidden"
        case 404: title = "Not Found"
        case 500: title = "Internal Server Error"
        default: title = "Bad Request"
        }
        let body = Data(title.utf8)
        var head = "HTTP/1.1 \(code) \(title)\r\nContent-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "ks", "tjs", "txt", "csv": return "text/plain; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp3": return "audio/mpeg"
        case "ogg", "oga": return "audio/ogg"
        case "wav": return "audio/wav"
        case "m4a", "aac": return "audio/aac"
        case "mp4", "m4v": return "video/mp4"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}

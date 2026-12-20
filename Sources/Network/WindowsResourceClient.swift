import Foundation

/// GET-only transport; uses platform TLS validation and does not follow redirects.
enum WindowsResourceClient {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func fetch(endpoint: URL) async throws -> WindowsResourceSnapshot {
        let url = try WindowsResourceEndpoint.parse(endpoint.absoluteString)
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let limit = WindowsResourceSnapshot.maximumPayloadBytes
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw WindowsResourcesError.unavailable
        }
        guard response.expectedContentLength <= Int64(limit) else { throw WindowsResourcesError.invalidSnapshot }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw WindowsResourcesError.invalidSnapshot }
            data.append(byte)
        }
        return try WindowsResourceSnapshot.decode(data)
    }
}

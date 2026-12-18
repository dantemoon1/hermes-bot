import ImageIO
import SwiftUI

/// Display only. Neither a sign-in URL nor the gateway session goes to the image host.
public struct ConnectionLogo: View {
    let sources: [String]
    let fallback: String
    @State private var icon: CGImage?

    public init(sources: [String], fallback: String) {
        self.sources = sources
        self.fallback = fallback
    }

    public var body: some View {
        Group {
            if let icon {
                Image(decorative: icon, scale: 1).resizable().scaledToFit()
                    .padding(3).background(.white, in: RoundedRectangle(cornerRadius: 7))
            } else {
                Image(systemName: fallback)
            }
        }
        .accessibilityHidden(true)
        .task(id: sources) {
            icon = nil
            for source in sources.prefix(6) {
                if Task.isCancelled { return }
                if let found = await LogoLoader.shared.image(source), !Task.isCancelled {
                    icon = found
                    return
                }
            }
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor LogoLoader {
    static let shared = LogoLoader()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 7
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func publicURL(_ source: String) -> URL? {
        guard source.utf8.count <= 2048, let url = URL(string: source), url.scheme == "https",
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              host.contains("."), !host.contains(":"), host.last?.isLetter == true,
              ![".local", ".localhost", ".internal", ".home.arpa", ".invalid", ".test"].contains(where: host.hasSuffix)
        else { return nil }
        return url
    }

    func image(_ source: String) async -> CGImage? {
        let limit = 512 * 1024
        let data: Data
        if source.hasPrefix("data:image/"), source.utf8.count <= 262144, let comma = source.firstIndex(of: ","),
           let raw = Data(base64Encoded: String(source[source.index(after: comma)...])) {
            data = raw
        } else if let url = Self.publicURL(source) {
            do {
                let (bytes, response) = try await session.bytes(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      response.expectedContentLength <= limit else { return nil }
                var raw = Data()
                for try await byte in bytes {
                    guard raw.count < limit, !Task.isCancelled else { return nil }
                    raw.append(byte)
                }
                data = raw
            } catch { return nil }
        } else { return nil }
        guard let input = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(input) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "public.webp", "com.microsoft.ico"].contains(type),
              let info = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(input, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

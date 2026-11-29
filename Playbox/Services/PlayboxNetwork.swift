import Foundation

/// Shared URLSession configurations.
///
/// Every request used `URLSession.shared` or `.default`, whose request timeout
/// is 60 s. On a home router that silently drops packets (broken IPv6, a small
/// PPPoE MTU without MSS clamping, a flaky DNS server) a request does not fail,
/// it just hangs for a minute. That looks like "Wi-Fi is stuck" while 5G works.
enum PlayboxNetwork {
    /// Small JSON requests: add-on manifests, catalogs, streams, subtitles.
    static let api: URLSession = {
        let configuration = URLSessionConfiguration.default
        // Time allowed between bytes. Fail fast so a dead path is retried or
        // reported instead of leaving a spinner up for a minute.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 45
        // Fail immediately when offline instead of waiting for connectivity.
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.urlCache = URLCache(
            memoryCapacity: 8 * 1024 * 1024,
            diskCapacity: 64 * 1024 * 1024
        )
        return URLSession(configuration: configuration)
    }()

    /// Throwaway session for latency tests, so cached connections and responses
    /// never make a server look faster than it is.
    static func measurementSession(timeout: TimeInterval = 8) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }
}

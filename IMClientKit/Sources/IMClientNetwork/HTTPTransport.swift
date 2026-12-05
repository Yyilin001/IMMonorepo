import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One execution is owned by one request. Cancellation must stop physical I/O;
/// execute must drain its callbacks before returning. Implementations must cap
/// buffering, reject redirects and call onResponse before consuming the body.
public protocol HTTPTransport: Sendable {
    func makeExecution(events: HTTPTransportEvents) -> any HTTPTransportExecution
}

public protocol HTTPTransportExecution: Sendable {
    var observation: (Int, Bool, Int, Int?) { get }
    var phaseTiming: HTTPPhaseTiming? { get }
    func execute(_ request: URLRequest, maximumResponseBytes: Int, service: String,
                 onResponse: @escaping @Sendable (HTTPURLResponse) async -> Void) async throws -> (Data, HTTPURLResponse)
    func cancel()
}

public struct HTTPTransportEvents: Sendable {
    public let waiting: @Sendable () -> Void
    public let active: @Sendable () -> Void
    public init(waiting: @escaping @Sendable () -> Void = {}, active: @escaping @Sendable () -> Void = {}) {
        self.waiting = waiting; self.active = active
    }
}

/// Apple keeps the caller's exact session. FoundationNetworking owns a session
/// per adapter with the supplied configuration and forwarded authentication policy.
public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession
    #if !canImport(Darwin)
    private let pool: FoundationHTTPSession
    #endif
    public init(session: URLSession = SecureURLSession.account) {
        self.session = session
        #if !canImport(Darwin)
        pool = .init(configurationSource: session)
        #endif
    }
    public func makeExecution(events: HTTPTransportEvents) -> any HTTPTransportExecution {
        #if canImport(Darwin)
        HTTPExecutionDelegate(session: session, events: events)
        #else
        FoundationHTTPExecution(pool: pool, events: events)
        #endif
    }
}

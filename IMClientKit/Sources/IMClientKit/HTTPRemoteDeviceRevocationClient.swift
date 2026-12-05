import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol RemoteDeviceRevocationClient: Sendable {
    func baseline() async throws -> RemoteDeviceRevocationBaseline
    func submit(_ command: RemoteDeviceRevocationCommand) async throws -> RemoteDeviceRevocationResult
    func recover(_ command: RemoteDeviceRevocationCommand, action: RemoteDeviceRevocationRecoveryRequest.Action) async throws -> RemoteDeviceRevocationResult
}
public struct HTTPRemoteDeviceRevocationClient: RemoteDeviceRevocationClient {
    private let baseURL: URL
    private let credentials: any ClientDeviceSessionCredentialProvider
    private let transport: any ClientDeviceSessionHTTPTransport
    public init(baseURL: URL, credentials: any ClientDeviceSessionCredentialProvider, transport: any ClientDeviceSessionHTTPTransport) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else { throw ClientDeviceSessionError.invalidEndpoint }
        self.baseURL = baseURL; self.credentials = credentials; self.transport = transport
    }
    public func baseline() async throws -> RemoteDeviceRevocationBaseline {
        let bytes = try await send(path: "api/devices/revocation-baseline", body: nil)
        return try JSONDecoder().decode(RemoteDeviceRevocationBaseline.self, from: bytes)
    }
    public func submit(_ command: RemoteDeviceRevocationCommand) async throws -> RemoteDeviceRevocationResult {
        try await result(command, path: "api/devices/remote-revocations/submit", body: JSONEncoder().encode(command))
    }
    public func recover(_ command: RemoteDeviceRevocationCommand, action: RemoteDeviceRevocationRecoveryRequest.Action) async throws -> RemoteDeviceRevocationResult {
        try await result(command, path: "api/devices/remote-revocations/operations/recover", body: JSONEncoder().encode(RemoteDeviceRevocationRecoveryRequest(command: command, action: action)))
    }
    private func result(_ command: RemoteDeviceRevocationCommand, path: String, body: Data) async throws -> RemoteDeviceRevocationResult {
        let bytes = try await send(path: path, body: body)
        let result = try JSONDecoder().decode(RemoteDeviceRevocationResult.self, from: bytes)
        if case .receipt(let receipt) = result, !receipt.validates(command) { throw RemoteDeviceRevocationValidationError.invalidReceipt }
        return result
    }
    private func send(path: String, body: Data?) async throws -> Data {
        guard (body?.count ?? 0) <= 32_768 else { throw ClientDeviceSessionError.invalidRequest }
        try Task.checkCancellation()
        let credential = try await credentials.deviceSessionCredentials()
        try Task.checkCancellation()
        guard !credential.accessToken.isEmpty, !credential.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw ClientDeviceSessionError.authorizationUnavailable }
        var request = URLRequest(url: baseURL.appending(path: path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = body == nil ? "GET" : "POST"; request.httpBody = body
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw HTTPFailure.status(response, service: "deviceSessions") }
        guard data.count <= 65_536, HTTPContract.isJSON(response) else { throw ClientDeviceSessionError.invalidResponse }
        return data
    }
}

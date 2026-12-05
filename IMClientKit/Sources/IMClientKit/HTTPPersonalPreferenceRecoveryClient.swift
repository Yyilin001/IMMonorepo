import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

public protocol PersonalPreferenceRecovering: Sendable {
    func recover(_ request: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult
}

public struct HTTPPersonalPreferenceRecoveryClient: PersonalPreferenceRecovering, Sendable {
    private let roomsEndpoint: URL
    private let credentials: any ClientPushEndpointCredentialProvider
    private let transport: any ClientPushEndpointHTTPTransport
    public init(roomsEndpoint: URL, credentials: any ClientPushEndpointCredentialProvider,
                transport: any ClientPushEndpointHTTPTransport) throws {
        guard roomsEndpoint.scheme?.lowercased() == "https", roomsEndpoint.host != nil,
              roomsEndpoint.user == nil, roomsEndpoint.password == nil, roomsEndpoint.fragment == nil,
              roomsEndpoint.query == nil else { throw OwnProfileClientError.invalidEndpoint }
        self.roomsEndpoint = roomsEndpoint; self.credentials = credentials; self.transport = transport
    }
    public func recover(_ input: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult {
        try Task.checkCancellation()
        let credential = try await credentials.pushEndpointCredentials()
        let endpoint = roomsEndpoint.appendingPathComponent(input.roomID.rawValue).appendingPathComponent("personal-preferences/operations/recover")
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(input)
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credential.deviceID.rawValue, forHTTPHeaderField: "X-IM-Device-ID")
        HTTPRequestDeadline.attach(credential.requestDeadline, to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await transport.data(for: request)
        guard response.statusCode == 200 else { throw HTTPFailure.status(response, service: "personal-preferences") }
        guard HTTPContract.isJSON(response),
              let result = try? JSONDecoder().decode(PersonalPreferenceRecoveryResult.self, from: data) else { throw OwnProfileClientError.invalidResponse }
        if case .receipt(let receipt) = result {
            guard receipt.identity == input.identity, receipt.fingerprint == input.fingerprint else { throw OperationWorkError.identityConflict }
        }
        return result
    }
}

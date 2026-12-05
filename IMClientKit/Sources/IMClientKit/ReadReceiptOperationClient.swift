import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IMCore

/// TCP submission and independently available HTTP monotonic recovery share one frozen command.
public struct ReadReceiptOperationAdapter: ReadReceiptOperationClient {
    private let realtime: any ClientReadReceiptTransport
    private let credentials: any ClientMediaEdgeCredentialProvider
    private let transport: any ClientMediaEdgeHTTPTransport
    private let baseURL: URL
    public init(realtime: any ClientReadReceiptTransport, baseURL: URL,
                credentials: any ClientMediaEdgeCredentialProvider, transport: any ClientMediaEdgeHTTPTransport) throws {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else { throw HTTPFailure(kind:.invalidEndpoint,service:"accountAPI") }
        self.realtime=realtime;self.baseURL=baseURL;self.credentials=credentials;self.transport=transport
    }
    public func submit(_ command: RecordReadReceiptCommand) async throws -> ReadReceiptOperationReceipt {
        let value=try await realtime.recordReadReceipt(roomID:command.roomID,operationID:command.operationID,readThroughRoomSequence:command.readThroughRoomSequence)
        return try .init(command:command,receipt:.init(roomID:value.roomID,userID:value.userID,readThroughRoomSequence:value.readThroughRoomSequence,recordedAt:value.recordedAt))
    }
    public func recover(_ request: ReadReceiptRecoveryRequest) async throws -> ReadReceiptRecoveryResult {
        try Task.checkCancellation()
        let credential=try await credentials.mediaEdgeCredentials()
        guard !credential.accessToken.isEmpty,
            !credential.accessToken.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw ClientMediaTransferError.authorizationUnavailable }
        let command=request.command
        var urlRequest=URLRequest(url:baseURL.appending(path:"api/rooms/\(command.roomID.rawValue)/read-receipts/operations/recover"),cachePolicy:.reloadIgnoringLocalAndRemoteCacheData,timeoutInterval:15)
        urlRequest.httpMethod="POST";urlRequest.httpBody=try JSONEncoder().encode(request)
        urlRequest.setValue("Bearer \(credential.accessToken)",forHTTPHeaderField:"Authorization")
        urlRequest.setValue(credential.deviceID.rawValue,forHTTPHeaderField:"X-IM-Device-ID")
        urlRequest.setValue("application/json",forHTTPHeaderField:"Content-Type")
        urlRequest.setValue("application/json",forHTTPHeaderField:"Accept")
        urlRequest.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        HTTPRequestDeadline.attach(credential.requestDeadline,to:&urlRequest)
        let (data,response)=try await transport.data(for:urlRequest)
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw HTTPFailure.status(response,service:"accountAPI") }
        guard HTTPContract.isJSON(response),data.count <= 65_536 else { throw HTTPFailure(kind:.invalidResponse,service:"accountAPI",statusCode:response.statusCode) }
        let result=try JSONDecoder().decode(ReadReceiptRecoveryResult.self,from:data)
        switch result {
        case .originalReceipt(let value): guard value.validates(command) else { throw ReadReceiptRecoveryValidationError.invalidProof }
        case .watermarkProof(let value): guard value.validates(command) else { throw ReadReceiptRecoveryValidationError.invalidProof }
        default: break
        }
        return result
    }
}

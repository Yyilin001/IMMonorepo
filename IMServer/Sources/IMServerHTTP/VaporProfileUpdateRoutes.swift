import IMServerApplication
import IMServerContracts
import Foundation
import IMCore
import Vapor
import HTTPTypes

/// Field patches preserve unrelated changes; mutation receipts retain the original revision.
public struct VaporProfileUpdateRoutes: Sendable {
    private let authenticator: any GatewayAuthenticator
    private let profiles: ProfileUpdateService
    public init(authenticator: any GatewayAuthenticator, profiles: ProfileUpdateService) {
        self.authenticator = authenticator; self.profiles = profiles
    }
    public func register(on routes: RoutesBuilder) {
        routes.get("api", "profile", "me") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            return try response(await profiles.currentProfile(for: actor.userID))
        }
        routes.on(.put, "api", "profile", "me", maxBodySize: "8kb") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            let input = try await request.content.decode(ProfileUpdateHTTPRequest.self)
            let command: ProfileUpdateCommand
            do {
                guard let revision = ProfileRevision(rawValue: input.expectedRevision) else { throw Abort(.badRequest) }
                command = try .init(actorUserID: actor.userID, operationID: .init(input.operationID), expectedRevision: revision,
                    patch: input.patch, firstSubmissionDeadlineMilliseconds: input.firstSubmissionDeadlineMilliseconds)
            } catch { throw Abort(.badRequest) }
            do { return try response(await profiles.update(command)) }
            catch ProfileUpdateError.operationPayloadMismatch { throw Abort(.conflict, reason: "fingerprint_conflict") }
            catch ProfileUpdateError.unavailable { throw Abort(.notFound) }
            catch { throw Abort(.serviceUnavailable) }
        }
        routes.on(.post, "api", "profile", "me", "operations", "recover", maxBodySize: "2kb") { request async throws -> Response in
            let actor = try await request.authenticatedAccountIdentity(using: authenticator)
            let input = try await request.content.decode(ProfileOperationRecoveryHTTPRequest.self)
            let recovery: ProfileOperationRecoveryRequest
            do { recovery = try .init(actorUserID: actor.userID, operationID: .init(input.operationID), fingerprint: input.fingerprint, action: input.action) }
            catch { throw Abort(.badRequest) }
            do { return try response(await profiles.recover(recovery)) }
            catch { throw Abort(.serviceUnavailable) }
        }
    }
    private func response<T: Encodable>(_ value: T) throws -> Response {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"; headers[.cacheControl] = "no-store"; headers[.pragma] = "no-cache"
        return .init(status: .ok, headers: headers, body: .init(data: try JSONEncoder().encode(value)))
    }
}
public struct ProfileUpdateHTTPRequest: Content, Sendable {
    public let operationID: String
    public let expectedRevision: UInt64
    public let patch: ProfilePatch
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public init(operationID: String, expectedRevision: UInt64, patch: ProfilePatch, firstSubmissionDeadlineMilliseconds: UInt64) {
        self.operationID = operationID; self.expectedRevision = expectedRevision; self.patch = patch
        self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
    }
    enum CodingKeys: String, CodingKey {
        case operationID = "operation_id", expectedRevision = "expected_revision", patch
        case firstSubmissionDeadlineMilliseconds = "first_submission_deadline_ms"
    }
}
public struct ProfileOperationRecoveryHTTPRequest: Content, Sendable {
    public let operationID: String
    public let fingerprint: OperationFingerprint
    public let action: OperationRecoveryRequest.Action
    public init(operationID: String, fingerprint: OperationFingerprint, action: OperationRecoveryRequest.Action) {
        self.operationID = operationID; self.fingerprint = fingerprint; self.action = action
    }
    enum CodingKeys: String, CodingKey { case operationID = "operation_id", fingerprint, action }
}

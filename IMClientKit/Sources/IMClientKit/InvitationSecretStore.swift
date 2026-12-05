import Foundation
import IMCore

public enum InvitationSecretStoreError:Error,Equatable,Sendable { case unavailable,locked,missing,invalidReference,invalidSecret }
public protocol InvitationSecretStoring:Sendable {
    func save(_ authorization:GroupInvitationSecretAuthorization,reference:UUID,accountID:UserID) throws
    func load(reference:UUID,accountID:UserID) throws -> GroupInvitationSecretAuthorization
    func remove(reference:UUID,accountID:UserID) throws
}

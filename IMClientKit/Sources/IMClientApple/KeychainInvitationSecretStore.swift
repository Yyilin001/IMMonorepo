import IMClientRuntime
import IMClientNetwork
import IMClientPlatform
import IMCore
import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
/// Bearers never enter SQLite; installation/account/ref bind a device-only unlocked item.
public struct KeychainInvitationSecretStore:InvitationSecretStoring {
    private let service:String
    public init(installationBinding:LocalInstallationBinding) { service="im.invitation-bearers."+installationBinding.value.uuidString }
    #if canImport(Security)
    private func query(reference:UUID,accountID:UserID) throws -> [String:Any] {
        guard accountID.uuidValue != nil else {throw InvitationSecretStoreError.invalidReference}
        return [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:accountID.rawValue+":"+reference.uuidString,kSecAttrSynchronizable as String:false]
    }
    public func save(_ authorization:GroupInvitationSecretAuthorization,reference:UUID,accountID:UserID) throws {
        var q=try query(reference:reference,accountID:accountID)
        q[kSecValueData as String]=Data(authorization.rawValue.utf8)
        q[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status=SecItemAdd(q as CFDictionary,nil)
        if status==errSecDuplicateItem {
            // A durable reference cannot be rebound to another bearer.
            guard try load(reference:reference,accountID:accountID)==authorization else {throw InvitationSecretStoreError.invalidSecret};return
        }
        try check(status)
    }
    public func load(reference:UUID,accountID:UserID) throws -> GroupInvitationSecretAuthorization {
        var q=try query(reference:reference,accountID:accountID);q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        #if canImport(LocalAuthentication)
        let context=LAContext();context.interactionNotAllowed=true;q[kSecUseAuthenticationContext as String]=context
        #endif
        var result:CFTypeRef?;try check(SecItemCopyMatching(q as CFDictionary,&result))
        guard let bytes=result as? Data,let value=String(data:bytes,encoding:.utf8),let secret=try? GroupInviteSecret(value) else {throw InvitationSecretStoreError.invalidSecret}
        return .init(secret:secret)
    }
    public func remove(reference:UUID,accountID:UserID) throws {
        let status=SecItemDelete(try query(reference:reference,accountID:accountID) as CFDictionary)
        if status != errSecItemNotFound {try check(status)}
    }
    private func check(_ status:OSStatus) throws {
        if status==errSecSuccess {return}
        if status==errSecInteractionNotAllowed {throw InvitationSecretStoreError.locked}
        if status==errSecItemNotFound {throw InvitationSecretStoreError.missing}
        throw InvitationSecretStoreError.unavailable
    }
    #else
    public func save(_ authorization:GroupInvitationSecretAuthorization,reference:UUID,accountID:UserID) throws {throw InvitationSecretStoreError.unavailable}
    public func load(reference:UUID,accountID:UserID) throws -> GroupInvitationSecretAuthorization {throw InvitationSecretStoreError.unavailable}
    public func remove(reference:UUID,accountID:UserID) throws {throw InvitationSecretStoreError.unavailable}
    #endif
}

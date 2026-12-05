import Foundation
import IMActorContracts

/// A dedicated bootstrap-pinned signer; it has no ordinary service permissions.
public struct ActorTrustAdmissionAuthority: Sendable {
    public let deploymentID: UUID
    public let serviceID: ActorServiceID
    public init(deploymentID: UUID, serviceID: ActorServiceID) {
        self.deploymentID = deploymentID; self.serviceID = serviceID
    }
}

package struct ActorTrustAdmission: Codable, Sendable {
    package struct Service: Codable, Sendable {
        package let serviceID: ActorServiceID
        package let publicKey: Data
        package let permissions: Set<ActorServicePermission>
        package let hostedIDs: Set<ActorHostID>
        package let gatewayNodeIDs: Set<String>
        package let sourceIDs: Set<String>

        package init(_ service: ActorTrustedService) {
            serviceID = service.serviceID; publicKey = service.publicKey.rawRepresentation
            permissions = service.permissions; hostedIDs = service.hostedIDs; gatewayNodeIDs = service.gatewayNodeIDs; sourceIDs = service.sourceIDs
        }
        package func trustedService() throws -> ActorTrustedService {
            try .init(serviceID: serviceID, publicKey: publicKey, permissions: permissions,
                hostedIDs: hostedIDs, gatewayNodeIDs: gatewayNodeIDs, sourceIDs: sourceIDs)
        }
    }
    package let deploymentID: UUID
    package let services: [Service]
    package init(deploymentID: UUID, services: [ActorTrustedService]) {
        self.deploymentID = deploymentID; self.services = services.map(Service.init)
    }
}

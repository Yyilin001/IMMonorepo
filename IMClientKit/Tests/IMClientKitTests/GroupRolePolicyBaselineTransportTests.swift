import Foundation
import IMClientKit
import IMCore
import Testing

@Suite("group policy baseline wire")
struct GroupRolePolicyBaselineTransportTests {
    private let room = try! RoomID("00000000-0000-0000-0000-000000ABCDEF")

    @Test("complete roles retain empty permissions and initial membership fence")
    func completeBaseline() async throws {
        let wire = PolicyBaselineWire(scenario: "valid")
        let client = ProtobufSyncTransport(wire: wire, protocolVersion: UInt8(IMProtocolVersion.current))
        let value = try await client.fetchRolePolicyBaseline(roomID: room)
        #expect(value.roomID == room)
        #expect(value.permissionRevision == 4)
        #expect(value.membershipRevision == 0)
        #expect(value.roomSequence == 9)
        #expect(value.adminPermissions == [.inviteMembers])
        #expect(value.memberPermissions.isEmpty)
        #expect(await wire.requestedRooms() == [room.rawValue])
    }

    @Test("partial, conflicting, unbounded and uncorrelated baseline replies are rejected", arguments: ["missing", "duplicateRole", "owner", "unknownPermission", "duplicatePermission", "zeroVersion", "overflowVersion", "overflowMembership", "overflowSequence", "wrongRoom", "wrongCorrelation", "wrongVersion", "wrongBody"])
    func malformedBaseline(scenario: String) async throws {
        let client = ProtobufSyncTransport(wire: PolicyBaselineWire(scenario: scenario), protocolVersion: UInt8(IMProtocolVersion.current))
        await #expect(throws: RealtimeTransportError.unexpectedResponse) { try await client.fetchRolePolicyBaseline(roomID: room) }
    }

    @Test("owner-change retry metadata survives the wire and invalid requests do not send")
    func errors() async throws {
        let wire = PolicyBaselineWire(scenario: "ownerChanged")
        let client = ProtobufSyncTransport(wire: wire, protocolVersion: UInt8(IMProtocolVersion.current))
        await #expect(throws: RealtimeTransportError.server(code: "ROOM_OWNER_CHANGED", retryable: true, retryAfterSeconds: 1, currentRevision: nil)) {
            try await client.fetchRolePolicyBaseline(roomID: room)
        }
        await #expect(throws: RealtimeTransportError.unexpectedResponse) { try await client.fetchRolePolicyBaseline(roomID: .init("invalid")) }
        #expect(await wire.requestedRooms() == [room.rawValue])
    }
}

private actor PolicyBaselineWire: AuthenticatedFrameTransport {
    let scenario: String
    private var rooms: [String] = []
    init(scenario: String) { self.scenario = scenario }
    func requestedRooms() -> [String] { rooms }
    func request(_ frame: Frame) throws -> Frame {
        #expect(frame.command == .getGroupRolePolicyBaseline)
        let request = try ProtobufFrameCodec.decode(frame)
        guard case .getGroupRolePolicyBaseline(let input)? = request.body else { throw RealtimeTransportError.unexpectedResponse }
        #expect(request.protocolVersion == IMProtocolVersion.current)
        rooms.append(input.roomID)
        var result = IMEnvelope()
        result.requestID = request.requestID
        result.protocolVersion = request.protocolVersion
        result.groupRolePolicyBaseline.roomID = input.roomID.lowercased()
        result.groupRolePolicyBaseline.permissionRevision = 4
        result.groupRolePolicyBaseline.membershipRevision = 0
        result.groupRolePolicyBaseline.roomSequence = 9
        var admin = IMGroupRolePolicy(); admin.role = "admin"
        var permission = IMGroupRolePermission(); permission.permission = "invite_members"
        admin.permissions = [permission]
        var member = IMGroupRolePolicy(); member.role = "member"
        result.groupRolePolicyBaseline.policies = [admin, member]
        switch scenario {
        case "missing": result.groupRolePolicyBaseline.policies = [admin]
        case "duplicateRole": result.groupRolePolicyBaseline.policies = [admin, admin]
        case "owner": result.groupRolePolicyBaseline.policies[1].role = "owner"
        case "unknownPermission": result.groupRolePolicyBaseline.policies[0].permissions[0].permission = "unknown"
        case "duplicatePermission": result.groupRolePolicyBaseline.policies[0].permissions = [permission, permission]
        case "zeroVersion": result.groupRolePolicyBaseline.permissionRevision = 0
        case "overflowVersion": result.groupRolePolicyBaseline.permissionRevision = .max
        case "overflowMembership": result.groupRolePolicyBaseline.membershipRevision = .max
        case "overflowSequence": result.groupRolePolicyBaseline.roomSequence = .max
        case "wrongRoom": result.groupRolePolicyBaseline.roomID = "00000000-0000-0000-0000-000000000001"
        case "wrongCorrelation": result.requestID += 1
        case "wrongVersion": result.protocolVersion -= 1
        case "wrongBody": result.acknowledged = .init()
        case "ownerChanged": result.error.code = "ROOM_OWNER_CHANGED"; result.error.retryable = true; result.error.retryAfterSeconds = 1
        default: break
        }
        let encoded = try ProtobufFrameCodec.encode(result, frameVersion: scenario == "wrongVersion" ? frame.version - 1 : frame.version)
        if scenario == "valid" { #expect(encoded.command == .groupRolePolicyBaseline) }
        return encoded
    }
}

import IMV2RoomPlacementTestSupport
import Foundation
import IMV2ActorContracts
import Testing
@testable import IMV2ActorCluster

@Suite("Host registration survives transfer of its last partition")
struct V2ActorPlacementHostRegistrationTests {
    @Test("logical admission grants no partitions and rejects duplicate or oversized host rosters")
    func boundedAdmission() throws {
        let owner = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let initial = try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1,
            slots: [.init(owner: .init(host: owner, epoch: 1), transfer: nil)])
        var machine = V2ActorPlacementStateMachine(snapshot: initial)
        let added = V2ActorHostID(uuid: UUID()), command = V2ActorPlacementCommand.admitHost(added)
        try machine.apply(command, revision: 2)
        #expect(machine.snapshot.slots == initial.slots)
        #expect(machine.snapshot.registration(for: added) == .reserved(added))
        #expect(throws: V2ActorPlacementError.invalidTransition) { try machine.apply(command, revision: 3) }
        #expect(throws: V2ActorPlacementError.invalidTransition) { try machine.apply(.admitHost(owner.hostID), revision: 3) }
        for revision in UInt64(3)...64 {
            try machine.apply(.admitHost(.init(uuid: UUID())), revision: revision)
        }
        #expect(machine.snapshot.hosts.count == 64)
        #expect(throws: V2ActorPlacementError.invalidTransition) {
            try machine.apply(.admitHost(.init(uuid: UUID())), revision: 65)
        }
        #expect(machine.snapshot.slots == initial.slots)
    }

    @Test("Recovered ownership and pending transfers must match the complete Host roster")
    func snapshotRegistrationIntegrity() throws {
        let owner = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let successor = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let mismatched = V2ActorHostIdentity(hostID: owner.hostID, incarnationID: UUID())
        let slot = V2ActorPlacementSlot(owner: .init(host: owner, epoch: 1), transfer: nil)
        for hosts: [V2ActorPlacementHostRegistration] in [
            [.init(host: successor, retired: false)],
            [.init(host: mismatched, retired: false)],
            [.init(host: owner, retired: true)]
        ] {
            #expect(throws: V2ActorPlacementError.invalidConfiguration) {
                try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1, slots: [slot], hosts: hosts)
            }
        }
        let pending = V2ActorPlacementSlot(owner: slot.owner,
            transfer: .init(id: UUID(), successor: successor))
        #expect(throws: V2ActorPlacementError.invalidConfiguration) {
            try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1, slots: [pending],
                hosts: [.init(host: owner, retired: false)])
        }
        let retiredPending = try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1,
            slots: [.init(owner: slot.owner, transfer: pending.transfer, retired: true)],
            hosts: [.init(host: owner, retired: true), .init(host: successor, retired: true)])
        var machine = V2ActorPlacementStateMachine(snapshot: retiredPending)
        try machine.apply(.cancelTransfer(partition: 0, expected: slot.owner,
            transferID: pending.transfer!.id), revision: 2)
        #expect(machine.snapshot.slots[0].retired)
        #expect(machine.snapshot.slots[0].transfer == nil)
    }

    @Test("An absent or mismatched Host registration cannot withdraw ownership")
    func successorRegistrationRequired() throws {
        let owner = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let successor = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        for registration: V2ActorPlacementHostRegistration? in [nil,
            .init(host: .init(hostID: successor.hostID, incarnationID: UUID()), retired: false),
            .init(host: successor, retired: true)] {
            let initial = try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1,
                slots: [.init(owner: .init(host: owner, epoch: 1), transfer: nil)],
                hosts: [.init(host: owner, retired: false)] + (registration.map { [$0] } ?? []))
            var machine = V2ActorPlacementStateMachine(snapshot: initial)
            #expect(throws: V2ActorPlacementError.staleOwner) {
                try machine.apply(.beginTransfer(partition: 0, expected: initial.slots[0].owner,
                    transfer: .init(id: UUID(), successor: successor)), revision: 2)
            }
            #expect(machine.snapshot == initial)
        }
    }

    @Test("Retiring a pending successor prevents publication and incarnation replacement until cancellation")
    func pendingSuccessorRetirement() throws {
        let owner = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let successor = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let replacement = V2ActorHostIdentity(hostID: successor.hostID, incarnationID: UUID())
        let initial = try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1,
            slots: [.init(owner: .init(host: owner, epoch: 1), transfer: nil)],
            hosts: [.init(host: owner, retired: false), .init(host: successor, retired: false)])
        var machine = V2ActorPlacementStateMachine(snapshot: initial)
        let id = UUID()
        try machine.apply(.beginTransfer(partition: 0, expected: initial.slots[0].owner,
            transfer: .init(id: id, successor: successor)), revision: 2)
        try machine.apply(.retireHost(successor), revision: 3)
        let retired = machine.snapshot
        #expect(throws: V2ActorPlacementError.staleOwner) {
            try machine.apply(.completeTransfer(partition: 0, expected: initial.slots[0].owner,
                transferID: id), revision: 4)
        }
        #expect(throws: V2ActorPlacementError.staleOwner) {
            try machine.apply(.registerHost(previous: successor, successor: replacement), revision: 4)
        }
        #expect(machine.snapshot == retired)
        try machine.apply(.cancelTransfer(partition: 0, expected: initial.slots[0].owner,
            transferID: id), revision: 4)
        try machine.apply(.registerHost(previous: successor, successor: replacement), revision: 5)
        #expect(machine.snapshot.slots[0].owner == initial.slots[0].owner)
        #expect(machine.snapshot.registration(for: replacement.hostID)?.host == replacement)
    }

}

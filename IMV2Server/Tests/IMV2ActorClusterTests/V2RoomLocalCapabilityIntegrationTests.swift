import Crypto
import Foundation
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core
import NIOSSL
import Testing
@testable import IMV2ActorCluster

@Suite("Node-minted local room capability", .serialized, .timeLimit(.minutes(2)))
struct V2RoomLocalCapabilityIntegrationTests {
    @Test("two room commands share the authenticated local session and load once")
    func localTurn() async throws {
        try await withFixture { fixture in
            let client = fixture.client.commands(core: fixture.identity.hostID)
            for text in ["first", "second"] {
                let result = try await client.call(fixture.send(text: text), principal: .user(fixture.user), deadline: .now + .seconds(5))
                #expect(result == .recovery(.failure(.invalidRequest)))
            }
            #expect(await fixture.client.sessionCount() == 1)
            #expect(await fixture.executions.count() == 2)
            #expect(await fixture.owners.calls == 1)
        }
    }

    @Test("the caller's smaller request ceiling rejects before local dispatch")
    func callerRequestCeiling() async throws {
        try await withFixture(clientLimits: .init(maximumRequestBytes: 16_384)) { fixture in
            do {
                _ = try await fixture.client.commands(core: fixture.identity.hostID).call(fixture.send(
                    text: String(repeating: "x", count: 16_384)), principal: .user(fixture.user),
                    deadline: .now + .seconds(5))
                Issue.record("oversized local request dispatched")
            } catch {
                #expect(error as? V2RoomCallFailure == .notAccepted(.invalidRequest))
            }
            #expect(await fixture.executions.count() == 0)
        }
    }

    @Test("the host's smaller request ceiling rejects under its own trust boundary")
    func hostRequestCeiling() async throws {
        try await withFixture(hostLimits: .init(maximumRequestBytes: 16_384)) { fixture in
            do {
                _ = try await fixture.client.commands(core: fixture.identity.hostID).call(fixture.send(
                    text: String(repeating: "x", count: 16_384)), principal: .user(fixture.user),
                    deadline: .now + .seconds(5))
                Issue.record("host-oversized local request dispatched")
            } catch {
                #expect(error as? V2RoomCallFailure == .outcomeUnknown)
            }
            #expect(await fixture.executions.count() == 0)
        }
    }

    @Test("the host's smaller reply ceiling is enforced after local execution")
    func hostReplyCeiling() async throws {
        try await withFixture(hostLimits: .init(maximumReplyBytes: 16_384),
                              largeReply: true) { fixture in
            do {
                _ = try await fixture.client.commands(core: fixture.identity.hostID).call(fixture.send(text: "reply"),
                    principal: .user(fixture.user), deadline: .now + .seconds(5))
                Issue.record("oversized host reply was accepted")
            } catch {
                #expect(error as? V2RoomCallFailure == .outcomeUnknown)
            }
            #expect(await fixture.executions.count() == 1)
        }
    }

    @Test("timed-out local SQL-like work remains tracked until drain can finish")
    func localTimeoutAndDrain() async throws {
        let gate = ExecutionGate(closed: true)
        try await withFixture(executionGate: gate) { fixture in
            let call = Task {
                try await fixture.client.commands(core: fixture.identity.hostID).call(fixture.send(text: "pending"),
                    principal: .user(fixture.user), deadline: .now + .milliseconds(250))
            }
            try await gate.waitForEntry()
            let first = try await fixture.node.stop(deadline: .now + .milliseconds(40))
            #expect(!first.completed)
            #expect(first.remainingRooms == 1)
            do { _ = try await call.value; Issue.record("timed-out call appeared committed") }
            catch { #expect(error as? V2RoomCallFailure == .outcomeUnknown) }
            // The Host detaches the timed-out caller but owns the executing
            // turn, permit and lease until the executor actually finishes.
            // Once the inbound unknown reply has returned, the Client's
            // physical dispatch is correctly allowed to leave its registry.
            #expect(await fixture.client.quiesce(deadline: .now + .seconds(2)))
            #expect(await fixture.client.dispatchedCallCount() == 0)
            #expect(await gate.hasPendingExecution())
            let heldBudget = await fixture.budget.snapshot()
            #expect(heldBudget.commandCount == 1)
            #expect(heldBudget.byteCount > 0)
            #expect(first.proof == nil)
            let stillDraining = try await fixture.node.stop(deadline: .now + .milliseconds(40))
            #expect(!stillDraining.completed)
            #expect(stillDraining.remainingRooms == 1)

            await gate.open()
            let finished = try await fixture.node.stop(deadline: .now + .seconds(5))
            #expect(finished.completed)
            #expect(finished.remainingRooms == 0)
            #expect(await fixture.executions.count() == 1)
            let releasedBudget = await fixture.budget.snapshot()
            #expect(releasedBudget.commandCount == 0)
            #expect(releasedBudget.byteCount == 0)
            #expect(finished.proof?.host == fixture.identity)
            #expect(await fixture.client.dispatchedCallCount() == 0)
        }
    }

    private func withFixture(
        hostLimits: V2ActorAuthenticationLimits = try! .init(),
        clientLimits: V2ActorAuthenticationLimits = try! .init(),
        executionGate: ExecutionGate = .init(),
        largeReply: Bool = false,
        operation: (Fixture) async throws -> Void
    ) async throws {
        let fixture = try await Fixture(hostLimits: hostLimits, clientLimits: clientLimits,
                                        executionGate: executionGate, largeReply: largeReply)
        var operationError: (any Error)?
        do { try await operation(fixture) }
        catch { operationError = error }
        await executionGate.open()
        do {
            let stopped = try await fixture.node.stop(deadline: .now + .seconds(5))
            if !stopped.completed { throw V2ActorAuthenticationError.overloaded }
        } catch {
            Issue.record("local test node did not fully stop: \(error)")
            if operationError == nil { operationError = error }
        }
        do { try fixture.removeTemporaryFiles() }
        catch {
            Issue.record("local test certificate cleanup failed: \(error)")
            if operationError == nil { operationError = error }
        }
        if let operationError { throw operationError }
    }

    private struct Fixture: Sendable {
        let node: V2RoomClusterNode
        let client: V2RoomClusterClient
        let budget: V2RoomCommandBudget
        let owners: StaticOwner
        let descriptor: V2RoomClusterHostDescriptor
        let executions: ExecutionGate
        let identity: V2ActorHostIdentity
        let room = RoomID(uuid: UUID())
        let user = UserID(uuid: UUID())
        let owner: V2RoomDataOwner
        let temporaryDirectory: URL

        init(hostLimits: V2ActorAuthenticationLimits = try! .init(),
             clientLimits: V2ActorAuthenticationLimits = try! .init(),
             executionGate: ExecutionGate = .init(), largeReply: Bool = false) async throws {
            self.executions = executionGate
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "imv2-local-capability-\(UUID())")
            temporaryDirectory = directory
            try FileManager.default.createDirectory(at: directory,
                withIntermediateDirectories: true)
            var initialized = false
            defer { if !initialized { try? FileManager.default.removeItem(at: directory) } }
            let cert = directory.appending(path: "cert.pem")
            let key = directory.appending(path: "key.pem")
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            openssl.arguments = ["openssl", "req", "-x509", "-newkey", "ec",
                "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "1",
                "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                "-keyout", key.path, "-out", cert.path]
            openssl.standardOutput = FileHandle.nullDevice
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            try #require(openssl.terminationStatus == 0)
            let certificates = try NIOSSLCertificate.fromPEMFile(cert.path)
            var tls = TLSConfiguration.makeServerConfiguration(
                certificateChain: certificates.map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(file: key.path, format: .pem)))
            tls.minimumTLSVersion = .tlsv13
            tls.maximumTLSVersion = .tlsv13
            tls.certificateVerification = .fullVerification
            tls.trustRoots = .certificates(certificates)

            let hostIdentity = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            identity = hostIdentity
            owner = try .init(shardID: "allowed", epoch: 0)
            owners = StaticOwner(owner: owner)
            let callerKey = Curve25519.Signing.PrivateKey()
            let hostKey = Curve25519.Signing.PrivateKey()
            let caller = try V2ActorSigningIdentity(serviceID: .init("gateway"),
                privateKey: callerKey.rawRepresentation)
            let signer = try V2ActorSigningIdentity(serviceID: .init("host"),
                privateKey: hostKey.rawRepresentation)
            let trust = try V2ActorTrustStore(services: [
                .init(serviceID: caller.serviceID, publicKey: callerKey.publicKey.rawRepresentation,
                      permissions: [.userRoomCalls]),
                .init(serviceID: signer.serviceID, publicKey: hostKey.publicKey.rawRepresentation,
                      permissions: [], hostedIDs: [hostIdentity.hostID]),
            ])
            let runtime = try V2RoomRuntimeConfiguration(
                maximumActiveRooms: 2, maximumConcurrentRestores: 1,
                maximumActivationWaitersPerRoom: 2, maximumPendingActivations: 2,
                maximumActivationWaitersPerHost: 4, maximumConcurrentResolutions: 1,
                maximumConcurrentReservations: 1)
            let oversizedResponse: V2RoomResponse = .roomLog(.page(try .init(
                roomID: .init(uuid: UUID()),
                events: [try .init(sourceEventID: .init(uuid: UUID()), roomSequence: 1,
                                   projectionKind: "test", payload: Data(repeating: 7, count: 32_768))],
                nextRoomSequence: 1, hasMore: false, logTrimmedThroughRoomSequence: 0)))
            let commandBudget = V2RoomCommandBudget(configuration: runtime)
            budget = commandBudget
            let host = V2RoomActivationHost<V2RoomRequest, V2RoomResponse>(identity: hostIdentity,
                placement: PlacementFixedHostFixture(host: hostIdentity), configuration: runtime,
                budget: commandBudget, classify: { _ in .barrier },
                factory: .init { _ in
                    .init(restore: { _ in }, execute: { turn in
                        await executionGate.waitIfClosed()
                        return .committed(turn.items.map { _ in
                            largeReply ? oversizedResponse : .recovery(.failure(.invalidRequest))
                        })
                    }, invalidateReservation: { _ in }, close: {})
                })
            let config = try V2RoomClusterNodeConfiguration(name: "v2-local-capability-test",
                host: "localhost", port: Int.random(in: 30_000...60_000), tls: tls,
                threadPoolSize: 1, allowedShards: ["allowed"],
                serviceShardAccess: [caller.serviceID: ["allowed"]])
            let hostedNode = V2RoomClusterNode(configuration: config, identity: hostIdentity, host: host,
                addressing: .init(host: host, owners: owners, limits: runtime), signer: signer, trust: trust, authenticationLimits: hostLimits,
                runtimeConfiguration: runtime)
            node = hostedNode
            do {
                let descriptor = try await hostedNode.start()
                self.descriptor = descriptor
                let hostedClient = try await hostedNode.makeClient(signer: caller, trust: trust,
                                                                   limits: clientLimits)
                client = hostedClient
                try await hostedClient.installDiscovered(descriptor)
                initialized = true
            } catch {
                _ = try? await hostedNode.stop(deadline: .now + .seconds(5))
                throw error
            }
        }

        func send(text: String) throws -> V2RoomRequest {
            .messaging(.sendOperation(try .init(command: try .init(roomID: room, senderUserID: user,
                clientMessageID: .init(uuid: UUID()), text: text, media: [], mentions: [],
                entities: [], replyTo: nil, limits: .init(maxUTF8Bytes: 65_536)), firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)))
        }

        func removeTemporaryFiles() throws {
            try FileManager.default.removeItem(at: temporaryDirectory)
        }


    }

    private actor ExecutionGate {
        private var entered = 0
        private var closed = false
        private var pending: CheckedContinuation<Void, Never>?

        init(closed: Bool = false) { self.closed = closed }

        func waitIfClosed() async {
            entered += 1
            if closed { await withCheckedContinuation { pending = $0 } }
        }

        func count() -> Int { entered }

        func hasPendingExecution() -> Bool { pending != nil }

        func waitForEntry() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while entered == 0 {
                guard ContinuousClock.now < deadline else { throw V2ActorAuthenticationError.overloaded }
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        func open() { closed = false; pending?.resume(); pending = nil }
    }

    private actor StaticOwner: V2RoomDataOwnerResolving {
        let owner: V2RoomDataOwner
        var calls = 0
        init(owner: V2RoomDataOwner) { self.owner = owner }
        func owner(for roomID: RoomID) async throws -> V2RoomDataOwner {
            calls += 1
            return owner
        }
    }

}

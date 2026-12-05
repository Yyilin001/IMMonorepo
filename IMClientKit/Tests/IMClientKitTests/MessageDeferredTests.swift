import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

@Suite("Bound message mutation HTTP backpressure")
struct MessageDeferredTests {
    @Test("HTTP floor survives SQLite restart and explicit continuation",arguments:[120,90_000])
    func mutationFloor(seconds:Int) async throws {
        let f=try MutationWorkFixture();defer { f.remove() }
        let transport=MessageDeferredTransport(seconds:seconds)
        let client=try HTTPMessageMutationOperationClient(baseURL:URL(string:"https://account.invalid")!,credentials:transport,transport:transport)
        let service=MessageMutationOperationService(accountID:f.account,store:f.store,client:client)
        let id=try await f.store.enqueueMessageMutation(f.edit(message:f.message,text:"frozen"))
        let before=Date()
        try await service.execute(f.claim(id))
        let work=try #require(try await f.store.operationWork(id:id))
        #expect(work.execution == .awaitingConfirmation)
        #expect(work.nextActionAt >= before.addingTimeInterval(Double(seconds)-1))
        try await f.store.close()
        let reopened=try GRDBLocalSyncStore(databaseURL:f.url,installationBinding:f.binding,userID:f.account)
        try await reopened.retryOperationWorkByUser(id:id,now:Date())
        #expect(try await reopened.operationWork(id:id)?.nextActionAt == work.nextActionAt)
        #expect(try await reopened.dueOperationWork(now:before.addingTimeInterval(30),kinds:[.editMessage]).isEmpty)
        try await reopened.close()
    }

}
private actor MessageDeferredTransport:ClientMediaEdgeCredentialProvider,ClientMediaEdgeHTTPTransport {
    let seconds:Int
    init(seconds:Int) { self.seconds=seconds }
    func mediaEdgeCredentials() throws -> ClientMediaEdgeCredentials { try .init(accessToken:"fixture",deviceID:.init("fixture-device")) }
    func data(for request:URLRequest) async throws -> (Data,HTTPURLResponse) {
        let body=try #require(request.httpBody),url=try #require(request.url)
        let command = try JSONDecoder().decode(MessageEditOperationCommand.self, from: body)
        let hint = try MessageOperationRetryHint(identity: command.identity, fingerprint: command.fingerprint,
            reason: .rateLimited, retryAfterMilliseconds: 1_000)
        let output = try JSONEncoder().encode(MessageMutationRecoveryResult.deferred(hint))
        return (output,try #require(HTTPURLResponse(url:url,statusCode:429,httpVersion:nil,headerFields:["Content-Type":"application/json","Retry-After":String(seconds)])))
    }
}

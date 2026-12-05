import Foundation
import SwiftUI
import UIKit
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
@Suite("App send action handoff")
struct OperationConversationSenderTests {
    @Test("mentions and reply enter the immutable local send action")
    func groupMentionsReachDurableIntent() async throws {
        let f=try AppMessageWorkFixture();defer { f.remove() }
        let sender=OperationConversationSender(service:f.send)
        let mentions:[MentionTarget]=[.user(.init(uuid:UUID())),.everyone]
        let reply=MessageReplyReference(messageID:.init(uuid:UUID()))
        #expect(try await sender.send(text:"请关注",media:[],mentions:mentions,entities:[],replyTo:reply,in:f.room.rawValue) == .queuedForRetry)
        let intent=try #require(try await f.store.preparingSendIntents().first)
        #expect(intent.text=="请关注" && intent.mentions==mentions && intent.replyTo==reply)
        #expect(await f.remote.calls==0)
        try await f.store.close()
    }
    @Test("confirmation is correlated to this send, never an older committed message")
    func trackedConfirmationUsesExactIntent() async throws {
        let f = try AppMessageWorkFixture(); defer { f.remove() }
        let older = try await f.send.enqueueMessage(roomID: f.room, text: "older")
        try await f.store.handOffSendIntent(older)
        let work = try #require(try await f.store.dueOperationWork(now: .now, kinds: [.sendMessage]).first)
        try await f.send.execute(f.claim(work))
        let sender = OperationConversationSender(service: f.send)
        let current = try await sender.enqueueTracked(text: "current", mentions: [], entities: [], replyTo: nil, roomID: f.room.rawValue)
        var updates = await sender.sendConfirmations(intentID: current).makeAsyncIterator()
        let initial = try await updates.next()
        #expect(initial == .some(nil))
        try await f.store.handOffSendIntent(current)
        let currentWork = try #require(try await f.store.dueOperationWork(now: .now, kinds: [.sendMessage]).first)
        try await f.send.execute(f.claim(currentWork))
        var committed = false
        while let state = try await updates.next() {
            if state == .committed { committed = true; break }
        }
        #expect(committed)
        try await f.store.close()
    }

    @Test("untracked media cannot bypass resource Ready dependencies")
    func untrackedMediaRejected() async throws {
        let f=try AppMessageWorkFixture();defer { f.remove() }
        let sender=OperationConversationSender(service:f.send)
        await #expect(throws:OperationWorkError.dependencyUnavailable) {
            try await sender.send(text:"",media:[.init(mediaID:.init(uuid:UUID()))],in:f.room.rawValue)
        }
        #expect(try await f.store.preparingSendIntents().isEmpty)
        try await f.store.close()
    }
}

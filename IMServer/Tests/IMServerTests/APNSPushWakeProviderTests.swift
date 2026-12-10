@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("APNs Push alert wire & JWT authorizer")
struct APNSPushWakeProviderTests {
    @Test("JWT timestamps reject overflow and nonfinite clocks", arguments: [
        Double(Int64.max), Double.infinity, -Double.infinity, Double.nan, -1.0
    ])
    func rejectsUnrepresentableTimestamp(seconds: Double) throws {
        let authorizer = try APNSJWTAuthorizer(teamID: "TEST", keyID: "TEST", privateKeyRawBase64: Data(repeating: 1, count: 32).base64EncodedString())
        #expect(throws: APNSPushProviderError.invalidConfiguration) {
            try authorizer.authorizationValue(now: Date(timeIntervalSince1970: seconds))
        }
    }

    @Test("JWT issuance retains integral seconds", arguments: [0.0, 42.75, 1_750_000_000.999])
    func preservesTimestamp(seconds: Double) throws {
        let authorizer = try APNSJWTAuthorizer(teamID: "TEST", keyID: "TEST", privateKeyRawBase64: Data(repeating: 1, count: 32).base64EncodedString())
        let token = try authorizer.authorizationValue(now: Date(timeIntervalSince1970: seconds))
        let components = token.split(separator: ".")
        #expect(components.count == 3)
        var payload = String(components[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        let data = try #require(Data(base64Encoded: payload))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((json["iat"] as? NSNumber)?.int64Value == Int64(seconds))
    }

    @Test("account notification alert wire carries opaque identifiers and mutable-content without plaintext chat content")
    func accountNotificationAlertWire() throws {
        let endpoint = try endpoint()
        let url = try #require(APNSAlertWireSupport.endpointURL(for: endpoint))
        let roomUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000501")!
        let messageUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000502")!
        let userUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000503")!
        let request = try APNSAlertWireSupport.makeAlertRequest(
            url: url,
            authorization: "bearer test",
            topic: "com.stskcxfz.imapp",
            collapseID: messageUUID.uuidString.lowercased(),
            threadID: roomUUID.uuidString.lowercased(),
            fallbackBody: APNSAlertWireSupport.fallbackMentionBody,
            badge: 5,
            metadata: [
                "v": 1,
                "user_id": userUUID.uuidString.lowercased(),
                "room_id": roomUUID.uuidString.lowercased(),
                "message_id": messageUUID.uuidString.lowercased(),
                "room_sequence": 42,
                "is_mention": true,
            ]
        )
        #expect(request.headers["apns-push-type"] == "alert")
        #expect(request.headers["apns-priority"] == "10")
        #expect(request.headers["apns-topic"] == "com.stskcxfz.imapp")
        #expect(request.headers["apns-collapse-id"] == messageUUID.uuidString.lowercased())
        let root = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let aps = try #require(root["aps"] as? [String: Any])
        #expect((aps["mutable-content"] as? NSNumber)?.intValue == 1)
        #expect((aps["content-available"] as? NSNumber)?.intValue == 1)
        #expect((aps["badge"] as? NSNumber)?.intValue == 5)
        #expect(aps["thread-id"] as? String == roomUUID.uuidString.lowercased())
        let alert = try #require(aps["alert"] as? [String: String])
        #expect(alert == ["title": "新消息", "body": "有人在会话中提及了你"])
        let im = try #require(root["im"] as? [String: Any])
        #expect((im["v"] as? NSNumber)?.intValue == 1)
        #expect(im["room_id"] as? String == roomUUID.uuidString.lowercased())
        #expect(im["message_id"] as? String == messageUUID.uuidString.lowercased())
        #expect((im["room_sequence"] as? NSNumber)?.intValue == 42)
        #expect((im["is_mention"] as? NSNumber)?.boolValue == true)
    }

    private func endpoint() throws -> PushDeviceEndpoint {
        .init(
            deviceID: try DeviceID("00000000-0000-0000-0000-000000000402"),
            provider: .apns,
            environment: .development,
            token: String(repeating: "a", count: 64),
            generation: UUID(uuidString: "00000000-0000-0000-0000-000000000403")!
        )
    }
}

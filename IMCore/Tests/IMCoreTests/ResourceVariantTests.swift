import Foundation
import Testing
@testable import IMCore

struct ResourceVariantTests {
    @Test func originalMetadataRevisionDoesNotChangeByteIdentity() throws {
        let resource = ResourceKey(home: .room(.init(uuid: UUID())), mediaID: .init(uuid: UUID()))
        let key = ResourceVariantKey(resource: resource)
        let facts = try ResourceVariantDescriptor(key: key, checksum: .init(value: String(repeating: "a", count: 64)), byteCount: 12)
        #expect(try JSONDecoder().decode(ResourceVariantDescriptor.self, from: JSONEncoder().encode(facts)) == facts)
        let variant = ResourceVariantID(uuid: UUID())
        let first = ResourceVariantKey(resource: resource, rendition: .derived(id: variant, version: try .init(1)))
        let second = ResourceVariantKey(resource: resource, rendition: .derived(id: variant, version: try .init(2)))
        #expect(Set([key, first, second]).count == 3)
        #expect(ResourceVariantKey(resource: .init(home: .room(.init(uuid: UUID())), mediaID: resource.mediaID)) != key)
    }

    @Test(arguments: [Int64.min, -1, 0]) func invalidVersionsCannotCrossCodable(value: Int64) throws {
        #expect(throws: ResourceValidationError.invalidDescriptor) { try ResourceVariantVersion(value) }
        #expect(throws: ResourceValidationError.invalidDescriptor) {
            try JSONDecoder().decode(ResourceVariantVersion.self, from: JSONEncoder().encode(value))
        }
    }

    @Test func decodedByteFactsUseTheSameValidation() throws {
        let key = ResourceVariantKey(resource: .init(home: .account(.init(uuid: UUID())), mediaID: .init(uuid: UUID())))
        let value = try ResourceVariantDescriptor(key: key, checksum: .init(value: String(repeating: "b", count: 64)), byteCount: 1)
        var body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        body["byteCount"] = 0
        #expect(throws: ResourceValidationError.invalidDescriptor) {
            try JSONDecoder().decode(ResourceVariantDescriptor.self, from: JSONSerialization.data(withJSONObject: body))
        }
    }
}

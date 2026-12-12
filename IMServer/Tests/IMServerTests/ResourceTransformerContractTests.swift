@testable import IMServerApplication
@testable import IMServerContracts
import IMCore
import Testing

struct ResourceClientDimensionsValidationTests {
    @Test func declarationsMustMatchMeasuredOrientedDimensions() throws {
        let measured = try ResourceImageDimensions(width: 80, height: 120)
        try measured.validate(clientDimensions: .init(width: 80, height: 120))
        try measured.validate(clientDimensions: nil)
        #expect(throws: ResourceTransformError.contentRejected) {
            try measured.validate(clientDimensions: .init(width: 120, height: 80))
        }
        #expect(throws: ResourceTransformError.contentRejected) {
            try measured.validate(clientDimensions: .init(width: 1, height: 1))
        }
    }
}
#if canImport(ImageIO) && canImport(CoreGraphics)
import Crypto
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import IMServer
@testable import IMServerInfrastructure

struct ResourceTransformerContractTests {
    @Test func chatVariantsPersistTheirOwnBytesAndReceipts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let binding = try StorageBinding(id: "local", configurationRevision: 1)
        let storage = try LocalResourceStorage(root: root, binding: binding)
        let registry = try ResourceStorageRegistry(storages: [storage], defaultBinding: binding)
        func jpeg(_ width: Int) throws -> Data {
            let context = try #require(CGContext(data: nil, width: width, height: width / 2, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let bytes = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
            return bytes as Data
        }
        let previews = try ResourceClientPreviews(thumbnailJPEG: jpeg(320), posterJPEG: jpeg(1280))
        let outputs = try [320: storage.allocate(), 1280: storage.allocate()]
        let receipts = try await ResourcePreviewWriter.storePreviews(previews, outputs: outputs, registry: registry)
        #expect(receipts.count == 2)
        for (size, bytes) in [(320, previews.thumbnailJPEG), (1280, previews.posterJPEG)] {
            let receipt = try #require(receipts[size])
            #expect(receipt.reference == outputs[size])
            #expect(receipt.byteCount == Int64(bytes.count))
            #expect(receipt.sha256 == Data(SHA256.hash(data: bytes)))
            let stream = try await storage.read(receipt.reference)
            var actual = Data()
            while let chunk = try await stream.next() { actual.append(chunk) }
            #expect(actual == bytes)
        }
    }

    @Test(arguments: [(0, 1), (1, 0), (-1, 1), (16385, 1), (10000, 10000)])
    func rejectsInvalidDimensions(dimensions: (Int, Int)) throws {
        #expect(throws: ResourceTransformError.contentRejected) {
            try ResourceImageDimensions(width: dimensions.0, height: dimensions.1)
        }
        let bytes = Data("{\"width\":\(dimensions.0),\"height\":\(dimensions.1)}".utf8)
        #expect(throws: ResourceTransformError.contentRejected) { try JSONDecoder().decode(ResourceImageDimensions.self, from: bytes) }
    }
}
#endif

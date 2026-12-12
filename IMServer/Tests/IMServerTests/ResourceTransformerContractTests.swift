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
        let receipts = try await ResourceVariantProcessor.storePreviews(previews, outputs: outputs, registry: registry)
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

    @Test func workerReportsDimensionsAfterEXIFOrientation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 480,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        let original = root.appendingPathComponent("rotated.jpg")
        let destination = try #require(CGImageDestinationCreateWithURL(original as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let worker = Process(); worker.executableURL = package.appendingPathComponent(".build/debug/IMResourceImageWorker")
        worker.arguments = [original.path, root.path, "preview"]
        try worker.run(); worker.waitUntilExit()
        #expect(worker.terminationStatus == 0)
        let facts = try JSONDecoder().decode(ResourceImageDimensions.self, from: Data(contentsOf: root.appendingPathComponent("source-dimensions.json")))
        #expect(facts.width == 80 && facts.height == 120)
    }
    @Test(arguments: [(0, 1), (1, 0), (-1, 1), (16385, 1), (10000, 10000)])
    func rejectsInvalidDimensions(dimensions: (Int, Int)) throws {
        #expect(throws: ResourceTransformError.contentRejected) {
            try ResourceImageDimensions(width: dimensions.0, height: dimensions.1)
        }
        let bytes = Data("{\"width\":\(dimensions.0),\"height\":\(dimensions.1)}".utf8)
        #expect(throws: ResourceTransformError.contentRejected) { try JSONDecoder().decode(ResourceImageDimensions.self, from: bytes) }
    }
    @Test func isolatedAvatarProcessorProducesFixedMetadataFreePNGs() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let context=try #require(CGContext(data:nil,width:300,height:160,bitsPerComponent:8,bytesPerRow:1200,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:0.2,green:0.5,blue:0.9,alpha:1));context.fill(CGRect(x:0,y:0,width:300,height:160))
        let image=try #require(context.makeImage())
        let original=root.appendingPathComponent("original.png")
        let destination=try #require(CGImageDestinationCreateWithURL(original as CFURL,UTType.png.identifier as CFString,1,nil))
        CGImageDestinationAddImage(destination,image,[kCGImagePropertyGPSDictionary:[kCGImagePropertyGPSLatitude:42]] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let data=try Data(contentsOf:original)
        let binding=try StorageBinding(id:"local",configurationRevision:1)
        let storage=try LocalResourceStorage(root:root.appendingPathComponent("objects"),binding:binding)
        let input=try await storage.write(storage.allocate(),byteCount:Int64(data.count),sha256:Data(SHA256.hash(data:data)),bytes:LocalResourceStorage.stream(file:original))
        let registry=try ResourceStorageRegistry(storages:[storage],defaultBinding:binding)
        let package=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let transformer=try LocalResourceTransformer(executable:package.appendingPathComponent(".build/debug/IMResourceImageWorker"),temporaryDirectory:root.appendingPathComponent("work"))
        let outputs=try [128:storage.allocate(),256:storage.allocate()]
        let receipts=try await transformer.transform(input:input,recipe:.avatar,outputs:outputs,registry:registry)
        #expect(receipts.count==2)
        // Exact reference/length is insufficient when the provider returns bytes
        // inconsistent with the expected immutable digest. Never decode/publish it.
        let wrongDigest = try StoredObjectFacts(reference: input.reference, byteCount: input.byteCount, sha256: Data(repeating: 0, count: 32))
        await #expect(throws: ResourceProviderError.integrityMismatch) {
            try await transformer.transform(input: wrongDigest, recipe: .avatar, outputs: outputs, registry: registry)
        }
        for receipt in receipts {
            #expect(receipt.sourceDimensions == (try ResourceImageDimensions(width: 300, height: 160)))
            let stream=try await storage.read(receipt.facts.reference)
            var bytes=Data();while let chunk=try await stream.next() {bytes.append(chunk)}
            let source=try #require(CGImageSourceCreateWithData(bytes as CFData,nil))
            let properties=try #require(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == receipt.size)
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == receipt.size)
            #expect(properties[kCGImagePropertyGPSDictionary]==nil)
        }
    }
}
#endif

import Foundation

/// 服务端统一的 JSON 编解码入口，集中管理编码策略，避免各模块散落裸调 `JSONEncoder()` / `JSONDecoder()`。
public enum ServerJSON {
    public static func makeEncoder(
        outputFormatting: JSONEncoder.OutputFormatting = [],
        dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .deferredToDate
    ) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = outputFormatting
        encoder.dateEncodingStrategy = dateEncodingStrategy
        return encoder
    }

    public static func makeDecoder(
        dateDecodingStrategy: JSONDecoder.DateDecodingStrategy = .deferredToDate
    ) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = dateDecodingStrategy
        return decoder
    }

    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        try makeEncoder().encode(value)
    }

    public static func encodeString<Value: Encodable>(_ value: Value) throws -> String {
        String(decoding: try encode(value), as: UTF8.self)
    }

    public static func encodeSorted<Value: Encodable>(_ value: Value) throws -> Data {
        try makeEncoder(outputFormatting: [.sortedKeys]).encode(value)
    }

    public static func encodeSortedString<Value: Encodable>(_ value: Value) throws -> String {
        String(decoding: try encodeSorted(value), as: UTF8.self)
    }

    public static func encodeCanonical<Value: Encodable>(_ value: Value) throws -> Data {
        try makeEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try makeDecoder().decode(type, from: data)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from string: String) throws -> Value {
        try makeDecoder().decode(type, from: Data(string.utf8))
    }
}

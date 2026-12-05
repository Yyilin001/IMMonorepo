import Foundation

public enum ResourceFileProtection:String,Sendable {
    case complete="NSFileProtectionComplete"
    case untilFirstAuthentication="NSFileProtectionCompleteUntilFirstUserAuthentication"
}
public protocol ResourceFileProtectionWriting:Sendable {
    func apply(_ protection:ResourceFileProtection,to file:URL) throws
}
public struct SystemResourceFileProtectionWriter:ResourceFileProtectionWriting {
    public init() {}
    public func apply(_ protection:ResourceFileProtection,to file:URL) throws {
        #if os(iOS) || os(tvOS) || os(watchOS)
        // NSFileProtectionKey accepts an NSString value (Foundation contract).
        try FileManager.default.setAttributes([.protectionKey:protection.rawValue],ofItemAtPath:file.path)
        #endif
    }
}

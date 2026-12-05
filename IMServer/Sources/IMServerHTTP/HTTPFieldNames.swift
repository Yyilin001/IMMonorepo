import Vapor
import HTTPTypes

extension HTTPField.Name {
    static let deviceID = Self("X-IM-Device-ID")!
    static let accountEdgeAuthorization = Self("X-IM-Account-Edge-Authorization")!
    static let accountClientAddress = Self("X-IM-Account-Client-Address")!
}

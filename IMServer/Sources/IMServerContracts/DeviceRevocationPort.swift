import IMCore

/// 关闭当前网关上某台已吊销设备的连接。
public protocol DeviceConnectionRevoking: Sendable {
    func revoke(deviceID: DeviceID) async
}

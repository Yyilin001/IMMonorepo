import IMServerContracts

public extension RoomServerOwnerResources {
    /// 提供每个所有者的回执指标，同时不暴露准入批处理器。
    var receiptBatchMetrics: any ReadReceiptBatchMetricsReading { receiptBatcher }
}

import IMServerContracts

extension PostgresForwardReceiptStore: ForwardReceiptReading {}
extension PostgresForwardDeliveryStore: ForwardDeliveryStatusReading {}
extension PostgresForwardExportStore: ForwardExportPreparing {}
extension PostgresForwardInboxStore: ForwardTerminalReceiptReading {}
extension ForwardMediaImportWorker: ForwardMediaImportRunning {}
extension PostgresRoomWriteStore: ForwardExportImporting {}

import Foundation

/// Replica JSON is distinct from the original application's AES-GCM container.
enum BackupCodec {
    static let format = "app.launchos.replica.backup"
    static let schemaVersion = 1

    static func decode(_ data: Data) throws -> LaunchOSBackupDocument {
        // An opaque file is not necessarily an original backup: do not guess or decrypt it.
        guard let first = data.first(where: { ![9, 10, 13, 32].contains($0) }), first == 123 else {
            throw BackupValidationError.invalid("文件不是支持的复刻 JSON 备份。原版 AES-GCM 加密备份尚不支持；请使用复刻导出的备份或原版数据库布局导入。")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document: LaunchOSBackupDocument
        do { document = try decoder.decode(LaunchOSBackupDocument.self, from: data) }
        catch { throw BackupValidationError.invalid("JSON 备份损坏或结构不受支持：\(error.localizedDescription)") }
        try validateFormat(document)
        return document
    }

    static func validateFormat(_ document: LaunchOSBackupDocument) throws {
        // Both absent is the previously exported replica format. Producer version is not schema.
        if document.format == nil && document.schemaVersion == nil { return }
        guard document.format == format, document.schemaVersion == schemaVersion else {
            throw BackupValidationError.invalid("不支持的备份格式或 schemaVersion。")
        }
    }

    static func encode(_ document: LaunchOSBackupDocument) throws -> Data {
        var document = document
        document.format = format
        document.schemaVersion = schemaVersion
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(document)
    }
}

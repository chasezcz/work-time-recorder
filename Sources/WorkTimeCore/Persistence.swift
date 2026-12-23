import Foundation

/// 需要落盘的完整应用状态。
public struct AppState: Codable, Equatable, Sendable {
    public var settings: Settings
    public var ledger: WorkTimeLedger
    /// 节假日缓存，键为 `国家代码-年份`，例如 `CN-2026`。
    public var holidays: [String: [HolidayDay]]
    /// 各年份节假日的最后更新时间。
    public var lastHolidayRefresh: [String: Date]
    public var createdAt: Date

    public init(
        settings: Settings = Settings(),
        ledger: WorkTimeLedger = WorkTimeLedger(),
        holidays: [String: [HolidayDay]] = [:],
        lastHolidayRefresh: [String: Date] = [:],
        createdAt: Date = Date()
    ) {
        self.settings = settings
        self.ledger = ledger
        self.holidays = holidays
        self.lastHolidayRefresh = lastHolidayRefresh
        self.createdAt = createdAt
    }

    public func holidays(countryCode: String, year: Int) -> [HolidayDay] {
        holidays[HolidayDay.cacheKey(countryCode: countryCode, year: year)] ?? []
    }

    /// 拉取某年节假日时使用的按日期索引表。
    public func holidayIndex(countryCode: String, years: [Int]) -> [String: HolidayDay] {
        var index: [String: HolidayDay] = [:]
        for year in years {
            for day in holidays(countryCode: countryCode, year: year) {
                index[day.date] = day
            }
        }
        return index
    }

    private enum CodingKeys: String, CodingKey {
        case settings
        case ledger
        case holidays
        case lastHolidayRefresh
        case createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        settings = (try? container.decode(Settings.self, forKey: .settings)) ?? Settings()
        ledger = try container.decodeIfPresent(WorkTimeLedger.self, forKey: .ledger) ?? WorkTimeLedger()
        holidays = (try? container.decode([String: [HolidayDay]].self, forKey: .holidays)) ?? [:]
        lastHolidayRefresh = (try? container.decode([String: Date].self, forKey: .lastHolidayRefresh)) ?? [:]
        createdAt = (try? container.decode(Date.self, forKey: .createdAt)) ?? Date()
    }
}

public protocol StatePersisting: AnyObject {
    func load() -> AppState
    func save(_ state: AppState) throws
    func saveIncremental(_ state: AppState, changedDays: Set<String>, deletedDays: Set<String>, metadataChanged: Bool) throws
    func flushSnapshot(_ state: AppState)
}

extension StatePersisting {
    public func saveIncremental(_ state: AppState, changedDays: Set<String>, deletedDays: Set<String>, metadataChanged: Bool) throws {
        try save(state)
    }

    public func flushSnapshot(_ state: AppState) {}
}

/// 状态文件读写：默认存放在 `~/Library/Application Support/WorkTimeRecorder/state.json`。
/// 自 1.3.0 起主存储为 SQLite（`worktime.sqlite`），StateFileStore 保留用于旧文件迁移与兼容导入。
public final class StateFileStore: StatePersisting {
    public let directoryURL: URL
    public let fileURL: URL
    /// 上次加载时若因文件损坏触发恢复，这里记录备份文件位置。
    public private(set) var lastCorruptBackupURL: URL?

    public init(directoryURL: URL? = nil) {
        let directory = directoryURL ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("WorkTimeRecorder", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("WorkTimeRecorder", isDirectory: true)
        self.directoryURL = directory
        self.fileURL = directory.appendingPathComponent("state.json")
        self.lastCorruptBackupURL = nil
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static func makeEncoder(timeZone: TimeZone = AppTimeZone.beijing) -> JSONEncoder {
        let encoder = JSONEncoder()
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = fractional.date(from: text) ?? standard.date(from: text) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "无法解析 ISO8601 时间戳：\(text)"
            )
        }
        return decoder
    }

    public func load() -> AppState {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return AppState()
        }
        do {
            var state = try Self.makeDecoder().decode(AppState.self, from: data)
            state.settings.normalize()
            return state
        } catch {
            // 数据损坏时先备份，再以全新状态启动，避免用户数据被静默覆盖。
            let backup = directoryURL.appendingPathComponent("state-corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: fileURL, to: backup)
            lastCorruptBackupURL = backup
            return AppState()
        }
    }

    /// 在修改或清空前把当前数据文件复制一份带时间戳的备份，返回备份文件 URL。
    @discardableResult
    public func backupExistingState(label: String = "backup") -> URL? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0 else { return nil }
        let stamp = AppCalendar.formatter("yyyyMMdd-HHmmss").string(from: Date())
        let safeLabel = label.replacingOccurrences(of: " ", with: "-")
        var backup = directoryURL.appendingPathComponent("state-backup-\(safeLabel)-\(stamp).json")
        var counter = 1
        while FileManager.default.fileExists(atPath: backup.path) {
            backup = directoryURL.appendingPathComponent("state-backup-\(safeLabel)-\(stamp)-\(counter).json")
            counter += 1
        }
        do {
            try FileManager.default.copyItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }

    public func save(_ state: AppState) throws {
        let data = try Self.makeEncoder(timeZone: state.settings.timeZone).encode(state)
        try data.write(to: fileURL, options: .atomic)
    }
}

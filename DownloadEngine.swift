import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import UserNotifications

enum EncodingMethod: String, Codable, CaseIterable, Sendable {
    case software, hardware
    var title: String {
        self == .software ? "Software (Slower, smaller file size)" : "Hardware (Faster, larger file size)"
    }
}

enum EncodingQuality: String, Codable, CaseIterable, Sendable {
    case high, standard
    var title: String { rawValue.capitalized }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let storedValue = try container.decode(String.self)
        if storedValue == "best" {
            self = .high
        } else if let quality = Self(rawValue: storedValue) {
            self = quality
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown encoding quality")
        }
    }
    var softwareCRF: String {
        switch self {
        case .high: "16"
        case .standard: "28"
        }
    }
    var hardwareQuality: String {
        switch self {
        case .high: "80"
        case .standard: "65"
        }
    }
}

struct EncodingConfiguration: Codable, Equatable, Sendable {
    static let preferenceKey = "encodingConfigurationV1"
    static let defaultEnabled = true
    static let defaults = EncodingConfiguration()
    var method: EncodingMethod = .hardware
    var quality: EncodingQuality = .high

    init(method: EncodingMethod = .hardware, quality: EncodingQuality = .high) {
        self.method = method
        self.quality = quality
    }

    private enum CodingKeys: String, CodingKey { case method, quality }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        method = (try? values.decode(EncodingMethod.self, forKey: .method)) ?? .hardware
        quality = (try? values.decode(EncodingQuality.self, forKey: .quality)) ?? .high
    }

    static func load() -> EncodingConfiguration {
        guard let data = UserDefaults.standard.data(forKey: preferenceKey),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return .defaults }
        return value
    }

    func videoArguments(copyAudio: Bool = true) -> [String] {
        let video = switch method {
        case .software:
            ["-c:v", "libx265", "-tag:v", "hvc1", "-crf", quality.softwareCRF,
                    "-preset", "ultrafast"]
        case .hardware:
            ["-c:v", "hevc_videotoolbox", "-allow_sw", "0",
                    "-q:v", quality.hardwareQuality, "-tag:v", "hvc1"]
        }
        return video + (copyAudio ? ["-c:a", "copy"] : [])
    }
}

enum DownloadFilenameFormat: String, CaseIterable, Sendable, Hashable, Codable {
    case firstSegment, startDateTime, startTime
    case currentDateTime, streamNameRandom, random, askEachTime
    static let defaultFormat = Self.streamNameRandom

    var title: String {
        switch self {
        case .firstSegment: "Stream name - first segment"
        case .startDateTime: "Stream name - start date - start time"
        case .startTime: "Stream name - start time"
        case .currentDateTime: "Stream name - current date - current time"
        case .streamNameRandom: "Stream name - random 10-character string"
        case .random: "Random 10-character string"
        case .askEachTime: "Ask each time"
        }
    }
}

struct DownloadRequest: Sendable, Codable {
    let stream: Stream
    let start: Date
    let duration: Int
    let outputFolder: URL
    let encodeH265: Bool
    let retryAttempts: Int
    let retryDelay: Double
    let maximumConcurrentSegments: Int
    let filenameFormat: DownloadFilenameFormat

    var encodingConfiguration: EncodingConfiguration? = nil
    var editOutput = false
    var isScheduled = false
    var end: Date { start.addingTimeInterval(TimeInterval(duration)) }
    var availableAfter: Date { isScheduled ? end.addingTimeInterval(15) : .distantPast }
    var shouldEncodeDownload: Bool {
        encodeH265 && MediaTrimPreferences.canEncodeDownload(category: stream.category, editing: editOutput)
    }
}

extension DownloadRequest {
    private enum CodingKeys: String, CodingKey {
        case stream, start, duration, outputFolder, encodeH265, retryAttempts, retryDelay
        case maximumConcurrentSegments, filenameFormat, encodingConfiguration
        // Keep the released storage key so existing queues preserve their editing choice.
        case editOutput = "trimVideo"
        case isScheduled
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        stream = try values.decode(Stream.self, forKey: .stream)
        start = try values.decode(Date.self, forKey: .start)
        duration = try values.decode(Int.self, forKey: .duration)
        outputFolder = try values.decode(URL.self, forKey: .outputFolder)
        guard (1...DownloadLimits.maximumDuration).contains(duration), start.timeIntervalSince1970.isFinite,
              outputFolder.isFileURL else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid saved download range or folder"))
        }
        encodeH265 = (try? values.decode(Bool.self, forKey: .encodeH265)) ?? false
        editOutput = (try? values.decode(Bool.self, forKey: .editOutput)) ?? false
        isScheduled = try values.decodeIfPresent(Bool.self, forKey: .isScheduled) ?? false
        retryAttempts = min(10, max(1, (try? values.decode(Int.self, forKey: .retryAttempts)) ?? 3))
        retryDelay = DownloadLimits.retryDelay((try? values.decode(Double.self, forKey: .retryDelay)) ?? 2)
        maximumConcurrentSegments = min(50, max(1, (try? values.decode(Int.self, forKey: .maximumConcurrentSegments)) ?? 5))
        filenameFormat = (try? values.decode(DownloadFilenameFormat.self, forKey: .filenameFormat)) ?? .firstSegment
        encodingConfiguration = try? values.decode(EncodingConfiguration.self, forKey: .encodingConfiguration)
        if encodingConfiguration == nil, encodeH265 {
            encodingConfiguration = EncodingConfiguration(method: .software, quality: .standard)
        }
    }
}

struct QueuedDownload: Identifiable, Codable, Sendable {
    let id: UUID
    let request: DownloadRequest

    init(id: UUID = UUID(), request: DownloadRequest) {
        self.id = id
        self.request = request
    }
}

struct PendingOutputEdit: Identifiable, Codable, Sendable {
    let id: UUID
    let request: DownloadRequest?
    let output: URL
    var title: String { request?.stream.name ?? output.deletingPathExtension().lastPathComponent }

    init(id: UUID = UUID(), request: DownloadRequest? = nil, output: URL) {
        self.id = id
        self.request = request
        self.output = output
    }

    private enum CodingKeys: String, CodingKey { case id, request, output }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        request = try values.decodeIfPresent(DownloadRequest.self, forKey: .request)
        output = try values.decode(URL.self, forKey: .output)
        guard output.isFileURL else {
            throw DecodingError.dataCorruptedError(forKey: .output, in: values, debugDescription: "An output edit requires a local file.")
        }
    }
}

extension QueuedDownload {
    private enum CodingKeys: String, CodingKey { case id, request }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? values.decode(UUID.self, forKey: .id)) ?? UUID()
        request = try values.decode(DownloadRequest.self, forKey: .request)
    }
}

struct DownloadUpdate: Sendable {
    let status: String
    let progress: Double
}

private enum FragmentMediaTiming {
    private struct Box {
        let type: String
        let payload: Range<Int>
    }

    static func firstPresentationTime(in url: URL) -> Double? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 1_048_576) else { return nil }
        func uint(_ offset: Int, _ count: Int = 4) -> UInt64? {
            guard offset >= 0, count > 0, offset <= data.count - count else { return nil }
            return (offset..<(offset + count)).reduce(UInt64(0)) { ($0 << 8) | UInt64(data[$1]) }
        }
        func boxes(_ range: Range<Int>) -> [Box] {
            var result: [Box] = [], position = range.lowerBound
            while position <= range.upperBound - 8 {
                guard let small = uint(position) else { break }
                let header = small == 1 ? 16 : 8
                let length = small == 1 ? uint(position + 8, 8) : small == 0 ? UInt64(range.upperBound - position) : small
                guard let length, length >= header, length <= range.upperBound - position else { break }
                let end = position + Int(length)
                let type = String(decoding: data[(position + 4)..<(position + 8)], as: UTF8.self)
                result.append(Box(type: type, payload: (position + header)..<end))
                position = end
            }
            return result
        }
        var scales: [UInt64: Double] = [:], defaults: [UInt64: UInt64] = [:]
        let top = boxes(0..<data.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { return nil }
        for trak in boxes(moov.payload).filter({ $0.type == "trak" }) {
            let children = boxes(trak.payload)
            guard let tkhd = children.first(where: { $0.type == "tkhd" }),
                  let mdia = children.first(where: { $0.type == "mdia" }) else { continue }
            let media = boxes(mdia.payload)
            guard let mdhd = media.first(where: { $0.type == "mdhd" }),
                  let hdlr = media.first(where: { $0.type == "hdlr" }),
                  hdlr.payload.count >= 12 else { continue }
            let kind = String(decoding: data[(hdlr.payload.lowerBound + 8)..<(hdlr.payload.lowerBound + 12)], as: UTF8.self)
            guard ["vide", "soun"].contains(kind), let tkVersion = uint(tkhd.payload.lowerBound, 1),
                  let mdVersion = uint(mdhd.payload.lowerBound, 1),
                  let id = uint(tkhd.payload.lowerBound + (tkVersion == 1 ? 20 : 12)),
                  let scale = uint(mdhd.payload.lowerBound + (mdVersion == 1 ? 20 : 12)), scale > 0 else { continue }
            scales[id] = Double(scale)
        }
        if let mvex = boxes(moov.payload).first(where: { $0.type == "mvex" }) {
            for trex in boxes(mvex.payload).filter({ $0.type == "trex" }) {
                if let id = uint(trex.payload.lowerBound + 4), let duration = uint(trex.payload.lowerBound + 12) { defaults[id] = duration }
            }
        }
        for moof in top.filter({ $0.type == "moof" }) {
            var earliest: Double?
            for traf in boxes(moof.payload).filter({ $0.type == "traf" }) {
                let children = boxes(traf.payload)
                guard let tfhd = children.first(where: { $0.type == "tfhd" }),
                      let tfdt = children.first(where: { $0.type == "tfdt" }),
                      let flags = uint(tfhd.payload.lowerBound), let id = uint(tfhd.payload.lowerBound + 4),
                      let scale = scales[id], let version = uint(tfdt.payload.lowerBound, 1),
                      let base = uint(tfdt.payload.lowerBound + 4, version == 1 ? 8 : 4) else { continue }
                var field = tfhd.payload.lowerBound + 8
                if flags & 1 != 0 { field += 8 }
                if flags & 2 != 0 { field += 4 }
                let defaultDuration = flags & 8 != 0 ? uint(field) : defaults[id]
                var decodeTime = Double(base)
                for trun in children.filter({ $0.type == "trun" }) {
                    guard let runFlags = uint(trun.payload.lowerBound), let count = uint(trun.payload.lowerBound + 4), count <= 100_000 else { continue }
                    var position = trun.payload.lowerBound + 8
                    if runFlags & 1 != 0 { position += 4 }
                    if runFlags & 4 != 0 { position += 4 }
                    for _ in 0..<Int(count) {
                        let duration: UInt64?
                        if runFlags & 0x100 != 0 { duration = uint(position); position += 4 } else { duration = defaultDuration }
                        if runFlags & 0x200 != 0 { position += 4 }
                        if runFlags & 0x400 != 0 { position += 4 }
                        var composition = 0.0
                        if runFlags & 0x800 != 0 {
                            guard let offset = uint(position) else { break }
                            composition = runFlags >> 24 == 1 ? Double(Int32(bitPattern: UInt32(offset))) : Double(offset)
                            position += 4
                        }
                        guard position <= trun.payload.upperBound, let duration, duration > 0 else { break }
                        let presentation = (decodeTime + composition) / scale
                        earliest = min(earliest ?? presentation, presentation)
                        decodeTime += Double(duration)
                    }
                }
            }
            if let earliest { return earliest }
        }
        return nil
    }
}

struct StreamSegmentClock: Codable, Sendable {
    let referenceStart: Date
    let referenceSegment: Int
    let segmentDuration: Double

    func date(for segment: Int) -> Date {
        referenceStart.addingTimeInterval((Double(segment) - Double(referenceSegment)) * segmentDuration)
    }

    func segments(for request: DownloadRequest) throws -> [Int] {
        Array(try DownloadEngine.segmentRange(start: request.start, duration: request.duration,
            referenceStart: referenceStart, referenceSegment: referenceSegment, segmentDuration: segmentDuration))
    }

    func save(in workspace: URL) throws {
        try JSONEncoder().encode(self).write(to: workspace.appendingPathComponent("segment-timing.json"), options: .atomic)
    }

    static func load(in workspace: URL) -> Self? {
        guard let data = try? Data(contentsOf: workspace.appendingPathComponent("segment-timing.json")) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

enum PartialDownloadKind: Sendable {
    case mpd
    case fmp4
    case transportStream
}

struct IncompleteDownload: Identifiable, Sendable {
    let id = UUID()
    let request: DownloadRequest
    let workspace: URL
    let kind: PartialDownloadKind
    let segments: [Int]
    let failedSegments: [Int]
    let output: URL
    let firstAvailableSegment: Int?

    init(
        request: DownloadRequest,
        workspace: URL,
        kind: PartialDownloadKind,
        segments: [Int],
        failedSegments: [Int],
        output: URL,
        firstAvailableSegment: Int? = nil
    ) {
        self.request = request
        self.workspace = workspace
        self.kind = kind
        self.segments = segments
        self.failedSegments = failedSegments
        self.output = output
        self.firstAvailableSegment = firstAvailableSegment
    }
}

enum DownloadError: LocalizedError {
    case invalidStream
    case invalidDuration
    case futureTime
    case dateTooOld
    case radioDateTooOld
    case ffmpegMissing
    case failedSegments([Int])
    case incomplete(IncompleteDownload)
    case httpStatus(Int, URL)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidStream:
            "Only .mpd or .m3u8 streams are accepted."
        case .invalidDuration:
            "Choose media duration."
        case .futureTime:
            "Chosen time cannot be in the future."
        case .dateTooOld:
            "Chosen date must be within the past 7 days."
        case .radioDateTooOld:
            "Chosen date must be within the past 24 hours."
        case .ffmpegMissing:
            "ffmpeg was not found. Install it with Homebrew before downloading."
        case .failedSegments(let segments):
            "Some segments could not be downloaded: \(segments.prefix(3).map(String.init).joined(separator: ", "))."
        case .incomplete:
            "The stream ended or is not available for the complete requested time."
        case .httpStatus(let status, let url):
            "HTTP \(status): \(url.absoluteString)"
        case .processFailed(let message):
            message
        }
    }
}

enum NotificationDelivery: String, CaseIterable, Sendable, Hashable {
    case inApp = "In-app"
    case system = "System"
    case both = "All"
    case none = "None"

    var usesInAppPopup: Bool {
        self == .inApp || self == .both
    }

    var usesSystemNotification: Bool {
        self == .system || self == .both
    }
}

enum NotificationEventDelivery: String, CaseIterable, Sendable, Hashable {
    case useDefault = "Use default"
    case inApp = "In-app"
    case system = "System"
    case both = "All"
    case none = "None"

    func resolved(using defaultDelivery: NotificationDelivery) -> NotificationDelivery {
        switch self {
        case .useDefault: defaultDelivery
        case .inApp: .inApp
        case .system: .system
        case .both: .both
        case .none: .none
        }
    }
}

enum DownloadNotificationAction {
    static let completionCategoryIdentifier = "download-complete"
    static let showInFinderIdentifier = "show-in-finder"
}

@MainActor
enum DownloadNotifications {
    private static let preferenceKey = "downloadNotificationDelivery"
    private static let previousPreferenceKey = "downloadCompletionNotificationStyle"
    private static let legacyPreferenceKey = "downloadNotifications"
    private static let startPreferenceKey = "downloadStartNotificationDelivery"
    private static let completionPreferenceKey = "downloadCompletionNotificationDelivery"
    private static let failurePreferenceKey = "downloadFailureNotificationDelivery"
    private static let legacyStartPreferenceKey = "showDownloadStartNotification"
    private static let legacyCompletionPreferenceKey = "showDownloadCompletionNotification"
    private static let legacyFailurePreferenceKey = "showDownloadFailureNotification"
    private static let startInAppPreferenceKey = "downloadStartInAppNotification"
    private static let startSystemPreferenceKey = "downloadStartSystemNotification"
    private static let completionInAppPreferenceKey = "downloadCompletionInAppNotification"
    private static let completionSystemPreferenceKey = "downloadCompletionSystemNotification"
    private static let failureInAppPreferenceKey = "downloadFailureInAppNotification"
    private static let failureSystemPreferenceKey = "downloadFailureSystemNotification"

    static func migrateLegacyPreferenceIfNeeded(in defaults: UserDefaults = .standard) {
        if defaults.object(forKey: preferenceKey) == nil {
            if let previousValue = defaults.string(forKey: previousPreferenceKey),
               NotificationDelivery(rawValue: previousValue) != nil {
                defaults.set(previousValue, forKey: preferenceKey)
            } else if defaults.object(forKey: legacyPreferenceKey) != nil {
                let delivery: NotificationDelivery = defaults.bool(forKey: legacyPreferenceKey) ? .both : .inApp
                defaults.set(delivery.rawValue, forKey: preferenceKey)
                defaults.removeObject(forKey: legacyPreferenceKey)
            }
        }

        migrateChannelPreferences(
            in: defaults,
            inAppKey: startInAppPreferenceKey,
            systemKey: startSystemPreferenceKey,
            eventDeliveryKey: startPreferenceKey,
            legacyKey: legacyStartPreferenceKey,
            defaultDelivery: .inApp
        )
        migrateChannelPreferences(
            in: defaults,
            inAppKey: completionInAppPreferenceKey,
            systemKey: completionSystemPreferenceKey,
            eventDeliveryKey: completionPreferenceKey,
            legacyKey: legacyCompletionPreferenceKey,
            defaultDelivery: .useDefault
        )
        migrateChannelPreferences(
            in: defaults,
            inAppKey: failureInAppPreferenceKey,
            systemKey: failureSystemPreferenceKey,
            eventDeliveryKey: failurePreferenceKey,
            legacyKey: legacyFailurePreferenceKey,
            defaultDelivery: .useDefault
        )
    }

    private static var startSystem: Bool { boolPreference(forKey: startSystemPreferenceKey) }
    private static var completionSystem: Bool { boolPreference(forKey: completionSystemPreferenceKey) }
    private static var failureInApp: Bool { boolPreference(forKey: failureInAppPreferenceKey) }
    private static var failureSystem: Bool { boolPreference(forKey: failureSystemPreferenceKey) }
    private static var streamCheckSystem: Bool {
        (UserDefaults.standard.object(forKey: StreamAvailabilityPreferences.enabledKey) as? Bool ?? StreamAvailabilityPreferences.defaultEnabled)
            && UserDefaults.standard.bool(forKey: StreamAvailabilityPreferences.startSystemKey)
    }

    static func requestPermission() {
        guard AppResources.isAppBundle else { return }
        guard startSystem || completionSystem || failureSystem || streamCheckSystem else {
            return
        }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    static var showsInAppFailure: Bool { failureInApp }

    static func postStarted(request: DownloadRequest) {
        guard startSystem else { return }
        postSystemNotification(
            title: "Download started",
            body: startMessage(for: request)
        )
    }

    static func startMessage(for request: DownloadRequest) -> String {
        "Downloading \(request.stream.name) from \(formattedDateTime(request.start)) for \(DateFormats.duration(request.duration))."
    }

    static func inAppStartMessage(for request: DownloadRequest) -> String {
        "Downloading \(request.stream.name) for \(DateFormats.duration(request.duration))"
    }

    static func postStreamStatusCheckStarted(_ event: StreamStatusCheckStarted) {
        guard streamCheckSystem else { return }
        postSystemNotification(title: "Stream status check started", body: event.message)
    }

    static func postCompletion(request: DownloadRequest, output: URL) {
        guard completionSystem else { return }
        postSystemNotification(
            title: "Download complete!",
            body: completionMessage(for: request),
            userInfo: ["completedOutputPath": output.path],
            categoryIdentifier: DownloadNotificationAction.completionCategoryIdentifier
        )
    }

    static func completionMessage(for request: DownloadRequest) -> String {
        "Successfully downloaded \(request.stream.name) for \(DateFormats.duration(request.duration)) on \(formattedDateTime(request.start))."
    }

    static func postIncomplete(failedSegmentCount: Int, totalSegmentCount: Int) {
        guard failureSystem else { return }
        postSystemNotification(
            title: "Download incomplete",
            body: "Failed to download \(failedSegmentCount) of \(totalSegmentCount) segments."
        )
    }

    static func postFailure(request: DownloadRequest, message: String) {
        guard failureSystem else { return }
        postSystemNotification(
            title: "Download failed",
            body: "\(request.stream.name) (\(formattedDateTime(request.start))): \(message)"
        )
    }

    private static func formattedDateTime(_ date: Date) -> String {
        DateFormats.displayDateTime(
            date,
            format: UserDefaults.standard.string(forKey: "dateFormat") ?? "dd/MM/yyyy"
        )
    }

    private static func postSystemNotification(
        title: String,
        body: String,
        userInfo: [String: String] = [:],
        categoryIdentifier: String? = nil
    ) {
        guard AppResources.isAppBundle else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = userInfo
            content.categoryIdentifier = categoryIdentifier ?? ""
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    private static func migrateChannelPreferences(
        in defaults: UserDefaults,
        inAppKey: String,
        systemKey: String,
        eventDeliveryKey: String,
        legacyKey: String,
        defaultDelivery: NotificationEventDelivery
    ) {
        guard defaults.object(forKey: inAppKey) == nil || defaults.object(forKey: systemKey) == nil else {
            return
        }

        let eventDelivery: NotificationEventDelivery
        if let value = defaults.string(forKey: eventDeliveryKey),
           let parsedValue = NotificationEventDelivery(rawValue: value) {
            eventDelivery = parsedValue
        } else if defaults.object(forKey: legacyKey) != nil {
            eventDelivery = defaults.bool(forKey: legacyKey) ? .useDefault : .none
        } else {
            eventDelivery = defaultDelivery
        }

        let defaultDelivery = NotificationDelivery(
            rawValue: defaults.string(forKey: preferenceKey) ?? ""
        ) ?? .inApp
        let resolvedDelivery = eventDelivery.resolved(using: defaultDelivery)
        if defaults.object(forKey: inAppKey) == nil {
            defaults.set(resolvedDelivery.usesInAppPopup, forKey: inAppKey)
        }
        if defaults.object(forKey: systemKey) == nil {
            defaults.set(resolvedDelivery.usesSystemNotification, forKey: systemKey)
        }
    }

    private static func boolPreference(forKey key: String) -> Bool {
        migrateLegacyPreferenceIfNeeded()
        return UserDefaults.standard.bool(forKey: key)
    }
}

@MainActor
final class DownloadController: ObservableObject {
    typealias DownloadRunner = @Sendable (DownloadRequest, @escaping @Sendable (DownloadUpdate) async -> Void) async throws -> URL
    typealias IncompleteRunner = @Sendable (IncompleteDownload, @escaping @Sendable (DownloadUpdate) async -> Void) async throws -> URL
    typealias OutputEditor = @MainActor (URL, String) async -> URL?
    @Published private(set) var status = "Ready"
    @Published private(set) var progress = 0.0 {
        didSet { updateDockProgress() }
    }
    @Published private(set) var isDownloading = false {
        didSet { updateDockProgress() }
    }
    @Published var completedOutput: URL?
    @Published var completedRequest: DownloadRequest?
    @Published var errorMessage: String?
    @Published private(set) var incompleteDownload: IncompleteDownload?
    @Published private(set) var currentRequest: DownloadRequest?
    @Published private(set) var lastDownloadStarted: DownloadRequest?
    @Published private(set) var downloadStartID: UUID?
    @Published private(set) var lastDownloadStartedFromQueue = false
    @Published private(set) var queue: [QueuedDownload]
    var scheduledDownloads: [QueuedDownload] {
        queue.enumerated().filter { $0.element.request.isScheduled }.sorted {
            if $0.element.request.start == $1.element.request.start { return $0.offset < $1.offset }
            return $0.element.request.start < $1.element.request.start
        }.map(\.element)
    }
    @Published private(set) var isQueuePaused: Bool
    @Published private(set) var pendingEdits: [PendingOutputEdit]
    @Published private(set) var activeEditID: UUID?
    private var completionSequencePosition = 0
    private var activeTask: Task<Void, Never>?
    private var activeOperationID: UUID?
    private var activeIncompleteDownload: IncompleteDownload?
    private var activeQueuedDownload: QueuedDownload?
    private enum IncompleteResolution { case retry, save }
    private struct IncompleteJob {
        let item: QueuedDownload
        let download: IncompleteDownload
        var resolution: IncompleteResolution?
        let errorMessage: String?
    }
    private var incompleteJobs: [IncompleteJob] = []
    var incompleteDownloadError: String? {
        incompleteJobs.first { $0.download.id == incompleteDownload?.id }?.errorMessage
    }
    private let queueDefaultsKey = "BBCD4Mac.downloadQueue"
    private let queuePauseDefaultsKey = "BBCD4Mac.downloadQueuePaused"

    private let defaults: UserDefaults
    private var queueRecoveryData: Data?
    private let pendingEditsKey = "BBCD4Mac.pendingOutputEdits"
    private var editsRecoveryData: Data?
    private var editingTask: Task<Void, Never>?
    private let runDownload: DownloadRunner
    private let retryDownload: IncompleteRunner
    private let savePartial: IncompleteRunner
    private let showsInAppFailure: @MainActor () -> Bool
    private let presentEditor: OutputEditor
    private var isShuttingDown = false
    private var scheduleTask: Task<Void, Never>?
    private let currentDate: @MainActor () -> Date

    init(defaults: UserDefaults = .standard, automaticallyStartsQueue: Bool = true,
         runDownload: @escaping DownloadRunner = DownloadEngine.run,
         retryDownload: @escaping IncompleteRunner = DownloadEngine.retry,
         savePartial: @escaping IncompleteRunner = DownloadEngine.savePartial,
         showsInAppFailure: @escaping @MainActor () -> Bool = { DownloadNotifications.showsInAppFailure },
         presentEditor: @escaping OutputEditor = MediaTrimWindow.present,
         currentDate: @escaping @MainActor () -> Date = Date.init) {
        self.defaults = defaults
        self.runDownload = runDownload
        self.retryDownload = retryDownload
        self.savePartial = savePartial
        self.showsInAppFailure = showsInAppFailure
        self.presentEditor = presentEditor
        self.currentDate = currentDate
        let loaded = Self.loadQueue(in: defaults)
        queue = loaded.items
        queueRecoveryData = loaded.recovery
        isQueuePaused = defaults.bool(forKey: queuePauseDefaultsKey)
        if let data = defaults.data(forKey: pendingEditsKey) {
            let decoded = try? JSONDecoder().decode(RecoverableArray<PendingOutputEdit>.self, from: data)
            var ids = Set<UUID>()
            var paths = Set<String>()
            pendingEdits = (decoded?.values ?? []).filter {
                ids.insert($0.id).inserted && paths.insert($0.output.standardizedFileURL.path).inserted
            }
            if decoded == nil || decoded?.skippedCount != 0 || pendingEdits.count != decoded?.values.count { editsRecoveryData = data }
        } else { pendingEdits = [] }

        if automaticallyStartsQueue {
            DispatchQueue.main.async { [weak self] in
                self?.startNextDownloadIfPossible()
            }
        }
    }

    private func updateDockProgress() {
        if isDownloading {
            DockDownloadProgress.shared.show(progress: progress)
        } else {
            DockDownloadProgress.shared.hide()
        }
    }

    func submit(_ request: DownloadRequest) {
        if request.isScheduled || isDownloading || !incompleteJobs.isEmpty {
            enqueue(request)
        } else {
            start(request)
        }
    }

    func enqueue(_ request: DownloadRequest) {
        queue.append(QueuedDownload(request: request))
        saveQueue()
        startNextDownloadIfPossible()
    }

    func removeQueuedDownload(_ item: QueuedDownload) {
        queue.removeAll { $0.id == item.id }
        saveQueue()
        if scheduleTask != nil { startNextDownloadIfPossible() }
    }

    func moveQueuedDownloads(fromOffsets source: IndexSet, toOffset destination: Int, scheduled: Bool? = nil) {
        guard scheduled != true else { return }
        if let scheduled {
            let indices = queue.indices.filter { queue[$0].request.isScheduled == scheduled }
            guard source.allSatisfy({ indices.indices.contains($0) }), (0...indices.count).contains(destination) else { return }
            var items = indices.map { queue[$0] }
            items.move(fromOffsets: source, toOffset: destination)
            for (index, item) in zip(indices, items) { queue[index] = item }
        } else {
            queue.move(fromOffsets: source, toOffset: destination)
        }
        saveQueue()
        if scheduleTask != nil { startNextDownloadIfPossible() }
    }

    func clearQueue() {
        queue.removeAll()
        saveQueue()
        scheduleTask?.cancel()
        scheduleTask = nil
    }

    func toggleQueuePaused() {
        isQueuePaused.toggle()
        defaults.set(isQueuePaused, forKey: queuePauseDefaultsKey)

        startNextDownloadIfPossible()
    }

    private func start(_ request: DownloadRequest, fromQueue: Bool = false, item: QueuedDownload? = nil) {
        guard !isDownloading else { return }
        activeQueuedDownload = item ?? QueuedDownload(request: request)
        saveQueue()
        if !playbackBatchActive {
            completionSequencePosition = 0
            playbackBatchActive = true
        }
        completedOutput = nil
        completedRequest = nil
        currentRequest = request
        lastDownloadStarted = request
        lastDownloadStartedFromQueue = fromQueue
        downloadStartID = UUID()
        isDownloading = true
        progress = 0
        status = "Preparing download…"
        DownloadNotifications.postStarted(request: request)
        let operationID = beginOperation()

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await runDownload(request) { update in
                    await self.apply(update, operationID: operationID)
                }
                guard self.isCurrent(operationID) else { return }
                try await completeDownload(request: request, output: output, operationID: operationID)
            } catch DownloadError.incomplete(let incomplete) {
                guard self.isCurrent(operationID) else { return }
                status = "Download incomplete"
                DownloadNotifications.postIncomplete(
                    failedSegmentCount: incomplete.failedSegments.count,
                    totalSegmentCount: incomplete.segments.count
                )
                resolveIncompleteDownload(incomplete, operationID: operationID)
            } catch is CancellationError {
                finishCancelled(operationID)
            } catch {
                guard self.isCurrent(operationID) else { return }
                errorMessage = error.localizedDescription
                status = "Error"
                DownloadNotifications.postFailure(request: request, message: error.localizedDescription)
                finishOperation(operationID)
            }
        }
    }

    func savePartialDownload(id: UUID? = nil) {
        requestIncompleteResolution(id: id, resolution: .save)
    }

    func retryIncompleteDownload(id: UUID? = nil) {
        requestIncompleteResolution(id: id, resolution: .retry)
    }

    private func requestIncompleteResolution(id: UUID?, resolution: IncompleteResolution) {
        guard let id = id ?? incompleteDownload?.id,
              let index = incompleteJobs.firstIndex(where: { $0.download.id == id && $0.resolution == nil }) else { return }
        incompleteJobs[index].resolution = resolution
        refreshIncompleteDownload()
        saveQueue()
        startNextDownloadIfPossible()
    }

    private func refreshIncompleteDownload() {
        let next = incompleteJobs.first(where: { $0.resolution == nil })?.download
        if incompleteDownload?.id != next?.id { incompleteDownload = next }
    }

    private func startIncompleteResolution(_ job: IncompleteJob) {
        guard let resolution = job.resolution, !isDownloading else { return }
        let incomplete = job.download
        activeQueuedDownload = job.item
        activeIncompleteDownload = incomplete
        saveQueue()
        currentRequest = incomplete.request
        isDownloading = true
        progress = 0
        status = resolution == .retry ? "Retrying from the failed segment…" : "Saving downloaded segments…"
        let operationID = beginOperation()
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let runner = resolution == .retry ? retryDownload : savePartial
                let output = try await runner(incomplete) { update in
                    await self.apply(update, operationID: operationID)
                }
                guard self.isCurrent(operationID) else { return }
                try await completeDownload(request: incomplete.request, output: output, operationID: operationID)
            } catch DownloadError.incomplete(let nextIncomplete) {
                guard self.isCurrent(operationID) else { return }
                status = "Download incomplete"
                DownloadNotifications.postIncomplete(
                    failedSegmentCount: nextIncomplete.failedSegments.count,
                    totalSegmentCount: nextIncomplete.segments.count
                )
                resolveIncompleteDownload(nextIncomplete, operationID: operationID)
            } catch is CancellationError {
                finishCancelled(operationID)
            } catch {
                guard self.isCurrent(operationID) else { return }
                errorMessage = error.localizedDescription
                status = "Error"
                DownloadNotifications.postFailure(request: incomplete.request, message: error.localizedDescription)
                if showsInAppFailure() {
                    retainIncompleteDownload(incomplete, errorMessage: error.localizedDescription)
                } else {
                    DownloadEngine.discard(incomplete)
                    errorMessage = nil
                }
                finishOperation(operationID)
            }
        }
    }

    func cancelCurrentDownload() {
        guard isDownloading else { return }
        let cancelledTask = activeTask
        cancelledTask?.cancel()
        if let incomplete = activeIncompleteDownload {
            TemporaryMediaFiles.shared.trackCleanup(Task {
                await cancelledTask?.value
                DownloadEngine.discard(incomplete)
            })
        }
        activeTask = nil
        activeOperationID = nil
        activeIncompleteDownload = nil
        activeQueuedDownload = nil
        saveQueue()
        currentRequest = nil
        completedOutput = nil
        errorMessage = nil
        progress = 0
        isDownloading = false
        status = "Cancelled"
        startNextDownloadIfPossible()
    }

    func discardIncompleteDownload(id: UUID? = nil) {
        guard let id = id ?? incompleteDownload?.id,
              let index = incompleteJobs.firstIndex(where: { $0.download.id == id && $0.resolution == nil }) else { return }
        let job = incompleteJobs.remove(at: index)
        DownloadEngine.discard(job.download)
        refreshIncompleteDownload()
        saveQueue()
        if !isDownloading { status = "Ready" }
        startNextDownloadIfPossible()
    }

    func resolveIncompleteDownloadWithoutPrompt() {
        while let incomplete = incompleteDownload {
            if DownloadEngine.hasSaveablePartial(incomplete) {
                savePartialDownload(id: incomplete.id)
            } else {
                discardIncompleteDownload(id: incomplete.id)
            }
        }
    }

    private func apply(_ update: DownloadUpdate, operationID: UUID) {
        guard isDownloading, isCurrent(operationID) else { return }
        status = update.status
        progress = update.progress
    }

    private func chooseCompletedFilename(for request: DownloadRequest, output: URL) throws -> URL {
        guard request.filenameFormat == .askEachTime else { return output }
        let panel = NSSavePanel()
        panel.title = "Name downloaded media"
        panel.prompt = "Save"
        panel.directoryURL = output.deletingLastPathComponent()
        panel.nameFieldStringValue = output.lastPathComponent
        if let type = UTType(filenameExtension: output.pathExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.canCreateDirectories = true
        let validator = OutputNameValidator { [weak self] destination in try self?.validateOutputDestination(destination) }
        panel.delegate = validator
        NSApp.activate(ignoringOtherApps: true)
        guard withExtendedLifetime(validator, { panel.runModal() }) == .OK, let destination = panel.url,
              destination.standardizedFileURL != output.standardizedFileURL else { return output }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: output)
        } else {
            try FileManager.default.moveItem(at: output, to: destination)
        }
        return destination
    }

    func validateOutputDestination(_ destination: URL) throws {
        let path = destination.resolvingSymlinksInPath().standardizedFileURL
        guard !pendingEdits.contains(where: { $0.output.resolvingSymlinksInPath().standardizedFileURL == path }) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
                          userInfo: [NSLocalizedDescriptionKey: "This file is awaiting editing. Choose a different filename."])
        }
    }

    @MainActor private final class OutputNameValidator: NSObject, NSOpenSavePanelDelegate {
        let validate: (URL) throws -> Void
        init(validate: @escaping (URL) throws -> Void) { self.validate = validate }
        func panel(_ sender: Any, validate url: URL) throws { try validate(url) }
    }

    private var playbackBatchActive = false
    private var hasPendingDownloadEdits: Bool { pendingEdits.contains { $0.request != nil } }

    private func completeDownload(request: DownloadRequest, output: URL, operationID: UUID) async throws {
        try Task.checkCancellation()
        guard isCurrent(operationID) else { return }
        let finalOutput = try chooseCompletedFilename(for: request, output: output)
        try Task.checkCancellation()
        guard isCurrent(operationID) else { return }
        if request.editOutput {
            let edit = PendingOutputEdit(request: request, output: finalOutput)
            pendingEdits.append(edit)
            savePendingEdits()
            progress = 1
            status = "Downloaded - Editing"
            finishOperation(operationID)
            openNextPendingEdit()
            return
        }
        recordCompletion(request: request, output: finalOutput, finishingDownload: true)
        progress = 1
        status = "Done!"
        DownloadNotifications.postCompletion(request: request, output: finalOutput)
        finishOperation(operationID)
    }

    private func recordCompletion(request: DownloadRequest, output: URL, finishingDownload: Bool = false) {
        completionSequencePosition += 1
        if defaults.bool(forKey: "revealFinishedVideo") {
            let mode = defaults.string(forKey: "completionPlaybackMode") ?? "each"
            let shouldPlay = mode == "each"
                || (mode == "first" && completionSequencePosition == 1)
                || (mode == "last" && queue.isEmpty && incompleteJobs.isEmpty && !hasPendingDownloadEdits && (finishingDownload || !isDownloading))
            if shouldPlay { NSWorkspace.shared.open(output) }
        }
        completedRequest = request
        completedOutput = output
    }

    func openPendingEdit(_ edit: PendingOutputEdit) {
        guard !isShuttingDown, activeEditID == nil, pendingEdits.contains(where: { $0.id == edit.id }) else { return }
        guard FileManager.default.fileExists(atPath: edit.output.path) else {
            errorMessage = "The file awaiting editing could not be found: \(edit.output.lastPathComponent)"
            return
        }
        activeEditID = edit.id
        editingTask = Task { [weak self, presentEditor] in
            let output = await presentEditor(edit.output, edit.title)
            guard let self, !Task.isCancelled else { return }
            self.activeEditID = nil
            self.editingTask = nil
            self.finishPendingEdit(edit, output: output ?? edit.output)

            self.openNextPendingEdit()
        }
    }

    @discardableResult
    func openLocalMedia(_ source: URL) async throws -> PendingOutputEdit {
        guard source.isFileURL, ["mp4", "m4a"].contains(source.pathExtension.lowercased()) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnsupportedSchemeError,
                          userInfo: [NSLocalizedDescriptionKey: "Choose an MP4 video or M4A audio file."])
        }
        let source = source.resolvingSymlinksInPath().standardizedFileURL
        if let existing = pendingEdits.first(where: { $0.output.resolvingSymlinksInPath().standardizedFileURL == source }) {
            openPendingEdit(existing)
            return existing
        }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.load(.tracks)
        guard duration.isFinite, duration > 0, duration <= FrameTimecode.maximumTime,
              tracks.contains(where: { [.video, .audio].contains($0.mediaType) }) else { throw MediaTrimError.noMedia }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }

        if let existing = pendingEdits.first(where: { $0.output.resolvingSymlinksInPath().standardizedFileURL == source }) {
            return existing
        }
        let edit = PendingOutputEdit(output: source)
        pendingEdits.append(edit)
        savePendingEdits()
        openPendingEdit(edit)
        return edit
    }

    private func openNextPendingEdit() {
        if let next = pendingEdits.first(where: { FileManager.default.fileExists(atPath: $0.output.path) }) {
            openPendingEdit(next)
        }
    }

    func keepUneditedOutput(_ edit: PendingOutputEdit) {
        guard activeEditID != edit.id else { return }
        finishPendingEdit(edit, output: edit.output)
    }

    private func finishPendingEdit(_ edit: PendingOutputEdit, output: URL) {
        guard pendingEdits.contains(where: { $0.id == edit.id }) else { return }
        pendingEdits.removeAll { $0.id == edit.id }
        savePendingEdits()
        if let request = edit.request {
            recordCompletion(request: request, output: output)
            DownloadNotifications.postCompletion(request: request, output: output)
        }
        if !isDownloading && incompleteDownload == nil {
            status = pendingEdits.isEmpty ? (edit.request == nil ? "Ready" : "Done!") : "Awaiting editing"
        }
        startNextDownloadIfPossible()
    }

    private func savePendingEdits() {
        guard let data = try? JSONEncoder().encode(pendingEdits) else { return }
        if let editsRecoveryData {
            defaults.set(editsRecoveryData, forKey: pendingEditsKey + ".recovery-" + UUID().uuidString)
            self.editsRecoveryData = nil
        }
        defaults.set(data, forKey: pendingEditsKey)
    }

    @discardableResult
    func prepareToQuit() -> [Task<Void, Never>] {
        let work = [activeTask, editingTask, scheduleTask].compactMap { $0 }
        isShuttingDown = true
        editingTask?.cancel()
        scheduleTask?.cancel()
        scheduleTask = nil
        return work
    }

    private func retainIncompleteDownload(_ incomplete: IncompleteDownload, resolution: IncompleteResolution? = nil, errorMessage: String? = nil) {
        let item = activeQueuedDownload ?? QueuedDownload(request: incomplete.request)
        incompleteJobs.append(IncompleteJob(item: item, download: incomplete, resolution: resolution, errorMessage: errorMessage))
        activeQueuedDownload = nil
        refreshIncompleteDownload()
    }

    private func resolveIncompleteDownload(_ incomplete: IncompleteDownload, operationID: UUID) {
        if showsInAppFailure() {
            retainIncompleteDownload(incomplete)
        } else if DownloadEngine.hasSaveablePartial(incomplete) {
            retainIncompleteDownload(incomplete, resolution: .save)
        } else {
            DownloadEngine.discard(incomplete)
            status = "Download incomplete"
        }
        finishOperation(operationID)
    }

    private func beginOperation() -> UUID {
        let id = UUID()
        activeOperationID = id
        return id
    }

    private func isCurrent(_ operationID: UUID) -> Bool {
        activeOperationID == operationID
    }

    private func finishOperation(_ operationID: UUID) {
        guard isCurrent(operationID) else { return }
        activeTask = nil
        activeOperationID = nil
        activeIncompleteDownload = nil
        activeQueuedDownload = nil
        saveQueue()
        currentRequest = nil
        isDownloading = false
        startNextDownloadIfPossible()
    }

    private func finishCancelled(_ operationID: UUID) {
        guard isCurrent(operationID) else { return }
        activeTask = nil
        activeOperationID = nil
        activeIncompleteDownload = nil
        activeQueuedDownload = nil
        saveQueue()
        currentRequest = nil
        progress = 0
        status = "Cancelled"
        isDownloading = false
        startNextDownloadIfPossible()
    }

    func startNextDownloadIfPossible() {
        scheduleTask?.cancel()
        scheduleTask = nil
        if !isDownloading && incompleteJobs.isEmpty && queue.isEmpty && !hasPendingDownloadEdits {
            playbackBatchActive = false
        }
        guard !isShuttingDown, !isDownloading else { return }
        let now = currentDate()
        let dueScheduledDownload = scheduledDownloads.first { $0.request.availableAfter <= now }
        if dueScheduledDownload == nil, let index = incompleteJobs.firstIndex(where: { $0.resolution != nil }) {
            let job = incompleteJobs.remove(at: index)
            startIncompleteResolution(job)
            return
        }
        let nextIndex = dueScheduledDownload.flatMap { download in queue.firstIndex { $0.id == download.id } }
            ?? (isQueuePaused || !incompleteJobs.isEmpty ? nil : queue.firstIndex { !$0.request.isScheduled })
        guard let index = nextIndex else {
            guard let nextDate = queue.filter({ $0.request.isScheduled }).map(\.request.availableAfter).min() else { return }
            let delay = max(0.05, min(60, nextDate.timeIntervalSince(currentDate())))
            scheduleTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.scheduleTask = nil
                self.startNextDownloadIfPossible()
            }
            return
        }
        let next = queue.remove(at: index)
        start(next.request, fromQueue: true, item: next)
    }

    private func saveQueue() {
        let recoverable = (activeQueuedDownload.map { [$0] } ?? []) + incompleteJobs.map(\.item) + queue
        guard let data = try? JSONEncoder().encode(recoverable) else { return }
        if let queueRecoveryData {
            defaults.set(queueRecoveryData, forKey: queueDefaultsKey + ".recovery-" + UUID().uuidString)
            self.queueRecoveryData = nil
        }
        defaults.set(data, forKey: queueDefaultsKey)
    }

    private static func loadQueue(in defaults: UserDefaults) -> (items: [QueuedDownload], recovery: Data?) {
        guard let data = defaults.data(forKey: "BBCD4Mac.downloadQueue") else { return ([], nil) }
        guard let decoded = try? JSONDecoder().decode(RecoverableArray<QueuedDownload>.self, from: data) else { return ([], data) }
        var seen = Set<UUID>()
        var repaired = decoded.skippedCount > 0
        let items = decoded.values.map { item in
            if seen.insert(item.id).inserted { return item }
            repaired = true
            return QueuedDownload(request: item.request)
        }
        return (items, repaired ? data : nil)
    }
}

enum DownloadEngine {
    private static let segmentDuration = 3.84
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36"

    private static let maximumMediaTransfers = 50
    private static let mediaSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = maximumMediaTransfers
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static let availabilitySession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = StreamAvailabilityPreferences.maximumConcurrentChecks
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func streamViewerSource(for stream: Stream) async throws -> StreamViewerSource {
        guard let url = URL(string: stream.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw DownloadError.invalidStream
        }
        let path = url.path.lowercased()
        if path.hasSuffix(".mpd") {
            let manifest = try await parseMPD(url)
            let selected = [selectVideo(from: manifest.representations), selectAudio(from: manifest.representations)].compactMap { $0 }
            guard !selected.isEmpty else { throw StreamViewerError.unsupported }
            let hasVideo = selected.contains { $0.type == .video }
            func track(_ representation: MPDRepresentation) -> StreamViewerTrack {
                StreamViewerTrack(kind: representation.type == .video ? .video : .audio,
                    initialization: representation.initialization, media: representation.media,
                    segmentDuration: representation.segmentDuration ?? segmentDuration,
                    referenceDate: hasVideo ? Date(timeIntervalSince1970: representation.presentationTimeOffset ?? 0) : manifest.availabilityStartTime ?? Date(timeIntervalSince1970: 0),
                    referenceNumber: representation.startNumber)
            }
            let thumbnail = manifest.representations.filter { $0.type == .video }.min { $0.bandwidth < $1.bandwidth }
            return StreamViewerSource(tracks: selected.map(track), thumbnailTrack: thumbnail.map(track))
        }
        if path.hasSuffix(".fmp4.m3u8") {
            let template = try await parseFMP4Playlist(url)
            return StreamViewerSource(tracks: [StreamViewerTrack(kind: .combined,
                initialization: template.initialization, media: template.media, segmentDuration: template.clock.segmentDuration,
                referenceDate: template.clock.referenceStart, referenceNumber: template.clock.referenceSegment)])
        }
        if path.hasSuffix(".m3u8") {
            let playlist = try await parseHLSPlaylist(url)
            return StreamViewerSource(tracks: [StreamViewerTrack(kind: .combined, initialization: nil,
                media: playlist.media, segmentDuration: playlist.segmentDuration,
                referenceDate: playlist.referenceStart, referenceNumber: playlist.referenceSegment)], unavailable: playlist.unavailable)
        }
        throw DownloadError.invalidStream
    }

    static func streamIsAvailable(_ urlString: String) async throws -> Bool {
        guard let url = URL(string: urlString),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        if url.path.lowercased().hasSuffix(".m3u8") {
            return try await checkHLSAvailability(url, depth: 0)
        }
        guard url.path.lowercased().hasSuffix(".mpd") else { return false }
        let (data, finalURL) = try await availabilityManifest(url)
        let parser = MPDParser(baseURL: finalURL.deletingLastPathComponent())
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse() else { return false }
        let video = parser.representations.filter { $0.type == .video }.min { $0.bandwidth < $1.bandwidth }
        let audio = parser.representations.filter { $0.type == .audio }.min { $0.bandwidth < $1.bandwidth }
        let required = [video, audio].compactMap { $0 }
        guard !required.isEmpty else { return false }

        for age in [15.0, 30.0, 60.0] {
            try Task.checkCancellation()
            let time = Date().addingTimeInterval(-age)
            var available = true
            for representation in required {
                let number: Int
                if let start = parser.availabilityStartTime,
                   let duration = representation.segmentDuration, duration > 0 {
                    guard time >= start else { return false }
                    let offset = floor(time.timeIntervalSince(start) / duration)
                    guard offset.isFinite, offset >= 0, representation.startNumber >= 0,
                          offset < Double(Int.max - representation.startNumber) else { return false }
                    number = representation.startNumber + Int(offset)
                } else {
                    number = segmentStarting(atOrBefore: time)
                }
                if try await availabilityMedia(segmentURL(representation.media, number: number)) == false {
                    available = false
                    break
                }
            }
            if available { return true }
        }
        return false
    }

    private static func availabilityRequest(_ url: URL) throws -> URLRequest {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw DownloadError.invalidStream
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bbc.co.uk/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.bbc.co.uk", forHTTPHeaderField: "Origin")
        request.networkServiceType = .background
        return request
    }

    private static func availabilityManifest(_ url: URL) async throws -> (Data, URL) {
        let (bytes, response) = try await availabilitySession.bytes(for: availabilityRequest(url))
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw DownloadError.invalidStream }
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.httpStatus(http.statusCode, url) }
        let maximumSize = 1_048_576
        guard response.expectedContentLength <= maximumSize else { throw DownloadError.invalidStream }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumSize else { throw DownloadError.invalidStream }
            data.append(byte)
        }
        return (data, response.url ?? url)
    }

    private static func availabilityMedia(_ url: URL) async throws -> Bool {
        var request = try availabilityRequest(url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await availabilitySession.bytes(for: request)
        defer { bytes.task.cancel() }
        let mimeType = response.mimeType?.lowercased() ?? ""
        guard let http = response as? HTTPURLResponse else { throw DownloadError.invalidStream }
        if [404, 410].contains(http.statusCode) { return false }
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.httpStatus(http.statusCode, url) }
        guard !mimeType.hasPrefix("text/"), !mimeType.contains("json"), !mimeType.contains("xml") else { return false }
        var iterator = bytes.makeAsyncIterator()
        guard let firstByte = try await iterator.next() else { return false }
        return firstByte != 0x3c && firstByte != 0x7b
    }

    private static func checkHLSAvailability(_ url: URL, depth: Int) async throws -> Bool {
        guard depth < 4 else { return false }
        let (data, finalURL) = try await availabilityManifest(url)
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.first == "#EXTM3U", !lines.contains("#EXT-X-ENDLIST") else { return false }
        let base = finalURL.deletingLastPathComponent()
        if let variant = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            guard let path = lines.dropFirst(variant + 1).first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let child = URL(string: path, relativeTo: base)?.absoluteURL,
                  try await checkHLSAvailability(child, depth: depth + 1) else { return false }
            if let group = capture(#"AUDIO=["']([^"']+)["']"#, in: lines[variant]) {
                let audioLines = lines.filter {
                    $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO")
                        && capture(#"GROUP-ID=["']([^"']+)["']"#, in: $0) == group
                }
                let audio = audioLines.first(where: { $0.contains("DEFAULT=YES") }) ?? audioLines.first
                if let audio, let path = capture(#"URI=["']([^"']+)["']"#, in: audio),
                   let child = URL(string: path, relativeTo: base)?.absoluteURL {
                    return try await checkHLSAvailability(child, depth: depth + 1)
                }
            }
            return true
        }
        var latest: URL?
        var latestStart: Date?
        var runningStart: Date?
        var duration = segmentDuration
        let dateFormatter = ISO8601DateFormatter()
        let fractionalDateFormatter = ISO8601DateFormatter()
        fractionalDateFormatter.formatOptions.insert(.withFractionalSeconds)
        for line in lines {
            if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                let value = String(line.dropFirst("#EXT-X-PROGRAM-DATE-TIME:".count))
                runningStart = dateFormatter.date(from: value) ?? fractionalDateFormatter.date(from: value)
            } else if line.hasPrefix("#EXTINF:") {
                duration = Double(line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? "") ?? segmentDuration
            } else if !line.isEmpty, !line.hasPrefix("#") {
                latest = URL(string: line, relativeTo: base)?.absoluteURL
                latestStart = runningStart
                runningStart = runningStart?.addingTimeInterval(duration)
            }
        }
        guard let latest else { return false }
        if let latestStart {
            let age = Date().timeIntervalSince(latestStart.addingTimeInterval(duration))
            guard age < max(120, duration * 3), age > -60 else { return false }
        }
        return try await availabilityMedia(latest)
    }

    static func run(
        _ request: DownloadRequest,
        update: @escaping @Sendable (DownloadUpdate) async -> Void
    ) async throws -> URL {
        guard (1...DownloadLimits.maximumDuration).contains(request.duration) else { throw DownloadError.invalidDuration }
        guard let sourceURL = URL(string: request.stream.url),
              ["http", "https"].contains(sourceURL.scheme?.lowercased() ?? "") else {
            throw DownloadError.invalidStream
        }
        let urlText = sourceURL.path.lowercased()
        guard urlText.hasSuffix(".mpd") || urlText.hasSuffix(".m3u8") else {
            throw DownloadError.invalidStream
        }
        guard request.start <= Date() else { throw DownloadError.futureTime }
        let now = Date()
        guard request.start > DownloadLimits.earliestStart(for: request.stream.category, now: now) else {
            throw request.stream.category == .radio ? DownloadError.radioDateTooOld : DownloadError.dateTooOld
        }
        guard request.end <= now else { throw DownloadError.futureTime }

        var clock = StreamSegmentClock(referenceStart: Date(timeIntervalSince1970: 0), referenceSegment: 1, segmentDuration: segmentDuration)
        var segments = try clock.segments(for: request)
        let startSegment = segments[0]
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("bbcd4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        var preserveWorkspace = false
        defer {
            if !preserveWorkspace {
                try? FileManager.default.removeItem(at: workspace)
            }
        }

        try FileManager.default.createDirectory(at: request.outputFolder, withIntermediateDirectories: true)
        var output = outputURL(for: request, firstSegment: startSegment, fileExtension: "mp4")
        var mediaStart = request.start
        var rangeWasEncoded = false

        if urlText.hasSuffix(".mpd") {
            await update(.init(status: "Checking stream…", progress: 0))
            let manifest = try await parseMPD(sourceURL)
            let video = selectVideo(from: manifest.representations)
            let audio = selectAudio(from: manifest.representations)

            if let video, let audio {
                clock = StreamSegmentClock(referenceStart: Date(timeIntervalSince1970: video.presentationTimeOffset ?? 0), referenceSegment: video.startNumber,
                    segmentDuration: video.segmentDuration ?? segmentDuration)
                segments = try clock.segments(for: request)
                output = outputURL(for: request, firstSegment: segments[0], fileExtension: "mp4")
                try clock.save(in: workspace)
                await update(.init(status: "Preparing download…", progress: 0))
                try await fetch(video.initialization, to: workspace.appendingPathComponent("video.init"), request: request)
                try await fetch(audio.initialization, to: workspace.appendingPathComponent("audio.init"), request: request)
                guard let availableSegments = try await findFirstAvailableMPDSegments(
                    segments,
                    video: video,
                    audio: audio,
                    workspace: workspace,
                    request: request
                ) else {
                    preserveWorkspace = true
                    throw DownloadError.incomplete(IncompleteDownload(
                        request: request,
                        workspace: workspace,
                        kind: .mpd,
                        segments: segments,
                        failedSegments: segments,
                        output: output
                    ))
                }
                let failures = try await fetchMPDMediaFiles(
                    availableSegments,
                    video: video,
                    audio: audio,
                    workspace: workspace,
                    maximumConcurrent: request.maximumConcurrentSegments,
                    request: request,
                    update: update
                )
                guard failures.isEmpty else {
                    preserveWorkspace = true
                    throw DownloadError.incomplete(IncompleteDownload(
                        request: request,
                        workspace: workspace,
                        kind: .mpd,
                        segments: availableSegments,
                        failedSegments: incompleteTail(in: availableSegments, after: failures),
                        output: output,
                        firstAvailableSegment: availableSegments.first
                    ))
                }

                await update(.init(status: "Combining video and audio…", progress: 1))
                try concatenate([workspace.appendingPathComponent("video.init")] + availableSegments.map {
                    workspace.appendingPathComponent("v_\($0).m4s")
                }, to: workspace.appendingPathComponent("video.mp4"))
                await update(.init(status: "Combining video and audio…", progress: 1))
                try concatenate([workspace.appendingPathComponent("audio.init")] + availableSegments.map {
                    workspace.appendingPathComponent("a_\($0).m4s")
                }, to: workspace.appendingPathComponent("audio.mp4"))
                mediaStart = await mediaStartDate(source: workspace.appendingPathComponent("video.mp4"),
                    fallback: clock.date(for: availableSegments[0]), requested: request.start)
                let mergeArguments = [
                    "-y", "-i", workspace.appendingPathComponent("video.mp4").path,
                    "-i", workspace.appendingPathComponent("audio.mp4").path
                ]
                    + ["-c", "copy"] + [output.path]
                await update(.init(status: "Merging…", progress: 1))
                try await mergeRequestedClip(mergeArguments, request: request, mediaStart: mediaStart, output: output, update: update)
                rangeWasEncoded = request.shouldEncodeDownload
            } else if let audio {
                guard let segmentDuration = audio.segmentDuration,
                      let availabilityStartTime = manifest.availabilityStartTime else {
                    throw DownloadError.processFailed("This audio MPD does not provide the timing needed to download a selected range.")
                }

                let audioSegments = Array(try segmentRange(start: request.start, duration: request.duration,
                    referenceStart: availabilityStartTime, referenceSegment: audio.startNumber, segmentDuration: segmentDuration))
                clock = StreamSegmentClock(referenceStart: availabilityStartTime, referenceSegment: audio.startNumber, segmentDuration: segmentDuration)
                try clock.save(in: workspace)
                let startSegment = audioSegments[0]
                output = outputURL(for: request, firstSegment: startSegment, fileExtension: "m4a")

                await update(.init(status: "Preparing download…", progress: 0))
                try await fetch(audio.initialization, to: workspace.appendingPathComponent("audio.init"), request: request)
                let failures = try await fetchSegments(
                    audioSegments,
                    maximumConcurrent: request.maximumConcurrentSegments,
                    update: update
                ) { segment in
                    try await fetch(
                        segmentURL(audio.media, number: segment),
                        to: workspace.appendingPathComponent("a_\(segment).m4s"),
                        request: request
                    )
                }
                guard failures.isEmpty else {
                    throw DownloadError.failedSegments(failures)
                }

                await update(.init(status: "Merging…", progress: 1))
                try concatenate([workspace.appendingPathComponent("audio.init")] + audioSegments.map {
                    workspace.appendingPathComponent("a_\($0).m4s")
                }, to: workspace.appendingPathComponent("audio.mp4"))
                mediaStart = await mediaStartDate(source: workspace.appendingPathComponent("audio.mp4"),
                    fallback: clock.date(for: audioSegments[0]), requested: request.start)
                await update(.init(status: "Saving audio…", progress: 1))
                try await runFFmpeg([
                    "-y",
                    "-i", workspace.appendingPathComponent("audio.mp4").path,
                ]
                    + ["-map", "0:a:0", "-vn", "-c:a", "copy", output.path])
            } else {
                throw DownloadError.processFailed("No usable media representations were found.")
            }
        } else if urlText.contains(".fmp4.m3u8") {
            await update(.init(status: "Checking stream…", progress: 0))
            let playlist = try await parseFMP4Playlist(sourceURL)
            clock = playlist.clock
            segments = try clock.segments(for: request)
            output = outputURL(for: request, firstSegment: segments[0], fileExtension: "mp4")
            try clock.save(in: workspace)
            try await fetch(playlist.initialization, to: workspace.appendingPathComponent("fmp4.init"), request: request)
            let failures = try await fetchSegments(segments, maximumConcurrent: request.maximumConcurrentSegments, update: update) { segment in
                try await fetch(segmentURL(playlist.media, number: segment), to: workspace.appendingPathComponent("f_\(segment).m4s"), request: request)
            }
            guard failures.isEmpty else {
                preserveWorkspace = true
                throw DownloadError.incomplete(IncompleteDownload(
                    request: request,
                    workspace: workspace,
                    kind: .fmp4,
                    segments: segments,
                    failedSegments: incompleteTail(in: segments, after: failures),
                    output: output
                ))
            }
            await update(.init(status: "Combining video and audio…", progress: 1))
            try concatenate([workspace.appendingPathComponent("fmp4.init")] + segments.map {
                workspace.appendingPathComponent("f_\($0).m4s")
            }, to: workspace.appendingPathComponent("fmp4.mp4"))
            mediaStart = await mediaStartDate(source: workspace.appendingPathComponent("fmp4.mp4"),
                fallback: clock.date(for: segments[0]), requested: request.start)
            let mergeArguments = [
                "-y", "-i", workspace.appendingPathComponent("fmp4.mp4").path
            ]
                + ["-c", "copy"] + [output.path]
            await update(.init(status: "Merging…", progress: 1))
            try await mergeRequestedClip(mergeArguments, request: request, mediaStart: mediaStart, output: output, update: update)
            rangeWasEncoded = request.shouldEncodeDownload
        } else {
            await update(.init(status: "Checking stream…", progress: 0))
            let playlist = try await parseHLSPlaylist(sourceURL)
            let hlsSegments = Array(try segmentRange(start: request.start, duration: request.duration,
                referenceStart: playlist.referenceStart, referenceSegment: playlist.referenceSegment, segmentDuration: playlist.segmentDuration))
            clock = StreamSegmentClock(referenceStart: playlist.referenceStart, referenceSegment: playlist.referenceSegment, segmentDuration: playlist.segmentDuration)
            try clock.save(in: workspace)
            let startHLSegment = hlsSegments[0]
            mediaStart = clock.date(for: startHLSegment)
            output = outputURL(
                for: request,
                firstSegment: startHLSegment,
                fileExtension: request.stream.category == .radio ? "m4a" : "mp4"
            )
            let failures = try await fetchSegments(hlsSegments, maximumConcurrent: request.maximumConcurrentSegments, update: update) { segment in
                try await fetch(segmentURL(playlist.media, number: segment), to: workspace.appendingPathComponent("\(segment).ts"), request: request)
            }
            guard failures.isEmpty else {
                preserveWorkspace = true
                throw DownloadError.incomplete(IncompleteDownload(
                    request: request,
                    workspace: workspace,
                    kind: .transportStream,
                    segments: hlsSegments,
                    failedSegments: incompleteTail(in: hlsSegments, after: failures),
                    output: output
                ))
            }
            let listing = hlsSegments.map { "file '\(workspace.appendingPathComponent("\($0).ts").path)'" }
                .joined(separator: "\n")
            try listing.write(to: workspace.appendingPathComponent("list.txt"), atomically: true, encoding: .utf8)
            if request.stream.category == .radio {
                await update(.init(status: "Saving audio…", progress: 1))
                try await runFFmpeg([
                    "-y", "-f", "concat", "-safe", "0",
                    "-i", workspace.appendingPathComponent("list.txt").path,
                ]
                    + ["-map", "0:a:0", "-vn", "-c:a", "copy", "-bsf:a", "aac_adtstoasc", output.path])
            } else {
                let mergeArguments = [
                    "-y", "-f", "concat", "-safe", "0", "-i", workspace.appendingPathComponent("list.txt").path
                ]
                    + ["-c", "copy"] + [output.path]
                await update(.init(status: "Merging…", progress: 1))
                try await mergeRequestedClip(mergeArguments, request: request, mediaStart: mediaStart, output: output, update: update)
                rangeWasEncoded = request.shouldEncodeDownload
            }
        }

        if !rangeWasEncoded {
            try await finishRequestedRange(source: output, request: request, mediaStart: mediaStart, update: update)
        }
        return output
    }

    static func savePartial(
        _ incomplete: IncompleteDownload,
        update: @escaping @Sendable (DownloadUpdate) async -> Void
    ) async throws -> URL {
        let available = availableSegments(in: incomplete)
        guard !available.isEmpty else {
            throw DownloadError.processFailed("There are no downloaded segments available to save.")
        }
        await update(.init(status: "Saving download…", progress: 1))
        try await finish(
            kind: incomplete.kind,
            workspace: incomplete.workspace,
            segments: Array(available),
            request: incomplete.request,
            output: incomplete.output,
            update: update
        )
        discard(incomplete)
        return incomplete.output
    }

    static func retry(
        _ incomplete: IncompleteDownload,
        update: @escaping @Sendable (DownloadUpdate) async -> Void
    ) async throws -> URL {
        guard let sourceURL = URL(string: incomplete.request.stream.url),
              ["http", "https"].contains(sourceURL.scheme?.lowercased() ?? "") else { throw DownloadError.invalidStream }
        guard let firstFailedSegment = incomplete.failedSegments.min() else {
            throw DownloadError.processFailed("There are no failed segments to retry.")
        }
        let retrySegments = incomplete.segments.filter { $0 >= firstFailedSegment }
        var segmentsToFinish = incomplete.segments

        switch incomplete.kind {
        case .mpd:
            let manifest = try await parseMPD(sourceURL)
            guard let video = selectVideo(from: manifest.representations), let audio = selectAudio(from: manifest.representations) else {
                throw DownloadError.processFailed("No usable video and audio representations were found.")
            }
            if !FileManager.default.fileExists(atPath: incomplete.workspace.appendingPathComponent("video.init").path) {
                try await fetch(video.initialization, to: incomplete.workspace.appendingPathComponent("video.init"), request: incomplete.request)
            }
            if !FileManager.default.fileExists(atPath: incomplete.workspace.appendingPathComponent("audio.init").path) {
                try await fetch(audio.initialization, to: incomplete.workspace.appendingPathComponent("audio.init"), request: incomplete.request)
            }
            let mpdRetrySegments: [Int]
            let firstAvailableSegment: Int?
            if incomplete.firstAvailableSegment == nil {
                guard let availableSegments = try await findFirstAvailableMPDSegments(
                    incomplete.segments,
                    video: video,
                    audio: audio,
                    workspace: incomplete.workspace,
                    request: incomplete.request
                ) else {
                    throw DownloadError.incomplete(incomplete)
                }
                mpdRetrySegments = availableSegments
                firstAvailableSegment = availableSegments.first
                segmentsToFinish = availableSegments
            } else {
                mpdRetrySegments = retrySegments
                firstAvailableSegment = incomplete.firstAvailableSegment
            }
            let failures = try await fetchMPDMediaFiles(
                mpdRetrySegments,
                video: video,
                audio: audio,
                workspace: incomplete.workspace,
                maximumConcurrent: incomplete.request.maximumConcurrentSegments,
                request: incomplete.request,
                update: update,
                statusPrefix: "Retrying"
            )
            guard failures.isEmpty else {
                throw DownloadError.incomplete(IncompleteDownload(
                    request: incomplete.request,
                    workspace: incomplete.workspace,
                    kind: .mpd,
                    segments: segmentsToFinish,
                    failedSegments: incompleteTail(in: segmentsToFinish, after: failures),
                    output: incomplete.output,
                    firstAvailableSegment: firstAvailableSegment
                ))
            }
        case .fmp4:
            let playlist = try await parseFMP4Playlist(sourceURL)
            if !FileManager.default.fileExists(atPath: incomplete.workspace.appendingPathComponent("fmp4.init").path) {
                try await fetch(playlist.initialization, to: incomplete.workspace.appendingPathComponent("fmp4.init"), request: incomplete.request)
            }
            let failures = try await fetchSegments(
                retrySegments,
                maximumConcurrent: incomplete.request.maximumConcurrentSegments,
                update: update,
                statusPrefix: "Retrying"
            ) { segment in
                try await fetchFileIfNeeded(
                    segmentURL(playlist.media, number: segment),
                    to: incomplete.workspace.appendingPathComponent("f_\(segment).m4s"),
                    request: incomplete.request,
                    onRetry: nil
                )
            }
            if let firstFailure = failures.min() {
                throw retryFailure(for: incomplete, segment: firstFailure)
            }
        case .transportStream:
            let playlist = try await parseHLSPlaylist(sourceURL)
            let failures = try await fetchSegments(
                retrySegments,
                maximumConcurrent: incomplete.request.maximumConcurrentSegments,
                update: update,
                statusPrefix: "Retrying"
            ) { segment in
                try await fetchFileIfNeeded(
                    segmentURL(playlist.media, number: segment),
                    to: incomplete.workspace.appendingPathComponent("\(segment).ts"),
                    request: incomplete.request,
                    onRetry: nil
                )
            }
            if let firstFailure = failures.min() {
                throw retryFailure(for: incomplete, segment: firstFailure)
            }
        }

        await update(.init(status: incomplete.request.shouldEncodeDownload ? "Encoding…" : "Merging…", progress: 1))
        try await finish(
            kind: incomplete.kind,
            workspace: incomplete.workspace,
            segments: segmentsToFinish,
            request: incomplete.request,
            output: incomplete.output,
            update: update
        )
        discard(incomplete)
        return incomplete.output
    }

    static func discard(_ incomplete: IncompleteDownload) {
        try? FileManager.default.removeItem(at: incomplete.workspace)
    }

    static func hasSaveablePartial(_ incomplete: IncompleteDownload) -> Bool {
        !availableSegments(in: incomplete).isEmpty
    }

    private static func retryFailure(for incomplete: IncompleteDownload, segment: Int) -> DownloadError {
        .incomplete(IncompleteDownload(
            request: incomplete.request,
            workspace: incomplete.workspace,
            kind: incomplete.kind,
            segments: incomplete.segments,
            failedSegments: incomplete.segments.filter { $0 >= segment },
            output: incomplete.output
        ))
    }

    private static func incompleteTail(in segments: [Int], after failures: [Int]) -> [Int] {
        guard let firstFailure = failures.min() else { return [] }
        return segments.filter { $0 >= firstFailure }
    }

    private static func availableSegments(in incomplete: IncompleteDownload) -> [Int] {
        guard let firstFailedSegment = incomplete.failedSegments.min() else { return [] }
        return Array(
            incomplete.segments
                .filter { $0 < firstFailedSegment }
                .prefix { segmentIsComplete($0, in: incomplete) }
        )
    }

    private static func segmentIsComplete(_ segment: Int, in incomplete: IncompleteDownload) -> Bool {
        let workspace = incomplete.workspace
        return switch incomplete.kind {
        case .mpd:
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent("v_\(segment).m4s").path)
                && FileManager.default.fileExists(atPath: workspace.appendingPathComponent("a_\(segment).m4s").path)
        case .fmp4:
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent("f_\(segment).m4s").path)
        case .transportStream:
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent("\(segment).ts").path)
        }
    }

    private static func finish(
        kind: PartialDownloadKind,
        workspace: URL,
        segments: [Int],
        request: DownloadRequest,
        output: URL,
        update: @escaping @Sendable (DownloadUpdate) async -> Void
    ) async throws {
        let arguments: [String]
        let source: URL
        switch kind {
        case .mpd:
            try concatenate([workspace.appendingPathComponent("video.init")] + segments.map {
                workspace.appendingPathComponent("v_\($0).m4s")
            }, to: workspace.appendingPathComponent("video.mp4"))
            try concatenate([workspace.appendingPathComponent("audio.init")] + segments.map {
                workspace.appendingPathComponent("a_\($0).m4s")
            }, to: workspace.appendingPathComponent("audio.mp4"))
            source = workspace.appendingPathComponent("video.mp4")
            arguments = ["-y", "-i", source.path, "-i", workspace.appendingPathComponent("audio.mp4").path, "-c", "copy", output.path]
        case .fmp4:
            try concatenate([workspace.appendingPathComponent("fmp4.init")] + segments.map {
                workspace.appendingPathComponent("f_\($0).m4s")
            }, to: workspace.appendingPathComponent("fmp4.mp4"))
            source = workspace.appendingPathComponent("fmp4.mp4")
            arguments = ["-y", "-i", source.path, "-c", "copy", output.path]
        case .transportStream:
            let listing = segments.map { "file '\(workspace.appendingPathComponent("\($0).ts").path)'" }.joined(separator: "\n")
            let list = workspace.appendingPathComponent("list.txt")
            try listing.write(to: list, atomically: true, encoding: .utf8)
            source = workspace.appendingPathComponent("\(segments[0]).ts")
            let inputs = ["-y", "-f", "concat", "-safe", "0", "-i", list.path]
            arguments = inputs + (request.stream.category == .radio
                ? ["-map", "0:a:0", "-vn", "-c:a", "copy", "-bsf:a", "aac_adtstoasc"] : ["-c", "copy"]) + [output.path]
        }
        let clock = StreamSegmentClock.load(in: workspace)
        let fallback = clock?.date(for: segments[0]) ?? request.start
        let start = await mediaStartDate(source: source, fallback: fallback, requested: request.start)
        try await mergeRequestedClip(arguments, request: request, mediaStart: start, output: output, update: update)
        if !request.shouldEncodeDownload {
            try await finishRequestedRange(source: output, request: request, mediaStart: start, update: update)
        }
    }

    static func fetchSegments(
        _ segments: [Int],
        maximumConcurrent: Int,
        update: @escaping @Sendable (DownloadUpdate) async -> Void,
        statusPrefix: String = "Downloading",
        action: @escaping @Sendable (Int) async throws -> Void
    ) async throws -> [Int] {
        try Task.checkCancellation()
        var failures: [Int] = []
        var completed = 0
        var nextSegmentIndex = 0
        let simultaneousDownloads = min(max(1, maximumConcurrent), maximumMediaTransfers, segments.count)

        await withTaskGroup(of: (Int, Bool).self) { group in
            func enqueueNextSegment() {
                guard nextSegmentIndex < segments.count else { return }
                let segment = segments[nextSegmentIndex]
                nextSegmentIndex += 1
                group.addTask {
                    do {
                        try await action(segment)
                        return (segment, true)
                    } catch {
                        return (segment, false)
                    }
                }
            }

            for _ in 0..<simultaneousDownloads {
                enqueueNextSegment()
            }

            while let (segment, succeeded) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                completed += 1
                if !succeeded { failures.append(segment) }
                await update(.init(
                    status: "\(statusPrefix) segments \(completed) of \(segments.count)…",
                    progress: Double(completed) / Double(segments.count)
                ))
                enqueueNextSegment()
            }
        }
        try Task.checkCancellation()
        return failures.sorted()
    }

    private static func findFirstAvailableMPDSegments(
        _ segments: [Int],
        video: MPDRepresentation,
        audio: MPDRepresentation,
        workspace: URL,
        request: DownloadRequest
    ) async throws -> [Int]? {
        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            let videoOutput = workspace.appendingPathComponent("v_\(segment).m4s")
            let audioOutput = workspace.appendingPathComponent("a_\(segment).m4s")
            do {
                try await fetch(
                    segmentURL(video.media, number: segment),
                    to: videoOutput,
                    request: request,
                    retryMissingSegments: false
                )
                try await fetch(
                    segmentURL(audio.media, number: segment),
                    to: audioOutput,
                    request: request,
                    retryMissingSegments: false
                )
                return Array(segments[index...])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: videoOutput)
                try? FileManager.default.removeItem(at: audioOutput)
                guard isMissingSegment(error) else { throw error }
            }
        }
        return nil
    }

    private static func fetchMPDMediaFiles(
        _ segments: [Int],
        video: MPDRepresentation,
        audio: MPDRepresentation,
        workspace: URL,
        maximumConcurrent: Int,
        request: DownloadRequest,
        update: @escaping @Sendable (DownloadUpdate) async -> Void,
        statusPrefix: String = "Downloading"
    ) async throws -> [Int] {
        guard !segments.isEmpty else { return [] }
        let files = try segments.flatMap { segment in
            [
                MPDMediaFile(
                    segment: segment,
                    source: try segmentURL(video.media, number: segment),
                    output: workspace.appendingPathComponent("v_\(segment).m4s")
                ),
                MPDMediaFile(
                    segment: segment,
                    source: try segmentURL(audio.media, number: segment),
                    output: workspace.appendingPathComponent("a_\(segment).m4s")
                )
            ]
        }
        let segmentPositions = Dictionary(uniqueKeysWithValues: segments.enumerated().map { ($0.element, $0.offset + 1) })
        var successfulParts = Dictionary(uniqueKeysWithValues: segments.map { ($0, 0) })
        var failedSegments = Set<Int>()
        var nextFileIndex = 0
        var stopQueueing = false
        var completedCount = 0
        let transferLimit = min(max(1, maximumConcurrent), maximumMediaTransfers, files.count)

        func completedPrefix() -> Int {
            while completedCount < segments.count {
                let segment = segments[completedCount]
                guard failedSegments.contains(segment) == false, successfulParts[segment] == 2 else { break }
                completedCount += 1
            }
            return completedCount
        }

        await withTaskGroup(of: (MPDMediaFile, Bool).self) { group in
            func enqueueNextFile() {
                guard stopQueueing == false, nextFileIndex < files.count else { return }
                let file = files[nextFileIndex]
                nextFileIndex += 1
                let position = segmentPositions[file.segment] ?? 1
                group.addTask {
                    let retryUpdate: @Sendable (Int) async -> Void = { nextAttempt in
                        await update(.init(
                            status: "Retrying segment \(position) of \(segments.count) (attempt \(nextAttempt)/\(request.retryAttempts))…",
                            progress: Double(position - 1) / Double(segments.count)
                        ))
                    }
                    do {
                        try await fetchFileIfNeeded(file.source, to: file.output, request: request, onRetry: retryUpdate)
                        return (file, true)
                    } catch {
                        return (file, false)
                    }
                }
            }

            for _ in 0..<transferLimit {
                enqueueNextFile()
            }

            while let (file, succeeded) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                if succeeded {
                    successfulParts[file.segment, default: 0] += 1
                } else {
                    failedSegments.insert(file.segment)
                    stopQueueing = true
                }
                let completed = completedPrefix()
                await update(.init(
                    status: "\(statusPrefix) segments \(min(completed + 1, segments.count)) of \(segments.count)…",
                    progress: Double(completed) / Double(segments.count)
                ))
                enqueueNextFile()
            }
        }
        try Task.checkCancellation()
        return failedSegments.sorted()
    }

    private static func fetchFileIfNeeded(
        _ url: URL,
        to output: URL,
        request: DownloadRequest,
        onRetry: (@Sendable (Int) async -> Void)?
    ) async throws {
        if FileManager.default.fileExists(atPath: output.path) { return }
        try await fetch(url, to: output, request: request, onRetry: onRetry)
    }

    private static func fetch(
        _ url: URL,
        to output: URL,
        request downloadRequest: DownloadRequest,
        onRetry: (@Sendable (Int) async -> Void)? = nil,
        retryMissingSegments: Bool = true
    ) async throws {
        var lastError: Error?
        for attempt in 1...downloadRequest.retryAttempts {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("https://www.bbc.co.uk/", forHTTPHeaderField: "Referer")
                request.setValue("https://www.bbc.co.uk", forHTTPHeaderField: "Origin")
                request.setValue("application/dash+xml, application/octet-stream;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
                let (data, response) = try await mediaSession.data(for: request)
                try Task.checkCancellation()
                if let response = response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
                    throw DownloadError.httpStatus(response.statusCode, url)
                }
                let part = output.appendingPathExtension("part")
                try? FileManager.default.removeItem(at: part)
                try data.write(to: part, options: .atomic)
                try? FileManager.default.removeItem(at: output)
                try FileManager.default.moveItem(at: part, to: output)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if !retryMissingSegments && isMissingSegment(error) {
                    throw error
                }
                if attempt < downloadRequest.retryAttempts {
                    await onRetry?(attempt + 1)
                    try await Task.sleep(for: .seconds(downloadRequest.retryDelay))
                }
            }
        }
        throw lastError ?? DownloadError.processFailed("Could not download \(url.absoluteString)")
    }

    private static func isMissingSegment(_ error: Error) -> Bool {
        guard let downloadError = error as? DownloadError else { return false }
        if case .httpStatus(404, _) = downloadError { return true }
        return false
    }

    private static func concatenate(_ files: [URL], to output: URL) throws {
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let destination = try FileHandle(forWritingTo: output)
        defer { try? destination.close() }
        for file in files {
            try Task.checkCancellation()
            try destination.write(contentsOf: Data(contentsOf: file))
        }
    }

    static func mediaStartDate(source: URL, fallback: Date, requested: Date) async -> Date {
        if let seconds = FragmentMediaTiming.firstPresentationTime(in: source),
           seconds.isFinite, abs(seconds - requested.timeIntervalSince1970) < 86_400 {
            return Date(timeIntervalSince1970: seconds)
        }
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            let videos = try await asset.loadTracks(withMediaType: .video)
            let track: AVAssetTrack?
            if let video = videos.first { track = video }
            else { track = try await asset.loadTracks(withMediaType: .audio).first }
            if let track {
                let seconds = try await track.load(.timeRange).start.seconds
                if seconds.isFinite, abs(seconds - requested.timeIntervalSince1970) < 86_400 {
                    return Date(timeIntervalSince1970: seconds)
                }
            }
        } catch {}
        return fallback
    }

    static func mergeRequestedClip(_ arguments: [String], request: DownloadRequest, mediaStart: Date, output: URL,
                                   update: @escaping @Sendable (DownloadUpdate) async -> Void) async throws {
        guard request.shouldEncodeDownload else { try await runFFmpeg(arguments); return }
        let start = max(0, request.start.timeIntervalSince(mediaStart))
        let duration = request.end.timeIntervalSince(max(mediaStart, request.start))
        guard duration > 0, arguments.suffix(3) == ["-c", "copy", output.path] else { throw DownloadError.invalidStream }
        let timestamp: (Double) -> String = { String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), $0) }
        let encoding = request.encodingConfiguration ?? .defaults
        let encoded = Array(arguments.dropLast(3)) + ["-ss", timestamp(start)]
            + encoding.videoArguments() + ["-fps_mode", "passthrough", "-movflags", "+faststart", output.path]
        try await MediaProcess.runFFmpegWithProgress(arguments: encoded, duration: duration) { progress in
            await update(.init(status: "Encoding…", progress: progress))
        }
    }

    static func finishRequestedRange(source: URL, request: DownloadRequest, mediaStart: Date,
                                     update: @escaping @Sendable (DownloadUpdate) async -> Void) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration).seconds
        let start = max(0, request.start.timeIntervalSince(mediaStart))
        guard duration.isFinite, duration > start, request.end > mediaStart else {
            throw DownloadError.processFailed("The downloaded footage does not overlap the requested period.")
        }
        let encoding = request.shouldEncodeDownload ? request.encodingConfiguration ?? .defaults : nil
        if encoding != nil || start > 0.000_001 {
            await update(.init(status: encoding == nil ? "Trimming to requested time…" : "Encoding…", progress: encoding == nil ? 1 : 0))
            _ = try await MediaTrimmer.export(source: source, selection: .init(start: start, end: duration), encoding: encoding) { progress in
                await update(.init(status: "Encoding…", progress: progress))
            }
        }
    }

    private static func segmentStarting(atOrBefore date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / segmentDuration))
    }

    private static func runFFmpeg(_ arguments: [String]) async throws {
        try await MediaProcess.run(executable: MediaProcess.ffmpegExecutable(), arguments: ["-nostdin"] + arguments)
    }

    private static func outputURL(
        for request: DownloadRequest,
        firstSegment: Int,
        fileExtension: String
    ) -> URL {
        let streamName = safeFilename(request.stream.name)
        let now = Date()
        let startDate = filenameDate(request.start)
        let startTime = filenameTime(request.start)
        let currentDate = filenameDate(now)
        let currentTime = filenameTime(now)
        let random = randomFilenameString()

        let baseName: String
        switch request.filenameFormat {
        case .firstSegment, .askEachTime:
            baseName = "\(streamName)_\(firstSegment)"
        case .startDateTime:
            baseName = "\(streamName)_\(startDate)_\(startTime)"
        case .startTime:
            baseName = "\(streamName)_\(startTime)"
        case .currentDateTime:
            baseName = "\(streamName)_\(currentDate)_\(currentTime)"
        case .streamNameRandom:
            baseName = "\(streamName)_\(random)"
        case .random:
            baseName = random
        }

        return uniqueOutputURL(in: request.outputFolder, baseName: baseName, fileExtension: fileExtension)
    }

    private static func uniqueOutputURL(in folder: URL, baseName: String, fileExtension: String) -> URL {
        var candidate = folder.appendingPathComponent(baseName).appendingPathExtension(fileExtension)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(baseName)_\(suffix)").appendingPathExtension(fileExtension)
            suffix += 1
        }
        return candidate
    }

    private static func filenameDate(_ date: Date) -> String {
        DateFormats.filenameDate(
            date,
            format: UserDefaults.standard.string(forKey: "dateFormat") ?? "dd/MM/yyyy"
        )
    }

    private static func filenameTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HHmmss"
        return formatter.string(from: date)
    }

    private static func randomFilenameString() -> String {
        let characters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<10).compactMap { _ in characters.randomElement() })
    }

    private static func safeFilename(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
    }

    static func segmentRange(start: Date, duration: Int, referenceStart: Date, referenceSegment: Int, segmentDuration: Double) throws -> ClosedRange<Int> {
        guard segmentDuration.isFinite, segmentDuration > 0, duration > 0 else { throw DownloadError.invalidStream }
        let firstOffset = floor(start.timeIntervalSince(referenceStart) / segmentDuration + 0.000_001)
        let lastOffset = ceil(start.addingTimeInterval(Double(duration)).timeIntervalSince(referenceStart) / segmentDuration - 0.000_001) - 1
        guard let first = Int(exactly: firstOffset), let last = Int(exactly: lastOffset) else { throw DownloadError.invalidStream }
        let lower = referenceSegment.addingReportingOverflow(first)
        let upper = referenceSegment.addingReportingOverflow(last)
        guard !lower.overflow, !upper.overflow, lower.partialValue >= 0,
              upper.partialValue >= lower.partialValue,
              upper.partialValue - lower.partialValue < 1_000_000 else { throw DownloadError.invalidStream }
        return lower.partialValue...upper.partialValue
    }

    static func segmentURL(_ template: URL, number: Int) throws -> URL {
        let string = fillSegmentTemplate(template.absoluteString, number: number)
        guard let url = URL(string: string) else { throw DownloadError.invalidStream }
        return url
    }

    private static let segmentNumberPattern = try! NSRegularExpression(pattern: #"\$Number%0(\d+)d\$"#)

    private static func fillSegmentTemplate(_ template: String, number: Int) -> String {
        var result = template
            .replacingOccurrences(of: "$Number$", with: String(number))
            .replacingOccurrences(of: "$Time$", with: String(number))
        let matches = segmentNumberPattern.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
        for match in matches {
            guard let widthRange = Range(match.range(at: 1), in: result), let tokenRange = Range(match.range, in: result) else { continue }
            let width = min(20, Int(result[widthRange]) ?? 0)
            result.replaceSubrange(tokenRange, with: String(format: "%0*lld", Int32(width), Int64(number)))
        }
        return result
    }

    static func manifestData(for request: URLRequest,
                             fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }) async throws -> (Data, URL) {
        try Task.checkCancellation()
        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        guard let requestedURL = request.url, let http = response as? HTTPURLResponse else { throw DownloadError.invalidStream }
        let finalURL = http.url ?? requestedURL
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.httpStatus(http.statusCode, finalURL) }
        return (data, finalURL)
    }

    private static func parseFMP4Playlist(_ url: URL) async throws -> SegmentTemplate {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, finalURL) = try await manifestData(for: request)
        let text = String(decoding: data, as: UTF8.self)
        guard let mapLine = text.split(separator: "\n").first(where: { $0.hasPrefix("#EXT-X-MAP") }),
              let mapPath = capture(#"URI=[\"']([^\"']+)[\"']"#, in: String(mapLine)) else {
            throw DownloadError.processFailed("This fMP4 playlist does not provide an initialisation file.")
        }
        guard let media = text.split(separator: "\n").map(String.init).first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else {
            throw DownloadError.processFailed("This fMP4 playlist does not contain media segments.")
        }
        let numberMatches = try! NSRegularExpression(pattern: #"\d+"#)
            .matches(in: media, range: NSRange(media.startIndex..., in: media))
        guard let number = numberMatches.max(by: { $0.range.length < $1.range.length }),
              let range = Range(number.range, in: media) else {
            throw DownloadError.processFailed("Could not find a numbered media segment in this playlist.")
        }
        var template = media
        template.replaceSubrange(range, with: "$Number$")
        let base = finalURL.deletingLastPathComponent()
        guard let initialization = URL(string: mapPath, relativeTo: base)?.absoluteURL,
              let mediaURL = URL(string: template, relativeTo: base)?.absoluteURL else { throw DownloadError.invalidStream }
        let clock: StreamSegmentClock
        if text.contains("#EXT-X-PROGRAM-DATE-TIME:") {
            let playlist = try parseHLSMediaPlaylist(text, sourceURL: finalURL)
            clock = StreamSegmentClock(referenceStart: playlist.referenceStart, referenceSegment: playlist.referenceSegment,
                segmentDuration: playlist.segmentDuration)
        } else {
            let duration = text.split(separator: "\n").first(where: { $0.hasPrefix("#EXTINF:") })
                .flatMap { Double($0.dropFirst("#EXTINF:".count).split(separator: ",").first ?? "") } ?? segmentDuration
            clock = StreamSegmentClock(referenceStart: Date(timeIntervalSince1970: 0), referenceSegment: 1, segmentDuration: duration)
        }
        return SegmentTemplate(initialization: initialization, media: mediaURL, clock: clock)
    }

    private static func capture(_ pattern: String, in string: String) -> String? {
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(string.startIndex..., in: string)
        guard let match = regex.firstMatch(in: string, range: range), let capture = Range(match.range(at: 1), in: string) else {
            return nil
        }
        return String(string[capture])
    }

    private static func parseMPD(_ url: URL) async throws -> MPDManifest {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, finalURL) = try await manifestData(for: request)
        let parser = MPDParser(baseURL: finalURL.deletingLastPathComponent())
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse() else {
            throw DownloadError.processFailed("Could not read the MPD stream manifest.")
        }
        return MPDManifest(
            representations: parser.representations,
            availabilityStartTime: parser.availabilityStartTime
        )
    }

    private static func selectVideo(from representations: [MPDRepresentation]) -> MPDRepresentation? {
        representations.filter { $0.type == .video }.max { $0.bandwidth < $1.bandwidth }
    }

    private static func selectAudio(from representations: [MPDRepresentation]) -> MPDRepresentation? {
        representations.filter { $0.type == .audio }.max { $0.bandwidth < $1.bandwidth }
    }
}

struct HLSPlaylist {
    let media: URL
    let segmentDuration: Double
    let referenceSegment: Int
    let referenceStart: Date
    let unavailable: [StreamViewerGap]
}

private extension DownloadEngine {
    static func parseHLSPlaylist(_ url: URL, depth: Int = 0) async throws -> HLSPlaylist {
        guard depth < 8 else { throw DownloadError.invalidStream }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bbc.co.uk/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.bbc.co.uk", forHTTPHeaderField: "Origin")
        let (data, finalURL) = try await manifestData(for: request)
        let lines = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        if let variantIndex = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            guard let path = lines[(variantIndex + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                  let variantURL = URL(string: path, relativeTo: finalURL.deletingLastPathComponent())?.absoluteURL else {
                throw DownloadError.processFailed("This HLS stream does not provide a usable media playlist.")
            }
            return try await parseHLSPlaylist(variantURL, depth: depth + 1)
        }

        return try parseHLSMediaPlaylist(String(decoding: data, as: UTF8.self), sourceURL: finalURL)
    }

    static func numberedHLSTemplate(for url: URL, fallback: Int) -> (template: URL, number: Int)? {
        let source = url.absoluteString
        let pattern = #"(?:-|/)(\d+)(?=\.(?:ts|m4s)(?:[?#]|$))"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(source.startIndex..., in: source)
        guard let match = regex.matches(in: source, range: range).last,
              let numberRange = Range(match.range(at: 1), in: source) else {
            return nil
        }
        var template = source
        let number = Int(template[numberRange]) ?? fallback
        template.replaceSubrange(numberRange, with: "$Number$")
        guard let templateURL = URL(string: template) else { return nil }
        return (templateURL, number)
    }
}

private struct SegmentTemplate {
    let initialization: URL
    let media: URL
    let clock: StreamSegmentClock
}

private struct MPDMediaFile: Sendable {
    let segment: Int
    let source: URL
    let output: URL
}

struct MPDManifest {
    let representations: [MPDRepresentation]
    let availabilityStartTime: Date?
}

struct MPDRepresentation {
    enum MediaType { case audio, video }
    let type: MediaType
    let bandwidth: Int
    let initialization: URL
    let media: URL
    let segmentDuration: Double?
    let startNumber: Int
    let presentationTimeOffset: Double?
}

final class MPDParser: NSObject, XMLParserDelegate {
    private struct Adaptation {
        var contentType = ""
        var mimeType = ""
        var template: RawTemplate?
    }

    private struct Representation {
        var bandwidth = 0
        var codecs = ""
        var identifier = ""
        var template: RawTemplate?
    }

    private struct RawTemplate {
        let initialization: String
        let media: String
        let duration: Int?
        let timescale: Int
        let startNumber: Int
        let presentationTimeOffset: Double?
    }

    private let sourceURL: URL
    private var mediaBaseURL: URL
    var representations: [MPDRepresentation] = []
    var availabilityStartTime: Date?
    private var adaptation: Adaptation?
    private var representation: Representation?
    private var baseURLText: String?

    init(baseURL: URL) {
        sourceURL = baseURL
        mediaBaseURL = baseURL
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "MPD":
            if let value = attributeDict["availabilityStartTime"] {
                let formatter = ISO8601DateFormatter()
                availabilityStartTime = formatter.date(from: value)
                if availabilityStartTime == nil {
                    formatter.formatOptions.insert(.withFractionalSeconds)
                    availabilityStartTime = formatter.date(from: value)
                }
            }
        case "BaseURL":
            baseURLText = ""
        case "AdaptationSet":
            adaptation = Adaptation(
                contentType: attributeDict["contentType"] ?? "",
                mimeType: attributeDict["mimeType"] ?? ""
            )
        case "Representation":
            representation = Representation(
                bandwidth: Int(attributeDict["bandwidth"] ?? "0") ?? 0,
                codecs: attributeDict["codecs"] ?? "",
                identifier: attributeDict["id"] ?? ""
            )
        case "SegmentTemplate":
            guard let initialization = attributeDict["initialization"], let media = attributeDict["media"] else { return }
            let template = RawTemplate(
                initialization: initialization,
                media: media,
                duration: Int(attributeDict["duration"] ?? ""),
                timescale: Int(attributeDict["timescale"] ?? "1") ?? 1,
                startNumber: Int(attributeDict["startNumber"] ?? "1") ?? 1,
                presentationTimeOffset: Double(attributeDict["presentationTimeOffset"] ?? "")
            )
            if representation != nil {
                representation?.template = template
            } else {
                adaptation?.template = template
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        baseURLText? += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "BaseURL":
            if let text = baseURLText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let resolvedURL = URL(string: text, relativeTo: sourceURL)?.absoluteURL ?? sourceURL
                if resolvedURL.host == "as-dash-uk-live.akamaized.net",
                   var components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false) {
                    components.host = "as-dash-uk.live.cf.md.bbci.co.uk"
                    mediaBaseURL = components.url ?? resolvedURL
                } else {
                    mediaBaseURL = resolvedURL
                }
            }
            baseURLText = nil
        case "Representation":
            guard let representation, let adaptation, let template = representation.template ?? adaptation.template else {
                self.representation = nil
                return
            }
            let type: MPDRepresentation.MediaType = adaptation.contentType == "audio"
                || adaptation.mimeType.contains("audio") || representation.codecs.hasPrefix("mp4a")
                ? .audio : .video
            let initialization = template.initialization.replacingOccurrences(of: "$RepresentationID$", with: representation.identifier)
            let media = template.media.replacingOccurrences(of: "$RepresentationID$", with: representation.identifier)
            guard template.timescale > 0, template.duration.map({ $0 > 0 }) ?? true,
                  let initializationURL = URL(string: initialization, relativeTo: mediaBaseURL)?.absoluteURL,
                  let mediaURL = URL(string: media, relativeTo: mediaBaseURL)?.absoluteURL else {
                self.representation = nil
                return
            }
            let segmentDuration = template.duration.map { Double($0) / Double(template.timescale) }
            representations.append(MPDRepresentation(
                type: type,
                bandwidth: representation.bandwidth,
                initialization: initializationURL,
                media: mediaURL,
                segmentDuration: segmentDuration,
                startNumber: template.startNumber,
                presentationTimeOffset: template.presentationTimeOffset.map { $0 / Double(template.timescale) }
            ))
            self.representation = nil
        case "AdaptationSet":
            adaptation = nil
        default:
            break
        }
    }
}

extension DownloadEngine {
    static func parseHLSMediaPlaylist(_ text: String, sourceURL: URL, now: Date = Date()) throws -> HLSPlaylist {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var mediaSequence = 0
        var pendingDuration: Double?
        var pendingStart: Date?
        var runningStart: Date?
        var segments: [(url: URL, duration: Double, sequence: Int, start: Date?, gap: Bool)] = []
        var pendingGap = false
        let dateFormatter = ISO8601DateFormatter()
        let fractionalDateFormatter = ISO8601DateFormatter()
        fractionalDateFormatter.formatOptions.insert(.withFractionalSeconds)

        for line in lines {
            if line == "#EXT-X-GAP" {
                pendingGap = true
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",", maxSplits: 1).first ?? ""
                pendingDuration = Double(value)
            } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                let value = String(line.dropFirst("#EXT-X-PROGRAM-DATE-TIME:".count))
                pendingStart = dateFormatter.date(from: value) ?? fractionalDateFormatter.date(from: value)
            } else if !line.isEmpty && !line.hasPrefix("#") {
                guard let segmentURL = URL(string: line, relativeTo: sourceURL.deletingLastPathComponent())?.absoluteURL else { continue }
                let duration = pendingDuration ?? 6.4
                guard duration.isFinite, duration > 0, mediaSequence >= 0,
                      mediaSequence <= Int.max - segments.count else { throw DownloadError.invalidStream }
                let start = pendingStart ?? runningStart
                segments.append((segmentURL, duration, mediaSequence + segments.count, start, pendingGap))
                if let start {
                    runningStart = start.addingTimeInterval(duration)
                }
                pendingDuration = nil
                pendingStart = nil
                pendingGap = false
            }
        }

        guard let last = segments.last,
              let templated = numberedHLSTemplate(for: last.url, fallback: last.sequence) else {
            throw DownloadError.processFailed("This HLS playlist does not expose numbered transport-stream segments.")
        }
        let referenceStart = last.start ?? now.addingTimeInterval(-last.duration)
        var distanceToLast = segments.dropLast().reduce(0) { $0 + $1.duration }
        var gaps: [StreamViewerGap] = []
        for segment in segments {
            if segment.gap {
                let start = segment.start ?? referenceStart.addingTimeInterval(-distanceToLast)
                gaps.append(StreamViewerGap(start: start, end: start.addingTimeInterval(segment.duration)))
            }
            distanceToLast -= segment.duration
        }
        return HLSPlaylist(
            media: templated.template,
            segmentDuration: last.duration,
            referenceSegment: templated.number,
            referenceStart: referenceStart,
            unavailable: gaps
        )
    }

}

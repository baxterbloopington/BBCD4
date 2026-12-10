import AVFoundation
import AppKit
import Combine
import Foundation

struct StreamViewerRange: Equatable, Sendable {
    let start: Date
    let end: Date
    var duration: Double { end.timeIntervalSince(start) }

    init(start: Date, end: Date, category: StreamCategory, now: Date = Date()) throws {
        guard start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              start > DownloadLimits.earliestStart(for: category, now: now), end <= now,
              end > start, end.timeIntervalSince(start) <= Double(DownloadLimits.maximumDuration) else {
            throw StreamViewerError.invalidPeriod
        }
        self.start = start
        self.end = end
    }

    func isToday(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        calendar.isDate(start, inSameDayAs: now) && calendar.isDate(end, inSameDayAs: now)
    }

    func date(at position: Double) -> Date {
        start.addingTimeInterval(min(duration, max(0, position.isFinite ? position : 0)))
    }
}

enum StreamTimelinePosition {
    static func fraction(at x: Double, width: Double) -> Double {
        guard x.isFinite, width.isFinite, width > 0 else { return 0 }
        return min(1, max(0, x / width))
    }
}

enum StreamClipTimestamp {
    private static func formatter(_ format: String, timeOnly: Bool = false, referenceDate: Date? = nil) -> DateFormatter {
        let formatter = DateFormats.formatter(for: format)
        formatter.dateFormat = timeOnly ? "HH:mm:ss" : formatter.dateFormat + " HH:mm:ss"
        formatter.defaultDate = referenceDate
        return formatter
    }

    static func format(_ date: Date, dateFormat: String, timeOnly: Bool = false) -> String {
        formatter(dateFormat, timeOnly: timeOnly).string(from: date)
    }

    static func parse(_ text: String, dateFormat: String, timeOnly: Bool = false, referenceDate: Date? = nil) -> Date? {
        // Incomplete edits cannot be timestamps. Avoid invoking date parsers for each deletion.
        let bytes = Array(text.utf8)
        guard (8...40).contains(bytes.count) else { return nil }
        let clock = Array(bytes.suffix(8))
        guard clock[2] == 58, clock[5] == 58,
              [0, 1, 3, 4, 6, 7].allSatisfy({ (48...57).contains(clock[$0]) }),
              Int(clock[0] - 48) * 10 + Int(clock[1] - 48) < 24,
              Int(clock[3] - 48) * 10 + Int(clock[4] - 48) < 60,
              Int(clock[6] - 48) * 10 + Int(clock[7] - 48) < 60,
              (timeOnly && bytes.count == 8) || (bytes.count > 9 && bytes[bytes.count - 9] == 32) else { return nil }
        let formatter = formatter(dateFormat, timeOnly: timeOnly, referenceDate: referenceDate)
        if let date = formatter.date(from: text), formatter.string(from: date) == text { return date }
        return timeOnly ? parse(text, dateFormat: dateFormat) : nil
    }

    static func display(_ date: Date, dateFormat: String, in range: StreamViewerRange?, now: Date = Date()) -> String {
        range?.isToday(now: now) == true ? format(date, dateFormat: dateFormat, timeOnly: true)
            : DateFormats.displayDateTime(date, format: dateFormat)
    }
}

enum StreamViewerError: LocalizedError {
    case invalidPeriod, unavailable, previewFailed, unsupported, oversized

    var errorDescription: String? {
        switch self {
        case .invalidPeriod: "The selected period is invalid."
        case .unavailable: "The stream was unavailable at the selected time."
        case .previewFailed: "The preview could not be loaded. Try playing again."
        case .unsupported: "This stream does not provide the segment timing needed for the stream viewer. You can still try downloading it from the main window."
        case .oversized: "This stream’s preview sections are too large. Try a different stream."
        }
    }
}

struct StreamViewerTrack: Sendable {
    enum Kind: Sendable { case video, audio, combined }
    let kind: Kind
    let initialization: URL?
    let media: URL
    let segmentDuration: Double
    let referenceDate: Date
    let referenceNumber: Int

    func segments(start: Date, end: Date) throws -> ClosedRange<Int> {
        guard segmentDuration.isFinite, segmentDuration > 0, end > start,
              let first = Int(exactly: floor(start.timeIntervalSince(referenceDate) / segmentDuration + 0.000_001)),
              let last = Int(exactly: ceil(end.timeIntervalSince(referenceDate) / segmentDuration - 0.000_001) - 1) else {
            throw StreamViewerError.unsupported
        }
        let lower = referenceNumber.addingReportingOverflow(first)
        let upper = referenceNumber.addingReportingOverflow(last)
        guard !lower.overflow, !upper.overflow, lower.partialValue >= 0, upper.partialValue >= lower.partialValue,
              upper.partialValue - lower.partialValue < 128 else { throw StreamViewerError.unsupported }
        return lower.partialValue...upper.partialValue
    }

    func date(for segment: Int) -> Date {
        referenceDate.addingTimeInterval((Double(segment) - Double(referenceNumber)) * segmentDuration)
    }
}

struct StreamViewerGap: Equatable, Identifiable, Sendable {
    let start: Date
    let end: Date
    var id: Date { start }

    func contains(_ date: Date) -> Bool { date >= start && date < end }

    static func merged(_ gaps: [Self], in range: StreamViewerRange) -> [Self] {
        let clipped = gaps.compactMap { gap -> Self? in
            let start = max(range.start, gap.start), end = min(range.end, gap.end)
            return end > start ? Self(start: start, end: end) : nil
        }.sorted { $0.start < $1.start }
        var result: [Self] = []
        for gap in clipped {
            if let last = result.last, gap.start.timeIntervalSince(last.end) <= 0.001 {
                result[result.count - 1] = Self(start: last.start, end: max(last.end, gap.end))
            } else { result.append(gap) }
        }
        return result
    }
}

struct StreamViewerSource: Sendable {
    let tracks: [StreamViewerTrack]
    var unavailable: [StreamViewerGap] = []
    var thumbnailTrack: StreamViewerTrack? = nil

    struct Window: Hashable, Sendable {
        let key: Int
        let start: Date
        let end: Date
    }

    func window(at date: Date, in range: StreamViewerRange) throws -> Window {
        guard let track = tracks.first, track.segmentDuration.isFinite, track.segmentDuration > 0,
              let offset = Int(exactly: floor(date.timeIntervalSince(track.referenceDate) / track.segmentDuration + 0.000_001)) else {
            throw StreamViewerError.unsupported
        }
        let segment = track.referenceNumber.addingReportingOverflow(offset)
        guard !segment.overflow, segment.partialValue >= 0 else { throw StreamViewerError.unavailable }
        let count = max(1, Int(min(8, floor(24 / track.segmentDuration))))
        let key = segment.partialValue / count * count
        let start = track.date(for: key)
        let next = key.addingReportingOverflow(count)
        guard !next.overflow else { throw StreamViewerError.unsupported }
        let end = min(range.end, track.date(for: next.partialValue))
        guard end > start else { throw StreamViewerError.unavailable }
        return Window(key: key, start: start, end: end)
    }
}

struct StreamViewerChunk: Sendable {
    let url: URL
    let start: Date
    let end: Date
    let nextStart: Date
    let directory: URL
    let bytes: Int
}

actor StreamViewerLoader {
    typealias Fetch = @Sendable (URL) async throws -> Data
    private let source: StreamViewerSource
    private let range: StreamViewerRange
    private let root: URL
    private let fetch: Fetch
    private var cache: [StreamViewerSource.Window: StreamViewerChunk] = [:]
    private var order: [StreamViewerSource.Window] = []
    private var pending: [StreamViewerSource.Window: (id: UUID, task: Task<StreamViewerChunk, Error>)] = [:]
    private var building: [UUID: Task<StreamViewerChunk, Error>] = [:]
    private var stopped = false
    private var playbackURLs: Set<URL> = []
    private var thumbnails: [Date: Data] = [:]
    private var thumbnailOrder: [Date] = []
    private var thumbnailSegments: [URL: Data] = [:]
    private var thumbnailSegmentOrder: [URL] = []
    private var thumbnailInitialization: Data?
    private var observedMissing: [URL: StreamViewerGap] = [:]
    private(set) var unavailable: [StreamViewerGap]
    nonisolated let gapUpdates: AsyncStream<[StreamViewerGap]>
    private let gapContinuation: AsyncStream<[StreamViewerGap]>.Continuation
    static let maximumBytes = 128 * 1_024 * 1_024
    static let maximumThumbnails = 96
    private static let maximumThumbnailSegmentBytes = 16 * 1_024 * 1_024

    init(source: StreamViewerSource, range: StreamViewerRange,
         temporaryRoot: URL = FileManager.default.temporaryDirectory,
         fetch: @escaping Fetch = StreamViewerLoader.fetchMedia) {
        self.source = source
        self.range = range
        self.fetch = fetch
        unavailable = StreamViewerGap.merged(source.unavailable, in: range)
        let updates = AsyncStream<[StreamViewerGap]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        gapUpdates = updates.stream
        gapContinuation = updates.continuation
        gapContinuation.yield(unavailable)
        root = TemporaryMediaFiles.shared.directoryURL(prefix: "bbcd4-archive-", in: temporaryRoot)
    }

    func chunk(at date: Date) async throws -> StreamViewerChunk {
        let full = try source.window(at: date, in: range)
        var attempts = Set<StreamViewerSource.Window>()
        for _ in 0..<16 {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            guard !source.unavailable.contains(where: { $0.contains(date) }) else { throw StreamViewerError.unavailable }
            var start = full.start, end = full.end
            for gap in unavailable {
                if gap.end <= date { start = max(start, gap.end) }
                else if gap.start > date { end = min(end, gap.start) }
            }
            let window = StreamViewerSource.Window(key: full.key, start: start, end: end)
            guard end > start, attempts.insert(window).inserted else { throw StreamViewerError.previewFailed }
            do { return try await load(window) }
            catch StreamViewerError.unavailable {
                if unavailable.contains(where: { $0.contains(date) }) { throw StreamViewerError.unavailable }
            }
        }
        throw StreamViewerError.previewFailed
    }

    func thumbnail(at date: Date) async throws -> Data {
        try Task.checkCancellation()
        guard !stopped, date >= range.start, date < range.end,
              !unavailable.contains(where: { $0.contains(date) }),
              let track = source.thumbnailTrack ?? source.tracks.first(where: { $0.kind != .audio }) else {
            throw StreamViewerError.unavailable
        }
        let number = try track.segments(start: date, end: date.addingTimeInterval(0.001)).lowerBound
        let key = track.date(for: number)
        if let data = thumbnails[key] {
            thumbnailOrder.removeAll { $0 == key }
            thumbnailOrder.append(key)
            return data
        }
        let target = max(range.start, key)
        let directory = root.appendingPathComponent("hover-\(UUID())", isDirectory: true)
        try TemporaryMediaFiles.shared.createDirectory(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        if let buffered = cache.values.first(where: { target >= $0.start && target < $0.end }) {
            let input = directory.appendingPathComponent("buffered.mp4")
            do { try FileManager.default.linkItem(at: buffered.url, to: input) }
            catch { try FileManager.default.copyItem(at: buffered.url, to: input) }
            let image = try await MediaFrameCapture.thumbnailData(source: input,
                time: target.timeIntervalSince(buffered.start))
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            storeThumbnail(image, for: key)
            return image
        }
        let url = try DownloadEngine.segmentURL(track.media, number: number)
        let input = directory.appendingPathComponent(track.initialization == nil ? "segment.ts" : "segment.mp4")
        var data = Data()
        if let initialization = track.initialization {
            if thumbnailInitialization == nil {
                let initializationData = try await fetch(initialization)
                try Task.checkCancellation()
                guard !stopped, initializationData.count <= Self.maximumBytes / 8 else { throw StreamViewerError.oversized }
                thumbnailInitialization = initializationData
            }
            if let initializationData = thumbnailInitialization { data.append(initializationData) }
        }
        let segment: Data
        if let cached = thumbnailSegments[url] {
            segment = cached
            thumbnailSegmentOrder.removeAll { $0 == url }
            thumbnailSegmentOrder.append(url)
        }
        else {
            do {
                segment = try await playbackData(url)
            } catch {
                try Task.checkCancellation()
                if case DownloadError.httpStatus(let code, _) = error, [404, 410].contains(code) {
                    await confirmHoverGap(track: track, number: number, url: url, at: date)
                }
                throw error
            }
            try Task.checkCancellation()
            guard segment.count <= Self.maximumBytes / 4 else { throw StreamViewerError.oversized }
            if segment.count <= Self.maximumThumbnailSegmentBytes {
                thumbnailSegments[url] = segment
                thumbnailSegmentOrder.removeAll { $0 == url }
                thumbnailSegmentOrder.append(url)
                while thumbnailSegmentOrder.count > 8 || thumbnailSegments.values.reduce(0, { $0 + $1.count }) > Self.maximumThumbnailSegmentBytes {
                    thumbnailSegments[thumbnailSegmentOrder.removeFirst()] = nil
                }
            }
        }
        data.append(segment)
        try data.write(to: input)
        // Hover previews use the segment's opening frame, avoiding a decode through every preceding frame.
        let image = try await MediaFrameCapture.imageData(source: input,
            time: max(0, target.timeIntervalSince(key)), maximumWidth: 320)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        storeThumbnail(image, for: key)
        return image
    }

    private func confirmHoverGap(track: StreamViewerTrack, number: Int, url: URL, at date: Date) async {
        var missingTrack = track
        var missingNumber = number
        var missingURL = url
        if let playback = source.tracks.first(where: { $0.kind != .audio }),
           let playbackNumber = try? playback.segments(start: date, end: date.addingTimeInterval(0.001)).lowerBound,
           let playbackURL = try? DownloadEngine.segmentURL(playback.media, number: playbackNumber),
           playbackURL != url {
            // A missing low-quality rendition alone does not prove the stream is unavailable.
            do {
                _ = try await playbackData(playbackURL)
                return
            } catch {
                guard !Task.isCancelled, !stopped,
                      case DownloadError.httpStatus(let code, _) = error, [404, 410].contains(code) else { return }
                missingTrack = playback
                missingNumber = playbackNumber
                missingURL = playbackURL
            }
        }
        guard !Task.isCancelled, !stopped else { return }
        let start = missingTrack.date(for: missingNumber)
        observedMissing[missingURL] = StreamViewerGap(start: start, end: start.addingTimeInterval(missingTrack.segmentDuration))
        publishGaps()
    }

    private func storeThumbnail(_ data: Data, for key: Date) {
        thumbnails[key] = data
        thumbnailOrder.removeAll { $0 == key }
        thumbnailOrder.append(key)
        while thumbnailOrder.count > Self.maximumThumbnails { thumbnails[thumbnailOrder.removeFirst()] = nil }
    }

    private func load(_ window: StreamViewerSource.Window) async throws -> StreamViewerChunk {
        if let cached = cache[window] {
            order.removeAll { $0 == window }
            order.append(window)
            return cached
        }
        if let pending = pending[window] { return try await pending.task.value }
        for job in pending.values { job.task.cancel() }
        pending.removeAll()
        let id = UUID()
        let task = Task { try await self.build(window) }
        pending[window] = (id, task)
        building[id] = task
        defer {
            building[id] = nil
            if pending[window]?.id == id { pending[window] = nil }
        }
        let chunk = try await task.value
        guard !stopped else { throw CancellationError() }
        cache[window] = chunk
        order.append(window)
        pruneCache(keeping: window)
        return chunk
    }

    func keepPlaybackURLs(_ urls: [URL]) {
        playbackURLs = Set(urls)
        pruneCache()
    }

    private func pruneCache(keeping window: StreamViewerSource.Window? = nil) {
        while order.count > 3 || cache.values.reduce(0, { $0 + $1.bytes }) > Self.maximumBytes {
            guard order.count > 1,
                  let index = order.firstIndex(where: { key in
                      key != window && cache[key].map { !playbackURLs.contains($0.url) } == true
                  }) else { break }
            let key = order.remove(at: index)
            if let removed = cache.removeValue(forKey: key) { try? FileManager.default.removeItem(at: removed.directory) }
        }
    }

    func stop() async {
        stopped = true
        gapContinuation.finish()
        let jobs = Array(building.values)
        for job in jobs { job.cancel() }
        pending.removeAll()
        cache.removeAll()
        order.removeAll()
        playbackURLs.removeAll()
        thumbnails.removeAll()
        thumbnailOrder.removeAll()
        thumbnailSegments.removeAll()
        thumbnailSegmentOrder.removeAll()
        thumbnailInitialization = nil
        for job in jobs { _ = try? await job.value }
        try? FileManager.default.removeItem(at: root)
    }

    private func publishGaps() {
        let gaps = StreamViewerGap.merged(source.unavailable + Array(observedMissing.values), in: range)
        guard gaps != unavailable else { return }
        unavailable = gaps
        gapContinuation.yield(gaps)
    }

    private func playbackData(_ url: URL) async throws -> Data {
        for attempt in 0..<3 {
            do { return try await fetch(url) }
            catch {
                try Task.checkCancellation()
                let retry: Bool
                if let error = error as? URLError {
                    retry = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                             .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
                } else if case DownloadError.httpStatus(let code, _) = error {
                    retry = [408, 429].contains(code) || (500...599).contains(code) || (code == 404 && attempt == 0)
                } else { retry = false }
                guard attempt < 2, retry else { throw error }
                try await Task.sleep(for: attempt == 0 ? .milliseconds(200) : .milliseconds(600))
            }
        }
        throw StreamViewerError.previewFailed
    }

    private func build(_ window: StreamViewerSource.Window) async throws -> StreamViewerChunk {
        try Task.checkCancellation()
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try TemporaryMediaFiles.shared.createDirectory(at: directory)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: directory) } }
        var inputs: [String] = []
        var maps: [String] = []
        var totalBytes = 0
        for (index, track) in source.tracks.enumerated() {
            let numbers = try track.segments(start: window.start, end: window.end)
            let input = directory.appendingPathComponent("input-\(index).\(track.initialization == nil ? "ts" : "mp4")")
            FileManager.default.createFile(atPath: input.path, contents: nil)
            let file = try FileHandle(forWritingTo: input)
            do {
                var files: [(URL, Int?)] = try numbers.map { (try DownloadEngine.segmentURL(track.media, number: $0), $0) }
                if let initialization = track.initialization { files.insert((initialization, nil), at: 0) }
                for (url, number) in files {
                    let data: Data
                    do {
                        data = try await playbackData(url)
                        try Task.checkCancellation()
                        if observedMissing.removeValue(forKey: url) != nil { publishGaps() }
                    } catch {
                        try Task.checkCancellation()
                        if case DownloadError.httpStatus(let code, _) = error, [404, 410].contains(code) {
                            if let number {
                                let start = track.date(for: number)
                                observedMissing[url] = StreamViewerGap(start: start, end: start.addingTimeInterval(track.segmentDuration))
                                publishGaps()
                                throw StreamViewerError.unavailable
                            }
                            throw StreamViewerError.previewFailed
                        }
                        throw error
                    }
                    totalBytes += data.count
                    guard totalBytes <= Self.maximumBytes / 2 else { throw StreamViewerError.oversized }
                    try file.write(contentsOf: data)
                }
                try file.close()
            } catch { try? file.close(); throw error }
            let offset = track.date(for: numbers.lowerBound).timeIntervalSince(window.start)
            inputs += ["-itsoffset", String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), offset), "-i", input.path]
            switch track.kind {
            case .video: maps += ["-map", "\(index):v:0"]
            case .audio: maps += ["-map", "\(index):a:0"]
            case .combined: maps += ["-map", "\(index):v:0?", "-map", "\(index):a:0?"]
            }
        }
        let merged = directory.appendingPathComponent("section.mp4")
        try await MediaProcess.run(executable: MediaProcess.ffmpegExecutable(), arguments:
            ["-nostdin", "-v", "error"] + inputs + maps + ["-c", "copy", "-movflags", "+faststart", merged.path])
        try Task.checkCancellation()
        let preview = try await MediaTrimPreviewSource.prepare(source: merged, temporaryRoot: directory)
        try Task.checkCancellation()
        let end = min(window.end, window.start.addingTimeInterval(preview.duration))
        guard end > window.start else { throw StreamViewerError.previewFailed }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("input-") { try FileManager.default.removeItem(at: file) }
        if preview.url != merged { try FileManager.default.removeItem(at: merged) }
        let bytes = (try? preview.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard bytes <= Self.maximumBytes else { throw StreamViewerError.oversized }
        guard !stopped else { throw CancellationError() }
        completed = true
        return StreamViewerChunk(url: preview.url, start: window.start, end: end, nextStart: window.end, directory: directory, bytes: bytes)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func fetchMedia(_ url: URL) async throws -> Data {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw DownloadError.invalidStream }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bbc.co.uk/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.bbc.co.uk", forHTTPHeaderField: "Origin")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw StreamViewerError.unavailable }
        guard (200..<300).contains(response.statusCode) else { throw DownloadError.httpStatus(response.statusCode, url) }
        guard !data.isEmpty, data.count <= maximumBytes / 2 else { throw StreamViewerError.oversized }
        return data
    }
}

@MainActor
final class StreamViewerModel: ObservableObject {
    @Published private(set) var stream: Stream
    let player = AVQueuePlayer()
    @Published private(set) var range: StreamViewerRange?
    @Published var position = 0.0
    @Published var selectionStart = Date()
    @Published var selectionEnd = Date()
    @Published private(set) var isLoading = false
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackSpeed: Float = 1
    @Published private(set) var hoverImage: NSImage?
    @Published private(set) var isCapturingFrame = false
    @Published private(set) var frameCaptureMessage: String?
    @Published private(set) var frameCaptureError: String?
    private var hoverTask: Task<Void, Never>? {
        didSet { if let hoverTask { TemporaryMediaFiles.shared.trackCleanup(hoverTask) } }
    }
    private var hoverKey: Date?
    private var hoverImages: [Date: NSImage] = [:]
    private var hoverOrder: [Date] = []
    private var hoverTrack: StreamViewerTrack?
    private var captureTask: Task<Void, Never>? {
        didSet { if let captureTask { TemporaryMediaFiles.shared.trackCleanup(captureTask) } }
    }
    private var captureMessageTask: Task<Void, Never>?
    @Published private(set) var error: String?
    @Published private(set) var unavailable: [StreamViewerGap] = []
    private var gapTask: Task<Void, Never>?
    private var previewID = UUID()
    private var loader: StreamViewerLoader?
    private var chunk: StreamViewerChunk?
    private var shutdownID: UUID?
    private var cleanupTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>? {
        didSet { if let loadTask { TemporaryMediaFiles.shared.trackCleanup(loadTask) } }
    }
    private var prefetchTask: Task<Void, Never>? {
        didSet { if let prefetchTask { TemporaryMediaFiles.shared.trackCleanup(prefetchTask) } }
    }
    private var prefetchID = UUID()
    private var queuedChunks: [ObjectIdentifier: StreamViewerChunk] = [:]
    private var activeItem: AVPlayerItem?
    private var queueObservation: NSKeyValueObservation?
    private var waitingForNextSection = false
    private var nextSectionFailure: (date: Date, message: String)?
    private var itemObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var generation = UUID()
    private var stopped = false
    private var isSeeking = false
    private var isScrubbing = false
    struct SelectionState: Equatable {
        let start: Date
        let end: Date
    }
    private let selectionHistory = EditHistory<SelectionState>()
    private var selectionEditStart: SelectionState?
    private var switchingContext: (range: StreamViewerRange, date: Date?, playing: Bool)?
    var undoManager: UndoManager { selectionHistory.undoManager }
    private var selectionState: SelectionState { .init(start: selectionStart, end: selectionEnd) }
    private(set) var frameDuration = 1.0 / 30
    private let resolve: @Sendable (Stream) async throws -> StreamViewerSource
    private let makeLoader: @Sendable (StreamViewerSource, StreamViewerRange) -> StreamViewerLoader

    init(stream: Stream,
         resolve: @escaping @Sendable (Stream) async throws -> StreamViewerSource = DownloadEngine.streamViewerSource,
         makeLoader: @escaping @Sendable (StreamViewerSource, StreamViewerRange) -> StreamViewerLoader = { StreamViewerLoader(source: $0, range: $1) }) {
        self.stream = stream
        self.resolve = resolve
        self.makeLoader = makeLoader
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.update(self.player.currentTime().seconds)
            }
        }
        queueObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let item = player.currentItem
            Task { @MainActor in self?.activate(item) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.advance()
            }
        }
        shutdownID = TemporaryMediaFiles.shared.registerShutdownAction { [weak self] in
            await self?.stopAndWait()
        }
    }

    var currentDate: Date? { range?.date(at: position) }
    var selectionDuration: Int { Int(max(0, selectionEnd.timeIntervalSince(selectionStart)).rounded()) }
    var canDownload: Bool {
        guard let range else { return false }
        return selectionStart >= range.start && selectionEnd <= range.end && selectionEnd > selectionStart
            && selectionDuration > 0 && selectionDuration <= DownloadLimits.maximumSelectableHours * 3_600
    }

    func open(stream: Stream? = nil, start: Date, end: Date, at date: Date? = nil,
              preservingSelection: Bool = false, playing: Bool = false) {
        guard !stopped else { return }
        endSelectionEditing()
        let previousSelection = preservingSelection ? selectionState : nil
        if !preservingSelection {
            undoManager.removeAllActions()
            switchingContext = nil
        }
        if let stream { self.stream = stream }
        let stream = self.stream
        previewID = UUID()
        let previewID = previewID
        gapTask?.cancel()
        requestHover(at: nil)
        hoverImages.removeAll()
        hoverOrder.removeAll()
        hoverTrack = nil
        captureTask?.cancel()
        captureMessageTask?.cancel()
        isCapturingFrame = false
        frameCaptureMessage = nil
        frameCaptureError = nil
        unavailable = []
        generation = UUID()
        let generation = generation
        loadTask?.cancel()
        prefetchTask?.cancel()
        let oldLoader = loader
        let oldCleanup = Task<Void, Never> { await oldLoader?.stop() }
        TemporaryMediaFiles.shared.trackCleanup(oldCleanup)
        loader = nil
        player.pause()
        player.removeAllItems()
        activeItem = nil
        itemObservation = nil
        queuedChunks.removeAll()
        chunk = nil
        range = nil
        prefetchID = UUID()
        waitingForNextSection = false
        nextSectionFailure = nil
        isSeeking = false
        isScrubbing = false
        frameDuration = 1.0 / 30
        position = 0
        isPlaying = false
        isLoading = true
        error = nil
        loadTask = Task { [weak self] in
            await oldCleanup.value
            do {
                guard let self, !self.stopped else { return }
                let range = try StreamViewerRange(start: start, end: end, category: stream.category)
                let source = try await self.resolve(stream)
                try Task.checkCancellation()
                guard self.generation == generation, !self.stopped else { return }
                self.hoverTrack = source.thumbnailTrack ?? source.tracks.first(where: { $0.kind != .audio })
                let loader = self.makeLoader(source, range)
                self.loader = loader
                self.unavailable = StreamViewerGap.merged(source.unavailable, in: range)
                self.gapTask = Task { [weak self] in
                    for await gaps in loader.gapUpdates {
                        guard !Task.isCancelled, let self, !self.stopped, self.previewID == previewID else { return }
                        self.unavailable = gaps
                    }
                }
                self.range = range
                self.selectionStart = previousSelection?.start ?? range.start
                self.selectionEnd = previousSelection?.end ?? min(range.end, range.start.addingTimeInterval(60))
                self.loadTask = nil
                self.isPlaying = playing
                self.seek(to: date.map { $0.timeIntervalSince(range.start) } ?? 0)
            } catch is CancellationError {} catch {
                guard let self, self.generation == generation, !self.stopped else { return }
                self.error = error.localizedDescription
                self.isLoading = false
            }
        }
    }

    @discardableResult
    func switchStream(to stream: Stream) -> Bool {
        guard stream != self.stream else { return true }
        if let range { switchingContext = (range, currentDate, isPlaying) }
        guard let context = switchingContext else { return false }
        open(stream: stream, start: context.range.start, end: context.range.end, at: context.date,
             preservingSelection: true, playing: context.playing)
        return true
    }

    @discardableResult
    func jump(to date: Date) -> Bool {
        guard let range, date >= range.start, date <= range.end else { return false }
        seek(to: date.timeIntervalSince(range.start))
        return true
    }

    func beginSelectionEditing() {
        guard selectionEditStart == nil else { return }
        selectionEditStart = selectionState
    }

    func endSelectionEditing() {
        guard let previous = selectionEditStart else { return }
        selectionEditStart = nil
        recordSelection(previous, name: "Change selection")
    }

    private func recordSelection(_ previous: SelectionState, name: String) {
        guard !stopped else { return }
        selectionHistory.record(previous, current: selectionState, name: name) { [weak self] state in
            self?.selectionStart = state.start
            self?.selectionEnd = state.end
        }
    }

    func seek(to value: Double) {
        guard !stopped, let range, let loader else { return }
        let target = min(max(0, range.duration - 0.05), max(0, value.isFinite ? value : 0))
        position = target
        isScrubbing = false
        player.pause()
        cancelUpcomingSections()
        loadTask?.cancel()
        generation = UUID()
        let generation = generation
        isSeeking = true
        isLoading = true
        error = nil
        loadTask = Task { [weak self] in
            do {
                guard let self else { return }
                await loader.keepPlaybackURLs(self.player.items().compactMap { self.queuedChunks[ObjectIdentifier($0)]?.url })
                let date = range.date(at: target)
                let chunk = try await loader.chunk(at: date)
                try Task.checkCancellation()
                guard self.generation == generation, !self.stopped else { return }
                guard date < chunk.end else { throw StreamViewerError.unavailable }
                let asset = AVURLAsset(url: chunk.url)
                if let track = try await asset.loadTracks(withMediaType: .video).first {
                    let duration = await MediaTrimTiming.frameDuration(asset: asset, track: track)
                    try Task.checkCancellation()
                    guard self.generation == generation, !self.stopped else { return }
                    self.frameDuration = duration
                }
                self.chunk = chunk
                if (self.player.currentItem?.asset as? AVURLAsset)?.url != chunk.url || self.player.currentItem?.status == .failed {
                    self.install(chunk)
                }
                let local = max(0, date.timeIntervalSince(chunk.start))
                let finished = await self.player.seek(to: CMTime(seconds: local, preferredTimescale: 600_000), toleranceBefore: .zero, toleranceAfter: .zero)
                guard self.generation == generation, !self.stopped else { return }
                self.isLoading = false
                self.isSeeking = false
                if !finished { throw StreamViewerError.previewFailed }
                if self.isPlaying {
                    self.player.playImmediately(atRate: self.playbackSpeed)
                    self.fillPlaybackQueue()
                }
            } catch is CancellationError {} catch {
                guard let self, self.generation == generation, !self.stopped else { return }
                self.error = error.localizedDescription
                self.isLoading = false
                self.isSeeking = false
                self.isPlaying = false
            }
        }
    }

    func beginScrubbing() {
        player.pause()
        isScrubbing = true
    }

    func togglePlayback() {
        guard range != nil, !stopped else { return }
        isPlaying.toggle()
        if !isPlaying {
            player.pause()
            if waitingForNextSection { waitingForNextSection = false; isLoading = false }
        } else if let range, position >= range.duration - 0.05 { seek(to: 0) }
        else if error != nil { seek(to: position) }
        else if !isLoading {
            if let chunk, player.currentTime().seconds >= chunk.end.timeIntervalSince(chunk.start) - 0.03 { advance() }
            else { player.playImmediately(atRate: playbackSpeed); fillPlaybackQueue() }
        }
    }

    var playbackSpeedLabel: String { String(format: "%g×", playbackSpeed) }

    func cyclePlaybackSpeed() {
        guard range != nil, !stopped else { return }
        let speeds: [Float] = [1, 2, 3, 0.25, 0.5]
        playbackSpeed = speeds[((speeds.firstIndex(of: playbackSpeed) ?? 0) + 1) % speeds.count]
        if isPlaying, !isLoading, !isScrubbing { player.playImmediately(atRate: playbackSpeed) }
    }

    func requestHover(at position: Double?) {
        guard let position, let range, let loader, stream.category != .radio, !stopped else {
            hoverTask?.cancel()
            hoverKey = nil
            hoverImage = nil
            return
        }
        let date = range.date(at: min(range.duration - 0.05, max(0, position)))
        let number = try? hoverTrack?.segments(start: date, end: date.addingTimeInterval(0.001)).lowerBound
        let key = number.flatMap { hoverTrack?.date(for: $0) } ?? date
        if unavailable.contains(where: { $0.contains(date) }) {
            hoverTask?.cancel()
            hoverKey = nil
            hoverImage = nil
            return
        }
        guard hoverKey != key else { return }
        hoverTask?.cancel()
        hoverKey = key
        hoverImage = hoverImages[key]
        if hoverImage != nil {
            hoverOrder.removeAll { $0 == key }
            hoverOrder.append(key)
            return
        }
        hoverTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(30))
                let data = try await loader.thumbnail(at: date)
                try Task.checkCancellation()
                guard let self, self.hoverKey == key, !self.stopped else { return }
                if let image = NSImage(data: data) {
                    self.hoverImages[key] = image
                    self.hoverOrder.removeAll { $0 == key }
                    self.hoverOrder.append(key)
                    while self.hoverOrder.count > StreamViewerLoader.maximumThumbnails { self.hoverImages[self.hoverOrder.removeFirst()] = nil }
                    self.hoverImage = image
                }
            } catch {}
        }
    }

    var canCaptureFrame: Bool {
        !stopped && !isLoading && !isScrubbing && !isCapturingFrame && stream.category != .radio
            && chunk != nil && activeItem === player.currentItem && player.currentItem?.status == .readyToPlay
    }

    func captureFrame(to destination: FrameCaptureDestination, pasteboard: NSPasteboard? = nil, folder: URL? = nil) {
        guard canCaptureFrame, let chunk else { return }
        let playerTime = player.currentTime().seconds
        guard playerTime.isFinite else { return }
        let local = min(max(0, chunk.end.timeIntervalSince(chunk.start) - frameDuration),
                        max(0, floor(playerTime / frameDuration) * frameDuration))
        let date = chunk.start.addingTimeInterval(local)
        let directory = TemporaryMediaFiles.shared.directoryURL(prefix: "bbcd4-archive-capture-")
        let source = directory.appendingPathComponent("frame.mp4")
        do {
            try TemporaryMediaFiles.shared.createDirectory(at: directory)
            try FileManager.default.copyItem(at: chunk.url, to: source)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            frameCaptureError = error.localizedDescription
            return
        }
        isCapturingFrame = true
        frameCaptureError = nil
        frameCaptureMessage = nil
        captureMessageTask?.cancel()
        let previewID = previewID
        let interval = frameDuration
        let name = stream.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: date)
        let filename = directory.appendingPathComponent("\(name) - \(day).mp4")
        let time = date.timeIntervalSince(Calendar.current.startOfDay(for: date))
        let folder = folder ?? DownloadFolderPicker.folder(for: UserDefaults.standard.string(forKey: "downloadFolder") ?? "")
        captureTask = Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                let data = try await MediaFrameCapture.imageData(source: source, time: local)
                try Task.checkCancellation()
                guard let self, !self.stopped, self.previewID == previewID else { return }
                switch destination {
                case .clipboard:
                    guard let image = NSImage(data: data), let tiff = image.tiffRepresentation else {
                        throw MediaFrameCapture.CaptureError.invalidImage
                    }
                    let item = NSPasteboardItem()
                    item.setData(data, forType: .png)
                    item.setData(tiff, forType: .tiff)
                    let pasteboard = pasteboard ?? .general
                    pasteboard.clearContents()
                    guard pasteboard.writeObjects([item]) else { throw MediaFrameCapture.CaptureError.clipboardUnavailable }
                case .videoFolder:
                    _ = try await MediaFrameCapture.saveImage(data, source: filename, folder: folder, time: time, frameDuration: interval)
                }
                guard !self.stopped, !Task.isCancelled, self.previewID == previewID else { return }
                self.frameCaptureMessage = destination == .clipboard ? "Frame copied" : "Frame saved"
                self.captureMessageTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    self?.frameCaptureMessage = nil
                }
            } catch is CancellationError {} catch {
                if let self, !self.stopped, self.previewID == previewID { self.frameCaptureError = error.localizedDescription }
            }
            if let self, self.previewID == previewID { self.isCapturingFrame = false; self.captureTask = nil }
        }
    }

    @discardableResult
    func handleShortcut(_ shortcut: AppShortcut, repeating: Bool = false, defaults: UserDefaults = .standard) -> Bool {
        guard !stopped else { return false }
        if shortcut.modifiers.isEmpty, ["leftArrow", "rightArrow"].contains(shortcut.key) {
            seek(to: position + (shortcut.key == "rightArrow" ? 10 : -10))
            return true
        }
        guard let range else { return false }
        let actions: [AppKeybinding] = [.trimIn, .trimOut, .trimPlayback, .trimPreviousEditPoint, .trimNextEditPoint, .trimReset, .captureFrame]
        if let action = actions.first(where: { $0.matches(shortcut, defaults: defaults) }) {
            if repeating { return true }
            switch action {
            case .trimIn: markStart()
            case .trimOut: markEnd()
            case .trimPlayback: togglePlayback()
            case .trimPreviousEditPoint: jumpToBoundary(forward: false)
            case .trimNextEditPoint: jumpToBoundary(forward: true)
            case .captureFrame:
                let destination = FrameCaptureDestination(rawValue: defaults.string(forKey: FrameCaptureDestination.preferenceKey) ?? "") ?? .defaultDestination
                captureFrame(to: destination)
            case .trimReset:
                endSelectionEditing()
                let previous = selectionState
                selectionStart = range.start
                selectionEnd = range.end
                recordSelection(previous, name: "Reset selection")
            default: return false
            }
            return true
        }
        return false
    }

    func jumpToBoundary(forward: Bool) {
        guard let range else { return }
        let points = [range.start, selectionStart, selectionEnd, range.end]
            .filter { $0 >= range.start && $0 <= range.end }
            .map { $0.timeIntervalSince(range.start) }.sorted()
        let target = forward ? points.first { $0 > position + 0.001 } : points.last { $0 < position - 0.001 }
        seek(to: target ?? (forward ? range.duration : 0))
    }

    func markStart() {
        guard let date = currentDate, let range else { return }
        endSelectionEditing()
        let previous = selectionState
        selectionStart = max(range.start, Date(timeIntervalSince1970: floor(date.timeIntervalSince1970)))
        if selectionEnd <= selectionStart { selectionEnd = min(range.end, selectionStart.addingTimeInterval(60)) }
        recordSelection(previous, name: "Set selection start")
    }

    func markEnd() {
        guard let date = currentDate, let range else { return }
        endSelectionEditing()
        let previous = selectionState
        selectionEnd = min(range.end, Date(timeIntervalSince1970: ceil(date.timeIntervalSince1970)))
        recordSelection(previous, name: "Set selection end")
    }

    private func makeItem(_ chunk: StreamViewerChunk, asset: AVURLAsset? = nil) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset ?? AVURLAsset(url: chunk.url))
        item.allowedAudioSpatializationFormats = []
        item.forwardPlaybackEndTime = CMTime(seconds: chunk.end.timeIntervalSince(chunk.start), preferredTimescale: 600_000)
        queuedChunks[ObjectIdentifier(item)] = chunk
        return item
    }

    private func install(_ chunk: StreamViewerChunk) {
        player.removeAllItems()
        queuedChunks.removeAll()
        activeItem = nil
        let item = makeItem(chunk)
        player.insert(item, after: nil)
        activate(item)
    }

    private func activate(_ item: AVPlayerItem?) {
        guard !stopped, let item, player.currentItem === item,
              let chunk = queuedChunks[ObjectIdentifier(item)], activeItem !== item else { return }
        activeItem = item
        self.chunk = chunk
        let remaining = Set(player.items().map(ObjectIdentifier.init))
        queuedChunks = queuedChunks.filter { remaining.contains($0.key) }
        player.actionAtItemEnd = player.items().count > 1 ? .advance : .pause
        itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor in
                guard let self, self.player.currentItem === item, !self.stopped, failed else { return }
                self.error = StreamViewerError.previewFailed.localizedDescription
                self.isLoading = false
                self.isPlaying = false
                self.player.pause()
            }
        }
        if !isSeeking, !isScrubbing {
            if let range {
                position = min(range.duration, max(0, chunk.start.timeIntervalSince(range.start) + max(0, player.currentTime().seconds)))
            }
            if isPlaying, !isLoading, player.rate != playbackSpeed { player.playImmediately(atRate: playbackSpeed) }
            fillPlaybackQueue()
        }
    }

    private func cancelUpcomingSections() {
        prefetchID = UUID()
        prefetchTask?.cancel()
        prefetchTask = nil
        waitingForNextSection = false
        nextSectionFailure = nil
        for item in player.items().dropFirst() { player.remove(item) }
        let current = player.currentItem.map(ObjectIdentifier.init)
        queuedChunks = queuedChunks.filter { $0.key == current }
        player.actionAtItemEnd = .pause
    }

    private func fillPlaybackQueue() {
        guard !stopped, isPlaying, !isSeeking, !isScrubbing, prefetchTask == nil,
              player.items().count < 3,
              let range, let loader, let last = player.items().last,
              let tail = queuedChunks[ObjectIdentifier(last)], tail.nextStart < range.end,
              nextSectionFailure?.date != tail.nextStart else { return }
        let id = UUID()
        prefetchID = id
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.prefetchID == id { self.prefetchTask = nil } }
            while !Task.isCancelled, self.prefetchID == id, !self.stopped, self.isPlaying, !self.isSeeking, !self.isScrubbing {
                let items = self.player.items()
                guard items.count < 3,
                      items.count < 2 || items.compactMap({ self.queuedChunks[ObjectIdentifier($0)]?.bytes }).reduce(0, +) < StreamViewerLoader.maximumBytes / 2,
                      let last = items.last, let tail = self.queuedChunks[ObjectIdentifier(last)], tail.nextStart < range.end else { return }
                do {
                    await loader.keepPlaybackURLs(items.compactMap { self.queuedChunks[ObjectIdentifier($0)]?.url })
                    let next = try await loader.chunk(at: tail.nextStart)
                    try Task.checkCancellation()
                    guard self.prefetchID == id, !self.stopped, !self.isSeeking, !self.isScrubbing,
                          self.player.items().last === last else { return }
                    guard next.nextStart > tail.nextStart, next.start.timeIntervalSince(tail.nextStart) <= 0.001,
                          next.end > tail.nextStart else {
                        throw StreamViewerError.previewFailed
                    }
                    let asset = AVURLAsset(url: next.url)
                    guard try await asset.load(.isPlayable) else { throw StreamViewerError.previewFailed }
                    _ = try await asset.load(.duration)
                    try Task.checkCancellation()
                    guard self.prefetchID == id, !self.stopped, !self.isSeeking, !self.isScrubbing,
                          self.player.items().last === last else { return }
                    let item = self.makeItem(next, asset: asset)
                    self.player.insert(item, after: last)
                    self.player.actionAtItemEnd = .advance
                    if self.waitingForNextSection, self.isPlaying {
                        self.waitingForNextSection = false
                        self.isLoading = false
                        self.player.advanceToNextItem()
                        self.activate(self.player.currentItem)
                        self.player.playImmediately(atRate: self.playbackSpeed)
                    }
                    await loader.keepPlaybackURLs(self.player.items().compactMap { self.queuedChunks[ObjectIdentifier($0)]?.url })
                } catch is CancellationError { return } catch {
                    guard self.prefetchID == id, !self.stopped else { return }
                    self.nextSectionFailure = (tail.nextStart, error.localizedDescription)
                    if self.waitingForNextSection {
                        self.waitingForNextSection = false
                        self.error = error.localizedDescription
                        self.isLoading = false
                        self.isPlaying = false
                    }
                    return
                }
            }
        }
    }

    private func update(_ time: Double) {
        activate(player.currentItem)
        guard !stopped, !isSeeking, !isScrubbing, !isLoading, time.isFinite, let chunk, let range else { return }
        position = min(range.duration, max(0, chunk.start.addingTimeInterval(time).timeIntervalSince(range.start)))
        if position >= range.duration - 0.05 { isPlaying = false; player.pause(); return }
        if isPlaying { fillPlaybackQueue() }
    }

    private func advance() {
        guard isPlaying, !isSeeking, !isScrubbing, !waitingForNextSection, let chunk, let range else { return }
        let next = chunk.nextStart.timeIntervalSince(range.start)
        if next >= range.duration - 0.05 { isPlaying = false; player.pause(); position = range.duration }
        else if player.items().count > 1 {
            player.advanceToNextItem()
            activate(player.currentItem)
            player.playImmediately(atRate: playbackSpeed)
            fillPlaybackQueue()
        } else if let failure = nextSectionFailure, failure.date == chunk.nextStart {
            error = failure.message
            isPlaying = false
            isLoading = false
            player.pause()
        } else {
            waitingForNextSection = true
            isLoading = true
            player.pause()
            fillPlaybackQueue()
        }
    }

    func stop() {
        guard !stopped else { return }
        let work = [loadTask, prefetchTask, gapTask, hoverTask, captureTask, captureMessageTask].compactMap { $0 }
        stopped = true
        for task in work { task.cancel() }
        TemporaryMediaFiles.shared.unregisterShutdownAction(shutdownID)
        selectionEditStart = nil
        switchingContext = nil
        undoManager.removeAllActions()
        isPlaying = false
        isLoading = false
        generation = UUID()
        requestHover(at: nil)
        hoverImages.removeAll()
        hoverOrder.removeAll()
        isCapturingFrame = false
        player.pause()
        itemObservation = nil
        queueObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        player.removeAllItems()
        queuedChunks.removeAll()
        activeItem = nil
        let loader = loader
        self.loader = nil
        let cleanup = Task {
            await loader?.stop()
            for task in work { await task.value }
        }
        cleanupTask = cleanup
        TemporaryMediaFiles.shared.trackCleanup(cleanup)
    }

    func stopAndWait() async {
        stop()
        await cleanupTask?.value
    }
}

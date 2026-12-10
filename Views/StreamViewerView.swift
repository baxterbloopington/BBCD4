import AVKit
import SwiftUI

struct StreamViewerView: View {
    @EnvironmentObject private var streamStore: StreamStore
    @EnvironmentObject private var streamAvailability: StreamAvailabilityMonitor
    @AppStorage(StreamAvailabilityPreferences.enabledKey) private var checkStreamAvailability = StreamAvailabilityPreferences.defaultEnabled
    @ObservedObject private var timeOptionsStore: TimeOptionsStore
    @StateObject private var model: StreamViewerModel
    @State private var periodHours = 2
    @State private var periodStart = Date().addingTimeInterval(-7_200 - 30)
    @State private var periodEnd = Date().addingTimeInterval(-30)
    @State private var submissionError: String?
    @State private var shortcutMonitor: Any?
    @State private var periodLoadTask: Task<Void, Never>?
    @State private var isMenuTracking = false
    @State private var startValid = true
    @State private var endValid = true
    @State private var isShowingJump = false
    @State private var jumpDate = Date()
    @State private var jumpValid = true
    @State private var queueMessage: String?
    @State private var queueMessageTask: Task<Void, Never>?
    @AppStorage(AppKeybinding.trimPlayback.rawValue) private var playbackShortcut = AppKeybinding.trimPlayback.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.trimPlayback.enabledStorageKey) private var playbackEnabled = true
    @AppStorage(AppKeybinding.trimIn.rawValue) private var startShortcut = AppKeybinding.trimIn.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.trimIn.enabledStorageKey) private var startEnabled = true
    @AppStorage(AppKeybinding.trimOut.rawValue) private var endShortcut = AppKeybinding.trimOut.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.trimOut.enabledStorageKey) private var endEnabled = true
    @AppStorage(AppKeybinding.trimPreviousEditPoint.rawValue) private var previousShortcut = AppKeybinding.trimPreviousEditPoint.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.trimPreviousEditPoint.enabledStorageKey) private var previousEnabled = true
    @AppStorage(AppKeybinding.trimNextEditPoint.rawValue) private var nextShortcut = AppKeybinding.trimNextEditPoint.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.trimNextEditPoint.enabledStorageKey) private var nextEnabled = true
    @AppStorage(FrameCaptureDestination.preferenceKey) private var frameCaptureDestination = FrameCaptureDestination.defaultDestination.rawValue
    @AppStorage(AppKeybinding.captureFrame.rawValue) private var captureShortcut = AppKeybinding.captureFrame.defaultShortcut.storedValue
    @AppStorage(AppKeybinding.captureFrame.enabledStorageKey) private var captureEnabled = true
    @AppStorage("dateFormat") private var dateFormat = "dd/MM/yyyy"
    let download: (Stream, Date, Date, Bool) throws -> Void

    init(stream: Stream, timeOptionsStore: TimeOptionsStore, download: @escaping (Stream, Date, Date, Bool) throws -> Void) {
        _model = StateObject(wrappedValue: StreamViewerModel(stream: stream))
        self.timeOptionsStore = timeOptionsStore
        self.download = download
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Stream viewer").font(.title.bold()).fixedSize(horizontal: true, vertical: false)
                    Spacer()
                    StreamSelector(streams: streamStore.streams, groups: streamStore.groups, selection: Binding(
                        get: { model.stream.id },
                        set: { id in
                            guard let stream = streamStore.streams.first(where: { $0.id == id }), stream != model.stream else { return }
                            if !model.switchStream(to: stream) { loadPeriod(stream: stream) }
                        }
                    ), availability: checkStreamAvailability ? streamAvailability.results : nil,
                       checkingURLs: streamAvailability.checkingURLs)
                    .frame(width: ControlMetrics.streamSelectorWidth, height: ControlMetrics.height)
                    .accessibilityLabel("Stream")
                }
                .fixedSize(horizontal: false, vertical: true)
                periodControls
                    .fixedSize(horizontal: false, vertical: true)
                videoPreview
                    .layoutPriority(-1)
                timeline
                    .fixedSize(horizontal: false, vertical: true)
                playbackControls
                    .fixedSize(horizontal: false, vertical: true)
                selectionControls
                    .fixedSize(horizontal: false, vertical: true)
                if let error = model.frameCaptureError {
                    Text(error).font(.callout).foregroundStyle(.red)
                } else if let message = model.frameCaptureMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
                if !startValid || !endValid {
                    Text(selectionIsToday ? "Enter clip times using HH:mm:ss." : "Enter clip dates and times using \(dateFormat) HH:mm:ss.")
                        .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if let error = submissionError ?? model.error {
                    Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if model.range != nil && !model.canDownload {
                    Text("Choose a clip start before its end, within the loaded period and up to \(DownloadLimits.maximumSelectableHours) hours long.")
                        .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, ControlMetrics.windowTopInset)
            .padding(.bottom, 16)
            Divider()
            footerControls
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 660, idealHeight: 880)
        .background(InitialKeyboardFocusReset())
        .background(StreamViewerUndoManager(undoManager: model.undoManager))
        .task { loadPeriod() }
        .onAppear(perform: installShortcuts)
        .onDisappear { periodLoadTask?.cancel(); queueMessageTask?.cancel(); removeEventMonitor(shortcutMonitor); shortcutMonitor = nil; model.stop() }
        .onChange(of: periodHours) { _, _ in loadPeriod() }
        .onChange(of: periodStart) { _, _ in if periodHours == 0 { scheduleCustomPeriod() } }
        .onChange(of: periodEnd) { _, _ in if periodHours == 0 { scheduleCustomPeriod() } }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in isMenuTracking = true }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            isMenuTracking = false
            if isSecondaryWindowFocused(title: "Stream viewer"), NSApp.keyWindow?.firstResponder is NSPopUpButton {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
    }

    private var footerControls: some View {
        HStack {
            if let queueMessage { Text(queueMessage).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Button("Done") { closeSecondaryWindow() }
            Button("Add to queue") {
                do {
                    try download(model.stream, model.selectionStart, model.selectionEnd, true)
                    submissionError = nil
                    queueMessage = "Added to queue"
                    queueMessageTask?.cancel()
                    queueMessageTask = Task { @MainActor in
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        queueMessage = nil
                    }
                } catch { submissionError = error.localizedDescription }
            }
            .disabled(!model.canDownload || !startValid || !endValid)
            Button("Download selection") {
                do {
                    try download(model.stream, model.selectionStart, model.selectionEnd, false)
                    closeSecondaryWindow()
                } catch { submissionError = error.localizedDescription }
            }
            .buttonStyle(.borderedProminent).disabled(!model.canDownload || !startValid || !endValid)
        }
        .padding(24)
    }

    private var periodControls: some View {
        HStack(alignment: .bottom, spacing: 12) {
            Text("Period").font(.headline).fixedSize()
                .frame(width: StreamPeriodLayout.labelWidth, height: ControlMetrics.height, alignment: .leading)
            Picker("Period", selection: $periodHours) {
                Text("Last 1 hour").tag(1)
                Text("Last 2 hours").tag(2)
                Text("Last 4 hours").tag(4)
                Text("Last 8 hours").tag(8)
                Text("Last 24 hours").tag(24)
                Text("Custom").tag(0)
            }.labelsHidden()
                .frame(width: 130, height: ControlMetrics.height, alignment: .leading)
            if periodHours == 0 {
                StreamPeriodBoundary(label: "From", value: $periodStart, dateFormat: dateFormat, timeOptions: timeOptionsStore.options)
                StreamPeriodBoundary(label: "To", value: $periodEnd, dateFormat: dateFormat, timeOptions: timeOptionsStore.options)
            }
            Spacer(minLength: 0)
        }
    }

    private var timeline: some View {
        HStack(alignment: .center, spacing: 6) {
            StreamViewerTimeline(model: model, dateFormat: dateFormat)
                .frame(maxWidth: .infinity)
                .frame(height: 18)
                .zIndex(1)
            Button {
                guard let date = model.currentDate else { return }
                perform {
                    jumpDate = date
                    jumpValid = true
                    isShowingJump = true
                }
            } label: {
                VStack(alignment: .center, spacing: 0) {
                    if let date = model.currentDate, model.range?.isToday() == false {
                        Text(DateFormats.formatter(for: dateFormat).string(from: date))
                    }
                    Text(model.currentDate.map { StreamClipTimestamp.format($0, dateFormat: dateFormat, timeOnly: true) } ?? "--:--:--")
                }
            }
                .buttonStyle(.plain)
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Jump to time")
                .accessibilityValue(model.currentDate.map(stamp) ?? "Not loaded")
                .hoverHint("Jump to time")
                .disabled(model.range == nil)
                .popover(isPresented: $isShowingJump, arrowEdge: .bottom) { jumpControls }
        }
        .zIndex(2)
    }

    private var jumpControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Jump to time").font(.headline)
            StreamViewerClipField(value: $jumpDate, valid: $jumpValid, label: "Time to view", dateFormat: dateFormat,
                timeOnly: model.range?.isToday() == true, autofocus: true, submit: jumpToTime)
                .frame(width: 240)
            if !jumpValid || model.range.map({ jumpDate < $0.start || jumpDate > $0.end }) == true {
                Text("Enter a time within the loaded period.").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { isShowingJump = false }.keyboardShortcut(.cancelAction)
                Button("Go", action: jumpToTime).keyboardShortcut(.defaultAction)
                    .disabled(!jumpValid || model.range.map({ jumpDate < $0.start || jumpDate > $0.end }) != false)
            }
        }.padding(16)
    }

    private func jumpToTime() {
        guard jumpValid, model.jump(to: jumpDate) else { return }
        isShowingJump = false
    }

    private var videoPreview: some View {
        GeometryReader { geometry in
            let width = max(0, min(geometry.size.width, geometry.size.height * 16 / 9))
            let height = width * 9 / 16
            Color.black
                .frame(width: width, height: height)
                .overlay {
                    if model.stream.category != .radio {
                        StreamViewerPlayer(player: model.player)
                    }
                }
                .overlay {
                    if model.isLoading {
                        StreamLoadingIndicator()
                            .frame(width: 26, height: 26)
                            .shadow(color: .black.opacity(0.9), radius: 2)
                            .shadow(color: .white.opacity(0.4), radius: 1)
                            .accessibilityLabel("Loading preview")
                    } else if model.range == nil {
                        Text("Choose a period to preview").foregroundStyle(.white.opacity(0.7))
                    } else if model.stream.category == .radio {
                        Image(systemName: "waveform")
                            .font(.system(size: 56, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .accessibilityLabel("Audio stream")
                    }
                }
                .clipped()
                .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Button { perform(model.cyclePlaybackSpeed) } label: {
                    Text(model.playbackSpeedLabel).font(.system(size: 13, weight: .medium))
                        .monospacedDigit().fixedSize().frame(width: 20, height: 22)
                }
                .accessibilityLabel("Playback speed").accessibilityValue(model.playbackSpeedLabel)
                .hoverHint("Playback speed")
                seekButton("Previous edit point", symbol: "backward.end", hint: shortcutHint(.trimPreviousEditPoint, "Previous edit point")) { model.jumpToBoundary(forward: false) }
                boundaryButton("Set start at playhead", character: "[", hint: shortcutHint(.trimIn, "Set start at playhead"), action: model.markStart)
                seekButton("Back 10 seconds", symbol: "gobackward.10", hint: "Back 10 seconds (←)") { model.seek(to: model.position - 10) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            Button { perform(model.togglePlayback) } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
            .buttonStyle(TrimPlaybackButtonStyle())
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
            .hoverHint(shortcutHint(.trimPlayback, model.isPlaying ? "Pause" : "Play"), isEnabled: model.range != nil)

            HStack(spacing: 8) {
                seekButton("Forward 10 seconds", symbol: "goforward.10", hint: "Forward 10 seconds (→)", alignment: .topTrailing) { model.seek(to: model.position + 10) }
                boundaryButton("Set end at playhead", character: "]", hint: shortcutHint(.trimOut, "Set end at playhead"), alignment: .topTrailing, action: model.markEnd)
                seekButton("Next edit point", symbol: "forward.end", hint: shortcutHint(.trimNextEditPoint, "Next edit point"), alignment: .topTrailing) { model.jumpToBoundary(forward: true) }
                seekButton("Capture frame", symbol: "camera", hint: shortcutHint(.captureFrame, captureDestination.actionTitle), alignment: .topTrailing) {
                    model.captureFrame(to: captureDestination)
                }
                .contextMenu {
                    ForEach(FrameCaptureDestination.allCases, id: \.self) { destination in
                        Button(destination.actionTitle) { model.captureFrame(to: destination) }
                    }
                }
                .disabled(!model.canCaptureFrame)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(model.range == nil)
        .zIndex(1)
    }

    private func seekButton(_ title: String, symbol: String, hint: String? = nil, alignment: Alignment = .topLeading,
                            action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 20, height: 22)
        }
        .accessibilityLabel(title)
        .hoverHint(hint ?? title, alignment: alignment, isEnabled: model.range != nil)
    }

    private func boundaryButton(_ title: String, character: String, hint: String? = nil, alignment: Alignment = .topLeading,
                                action: @escaping () -> Void) -> some View {
        Button { perform(action) } label: {
            Text(character)
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .frame(width: 20, height: 22)
        }
        .accessibilityLabel(title)
        .hoverHint(hint ?? title, alignment: alignment, isEnabled: model.range != nil)
    }

    private var selectionControls: some View {
        HStack(spacing: 32) {
            HStack(spacing: 8) {
                Text("Start").frame(width: 40, alignment: .trailing)
                StreamViewerClipField(value: $model.selectionStart, valid: $startValid, label: "Clip start", dateFormat: dateFormat, timeOnly: selectionIsToday,
                    beginEditing: model.beginSelectionEditing, endEditing: model.endSelectionEditing)
                    .frame(width: selectionFieldWidth)
            }
            HStack(spacing: 8) {
                StreamViewerClipField(value: $model.selectionEnd, valid: $endValid, label: "Clip end", dateFormat: dateFormat, timeOnly: selectionIsToday,
                    beginEditing: model.beginSelectionEditing, endEditing: model.endSelectionEditing)
                    .frame(width: selectionFieldWidth)
                Text("End").frame(width: 40, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(model.range == nil)
    }

    private var selectionFieldWidth: CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let width = [model.selectionStart, model.selectionEnd].map {
            (StreamClipTimestamp.format($0, dateFormat: dateFormat, timeOnly: selectionIsToday) as NSString)
                .size(withAttributes: [.font: font]).width
        }.max() ?? 0
        return max(112, ceil(width) + 24)
    }

    private func perform(_ action: () -> Void) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        action()
    }

    private func shortcutHint(_ binding: AppKeybinding, _ message: String) -> String {
        let preference: (String, Bool)
        switch binding {
        case .captureFrame: preference = (captureShortcut, captureEnabled)
        case .trimPlayback: preference = (playbackShortcut, playbackEnabled)
        case .trimIn: preference = (startShortcut, startEnabled)
        case .trimOut: preference = (endShortcut, endEnabled)
        case .trimPreviousEditPoint: preference = (previousShortcut, previousEnabled)
        case .trimNextEditPoint: preference = (nextShortcut, nextEnabled)
        default: return message
        }
        return binding.hint(message, storedValue: preference.0, enabled: preference.1)
    }

    private func installShortcuts() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated {
                guard isSecondaryWindowFocused(title: "Stream viewer"), NSApp.keyWindow?.attachedSheet == nil,
                      !isTextInputOrMenuActive, !isMenuTracking, let shortcut = AppShortcut(event: event) else { return false }
                let handled = model.handleShortcut(shortcut, repeating: event.isARepeat)
                if handled { NSApp.keyWindow?.makeFirstResponder(nil) }
                return handled
            }
            return handled ? nil : event
        }
    }

    private var captureDestination: FrameCaptureDestination {
        FrameCaptureDestination(rawValue: frameCaptureDestination) ?? .defaultDestination
    }

    private var selectionIsToday: Bool {
        Calendar.current.isDateInToday(model.selectionStart) && Calendar.current.isDateInToday(model.selectionEnd)
    }

    private func stamp(_ date: Date) -> String {
        StreamClipTimestamp.display(date, dateFormat: dateFormat, in: model.range)
    }

    private func scheduleCustomPeriod() {
        periodLoadTask?.cancel()
        periodLoadTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            periodLoadTask = nil
            loadPeriod()
        }
    }

    private func loadPeriod(stream: Stream? = nil) {
        periodLoadTask?.cancel()
        submissionError = nil
        if periodHours > 0 {
            periodEnd = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 30)
            periodStart = periodEnd.addingTimeInterval(-Double(periodHours) * 3_600)
        }
        model.open(stream: stream, start: periodStart, end: periodEnd)
    }
}

private struct StreamViewerUndoManager: NSViewRepresentable {
    let undoManager: UndoManager

    func makeNSView(context: Context) -> LinkView { LinkView() }
    func updateNSView(_ view: LinkView, context: Context) {
        view.manager = undoManager
        view.connect()
    }
    static func dismantleNSView(_ view: LinkView, coordinator: ()) { view.disconnect() }

    final class LinkView: NSView {
        var manager: UndoManager?
        private weak var editingWindow: EditingWindow?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            connect()
        }
        func connect() {
            guard let window = window as? EditingWindow else { return }
            editingWindow = window
            window.contentUndoManager = manager
        }
        func disconnect() {
            if editingWindow?.contentUndoManager === manager { editingWindow?.contentUndoManager = nil }
            editingWindow = nil
        }
    }
}

private enum StreamPeriodLayout {
    static let labelWidth: CGFloat = 56
}

private struct StreamPeriodBoundary: View {
    let label: String
    @Binding var value: Date
    let dateFormat: String
    let timeOptions: [String]
    @State private var dateText = ""
    @State private var timeText = ""
    @State private var isShowingCalendar = false
    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout.weight(.semibold))
            Button { isEditing = true } label: {
                HStack(spacing: 6) {
                    VStack(spacing: 0) {
                        Text(DateFormats.formatter(for: dateFormat).string(from: value)).font(.caption2)
                        Text(StreamClipTimestamp.format(value, dateFormat: dateFormat, timeOnly: true)).font(.caption)
                    }.monospacedDigit().fixedSize()
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .offset(x: ControlMetrics.menuChevronOffset)
                }
            }
            .buttonStyle(HoverGlassButtonStyle())
            .frame(height: ControlMetrics.height)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("\(label) date and time")
            .accessibilityValue(DateFormats.displayDateTime(value, format: dateFormat))
            .popover(isPresented: $isEditing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(label).font(.headline)
                        editingControls
                    }
                    HStack {
                        Spacer()
                        Button("Done") { commitPendingChanges(); isEditing = false }
                    }
                }
                .padding(16)
                .background(InitialKeyboardFocusReset())
            }
            .onAppear(perform: synchronize)
            .onChange(of: value) { _, _ in synchronize() }
            .onChange(of: dateFormat) { _, _ in synchronize() }
            .onChange(of: isEditing) { _, editing in if !editing { commitPendingChanges() } }
        }
    }

    private var editingControls: some View {
        HStack(spacing: ControlMetrics.fieldGap) {
            DateSelector(value: $dateText, dateFormat: dateFormat, onCommit: commitDate, onScrollDay: scrollDay) {
                isShowingCalendar.toggle()
            }
            .accessibilityLabel("\(label) date")
            .popover(isPresented: $isShowingCalendar, arrowEdge: .bottom) {
                DatePicker("\(label) date", selection: Binding(
                    get: { value },
                    set: { date in
                        setDay(date)
                        isShowingCalendar = false
                    }
                ), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.graphical)
                .padding()
            }
            TimeSelector(value: $timeText, options: timeOptions, onCommit: commitTime)
                .accessibilityLabel("\(label) time")
        }
    }

    private func commitPendingChanges() {
        let editedTime = timeText
        commitDate()
        timeText = editedTime
        commitTime()
    }

    private func synchronize() {
        dateText = DateFormats.formatter(for: dateFormat).string(from: value)
        timeText = StreamClipTimestamp.format(value, dateFormat: dateFormat, timeOnly: true)
    }

    private func setDay(_ day: Date) {
        let calendar = Calendar.current
        let time = calendar.dateComponents([.hour, .minute, .second], from: value)
        if let date = calendar.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0,
                                    second: time.second ?? 0, of: day) {
            value = date
        }
        synchronize()
    }

    private func commitDate() {
        guard let date = DateFormats.date(from: dateText, format: dateFormat) else {
            synchronize()
            return
        }
        setDay(date)
    }

    private func commitTime() {
        if let time = try? TimeOptionsStore.validated(timeText),
           let date = StreamClipTimestamp.parse(time, dateFormat: dateFormat, timeOnly: true, referenceDate: value) {
            value = date
        }
        synchronize()
    }

    private func scrollDay(_ step: Int) {
        guard let day = Calendar.current.date(byAdding: .day, value: step, to: value) else { return }
        setDay(day)
    }
}

private struct StreamViewerPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

private struct StreamViewerClipField: View {
    @Binding var value: Date
    @Binding var valid: Bool
    let label: String
    let dateFormat: String
    let timeOnly: Bool
    var autofocus = false
    var beginEditing: (() -> Void)? = nil
    var endEditing: (() -> Void)? = nil
    var submit: (() -> Void)? = nil
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .textFieldStyle(.plain).monospacedDigit().multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .frame(height: ControlMetrics.height)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: ControlMetrics.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: ControlMetrics.cornerRadius)
                    .stroke(valid ? (focused ? Color.accentColor : Color.primary.opacity(ControlMetrics.controlBorderOpacity)) : .red,
                            lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .focused($focused)
            .accessibilityLabel(label)
            .onAppear { synchronize(); if autofocus { focused = true } }
            .onDisappear { if focused { endEditing?() } }
            .onChange(of: value) { _, _ in if !focused { synchronize() } }
            .onChange(of: dateFormat) { _, _ in synchronize() }
            .onChange(of: timeOnly) { _, _ in synchronize() }
            .onChange(of: text) { _, text in
                if let date = StreamClipTimestamp.parse(text, dateFormat: dateFormat, timeOnly: timeOnly, referenceDate: value) {
                    valid = true
                    if date != value { value = date }
                } else { valid = false }
            }
            .onChange(of: focused) { _, focused in
                if focused { beginEditing?() }
                else { _ = commit(); endEditing?() }
            }
            .onSubmit { if commit() { focused = false; submit?() } }
    }

    private func synchronize() {
        text = StreamClipTimestamp.format(value, dateFormat: dateFormat, timeOnly: timeOnly)
        valid = true
    }

    private func commit() -> Bool {
        guard let date = StreamClipTimestamp.parse(text, dateFormat: dateFormat, timeOnly: timeOnly, referenceDate: value) else { valid = false; return false }
        value = date
        valid = true
        return true
    }
}

private struct StreamViewerTimeline: View {
    @ObservedObject var model: StreamViewerModel
    let dateFormat: String
    @State private var hoverX: CGFloat?
    @State private var dragging = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let duration = max(0.1, model.range?.duration ?? 1)
            let progress = model.position / duration
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 6)
                Capsule().fill(Color.accentColor).frame(width: width * min(1, max(0, progress)), height: 6)
                if let range = model.range {
                    ForEach(model.unavailable) { gap in
                        let start = min(1, max(0, gap.start.timeIntervalSince(range.start) / range.duration))
                        let end = min(1, max(0, gap.end.timeIntervalSince(range.start) / range.duration))
                        Rectangle().fill(.red)
                            .frame(width: max(0, width * (end - start)), height: 6)
                            .offset(x: width * start)
                            .allowsHitTesting(false)
                    }
                }
                if progress >= 0 && progress <= 1 {
                    Circle().fill(.white).frame(width: 14, height: 14).shadow(color: .black.opacity(0.12), radius: 1)
                        .offset(x: min(max(0, width - 14), max(0, width * progress - 7)))
                }
            }
            .frame(width: width, height: 18)
            .frame(width: geometry.size.width, height: 18, alignment: .leading)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverX = model.range == nil ? nil : location.x
                    if !dragging {
                        let fraction = StreamTimelinePosition.fraction(at: location.x, width: geometry.size.width)
                        model.requestHover(at: fraction * duration)
                    }
                case .ended: hoverX = nil; model.requestHover(at: nil)
                }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard let range = model.range else { return }
                if !dragging { model.requestHover(at: nil); model.beginScrubbing(); NSApp.keyWindow?.makeFirstResponder(nil); dragging = true }
                hoverX = value.location.x
                model.position = StreamTimelinePosition.fraction(at: value.location.x, width: geometry.size.width) * range.duration
            }.onEnded { _ in
                guard dragging else { return }
                dragging = false
                model.seek(to: model.position)
            })
            .overlay(alignment: .topLeading) {
                if let hoverX, let range = model.range {
                    let fraction = StreamTimelinePosition.fraction(at: hoverX, width: geometry.size.width)
                    let date = range.date(at: fraction * range.duration)
                    let time = StreamClipTimestamp.display(date, dateFormat: dateFormat, in: range)
                    let isUnavailable = model.unavailable.contains { $0.contains(date) }
                    let message = isUnavailable ? "\(time) - Unavailable" : time
                    let hasImage = model.hoverImage != nil && !dragging
                    let bubbleWidth = max(hasImage ? 160 : 0, (message as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width + 14)
                    let half = min(geometry.size.width / 2, bubbleWidth / 2)
                    let x = min(geometry.size.width - half, max(half, hoverX))
                    VStack(spacing: 0) {
                        if hasImage, let image = model.hoverImage {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                .frame(width: 160, height: 90).background(.black)
                        }
                        Text(message).font(.system(size: 11)).monospacedDigit().fixedSize()
                            .foregroundStyle(isUnavailable ? Color.red : Color.primary)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                    }
                    .frame(width: bubbleWidth)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(0.14), lineWidth: 1) }
                    .position(x: x, y: hasImage ? -64 : -18)
                    .allowsHitTesting(false)
                }
            }
        }
        .onChange(of: model.range) { _, _ in hoverX = nil; model.requestHover(at: nil) }
        .onDisappear { model.requestHover(at: nil) }
        .accessibilityElement()
        .accessibilityLabel("Stream timeline")
        .accessibilityHint("Red sections indicate confirmed unavailable media.")
        .accessibilityValue(model.currentDate.map { StreamClipTimestamp.display($0, dateFormat: dateFormat, in: model.range) } ?? "Not loaded")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.seek(to: model.position + 1)
            case .decrement: model.seek(to: model.position - 1)
            @unknown default: break
            }
        }
    }
}

private struct StreamLoadingIndicator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .regular
        indicator.appearance = NSAppearance(named: .darkAqua)
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        return indicator
    }

    func updateNSView(_ view: NSProgressIndicator, context: Context) {}
}

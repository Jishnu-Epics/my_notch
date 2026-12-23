// Voice typing, coding assistants, small tools and the low-power light for MyNotch.
import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreAudio
import CoreServices
import IOKit.ps
import IOKit.pwr_mgt
import Speech
import SwiftUI

extension Notification.Name {
    static let voiceKey = Notification.Name("MyNotchVoiceKey")
    static let textKey = Notification.Name("MyNotchTextKey")
    static let powerChanged = Notification.Name("MyNotchPowerChanged")
    static let agentFiles = Notification.Name("MyNotchAgentFiles")
}

// MARK: - Voice typing (runs on this Mac only)

/// Owns the microphone. It exists only while you speak, so it uses nothing the rest of the time.
final class Recorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private let recognizer: SFSpeechRecognizer
    private var task: SFSpeechRecognitionTask?

    /// Fails if speech can't be recognized on this Mac without sending audio away.
    init?() {
        let choices = [Locale.current, Locale(identifier: "en-US")]
        var chosen: SFSpeechRecognizer?
        for locale in choices where chosen == nil {
            if let option = SFSpeechRecognizer(locale: locale), option.supportsOnDeviceRecognition { chosen = option }
        }
        guard let chosen else { return nil }
        recognizer = chosen
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
    }

    /// onText gets the words, whether this phrase is complete, and whether everything is complete.
    func start(onText: @escaping @Sendable (String, Bool, Bool) -> Void,
               onError: @escaping @Sendable (String) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MyNotch", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found"])
        }
        let request = self.request
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in request.append(buffer) }
        task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                onText(result.bestTranscription.formattedString,
                       result.speechRecognitionMetadata != nil, result.isFinal)
            }
            if let error { onError(error.localizedDescription) }
        }
        engine.prepare()
        try engine.start()
    }

    func stopListening() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()
    }

    func discard() { task?.cancel(); task = nil }
}

func askForSpeech() async -> Bool {
    await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
        SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
    }
}

/// Types text into the app in front, a few letters at a time.
func typeText(_ text: String) {
    DispatchQueue.global(qos: .userInitiated).async {
        let source = CGEventSource(stateID: .privateState)
        var piece = ""
        func flush() {
            guard !piece.isEmpty else { return }
            let units = Array(piece.utf16)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                event?.flags = []
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event?.post(tap: .cghidEventTap)
            }
            piece = ""
            usleep(4000)
        }
        for letter in text {
            if piece.utf16.count + String(letter).utf16.count > 16 { flush() }
            piece.append(letter)
        }
        flush()
    }
}

@MainActor
final class VoiceModel: ObservableObject {
    enum Phase { case idle, starting, listening, finishing }

    @Published var phase = Phase.idle
    @Published var text = ""
    @Published var message = ""
    /// Called when there is something you need to read.
    var onProblem: (() -> Void)?

    private var recorder: Recorder?
    private var finished = ""
    private var session = 0
    private var askedToType = false
    /// Set while you record a client note instead of typing into an app.
    private(set) var client: String?

    var isActive: Bool { phase != .idle }

    func toggle(noteFor name: String? = nil) {
        switch phase {
        case .idle:
            client = name
            start()
        case .listening: stop()
        case .starting, .finishing: break
        }
    }

    private func start() {
        phase = .starting
        text = ""; finished = ""; message = ""
        session += 1
        let mine = session
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                fail("Allow the microphone for MyNotch in Settings, Privacy & Security.")
                return
            }
            guard await askForSpeech() else {
                fail("Allow Speech Recognition for MyNotch in Settings, Privacy & Security.")
                return
            }
            if client == nil && !AXIsProcessTrusted() && !askedToType {
                askedToType = true
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
            guard mine == session else { return } // cancelled while waiting for permission
            guard let fresh = Recorder() else {
                fail("Turn on Dictation in Settings, Keyboard, then try again.")
                return
            }
            recorder = fresh
            do {
                try fresh.start(onText: { [weak self] words, phraseDone, allDone in
                    DispatchQueue.main.async { self?.heard(words, phraseDone, allDone, mine) }
                }, onError: { [weak self] problem in
                    DispatchQueue.main.async { self?.stopped(problem, mine) }
                })
                phase = .listening
            } catch {
                fail(error.localizedDescription)
                return
            }
            // Never leave the microphone on by accident.
            try? await Task.sleep(nanoseconds: client == nil ? 180_000_000_000 : 900_000_000_000)
            if mine == session && phase == .listening { stop() }
        }
    }

    private func heard(_ words: String, _ phraseDone: Bool, _ allDone: Bool, _ number: Int) {
        guard number == session, phase != .idle else { return }
        // The recognizer may start again from nothing after each pause, so keep finished phrases.
        if !finished.isEmpty && words.hasPrefix(finished) { finished = "" }
        let repeated = !words.isEmpty && finished.hasSuffix(words)
        let whole = repeated || words.isEmpty ? finished : join(finished, words)
        text = whole
        if phraseDone { finished = whole }
        if allDone { deliver() }
    }

    private func join(_ first: String, _ second: String) -> String {
        first.isEmpty ? second : first + " " + second
    }

    private func stopped(_ problem: String, _ number: Int) {
        guard number == session, phase != .idle else { return }
        if text.isEmpty && phase != .finishing { fail(problem) } else { deliver() }
    }

    /// Turns the microphone off and throws the words away.
    func cancel() {
        guard isActive else { return }
        close()
        text = ""
        message = "Stopped because the Mac was locked."
    }

    private func stop() {
        phase = .finishing
        recorder?.stopListening()
        let mine = session
        Task {
            // Usually the last words arrive sooner than this.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if mine == session && phase == .finishing { deliver() }
        }
    }

    private func close() {
        if phase == .listening || phase == .starting { recorder?.stopListening() }
        recorder?.discard()
        recorder = nil
        phase = .idle
        session += 1
    }

    private func fail(_ reason: String) {
        close()
        message = reason
        onProblem?()
    }

    private func deliver() {
        close()
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            message = "I didn't hear any words."
            return
        }
        if let client {
            message = saveClientNote(words, client: client) != nil ? "Saved" : "Couldn't save the note. The words are in the clipboard."
            if message != "Saved" {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(words, forType: .string)
            }
            return
        }
        if AXIsProcessTrusted() && !IsSecureEventInputEnabled() {
            typeText(words + " ")
            message = "Typed"
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(words, forType: .string)
            message = "Copied. Press Command + V to paste. To type directly, allow MyNotch in Settings, Privacy & Security, Accessibility."
            onProblem?()
        }
    }
}

/// Control + Option + V (voice) and T (text from the screen), from any app.
/// These need no permission and cannot see other keys.
func registerKeys() {
    var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var id = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                          MemoryLayout<EventHotKeyID>.size, nil, &id)
        NotificationCenter.default.post(name: id.id == 2 ? .textKey : .voiceKey, object: nil)
        return noErr
    }, 1, &kind, nil, nil)
    for (number, code) in [(UInt32(1), kVK_ANSI_V), (UInt32(2), kVK_ANSI_T)] {
        var key: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x4D4E_4F54), id: number)
        RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &key)
    }
}

// MARK: - Claude Code and Codex

struct AgentSession: Identifiable, Equatable, Sendable {
    enum Tool: String, Sendable { case claude = "Claude Code", codex = "Codex" }
    enum Status: Equatable, Sendable {
        case thinking
        case using(String)
        case waiting
        case done
        case stopped
    }
    let id: String
    let tool: Tool
    let project: String
    var status: Status
    let updated: Date

    var isWorking: Bool {
        switch status {
        case .thinking, .using: return true
        default: return false
        }
    }
}

/// Reads the end of the session files that Claude Code and Codex save on this Mac.
/// It only reads. Nothing is changed or sent anywhere.
enum AgentReader {
    static var folders: [String] {
        let home = NSHomeDirectory()
        return [home + "/.claude/projects", home + "/.codex/sessions"]
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    static func recent() -> [AgentSession] {
        var found: [AgentSession] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        for folder in folders {
            guard let files = FileManager.default.enumerator(at: URL(fileURLWithPath: folder),
                                                             includingPropertiesForKeys: keys) else { continue }
            for case let file as URL in files where file.pathExtension == "jsonl" {
                guard let date = try? file.resourceValues(forKeys: Set(keys)).contentModificationDate,
                      date.timeIntervalSinceNow > -1800 else { continue }
                if let session = read(file.path) { found.append(session) }
            }
        }
        return found
    }

    static func read(_ path: String) -> AgentSession? {
        let name = (path as NSString).lastPathComponent
        guard path.hasSuffix(".jsonl"), !name.hasPrefix("agent-"), !path.contains("/subagents/"),
              let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        let start = size > 100_000 ? size - 100_000 : 0
        try? file.seek(toOffset: start)
        guard let data = try? file.readToEnd() else { return nil }
        let isClaude = path.contains("/.claude/")
        var status: AgentSession.Status?
        var folder: String?
        // Read backwards: the newest line that means something gives the status.
        for line in data.split(separator: 10).reversed() {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            let inner = entry["payload"] as? [String: Any]
            if folder == nil { folder = entry["cwd"] as? String ?? inner?["cwd"] as? String }
            if status == nil { status = isClaude ? claude(entry) : codex(entry, inner) }
            if status != nil && folder != nil { break }
        }
        guard let status else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let project = folder.map { ($0 as NSString).lastPathComponent } ?? "Session"
        return AgentSession(id: path, tool: isClaude ? .claude : .codex, project: project,
                            status: status, updated: date ?? Date())
    }

    private static func claude(_ entry: [String: Any]) -> AgentSession.Status? {
        guard entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
              let kind = entry["type"] as? String, kind == "assistant" || kind == "user",
              let message = entry["message"] as? [String: Any] else { return nil }
        let blocks = message["content"] as? [[String: Any]] ?? []
        if kind == "user" {
            let words = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined()
            return words.hasPrefix("[Request interrupted") ? .stopped : .thinking
        }
        if let use = blocks.last(where: { $0["type"] as? String == "tool_use" }) {
            let name = use["name"] as? String ?? "a tool"
            return name == "AskUserQuestion" || name == "ExitPlanMode" ? .waiting : .using(name)
        }
        let reason = message["stop_reason"] as? String
        return reason == "end_turn" || reason == "stop_sequence" ? .done : .thinking
    }

    private static func codex(_ entry: [String: Any], _ inner: [String: Any]?) -> AgentSession.Status? {
        guard let kind = inner?["type"] as? String else { return nil }
        switch kind {
        case "task_complete", "turn_complete": return .done
        case "turn_aborted": return .stopped
        case "task_started", "turn_started", "user_message", "reasoning", "agent_reasoning",
             "function_call_output", "custom_tool_call_output": return .thinking
        case "function_call", "custom_tool_call", "local_shell_call":
            return .using(inner?["name"] as? String ?? "a command")
        default: return nil
        }
    }
}

private func postSessions(_ found: [AgentSession]) {
    guard !found.isEmpty else { return }
    DispatchQueue.main.async {
        NotificationCenter.default.post(name: .agentFiles, object: nil, userInfo: ["sessions": found])
    }
}

private let agentCallback: FSEventStreamCallback = { _, _, _, paths, _, _ in
    let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
    postSessions(Set(list).compactMap { AgentReader.read($0) })
}

@MainActor
final class AgentModel: NSObject, ObservableObject {
    @Published var sessions: [AgentSession] = []
    @Published var isWorking = false
    /// true: needs you. false: finished.
    var onSignal: ((Bool) -> Void)?

    private var watched: [String] = []
    private var stream: FSEventStreamRef?
    private var checker: Timer?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(filesChanged(_:)),
                                               name: .agentFiles, object: nil)
        watch()
    }

    /// macOS tells us when a session file changes, so nothing runs in between.
    func watch() {
        let folders = AgentReader.folders
        guard folders != watched else { return }
        watched = folders
        if let old = stream {
            FSEventStreamStop(old)
            FSEventStreamInvalidate(old)
            FSEventStreamRelease(old)
            stream = nil
        }
        guard !folders.isEmpty else { return }
        let queue = DispatchQueue(label: "mynotch.agents", qos: .utility)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        stream = FSEventStreamCreate(nil, agentCallback, nil, folders as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 3, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
        queue.async { postSessions(AgentReader.recent()) }
    }

    @objc private func filesChanged(_ note: Notification) {
        guard let found = note.userInfo?["sessions"] as? [AgentSession] else { return }
        var list = sessions
        for new in found {
            let old = list.first { $0.id == new.id }
            list.removeAll { $0.id == new.id }
            list.append(new)
            let wasBusy = old?.isWorking == true || old?.status == .waiting
            if wasBusy && new.status == .done { onSignal?(false) }
            if old?.isWorking == true && new.status == .waiting { onSignal?(true) }
        }
        update(list)
    }

    private func update(_ list: [AgentSession]) {
        let kept = list.filter { $0.updated.timeIntervalSinceNow > -1800 }.sorted { $0.updated > $1.updated }
        if kept != sessions { sessions = kept }
        let busy = kept.contains { $0.isWorking }
        if busy != isWorking { isWorking = busy }
        if busy && checker == nil {
            checker = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.checkQuiet() }
            }
            checker?.tolerance = 2
        } else if !busy {
            checker?.invalidate()
            checker = nil
        }
    }

    /// A tool that stays quiet may be waiting for your approval, or may just be slow.
    private func checkQuiet() {
        var list = sessions
        for index in list.indices {
            let quiet = -list[index].updated.timeIntervalSinceNow
            if case .using = list[index].status, quiet > 25 {
                list[index].status = .waiting
                onSignal?(true)
            } else if list[index].status == .thinking, quiet > 300 {
                list[index].status = .stopped
            }
        }
        update(list)
    }
}

// MARK: - Small tools

@MainActor
final class ToolsModel: ObservableObject {
    @Published var note = UserDefaults.standard.string(forKey: "note") ?? "" {
        didSet { UserDefaults.standard.set(note, forKey: "note") }
    }
    @Published var keepAwake = false
    @Published var cpu = 0
    @Published var memory = 0
    @Published var freeSpace = ""
    private var assertion = IOPMAssertionID(0)
    private var meter: Timer?
    private var lastTicks: [UInt32] = []

    func toggleAwake() {
        if keepAwake {
            IOPMAssertionRelease(assertion)
            keepAwake = false
        } else {
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "MyNotch keep awake" as CFString, &assertion)
            keepAwake = result == kIOReturnSuccess
        }
    }

    /// Measures only while the Tools tab is on screen.
    func startMeter() {
        lastTicks = []
        measure()
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            freeSpace = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        }
        meter?.invalidate()
        meter = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.measure() }
        }
    }

    func stopMeter() { meter?.invalidate(); meter = nil }

    private func measure() {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var load = host_cpu_load_info()
        var loadCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let loadResult = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(loadCount)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &loadCount)
            }
        }
        if loadResult == KERN_SUCCESS {
            let now = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]
            if lastTicks.count == 4 {
                let change = (0..<4).map { Double(now[$0] &- lastTicks[$0]) }
                let total = change.reduce(0, +)
                // Order: user, system, idle, nice.
                if total > 0 { cpu = Int((1 - change[2] / total) * 100) }
            }
            lastTicks = now
        }

        var info = vm_statistics64()
        var infoCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let infoResult = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &infoCount)
            }
        }
        if infoResult == KERN_SUCCESS {
            let pages = Double(info.active_count) + Double(info.wire_count) + Double(info.compressor_page_count)
            let used = pages * Double(sysconf(_SC_PAGESIZE))
            memory = Int(used / Double(ProcessInfo.processInfo.physicalMemory) * 100)
        }
    }
}

// MARK: - System events (used instead of checking again and again)

/// Tells us when the Mac starts or stops playing any sound.
@MainActor
final class SoundWatcher {
    private(set) var isPlaying = false
    var onChange: (() -> Void)?
    private var listening = Set<AudioObjectID>()

    init() {
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.check() }
        }
        check()
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func check() {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var output = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &output, 0, nil, &size, &device)
        var running = UInt32(0)
        if device != 0 {
            var state = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(device, &state, 0, nil, &size, &running)
            if listening.insert(device).inserted {
                AudioObjectAddPropertyListenerBlock(device, &state, .main) { [weak self] _, _ in
                    guard let self else { return }
                    MainActor.assumeIsolated { self.check() }
                }
            }
        }
        if (running != 0) != isPlaying {
            isPlaying = running != 0
            onChange?()
        }
    }
}

/// macOS tells us when the charger or battery level changes.
func watchPower() {
    guard let source = IOPSNotificationCreateRunLoopSource({ _ in
        NotificationCenter.default.post(name: .powerChanged, object: nil)
    }, nil)?.takeRetainedValue() else { return }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
}

// MARK: - Animations drawn by macOS itself, so MyNotch does no work per frame

private let gentleRate = CAFrameRateRange(minimum: 8, maximum: 20, preferred: 15)

@MainActor
var stillAnimations: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled
}

/// The glowing line around the notch.
final class LightLayerView: NSView {
    private let paint = CAGradientLayer()
    private let line = CALayer()
    private var strokes: [CAShapeLayer] = []
    private var shown: (lit: Bool, colors: [RGB], size: CGSize, fast: Bool, still: Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (width, strength) in [(26.0, 0.07), (16.0, 0.12), (9.0, 0.22), (3.0, 1.0)] {
            let stroke = CAShapeLayer()
            stroke.fillColor = nil
            stroke.strokeColor = CGColor(gray: 1, alpha: CGFloat(strength))
            stroke.lineWidth = CGFloat(width)
            strokes.append(stroke)
            line.addSublayer(stroke)
        }
        paint.startPoint = CGPoint(x: 0, y: 0.5)
        paint.endPoint = CGPoint(x: 1, y: 0.5)
        paint.opacity = 0
        paint.isHidden = true
        paint.mask = line
        layer?.addSublayer(paint)
    }

    required init?(coder: NSCoder) { return nil }

    func update(lit: Bool, colors: [RGB], size: CGSize, radius: CGFloat, fast: Bool, scale: CGFloat) {
        let still = stillAnimations
        let old = shown
        let sameFrame = paint.frame == bounds
        if let old, old.lit == lit, old.colors == colors, old.size == size,
           old.fast == fast, old.still == still, sameFrame { return }
        shown = (lit, colors, size, fast, still)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint.frame = bounds
        line.frame = bounds
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
        let path = NotchLine(width: size.width, height: size.height, radius: radius).path(in: bounds).cgPath
            .copy(using: &flip)
        for stroke in strokes {
            stroke.frame = bounds
            stroke.contentsScale = scale
            if lit, old?.lit == true, sameFrame, let before = stroke.path, before != path {
                let move = CABasicAnimation(keyPath: "path")
                move.fromValue = before
                move.duration = 0.3
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                stroke.add(move, forKey: "move")
            }
            stroke.path = path
        }
        CATransaction.commit()

        if old?.lit != lit { fade(to: lit) }
        guard lit else { return }
        if old?.lit != true || old?.colors != colors || old?.fast != fast || old?.still != still {
            paintColors(colors, fast: fast, still: still)
        }
    }

    private func fade(to lit: Bool) {
        if lit { paint.isHidden = false }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.6)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shown?.lit == false else { return }
                // Hidden and without animations, the light costs nothing.
                self.paint.removeAllAnimations()
                self.paint.isHidden = true
            }
        }
        paint.opacity = lit ? 1 : 0
        CATransaction.commit()
    }

    private func paintColors(_ colors: [RGB], fast: Bool, still: Bool) {
        let steps = 12
        let frames = (0...steps).map { step in Self.row(colors, shift: Double(step) / Double(steps)) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint.colors = frames[0]
        CATransaction.commit()
        paint.removeAnimation(forKey: "drift")
        line.removeAnimation(forKey: "pulse")
        guard !still else { return }
        // The light moves for about 18 seconds when a song starts, then glows steadily.
        // A still picture costs macOS almost nothing to keep on screen.
        let drift = CAKeyframeAnimation(keyPath: "colors")
        drift.values = frames
        drift.duration = 9
        drift.repeatCount = 2
        drift.preferredFrameRateRange = gentleRate
        paint.add(drift, forKey: "drift")
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.5
        pulse.duration = fast ? 0.6 : 1.4
        pulse.autoreverses = true
        pulse.repeatCount = fast ? .infinity : 6
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.preferredFrameRateRange = gentleRate
        line.add(pulse, forKey: "pulse")
    }

    /// One row of colors, fading out towards the corners of the screen.
    private static func row(_ colors: [RGB], shift: Double) -> [CGColor] {
        (0...12).map { index in
            let place = Double(index) / 12
            let spot = (place + shift).truncatingRemainder(dividingBy: 1) * Double(colors.count)
            let first = colors[Int(spot) % colors.count]
            let second = colors[(Int(spot) + 1) % colors.count]
            let mix = first + (second - first) * (spot - spot.rounded(.down))
            let alpha = 1 - 0.9 * pow(abs(2 * place - 1), 1.4)
            return CGColor(srgbRed: CGFloat(mix.x), green: CGFloat(mix.y), blue: CGFloat(mix.z), alpha: CGFloat(alpha))
        }
    }
}

/// Moving bars while a song plays. They are an animation, not the real sound.
struct WaveView: NSViewRepresentable {
    let playing: Bool

    func makeNSView(context: Context) -> WaveLayerView { WaveLayerView(frame: .zero) }
    func updateNSView(_ view: WaveLayerView, context: Context) { view.playing = playing }
}

final class WaveLayerView: NSView {
    private var bars: [CALayer] = []
    var playing = false { didSet { if playing != oldValue { animate() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for _ in 0..<5 {
            let bar = CALayer()
            bar.backgroundColor = NSColor.systemGreen.cgColor
            bars.append(bar)
            layer?.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { return nil }

    override func layout() {
        super.layout()
        let gap: CGFloat = 2
        let width = max(1, (bounds.width - gap * 4) / 5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            bar.position = CGPoint(x: width / 2 + CGFloat(index) * (width + gap), y: bounds.midY)
            bar.cornerRadius = width / 2
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animate()
    }

    private func animate() {
        let moving = playing && !stillAnimations && window != nil
        let heights: [[Double]] = [[0.3, 0.8, 0.45, 1, 0.3], [0.7, 0.35, 1, 0.5, 0.7], [0.5, 1, 0.3, 0.75, 0.5],
                                   [0.9, 0.4, 0.7, 0.3, 0.9], [0.4, 0.7, 0.3, 0.9, 0.4]]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.removeAllAnimations()
            bar.transform = CATransform3DMakeScale(1, playing ? CGFloat(heights[index][1]) : 0.15, 1)
            guard moving else { continue }
            let bounce = CAKeyframeAnimation(keyPath: "transform.scale.y")
            bounce.values = heights[index]
            bounce.duration = 1.1 + Double(index) * 0.17
            bounce.calculationMode = .cubic
            bounce.repeatCount = .infinity
            bounce.preferredFrameRateRange = gentleRate
            bar.add(bounce, forKey: "bounce")
        }
        CATransaction.commit()
    }
}

/// One line of text that scrolls sideways when it is too long.
struct ScrollingText: NSViewRepresentable {
    let text: String
    let size: CGFloat
    let weight: NSFont.Weight
    let isBright: Bool

    func makeNSView(context: Context) -> ScrollingTextView { ScrollingTextView(frame: .zero) }
    func updateNSView(_ view: ScrollingTextView, context: Context) {
        view.show(text, font: .systemFont(ofSize: size, weight: weight),
                  color: NSColor(white: 1, alpha: isBright ? 1 : 0.55))
    }
}

final class ScrollingTextView: NSView {
    private let track = CALayer()
    private let copies = [CATextLayer(), CATextLayer()]
    private var content = NSAttributedString()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(track)
        for copy in copies { track.addSublayer(copy) }
    }

    required init?(coder: NSCoder) { return nil }

    func show(_ text: String, font: NSFont, color: NSColor) {
        let fresh = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        guard fresh != content else { return }
        content = fresh
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(text)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let length = ceil(content.size().width) + 2
        let loop = length + 36
        let scrolls = length > bounds.width && !stillAnimations && window != nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.removeAllAnimations()
        track.frame = bounds
        for (index, copy) in copies.enumerated() {
            copy.string = content
            copy.contentsScale = window?.backingScaleFactor ?? 2
            copy.isHidden = index == 1 && !scrolls
            copy.truncationMode = scrolls ? .none : .end
            copy.frame = CGRect(x: CGFloat(index) * loop, y: 0,
                                width: scrolls ? length : max(bounds.width, 1), height: bounds.height)
        }
        if scrolls {
            // Waits two seconds, then moves one full length.
            let time = 2 + Double(loop) / 28
            let move = CAKeyframeAnimation(keyPath: "transform.translation.x")
            move.values = [0, 0, -Double(loop)]
            move.keyTimes = [0, NSNumber(value: 2 / time), 1]
            move.duration = time
            move.repeatCount = .infinity
            move.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            track.add(move, forKey: "scroll")
        }
        CATransaction.commit()
    }
}

// MARK: - Lock screen

/// Puts a window on the lock screen. macOS has no public way to do this, so it uses private functions
/// that a macOS update could change. If they are missing, nothing happens.
@MainActor
enum LockScreenSpace {
    private typealias Connect = @convention(c) () -> Int32
    private typealias Create = @convention(c) (Int32, Int32, Int) -> Int32
    private typealias SetLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias Show = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindows = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32

    private static let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static var connection: Int32 = 0
    private static var space: Int32 = 0

    private static func find<T>(_ name: String, as type: T.Type) -> T? {
        guard let library, let symbol = dlsym(library, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    @discardableResult
    static func add(_ window: NSWindow) -> Bool {
        guard let addWindows = find("SLSSpaceAddWindowsAndRemoveFromSpaces", as: AddWindows.self),
              window.windowNumber > 0 else { return false }
        if space == 0 {
            guard let connect = find("SLSMainConnectionID", as: Connect.self),
                  let create = find("SLSSpaceCreate", as: Create.self),
                  let setLevel = find("SLSSpaceSetAbsoluteLevel", as: SetLevel.self),
                  let show = find("SLSShowSpaces", as: Show.self) else { return false }
            connection = connect()
            space = create(connection, 1, 0)
            guard space != 0 else { return false }
            _ = setLevel(connection, space, 400) // the level macOS uses for notifications on the lock screen
            _ = show(connection, [NSNumber(value: space)] as CFArray)
        }
        _ = addWindows(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        return true
    }
}

/// Shown while the Mac is locked: only the song, the timer or the battery. Never tasks, notes or clients.
struct LockView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var music: MusicModel
    @ObservedObject var countdown: CountdownModel
    @ObservedObject var battery: BatteryModel
    static let wing: CGFloat = 58
    static let line: CGFloat = 26

    init(state: NotchState) {
        self.state = state
        self.music = state.music
        self.countdown = state.countdown
        self.battery = state.battery
    }

    var body: some View {
        let width = state.notch.width + Self.wing * 2
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    left.frame(width: Self.wing)
                    Spacer(minLength: 0)
                    right.frame(width: Self.wing)
                }
                .frame(height: state.notch.height)
                if music.isPlaying {
                    ScrollingText(text: music.artist.isEmpty ? music.title : music.title + "  ·  " + music.artist,
                                  size: 12, weight: .medium, isBright: true)
                        .frame(width: width - 40, height: 16)
                        .frame(height: Self.line, alignment: .top)
                }
            }
            .frame(width: width)
            .background(Color.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14))
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var left: some View {
        if music.isPlaying {
            CoverView(music: music, height: 22, wide: false)
        } else {
            Image(systemName: battery.symbol).foregroundStyle(battery.charging ? Color.green : Color.white)
        }
    }

    @ViewBuilder private var right: some View {
        if countdown.isActive {
            Text(countdown.label).monospacedDigit().foregroundStyle(.orange)
        } else if music.isPlaying {
            WaveView(playing: true).frame(width: 22, height: 14)
        } else {
            Text("\(battery.percent)%").monospacedDigit()
        }
    }
}

final class LockHost: NSHostingView<LockView> {
    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }
}

// MARK: - Tabs

enum NotchTab: String, CaseIterable, Identifiable {
    case home, today, trends, clients, assistants, tools
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "music.note.house"
        case .today: return "checklist"
        case .trends: return "flame"
        case .clients: return "person.2"
        case .assistants: return "mic"
        case .tools: return "square.grid.2x2"
        }
    }
    var label: String {
        switch self {
        case .home: return "Music and time"
        case .today: return "To do and meetings"
        case .trends: return "Trending searches"
        case .clients: return "Clients"
        case .assistants: return "Voice and assistants"
        case .tools: return "Tools"
        }
    }
}

struct AgentsView: View {
    @ObservedObject var agents: AgentModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Coding assistants").font(.system(size: 12, weight: .semibold))
            if agents.sessions.isEmpty {
                Text("Start Claude Code or Codex on this Mac and it will show here.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(agents.sessions.prefix(3)) { session in
                HStack(spacing: 8) {
                    Circle().fill(color(session.status)).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.project).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text(session.tool.rawValue).font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(words(session.status)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(_ status: AgentSession.Status) -> Color {
        switch status {
        case .thinking, .using: return .cyan
        case .waiting: return .orange
        case .done: return .green
        case .stopped: return .gray
        }
    }

    private func words(_ status: AgentSession.Status) -> String {
        switch status {
        case .thinking: return "Thinking"
        case .using(let name): return "Using \(name)"
        case .waiting: return "May need you"
        case .done: return "Finished"
        case .stopped: return "Stopped"
        }
    }
}

struct VoiceView: View {
    @ObservedObject var voice: VoiceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Button { voice.toggle() } label: {
                    Image(systemName: voice.phase == .listening ? "stop.fill" : "mic.fill")
                        .font(.system(size: 15))
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(voice.isActive ? Color.red : Color.white.opacity(0.16)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voice.phase == .listening ? "Stop voice typing" : "Start voice typing")
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Text("Control + Option + V").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            Text(detail)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(5).truncationMode(.head)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        switch voice.phase {
        case .idle: return "Voice typing"
        case .starting: return "Starting"
        case .listening: return "Listening"
        case .finishing: return "Finishing"
        }
    }

    private var detail: String {
        if voice.isActive { return voice.text.isEmpty ? "Speak now. Press again to stop." : voice.text }
        return voice.message.isEmpty ? "Click where you want the words, press the keys, and speak." : voice.message
    }
}

struct NoteView: View {
    @ObservedObject var tools: ToolsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Quick note").font(.system(size: 12, weight: .semibold))
            TextEditor(text: $tools.note)
                .font(.system(size: 12))
                .scrollContentBackground(.hidden)
        }
    }
}

struct ToolsView: View {
    @ObservedObject var tools: ToolsModel
    @ObservedObject var light: LightModel
    @ObservedObject var screenText: ScreenTextModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("cpu", "Processor", "\(tools.cpu)%")
            row("memorychip", "Memory", "\(tools.memory)%")
            row("internaldrive", "Free space", tools.freeSpace)
            Spacer(minLength: 0)
            Button { screenText.start() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.viewfinder")
                    Text(screenText.message.isEmpty ? "Copy text from screen" : screenText.message).lineLimit(2)
                }
                .font(.system(size: 11, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.14)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Control + Option + T")
            HStack(spacing: 6) {
                toggle(tools.keepAwake ? "cup.and.saucer.fill" : "cup.and.saucer", "Keep awake", tools.keepAwake) {
                    tools.toggleAwake()
                }
                toggle(light.isOn ? "lightbulb.fill" : "lightbulb", "Light", light.isOn) { light.isOn.toggle() }
            }
        }
        .onAppear { tools.startMeter() }
        .onDisappear { tools.stopMeter() }
    }

    private func toggle(_ icon: String, _ name: String, _ isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(name).lineLimit(1)
            }
            .font(.system(size: 11, weight: .medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(Capsule().fill(isOn ? Color.orange.opacity(0.7) : Color.white.opacity(0.14)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func row(_ icon: String, _ name: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary)
            Text(name)
            Spacer(minLength: 4)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
    }
}

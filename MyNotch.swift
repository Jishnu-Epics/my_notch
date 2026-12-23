// MyNotch: a small free notch app for MacBooks. Needs macOS 14 or later.
import AppKit
import Combine
import EventKit
import IOKit.ps
import ServiceManagement
import SwiftUI

// MARK: - Music (Spotify and Apple Music)

/// Runs osascript and waits for its answer. Returns nil if it fails.
func osascript(_ arguments: [String], showErrors: Bool = false) -> String? {
    let task = Process()
    let out = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    task.arguments = arguments
    task.standardOutput = out
    if !showErrors { task.standardError = FileHandle.nullDevice }
    do { try task.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { return nil }
    return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Runs a script in the background so the notch never freezes.
func runScript(_ arguments: [String]) async -> String? {
    await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
            done.resume(returning: osascript(arguments))
        }
    }
}

/// What macOS says is playing in any app, such as YouTube in Chrome.
/// This uses a private part of macOS, so a macOS update could break it.
struct SystemSong: Decodable {
    var bundle: String?
    var parent: String?
    var title: String?
    var artist: String?
    var rate: Double?
    var elapsed: Double?
    var duration: Double?
    var stamp: Double?

    private static let start = """
    ObjC.import('Foundation');
    $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
    const request = $.NSClassFromString('MRNowPlayingRequest');
    const item = request.localNowPlayingItem;
    const info = item.nowPlayingInfo;
    const raw = function (key) { return info.valueForKey('kMRMediaRemoteNowPlayingInfo' + key); };
    const get = function (key) { try { return ObjC.unwrap(raw(key)); } catch (e) { return undefined; } };

    """

    static let arguments = ["-l", "JavaScript", "-e", start + """
    function run() {
        const client = request.localNowPlayingPlayerPath.client;
        let parent, stamp;
        try { parent = ObjC.unwrap(client.parentApplicationBundleIdentifier); } catch (e) {}
        try { stamp = Number(raw('Timestamp').timeIntervalSince1970); } catch (e) {}
        return JSON.stringify({
            bundle: ObjC.unwrap(client.bundleIdentifier), parent: parent,
            title: get('Title'), artist: get('Artist'), rate: get('PlaybackRate'),
            elapsed: get('ElapsedTime'), duration: get('Duration'), stamp: stamp
        });
    }
    """]

    /// The cover picture, as base64 text. Many browsers leave this out.
    static let artworkArguments = ["-l", "JavaScript", "-e", start + """
    function run() {
        return ObjC.unwrap(raw('ArtworkData').base64EncodedStringWithOptions(0));
    }
    """]

    static func read() async -> SystemSong? {
        guard let text = await runScript(arguments),
              let song = try? JSONDecoder().decode(SystemSong.self, from: Data(text.utf8)),
              let title = song.title, !title.isEmpty else { return nil }
        return song
    }

    var app: String { parent ?? bundle ?? "" }
}

/// Finds the picture for the YouTube video that Chrome is playing.
/// macOS asks once whether MyNotch may control Chrome. It only reads YouTube tab addresses and titles.
func youTubePicture(title: String) async -> URL? {
    let script = """
    set gap to character id 9
    set found to ""
    tell application "Google Chrome"
        repeat with w in windows
            repeat with t in tabs of w
                set u to URL of t
                if u contains "youtube.com/watch" then set found to found & u & gap & (title of t) & linefeed
            end repeat
        end repeat
    end tell
    return found
    """
    guard let text = await runScript(["-e", script]) else { return nil }
    let rows = text.components(separatedBy: .newlines)
        .map { $0.components(separatedBy: "\t") }
        .filter { $0.count >= 2 }
    guard let row = rows.first(where: { $0[1].contains(title) }) ?? (rows.count == 1 ? rows.first : nil),
          let video = URLComponents(string: row[0])?.queryItems?.first(where: { $0.name == "v" })?.value,
          !video.isEmpty,
          video.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    else { return nil }
    return URL(string: "https://i.ytimg.com/vi/\(video)/mqdefault.jpg")
}

/// Controls whichever app is playing.
enum SystemCommand: Int {
    case toggle = 2, next = 4, previous = 5

    private static func function(_ name: String) -> UnsafeMutableRawPointer? {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let library = dlopen(path, RTLD_NOW) else { return nil }
        return dlsym(library, name)
    }

    func send() {
        typealias Send = @convention(c) (Int, AnyObject?) -> Bool
        guard let symbol = Self.function("MRMediaRemoteSendCommand") else { return }
        _ = unsafeBitCast(symbol, to: Send.self)(rawValue, nil)
    }

    static func seek(to seconds: Double) {
        typealias Seek = @convention(c) (Double) -> Void
        guard let symbol = function("MRMediaRemoteSetElapsedTime") else { return }
        unsafeBitCast(symbol, to: Seek.self)(seconds)
    }
}

enum Player: String {
    case spotify = "Spotify"
    case music = "Music"
    var bundleID: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}

@MainActor
final class MusicModel: NSObject, ObservableObject {
    @Published var title = ""
    @Published var artist = ""
    @Published var picture: NSImage? {
        didSet { colors = picture.flatMap { LightModel.colors(from: $0) } ?? LightModel.standard }
    }
    @Published var colors = LightModel.standard
    @Published var appIcon: NSImage?
    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published private var position: Double = 0
    @Published private var positionDate = Date()
    @Published private var rate: Double = 0

    private var app = ""
    private var pictureTries = 0
    private var findingPicture = false
    private var checking = false
    private var poll: Timer?
    private let sound = SoundWatcher()
    private var asleep = false
    var isOpen = false { didSet { if isOpen != oldValue { schedule() } } }

    override init() {
        super.init()
        let center = DistributedNotificationCenter.default()
        for name in ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"] {
            center.addObserver(self, selector: #selector(playerChanged), name: Notification.Name(name),
                               object: nil, suspensionBehavior: .deliverImmediately)
        }
        sound.onChange = { [weak self] in
            self?.refreshSoon()
            self?.schedule()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        refresh()
    }

    /// Checks often only while the notch is open. While it is closed and sound plays, it checks when the
    /// song should end, or every 15 seconds. Without sound it doesn't check at all.
    private func schedule() {
        poll?.invalidate()
        poll = nil
        guard !asleep, isOpen || sound.isPlaying else { return }
        var wait = 2.0
        if !isOpen {
            let left = isPlaying && duration > 0 ? duration - elapsed(at: Date()) + 1 : 15
            wait = min(max(left, 3), 15)
        }
        poll = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.refresh() }
        }
        poll?.tolerance = wait / 10
    }

    @objc private func screenSlept() { asleep = true; schedule() }
    @objc private func screenWoke() { asleep = false; refresh() }

    @objc private func playerChanged() { refreshSoon() }

    private func refreshSoon() {
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            refresh()
        }
    }

    func refresh() {
        guard !checking else { return }
        checking = true
        Task {
            show(await SystemSong.read())
            checking = false
            schedule()
        }
    }

    func elapsed(at now: Date) -> Double {
        let value = position + (isPlaying ? now.timeIntervalSince(positionDate) * rate : 0)
        return min(max(value, 0), max(duration, 0))
    }

    private func show(_ song: SystemSong?) {
        guard let song else {
            guard !title.isEmpty else { return }
            title = ""; artist = ""; picture = nil; appIcon = nil
            isPlaying = false; duration = 0; app = ""
            return
        }
        let newTitle = song.title ?? ""
        if newTitle != title || song.app != app {
            if song.app != app || appIcon == nil {
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: song.app)
                appIcon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
            }
            app = song.app
            title = newTitle
            picture = nil
            pictureTries = 0
        }
        let newArtist = song.artist ?? ""
        if newArtist != artist { artist = newArtist }
        let newRate = song.rate ?? 0
        if newRate != rate { rate = newRate }
        if (newRate > 0) != isPlaying { isPlaying = newRate > 0 }
        let newDuration = song.duration ?? 0
        if newDuration != duration { duration = newDuration }
        let newPosition = song.elapsed ?? 0
        let newDate = song.stamp.map { Date(timeIntervalSince1970: $0) } ?? Date()
        if newPosition != position || (song.stamp != nil && newDate != positionDate) {
            position = newPosition
            positionDate = newDate
        }
        findPicture()
    }

    private func findPicture() {
        guard picture == nil, !findingPicture, pictureTries < 3 else { return }
        pictureTries += 1
        findingPicture = true
        let wanted = title
        let source = app
        Task {
            let data = await Self.pictureData(title: wanted, app: source)
            findingPicture = false
            if let data, wanted == title, let image = NSImage(data: data) { picture = image }
        }
    }

    private static func pictureData(title: String, app: String) async -> Data? {
        if let text = await runScript(SystemSong.artworkArguments),
           let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters), !data.isEmpty {
            return data
        }
        var link: URL?
        if app == "com.google.Chrome" {
            link = await youTubePicture(title: title)
        } else if app == Player.spotify.bundleID, Player.spotify.isRunning {
            let script = "tell application \"Spotify\" to return artwork url of current track"
            link = await runScript(["-e", script]).flatMap { URL(string: $0) }
        }
        guard let link, link.scheme == "https" else { return nil }
        return try? await URLSession.shared.data(from: link).0
    }

    func playPause() {
        if title.isEmpty {
            // Nothing is loaded anywhere, so start Spotify if it is open, else Apple Music.
            let target: Player = Player.spotify.isRunning ? .spotify : .music
            Task {
                _ = await runScript(["-e", "tell application \"\(target.rawValue)\" to playpause"])
                refresh()
            }
            return
        }
        send(.toggle)
    }
    func next() { send(.next) }
    func previous() { send(.previous) }

    private func send(_ command: SystemCommand) {
        command.send()
        refreshSoon()
    }

    func seek(to fraction: Double) {
        guard duration > 0 else { return }
        let target = min(max(fraction, 0), 1) * duration
        SystemCommand.seek(to: target)
        position = target
        positionDate = Date()
        refreshSoon()
    }
}

// MARK: - Countdown timer

@MainActor
final class CountdownModel: ObservableObject {
    @Published var remaining: Int = 0
    @Published var isRunning = false
    var onFinish: (() -> Void)?
    private var endDate = Date()
    private var ticker: Timer?

    var isActive: Bool { remaining > 0 }
    var label: String { String(format: "%d:%02d", remaining / 60, remaining % 60) }

    func start(minutes: Int) { remaining = minutes * 60; resume() }

    func resume() {
        endDate = Date().addingTimeInterval(Double(remaining))
        isRunning = true
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.tick() }
        }
        ticker?.tolerance = 0.1
    }

    func pause() { ticker?.invalidate(); isRunning = false }
    func cancel() { pause(); remaining = 0 }

    private func tick() {
        let left = max(0, Int(endDate.timeIntervalSinceNow.rounded(.up)))
        if left != remaining { remaining = left }
        if left == 0 {
            cancel()
            NSSound(named: "Glass")?.play()
            onFinish?()
        }
    }
}

// MARK: - Calendar

struct EventRow: Identifiable {
    let id: String
    let title: String
    let time: String
    let color: Color
    let link: URL?
}

@MainActor
final class CalendarModel: ObservableObject {
    @Published var events: [EventRow] = []
    @Published var status = EKEventStore.authorizationStatus(for: .event)
    /// Called two minutes before a meeting.
    var onMeeting: (() -> Void)?
    private let store = EKEventStore()
    private var alarm: Timer?
    private var announced = ""
    private var changes: AnyCancellable?

    init() {
        changes = NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    /// Finds a video call link in the event.
    private static func link(in event: EKEvent) -> URL? {
        let text = [event.url?.absoluteString, event.location, event.notes].compactMap { $0 }.joined(separator: " ")
        let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com"]
        guard let finder = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for match in finder.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, url.scheme == "https", let host = url.host?.lowercased() else { continue }
            if hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return url }
        }
        return nil
    }

    /// One timer for the next meeting, so the calendar is not checked in between.
    private func setAlarm(_ event: EKEvent?) {
        alarm?.invalidate()
        var wait = 21_600.0 // look again in six hours if nothing is planned
        if let event, let start = event.startDate {
            let key = "\(event.eventIdentifier ?? "")\(start.timeIntervalSince1970)"
            let left = start.timeIntervalSinceNow
            if left <= 121 {
                if key != announced && left > -120 {
                    announced = key
                    onMeeting?()
                }
                wait = max(left, 0) + 180
            } else {
                wait = min(left - 120, wait)
            }
        }
        alarm = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.refresh() }
        }
        alarm?.tolerance = 1
    }

    func connect() {
        if status == .notDetermined {
            Task {
                _ = try? await store.requestFullAccessToEvents()
                refresh()
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    func refresh() {
        status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else { return }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(86_400), calendars: nil)
        let all = store.events(matching: predicate)
            .filter { !$0.isAllDay }
            .sorted { $0.startDate < $1.startDate }
        let found = all.prefix(2)
        var rows: [EventRow] = []
        for (index, event) in found.enumerated() {
            let color: Color = event.calendar.map { Color(nsColor: $0.color) } ?? Color.blue
            rows.append(EventRow(id: "\(index)-\(event.eventIdentifier ?? "")",
                                 title: event.title ?? "Untitled",
                                 time: event.startDate.formatted(date: .omitted, time: .shortened),
                                 color: color, link: Self.link(in: event)))
        }
        events = rows
        // A meeting that is already running must not hide the next one.
        setAlarm(all.first { $0.startDate.timeIntervalSinceNow > -120 })
    }
}

// MARK: - Weather (open-meteo.com: free, no account)

@MainActor
final class WeatherModel: ObservableObject {
    @Published var text = "–"
    @Published var symbol = "cloud"
    @Published var place = ""
    private var lastLoad = Date.distantPast

    /// Starts with the main city of the Mac's time zone. Change it from the menu bar icon.
    var city: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: "city") { return saved }
            let zone = TimeZone.current.identifier.components(separatedBy: "/").last ?? "London"
            return zone.replacingOccurrences(of: "_", with: " ")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "city")
            lastLoad = .distantPast
            refresh()
        }
    }

    private struct Places: Decodable {
        struct Item: Decodable { let name: String; let latitude: Double; let longitude: Double }
        let results: [Item]?
    }
    private struct Forecast: Decodable {
        struct Current: Decodable { let temperature_2m: Double; let weather_code: Int; let is_day: Int }
        let current: Current
    }

    func refresh() {
        guard Date().timeIntervalSince(lastLoad) > 900 else { return }
        lastLoad = Date()
        let wanted = city
        Task {
            do {
                try await load(wanted)
            } catch {
                text = "–"
                place = "No weather"
                lastLoad = .distantPast
            }
        }
    }

    private func load(_ wanted: String) async throws {
        var search = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        search.queryItems = [URLQueryItem(name: "name", value: wanted), URLQueryItem(name: "count", value: "1")]
        let (placeData, _) = try await URLSession.shared.data(from: search.url!)
        guard let spot = try JSONDecoder().decode(Places.self, from: placeData).results?.first else {
            text = "–"
            place = "City not found"
            return
        }
        let us = Locale.current.measurementSystem == .us
        var query = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        query.queryItems = [
            URLQueryItem(name: "latitude", value: String(spot.latitude)),
            URLQueryItem(name: "longitude", value: String(spot.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,is_day"),
            URLQueryItem(name: "temperature_unit", value: us ? "fahrenheit" : "celsius")
        ]
        let (data, _) = try await URLSession.shared.data(from: query.url!)
        let now = try JSONDecoder().decode(Forecast.self, from: data).current
        text = "\(Int(now.temperature_2m.rounded()))°"
        place = spot.name
        symbol = Self.icon(now.weather_code, day: now.is_day == 1)
    }

    private static func icon(_ code: Int, day: Bool) -> String {
        switch code {
        case 0, 1: return day ? "sun.max.fill" : "moon.stars.fill"
        case 2: return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...67, 80...82: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
}

// MARK: - Battery

@MainActor
final class BatteryModel: ObservableObject {
    @Published var percent = 0
    @Published var charging = false

    func refresh() {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        for source in list {
            guard let raw = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue(),
                  let details = raw as? [String: Any],
                  let level = details["Current Capacity"] as? Int,
                  let full = details["Max Capacity"] as? Int, full > 0 else { continue }
            let newPercent = level * 100 / full
            if newPercent != percent { percent = newPercent }
            let plugged = (details["Power Source State"] as? String) == "AC Power"
            if plugged != charging { charging = plugged }
            return
        }
    }

    var symbol: String {
        if charging { return "battery.100percent.bolt" }
        switch percent {
        case 88...: return "battery.100percent"
        case 63..<88: return "battery.75percent"
        case 38..<63: return "battery.50percent"
        case 13..<38: return "battery.25percent"
        default: return "battery.0percent"
        }
    }
}

// MARK: - Notch light

typealias RGB = SIMD3<Double>

@MainActor
final class LightModel: ObservableObject {
    /// Used until a song picture is found.
    static let standard = [RGB(0.45, 0.35, 1.0), RGB(0.15, 0.75, 1.0), RGB(1.0, 0.35, 0.7)]

    @Published var isOn = UserDefaults.standard.object(forKey: "light") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isOn, forKey: "light") }
    }
    @Published var flash: RGB?
    private var flashNumber = 0

    /// Lights up in one color for a few seconds.
    func signal(_ color: RGB, seconds: Double) {
        flash = color
        flashNumber += 1
        let mine = flashNumber
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if mine == flashNumber { flash = nil }
        }
    }

    /// Takes three colors from a picture: left, middle and right.
    static func colors(from image: NSImage) -> [RGB]? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 3, height: 1, bitsPerComponent: 8, bytesPerRow: 12,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: 3, height: 1))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: 12)
        var found: [RGB] = []
        for index in 0..<3 {
            let color = NSColor(srgbRed: CGFloat(bytes[index * 4]) / 255,
                                green: CGFloat(bytes[index * 4 + 1]) / 255,
                                blue: CGFloat(bytes[index * 4 + 2]) / 255, alpha: 1)
            // Grey parts have no real color, so use a standard one there.
            guard color.saturationComponent > 0.08 else {
                found.append(standard[index])
                continue
            }
            let bright = NSColor(colorSpace: .sRGB, hue: color.hueComponent,
                                 saturation: max(color.saturationComponent, 0.65), brightness: 1, alpha: 1)
            found.append(RGB(Double(bright.redComponent), Double(bright.greenComponent), Double(bright.blueComponent)))
        }
        return found
    }
}

/// The top edge of the screen, dipping around the notch.
struct NotchLine: Shape {
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(width, height) }
        set { width = newValue.first; height = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let left = rect.midX - width / 2 - 1
        let right = rect.midX + width / 2 + 1
        let bottom = height + 1
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: 0))
        path.addLine(to: CGPoint(x: left, y: 0))
        path.addLine(to: CGPoint(x: left, y: bottom - radius))
        path.addQuadCurve(to: CGPoint(x: left + radius, y: bottom), control: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: right - radius, y: bottom))
        path.addQuadCurve(to: CGPoint(x: right, y: bottom - radius), control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        return path
    }
}

// MARK: - Shared state

@MainActor
final class NotchState: ObservableObject {
    @Published var expanded = false
    @Published var notch = CGSize(width: 190, height: 32)
    let music = MusicModel()
    let countdown = CountdownModel()
    let calendar = CalendarModel()
    let weather = WeatherModel()
    let battery = BatteryModel()
    let light = LightModel()
    let voice = VoiceModel()
    let agents = AgentModel()
    let tools = ToolsModel()
    let today = TodayModel()
    let trends = TrendModel()
    let screenText = ScreenTextModel()
    let clients = ClientModel()
    @Published var tab = NotchTab.home
    var requestExpand: (() -> Void)?

    static let wing: CGFloat = 46
    var hasActivity: Bool { music.isPlaying || countdown.isActive || voice.isActive || agents.isWorking || clients.hasDown }
    var collapsedSize: CGSize {
        CGSize(width: notch.width + (hasActivity ? Self.wing * 2 : 0), height: notch.height)
    }
    var expandedSize: CGSize { CGSize(width: 640, height: notch.height + 178) }

    func refresh() {
        music.refresh()
        calendar.refresh()
        weather.refresh()
        battery.refresh()
        agents.watch()
    }
}

// MARK: - Views

struct RootView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var music: MusicModel
    @ObservedObject var countdown: CountdownModel
    @ObservedObject var voice: VoiceModel
    @ObservedObject var agents: AgentModel
    @ObservedObject var clients: ClientModel

    init(state: NotchState) {
        self.state = state
        self.music = state.music
        self.countdown = state.countdown
        self.voice = state.voice
        self.agents = state.agents
        self.clients = state.clients
    }

    var body: some View {
        let size = state.expanded ? state.expandedSize : state.collapsedSize
        let radius: CGFloat = state.expanded ? 26 : 10
        ZStack(alignment: .top) {
            Color.clear
            ZStack(alignment: .top) {
                Color.black
                if state.expanded {
                    ExpandedView(state: state)
                        .frame(width: state.expandedSize.width, height: state.expandedSize.height)
                        .transition(.opacity)
                } else {
                    wings
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius))
            .contentShape(Rectangle())
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var wings: some View {
        HStack(spacing: 0) {
            Group {
                if voice.isActive {
                    Image(systemName: "mic.fill").foregroundStyle(.red)
                } else if music.isPlaying {
                    CoverView(music: music, height: 20, wide: false)
                }
            }
            .frame(width: NotchState.wing)
            Spacer(minLength: 0)
            Group {
                if countdown.isActive {
                    Text(countdown.label).monospacedDigit().foregroundStyle(.orange)
                } else if clients.hasDown {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                } else if agents.isWorking {
                    Image(systemName: "sparkles").foregroundStyle(.cyan)
                } else if music.isPlaying {
                    WaveView(playing: true).frame(width: 22, height: 14)
                }
            }
            .frame(width: NotchState.wing)
        }
        .font(.system(size: 11, weight: .semibold))
        .frame(height: state.notch.height)
        .opacity(state.hasActivity ? 1 : 0)
    }

}

struct ExpandedView: View {
    @ObservedObject var state: NotchState

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(NotchTab.allCases) { tab in
                    Button { state.tab = tab } label: {
                        Image(systemName: tab.icon)
                            .frame(width: 30, height: 24)
                            .background(Capsule().fill(Color.white.opacity(state.tab == tab ? 0.2 : 0)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.label)
                    .help(tab.label)
                }
                Spacer()
                WeatherView(weather: state.weather)
                BatteryView(battery: state.battery).padding(.leading, 6)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 18)
            .frame(height: state.notch.height)

            HStack(spacing: 10) {
                switch state.tab {
                case .home:
                    Card { MusicView(music: state.music) }
                    Card { TimeView(countdown: state.countdown, calendar: state.calendar) }
                        .frame(width: 230)
                case .today:
                    Card { TodoView(today: state.today) }
                    Card { MeetingView(calendar: state.calendar, today: state.today) }
                        .frame(width: 240)
                case .trends:
                    Card { TrendsView(trends: state.trends) }
                case .clients:
                    Card { ClientSitesView(clients: state.clients) }
                    Card { ClientNoteView(clients: state.clients, voice: state.voice) }
                        .frame(width: 260)
                case .assistants:
                    Card { AgentsView(agents: state.agents) }
                    Card { VoiceView(voice: state.voice) }
                        .frame(width: 270)
                case .tools:
                    Card { NoteView(tools: state.tools) }
                    Card { ToolsView(tools: state.tools, light: state.light, screenText: state.screenText) }
                        .frame(width: 230)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .foregroundStyle(.white)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
    }
}

struct WeatherView: View {
    @ObservedObject var weather: WeatherModel
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: weather.symbol).symbolRenderingMode(.multicolor)
            Text(weather.text)
            Text(weather.place).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct BatteryView: View {
    @ObservedObject var battery: BatteryModel
    var body: some View {
        HStack(spacing: 5) {
            Text("\(battery.percent)%").monospacedDigit()
            Image(systemName: battery.symbol)
                .foregroundStyle(battery.charging ? Color.green : (battery.percent <= 20 ? Color.red : Color.white))
        }
    }
}

/// The song picture, or the app's icon when there is no picture.
struct CoverView: View {
    @ObservedObject var music: MusicModel
    let height: CGFloat
    let wide: Bool

    /// Video pictures are wide; album covers are square.
    static func width(_ image: NSImage?, height: CGFloat, wide: Bool) -> CGFloat {
        guard wide, let image, image.size.height > 0,
              image.size.width / image.size.height > 1.3 else { return height }
        return height * 16 / 9
    }

    var body: some View {
        ZStack {
            Color.white.opacity(0.1)
            if let picture = music.picture {
                Image(nsImage: picture).resizable().scaledToFill()
            } else if let icon = music.appIcon {
                Image(nsImage: icon).resizable().scaledToFit().padding(height * 0.1)
            } else {
                Image(systemName: "music.note").font(.system(size: height * 0.4)).foregroundStyle(.secondary)
            }
        }
        .frame(width: Self.width(music.picture, height: height, wide: wide), height: height)
        .clipShape(RoundedRectangle(cornerRadius: height * 0.16))
    }
}

struct ProgressRow: View {
    @ObservedObject var music: MusicModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = music.elapsed(at: context.date)
            let part = music.duration > 0 ? elapsed / music.duration : 0
            HStack(spacing: 8) {
                Text(music.duration > 0 ? clock(elapsed) : "-:--").frame(width: 44, alignment: .leading)
                GeometryReader { space in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(Color.white.opacity(0.75)).frame(width: space.size.width * CGFloat(part))
                    }
                    .frame(height: 6)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { drag in
                        music.seek(to: Double(drag.location.x / max(space.size.width, 1)))
                    })
                }
                .frame(height: 16)
                Text(music.duration > 0 ? "-" + clock(music.duration - elapsed) : "-:--")
                    .frame(width: 44, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct MusicView: View {
    @ObservedObject var music: MusicModel

    var body: some View {
        // The card is 348 points wide inside its padding.
        let cover = CoverView.width(music.picture, height: 52, wide: true)
        let textWidth = 348 - cover - 10 - 10 - 28
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                CoverView(music: music, height: 52, wide: true)
                VStack(alignment: .leading, spacing: 3) {
                    ScrollingText(text: music.title.isEmpty ? "Nothing playing" : music.title,
                                  size: 13, weight: .semibold, isBright: true)
                        .frame(width: textWidth, height: 17)
                    ScrollingText(text: music.title.isEmpty ? "Play in Chrome, Spotify or Music" : music.artist,
                                  size: 12, weight: .regular, isBright: false)
                        .frame(width: textWidth, height: 16)
                }
                WaveView(playing: music.isPlaying).frame(width: 28, height: 20)
            }
            ProgressRow(music: music)
            HStack(spacing: 44) {
                control("backward.fill", "Previous") { music.previous() }
                control(music.isPlaying ? "pause.fill" : "play.fill", "Play or pause", size: 25) { music.playPause() }
                control("forward.fill", "Next") { music.next() }
            }
        }
    }

    private func control(_ icon: String, _ name: String, size: CGFloat = 18, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size)).frame(width: 38, height: 34).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }
}

struct TimeView: View {
    @ObservedObject var countdown: CountdownModel
    @ObservedObject var calendar: CalendarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(alignment: .firstTextBaseline) {
                    Text(context.date.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 25, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    Text(context.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            HStack(spacing: 6) {
                Image(systemName: "timer").foregroundStyle(.orange)
                if countdown.isActive {
                    Text(countdown.label).font(.system(size: 18, weight: .semibold)).monospacedDigit()
                    Spacer(minLength: 0)
                    pill(countdown.isRunning ? "Pause" : "Go") {
                        if countdown.isRunning { countdown.pause() } else { countdown.resume() }
                    }
                    pill("Stop") { countdown.cancel() }
                } else {
                    ForEach([5, 15, 25], id: \.self) { minutes in
                        pill("\(minutes)m") { countdown.start(minutes: minutes) }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 26)
            Divider()
            if calendar.status != .fullAccess {
                pill("Show my calendar") { calendar.connect() }
            } else if calendar.events.isEmpty {
                Text("Nothing in the next 24 hours").font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                ForEach(calendar.events) { event in
                    HStack(spacing: 5) {
                        Circle().fill(event.color).frame(width: 6, height: 6)
                        Text(event.time).foregroundStyle(.secondary)
                        Text(event.title).lineLimit(1)
                    }
                    .font(.system(size: 11))
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pill(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 11, weight: .medium)).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Window

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Tells us when the pointer enters, even while another app is in front.
final class HoverHost: NSHostingView<RootView> {
    var onEnter: (() -> Void)?
    private var area: NSTrackingArea?

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let fresh = NSTrackingArea(rect: .zero,
                                   options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                   owner: self, userInfo: nil)
        addTrackingArea(fresh)
        area = fresh
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === area { onEnter?() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let state = NotchState()
    private var panel: NotchPanel!
    private var lightPanel: NotchPanel!
    private var lightItem: NSMenuItem!
    private var lockItem: NSMenuItem!
    private var lockPanel: NotchPanel?
    private var isLocked = false
    private let lightView = LightLayerView(frame: .zero)
    private var statusItem: NSStatusItem!
    private var loginItem: NSMenuItem!
    private var watcher: Timer?
    private var keepOpenUntil = Date.distantPast
    private var closing = false
    private var shownDown = false
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        makePanel()
        makeLight()
        makeMenu()
        watchBattery()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        state.requestExpand = { [weak self] in self?.expand() }
        state.countdown.onFinish = { [weak self] in
            self?.keepOpenUntil = Date().addingTimeInterval(5)
            self?.state.light.signal(RGB(1.0, 0.55, 0.1), seconds: 6)
            self?.expand()
        }
        state.voice.onProblem = { [weak self] in
            self?.keepOpenUntil = Date().addingTimeInterval(6)
            guard let self else { return }
            self.state.tab = self.state.voice.client == nil ? .assistants : .clients
            self.expand()
        }
        state.agents.onSignal = { [weak self] needsYou in
            // Orange: may need you. Blue: finished.
            self?.state.light.signal(needsYou ? RGB(1.0, 0.5, 0.1) : RGB(0.2, 0.7, 1.0), seconds: 5)
        }
        state.clients.onSignal = { [weak self] isGood in
            self?.state.light.signal(isGood ? RGB(0.2, 1.0, 0.45) : RGB(1.0, 0.12, 0.12), seconds: 5)
        }
        state.calendar.onMeeting = { [weak self] in self?.show(.today, for: 12, glow: RGB(0.25, 0.6, 1.0)) }
        state.today.onBreak = { [weak self] in self?.show(.today, for: 8, glow: RGB(0.2, 1.0, 0.45)) }
        state.screenText.onStart = { [weak self] in self?.collapse() }
        state.screenText.onFinish = { [weak self] copied in
            if copied {
                self?.state.light.signal(RGB(0.2, 1.0, 0.45), seconds: 2)
            } else {
                self?.show(.tools, for: 4, glow: nil)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(textKey), name: .textKey, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(voiceKey), name: .voiceKey, object: nil)
        registerKeys()
        let system = DistributedNotificationCenter.default()
        system.addObserver(self, selector: #selector(locked), name: Notification.Name("com.apple.screenIsLocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        system.addObserver(self, selector: #selector(unlocked), name: Notification.Name("com.apple.screenIsUnlocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        followChanges()
        // Show it once at launch so you can see that it works.
        keepOpenUntil = Date().addingTimeInterval(3)
        expand()
    }

    private func blankPanel(level: Int) -> NotchPanel {
        let panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + level)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    /// The light sits under the notch panel, and clicks pass through it.
    private func makeLight() {
        lightPanel = blankPanel(level: 2)
        lightPanel.ignoresMouseEvents = true
        lightPanel.contentView = lightView
        lightPanel.setFrame(lightFrame(), display: true)
        lightPanel.orderFrontRegardless()
    }

    private func updateLight() {
        let lit = state.light.isOn && (state.light.flash != nil || state.music.isPlaying)
        lightView.update(lit: lit, colors: state.light.flash.map { [$0] } ?? state.music.colors,
                         size: state.expanded ? state.expandedSize : state.collapsedSize,
                         radius: state.expanded ? 26 : 10, fast: state.light.flash != nil,
                         scale: screen?.backingScaleFactor ?? 2)
    }

    /// Runs only when something it depends on has changed.
    private func followChanges() {
        let changes: [AnyPublisher<Void, Never>] = [
            state.music.$isPlaying.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.music.$colors.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.countdown.$remaining.map { $0 > 0 }.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.voice.$phase.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.clients.$states.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.agents.$isWorking.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
            state.light.$isOn.map { _ in }.eraseToAnyPublisher(),
            state.light.$flash.map { _ in }.eraseToAnyPublisher(),
            state.$expanded.removeDuplicates().map { _ in }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(changes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.settle()
                self?.updateLight()
            }
            .store(in: &bag)
    }

    private func lightFrame() -> NSRect {
        frame(for: CGSize(width: screen?.frame.width ?? 1470, height: state.expandedSize.height + 20))
    }

    /// Glows green when the charger is plugged in.
    private func watchBattery() {
        state.battery.refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(powerChanged), name: .powerChanged, object: nil)
        watchPower()
    }

    @objc private func powerChanged() {
        let was = state.battery.charging
        state.battery.refresh()
        if !was && state.battery.charging { state.light.signal(RGB(0.2, 1.0, 0.45), seconds: 4) }
    }

    // MARK: Lock screen

    private var showsOnLock: Bool {
        get { UserDefaults.standard.object(forKey: "lockScreen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "lockScreen") }
    }

    @objc private func toggleLock() { showsOnLock.toggle() }

    /// The lock screen notch exists only while the Mac is locked, and clicks pass through it.
    @objc private func locked() {
        isLocked = true
        state.voice.cancel()
        guard showsOnLock, lockPanel == nil else { return }
        state.battery.refresh()
        let panel = blankPanel(level: 4)
        panel.ignoresMouseEvents = true
        let host = LockHost(rootView: LockView(state: state))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame(for: CGSize(width: state.notch.width + LockView.wing * 2,
                                         height: state.notch.height + LockView.line)), display: true)
        lockPanel = panel
        // Wait for the lock screen to appear, then go on top of it.
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard isLocked, lockPanel === panel else { return }
            panel.orderFrontRegardless()
            LockScreenSpace.add(panel)
        }
    }

    @objc private func unlocked() {
        isLocked = false
        lockPanel?.orderOut(nil)
        lockPanel?.contentView = nil
        lockPanel = nil
        state.music.refresh()
    }

    @objc private func textKey() { state.screenText.start() }

    /// Opens the notch by itself for a few seconds.
    private func show(_ tab: NotchTab, for seconds: Double, glow: RGB?) {
        keepOpenUntil = Date().addingTimeInterval(seconds)
        if let glow { state.light.signal(glow, seconds: 6) }
        expand()
        state.tab = tab
    }

    @objc private func voiceKey() { state.voice.toggle() }

    private func makePanel() {
        panel = blankPanel(level: 3)
        let host = HoverHost(rootView: RootView(state: state))
        host.sizingOptions = []
        host.onEnter = { [weak self] in self?.expand() }
        panel.contentView = host
        measure()
        panel.setFrame(frame(for: state.collapsedSize), display: true)
        panel.orderFrontRegardless()
    }

    private var screen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
    }

    private func measure() {
        guard let screen, screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else {
            state.notch = CGSize(width: 190, height: 32)
            return
        }
        state.notch = CGSize(width: screen.frame.width - left.width - right.width + 4,
                             height: screen.safeAreaInsets.top)
    }

    private func frame(for size: CGSize) -> NSRect {
        guard let area = screen?.frame else { return NSRect(origin: .zero, size: size) }
        return NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height,
                      width: size.width, height: size.height)
    }

    @objc private func screensChanged() {
        measure()
        lightPanel.setFrame(lightFrame(), display: true)
        updateLight()
        panel.setFrame(frame(for: state.expanded ? state.expandedSize : state.collapsedSize), display: true)
    }

    private func settle() {
        guard !state.expanded, !closing else { return }
        panel.setFrame(frame(for: state.collapsedSize), display: true)
    }

    private func expand() {
        guard !state.expanded else { return }
        closing = false
        // Open straight on a client site that has just gone down.
        if state.clients.hasDown && !shownDown {
            state.tab = .clients
        }
        shownDown = state.clients.hasDown
        state.music.isOpen = true
        state.refresh()
        panel.setFrame(frame(for: state.expandedSize), display: true)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { state.expanded = true }
        watcher?.invalidate()
        watcher = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.closeIfPointerLeft() }
        }
    }

    private func closeIfPointerLeft() {
        let zone = frame(for: state.expandedSize).insetBy(dx: -10, dy: -10)
        guard !zone.contains(NSEvent.mouseLocation),
              NSEvent.pressedMouseButtons == 0,
              !(panel.isKeyWindow && panel.firstResponder is NSTextView), // you are typing a note
              Date() > keepOpenUntil else { return }
        collapse()
    }

    private func collapse() {
        guard state.expanded else { return }
        watcher?.invalidate()
        closing = true
        state.music.isOpen = false
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { state.expanded = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.state.expanded else { return }
            self.closing = false
            // Give the keyboard back to the app you were using.
            if self.panel.isKeyWindow {
                self.panel.orderOut(nil)
                self.panel.orderFrontRegardless()
            }
            self.settle()
            if self.panel.frame.contains(NSEvent.mouseLocation) { self.expand() }
        }
    }

    // MARK: Menu bar icon

    private func makeMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled",
                                           accessibilityDescription: "MyNotch")
        let menu = NSMenu()
        menu.delegate = self
        let city = NSMenuItem(title: "Set weather city…", action: #selector(setCity), keyEquivalent: "")
        loginItem = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        lightItem = NSMenuItem(title: "Notch light", action: #selector(toggleLight), keyEquivalent: "")
        lockItem = NSMenuItem(title: "Show on lock screen", action: #selector(toggleLock), keyEquivalent: "")
        let quit = NSMenuItem(title: "Quit MyNotch", action: #selector(quitApp), keyEquivalent: "q")
        let entries: [NSMenuItem] = [city, lightItem, lockItem, loginItem, quit]
        for entry in entries {
            entry.target = self
            menu.addItem(entry)
        }
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        lightItem.state = state.light.isOn ? .on : .off
        lockItem.state = showsOnLock ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func setCity() {
        let alert = NSAlert()
        alert.messageText = "Weather city"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = state.weather.city
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        let name = { field.stringValue.trimmingCharacters(in: .whitespaces) }
        if alert.runModal() == .alertFirstButtonReturn, !name().isEmpty { state.weather.city = name() }
    }

    @objc private func toggleLight() { state.light.isOn.toggle() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
}

@main
struct MyNotchMain {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--check") {
            print("Playing now:", osascript(SystemSong.arguments, showErrors: true) ?? "nothing found")
            print("Picture from macOS:", osascript(SystemSong.artworkArguments) == nil ? "no" : "yes")
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

// Everyday tools for MyNotch: client sites, spoken notes, to-do list, meetings, breaks and text from the screen.
import AppKit
import SwiftUI
import Vision

// MARK: - Client sites

struct ClientSite: Codable, Identifiable, Equatable {
    var id: String { url }
    let url: String
    var name: String { URL(string: url)?.host ?? url }
}

@MainActor
final class ClientModel: ObservableObject {
    enum Health: Equatable { case checking, up(Int), down(String) }

    @Published var sites: [ClientSite] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(sites), forKey: "clientSites") }
    }
    @Published var states: [String: Health] = [:]
    @Published var newSite = ""
    @Published var client = UserDefaults.standard.string(forKey: "client") ?? "" {
        didSet { UserDefaults.standard.set(client, forKey: "client") }
    }
    @Published var selected = UserDefaults.standard.string(forKey: "clientSite") ?? "" {
        didSet { UserDefaults.standard.set(selected, forKey: "clientSite") }
    }
    @Published var jump = ""
    /// true: a site is back. false: a site is down.
    var onSignal: ((Bool) -> Void)?
    private var timer: Timer?
    private var session: URLSession

    init() {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        session = URLSession(configuration: settings)
        if let data = UserDefaults.standard.data(forKey: "clientSites"),
           let saved = try? JSONDecoder().decode([ClientSite].self, from: data) { sites = saved }
        schedule()
        checkAll()
    }

    var hasDown: Bool {
        sites.contains { site in
            if case .down = states[site.url] { return true }
            return false
        }
    }

    func add() {
        var text = newSite.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let host = parts.host, host.contains("."),
              let scheme = parts.scheme, ["http", "https"].contains(scheme) else { return }
        let url = "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
        newSite = ""
        guard !sites.contains(where: { $0.url == url }) else { return }
        sites.append(ClientSite(url: url))
        selected = url
        schedule()
        checkAll()
    }

    func remove(_ site: ClientSite) {
        sites.removeAll { $0 == site }
        states[site.url] = nil
        if selected == site.url { selected = sites.first?.url ?? "" }
        schedule()
    }

    /// Every five minutes, and only if you added a site. macOS may group it with other work to save battery.
    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard !sites.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.checkAll() }
        }
        timer?.tolerance = 60
    }

    func checkAll() {
        for site in sites { Task { await check(site) } }
    }

    private func check(_ site: ClientSite) async {
        let before = states[site.url]
        if before == nil { states[site.url] = .checking }
        var wasDown = false
        if case .down? = before { wasDown = true }
        var result = await ask(site.url)
        if case .down = result, !wasDown {
            // Try once more before worrying you, and make sure this Mac itself is online.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            result = await ask(site.url)
            let online = await isOnline()
            if case .down = result, !online {
                states[site.url] = before
                return
            }
        }
        guard sites.contains(site) else { return }
        states[site.url] = result
        switch (before, result) {
        case (.down?, .up): onSignal?(true)
        case (.down?, .down): break
        case (_, .down): onSignal?(false)
        default: break
        }
    }

    // MARK: Quick jump on the selected site

    private static let pages = [
        "Account", "Address", "Asset", "Attendance", "Bank Account", "Bank Reconciliation Tool", "Batch", "BOM", "Budget",
        "Client Script", "Company", "Contact", "Cost Center", "Custom Field", "Customer", "Customize Form",
        "Data Import", "Delivery Note", "Employee", "Error Log", "Expense Claim", "Issue", "Item", "Item Group",
        "Item Price", "Job Card", "Journal Entry", "Landed Cost Voucher", "Lead", "Leave Application", "Material Request",
        "Mode of Payment", "Notification", "Opportunity", "Payment Entry", "Payment Reconciliation", "Payroll Entry",
        "POS Invoice", "POS Profile", "Price List", "Pricing Rule", "Print Format", "Production Plan", "Project",
        "Purchase Invoice", "Purchase Order", "Purchase Receipt", "Quotation", "Report", "Role", "Salary Slip",
        "Sales Invoice", "Sales Order", "Scheduled Job Log", "Serial No", "Server Script", "Stock Entry",
        "Stock Reconciliation", "Stock Settings", "Supplier", "Supplier Quotation", "System Settings", "Task", "Timesheet",
        "User", "User Permission", "Warehouse", "Work Order", "Workflow"
    ]

    private func jumpTarget() -> (page: String, isNew: Bool)? {
        var text = jump.lowercased().trimmingCharacters(in: .whitespaces)
        let isNew = text.hasPrefix("new ")
        if isNew { text = String(text.dropFirst(4)) }
        guard text.count > 1 else { return nil }
        var best: (page: String, score: Int)?
        for page in Self.pages {
            let name = page.lowercased()
            let initials = String(name.split(separator: " ").compactMap { $0.first })
            var score = 0
            if name == text { score = 400 } else if name.hasPrefix(text) { score = 300 }
            else if initials == text { score = 200 } else if name.contains(text) { score = 100 }
            guard score > 0 else { continue }
            score -= name.count
            if score > (best?.score ?? 0) { best = (page, score) }
        }
        return best.map { ($0.page, isNew) }
    }

    var jumpHint: String {
        guard let site = sites.first(where: { $0.url == selected }) else { return "Click a site to select it" }
        if jump.isEmpty { return "Try sales invoice, new customer, or pe on \(site.name)" }
        guard let target = jumpTarget() else { return "No match" }
        return "Return opens " + (target.isNew ? "a new " : "") + target.page + " on \(site.name)"
    }

    func go() {
        guard sites.contains(where: { $0.url == selected }), let target = jumpTarget() else { return }
        let slug = target.page.lowercased().replacingOccurrences(of: " ", with: "-")
        guard let url = URL(string: selected + "/app/" + slug + (target.isNew ? "/new" : "")) else { return }
        jump = ""
        NSWorkspace.shared.open(url)
    }

    /// Uses Frappe's public ping address. It needs no login.
    private func ask(_ url: String) async -> Health {
        guard let link = URL(string: url + "/api/method/ping") else { return .down("Bad address") }
        let start = Date()
        do {
            let (_, answer) = try await session.data(from: link)
            let code = (answer as? HTTPURLResponse)?.statusCode ?? 0
            return code >= 500 ? .down("Error \(code)") : .up(Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return .down("Not reachable")
        }
    }

    private func isOnline() async -> Bool {
        guard let link = URL(string: "https://www.apple.com/library/test/success.html") else { return false }
        return (try? await session.data(from: link)) != nil
    }
}

/// Saves a spoken note as a text file in "MyNotch Notes" in your home folder.
func saveClientNote(_ words: String, client: String) -> URL? {
    let safe = client.components(separatedBy: CharacterSet(charactersIn: "/:\\\n"))
        .joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    let name = safe.isEmpty ? "General" : safe
    let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("MyNotch Notes/\(name)")
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let stamp = format.string(from: Date())
    let file = folder.appendingPathComponent(stamp + ".md")
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# \(name), \(stamp)\n\n\(words)\n".write(to: file, atomically: true, encoding: .utf8)
        return file
    } catch { return nil }
}

// MARK: - Today: to-do list and breaks

struct TodoItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var text: String
    var isDone = false
}

@MainActor
final class TodayModel: ObservableObject {
    @Published var items: [TodoItem] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "todo") }
    }
    @Published var newItem = ""
    @Published var breaksOn = UserDefaults.standard.bool(forKey: "breaks") {
        didSet {
            UserDefaults.standard.set(breaksOn, forKey: "breaks")
            schedule()
        }
    }
    @Published var banner = ""
    var onBreak: (() -> Void)?
    private var timer: Timer?

    init() {
        if let data = UserDefaults.standard.data(forKey: "todo"),
           let saved = try? JSONDecoder().decode([TodoItem].self, from: data) { items = saved }
        schedule()
    }

    func add() {
        let text = newItem.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        items.insert(TodoItem(text: text), at: 0)
        newItem = ""
    }

    /// Finished items move to the bottom.
    func toggle(_ item: TodoItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        var changed = items
        var moved = changed.remove(at: index)
        moved.isDone.toggle()
        changed.insert(moved, at: moved.isDone ? changed.count : 0)
        items = changed
    }

    func clearDone() { items.removeAll { $0.isDone } }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard breaksOn else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3000, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.remind() }
        }
        timer?.tolerance = 60
    }

    private func remind() {
        // Skip it if you have been away from the Mac anyway.
        let any = CGEventType(rawValue: ~0) ?? .mouseMoved
        guard CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) < 300 else { return }
        banner = "Time for a short break. Look away and stretch."
        onBreak?()
        Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            banner = ""
        }
    }
}

// MARK: - Trending searches (Google's public feed: no account, nothing about you is sent)

struct Trend: Identifiable, Sendable {
    let id: Int
    var title = ""
    var traffic = ""
    var headline = ""
    var link: URL?
}

private final class TrendParser: NSObject, XMLParserDelegate {
    private(set) var trends: [Trend] = []
    private var current: Trend?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "item" { current = Trend(id: trends.count) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "title": current?.title = value
        case "ht:approx_traffic": current?.traffic = value
        case "ht:news_item_title": if current?.headline.isEmpty == true { current?.headline = value }
        case "ht:news_item_url":
            if current?.link == nil, let url = URL(string: value), ["http", "https"].contains(url.scheme ?? "") {
                current?.link = url
            }
        case "item":
            if let done = current, !done.title.isEmpty { trends.append(done) }
            current = nil
        default: break
        }
        text = ""
    }
}

@MainActor
final class TrendModel: ObservableObject {
    static let countries = [("AE", "UAE"), ("IN", "India")]

    @Published var country = UserDefaults.standard.string(forKey: "trendCountry") ?? "AE" {
        didSet {
            UserDefaults.standard.set(country, forKey: "trendCountry")
            load()
        }
    }
    @Published private var saved: [String: [Trend]] = [:]
    @Published var problem = ""
    private var dates: [String: Date] = [:]

    var trends: [Trend] { saved[country] ?? [] }

    /// Called only when you open the tab or switch country. Results are kept for 15 minutes.
    func load() {
        let wanted = country
        problem = ""
        guard (dates[wanted] ?? .distantPast).timeIntervalSinceNow < -900 else { return }
        dates[wanted] = Date()
        Task {
            if let found = await Self.fetch(wanted), !found.isEmpty {
                saved[wanted] = found
            } else {
                dates[wanted] = nil
                if wanted == country { problem = "Couldn't load trends. Open this tab again to retry." }
            }
        }
    }

    nonisolated private static func fetch(_ country: String) async -> [Trend]? {
        guard let url = URL(string: "https://trends.google.com/trending/rss?geo=\(country)") else { return nil }
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, answer) = try? await session.data(from: url),
              (answer as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let reader = TrendParser()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.trends
    }

    func open(trend: Trend) {
        if let link = trend.link {
            NSWorkspace.shared.open(link)
            return
        }
        var search = URLComponents(string: "https://www.google.com/search")
        search?.queryItems = [URLQueryItem(name: "q", value: trend.title)]
        if let url = search?.url { NSWorkspace.shared.open(url) }
    }
}

// MARK: - Copy text from the screen

private func captureArea(to file: URL) -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-i", "-x", file.path]
    do { try task.run() } catch { return false }
    task.waitUntilExit()
    return FileManager.default.fileExists(atPath: file.path)
}

/// Reads text in a picture on this Mac. Nothing is uploaded.
private func readText(in file: URL) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = true
    try? VNImageRequestHandler(url: file).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

@MainActor
final class ScreenTextModel: ObservableObject {
    @Published var message = ""
    var onStart: (() -> Void)?
    /// true: text was copied. false: there is something to read.
    var onFinish: ((Bool) -> Void)?
    private var isBusy = false

    func start() {
        guard !isBusy else { return }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            message = "Allow MyNotch under Screen Recording in Settings, then reopen it."
            return
        }
        isBusy = true
        message = ""
        onStart?()
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000) // lets the notch close first
            let text = await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
                    defer { try? FileManager.default.removeItem(at: file) }
                    done.resume(returning: captureArea(to: file) ? readText(in: file) : nil)
                }
            }
            isBusy = false
            guard let text else { return } // you pressed Escape
            if text.isEmpty {
                message = "No text found there."
                onFinish?(false)
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                message = "Text copied"
                onFinish?(true)
            }
        }
    }
}

// MARK: - Views

struct SmallButton: View {
    let text: String
    var color = Color.white.opacity(0.14)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text).font(.system(size: 11, weight: .medium)).lineLimit(1).fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Capsule().fill(color))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct InputBox: View {
    let hint: String
    @Binding var text: String
    let action: () -> Void

    var body: some View {
        TextField(hint, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 11))
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.1)))
            .onSubmit(action)
    }
}

struct TodoView: View {
    @ObservedObject var today: TodayModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("To do").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                if today.items.contains(where: { $0.isDone }) {
                    SmallButton(text: "Clear done") { today.clearDone() }
                }
            }
            .frame(height: 20)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    if today.items.isEmpty {
                        Text("Nothing on your list").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    ForEach(today.items) { item in
                        Button { today.toggle(item) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(item.isDone ? Color.green : Color.secondary)
                                Text(item.text).lineLimit(1).strikethrough(item.isDone)
                                    .foregroundStyle(item.isDone ? Color.secondary : Color.white)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 11))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.text)
                    }
                }
            }
            InputBox(hint: "Add a task, then Return", text: $today.newItem) { today.add() }
        }
    }
}

struct TrendsView: View {
    @ObservedObject var trends: TrendModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text("Trending on Google").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                ForEach(TrendModel.countries, id: \.0) { item in
                    SmallButton(text: item.1, color: .white.opacity(trends.country == item.0 ? 0.26 : 0.07)) {
                        trends.country = item.0
                    }
                }
            }
            if trends.trends.isEmpty {
                Text(trends.problem.isEmpty ? "Loading" : trends.problem)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible())], spacing: 7) {
                        ForEach(trends.trends) { trend in row(trend) }
                    }
                }
            }
        }
        .onAppear { trends.load() }
    }

    private func row(_ trend: Trend) -> some View {
        Button { trends.open(trend: trend) } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(trend.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(trend.traffic).font(.system(size: 10)).foregroundStyle(.orange)
                }
                Text(trend.headline.isEmpty ? "Search Google" : trend.headline)
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(trend.headline.isEmpty ? trend.title : trend.headline)
    }
}

struct MeetingView: View {
    @ObservedObject var calendar: CalendarModel
    @ObservedObject var today: TodayModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if today.banner.isEmpty {
                Text("Next meeting").font(.system(size: 12, weight: .semibold))
                meeting
            } else {
                Text("Break").font(.system(size: 12, weight: .semibold))
                Text(today.banner).font(.system(size: 12))
            }
            Spacer(minLength: 0)
            SmallButton(text: today.breaksOn ? "Break reminder on" : "Break reminder off",
                        color: today.breaksOn ? .green.opacity(0.55) : .white.opacity(0.14)) { today.breaksOn.toggle() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var meeting: some View {
        if calendar.status != .fullAccess {
            SmallButton(text: "Show my calendar") { calendar.connect() }
        } else if let next = calendar.events.first {
            Text(next.title).font(.system(size: 12)).lineLimit(1)
            HStack(spacing: 8) {
                Text(next.time).font(.system(size: 11)).foregroundStyle(.secondary)
                if let link = next.link {
                    SmallButton(text: "Join", color: .blue) { NSWorkspace.shared.open(link) }
                }
            }
        } else {
            Text("Nothing in the next 24 hours").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

struct ClientSitesView: View {
    @ObservedObject var clients: ClientModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 3) {
                    if clients.sites.isEmpty {
                        Text("Add a client's ERPNext address. It is checked every 5 minutes.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(clients.sites) { site in row(site) }
                }
            }
            if !clients.sites.isEmpty {
                InputBox(hint: "Jump to a page", text: $clients.jump) { clients.go() }
                Text(clients.jumpHint).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            InputBox(hint: "Add erp.client.com, then Return", text: $clients.newSite) { clients.add() }
        }
    }

    private func row(_ site: ClientSite) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color(site)).frame(width: 7, height: 7)
            Button { clients.selected = site.url } label: {
                HStack {
                    Text(site.name).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(words(site)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            icon("arrow.up.right", "Open \(site.name)") {
                if let url = URL(string: site.url) { NSWorkspace.shared.open(url) }
            }
            icon("xmark", "Remove \(site.name)") { clients.remove(site) }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(clients.selected == site.url ? 0.12 : 0)))
    }

    private func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9)).frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private func color(_ site: ClientSite) -> Color {
        switch clients.states[site.url] {
        case .up?: return .green
        case .down?: return .red
        default: return .gray
        }
    }

    private func words(_ site: ClientSite) -> String {
        switch clients.states[site.url] {
        case .up(let time)?: return "Online, \(time) ms"
        case .down(let reason)?: return reason
        default: return "Checking"
        }
    }
}

struct ClientNoteView: View {
    @ObservedObject var clients: ClientModel
    @ObservedObject var voice: VoiceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Spoken client note").font(.system(size: 12, weight: .semibold))
            InputBox(hint: "Client name", text: $clients.client) {}
            HStack(spacing: 6) {
                SmallButton(text: voice.isActive ? "Stop and save" : "Record note",
                            color: voice.isActive ? .red.opacity(0.85) : .white.opacity(0.14)) {
                    voice.toggle(noteFor: clients.client)
                }
                SmallButton(text: "Open notes") { openNotes() }
            }
            Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(3).truncationMode(.head)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detail: String {
        if voice.isActive { return voice.text.isEmpty ? "Speak now" : voice.text }
        if voice.client != nil && !voice.message.isEmpty { return voice.message }
        return "Up to 15 minutes. Saved on this Mac."
    }

    private func openNotes() {
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("MyNotch Notes")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

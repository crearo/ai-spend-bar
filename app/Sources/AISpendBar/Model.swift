import AIUsageCore
import Foundation
import ServiceManagement

enum Range: String, CaseIterable, Identifiable {
    case today = "Today", week = "Week", month = "Month"
    var id: String { rawValue }
}

@MainActor
final class UsageModel: ObservableObject {
    struct RemoteStatus: Equatable {
        var lastUpdated: Date?
        var error: String?
        var isRefreshing = false
    }

    /// day -> tool -> $, at the chosen prices. `apiCosts` is ccusage's figure at public API prices.
    @Published private(set) var costs: [String: [String: Double]] = [:]
    private var localApiCosts: [String: [String: Double]] = [:]
    private var remoteApiCosts: [String: [String: [String: Double]]] = [:]
    private var apiCosts: [String: [String: Double]] = [:] { didSet { reprice() } }
    @Published private(set) var lastUpdated: Date?
    private var localLastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var error: String?
    @Published private(set) var remoteHosts: [RemoteHost] = []
    @Published private(set) var remoteStatuses: [String: RemoteStatus] = [:]
    /// The older ccusage the last refresh fell back to because `@latest` failed.
    @Published private(set) var fallbackVersion: String?
    @Published private(set) var updateAvailable: String?
    /// Result of the last "Check for updates" click, shown in settings.
    @Published private(set) var manualCheck: ManualCheck = .idle
    enum ManualCheck: Equatable { case idle, checking, upToDate, failed }
    @Published var range: Range = .today
    @Published var excluded: Set<String> {
        didSet { UserDefaults.standard.set(Array(excluded).sorted(), forKey: "excludedTools") }
    }
    @Published private(set) var loginStatus: SMAppService.Status = SMAppService.mainApp.status
    @Published private(set) var isUpdating = false
    /// Setting (on by default; switch in the panel).
    @Published var autoUpdate = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "autoUpdate"); if autoUpdate { maybeAutoUpdate() } }
    }

    /// Settings: Codex at the company's own $ per credit instead of public API prices.
    @Published var useCorporateCodexPricing = UserDefaults.standard.bool(forKey: "useCorporateCodexPricing") {
        didSet { UserDefaults.standard.set(useCorporateCodexPricing, forKey: "useCorporateCodexPricing"); reprice() }
    }
    @Published var codexDollarsPerCredit = UserDefaults.standard.object(forKey: "codexDollarsPerCredit") as? Double
        ?? CodexPricing.publicDollarsPerCredit {
        didSet { UserDefaults.standard.set(codexDollarsPerCredit, forKey: "codexDollarsPerCredit"); reprice() }
    }

    var codexPricing: CodexPricing {
        CodexPricing(dollarsPerCredit: useCorporateCodexPricing ? codexDollarsPerCredit : nil)
    }

    private func reprice() { costs = codexPricing.apply(apiCosts) }

    private func recomputeCosts() {
        let sources = [localApiCosts] + enabledRemoteHosts.compactMap { remoteApiCosts[$0.host] }
        apiCosts = UsageMerge.merge(sources)
    }

    /// Codex credits used in a range (from the public API value), for the settings preview.
    func codexCredits(range r: Range) -> Double {
        CodexPricing.credits(apiCost: days(in: r).reduce(0) { $0 + (apiCosts[$1]?["codex"] ?? 0) })
    }

    private var envTask: Task<[String: String], Never>?
    private var isSample = false
    private var timer: Timer?
    private var lastRemoteAttempt: [String: Date] = [:]
    private var refreshingRemotes: Set<String> = []

    private func loadEnv() async -> [String: String] {
        if let task = envTask { return await task.value }
        let task = Task.detached(priority: .utility) { Shell.userEnvironment() }
        envTask = task
        return await task.value
    }
    private static let remoteHostsKey = "remoteHosts"
    private static let lastGoodVersionKey = "ccusageLastGoodVersion"
    private static let lastGoodVersionCheckedKey = "ccusageLastGoodVersionCheckedAt"
    private static let olderSearchFailedKey = "ccusageOlderSearchFailedAt"
    private static let cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.verycuteapps.ai-usage-bar/last.json")
    private static let remoteCacheDir = cacheURL.deletingLastPathComponent()
        .appendingPathComponent("remotes", isDirectory: true)

    private static func remoteCacheURL(for host: String) -> URL {
        remoteCacheDir.appendingPathComponent(RemoteHost.cacheFilename(for: host))
    }

    /// Sample data for screenshots (`--snapshot`): no refresh, no login item, no network.
    init(sample costs: [String: [String: Double]]) {
        excluded = []
        remoteHosts = []
        localApiCosts = costs
        useCorporateCodexPricing = false  // public prices in screenshots, whatever this Mac has set
        recomputeCosts()
        reprice()  // didSet doesn't run in init
        localLastUpdated = Date().addingTimeInterval(-25)
        lastUpdated = localLastUpdated
        loginStatus = .enabled
        isSample = true
    }

    init() {
        excluded = Set(UserDefaults.standard.stringArray(forKey: "excludedTools") ?? [])
        if let hostsData = UserDefaults.standard.data(forKey: Self.remoteHostsKey),
           let saved = try? JSONDecoder().decode([RemoteHost].self, from: hostsData) {
            remoteHosts = saved
        }
        if let data = try? Data(contentsOf: Self.cacheURL), let r = try? UsageReport.decode(data) {
            localApiCosts = r.costsByDay
            localLastUpdated = (try? Self.cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        for host in remoteHosts {
            let url = Self.remoteCacheURL(for: host.host)
            if let data = try? Data(contentsOf: url), let r = try? UsageReport.decode(data) {
                remoteApiCosts[host.host] = r.costsByDay
                let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                remoteStatuses[host.host] = RemoteStatus(lastUpdated: modDate)
            }
        }
        lastUpdated = localLastUpdated ?? remoteStatuses.values.compactMap(\.lastUpdated).max()
        recomputeCosts()
        reprice()  // didSet doesn't run in init
        if !UserDefaults.standard.bool(forKey: "didAutoRegisterLogin") {
            UserDefaults.standard.set(true, forKey: "didAutoRegisterLogin")
            try? SMAppService.mainApp.register()
        }
        loginStatus = SMAppService.mainApp.status
        refresh(forceRemote: true)
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh(); self?.checkForUpdate(); self?.refreshLoginStatus()
            }
        }
        checkForUpdate()
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Only the copy installed by the installer updates itself (not dev builds).
    private static var isInstalledCopy: Bool {
        Bundle.main.bundlePath == FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/AI Spend Bar.app").path
    }

    // MARK: Derived values

    static func dayKey(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    private func start(of r: Range, now: Date = Date()) -> Date {
        var cal = Calendar(identifier: .gregorian); cal.firstWeekday = 2  // Monday
        switch r {
        case .today: return cal.startOfDay(for: now)
        case .week: return cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        case .month: return cal.dateInterval(of: .month, for: now)?.start ?? now
        }
    }

    private func days(in r: Range) -> [String] {
        var out: [String] = []
        var d = start(of: r)
        let end = Date()
        while d <= end { out.append(Self.dayKey(d)); d = Calendar.current.date(byAdding: .day, value: 1, to: d)! }
        return out
    }

    /// Tools with any cost in the last 30 days, biggest first.
    var tools: [String] {
        let cutoff = Self.dayKey(Calendar.current.date(byAdding: .day, value: -29, to: Date())!)
        var sums: [String: Double] = [:]
        for (day, m) in costs where day >= cutoff { for (t, c) in m { sums[t, default: 0] += c } }
        return sums.filter { $0.value > 0 }.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Whether a tool's cost counts toward totals. A lone tool always counts, and so does
    /// everything if every listed tool was switched off, so the total never reads $0 for no reason.
    func isCounted(_ tool: String) -> Bool {
        let all = tools
        if all.count <= 1 || all.allSatisfy({ excluded.contains($0) }) { return true }
        return !excluded.contains(tool)
    }

    private var countedCount: Int { tools.filter(isCounted).count }

    /// The switch is only offered with several tools, and the last one on can't be turned off.
    func canToggle(_ tool: String) -> Bool { tools.count > 1 && !(isCounted(tool) && countedCount == 1) }

    func cost(tool: String, range r: Range) -> Double {
        days(in: r).reduce(0) { $0 + (costs[$1]?[tool] ?? 0) }
    }

    func total(_ r: Range) -> Double {
        return days(in: r).reduce(0) { acc, day in
            acc + (costs[day] ?? [:]).filter { isCounted($0.key) }.values.reduce(0, +)
        }
    }

    /// Daily enabled-tool totals for the chart, oldest first. Today shows the last 7 days for
    /// context; Week shows Mon–Sun of this week; Month shows every day of this month.
    /// Future days are included with no cost so bars keep a steady width.
    func chartDays(_ r: Range) -> [(day: Date, key: String, cost: Double)] {
        var cal = Calendar(identifier: .gregorian); cal.firstWeekday = 2  // Monday
        let today = cal.startOfDay(for: Date())
        let first: Date, count: Int
        switch r {
        case .today: first = cal.date(byAdding: .day, value: -6, to: today)!; count = 7
        case .week: first = start(of: .week); count = 7
        case .month:
            first = start(of: .month)
            count = cal.range(of: .day, in: .month, for: today)?.count ?? 30
        }
        return (0..<count).map { i in
            let d = cal.date(byAdding: .day, value: i, to: first)!
            let k = Self.dayKey(d)
            return (d, k, (costs[k] ?? [:]).filter { isCounted($0.key) }.values.reduce(0, +))
        }
    }

    var enabledRemoteHosts: [RemoteHost] { remoteHosts.filter(\.enabled) }

    var offlineRemoteHosts: [(host: String, lastUpdated: Date?, error: String)] {
        enabledRemoteHosts.compactMap { item in
            guard let status = remoteStatuses[item.host], let err = status.error else { return nil }
            return (item.host, status.lastUpdated, err)
        }
    }

    var sourceSummary: String {
        let active = enabledRemoteHosts
        if active.isEmpty { return "Data from this Mac only" }
        if active.count == 1 { return "This Mac + \(active[0].host)" }
        return "This Mac + \(active.count) remote"
    }

    func remoteCost(host: String, range r: Range) -> Double {
        guard let raw = remoteApiCosts[host] else { return 0 }
        let priced = codexPricing.apply(raw)
        return days(in: r).reduce(0) { acc, day in
            acc + (priced[day] ?? [:]).filter { isCounted($0.key) }.values.reduce(0, +)
        }
    }

    private func saveRemoteHosts() {
        if let data = try? JSONEncoder().encode(remoteHosts) {
            UserDefaults.standard.set(data, forKey: Self.remoteHostsKey)
        }
    }

    @discardableResult
    func addRemoteHost(_ raw: String) -> String? {
        guard let valid = RemoteHost.validated(raw) else {
            return "Enter a valid SSH host or alias (e.g. work-mac or user@host)."
        }
        guard !remoteHosts.contains(where: { $0.host == valid }) else {
            return "Already added."
        }
        remoteHosts.append(RemoteHost(host: valid, enabled: true))
        saveRemoteHosts()
        refreshRemote(valid)
        return nil
    }

    func setRemoteHostEnabled(_ host: String, _ enabled: Bool) {
        guard let idx = remoteHosts.firstIndex(where: { $0.host == host }) else { return }
        remoteHosts[idx].enabled = enabled
        saveRemoteHosts()
        recomputeCosts()
        if enabled && remoteStatuses[host]?.lastUpdated == nil {
            refreshRemote(host)
        }
    }

    func removeRemoteHost(_ host: String) {
        remoteHosts.removeAll { $0.host == host }
        remoteApiCosts.removeValue(forKey: host)
        remoteStatuses.removeValue(forKey: host)
        lastRemoteAttempt.removeValue(forKey: host)
        try? FileManager.default.removeItem(at: Self.remoteCacheURL(for: host))
        saveRemoteHosts()
        recomputeCosts()
        lastUpdated = localLastUpdated ?? remoteStatuses.values.compactMap(\.lastUpdated).max()
    }

    var hasData: Bool { lastUpdated != nil }

    var menuLabel: String {
        guard hasData else { return "AI …" }
        // ⚠︎ while start at login is off, so the fix is visible without opening the panel.
        return "AI $\(Int(total(.today).rounded()))" + (error != nil ? " ·" : "")
            + (loginStatus != .enabled ? " ⚠︎" : "")
    }

    // MARK: Refresh

    func refresh(forceRemote: Bool = false) {
        guard !isSample else { return }
        let since = Self.yyyymmdd(Calendar.current.date(byAdding: .day, value: -34, to: Date())!)
        let until = Self.yyyymmdd(Date())
        let timezone = TimeZone.current.identifier

        if !isRefreshing {
            refreshLocal(since: since, until: until, timezone: timezone)
        }

        let now = Date()
        for host in enabledRemoteHosts {
            let lastAttempt = lastRemoteAttempt[host.host]
            if forceRemote || lastAttempt == nil || now.timeIntervalSince(lastAttempt!) >= 300 {
                refreshRemote(host.host, since: since, until: until, timezone: timezone)
            }
        }
    }

    private func refreshLocal(since: String, until: String, timezone: String) {
        isRefreshing = true
        let d = UserDefaults.standard
        let lastGood = d.string(forKey: Self.lastGoodVersionKey).flatMap(CCUsageVersion.validated)
        let shouldCheckVersion = (d.object(forKey: Self.lastGoodVersionCheckedKey) as? Date)
            .map { Date().timeIntervalSince($0) >= 86_400 } ?? true
        // Searching older releases downloads each one, so after a search finds nothing, wait an hour.
        let searchOlder = (d.object(forKey: Self.olderSearchFailedKey) as? Date)
            .map { Date().timeIntervalSince($0) >= 3_600 } ?? true
        Task {
            let env = await self.loadEnv()
            let result = await Task.detached(priority: .utility) {
                CCUsage.fetch(env: env, since: since, until: until, timezone: timezone,
                              lastGood: lastGood, searchOlder: searchOlder)
            }.value
            self.isRefreshing = false
            switch result {
            case .success(let fetched):
                if fetched.foundBySearch, let v = fetched.fallbackVersion {
                    d.set(v, forKey: Self.lastGoodVersionKey)
                    d.removeObject(forKey: Self.olderSearchFailedKey)
                }
                do {
                    let r = try UsageReport.decode(fetched.data)
                    self.localApiCosts = r.costsByDay
                    let now = Date()
                    self.localLastUpdated = now
                    self.lastUpdated = now
                    self.error = nil
                    self.fallbackVersion = fetched.fallbackVersion
                    self.recomputeCosts()
                    try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fetched.data.write(to: Self.cacheURL, options: .atomic)
                } catch {
                    self.error = "Couldn't read ccusage output."
                }
            case .failure(let e):
                self.error = e.message
                if searchOlder, !e.timedOut { d.set(Date(), forKey: Self.olderSearchFailedKey) }
            }
            // After a good `@latest` run, note which version that was (daily), so a later failure
            // of `@latest` has something to fall back to.
            guard shouldCheckVersion, case .success(let fetched) = result, fetched.fallbackVersion == nil else { return }
            let version = await Task.detached(priority: .utility) { CCUsage.latestVersion(env: env) }.value
            UserDefaults.standard.set(Date(), forKey: Self.lastGoodVersionCheckedKey)
            if let version { UserDefaults.standard.set(version, forKey: Self.lastGoodVersionKey) }
        }
    }

    func refreshRemote(_ host: String, since: String? = nil, until: String? = nil, timezone: String? = nil) {
        guard !isSample, !refreshingRemotes.contains(host),
              remoteHosts.contains(where: { $0.host == host }) else { return }
        let s = since ?? Self.yyyymmdd(Calendar.current.date(byAdding: .day, value: -34, to: Date())!)
        let u = until ?? Self.yyyymmdd(Date())
        let tz = timezone ?? TimeZone.current.identifier
        refreshingRemotes.insert(host)
        lastRemoteAttempt[host] = Date()
        remoteStatuses[host, default: RemoteStatus()].isRefreshing = true
        Task {
            let env = await self.loadEnv()
            let result = await Task.detached(priority: .utility) {
                CCUsage.fetchRemote(host: host, env: env, since: s, until: u, timezone: tz)
            }.value
            self.refreshingRemotes.remove(host)
            guard self.remoteHosts.contains(where: { $0.host == host }) else { return }
            switch result {
            case .success(let data):
                do {
                    let r = try UsageReport.decode(data)
                    let now = Date()
                    self.remoteApiCosts[host] = r.costsByDay
                    self.remoteStatuses[host] = RemoteStatus(lastUpdated: now, error: nil, isRefreshing: false)
                    if self.localLastUpdated == nil { self.lastUpdated = now }
                    self.recomputeCosts()
                    try? FileManager.default.createDirectory(at: Self.remoteCacheDir, withIntermediateDirectories: true)
                    try? data.write(to: Self.remoteCacheURL(for: host), options: .atomic)
                } catch {
                    self.remoteStatuses[host, default: RemoteStatus()].isRefreshing = false
                    self.remoteStatuses[host]?.error = "Couldn't read remote ccusage output."
                }
            case .failure(let e):
                self.remoteStatuses[host, default: RemoteStatus()].isRefreshing = false
                self.remoteStatuses[host]?.error = e.message
            }
        }
    }

    private static func yyyymmdd(_ d: Date) -> String { dayKey(d).replacingOccurrences(of: "-", with: "") }

    // MARK: Login item

    func setStartAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Login item change failed: \(error)")
        }
        loginStatus = SMAppService.mainApp.status
    }

    func refreshLoginStatus() {
        guard !isSample else { return }
        loginStatus = SMAppService.mainApp.status
    }

    // MARK: Update check (at most once a day)

    /// The version to update to, as this Mac's npm sees it. (Older builds kept the public registry's
    /// `latest` under "latestVersion", which a corporate npm filter may refuse, so it's a new key.)
    private static let updateTargetKey = "updateTarget"

    /// `manual` is the "Check for updates" button: it skips the once-a-day limit and reports back.
    func checkForUpdate(manual: Bool = false) {
        guard !isSample else { return }
        let d = UserDefaults.standard
        let current = Self.appVersion
        if !manual, let target = d.string(forKey: Self.updateTargetKey), Version.isNewer(target, than: current) {
            updateAvailable = target
            maybeAutoUpdate()
        }
        if manual {
            guard manualCheck != .checking else { return }
            manualCheck = .checking
        } else if let last = d.object(forKey: "lastUpdateCheck") as? Date, Date().timeIntervalSince(last) < 86_400 {
            return
        }
        d.set(Date(), forKey: "lastUpdateCheck")
        Task {
            // Ask this Mac's npm, not the public registry: its list is what npx will actually
            // install here. A corporate filter that holds back new releases leaves them out.
            let env = await self.loadEnv()
            let info = await Task.detached(priority: .utility) {
                Shell.packageInfo("ai-spend-bar", env: env)
            }.value
            guard let info else {
                if manual { manualCheck = .failed }
                return
            }
            let target = Version.newestUpdate(in: info.versions, current: current)
            if let target { d.set(target, forKey: Self.updateTargetKey) } else { d.removeObject(forKey: Self.updateTargetKey) }
            updateAvailable = target
            if manual { manualCheck = target == nil ? .upToDate : .idle }
            maybeAutoUpdate()
        }
    }

    /// Drops a finished manual check's result so it doesn't linger for days. A check still
    /// running keeps going and shows its result next time.
    func clearManualCheckResult() {
        if manualCheck != .checking { manualCheck = .idle }
    }

    // MARK: Updating

    /// Automatic updates: quietly run the same installer people used to install the app.
    /// Keeps trying a version but backs off (see `AutoUpdate`), so a failing update doesn't loop.
    func maybeAutoUpdate() {
        guard autoUpdate, let v = updateAvailable else { return }
        let d = UserDefaults.standard
        // Older builds stored only the version they tried, once: count that as one try, due now.
        let sameVersion = d.string(forKey: "autoUpdateTried") == v
        let attempts = sameVersion ? max(d.integer(forKey: "autoUpdateAttempts"), 1) : 0
        let lastTry = sameVersion ? d.object(forKey: "autoUpdateLastTry") as? Date : nil
        guard AutoUpdate.isDue(attempts: attempts, lastTry: lastTry) else { return }
        d.set(v, forKey: "autoUpdateTried")
        d.set(attempts + 1, forKey: "autoUpdateAttempts")
        d.set(Date(), forKey: "autoUpdateLastTry")
        installUpdate()
    }

    /// Runs `npx ai-spend-bar@<version>` (fresh from npm, not a cached version list), which quits this
    /// app, replaces it in ~/Applications and reopens it. The exact version, not `@latest`: where npm
    /// holds back new releases, `latest` can name one it won't install.
    func installUpdate() {
        guard !isSample, !isUpdating, Self.isInstalledCopy else { return }
        isUpdating = true
        let spec = "ai-spend-bar@" + (updateAvailable.flatMap(CCUsageVersion.validated) ?? "latest")
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AI Spend Bar/update.log")
        Task {
            let env = await self.loadEnv()
            let started = await Task.detached(priority: .utility) {
                Shell.launch("npx", ["--yes", "--prefer-online", spec], env: env, log: log) {
                    // Still running after the installer finished means it failed; let the user retry.
                    Task { @MainActor in self.isUpdating = false }
                }
            }.value
            if !started { self.isUpdating = false }
        }
    }

}

struct ShellError: Error {
    let message: String
    var timedOut = false
}

/// Runs `ccusage@latest`; if that fails (say the registry can't resolve the newest release),
/// retries with the last version that worked so usage keeps updating. With no such version
/// (a fresh install) or if it fails too, tries a few other releases this Mac's npm lists, newest first.
enum CCUsage {
    struct Fetched: Sendable {
        let data: Data
        let fallbackVersion: String?
        /// The fallback came from searching older releases, so it's a new last-good version.
        var foundBySearch = false
    }

    static let olderReleasesToTry = 3

    static func fetch(env: [String: String], since: String, until: String, timezone: String? = nil,
                      lastGood: String?, searchOlder: Bool) -> Result<Fetched, ShellError> {
        var args = ["daily", "--json", "--by-agent", "--since", since, "--until", until]
        if let tz = timezone.flatMap(SSHCommand.validatedTimezone) {
            args += ["--timezone", tz]
        }
        let e: ShellError
        switch Shell.runCCUsage(version: "latest", args, env: env, timeout: 90) {
        case .success(let data): return .success(Fetched(data: data, fallbackVersion: nil))
        case .failure(let err): e = err
        }
        // A timeout would likely repeat, and doubling the wait helps nobody.
        guard !e.timedOut else { return .failure(e) }
        if let v = lastGood {
            switch Shell.runCCUsage(version: v, args, env: env, timeout: 90) {
            case .success(let data): return .success(Fetched(data: data, fallbackVersion: v))
            case .failure(let err) where err.timedOut: return .failure(e)
            case .failure: break
            }
        }
        guard searchOlder else { return .failure(e) }
        let info = Shell.packageInfo("ccusage", env: env)
        // `latest` just failed; everything else this Mac's npm lists is fair game, newest first.
        let tried = Set([lastGood, info?.latest].compactMap { $0 })
        for v in CCUsageVersion.candidates(info?.versions ?? [], excluding: tried, limit: olderReleasesToTry) {
            switch Shell.runCCUsage(version: v, args, env: env, timeout: 90) {
            case .success(let data): return .success(Fetched(data: data, fallbackVersion: v, foundBySearch: true))
            case .failure(let err) where err.timedOut: return .failure(e)
            case .failure: continue
            }
        }
        return .failure(e)
    }

    static func latestVersion(env: [String: String]) -> String? {
        guard case .success(let out) = Shell.runCCUsage(version: "latest", ["--version"], env: env, timeout: 60) else { return nil }
        return String(data: out, encoding: .utf8).flatMap(CCUsageVersion.parse)
    }

    static func fetchRemote(host: String, env: [String: String], since: String, until: String,
                            timezone: String?) -> Result<Data, ShellError> {
        guard let cmd = SSHCommand.remoteCCUsageCommand(since: since, until: until, timezone: timezone) else {
            return .failure(ShellError(message: "Invalid date range for remote ccusage."))
        }
        return Shell.runSSH(host: host, command: cmd, env: env, timeout: 45)
    }
}

enum Shell {
    /// Environment with the user's login-shell PATH, SSH_AUTH_SOCK, Homebrew paths, and CLAUDE_CONFIG_DIR.
    static func userEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        // Interactive login shell so ~/.zshrc runs too (nvm, volta, fnm, SSH agents usually live there).
        // Markers separate values from anything the rc files print.
        let shell = env["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
        let probe = #"printf '__AIUB_PATH__%s\n__AIUB_SSH_AUTH_SOCK__%s\n' "$PATH" "$SSH_AUTH_SOCK""#
        if case .success(let out) = run(shell, ["-ilc", probe], env: env, timeout: 10),
           let text = String(data: out, encoding: .utf8) {
            let lines = text.components(separatedBy: "\n")
            if let line = lines.last(where: { $0.hasPrefix("__AIUB_PATH__") }) {
                let p = String(line.dropFirst("__AIUB_PATH__".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty { path = p }
            }
            if let line = lines.last(where: { $0.hasPrefix("__AIUB_SSH_AUTH_SOCK__") }) {
                let sock = String(line.dropFirst("__AIUB_SSH_AUTH_SOCK__".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sock.isEmpty { env["SSH_AUTH_SOCK"] = sock }
            }
        }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + path
        let dirs = claudeConfigDirs()
        if !dirs.isEmpty { env["CLAUDE_CONFIG_DIR"] = dirs.joined(separator: ",") }
        return env
    }

    static func claudeConfigDirs() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: home.path)) ?? []
        return names.filter { $0.hasPrefix(".claude") }.sorted().compactMap { name in
            let dir = home.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            var projIsDir: ObjCBool = false
            let hasProjects = fm.fileExists(atPath: dir.appendingPathComponent("projects").path, isDirectory: &projIsDir) && projIsDir.boolValue
            let hasSettings = fm.fileExists(atPath: dir.appendingPathComponent("settings.json").path)
            return hasProjects || hasSettings ? dir.path : nil
        }
    }

    /// Starts `name` (found on PATH) without waiting; output goes to `log`. Returns false if it couldn't start.
    static func launch(_ name: String, _ args: [String], env: [String: String], log: URL,
                       onExit: @escaping @Sendable () -> Void) -> Bool {
        guard let exe = findExecutable(name, path: env["PATH"] ?? "") else { return false }
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: log) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        p.standardOutput = out; p.standardError = out; p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { _ in onExit() }
        do { try p.run() } catch { return false }
        return true
    }

    /// `npm view <name> versions dist-tags`, through this Mac's npm config (registry, proxies,
    /// filters), so it lists what npx can install here. Nil if npm isn't there or can't say.
    static func packageInfo(_ name: String, env: [String: String]) -> NPMPackageInfo? {
        guard let npm = findExecutable("npm", path: env["PATH"] ?? ""),
              case .success(let out) = run(npm, ["view", name, "versions", "dist-tags", "--json", "--prefer-online"],
                                           env: env, timeout: 30)
        else { return nil }
        return NPMPackageInfo.parse(out)
    }

    static func findExecutable(_ name: String, path: String) -> String? {
        path.split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `version` is "latest" or a plain semver from `CCUsageVersion.validated`. A pinned version
    /// never changes, so npx uses its cached copy rather than asking the registry again.
    static func runCCUsage(version: String, _ args: [String], env: [String: String],
                           timeout: TimeInterval) -> Result<Data, ShellError> {
        guard let npx = findExecutable("npx", path: env["PATH"] ?? "") else {
            return .failure(ShellError(message: "Node.js is needed. Install it, then run npx ai-spend-bar again."))
        }
        let offline = version == "latest" ? [] : ["--prefer-offline"]
        return run(npx, ["--yes"] + offline + ["ccusage@\(version)"] + args, env: env, timeout: timeout)
    }

    static func runSSH(host: String, command: String, env: [String: String],
                       timeout: TimeInterval) -> Result<Data, ShellError> {
        guard let validHost = RemoteHost.validated(host) else {
            return .failure(ShellError(message: "Invalid SSH host."))
        }
        let sshPath = findExecutable("ssh", path: env["PATH"] ?? "/usr/bin")
            ?? (FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") ? "/usr/bin/ssh" : nil)
        guard let ssh = sshPath else {
            return .failure(ShellError(message: "ssh binary not found."))
        }
        let controlPath = sshControlPath()
        let args = SSHCommand.sshArgs(host: validHost, remoteCommand: command, controlPath: controlPath)
        let raw = runRaw(ssh, args, env: env, timeout: timeout)
        if let launchError = raw.launchError {
            return .failure(ShellError(message: launchError))
        }
        if raw.timedOut {
            return .failure(ShellError(message: "Timed out connecting to \(validHost)", timedOut: true))
        }
        guard raw.exitCode == 0 else {
            return .failure(ShellError(message: SSHCommand.errorSummary(raw.stderr, exitCode: raw.exitCode, host: validHost)))
        }
        return .success(raw.data)
    }

    private static func sshControlPath() -> String? {
        let fm = FileManager.default
        let tempSubdir = fm.temporaryDirectory.appendingPathComponent("s", isDirectory: true).path
        if SSHCommand.fitsControlPath(tempSubdir),
           (try? fm.createDirectory(atPath: tempSubdir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])) != nil {
            return "\(tempSubdir)/%C"
        }
        let fallbackDir = "/tmp/aiub-\(getuid())"
        guard SSHCommand.fitsControlPath(fallbackDir) else { return nil }
        try? fm.createDirectory(atPath: fallbackDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        guard var attrs = try? fm.attributesOfItem(atPath: fallbackDir),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              attrs[.ownerAccountID] as? NSNumber == NSNumber(value: getuid())
        else { return nil }
        if ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 != 0 {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fallbackDir)
            guard let refreshed = try? fm.attributesOfItem(atPath: fallbackDir),
                  ((refreshed[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 == 0
            else { return nil }
            attrs = refreshed
        }
        _ = attrs
        return "\(fallbackDir)/%C"
    }

    private struct RawRunResult {
        let data: Data
        let stderr: String
        let exitCode: Int32
        let timedOut: Bool
        let launchError: String?
    }

    static func run(_ exe: String, _ args: [String], env: [String: String], timeout: TimeInterval) -> Result<Data, ShellError> {
        let raw = runRaw(exe, args, env: env, timeout: timeout)
        if let launchError = raw.launchError {
            return .failure(ShellError(message: launchError))
        }
        if raw.timedOut {
            return .failure(ShellError(message: "ccusage took longer than \(Int(timeout))s and was stopped.", timedOut: true))
        }
        guard raw.exitCode == 0 else {
            let msg = NPMError.summary(raw.stderr)
            return .failure(ShellError(message: "ccusage failed: " + (msg ?? "exit \(raw.exitCode)")))
        }
        return .success(raw.data)
    }

    private static func runRaw(_ exe: String, _ args: [String], env: [String: String], timeout: TimeInterval) -> RawRunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            return RawRunResult(data: Data(), stderr: "", exitCode: -1, timedOut: false,
                                launchError: "Couldn't start \(exe): \(error.localizedDescription)")
        }

        var timedOut = false
        let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        // Read stderr concurrently so neither pipe can fill up and block the child.
        var errData = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        g.wait()
        p.waitUntilExit()
        killer.cancel()

        let stderr = String(data: errData, encoding: .utf8) ?? ""
        return RawRunResult(data: data, stderr: stderr, exitCode: p.terminationStatus, timedOut: timedOut, launchError: nil)
    }
}

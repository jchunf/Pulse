import Foundation
import os
import PulseCore
import PulsePlatform

#if canImport(SwiftUI) && canImport(AppKit)
import SwiftUI
import AppKit
import Charts
import Combine

@main
struct PulseApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            HealthMenuView(
                model: appDelegate.healthModel,
                onPause: { duration in appDelegate.pauseCollector(duration: duration) },
                onResume: { appDelegate.resumeCollector() },
                onShowBriefing: { appDelegate.requestShowBriefing() },
                onGenerateReport: { appDelegate.generateWeeklyReport() },
                onGenerateReportPDF: { appDelegate.generateWeeklyReportPDF() },
                onExportData: { appDelegate.exportData() },
                onCheckForUpdates: { appDelegate.updateController.checkForUpdates() }
            )
        } label: {
            // Use a different SF Symbol when collection is paused or
            // permissions are missing so the user can read state at a
            // glance from the menu bar. Wraps the raw Image so we can
            // host an invisible listener that opens the daily briefing
            // window when AppDelegate decides it's time (first wake of
            // the day, or the user asks explicitly via the menu).
            MenuBarLabel(
                model: appDelegate.healthModel,
                anomalyMonitor: appDelegate.anomalyMonitor,
                briefingTrigger: appDelegate.briefingTrigger,
                privacyAuditTrigger: appDelegate.privacyAuditTrigger,
                onboardingTrigger: appDelegate.onboardingTrigger,
                yearWrappedTrigger: appDelegate.yearWrappedTrigger
            )
        }
        .menuBarExtraStyle(.window)

        Window("Pulse Dashboard", id: "dashboard") {
            DashboardView(
                model: appDelegate.dashboardModel,
                healthModel: appDelegate.healthModel,
                crashBeacon: appDelegate.crashBeacon
            )
        }
        .defaultSize(width: 720, height: 480)

        Window("Yesterday in Pulse", id: "briefing") {
            DailyBriefingView(model: appDelegate.briefingModel)
        }
        .defaultSize(width: 420, height: 460)
        .windowResizability(.contentSize)

        Window("Privacy audit", id: "privacyAudit") {
            PrivacyAuditView(model: appDelegate.privacyAuditModel)
        }
        .defaultSize(width: 560, height: 520)

        Window("Welcome to Pulse", id: "onboarding") {
            OnboardingView(
                model: appDelegate.onboardingModel,
                onFinish: { appDelegate.finishOnboarding() }
            )
        }
        .defaultSize(width: 600, height: 540)
        .windowResizability(.contentSize)

        // F-24 — year-to-date wrapped. Owns a fresh
        // `YearWrappedModel` per AppDelegate so the snapshot loads
        // each time the window opens (the underlying `EventStore`
        // is the same one the Dashboard uses, so newly-rolled
        // hour summaries show up on subsequent opens).
        Window("Year so far", id: "yearWrapped") {
            YearWrappedView(model: appDelegate.yearWrappedModel)
        }
        .defaultSize(width: 640, height: 720)
        .windowResizability(.contentSize)

        Settings {
            SettingsView(
                goalsStore: appDelegate.goalsStore,
                healthModel: appDelegate.healthModel,
                onOpenPrivacyAudit: { appDelegate.requestShowPrivacyAudit() },
                onPurgeRange: { start, end in
                    try appDelegate.purgeRange(start: start, end: end)
                },
                onCheckForUpdates: { appDelegate.updateController.checkForUpdates() },
                onShowYearWrapped: { appDelegate.requestShowYearWrapped() }
            )
        }
    }
}

/// Wrapper for the menu bar icon so it can host an invisible listener
/// that reacts to briefing triggers from `AppDelegate`. SwiftUI's
/// `@Environment(\.openWindow)` is only available inside views;
/// AppDelegate pings a `PassthroughSubject` and this view translates
/// the ping into the real window open.
struct MenuBarLabel: View {

    @ObservedObject var model: HealthModel
    @ObservedObject var anomalyMonitor: AnomalyMonitor
    let briefingTrigger: PassthroughSubject<Void, Never>
    let privacyAuditTrigger: PassthroughSubject<Void, Never>
    let onboardingTrigger: PassthroughSubject<Void, Never>
    let yearWrappedTrigger: PassthroughSubject<Void, Never>
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: model.menuBarIconName)
                // Let the icon actually *pulse* while the collector is
                // healthy — literalising the app name in the ambient
                // UI. Pauses / permission failures / silent-failure
                // states freeze the icon so the user notices something
                // is up without needing to read text.
                .pulseHeartbeat(
                    active: model.isLivelyCollecting,
                    amplitude: .menuBar
                )
            if anomalyMonitor.hasAnomaly {
                Circle()
                    .fill(PulseDesign.critical)
                    .frame(width: 5, height: 5)
                    .offset(x: 2, y: -2)
                    .accessibilityLabel(Text("Anomaly", bundle: .pulse))
            }
        }
        .onReceive(briefingTrigger) { _ in
            openWindow(id: "briefing")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onReceive(privacyAuditTrigger) { _ in
            openWindow(id: "privacyAudit")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onReceive(onboardingTrigger) { _ in
            openWindow(id: "onboarding")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onReceive(yearWrappedTrigger) { _ in
            openWindow(id: "yearWrapped")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// AppDelegate owns the long-lived runtime objects: the database, the
/// collector actor, and the SwiftUI-observable health model. Construction
/// runs synchronously on the main actor; `applicationDidFinishLaunching`
/// kicks off the actual collection task.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    let healthModel: HealthModel
    let dashboardModel: DashboardModel
    let briefingModel: DailyBriefingModel
    let privacyAuditModel: PrivacyAuditModel
    let onboardingModel: OnboardingModel
    let anomalyMonitor: AnomalyMonitor
    let goalsStore: GoalsStore
    let updateController: UpdateController
    let crashBeacon: CrashBeacon

    /// Passthrough channel the MenuBarLabel listens on to open the
    /// briefing window. AppDelegate fires this on first-wake-of-day and
    /// when the user explicitly picks "Yesterday's briefing" from the
    /// menu — both paths share the same "have we already shown today?"
    /// gate via UserDefaults.
    let briefingTrigger = PassthroughSubject<Void, Never>()

    /// Separate trigger for the privacy-audit window. Uses the same
    /// MenuBarLabel-listens-for-Void pattern so SettingsView can ask
    /// AppDelegate to open a window without itself holding a
    /// `@Environment(\.openWindow)` (Settings scenes run in a nested
    /// environment where that handle is unreliable).
    let privacyAuditTrigger = PassthroughSubject<Void, Never>()

    /// Trigger that asks the MenuBarLabel to open the onboarding window.
    /// Same invisible-listener pattern as briefing / privacy audit; fired
    /// once on `applicationDidFinishLaunching` for first-time users.
    let onboardingTrigger = PassthroughSubject<Void, Never>()

    /// F-24 — fired by Settings → "Open year so far…" or by the
    /// menu bar's wrapped entry. The MenuBarLabel listens for this
    /// and opens the `yearWrapped` window via `openWindow(id:)`.
    let yearWrappedTrigger = PassthroughSubject<Void, Never>()

    /// F-24 — long-lived model behind the year-wrapped window. The
    /// snapshot itself loads on `.task` inside the view, so we just
    /// hand the model around; AppDelegate keeps it alive for the
    /// session.
    let yearWrappedModel: YearWrappedModel

    private let database: PulseDatabase?
    private let runtime: CollectorRuntime?
    private let systemEventEmitter: SystemEventEmitter
    private let appWatcher: NSWorkspaceAppWatcher
    private let lidPowerObserver: LidPowerObserver
    private let focusObserver: FocusObserver
    private let clipboardObserver: ClipboardObserver
    private let titleObserver: AccessibilityTitleObserver
    private var pollTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    override init() {
        UserDefaults.registerPulseDefaults()

        let permissions = PulsePlatform.permissionService()
        let displayRegistry = PulsePlatform.displayRegistry()
        let dbResult = AppDelegate.openOrCreateDatabase()

        self.database = dbResult.database
        if let database = dbResult.database {
            let source = CGEventTapSource(
                permissions: permissions,
                displayRegistry: displayRegistry
            )
            self.runtime = CollectorRuntime(
                database: database,
                eventSource: source,
                permissions: permissions,
                displayRegistry: displayRegistry
            )
        } else {
            self.runtime = nil
        }

        self.systemEventEmitter = SystemEventEmitter()
        self.appWatcher = NSWorkspaceAppWatcher()
        self.lidPowerObserver = LidPowerObserver()
        self.focusObserver = FocusObserver()
        self.clipboardObserver = ClipboardObserver()
        self.titleObserver = AccessibilityTitleObserver()

        self.healthModel = HealthModel(
            permissionService: permissions,
            errorMessage: dbResult.errorMessage
        )
        self.goalsStore = GoalsStore()
        self.updateController = UpdateController()
        // Must be constructed once, **early**, during AppDelegate init:
        // its init records the launch timestamp and clears the
        // graceful-shutdown flag. Any later crash before
        // `applicationWillTerminate` runs will leave the flag at
        // false, which the next launch reads as "crashed".
        self.crashBeacon = CrashBeacon()
        self.dashboardModel = DashboardModel(
            store: dbResult.database.map { EventStore(database: $0) },
            goalsStore: self.goalsStore
        )
        self.briefingModel = DailyBriefingModel(
            store: dbResult.database.map { EventStore(database: $0) }
        )
        self.privacyAuditModel = PrivacyAuditModel(
            store: dbResult.database.map { EventStore(database: $0) }
        )
        self.anomalyMonitor = AnomalyMonitor(
            store: dbResult.database.map { EventStore(database: $0) }
        )
        self.onboardingModel = OnboardingModel(permissionService: permissions)
        self.yearWrappedModel = YearWrappedModel(
            store: dbResult.database.map { EventStore(database: $0) }
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { [weak self] in await self?.bootCollector() }
        startHealthPolling()
        registerWakeObserver()
        anomalyMonitor.start()
        // Give the MenuBarLabel's PassthroughSubject listener a beat to
        // attach before we fire; otherwise the first-day trigger can miss.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run {
                guard let self else { return }
                if !OnboardingModel.hasCompleted() {
                    // Brand-new install. Show onboarding before nudging
                    // any retention surfaces; the briefing / weekly
                    // report trigger off "first day" gates that wouldn't
                    // make sense on the very first launch anyway.
                    self.onboardingTrigger.send(())
                } else {
                    self.showBriefingIfDueToday()
                    self.generateWeeklyReportIfDue()
                }
            }
        }
    }

    /// Closes out the onboarding flow: marks the gate done (the model's
    /// "Open Pulse" button already did this, but a redundant write is
    /// safe) and dismisses the window. The user lands on a Mac with the
    /// menu bar icon live; from there one click opens the Dashboard,
    /// which is the spec from `docs/06-onboarding-permissions.md` §五.
    func finishOnboarding() {
        OnboardingModel.markCompleted()
        for window in NSApp.windows where window.identifier?.rawValue == "onboarding" {
            window.close()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTask?.cancel()
        systemEventEmitter.stop()
        appWatcher.stop()
        lidPowerObserver.stop()
        focusObserver.stop()
        clipboardObserver.stop()
        titleObserver.stop()
        anomalyMonitor.stop()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        // F-49b: stamp the graceful-shutdown flag. Reaching this
        // method means NSApplication got a clean terminate signal —
        // Cmd+Q, NSApplicationDelegate.applicationShouldTerminate
        // confirmation, Sparkle-initiated restart, or a user logout.
        // Kill -9 / SIGSEGV / force-quit bypasses this entirely, so
        // the next launch's CrashBeacon init detects the mismatch.
        crashBeacon.recordGracefulShutdown()
        Task { [runtime] in await runtime?.stop() }
    }

    // MARK: - User actions

    /// Pause the collector for the requested duration. Fire-and-forget;
    /// the HealthModel poll picks up the new pause state within 1s.
    func pauseCollector(duration: TimeInterval) {
        guard let runtime else { return }
        Task { await runtime.pause(reason: .userPause, duration: duration) }
    }

    /// Cancel any active pause immediately.
    func resumeCollector() {
        guard let runtime else { return }
        Task { await runtime.resume() }
    }

    /// Force-show the daily briefing window from a user action (menu bar).
    /// Skips the "already shown today" gate because the user explicitly
    /// asked — but still updates the gate so the automatic path doesn't
    /// re-show later the same day.
    func requestShowBriefing() {
        Self.markBriefingShownToday()
        Task { [weak self] in
            await self?.briefingModel.load(for: .yesterday)
            await MainActor.run { self?.briefingTrigger.send(()) }
        }
    }

    /// Loads the privacy-audit snapshot and asks the MenuBarLabel
    /// listener to open the window. Called from the Settings button.
    func requestShowPrivacyAudit() {
        Task { [weak self] in
            await self?.privacyAuditModel.reload()
            await MainActor.run { self?.privacyAuditTrigger.send(()) }
        }
    }

    /// F-24 — triggers the "Year so far" window. The view itself
    /// loads its snapshot via `.task` so we don't pre-load here.
    /// Same MenuBarLabel-listens-for-Void pattern as briefing /
    /// privacy audit so SettingsView doesn't need its own
    /// `@Environment(\.openWindow)`.
    func requestShowYearWrapped() {
        yearWrappedTrigger.send(())
    }

    /// F-47 — user-initiated purge of every data row whose timestamp
    /// falls in `[start, end)`. Runs on a background queue; throws
    /// back to the caller if the database is unavailable or the
    /// write transaction fails so the Settings sheet can surface
    /// the error instead of silently lying about "done".
    func purgeRange(start: Date, end: Date) throws -> RangePurgeResult {
        guard let database else {
            throw PurgeError.databaseUnavailable
        }
        let store = EventStore(database: database)
        return try store.purgeRange(start: start, end: end)
    }

    enum PurgeError: LocalizedError {
        case databaseUnavailable

        var errorDescription: String? {
            switch self {
            case .databaseUnavailable:
                return String(
                    localized: "Database is not available — permission or storage issue.",
                    bundle: .pulse,
                    comment: "F-47 error — no database to purge against."
                )
            }
        }
    }

    /// Exports the last 30 days + today as a JSON document the user can
    /// pipe into their own tooling (Obsidian, spreadsheets, personal
    /// scripts). Opens Finder at the resulting file.
    func exportData() {
        guard let database else { return }
        let store = EventStore(database: database)
        Task.detached {
            do {
                let bundle = try store.buildExportBundle()
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(bundle)
                let url = try Self.writeExportToDisk(data: data, endingAt: Date())
                await MainActor.run {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                #if DEBUG
                print("export failed: \(error)")
                #endif
            }
        }
    }

    private nonisolated static func writeExportToDisk(data: Data, endingAt: Date) throws -> URL {
        let fm = FileManager.default
        let support = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = support
            .appendingPathComponent("Pulse", isDirectory: true)
            .appendingPathComponent("exports", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let comps = calendar.dateComponents([.year, .month, .day], from: endingAt)
        let stamp = String(format: "%04d-%02d-%02d",
                           comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        let url = dir.appendingPathComponent("pulse-export-\(stamp).json")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// User-initiated weekly report generation. Writes an HTML file to
    /// `~/Library/Application Support/Pulse/reports/` and opens it in
    /// the default browser. Fails silently on I/O errors; a future slice
    /// can surface them through HealthModel.errorMessage.
    func generateWeeklyReport() {
        guard let database else { return }
        let store = EventStore(database: database)
        Task.detached {
            do {
                let report = try store.weeklyReport(endingAt: Date())
                let html = WeeklyReportRenderer.renderLocalized(report: report)
                let url = try WeeklyReportRenderer.writeToDisk(html: html, endingAt: Date())
                _ = await MainActor.run { NSWorkspace.shared.open(url) }
            } catch {
                #if DEBUG
                print("weekly report failed: \(error)")
                #endif
            }
        }
    }

    /// F-06 — same weekly report as `generateWeeklyReport()` but
    /// rendered through `WKWebView.pdf(...)` into a PDF file. The
    /// HTML pipeline is reused as-is; PDF is strictly a presentation
    /// layer on top. Reveals the resulting file in Finder on success.
    ///
    /// `WKWebView` is main-actor-bound and `makePDF` suspends while
    /// WebKit completes its load, so the outer `Task` inherits
    /// AppDelegate's `@MainActor` isolation rather than running on a
    /// detached executor. The DB read (`weeklyReport`) is a small
    /// handful of rows — cheap enough on main.
    func generateWeeklyReportPDF() {
        guard let database else { return }
        let store = EventStore(database: database)
        let endingAt = Date()
        Task {
            do {
                let report = try store.weeklyReport(endingAt: endingAt)
                let html = WeeklyReportRenderer.renderLocalized(report: report)
                let pdfData = try await WeeklyReportPDFRenderer.makePDF(html: html)
                let url = try WeeklyReportPDFRenderer.writeToDisk(
                    pdfData: pdfData,
                    endingAt: endingAt
                )
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                #if DEBUG
                print("weekly PDF report failed: \(error)")
                #endif
            }
        }
    }

    // MARK: - Daily briefing gate

    private static let briefingGateKey = "pulse.briefing.lastShownDay"

    private static func todayKey(now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let comps = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d",
                      comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private static func markBriefingShownToday() {
        UserDefaults.standard.set(todayKey(), forKey: briefingGateKey)
    }

    private func showBriefingIfDueToday() {
        let today = Self.todayKey()
        let lastShown = UserDefaults.standard.string(forKey: Self.briefingGateKey)
        guard lastShown != today else { return }
        Self.markBriefingShownToday()
        Task { [weak self] in
            await self?.briefingModel.load(for: .yesterday)
            await MainActor.run { self?.briefingTrigger.send(()) }
        }
    }

    private func registerWakeObserver() {
        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showBriefingIfDueToday()
                self?.generateWeeklyReportIfDue()
            }
        }
    }

    // MARK: - Weekly report auto-trigger

    private static let reportWeekKey = "pulse.report.lastGeneratedISOWeek"

    /// ISO-week key ("2026-W16") used to detect "a new week has started
    /// since we last generated". ISO weeks start on Monday, so dropping
    /// the report on Monday morning is a natural side effect.
    private static func currentISOWeekKey(now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .current
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        return String(format: "%04d-W%02d",
                      comps.yearForWeekOfYear ?? 0, comps.weekOfYear ?? 0)
    }

    private func generateWeeklyReportIfDue() {
        let currentKey = Self.currentISOWeekKey()
        let lastKey = UserDefaults.standard.string(forKey: Self.reportWeekKey)
        guard lastKey != currentKey else { return }
        UserDefaults.standard.set(currentKey, forKey: Self.reportWeekKey)
        generateWeeklyReport()
    }

    // MARK: - Private

    private func bootCollector() async {
        guard let runtime else { return }
        do {
            try await runtime.start()
        } catch {
            await MainActor.run { healthModel.recordStartupError(error) }
            return
        }
        // Start auxiliary sources and pipe them into the runtime.
        let feed: @Sendable (DomainEvent) -> Void = { event in
            Task.detached {
                await runtime.ingestExternalEvent(event)
            }
        }
        systemEventEmitter.start(handler: feed)
        appWatcher.start(handler: feed)
        lidPowerObserver.start(handler: feed)
        focusObserver.start(handler: feed)
        clipboardObserver.start(handler: feed)
        titleObserver.start(handler: feed)
    }

    private func startHealthPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if let runtime = self.runtime {
                    let snapshot = await runtime.healthSnapshot()
                    await MainActor.run { self.healthModel.update(snapshot) }
                } else {
                    await MainActor.run { self.healthModel.refreshPermissionsOnly() }
                }
            }
        }
    }

    private static func openOrCreateDatabase() -> (database: PulseDatabase?, errorMessage: String?) {
        do {
            let url = try AppDelegate.databaseURL()
            let database = try PulseDatabase.open(at: url)
            return (database, nil)
        } catch {
            return (nil, "Failed to open database: \(error.localizedDescription)")
        }
    }

    private static func databaseURL() throws -> URL {
        let fm = FileManager.default
        let support = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = support.appendingPathComponent("Pulse", isDirectory: true)
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appendingPathComponent("pulse.db")
    }
}

/// Observable data exposed to SwiftUI. Updated on the main actor; views
/// observe the published `snapshot` and `errorMessage`.
@MainActor
final class HealthModel: ObservableObject {

    @Published private(set) var snapshot: HealthSnapshot
    @Published private(set) var errorMessage: String?

    private let permissionService: PermissionService

    init(permissionService: PermissionService, errorMessage: String? = nil) {
        self.permissionService = permissionService
        self.errorMessage = errorMessage
        self.snapshot = HealthModel.bootstrapSnapshot(
            permissions: permissionService.snapshot(at: Date())
        )
    }

    func update(_ snapshot: HealthSnapshot) {
        self.snapshot = snapshot
    }

    func refreshPermissionsOnly() {
        let permissions = permissionService.snapshot(at: Date())
        self.snapshot = HealthSnapshot(
            capturedAt: Date(),
            isRunning: false,
            pause: snapshot.pause,
            permissions: permissions,
            writer: snapshot.writer,
            rollupStamps: snapshot.rollupStamps,
            l0Counts: snapshot.l0Counts,
            databaseFileSizeBytes: snapshot.databaseFileSizeBytes,
            lastWriteAt: snapshot.lastWriteAt
        )
    }

    func recordStartupError(_ error: Error) {
        self.errorMessage = String.localizedStringWithFormat(
            NSLocalizedString("Couldn't start the collector: %@", bundle: .pulse, comment: ""),
            error.localizedDescription
        )
    }

    var menuBarIconName: String {
        if errorMessage != nil { return "exclamationmark.triangle" }
        if !snapshot.permissions.isAllRequiredGranted { return "exclamationmark.triangle" }
        if snapshot.pause.isActive { return "pause.circle" }
        if snapshot.isSilentlyFailing { return "exclamationmark.circle" }
        return "waveform.path.ecg"
    }

    /// `true` when the collector is in a healthy steady state and the
    /// menu-bar icon should breathe. Any abnormal state (missing
    /// permissions / paused / silently failing / error) returns
    /// `false` so the icon freezes — a one-glance "something is off"
    /// signal that doesn't need to be read as text.
    var isLivelyCollecting: Bool {
        errorMessage == nil
            && snapshot.permissions.isAllRequiredGranted
            && !snapshot.pause.isActive
            && !snapshot.isSilentlyFailing
    }

    private static func bootstrapSnapshot(permissions: PermissionSnapshot) -> HealthSnapshot {
        HealthSnapshot(
            capturedAt: Date(),
            isRunning: false,
            pause: PauseController.State(isActive: false, reason: nil, resumesAt: nil),
            permissions: permissions,
            writer: .empty,
            rollupStamps: .empty,
            l0Counts: L0Counts(mouseMoves: 0, mouseClicks: 0, keyEvents: 0),
            databaseFileSizeBytes: nil,
            lastWriteAt: nil
        )
    }
}

// MARK: - Dashboard model

/// Owns the read-side query state for the Dashboard window. Refreshes on a
/// 5-second cadence whenever the window is open. The model holds the
/// `EventStore` directly (rather than going through the runtime actor)
/// because reads are cheap, lock-protected by GRDB, and don't need any of
/// the runtime's gating.
@MainActor
final class DashboardModel: ObservableObject {

    @Published private(set) var summary: TodaySummary?
    @Published private(set) var heatmapCells: [HeatmapCell] = []
    @Published private(set) var heatmapDays: Int = DashboardModel.defaultHeatmapDays
    @Published private(set) var trendPoints: [DailyTrendPoint] = []
    @Published private(set) var longestFocus: FocusSegment?
    @Published private(set) var sessionPosture: SessionPosture = .empty
    @Published private(set) var goalProgress: [GoalProgress] = []
    @Published private(set) var insights: [Insight] = []
    @Published private(set) var continuity: ContinuityStreak?
    @Published private(set) var lidOpensToday: Int = 0
    @Published private(set) var lidOpensTrend: [Int] = []
    @Published private(set) var restToday: RestDay = RestDay(segments: [])
    @Published private(set) var timelineToday: DayTimeline?
    /// F-33 — top shortcuts used today, sorted by count desc.
    @Published private(set) var shortcutsToday: [ShortcutUsageRow] = []
    /// F-13 — top app→app foreground transitions for the day, used by
    /// `AppSankeyCard`. Row count is capped at 12 by the query layer
    /// so the renderer doesn't have to truncate.
    @Published private(set) var appTransitionsToday: [AppTransition] = []
    /// F-14 — recurring app combinations ("work stacks") for the day,
    /// used by `AppCombinationsCard`. Row count capped at 6 by the
    /// query layer.
    @Published private(set) var appCombinationsToday: [AppCombination] = []
    /// F-21 — today's busiest 60-second window of foreground switches,
    /// `nil` when no minute crossed the threshold (default 3).
    @Published private(set) var chaoticMomentToday: ChaoticMoment?
    /// F-40 — chronotype label + 24-hour activity profile across the
    /// past 14 days. `nil` until enough activity is recorded.
    @Published private(set) var chronotype: Chronotype?
    /// F-42 — daily active-hours over the past 30 days. The "digital
    /// weight" trend curve. Always 30 elements; days with no activity
    /// surface as zero.
    @Published private(set) var activityWeight: [ActivityWeightPoint] = []
    /// F-19 — typing-cadence sparkline (per-minute KPM over the last
    /// 60 minutes). Always 60 elements; zero minutes preserved.
    @Published private(set) var keyboardRhythm: KeyboardRhythm = KeyboardRhythm(samples: [])
    /// F-18 — per-minute mouse speed (mm/s) over the last hour.
    /// Always 60 samples. Same shape as `keyboardRhythm` for symmetry.
    @Published private(set) var mouseSpeedRhythm: MouseSpeedRhythm = MouseSpeedRhythm(samples: [])
    /// APM curve — actions (key presses + mouse clicks) per minute over the
    /// last hour. Always 60 samples; zero minutes preserved so gaps render.
    @Published private(set) var apmCurve: ApmCurve = ApmCurve(samples: [])
    /// F-09 — today's time-in-category breakdown for the focus donut.
    @Published private(set) var focusDonut: FocusDonut = .empty
    /// F-08 — 7-day keycode distribution for the keyboard heatmap.
    /// Empty until the user opts into D-K2 capture.
    @Published private(set) var keyCodeDistribution: [KeyCodeCount] = []
    /// F-37 — today's seconds spent in macOS Focus / DND mode.
    /// `0` when no Focus events have been recorded today (which is
    /// also the legitimate "user never enabled Focus" reading).
    @Published private(set) var focusSecondsToday: Int = 0
    /// F-37 — fraction of the elapsed day spent in Focus mode.
    /// Surfaced as the headline "you've been in Focus N% of today".
    @Published private(set) var focusFractionToday: Double = 0
    /// F-32 — clipboard-change count for today.
    @Published private(set) var clipboardChangesToday: Int = 0
    /// F-32 — 24-element hour-of-day distribution of clipboard changes
    /// today. Used by `ClipboardCard`'s sparkline.
    @Published private(set) var clipboardHourly: [Int] = Array(repeating: 0, count: 24)
    /// F-20 — last-7-day left/right keystroke balance from
    /// `day_key_codes`. `nil` until there's enough classified
    /// activity to surface a meaningful ratio.
    @Published private(set) var handBalance: HandBalance?
    /// F-22 — today's passive consumption summary (foreground + idle
    /// + screen-on time attributed by bundle). `.empty` until the day
    /// has at least one qualifying window.
    @Published private(set) var passiveToday: PassiveConsumption = .empty
    /// F-12 — today's peak typing minute, or `nil` before the user has
    /// logged any keystrokes for the day. Surfaces the busiest minute
    /// as a KPM headline on the Dashboard's Focus section.
    @Published private(set) var keyPressPeak: KeyPressPeakMinute?
    /// F-43 — this-week-vs-last-week deltas across the four daily-trend
    /// metrics. `nil` on a fresh install until enough days have rolled
    /// into `hour_summary` for both halves to have data.
    @Published private(set) var weekOverWeek: PeriodComparison?
    /// F-04 — per-display 128×128 density histograms over
    /// `trajectoryDays`. The Card asks a renderer for a `CGImage` off
    /// the main thread via `.task(id:)`, so this struct stays cheap to
    /// publish even when it carries several thousand non-zero cells.
    @Published private(set) var trajectoryTiles: [MouseTrajectoryTileData] = []
    /// F-16 — same shape as `trajectoryTiles`, but the histograms are
    /// per-display click densities (rolled into `day_click_density`)
    /// instead of cursor-dwell densities. Driven by the same refresh
    /// path; the dwell vs. click split is just a toggle on the card.
    @Published private(set) var clickTrajectoryTiles: [MouseTrajectoryTileData] = []
    /// User-selected trajectory window (days). Drives the picker in
    /// `MouseTrajectoryCard`. Setting this triggers a refresh so the
    /// next poll's histogram matches the new window.
    @Published var trajectoryDays: Int = 7 {
        didSet {
            guard trajectoryDays != oldValue else { return }
            Task { await refresh() }
        }
    }
    /// Dwell vs click mode for the heatmap card. Just toggles which
    /// of `trajectoryTiles` / `clickTrajectoryTiles` the card
    /// renders — both are kept warm so flipping the toggle is
    /// instant (no refresh round-trip).
    @Published var trajectoryMode: MouseTrajectoryMode = .dwell
    /// Cumulative mouse-mileage across the whole `mouse_moves` table —
    /// the right input for `LandmarkProgressPanel` ("how close are you
    /// to a Pacific crossing?"). Pre-A61 the panel was wired to today's
    /// distance, which made the larger landmarks (marathon, BJ–GZ,
    /// Pacific) show 0 % forever.
    @Published private(set) var lifetimeMouseDistanceMillimeters: Double = 0
    @Published private(set) var lastRefreshAt: Date?
    @Published private(set) var errorMessage: String?
    @Published private(set) var recentAchievement: LandmarkAchievement?
    /// F-25 — lifetime-scale celebration. Fires at most once per
    /// landmark per user (persistence is not day-keyed), so the
    /// banner doesn't replay every day the user crosses "marathon"
    /// again today. Larger landmarks like "Pacific" or "equator"
    /// effectively become rare, earned events.
    @Published private(set) var recentLifetimeAchievement: LandmarkAchievement?

    private let store: EventStore?
    private let goalsStore: GoalsStore
    private let insightEngine = InsightEngine()
    private var refreshTask: Task<Void, Never>?

    /// Default heatmap window (in days). The user can override via the
    /// Settings panel; the `refresh()` loop re-reads the preference on
    /// every tick so changes take effect on the next poll.
    ///
    /// `nonisolated` because `UserDefaults.registerPulseDefaults()` runs
    /// outside the main actor during `AppDelegate.init` — we just need
    /// the constant, not any instance state.
    nonisolated static let defaultHeatmapDays = 7
    /// Weekly trend chart span — fixed at 7 days for MVP; not user-tunable.
    nonisolated static let trendDays = 7
    /// F-43 week-over-week window. Always 14: 7 days "this week" vs
    /// 7 days "last week". The card builder falls back to an even
    /// split if a partial fetch returns fewer rows.
    nonisolated static let weekOverWeekDays = 14
    /// F-11 continuity grid window. 52 × 7 = 364 days, plus one cell so
    /// the newest column is always "this week" regardless of which
    /// weekday today is.
    nonisolated static let continuityDays = 365
    /// F-04 trajectory-density window default. The picker on
    /// `MouseTrajectoryCard` lets the user widen / narrow this at
    /// runtime; 7 covers "my last week" — the obvious default zoom —
    /// and keeps the query under ~20k rows even on a two-display
    /// setup. The actual window in flight is `self.trajectoryDays`,
    /// which is `@Published` so the picker can drive a refresh.
    nonisolated static let defaultTrajectoryDays = 7

    init(store: EventStore?, goalsStore: GoalsStore) {
        self.store = store
        self.goalsStore = goalsStore
        self.alertsController = ThresholdAlertsController()
    }

    private let alertsController: ThresholdAlertsController

    /// Begin polling. Idempotent — calling twice is a no-op. Cadence is
    /// read from `UserDefaults` on every iteration so changes in the
    /// Settings panel take effect without restarting the window.
    func startPolling() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let raw = UserDefaults.standard.double(
                    forKey: PulsePreferenceKey.dashboardRefreshIntervalSeconds
                )
                let seconds = max(1.0, raw > 0 ? raw : Self.defaultRefreshIntervalSeconds)
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }

    /// Default refresh cadence used when the user hasn't overridden it
    /// via the Settings panel. Exposed so `UserDefaults.registerDefaults`
    /// can seed the same value (see the `nonisolated` note above).
    nonisolated static let defaultRefreshIntervalSeconds: Double = 5.0

    /// Reads the heatmap-days preference and clamps to the allowed range.
    /// Centralised so the polling loop and the Settings picker can't drift.
    static func resolvedHeatmapDays() -> Int {
        let raw = UserDefaults.standard.integer(forKey: PulsePreferenceKey.heatmapDays)
        let value = raw > 0 ? raw : defaultHeatmapDays
        return min(30, max(3, value))
    }

    func stopPolling() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// All raw query results from a single refresh tick. `Sendable` so
    /// it can be produced on a detached cooperative task and handed
    /// back to the main actor for application — keeps the ~25 SQLite
    /// reads off the main thread, which previously hitched scrolling
    /// every 5 seconds while the refresh loop ran. Pure data; the
    /// derived values (focus donut, week-over-week split, goal
    /// progress, insights, alerts) are still computed back on main
    /// where they need access to MainActor-bound dependencies
    /// (`goalsStore`, `insightEngine`, `alertsController`).
    private struct RawSnapshot: Sendable {
        var summary: TodaySummary
        var heatmap: [HeatmapCell]
        var trend: [DailyTrendPoint]
        var comparisonTrend: [DailyTrendPoint]
        var focus: FocusSegment?
        var posture: SessionPosture
        var switches: Int
        var continuity: ContinuityStreak
        var lidToday: Int
        var lidTrend: [Int]
        var restDay: RestDay
        var timeline: DayTimeline
        var keyPeak: KeyPressPeakMinute?
        var passive: PassiveConsumption
        var shortcuts: [ShortcutUsageRow]
        var appTransitions: [AppTransition]
        var appCombinations: [AppCombination]
        var chaoticMoment: ChaoticMoment?
        var chronotype: Chronotype?
        var activityWeight: [ActivityWeightPoint]
        var keyboardRhythm: KeyboardRhythm
        var mouseSpeedRhythm: MouseSpeedRhythm
        var apmCurve: ApmCurve
        var keyCodes: [KeyCodeCount]
        var focusSeconds: Int
        var focusFraction: Double
        var clipboardCount: Int
        var clipboardHourly: [Int]
        var handBalance: HandBalance?
        var allAppsToday: [AppUsageRow]
        var trajectoryTiles: [MouseTrajectoryTileData]
        var clickTiles: [MouseTrajectoryTileData]
        var pastLongestFocus: [Int]
        var lifetimeMm: Double
    }

    /// Run every DB read for a single refresh tick. Called from a
    /// detached cooperative task in `refresh()` so the SQLite layer
    /// doesn't block the main actor while a tick is in flight. All
    /// inputs are `Sendable` value types (or `EventStore`, which
    /// declares `Sendable`).
    private nonisolated static func gatherRawSnapshot(
        store: EventStore,
        now: Date,
        dayStart: Date,
        dayEnd: Date,
        heatmapDays: Int,
        trajectoryDays: Int,
        trendDays: Int,
        continuityDays: Int,
        weekOverWeekDays: Int,
        calendar: Calendar
    ) async throws -> RawSnapshot {
        // Round 14 swapped the production DB to `DatabasePool`, which
        // unblocks GRDB's WAL-backed concurrent readers — multiple
        // `database.queue.read { ... }` calls now actually run in
        // parallel across the pool's reader connections. Round 15
        // takes advantage by kicking off each independent dashboard
        // query as an `async let`. Each `async let` becomes a child
        // Task; the parent gathers them with `try await` at the end.
        // The Swift runtime's cooperative pool spreads them across
        // available CPU cores, so the wall-clock cost of a refresh
        // tick collapses from "sum of all query times" to "max of
        // all query times" (modulo pool reader concurrency limits
        // and SQL contention).
        //
        // The `try?` queries below intentionally don't propagate
        // throws — a single-table miss reduces the affected card
        // rather than blanking the whole snapshot. With `async let`
        // we encode the same shape: the right-hand side already
        // swallows errors, so the `await` just retrieves the
        // recovered value.
        async let summary           = try store.todaySummary(start: dayStart, end: dayEnd, capUntil: now)
        async let heatmap           = try store.hourlyHeatmap(endingAt: now, days: heatmapDays)
        async let trend             = try store.dailyTrend(endingAt: now, days: trendDays)
        async let comparisonTrend   = try store.dailyTrend(endingAt: now, days: weekOverWeekDays)
        async let focus             = try store.longestFocusSegment(on: dayStart, now: now)
        async let posture           = try store.sessionPosture(on: dayStart, now: now)
        async let switches          = try store.appSwitchCount(on: dayStart, capUntil: now)
        async let continuity        = try store.continuityStreak(endingAt: now, days: continuityDays)
        async let lidToday          = try store.dailyLidOpens(on: dayStart, capUntil: now)
        async let lidTrend          = try store.lidOpensTrend(endingAt: now, days: trendDays)
        async let restDay           = try store.restSegments(on: dayStart, capUntil: now)
        async let timeline          = try store.dayTimeline(on: dayStart, capUntil: now)
        async let keyPeak           = try store.peakKeyPressMinute(start: dayStart, capUntil: now)
        async let passive           = try store.passiveConsumption(on: dayStart, capUntil: now)
        async let shortcuts         = try store.shortcutLeaderboard(start: dayStart, end: dayEnd, limit: 5)
        async let keyCodes          = try store.keyCodeDistribution(endingAt: now, days: 7)
        // F-09 — limit 200 so the "other" slice is accurate.
        async let allAppsToday      = try store.appUsageRanking(
            start: dayStart,
            end: dayEnd,
            capUntil: now,
            limit: 200
        )
        // Histograms feed the per-display snapshot loops further
        // down; they fan out before the loops run.
        async let trajectoryHistograms = try store.mouseDensity(endingAt: now, days: trajectoryDays)
        async let clickHistograms      = try store.mouseClickDensity(endingAt: now, days: trajectoryDays)

        // The `try?` queries' values are non-throwing once recovered,
        // so they're hoisted into `async let` exactly the same way —
        // the closure just runs the recovery inline.
        async let appTransitionsLet: [AppTransition] = (try? store.appTransitions(start: dayStart, end: now, limit: 12)) ?? []
        async let appCombinationsLet: [AppCombination] = (try? store.appCombinations(
            start: dayStart,
            end: now,
            bucketSeconds: 600,
            minSize: 2,
            limit: 6
        )) ?? []
        async let chaoticMomentLet: ChaoticMoment? = try? store.busiestMultitaskingMinute(
            start: dayStart,
            end: now,
            minSwitches: 3
        )
        async let chronotypeLet: Chronotype? = try? store.chronotype(endingAt: now, days: 14)
        async let activityWeightLet: [ActivityWeightPoint] = (try? store.activityWeight(endingAt: now, days: 30)) ?? []
        async let keyboardRhythmLet: KeyboardRhythm = (try? store.keyboardRhythm(endingAt: now, minutes: 60)) ?? KeyboardRhythm(samples: [])
        async let mouseSpeedRhythmLet: MouseSpeedRhythm = (try? store.mouseSpeed(endingAt: now, minutes: 60)) ?? MouseSpeedRhythm(samples: [])
        async let apmCurveLet: ApmCurve = (try? store.apmCurve(endingAt: now, minutes: 60)) ?? ApmCurve(samples: [])
        async let focusSecondsLet: Int = (try? store.dailyFocusSeconds(on: dayStart, capUntil: now)) ?? 0
        async let focusFractionLet: Double = (try? store.focusFractionToday(on: dayStart, capUntil: now)) ?? 0
        async let clipboardCountLet: Int = (try? store.dailyClipboardChanges(on: dayStart, capUntil: now)) ?? 0
        async let clipboardHourlyLet: [Int] = (try? store.hourlyClipboardChanges(on: dayStart, capUntil: now)) ?? Array(repeating: 0, count: 24)
        async let handBalanceLet: HandBalance? = {
            guard let raw = try? store.handBalance(endingAt: now, days: 7) else { return nil }
            return raw.classifiedTotal >= 200 ? raw : nil
        }()
        async let pastLongestFocusLet: [Int] = (
            (try? store.longestFocusDurationsForPreviousDays(
                endingAt: dayStart,
                days: trendDays - 1
            )) ?? []
        ).compactMap { $0 }
        async let lifetimeMmLet: Double = (try? store.lifetimeMouseDistanceMillimeters()) ?? 0

        // Phase 2 — the per-display snapshot loops. They depend on
        // the histogram results above so they run after those
        // resolve; we await the histograms inline and run the
        // per-display lookups serially (1–3 displays per loop,
        // small fixed cost).
        let trajectoryHistogramsResolved = try await trajectoryHistograms
        var trajectoryTiles: [MouseTrajectoryTileData] = []
        trajectoryTiles.reserveCapacity(trajectoryHistogramsResolved.count)
        for histogram in trajectoryHistogramsResolved {
            let snapshot = try? store.latestDisplaySnapshot(displayId: histogram.displayId)
            trajectoryTiles.append(MouseTrajectoryTileData(histogram: histogram, snapshot: snapshot))
        }
        let clickHistogramsResolved = try await clickHistograms
        var clickTiles: [MouseTrajectoryTileData] = []
        clickTiles.reserveCapacity(clickHistogramsResolved.count)
        for histogram in clickHistogramsResolved {
            let snapshot = try? store.latestDisplaySnapshot(displayId: histogram.displayId)
            clickTiles.append(MouseTrajectoryTileData(histogram: histogram, snapshot: snapshot))
        }

        // Phase 3 — gather every other `async let` result. Throwing
        // queries propagate via `try await`; recovered queries just
        // `await`.
        let appTransitions    = await appTransitionsLet
        let appCombinations   = await appCombinationsLet
        let chaoticMoment     = await chaoticMomentLet
        let chronotype        = await chronotypeLet
        let activityWeight    = await activityWeightLet
        let keyboardRhythm    = await keyboardRhythmLet
        let mouseSpeedRhythm  = await mouseSpeedRhythmLet
        let apmCurve          = await apmCurveLet
        let focusSeconds      = await focusSecondsLet
        let focusFraction     = await focusFractionLet
        let clipboardCount    = await clipboardCountLet
        let clipboardHourly   = await clipboardHourlyLet
        let handBalance       = await handBalanceLet
        let pastLongestFocus  = await pastLongestFocusLet
        let lifetimeMm        = await lifetimeMmLet

        // Throwing async-lets propagate through `try await`. The
        // recovered ones above are already resolved into plain `let`
        // bindings, so they pass into the RawSnapshot init as-is.
        return RawSnapshot(
            summary: try await summary,
            heatmap: try await heatmap,
            trend: try await trend,
            comparisonTrend: try await comparisonTrend,
            focus: try await focus,
            posture: try await posture,
            switches: try await switches,
            continuity: try await continuity,
            lidToday: try await lidToday,
            lidTrend: try await lidTrend,
            restDay: try await restDay,
            timeline: try await timeline,
            keyPeak: try await keyPeak,
            passive: try await passive,
            shortcuts: try await shortcuts,
            appTransitions: appTransitions,
            appCombinations: appCombinations,
            chaoticMoment: chaoticMoment,
            chronotype: chronotype,
            activityWeight: activityWeight,
            keyboardRhythm: keyboardRhythm,
            mouseSpeedRhythm: mouseSpeedRhythm,
            apmCurve: apmCurve,
            keyCodes: try await keyCodes,
            focusSeconds: focusSeconds,
            focusFraction: focusFraction,
            clipboardCount: clipboardCount,
            clipboardHourly: clipboardHourly,
            handBalance: handBalance,
            allAppsToday: try await allAppsToday,
            trajectoryTiles: trajectoryTiles,
            clickTiles: clickTiles,
            pastLongestFocus: pastLongestFocus,
            lifetimeMm: lifetimeMm
        )
    }

    func refresh() async {
        guard let store else {
            errorMessage = String(localized: "Database not available.", bundle: .pulse)
            return
        }
        let now = Date()
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: now)
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let days = Self.resolvedHeatmapDays()
        let trajectoryDays = self.trajectoryDays
        let trendDays = Self.trendDays
        let continuityDays = Self.continuityDays
        let weekOverWeekDays = Self.weekOverWeekDays

        // Run every DB read off the main actor on a detached cooperative
        // task. Previously this loop ran ~25 SQLite reads on the
        // MainActor every 5 seconds, blocking scroll for 50-150ms per
        // tick. With the work moved off main, the only main-thread
        // cost per refresh is the @Published applies below.
        let result: Result<RawSnapshot, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let raw = try await Self.gatherRawSnapshot(
                    store: store,
                    now: now,
                    dayStart: dayStart,
                    dayEnd: dayEnd,
                    heatmapDays: days,
                    trajectoryDays: trajectoryDays,
                    trendDays: trendDays,
                    continuityDays: continuityDays,
                    weekOverWeekDays: weekOverWeekDays,
                    calendar: calendar
                )
                return .success(raw)
            } catch {
                return .failure(error)
            }
        }.value

        let raw: RawSnapshot
        switch result {
        case .success(let snapshot):
            raw = snapshot
        case .failure(let error):
            self.errorMessage = String.localizedStringWithFormat(
                NSLocalizedString("Failed to load summary: %@", bundle: .pulse, comment: ""),
                error.localizedDescription
            )
            return
        }

        // Back on MainActor — derive UI-state from the raw snapshot
        // and apply. These functions touch MainActor-bound state
        // (`goalsStore`, `insightEngine`, `alertsController`) so they
        // belong here, not in `gatherRawSnapshot`.
        let weekOverWeek = PeriodComparisonBuilder.split(from: raw.comparisonTrend)
        let focusDonut = FocusDonutBuilder.build(from: raw.allAppsToday)
        let progress = GoalEvaluator.evaluate(
            goals: goalsStore.enabledGoals(),
            summary: raw.summary,
            longestFocus: raw.focus,
            appSwitchesToday: raw.switches
        )
        let insightContext = InsightContext(
            today: raw.summary,
            pastDailyTrend: Array(raw.trend.dropLast()),
            todayLongestFocus: raw.focus,
            pastLongestFocusSeconds: raw.pastLongestFocus,
            heatmapCells: raw.heatmap,
            continuity: raw.continuity,
            now: now,
            calendar: calendar
        )

        self.summary = raw.summary
        self.heatmapCells = raw.heatmap
        self.heatmapDays = days
        self.trendPoints = raw.trend
        self.longestFocus = raw.focus
        self.sessionPosture = raw.posture
        self.goalProgress = progress
        self.insights = insightEngine.evaluate(context: insightContext)
        self.continuity = raw.continuity
        self.lidOpensToday = raw.lidToday
        self.lidOpensTrend = raw.lidTrend
        self.restToday = raw.restDay
        self.timelineToday = raw.timeline
        self.keyPressPeak = raw.keyPeak
        self.passiveToday = raw.passive
        self.shortcutsToday = raw.shortcuts
        self.appTransitionsToday = raw.appTransitions
        self.appCombinationsToday = raw.appCombinations
        self.chaoticMomentToday = raw.chaoticMoment
        self.chronotype = raw.chronotype
        self.activityWeight = raw.activityWeight
        self.keyboardRhythm = raw.keyboardRhythm
        self.mouseSpeedRhythm = raw.mouseSpeedRhythm
        self.apmCurve = raw.apmCurve
        self.keyCodeDistribution = raw.keyCodes
        self.handBalance = raw.handBalance
        self.focusSecondsToday = raw.focusSeconds
        self.focusFractionToday = raw.focusFraction
        self.clipboardChangesToday = raw.clipboardCount
        self.clipboardHourly = raw.clipboardHourly
        self.focusDonut = focusDonut
        self.weekOverWeek = weekOverWeek
        self.trajectoryTiles = raw.trajectoryTiles
        self.clickTrajectoryTiles = raw.clickTiles
        self.lastRefreshAt = now
        self.errorMessage = nil
        updateAchievementIfNeeded(
            distanceMillimeters: raw.summary.totalMouseDistanceMillimeters,
            now: now
        )
        self.lifetimeMouseDistanceMillimeters = raw.lifetimeMm
        updateLifetimeAchievementIfNeeded(
            lifetimeMillimeters: raw.lifetimeMm,
            now: now
        )
        // F-45 — threshold alerts. Derive "continuous active" from
        // today's rest segments + dayStart; evaluator is pure so
        // the controller just delivers the output.
        let continuousActive = ContinuousActiveDeriver.derive(
            restSegments: raw.restDay.segments.map {
                (startedAt: $0.startedAt, endedAt: $0.endedAt)
            },
            dayStart: dayStart,
            now: now
        )
        alertsController.evaluateAndFire(
            metrics: ThresholdAlertMetrics(
                activeSecondsToday: raw.summary.totalActiveSeconds,
                continuousActiveSeconds: continuousActive
            ),
            now: now
        )
    }

    // MARK: - Milestone achievements (F-25)

    /// Day-keyed storage of the highest landmark index the user has
    /// acknowledged today. Comparing `currentIndex > storedIndex` is what
    /// drives the one-shot achievement banner.
    private static let achievementDayKey = "pulse.achievement.day"
    private static let achievementLandmarkIndexKey = "pulse.achievement.landmarkIndex"

    private func updateAchievementIfNeeded(distanceMillimeters: Double, now: Date) {
        let meters = distanceMillimeters / 1_000.0
        let dayKey = Self.achievementDayString(for: now)
        let storedDay = UserDefaults.standard.string(forKey: Self.achievementDayKey)
        var storedIndex: Int
        if storedDay != dayKey {
            UserDefaults.standard.set(dayKey, forKey: Self.achievementDayKey)
            UserDefaults.standard.set(-1, forKey: Self.achievementLandmarkIndexKey)
            storedIndex = -1
            // New day — clear any stale achievement from yesterday.
            recentAchievement = nil
        } else if UserDefaults.standard.object(forKey: Self.achievementLandmarkIndexKey) == nil {
            storedIndex = -1
        } else {
            storedIndex = UserDefaults.standard.integer(forKey: Self.achievementLandmarkIndexKey)
        }

        let landmarks = LandmarkLibrary.standard.landmarks
        let currentIndex = landmarks.lastIndex(where: { $0.distanceMeters <= meters }) ?? -1
        guard currentIndex > storedIndex, currentIndex >= 0 else { return }
        let landmark = landmarks[currentIndex]
        recentAchievement = LandmarkAchievement(
            landmark: landmark,
            metersReached: meters,
            firstReachedAt: now
        )
    }

    // MARK: - Lifetime milestones (F-25)

    /// Not day-keyed — a lifetime landmark fires once per user.
    private static let lifetimeLandmarkIndexKey = "pulse.achievement.lifetimeLandmarkIndex"

    private func updateLifetimeAchievementIfNeeded(lifetimeMillimeters: Double, now: Date) {
        let meters = lifetimeMillimeters / 1_000.0
        let storedIndex: Int
        if UserDefaults.standard.object(forKey: Self.lifetimeLandmarkIndexKey) == nil {
            storedIndex = -1
        } else {
            storedIndex = UserDefaults.standard.integer(forKey: Self.lifetimeLandmarkIndexKey)
        }
        let landmarks = LandmarkLibrary.standard.landmarks
        let currentIndex = landmarks.lastIndex(where: { $0.distanceMeters <= meters }) ?? -1
        guard currentIndex > storedIndex, currentIndex >= 0 else { return }
        let landmark = landmarks[currentIndex]
        recentLifetimeAchievement = LandmarkAchievement(
            landmark: landmark,
            metersReached: meters,
            firstReachedAt: now
        )
    }

    /// Acknowledge the lifetime-tier banner. The stored index moves up
    /// to the dismissed landmark so only higher ones will ever fire
    /// the lifetime banner again.
    func dismissLifetimeAchievement() {
        guard let achievement = recentLifetimeAchievement else { return }
        let landmarks = LandmarkLibrary.standard.landmarks
        if let idx = landmarks.firstIndex(where: { $0.key == achievement.landmark.key }) {
            UserDefaults.standard.set(idx, forKey: Self.lifetimeLandmarkIndexKey)
        }
        recentLifetimeAchievement = nil
    }

    /// Acknowledge the current achievement so it doesn't re-appear on the
    /// next refresh tick. Moves the stored index up to include the
    /// landmark the banner showed; subsequent (higher) landmarks still
    /// trigger their own banner.
    func dismissAchievement() {
        guard let achievement = recentAchievement else { return }
        let landmarks = LandmarkLibrary.standard.landmarks
        if let idx = landmarks.firstIndex(where: { $0.key == achievement.landmark.key }) {
            UserDefaults.standard.set(idx, forKey: Self.achievementLandmarkIndexKey)
        }
        recentAchievement = nil
    }

    private static func achievementDayString(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }
}

/// One-shot achievement payload for the Dashboard's milestone banner.
/// `metersReached` is the raw distance at the time the landmark was
/// crossed so the banner shows the actual headline number, not the
/// landmark's canonical distance.
struct LandmarkAchievement: Equatable {
    let landmark: Landmark
    let metersReached: Double
    let firstReachedAt: Date
}

// MARK: - Localization helpers

/// Translated display name for a `Permission`. `PulseCore` keeps the
/// canonical `Permission.displayName` in English so tests and logs stay
/// stable; the View layer maps the enum to the matching catalog key.
func localizedPermissionStatus(_ status: PermissionStatus) -> String {
    let key: String
    switch status {
    case .granted:        key = "permission.status.granted"
    case .denied:         key = "permission.status.denied"
    case .notDetermined:  key = "permission.status.notDetermined"
    case .unknown:        key = "permission.status.unknown"
    }
    return NSLocalizedString(key, bundle: .pulse, value: status.rawValue, comment: "")
}

func localizedPermissionName(_ permission: Permission) -> String {
    let key: String
    switch permission {
    case .inputMonitoring: key = "Input Monitoring"
    case .accessibility:   key = "Accessibility"
    case .calendars:       key = "Calendars"
    case .location:        key = "Location Services"
    case .notifications:   key = "Notifications"
    }
    return NSLocalizedString(key, bundle: .pulse, value: permission.displayName, comment: "")
}

// MARK: - Views

struct HealthMenuView: View {

    @ObservedObject var model: HealthModel
    let onPause: (TimeInterval) -> Void
    let onResume: () -> Void
    let onShowBriefing: () -> Void
    let onGenerateReport: () -> Void
    let onGenerateReportPDF: () -> Void
    let onExportData: () -> Void
    let onCheckForUpdates: () -> Void
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Pulse", bundle: .pulse)
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                // Gearshape right next to the app name — the only
                // Settings entry on a menu-bar-only (LSUIElement=1)
                // build, because `⌘,` needs a key window Pulse never
                // has by default and the system menu-bar is suppressed.
                Button {
                    openSettings()
                    // `.accessory` activation policy keeps Pulse out of
                    // the Dock; activate the process explicitly so the
                    // Settings window comes to front instead of dropping
                    // behind whatever was previously focused.
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Text("Settings…", bundle: .pulse))
                .accessibilityLabel(Text("Settings…", bundle: .pulse))
                Spacer()
                Text(localizedStatusHeadline(for: model.snapshot), bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            Divider().overlay(PulseDesign.warmGray(0.14))

            CountersView(snapshot: model.snapshot)

            Divider().overlay(PulseDesign.warmGray(0.14))

            PauseControlsView(
                pause: model.snapshot.pause,
                capturedAt: model.snapshot.capturedAt,
                onPause: onPause,
                onResume: onResume
            )

            Divider().overlay(PulseDesign.warmGray(0.14))

            PermissionList(snapshot: model.snapshot.permissions)

            PermissionAssistantView(snapshot: model.snapshot.permissions)

            if let message = model.errorMessage {
                Divider().overlay(PulseDesign.warmGray(0.14))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(PulseDesign.critical)
            }

            Divider().overlay(PulseDesign.warmGray(0.14))

            VStack(spacing: 10) {
                // Both CTAs share the same hand-drawn chip so they're
                // exactly symmetrical in size and shape — only the fill
                // color distinguishes primary (coral) from secondary
                // (warmGray). Using `.buttonStyle(.borderedProminent)` /
                // `.bordered` on macOS lets AppKit clamp the label color
                // to its control tint, which broke dark-mode contrast
                // and also made the two buttons visibly non-symmetrical.
                HStack {
                    Button {
                        openWindow(id: "dashboard")
                        NSApp.activate(ignoringOtherApps: true)
                    } label: {
                        Text("Open Dashboard", bundle: .pulse)
                            .menuBarChip(fill: PulseDesign.coral, foreground: .white)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button { NSApp.terminate(nil) } label: {
                        Text("Quit Pulse", bundle: .pulse)
                            .menuBarChip(fill: PulseDesign.warmGray(0.18))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("q")
                }
                // Five secondary actions used to crowd one HStack with
                // `.foregroundStyle(.secondary)` applied to every label.
                // The result read as disabled meta-info rather than a
                // toolbox — half the people the menu-bar was actually
                // for missed that "Yesterday's briefing" was clickable.
                // Reworked into two rows of icon+label chips: a leading
                // SF Symbol gives each action a strong affordance, the
                // text drops back to `.primary` so it looks alive, and
                // splitting 5 actions across 2 rows fits the 360 pt
                // popover without truncating labels in zh-Hans.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 0) {
                        menuBarSecondaryAction(
                            titleKey: "Yesterday's briefing",
                            systemImage: "sun.haze",
                            action: onShowBriefing
                        )
                        Spacer(minLength: 8)
                        menuBarSecondaryAction(
                            titleKey: "Generate weekly report",
                            systemImage: "calendar",
                            action: onGenerateReport
                        )
                        Spacer(minLength: 8)
                        menuBarSecondaryAction(
                            titleKey: "Weekly PDF…",
                            systemImage: "doc.richtext",
                            action: onGenerateReportPDF
                        )
                    }
                    // Row 2 has only two items, so the layout
                    // is "flush-left, flush-right" via a single
                    // expanding `Spacer` between them — same
                    // shape as the chip row above ("Open
                    // Dashboard" / "Quit Pulse"). Round 4's
                    // initial layout had a trailing
                    // `Spacer(minLength: 0)` here too, which
                    // SwiftUI expanded equally with the inner
                    // spacer and parked both items in the
                    // left-half of the row, leaving the right
                    // side awkwardly empty.
                    HStack(spacing: 0) {
                        menuBarSecondaryAction(
                            titleKey: "Export data…",
                            systemImage: "square.and.arrow.up",
                            action: onExportData
                        )
                        Spacer(minLength: 8)
                        menuBarSecondaryAction(
                            titleKey: "Check for updates…",
                            systemImage: "arrow.triangle.2.circlepath",
                            action: onCheckForUpdates
                        )
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    /// Derives the menu-bar status headline from the raw HealthSnapshot
    /// flags so it can be localized via the xcstrings catalog. Mirrors
    /// `HealthSnapshot.statusHeadline` (which remains English-only for
    /// developer logs).
    private func localizedStatusHeadline(for snapshot: HealthSnapshot) -> LocalizedStringKey {
        if snapshot.pause.isActive {
            switch snapshot.pause.reason {
            case .userPause:       return "Paused — collection resumes shortly."
            case .sensitivePeriod: return "Sensitive period active."
            case .none:            return "Paused."
            }
        }
        if !snapshot.permissions.isAllRequiredGranted {
            return "Waiting for permissions."
        }
        if snapshot.isSilentlyFailing {
            return "Pulse isn't writing — check Settings."
        }
        if snapshot.isRunning {
            return "Listening to your pulse."
        }
        return "Stopped."
    }

    /// One row of the secondary-actions area in `HealthMenuView`. The
    /// row used to be five plain buttons with `.foregroundStyle(.secondary)`
    /// applied to the label, which made them blend into the meta-info
    /// surrounding them. The leading SF Symbol gives the action a
    /// strong affordance, the label drops back to `.primary` so it
    /// reads as live, and `.contentShape(.rect)` over the whole row
    /// makes the click target the full label + icon, not just the
    /// glyphs.
    @ViewBuilder
    private func menuBarSecondaryAction(
        titleKey: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PulseDesign.coral.opacity(0.85))
                Text(titleKey, bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    /// Shared chip styling for the two menu-bar CTAs so they're strictly
    /// symmetrical — same font, padding, corner radius and height. Only
    /// the fill color distinguishes primary (coral) from secondary
    /// (warmGray). Kept as a View extension rather than a custom
    /// ButtonStyle because AppKit-backed styles clamp the label color
    /// to the control tint, which was how the two prior attempts at
    /// dark-mode contrast kept regressing.
    func menuBarChip(fill: Color, foreground: Color = .primary) -> some View {
        self
            .font(.body)
            .foregroundStyle(foreground)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fill)
            )
    }
}

/// Two states: paused (shows a countdown + Resume button) or idle
/// (shows a 3-way Pause menu: 15m / 30m / 1h). Pauses of different
/// lengths compose via `PauseController`, which takes the later of
/// the current and requested deadlines.
struct PauseControlsView: View {

    let pause: PauseController.State
    let capturedAt: Date
    let onPause: (TimeInterval) -> Void
    let onResume: () -> Void

    var body: some View {
        if pause.isActive, let resumesAt = pause.resumesAt {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label {
                        Text("Paused", bundle: .pulse)
                    } icon: {
                        Image(systemName: "pause.circle.fill")
                    }
                    .font(.footnote)
                    .foregroundStyle(PulseDesign.amber)
                    // The "Resumes in 14 m" countdown previously used
                    // `capturedAt` from the HealthSnapshot, which only
                    // refreshes when the model polls. If the user
                    // popped the menu open and watched it, the
                    // countdown sat frozen at the snapshot time.
                    // `TimelineView(.periodic(by: 1))` re-evaluates
                    // every second so the countdown actually counts
                    // down — what the word "countdown" implies.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Resumes \(PulseFormat.countdown(from: context.date, to: resumesAt))", bundle: .pulse)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(action: onResume) {
                    Text("Resume now", bundle: .pulse)
                }
            }
        } else {
            Menu {
                Button { onPause(15 * 60) } label: { Text("15 minutes", bundle: .pulse) }
                Button { onPause(30 * 60) } label: { Text("30 minutes", bundle: .pulse) }
                Button { onPause(60 * 60) } label: { Text("1 hour",     bundle: .pulse) }
            } label: {
                Label {
                    Text("Pause collection…", bundle: .pulse)
                } icon: {
                    Image(systemName: "pause.circle")
                }
                .font(.footnote)
            }
            .menuStyle(.borderlessButton)
        }
    }
}

struct DashboardView: View {

    @ObservedObject var model: DashboardModel
    @ObservedObject var healthModel: HealthModel
    @ObservedObject var crashBeacon: CrashBeacon

    /// Sidebar selection. Persists for the lifetime of the
    /// window — switching sections does not change the polling
    /// cadence or the data model. `today` is the default so a
    /// just-launched window always opens to the "30-second
    /// glance" (hero mileage + summary tiles + insights).
    @State private var selection: Section = .today

    /// Sidebar sections. Mirrors the section grouping the prior
    /// flat-scroll layout used (`DashboardSectionHeader`) but
    /// each one is now its own pane in `NavigationSplitView`.
    /// Apple's macOS apps with this much content (System
    /// Settings, Mail, Notes, Music, News, Stocks, Reminders,
    /// Health, Fitness) all use this idiom — sidebar of
    /// categories on the left, focused content pane on the
    /// right.
    enum Section: String, CaseIterable, Hashable, Identifiable {
        case today, rhythm, focus, apps, input

        var id: String { rawValue }

        /// `LocalizedStringKey` form — kept for any caller that
        /// wants to feed the catalog through SwiftUI's automatic
        /// resolution. The sidebar itself no longer uses this
        /// (see `localizedTitle` below).
        var titleKey: LocalizedStringKey {
            switch self {
            case .today:  return "Today"
            case .rhythm: return "Rhythm"
            case .focus:  return "Focus"
            case .apps:   return "Apps"
            case .input:  return "Input"
            }
        }

        /// Eagerly-resolved `String` form for sidebar `Label`s. A63
        /// tried two approaches at having SwiftUI resolve the
        /// title from `bundle: .pulse` inside a sidebar `List` row
        /// (`Label { Text(key, bundle:) } icon: { … }` and a
        /// hand-rolled `HStack(Image, Text)`); both shipped as
        /// icon-only on the user's macOS — the title closure was
        /// being eaten by the sidebar list style. Doing the
        /// catalog lookup eagerly via `String(localized:bundle:)`
        /// and feeding the resulting `String` to
        /// `Label(_ title: String, systemImage:)` bypasses that
        /// resolution path entirely; the sidebar gets a verbatim
        /// `String` it cannot drop.
        var localizedTitle: String {
            switch self {
            case .today:  return String(localized: "Today",  bundle: .pulse)
            case .rhythm: return String(localized: "Rhythm", bundle: .pulse)
            case .focus:  return String(localized: "Focus",  bundle: .pulse)
            case .apps:   return String(localized: "Apps",   bundle: .pulse)
            case .input:  return String(localized: "Input",  bundle: .pulse)
            }
        }

        /// SF Symbol that anchors the sidebar row visually. Picked
        /// to mirror each section's intent rather than each
        /// section's data — `sun.max` for "today", `waveform.path`
        /// for "rhythm" (the week's shape), `scope` for "focus",
        /// `app.badge` for "apps" (which apps you used),
        /// `keyboard` for "input" (where keyboard + mouse heatmaps
        /// live — they're about input behaviour, not app
        /// behaviour). The pre-A61 `health` row was removed when the
        /// only card it carried (`DiagnosticsCard`) moved to
        /// Settings → Diagnostics.
        var systemImage: String {
            switch self {
            case .today:  return "sun.max"
            case .rhythm: return "waveform.path"
            case .focus:  return "scope"
            case .apps:   return "app.badge"
            case .input:  return "keyboard"
            }
        }

        /// One-line tooltip shown via `.help(_:)` on each sidebar
        /// row. Names a section's terse label ("Rhythm", "Focus")
        /// is only obvious in retrospect; the help text gives a
        /// first-time user a quick sense of what they'll find
        /// inside before they click.
        var helpKey: LocalizedStringKey {
            switch self {
            case .today:  return "Today's pulse — distance, key presses, focus, goals."
            case .rhythm: return "Patterns over time — weekly trend, heatmap, chronotype, streak."
            case .focus:  return "Focus & rest — deepest focus session, posture, peak typing minute."
            case .apps:   return "Apps you used — ranking, switches, combinations, day timeline."
            case .input:  return "Keyboard and mouse — heatmaps, hand balance, clipboard, shortcuts."
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: PulseDesign.cardSpacing) {
                    detailContent
                }
                .padding(28)
            }
            .background(PulseDesign.surface)
            // Skip the implicit content-swap animation when the
            // sidebar selection changes. Without this the LazyVStack
            // tries to crossfade the new section's cards over the
            // old, which adds a perceptible "卡顿" on click — even
            // though the actual mount work is fast. With the
            // animation disabled the swap is instant.
            .transaction(value: selection) { transaction in
                transaction.disablesAnimations = true
            }
        }
        .frame(minWidth: 1040, minHeight: 600)
        .onAppear { model.startPolling() }
        .onDisappear { model.stopPolling() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            // Refresh immediately on app activation instead of waiting for
            // the next 5-second poll tick. The 5s cadence is fine while the
            // user is actively looking at the window; the lag is what
            // irritates when they switch back from another app.
            Task { await model.refresh() }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label {
                        Text("Refresh", bundle: .pulse)
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }

    /// Sidebar layout — three Sections with a small footer pinned
    /// to the bottom. Sections give the 5 entries semantic
    /// grouping (the Mail / System Settings idiom) so the sidebar
    /// reads as deliberate structure rather than a flat list with
    /// empty space below it. The footer ("Pulse 1.2.0 · 2 m ago")
    /// fills the bottom of the column with low-contrast meta-info
    /// instead of leaving it visually empty.
    /// Sidebar layout — abandoned `List(selection:)` + `Label` in
    /// A65 after four straight attempts to coax the title to
    /// render past SwiftUI's macOS sidebar style failed (A59:
    /// `Label { Text(key, bundle:) } icon: { … }`; A62:
    /// `.labelStyle(.titleAndIcon)`; A63: hand-rolled
    /// `HStack(Image, Text)`; A64: pre-resolved `String` →
    /// `Label(_, systemImage:)`). Every attempt rendered the
    /// SF Symbol icon (so the row WAS laying out) but elided the
    /// title view; the issue is somewhere inside SwiftUI's
    /// sidebar `Label` resolution that we couldn't route around.
    /// The fix here is to throw out `List` entirely and build
    /// the sidebar from `Button`s in a `VStack` — guaranteed
    /// rendering of both icon and text, plus full control over
    /// selection styling (mirrors System Settings / Mail).
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Spacer().frame(height: 12)
            sidebarRow(.today)

            sidebarDivider

            sidebarRow(.rhythm)
            sidebarRow(.focus)
            sidebarRow(.apps)
            sidebarRow(.input)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarFooter
        }
    }

    /// One row of the hand-rolled sidebar. Selected rows get the
    /// system accent colour as a rounded backing + white
    /// foreground (matches the macOS sidebar selection idiom);
    /// unselected rows render with `.primary` text + a coral
    /// SF-Symbol icon.
    private func sidebarRow(_ section: Section) -> some View {
        let isSelected = selection == section
        return Button {
            selection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 18, height: 18)
                    .foregroundStyle(isSelected ? Color.white : PulseDesign.coral)
                Text(section.localizedTitle)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        // Hover tooltip per section. The section labels ("Rhythm",
        // "Focus", "Input") are short by design but only obvious to
        // someone who's already used the app. The help text gives
        // first-time users a one-line preview of what's inside
        // before they click — and VoiceOver uses the same string,
        // so screen-reader users get the same orientation.
        .help(Text(section.helpKey, bundle: .pulse))
    }

    private var sidebarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.06))
            .frame(height: 1)
            .padding(.vertical, 6)
    }

    /// Sidebar footer pinned to the bottom of the column. Shows
    /// the heartbeat icon + the app version + the relative
    /// last-refresh timestamp. Low-contrast type so it sits
    /// behind the section list visually but fills the column.
    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            Image(systemName: "heart.fill")
                .font(.caption2)
                .foregroundStyle(PulseDesign.coral.opacity(0.7))
                .pulseHeartbeat(active: true, amplitude: .menuBar)
            VStack(alignment: .leading, spacing: 1) {
                // Brand + version is purely English/numeric — no
                // localization lookup needed; `Text(verbatim:)`
                // skips the catalog and avoids a missing-key
                // fallback path.
                Text(verbatim: "Pulse \(Self.appVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                // `TimelineView` so the relative timestamp ticks
                // forward without the sidebar needing its own
                // refresh signal — without this the footer reads
                // "Updated 1 m ago" indefinitely while the data
                // pane keeps polling.
                if let last = model.lastRefreshAt {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text("Updated \(PulseFormat.ago(from: last, to: context.date))", bundle: .pulse)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            Spacer(minLength: 0)
            // `SettingsLink` opens the standard `Settings` scene
            // (the same window ⌘, opens), so the macOS convention
            // is preserved — the gear is just a more discoverable
            // entry point. Plain-button look so it sits quietly
            // alongside the version + last-refresh strings.
            SettingsLink {
                Image(systemName: "gearshape")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(Text("Settings", bundle: .pulse))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    private static let appVersion: String = {
        let bundle = Bundle.main
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return short ?? "dev"
    }()

    /// Body of the detail pane for the currently-selected sidebar
    /// section. The early-return on `model.summary == nil` mirrors
    /// the pre-A59 flat layout: until the first poll lands, every
    /// section shows the same Loading / Error placeholder rather
    /// than an empty pane.
    @ViewBuilder
    private var detailContent: some View {
        if let summary = model.summary {
            switch selection {
            case .today:  todaySection(summary: summary)
            case .rhythm: rhythmSection
            case .focus:  focusSection
            case .apps:   appsSection(summary: summary)
            case .input:  inputSection
            }
        } else if let error = model.errorMessage {
            Text(error)
                .foregroundStyle(PulseDesign.critical)
        } else {
            ProgressView {
                Text("Loading today's data…", bundle: .pulse)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 40)
        }
    }

    // MARK: - Section bodies

    /// "Today" — the 30-second glance. Above-the-fold banners
    /// (permission, crash, milestone) live here because they're
    /// "what does the user need to act on right now"; surfacing
    /// them on Rhythm or Focus would make those panes noisier
    /// without making the action any easier to find.
    @ViewBuilder
    private func todaySection(summary: TodaySummary) -> some View {
        header
        DashboardPermissionBanner(permissions: healthModel.snapshot.permissions)
        if crashBeacon.crashedLastSession {
            CrashBeaconBanner(beacon: crashBeacon)
        }
        if let lifetime = model.recentLifetimeAchievement {
            LifetimeMilestoneBanner(
                achievement: lifetime,
                onDismiss: { model.dismissLifetimeAchievement() }
            )
        }
        if let achievement = model.recentAchievement {
            MilestoneAchievementBanner(
                achievement: achievement,
                onDismiss: { model.dismissAchievement() }
            )
        }
        if !model.goalProgress.isEmpty {
            GoalsCard(progress: model.goalProgress)
        } else {
            // Day-zero / never-configured users used to see nothing
            // here, so the entire Goals feature was undiscoverable
            // unless they happened to scroll Settings far enough to
            // find it. The discovery nudge is a single quiet row
            // that points at Settings → Goals; once any goal is
            // enabled the row collapses (the populated `GoalsCard`
            // takes its place above).
            GoalsDiscoveryNudge()
        }
        todayPulseSection(summary: summary)
        if !model.insights.isEmpty {
            InsightsCard(insights: model.insights)
        }
    }

    @ViewBuilder
    private var rhythmSection: some View {
        WeekTrendChart(points: model.trendPoints)
        WeekHourlyHeatmap(cells: model.heatmapCells, days: model.heatmapDays)
        if let comparison = model.weekOverWeek {
            WeekOverWeekCard(comparison: comparison)
        }
        if let chronotype = model.chronotype {
            ChronotypeCard(chronotype: chronotype)
        }
        if model.activityWeight.contains(where: { $0.activeHours > 0 }) {
            ActivityWeightCard(points: model.activityWeight)
        }
        ContinuityCard(streak: model.continuity)
        if model.lidOpensTrend.contains(where: { $0 > 0 }) {
            LidCard(
                todayOpens: model.lidOpensToday,
                trend: model.lidOpensTrend
            )
        }
    }

    @ViewBuilder
    private var focusSection: some View {
        HStack(alignment: .top, spacing: PulseDesign.cardSpacing) {
            DeepFocusCard(segment: model.longestFocus)
                .frame(maxWidth: .infinity)
            UsagePostureCard(posture: model.sessionPosture)
                .frame(maxWidth: .infinity)
        }
        if model.focusSecondsToday > 0 {
            FocusModeCard(
                secondsToday: model.focusSecondsToday,
                fractionToday: model.focusFractionToday
            )
        }
        if model.focusDonut.totalSeconds > 0 {
            FocusDonutCard(donut: model.focusDonut)
        }
        KeyboardPeakCard(peak: model.keyPressPeak)
        RestCard(rest: model.restToday)
        if model.passiveToday.totalSeconds > 0 {
            PassiveConsumptionCard(passive: model.passiveToday)
        }
    }

    @ViewBuilder
    private func appsSection(summary: TodaySummary) -> some View {
        DayTimelineCard(timeline: model.timelineToday)
        AppRankingChart(rows: summary.topApps)
        if !model.appTransitionsToday.isEmpty {
            AppSankeyCard(transitions: model.appTransitionsToday)
        }
        if !model.appCombinationsToday.isEmpty {
            AppCombinationsCard(combinations: model.appCombinationsToday)
        }
        if let moment = model.chaoticMomentToday {
            ChaoticMomentCard(moment: moment)
        }
        if !model.shortcutsToday.isEmpty {
            ShortcutLeaderboardCard(rows: model.shortcutsToday)
        }
    }

    /// "Input" — keyboard + mouse + clipboard interactions.
    /// Carved out of `apps` in A61 because these visualisations are
    /// about *input* behaviour (which keys, where the cursor parked,
    /// how often the pasteboard fired) rather than which application
    /// was foreground.
    @ViewBuilder
    private var inputSection: some View {
        KeyboardHeatmapCard(keyCodes: model.keyCodeDistribution)
        if let balance = model.handBalance {
            HandBalanceCard(balance: balance)
        }
        if model.keyboardRhythm.totalPresses > 0 {
            KeyboardRhythmCard(rhythm: model.keyboardRhythm)
        }
        if model.apmCurve.totalActions > 0 {
            ApmCard(curve: model.apmCurve)
        }
        if !model.trajectoryTiles.isEmpty || !model.clickTrajectoryTiles.isEmpty {
            MouseTrajectoryCard(
                dwellTiles: model.trajectoryTiles,
                clickTiles: model.clickTrajectoryTiles,
                days: $model.trajectoryDays,
                mode: $model.trajectoryMode
            )
        }
        if model.mouseSpeedRhythm.totalMoveEvents > 0 {
            MouseSpeedCard(rhythm: model.mouseSpeedRhythm)
        }
        // ClipboardCard lives here (not in `apps`) because copy / cut
        // is interaction behaviour — the user pressed cmd+c. The
        // appsSection focuses strictly on which apps were
        // foreground / how the user moved between them.
        if model.clipboardChangesToday > 0 {
            ClipboardCard(
                count: model.clipboardChangesToday,
                hourly: model.clipboardHourly
            )
        }
    }

    // MARK: - Today pane subviews

    /// Today pane header — locale-aware weekday + date as the
    /// primary line ("Friday, May 8" / "5月8日 星期五") with a
    /// `TimelineView` so both the date string (across midnight)
    /// and the "Updated 5m ago" relative timestamp self-refresh
    /// every 30 seconds without needing a separate timer or
    /// observer plumbed through the model. The sidebar already
    /// labels this section "Today"; the detail header now adds
    /// the date so the view doesn't read as a tautology.
    private var header: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text(context.date.formatted(.dateTime.weekday(.wide).month().day()))
                    .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                if let last = model.lastRefreshAt {
                    Text("Updated \(PulseFormat.ago(from: last, to: context.date))", bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Today's pulse" row — mileage hero on the left, summary
    /// tiles on the right. Lives only inside `todaySection`; kept
    /// as a helper because the HStack layout is non-trivial.
    @ViewBuilder
    private func todayPulseSection(summary: TodaySummary) -> some View {
        HStack(alignment: .top, spacing: PulseDesign.cardSpacing) {
            VStack(alignment: .leading, spacing: PulseDesign.cardSpacing * 0.6) {
                MileageHeroCard(distanceMillimeters: summary.totalMouseDistanceMillimeters)
                // Pre-A61 the panel was wired to today's distance,
                // so any landmark larger than ~ a few km (marathon,
                // BJ–GZ, Pacific) showed 0 % forever — meaningless.
                // Now reads from the cumulative `mouse_moves` total
                // and titles itself "Lifetime landmarks" so the
                // semantic is unambiguous.
                LandmarkProgressPanel(
                    distanceMillimeters: model.lifetimeMouseDistanceMillimeters
                )
            }
            .frame(maxWidth: .infinity)

            SummaryCardsView(summary: summary, trend: model.trendPoints)
                .frame(maxWidth: .infinity)
        }
    }
}

/// Section title used to break the Dashboard's long scroll into a few
/// scannable groups (Apple Health pattern). Rounded title3 + a short
/// coral accent capsule that gives the eye an anchor without shouting.
struct DashboardSectionHeader: View {

    let titleKey: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(titleKey, bundle: .pulse)
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .foregroundStyle(.primary)
            Capsule()
                .fill(PulseDesign.coral.opacity(0.5))
                .frame(width: 28, height: 2)
            Spacer()
        }
        .padding(.top, 4)
    }
}

/// Inline Dashboard banner shown whenever one or more required
/// permissions (Input Monitoring / Accessibility) aren't granted.
/// Mirrors the menu-bar `PermissionAssistantView` but uses a full-width
/// style suited to the Dashboard's wider canvas. When nothing is
/// missing the view collapses to `EmptyView()` so it doesn't add
/// padding.
struct DashboardPermissionBanner: View {

    let permissions: PermissionSnapshot

    var body: some View {
        let missing = permissions.missingRequired
        if missing.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(PulseDesign.amber)
                    Text("Pulse isn't collecting right now", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Grant the permissions below in System Settings, then relaunch Pulse. Until then the numbers on this page won't update.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // Each missing permission gets its own row: icon +
                // name + one-line "why Pulse asks for this" rationale
                // + Open System Settings button. Pre-A26b the banner
                // listed the missing permissions as flat buttons in
                // an HStack with no rationale, so users had to take
                // it on faith that Pulse needed them — a hard sell
                // for *Input Monitoring* in particular, the most
                // sensitive macOS toggle. The rationale strings
                // mirror the same trust language the onboarding
                // pledge uses ("never the contents", "only the
                // count", "hashed before storage") so the user
                // doesn't get conflicting explanations from two
                // surfaces.
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(missing, id: \.self) { permission in
                        permissionRow(permission)
                    }
                }
            }
            .padding(PulseDesign.cardPadding * 0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: PulseDesign.cardCornerRadius)
                    .fill(PulseDesign.amber.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: PulseDesign.cardCornerRadius)
                    .strokeBorder(PulseDesign.amber.opacity(0.25), lineWidth: 0.5)
            )
        }
    }

    @ViewBuilder
    private func permissionRow(_ permission: Permission) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: Self.icon(for: permission))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(PulseDesign.amber)
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(localizedPermissionName(permission))
                    .font(.subheadline.weight(.semibold))
                Text(Self.rationaleKey(for: permission), bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                if let url = permission.systemSettingsURL {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Label {
                    Text("Open Settings", bundle: .pulse)
                } icon: {
                    Image(systemName: "arrow.up.forward.app")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// SF Symbol per permission. Picked to telegraph the *kind* of
    /// access being requested rather than the macOS pref-pane glyph
    /// (the pref-pane glyphs are tiny and read as "system" rather
    /// than as the input/observation domain Pulse uses them for).
    private static func icon(for permission: Permission) -> String {
        switch permission {
        case .inputMonitoring: return "keyboard"
        case .accessibility:   return "rectangle.on.rectangle"
        case .calendars:       return "calendar"
        case .location:        return "location"
        case .notifications:   return "bell"
        }
    }

    /// One-line "why Pulse asks for this" rationale per permission.
    /// Returned as a `LocalizedStringKey` so the catalog handles
    /// en + zh-Hans. Phrased to match the trust language the
    /// onboarding pledge already uses so the user doesn't get
    /// conflicting explanations from two surfaces.
    private static func rationaleKey(for permission: Permission) -> LocalizedStringKey {
        switch permission {
        case .inputMonitoring:
            return "Counts your keystrokes, clicks and scrolls system-wide. Pulse only counts the events — it never records what you type."
        case .accessibility:
            return "Reads which app is in the foreground so Pulse can build your daily ranking. Window titles are hashed before storage."
        case .calendars, .location, .notifications:
            return "Required for one of Pulse's optional features."
        }
    }
}

/// F-49b — shown at the top of the Dashboard the next time the app
/// opens after it was killed abnormally (crash, SIGKILL, forced
/// shutdown). Deliberately quiet visual — amber accent, not coral,
/// because the user has already lost data-collection continuity
/// for the missed window and the last thing we want is to make
/// them feel panicked about it. Two actions: reveal the most recent
/// diagnostic report in Finder, or acknowledge and dismiss.
struct CrashBeaconBanner: View {

    @ObservedObject var beacon: CrashBeacon

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(PulseDesign.amber)
                .font(.system(size: 18, weight: .medium))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("Pulse exited unexpectedly last time", bundle: .pulse)
                    .font(.body.weight(.medium))
                Text("macOS saved a crash log when this happened. Open it if you want to see what went wrong (or share it for debugging), or dismiss this banner — it won't reappear unless another crash happens.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button {
                        beacon.revealLatestCrashReport()
                    } label: {
                        Text("Show crash report", bundle: .pulse)
                            .font(.footnote)
                    }
                    .buttonStyle(.link)
                    Button {
                        beacon.acknowledge()
                    } label: {
                        Text("Dismiss", bundle: .pulse)
                            .font(.footnote)
                    }
                    .buttonStyle(.link)
                }
                .padding(.top, 2)
            }
            Spacer()
        }
        .padding(14)
        .background(PulseDesign.amber.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(PulseDesign.amber.opacity(0.25), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// F-25 lifetime-tier celebration. Fires the first time cumulative
/// mouse distance (across every day the user has run Pulse) crosses
/// a new `LandmarkLibrary` landmark. Visually bolder than the daily
/// `MilestoneAchievementBanner` — trophy icon + coral fill — because
/// these are rare, earned events (Pacific / equator will take years).
struct LifetimeMilestoneBanner: View {

    let achievement: LandmarkAchievement
    let onDismiss: () -> Void

    var body: some View {
        let landmarkName = PulseFormat.localizedLandmarkName(for: achievement.landmark)
        let landmarkDistance = PulseFormat.metersWhole(achievement.landmark.distanceMeters)
        let lifetimeSoFar = PulseFormat.metersWhole(achievement.metersReached)
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "trophy.fill")
                .font(.title2)
                .foregroundStyle(PulseDesign.coral)
                .pulseHeartbeat(amplitude: .hero)
            VStack(alignment: .leading, spacing: 4) {
                Text("Lifetime milestone", bundle: .pulse)
                    .font(PulseDesign.labelFont)
                    .tracking(0.3)
                    .foregroundStyle(PulseDesign.coral)
                Text("Across every day you've used Pulse, your cursor has crossed \(landmarkName) — \(landmarkDistance).", bundle: .pulse)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Lifetime total: \(lifetimeSoFar).", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help(Text("Dismiss", bundle: .pulse))
        }
        .padding(14)
        .background(PulseDesign.coral.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(PulseDesign.coral.opacity(0.35), lineWidth: 0.7)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// One-shot celebration banner that fires when today's cursor distance
/// crosses a new `LandmarkLibrary` landmark for the first time (F-25
/// "里程碑彩蛋"). Persistence of the highest-acknowledged landmark for
/// the day lives in `DashboardModel`; this view is pure presentation.
struct MilestoneAchievementBanner: View {

    let achievement: LandmarkAchievement
    let onDismiss: () -> Void

    var body: some View {
        let landmarkName = PulseFormat.localizedLandmarkName(for: achievement.landmark)
        let landmarkDistance = PulseFormat.metersWhole(achievement.landmark.distanceMeters)
        let movedSoFar = PulseFormat.metersWhole(achievement.metersReached)
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(PulseDesign.sage)
            VStack(alignment: .leading, spacing: 4) {
                Text("Milestone reached", bundle: .pulse)
                    .font(PulseDesign.labelFont)
                    .tracking(0.3)
                    .foregroundStyle(PulseDesign.sage)
                Text("Today's mileage just hit \(landmarkName) — \(landmarkDistance).", bundle: .pulse)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                Text("You've moved \(movedSoFar) so far today.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help(Text("Dismiss", bundle: .pulse))
        }
        .pulseFeaturedCard()
    }
}

/// Hero card for the "mouse mileage" feature (F-07). Shows today's cursor
/// distance in a prominent typeface with a dramatic landmark comparison
/// underneath — the "哇" moment the roadmap flags as the MVP's addictive
/// hook. The comparison text comes from `LandmarkLibrary`, which preserves
/// drama at both first-day (tiny fractions of a pool) and long-running
/// (multiples of a marathon) scales.
struct MileageHeroCard: View {

    let distanceMillimeters: Double
    let library: LandmarkLibrary

    init(distanceMillimeters: Double, library: LandmarkLibrary = .standard) {
        self.distanceMillimeters = distanceMillimeters
        self.library = library
    }

    var body: some View {
        let meters = distanceMillimeters / 1_000.0
        let comparison = library.bestMatch(forMeters: meters)
        // Day-zero installs (or first wake-up of a new day) hit
        // this card with `distanceMillimeters == 0`. Pre-A27 the
        // hero rendered "0 mm" + a `landmarkComparisonSentence`
        // that resolved to "Less than 1% of a fingernail's width" —
        // a sad, slightly absurd reading that made the dashboard
        // feel broken on the first launch. Below 1 mm we now skip
        // the hero number entirely and show a warmer placeholder
        // line that tells the user what to do next.
        let isQuietStart = distanceMillimeters < 1

        ZStack(alignment: .topTrailing) {
            // Concentric-circle heartbeat accent in the top-right,
            // breathing at the `.hero` amplitude (+8% every 3.2s).
            pulseGlyph
                .padding([.top, .trailing], 18)

            VStack(alignment: .leading, spacing: 12) {
                Text("Mouse mileage today", bundle: .pulse)
                    .font(PulseDesign.labelFont)
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                if isQuietStart {
                    Text("—")
                        .font(PulseDesign.heroFont)
                        .monospacedDigit()
                        .foregroundStyle(PulseDesign.coral.opacity(0.45))
                    Text("Pulse hasn't logged any cursor moves yet today. Move the mouse around — the number fills in within a minute.", bundle: .pulse)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(PulseFormat.distance(millimeters: distanceMillimeters))
                        .font(PulseDesign.heroFont)
                        .monospacedDigit()
                        .foregroundStyle(PulseDesign.coral)
                    Text(PulseFormat.landmarkComparisonSentence(for: comparison))
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .opacity(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .pulseHeroCard()
    }

    /// Coral ECG-waveform glyph that breathes — same visual as the
    /// menu-bar icon and the app icon, so all three "脉搏" surfaces
    /// reinforce each other. A26b shipped this as three faint
    /// concentric circles, but the outer two (10% / 18% opacity coral)
    /// were invisible against the off-white card surface and the
    /// remaining 8pt center dot read as an alert-style notification
    /// badge instead of a pulse anchor.
    private var pulseGlyph: some View {
        Image(systemName: "waveform.path.ecg")
            .font(.system(size: 26, weight: .medium))
            .foregroundStyle(PulseDesign.coral.opacity(0.7))
            .pulseHeartbeat(amplitude: .hero)
    }
}

/// Panel shown under `MileageHeroCard` listing a fixed set of anchor
/// landmarks with a progress bar per row. Complements the hero card's
/// single dramatic comparison with a multi-anchor view — the prototype's
/// "which landmarks have I crossed and how far to the next" story.
///
/// Anchor selection is fixed rather than adaptive so the list stays
/// stable week to week (progress bars re-fill smoothly instead of
/// re-ordering). The four picked span four orders of magnitude
/// (1 km → 15 500 km) so every user sees movement on at least one bar.
/// Top-of-Dashboard card that renders whichever preset goals the user
/// has opted into from Settings. When nobody has opted in the parent
/// hides this whole card — per review §2.3, users without intent see
/// nothing, users with intent get a feedback loop.
struct GoalsCard: View {

    let progress: [GoalProgress]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Today I want to", bundle: .pulse)
                .font(PulseDesign.cardTitleFont)
            VStack(spacing: 10) {
                ForEach(progress) { row in
                    GoalProgressRow(progress: row)
                }
            }
        }
        .pulseFeaturedCard()
    }
}

/// Day-zero / never-configured replacement for `GoalsCard`. Up to
/// A28, the Goals feature only manifested on the Dashboard *after*
/// the user found Settings → Goals and toggled at least one preset —
/// the dashboard surface itself never told them the feature existed.
/// This nudge is the single quiet row that bridges that gap: it's
/// not a full card, it doesn't shout, but it's enough to telegraph
/// "you can set a daily target" + give a one-click route there.
///
/// The row collapses naturally as soon as any goal is enabled
/// (the populated `GoalsCard` takes its place upstream), so users
/// who do opt in never see it again.
struct GoalsDiscoveryNudge: View {

    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "target")
                .foregroundStyle(PulseDesign.coral.opacity(0.85))
                .font(.system(size: 14, weight: .medium))
            Text("Set a daily target — Pulse will track progress toward it here.", bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Text("Open Settings", bundle: .pulse)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(PulseDesign.warmGray(0.05))
        )
    }
}

struct GoalProgressRow: View {

    let progress: GoalProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(GoalPresetLocalizer.title(for: progress.definition))
                    .font(.footnote)
                Spacer()
                if progress.isAchieved {
                    Label {
                        Text("Achieved", bundle: .pulse)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(PulseDesign.sage)
                } else {
                    Text(GoalPresetLocalizer.progressText(for: progress))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(PulseDesign.warmGray(0.08))
                    Capsule()
                        .fill(progress.isAchieved ? PulseDesign.sage : PulseDesign.coral)
                        .frame(width: geo.size.width * CGFloat(progress.fractionTowardsTarget))
                }
            }
            .frame(height: 4)
        }
    }
}

/// Translates a `GoalDefinition` into the presentation strings shown in
/// the Dashboard card and the Settings toggle. Lives in the app layer
/// so PulseCore stays locale-free.
extension Locale {
    /// `true` when the current locale prefers Simplified Chinese.
    /// Workaround for the xcstrings compile step not emitting
    /// dot-separated keys into the packaged resource bundle —
    /// several localizers fall back to a manual Swift pivot on this
    /// flag until the catalog pipeline is fixed.
    static var prefersChinese: Bool {
        Locale.current.language.languageCode?.identifier == "zh"
    }
}

/// Dot-separated keys in `Localizable.xcstrings` aren't resolving
/// against the app's packaged resource bundle in release builds
/// (neither through `Text(LocalizedStringKey, bundle:)` nor through
/// `NSLocalizedString(key:, bundle:)`). The xcstrings compile step
/// appears to skip these entries for both en + zh-Hans, so the
/// lookup returns the raw key. Rather than fight the catalog, the
/// localizers below carry a manual `zh-Hans` fallback pivoted on
/// `Locale.current`. Once the xcstrings pipeline is fixed the
/// manual pivots can go back to being straight bundle lookups.
enum GoalPresetLocalizer {

    static func title(for goal: GoalDefinition) -> String {
        let zh = Locale.prefersChinese
        switch goal.id {
        case "focus.active.3h":
            return zh ? "累计活跃 3 小时" : "3 hours of active time"
        case "focus.longest.45m":
            return zh ? "一口气专注 45 分钟" : "A 45-minute focus streak"
        case "switches.under30":
            return zh ? "应用切换不超过 30 次" : "Under 30 app switches"
        case "keystrokes.5k":
            return zh ? "敲满 5,000 键" : "5,000 keystrokes"
        default:
            return goal.id
        }
    }

    static func subtitle(for goal: GoalDefinition) -> String {
        let zh = Locale.prefersChinese
        switch goal.id {
        case "focus.active.3h":
            return zh ? "今天总活跃时间达到 3 小时" : "Reach 3 hours of tracked activity today."
        case "focus.longest.45m":
            return zh ? "一次不中断的专注会话 ≥ 45 分钟" : "One uninterrupted focus session ≥ 45 minutes."
        case "switches.under30":
            return zh ? "把今天的应用切换次数控制在 30 以内" : "Keep today's app switches below 30."
        case "keystrokes.5k":
            return zh ? "今天累计按键 ≥ 5,000 次" : "Accumulate 5,000+ key presses today."
        default:
            return ""
        }
    }

    /// "1h 23m / 3h" style progress string, locale-aware. For "at most"
    /// goals, flips to "12 / 30 (below threshold)" shape.
    static func progressText(for progress: GoalProgress) -> String {
        let actual = progress.actualValue
        let target = progress.definition.target
        switch progress.definition.metric {
        case .activeSeconds, .longestFocusSeconds:
            return "\(PulseFormat.duration(seconds: Int(actual))) / \(PulseFormat.duration(seconds: Int(target)))"
        case .appSwitches, .keystrokes:
            return "\(PulseFormat.integer(Int(actual))) / \(PulseFormat.integer(Int(target)))"
        }
    }
}

struct LandmarkProgressPanel: View {

    let distanceMillimeters: Double

    /// Stable anchor set, ordered from smallest to largest.
    private static let anchorKeys: [String] = [
        "kilometer", "marathon", "beijing_gz", "pacific"
    ]

    private var rows: [(Landmark, Double)] {
        let meters = distanceMillimeters / 1_000.0
        let library = LandmarkLibrary.standard.landmarks
        return Self.anchorKeys.compactMap { key in
            library.first(where: { $0.key == key }).map { landmark in
                let ratio = landmark.distanceMeters > 0 ? meters / landmark.distanceMeters : 0
                return (landmark, ratio)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // "Lifetime landmarks" rather than just "Landmarks" so
            // the reader knows the progress bars are cumulative
            // (A61 re-pointed this card to lifetime distance after
            // dogfood feedback "里程碑应该是历史的吧").
            Text("Lifetime landmarks", bundle: .pulse)
                .font(PulseDesign.cardTitleFont)
            VStack(spacing: 10) {
                ForEach(rows, id: \.0.key) { row in
                    LandmarkProgressRow(landmark: row.0, ratio: row.1)
                }
            }
        }
        .pulseFeaturedCard()
    }
}

struct LandmarkProgressRow: View {

    let landmark: Landmark
    let ratio: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if ratio >= 1 {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(PulseDesign.sage)
                }
                Text(PulseFormat.localizedLandmarkName(for: landmark))
                    .font(.footnote)
                Spacer()
                Text(valueText)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(PulseDesign.warmGray(0.08))
                    Capsule()
                        .fill(ratio >= 1 ? PulseDesign.sage : PulseDesign.coral)
                        .frame(width: geo.size.width * min(1, max(0, ratio)))
                }
            }
            .frame(height: 4)
        }
    }

    private var valueText: String {
        if ratio >= 1 {
            let rounded = (ratio * 10).rounded() / 10
            return "\(rounded.formatted(.number.precision(.fractionLength(1))))×"
        } else {
            let pct = Int((ratio * 100).rounded())
            return "\(pct)%"
        }
    }
}

struct SummaryCardsView: View {

    let summary: TodaySummary
    let trend: [DailyTrendPoint]

    private static let narrative = NarrativeEngine.standard

    var body: some View {
        // Pinned 2 columns (instead of `.adaptive`) so the right-side
        // 6-tile grid in the "Today's pulse" section keeps a consistent
        // 3-row × 2-col shape no matter how wide the window grows. The
        // column widths flex to fill whatever space the parent gives.
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]
        LazyVGrid(columns: columns, spacing: 12) {
            SummaryMetricCard(
                titleKey: "Distance",
                value: PulseFormat.distance(millimeters: summary.totalMouseDistanceMillimeters),
                series: trend.map(\.mouseDistanceMillimeters)
            )
            SummaryMetricCard(
                titleKey: "Clicks",
                value: PulseFormat.integer(summary.totalMouseClicks),
                series: trend.map { Double($0.mouseClicks) },
                narrativeSubtitle: clicksNarrative
            )
            SummaryMetricCard(
                titleKey: "Scrolls",
                value: PulseFormat.integer(summary.totalScrollTicks),
                series: trend.map { Double($0.scrollTicks) },
                narrativeSubtitle: scrollsNarrative
            )
            SummaryMetricCard(
                titleKey: "Keystrokes",
                value: PulseFormat.integer(summary.totalKeyPresses),
                series: trend.map { Double($0.keyPresses) },
                narrativeSubtitle: keystrokesNarrative
            )
            SummaryMetricCard(
                titleKey: "Active time",
                value: PulseFormat.duration(seconds: summary.totalActiveSeconds),
                series: [] // no per-day series for active time yet
            )
            SummaryMetricCard(
                titleKey: "Idle time",
                value: PulseFormat.duration(seconds: summary.totalIdleSeconds),
                series: trend.map { Double($0.idleSeconds) }
            )
        }
    }

    private var keystrokesNarrative: String? {
        Self.narrative
            .bestMatch(metric: .keystrokes, value: Double(summary.totalKeyPresses))
            .map { PulseFormat.narrativeSentence(for: $0) }
    }

    private var scrollsNarrative: String? {
        Self.narrative
            .bestMatch(metric: .scrollTicks, value: Double(summary.totalScrollTicks))
            .map { PulseFormat.narrativeSentence(for: $0) }
    }

    /// Pace-tier narrative for today's mouse-click count. Mirrors
    /// the playful tier ladder `KeyboardPeakCard.Tier` uses for KPM
    /// — the click count itself doesn't have natural content
    /// anchors the way keystrokes (words) and scroll ticks (pages)
    /// do, but a pace label is more interesting than a bare number
    /// once it's high enough to dramatize. Returns `nil` for quiet
    /// days so the tile doesn't get a forced descriptor on day-zero.
    private var clicksNarrative: String? {
        switch summary.totalMouseClicks {
        case ..<500:    return nil
        case ..<2_000:  return String(localized: "a steady clicking day", bundle: .pulse)
        case ..<5_000:  return String(localized: "a click-heavy day", bundle: .pulse)
        case ..<10_000: return String(localized: "a click hurricane", bundle: .pulse)
        default:        return String(localized: "a click marathon", bundle: .pulse)
        }
    }
}

/// One summary tile. Shows title + big value + optional 7-day sparkline
/// + optional delta-vs-yesterday chip + optional narrative subtitle. The
/// sparkline and delta come from the same `series`; passing an empty
/// series (or an all-zero one) hides both gracefully, so pre-rollup
/// installs don't render blank charts.
struct SummaryMetricCard: View {

    let titleKey: LocalizedStringKey
    let value: String
    let series: [Double]
    var narrativeSubtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(titleKey, bundle: .pulse)
                    .font(PulseDesign.labelFont)
                    .tracking(0.3)
                    .foregroundStyle(.secondary)
                Spacer()
                if let delta = deltaVsYesterday {
                    DeltaChip(deltaFraction: delta)
                }
            }
            Text(value)
                .font(PulseDesign.metricFont)
            if let narrativeSubtitle {
                Text(narrativeSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            // Always reserve the 22pt chart slot so all six summary
            // tiles line up to the same height, regardless of which
            // ones have usable trend data. Tiles with data render
            // the coral line + soft fill; tiles without (Active
            // time today, or first-day installs where every series
            // is < 2 points) render a thin warm-gray baseline so
            // the slot reads as "chart will appear once Pulse has
            // more days of data" rather than as a missing element
            // that breaks the grid's rhythm.
            ZStack(alignment: .bottom) {
                if showSparkline {
                    Sparkline(points: series, closed: true)
                        .fill(PulseDesign.coral.opacity(0.10))
                    Sparkline(points: series, closed: false)
                        .stroke(PulseDesign.coral, style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
                } else {
                    Rectangle()
                        .fill(PulseDesign.warmGray(0.18))
                        .frame(height: 1)
                }
            }
            .frame(height: 22)
        }
        .padding(PulseDesign.cardPadding * 0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PulseDesign.cardCornerRadius * 0.75)
                .fill(PulseDesign.warmGray(0.04))
        )
        .accessibilityElement(children: .contain)
    }

    private var showSparkline: Bool {
        series.count >= 2 && !series.allSatisfy({ $0 == 0 })
    }

    /// Fractional change (yesterday → today). Returns nil when there is
    /// no yesterday (series < 2 points) or when yesterday was zero (can't
    /// normalise).
    private var deltaVsYesterday: Double? {
        guard series.count >= 2 else { return nil }
        let yesterday = series[series.count - 2]
        let today = series.last ?? 0
        guard yesterday > 0 else { return nil }
        return (today - yesterday) / yesterday
    }
}

/// Tiny ±N% chip next to metric titles — signals "vs yesterday"
/// movement. Uses `+` / `−` typographic marks and the Vital Pulse
/// sage/amber palette instead of the previous green/orange arrows.
struct DeltaChip: View {

    let deltaFraction: Double

    var body: some View {
        let pct = Int((deltaFraction * 100).rounded())
        let isUp = deltaFraction >= 0
        Text(isUp ? "+\(pct)%" : "−\(abs(pct))%")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(isUp ? PulseDesign.deltaPositive : PulseDesign.deltaNegative)
    }
}

/// Line + optional area sparkline that stretches to fill its container.
/// Uses raw `Path` (not SwiftUI Charts) because Chart has more overhead
/// than warranted for a 40×22 tile. When `closed` is true, a baseline +
/// closing segment at the bottom make the shape fillable, which the
/// summary-card layout uses for a soft area tint under the line.
struct Sparkline: Shape {

    let points: [Double]
    let closed: Bool

    init(points: [Double], closed: Bool = false) {
        self.points = points
        self.closed = closed
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        let maxVal = max(points.max() ?? 1, 1)
        let step = points.count > 1 ? rect.width / CGFloat(points.count - 1) : rect.width
        for (index, value) in points.enumerated() {
            let x = CGFloat(index) * step
            let normalised = maxVal > 0 ? CGFloat(value / maxVal) : 0
            let y = rect.height * (1 - normalised)
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        if closed {
            path.addLine(to: CGPoint(x: rect.width, y: rect.height))
            path.addLine(to: CGPoint(x: 0, y: rect.height))
            path.closeSubpath()
        }
        return path
    }
}

/// 7-day trend line (F-01, basic). Plots total intentional events
/// (`keyPresses + mouseClicks`) per calendar day so the user can see
/// whether today trends with or against their recent rhythm. Empty days
/// render as a 0 point so the line stays continuous.
struct WeekTrendChart: View {

    let points: [DailyTrendPoint]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: the title used to stand alone
            // ("Weekly trend"), which left users guessing at what the
            // y-axis was actually counting. The subtitle now spells
            // it out so the chart is self-documenting at a glance.
            VStack(alignment: .leading, spacing: 2) {
                Text("Weekly trend", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
                Text("Keystrokes + clicks per day", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if points.allSatisfy({ $0.totalEvents == 0 }) {
                Text("No rolled-up activity yet. Check back once hourly roll-ups have run.", bundle: .pulse)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                Chart(points) { point in
                    LineMark(
                        x: .value("Day", point.day, unit: .day),
                        y: .value("Events", point.totalEvents)
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(PulseDesign.coral)

                    AreaMark(
                        x: .value("Day", point.day, unit: .day),
                        y: .value("Events", point.totalEvents)
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [PulseDesign.coral.opacity(0.18), PulseDesign.coral.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    PointMark(
                        x: .value("Day", point.day, unit: .day),
                        y: .value("Events", point.totalEvents)
                    )
                    .symbolSize(32)
                    .foregroundStyle(PulseDesign.coral)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisValueLabel()
                            .foregroundStyle(.secondary)
                        AxisGridLine()
                            .foregroundStyle(PulseDesign.warmGray(0.10))
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day)) { value in
                        if let date = value.as(Date.self) {
                            AxisValueLabel {
                                Text(PulseFormat.shortWeekday(date))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(height: 160)
            }
        }
        .pulseFeaturedCard()
    }

}

/// 24h × Nd activity heatmap (F-03). Days run top → bottom with today on
/// top; hours run left → right from 00:00 to 23:00. Each cell's opacity is
/// proportional to its share of the max-observed activity in the window.
/// Missing cells (no data rolled up for that hour) render at the minimum
/// opacity so the grid shape stays readable.
struct WeekHourlyHeatmap: View {

    let cells: [HeatmapCell]
    let days: Int

    private static let minOpacity: Double = 0.06
    private static let maxOpacity: Double = 0.95
    /// `Set<Int>` so the per-cell `.contains(hour)` membership check
    /// in the axis row is O(1). Pre-A34 this was an `[Int]` — 24
    /// linear scans across a 4-element array per body render, on a
    /// path that re-evaluates whenever `cells` changes (every
    /// 5-second refresh tick by default).
    private static let hourLabels: Set<Int> = [0, 6, 12, 18]

    /// Shared `DateFormatter` for the weekday axis labels. Pre-A34
    /// `shortDayName(_:)` allocated a fresh `DateFormatter` per
    /// `dayLabel(for:)` invocation — *up to 30 formatters per body
    /// render* on a 30-day heatmap, every refresh tick. Now
    /// configured once with `.autoupdatingCurrent` so live
    /// system-locale changes still flow through; reads after init
    /// are safe from the main thread (where SwiftUI bodies run).
    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.setLocalizedDateFormatFromTemplate("EEE")
        return f
    }()

    /// Single-pass derived view of `cells` — the keyed lookup, the
    /// max-activity ceiling, the hour-of-day argmax for the insight
    /// footer, and the formatted weekday labels are *all* computed
    /// from one walk over `cells`. Pre-A34 the body did three
    /// independent O(n) scans (`indexed()`, `cells.map(\.activityCount).max()`,
    /// and `peakHour()`) plus 30 DateFormatter allocations; now it's
    /// one pass + a tight 28-iteration loop for the day labels.
    private struct Aggregate {
        let lookup: [Int: Int]
        let maxActivity: Int
        let peakHour: Int?
        /// Pre-rendered weekday labels keyed by `dayOffset`. `0` and
        /// `1` are deliberately absent — those slots render the
        /// localised "Today" / "Yday" Text directly.
        let dayLabels: [Int: String]
    }

    private var aggregate: Aggregate {
        var lookup: [Int: Int] = [:]
        lookup.reserveCapacity(cells.count)
        var maxActivity = 1
        var byHour: [Int: Int] = [:]
        byHour.reserveCapacity(24)
        for cell in cells {
            lookup[Self.cellKey(day: cell.dayOffset, hour: cell.hour)] = cell.activityCount
            if cell.activityCount > maxActivity { maxActivity = cell.activityCount }
            byHour[cell.hour, default: 0] += cell.activityCount
        }
        let peak = byHour.max(by: { $0.value < $1.value })?.key

        var dayLabels: [Int: String] = [:]
        if days > 2 {
            let now = Date()
            let calendar = Calendar.current
            for dayOffset in 2..<days {
                if let date = calendar.date(byAdding: .day, value: -dayOffset, to: now) {
                    dayLabels[dayOffset] = Self.weekdayFormatter.string(from: date)
                }
            }
        }

        return Aggregate(
            lookup: lookup,
            maxActivity: maxActivity,
            peakHour: peak,
            dayLabels: dayLabels
        )
    }

    var body: some View {
        let agg = aggregate
        VStack(alignment: .leading, spacing: 14) {
            headlineText.font(PulseDesign.cardTitleFont)
            content(agg: agg)
            insightFooter(agg: agg)
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private var headlineText: some View {
        switch days {
        case ..<7:   Text("Recent heatmap",   bundle: .pulse)
        case 7:      Text("Weekly heatmap",   bundle: .pulse)
        case 8...14: Text("Two-week heatmap", bundle: .pulse)
        default:     Text("\(days)-day heatmap", bundle: .pulse)
        }
    }

    @ViewBuilder
    private func content(agg: Aggregate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<days, id: \.self) { dayOffset in
                HStack(spacing: 2) {
                    dayLabel(for: dayOffset, dayName: agg.dayLabels[dayOffset] ?? "")
                        .frame(width: 52, alignment: .trailing)
                    ForEach(0..<24, id: \.self) { hour in
                        let activity = agg.lookup[Self.cellKey(day: dayOffset, hour: hour)] ?? 0
                        let intensity = Double(activity) / Double(agg.maxActivity)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Self.heatColor(intensity: intensity))
                            .frame(height: 16)
                    }
                }
            }
            HStack(spacing: 2) {
                Color.clear.frame(width: 52, height: 14)
                ForEach(0..<24, id: \.self) { hour in
                    // Pre-A26: `.font(.system(size: 9))`. Borderline
                    // unreadable on Retina, especially in zh-Hans
                    // builds where the hour ticks were the only
                    // axis label. Bumped to caption2 + .medium so
                    // the 24-hour anchors are scannable at the
                    // dashboard's normal viewing distance.
                    Text(Self.hourLabels.contains(hour) ? "\(hour)" : "")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            // Color-scale legend — "less □□□□□ more". Without
            // a legend the user couldn't tell whether light coral
            // meant "quiet hour" or "missing data"; the ramp is
            // single-hue so there's no second-color disambiguation
            // to read from. The legend is rendered with the same
            // 5-step quantisation as `heatColor(intensity:)` so the
            // strip is a literal sample of the cell-fill scale.
            HStack(spacing: 6) {
                Color.clear.frame(width: 52)
                Text("less", bundle: .pulse)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 2) {
                    ForEach(0..<5, id: \.self) { step in
                        let intensity = Double(step) / 4.0
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Self.heatColor(intensity: intensity))
                            .frame(width: 14, height: 10)
                    }
                }
                Text("more", bundle: .pulse)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.top, 6)
        }
    }

    @ViewBuilder
    private func insightFooter(agg: Aggregate) -> some View {
        if let peak = agg.peakHour {
            let descriptorKey = Self.descriptorKey(forHour: peak)
            let hourString = String(format: "%02d:00", peak)
            HStack(spacing: 6) {
                Text("Peak at \(hourString)", bundle: .pulse)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(descriptorKey, bundle: .pulse)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 4)
        }
    }

    /// Map a peak hour to a localised "morning / afternoon / evening /
    /// night" descriptor key. Four buckets keep the copy short and avoid
    /// edge-case phrasing.
    private static func descriptorKey(forHour hour: Int) -> LocalizedStringKey {
        switch hour {
        case 5..<12:  return "heatmap.peak.morning"
        case 12..<17: return "heatmap.peak.afternoon"
        case 17..<22: return "heatmap.peak.evening"
        default:      return "heatmap.peak.night"
        }
    }

    /// Maps intensity ∈ [0, 1] onto a single-colour opacity ramp in the
    /// Vital Pulse Coral hue. Replaces the previous HSB rainbow (green →
    /// yellow → orange → red) which made the dashboard look like a
    /// data-centre control panel. Empty hours still render at 0.04 so the
    /// grid shape stays readable against the card background.
    private static func heatColor(intensity: Double) -> Color {
        let clamped = max(0, min(1, intensity))
        let opacity = 0.04 + 0.82 * clamped  // 0.04 → 0.86
        return PulseDesign.coral.opacity(opacity)
    }

    @ViewBuilder
    private func dayLabel(for dayOffset: Int, dayName: String) -> some View {
        switch dayOffset {
        case 0:
            Text("Today", bundle: .pulse)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        case 1:
            Text("Yday", bundle: .pulse)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        default:
            Text(dayName)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private static func cellKey(day: Int, hour: Int) -> Int {
        day * 24 + hour
    }
}

/// F-43 — Rhythm-section card that compares the last N days against
/// the N days before that across the four daily-trend metrics
/// (keystrokes, clicks, mouse distance, scrolls). Uses the same
/// `DeltaChip` visual language the per-tile "vs yesterday" chip
/// uses so "up %" feels consistent across the Dashboard. When the
/// previous period is all-zero the chip is replaced with a "new"
/// label — a 200%-style chip on an empty baseline would be noise.
struct WeekOverWeekCard: View {

    let comparison: PeriodComparison

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: pre-A28 the card showed an
            // ambiguous "N-day window" caption. New users couldn't
            // tell whether the +23% on a row meant "vs the 7 days
            // before that" or "vs a rolling 14-day average". The
            // subtitle now spells the comparison out explicitly so
            // the row deltas read unambiguously.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("This week vs last", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                    Spacer()
                    Text(
                        "\(comparison.currentPeriodDayCount)-day window",
                        bundle: .pulse
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Text("Last \(comparison.currentPeriodDayCount) days vs the \(comparison.currentPeriodDayCount) days before that", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 10) {
                ForEach(comparison.rows, id: \.metric) { row in
                    WeekOverWeekRow(row: row)
                }
            }
        }
        .pulseFeaturedCard()
    }
}

/// One metric's row inside `WeekOverWeekCard`. Title on the left,
/// current-period total in the middle, delta chip on the right.
struct WeekOverWeekRow: View {

    let row: PeriodComparisonRow

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Self.titleKey(for: row.metric), bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Text(Self.formattedCurrent(for: row))
                .font(.body.monospacedDigit())
            if let delta = row.deltaFraction {
                DeltaChip(deltaFraction: delta)
                    .frame(width: 52, alignment: .trailing)
            } else {
                Text("new", bundle: .pulse)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PulseDesign.deltaPositive)
                    .frame(width: 52, alignment: .trailing)
            }
        }
    }

    private static func titleKey(for metric: PeriodMetric) -> LocalizedStringKey {
        switch metric {
        case .keystrokes:                return "Keystrokes"
        case .mouseClicks:               return "Clicks"
        case .mouseDistanceMillimeters:  return "Distance"
        case .scrollTicks:               return "Scrolls"
        }
    }

    private static func formattedCurrent(for row: PeriodComparisonRow) -> String {
        switch row.metric {
        case .mouseDistanceMillimeters:
            return PulseFormat.distance(millimeters: row.currentValue)
        default:
            return PulseFormat.integer(Int(row.currentValue.rounded()))
        }
    }
}

/// Foot-of-Dashboard diagnostics panel (F-49 "自检状态页" deepening).
/// Surfaces the data already carried in `HealthSnapshot` so users can
/// answer "Is Pulse actually working?" without opening the menu bar.
/// Highlights a prominent warning row if `isSilentlyFailing` triggers —
/// the most actionable signal after permissions.
struct DiagnosticsCard: View {

    let snapshot: HealthSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Diagnostics", bundle: .pulse)
                .font(PulseDesign.cardTitleFont)

            if snapshot.isSilentlyFailing {
                Label {
                    Text("No writes in the last minute — Pulse may have lost a permission. Open Settings → Diagnostics or recheck Input Monitoring + Accessibility under System Settings.", bundle: .pulse)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(.footnote)
                .foregroundStyle(PulseDesign.amber)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(PulseDesign.amber.opacity(0.10))
                )
            }

            metricRow(labelKey: "Last data point",
                      value: snapshot.lastWriteAt.map { PulseFormat.ago(from: $0, to: snapshot.capturedAt) }
                        ?? String(localized: "never", bundle: .pulse))
            metricRow(labelKey: "Last rollup",
                      value: mostRecentRollup.map { PulseFormat.ago(from: $0, to: snapshot.capturedAt) }
                        ?? String(localized: "never", bundle: .pulse))
            metricRow(labelKey: "Database size",
                      value: snapshot.databaseFileSizeBytes.map(PulseFormat.bytes) ?? "–")
            metricRow(labelKey: "Total ingest batches",
                      value: PulseFormat.integer(snapshot.writer.totalFlushes))

            if let error = snapshot.writer.lastErrorDescription,
               let errorAt = snapshot.writer.lastErrorAt {
                Divider().overlay(PulseDesign.warmGray(0.12))
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Last writer error", bundle: .pulse)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.footnote)
                    .foregroundStyle(PulseDesign.amber)
                    Text("\(PulseFormat.ago(from: errorAt, to: snapshot.capturedAt)): \(error)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                }
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func metricRow(labelKey: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(labelKey, bundle: .pulse)
                .font(.footnote)
            Spacer()
            Text(value)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var mostRecentRollup: Date? {
        [
            snapshot.rollupStamps.rawToSecond,
            snapshot.rollupStamps.secondToMinute,
            snapshot.rollupStamps.minuteToHour,
            snapshot.rollupStamps.foregroundAppToMin,
            snapshot.rollupStamps.minAppToHour,
            snapshot.rollupStamps.idleEventsToMin,
            snapshot.rollupStamps.purgeExpired
        ].compactMap { $0 }.max()
    }
}

/// Dashboard card for A27 cross-metric insights. Renders up to three
/// rule-fired observations, each as an icon + headline + body row.
/// Only shown when `insights` is non-empty; the empty state is the
/// absence of the card itself (avoids "nothing interesting today"
/// filler that would compete with real signal elsewhere on the
/// Dashboard).
///
/// Localization follows the same pattern as `DashboardModel`'s
/// formatted strings: `NSLocalizedString` + `String.localizedStringWithFormat`
/// with positional arguments, so the String Catalog can flip
/// interpolation order per language.
struct InsightsCard: View {

    let insights: [Insight]

    /// Copy the Dashboard-wide cache so a fresh InsightsCard on a
    /// re-render doesn't re-load every bundle's display name from
    /// `NSWorkspace`.
    private static let displayNameCache = BundleDisplayNameCache()

    /// At most three rows — past that the card becomes a wall of
    /// text and the first-glance value of the Dashboard suffers.
    private static let visibleLimit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: pre-A29 the card had a lone
            // "Today's insights" title, leaving first-time users
            // unsure where the rows came from. The subtitle now
            // grounds the source: each row is something Pulse
            // *noticed* against the user's recent rhythm, not a
            // raw stat reproduced from elsewhere on the dashboard.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(PulseDesign.coral)
                    Text("Today's insights", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Patterns Pulse noticed in today's activity, compared to your usual rhythm.", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(insights.prefix(Self.visibleLimit))) { insight in
                    row(for: insight)
                }
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func row(for insight: Insight) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(for: insight))
                .foregroundStyle(accent(for: insight.kind))
                .font(.system(size: 15, weight: .medium))
                .frame(width: 22, alignment: .center)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: headline(for: insight.payload))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(verbatim: body(for: insight.payload))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Presentation helpers

    private func icon(for insight: Insight) -> String {
        switch insight.payload {
        case .activityAnomaly(.above, _, _, _): "arrow.up.forward.circle"
        case .activityAnomaly(.below, _, _, _): "arrow.down.forward.circle"
        case .deepFocusStandout: "waveform.path.ecg"
        case .singleAppDominance: "circle.grid.cross"
        case .hourlyActivityAnomaly: "clock.badge.exclamationmark"
        case .streakAtRisk: "flame.circle"
        }
    }

    private func accent(for kind: Insight.Kind) -> Color {
        switch kind {
        case .celebratory: PulseDesign.coral
        case .curious: PulseDesign.coral.opacity(0.8)
        case .neutral: .secondary
        }
    }

    private func headline(for payload: InsightPayload) -> String {
        switch payload {
        case let .activityAnomaly(direction, percentOff, _, _):
            switch direction {
            case .above:
                return String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Today is %lld%% busier than usual",
                        bundle: .pulse,
                        comment: "Insight headline — activity anomaly, above baseline"
                    ),
                    Int64(percentOff)
                )
            case .below:
                return String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Today is %lld%% quieter than usual",
                        bundle: .pulse,
                        comment: "Insight headline — activity anomaly, below baseline"
                    ),
                    Int64(percentOff)
                )
            }
        case .deepFocusStandout:
            return String(
                localized: "Biggest focus stretch this week",
                bundle: .pulse,
                comment: "Insight headline — today's longest focus beats the weekly median"
            )
        case let .singleAppDominance(bundleId, _, _):
            let app = Self.displayNameCache.name(for: bundleId)
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "Focused day in %@",
                    bundle: .pulse,
                    comment: "Insight headline — one app dominated today; %@ is display name"
                ),
                app
            )
        case let .hourlyActivityAnomaly(hour, direction, percentOff, _, _):
            let label = String(format: "%02d:00", hour)
            switch direction {
            case .above:
                return String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Your %@ hour was %lld%% busier than usual",
                        bundle: .pulse,
                        comment: "Insight headline — hourly anomaly above baseline. %@ is HH:00, %lld is percent."
                    ),
                    label,
                    Int64(percentOff)
                )
            case .below:
                return String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Your %@ hour was %lld%% quieter than usual",
                        bundle: .pulse,
                        comment: "Insight headline — hourly anomaly below baseline."
                    ),
                    label,
                    Int64(percentOff)
                )
            }
        case let .streakAtRisk(currentStreak, _, _):
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "Keep your %lld-day streak going",
                    bundle: .pulse,
                    comment: "Insight headline — streak at risk. %lld is the current streak in days."
                ),
                Int64(currentStreak)
            )
        }
    }

    private func body(for payload: InsightPayload) -> String {
        switch payload {
        case let .activityAnomaly(_, _, todayKeys, medianKeys):
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "Typical day: about %lld key presses. Today: %lld.",
                    bundle: .pulse,
                    comment: "Insight body — activity anomaly comparison numbers"
                ),
                Int64(medianKeys),
                Int64(todayKeys)
            )
        case let .deepFocusStandout(todaySec, _, bundleId, percentAbove):
            let app = Self.displayNameCache.name(for: bundleId)
            let duration = PulseFormat.duration(seconds: todaySec)
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "%@ in %@ — %lld%% longer than your weekly median.",
                    bundle: .pulse,
                    comment: "Insight body — deep focus standout; duration, app, percent"
                ),
                duration,
                app,
                Int64(percentAbove)
            )
        case let .singleAppDominance(bundleId, fraction, seconds):
            let app = Self.displayNameCache.name(for: bundleId)
            let duration = PulseFormat.duration(seconds: seconds)
            let percent = Int((fraction * 100).rounded())
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "%@ accounted for %lld%% of your active time (%@).",
                    bundle: .pulse,
                    comment: "Insight body — single app dominance; app, percent, duration"
                ),
                app,
                Int64(percent),
                duration
            )
        case let .hourlyActivityAnomaly(hour, _, _, todayCount, medianCount):
            let label = String(format: "%02d:00", hour)
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "Usually about %lld events at %@. Today: %lld.",
                    bundle: .pulse,
                    comment: "Insight body — hourly anomaly comparison. %lld median, %@ HH:00, %lld today."
                ),
                Int64(medianCount),
                label,
                Int64(todayCount)
            )
        case let .streakAtRisk(_, activeHoursToday, hoursToQualify):
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "%lld active hours so far today — %lld more and today counts toward the streak.",
                    bundle: .pulse,
                    comment: "Insight body — streak at risk. First %lld is hours logged today, second is hours remaining to qualify."
                ),
                Int64(activeHoursToday),
                Int64(hoursToQualify)
            )
        }
    }
}

// MARK: - F-37 — Focus Mode card

/// F-37 — surfaces today's macOS Focus / Do-Not-Disturb time. Reads
/// `DashboardModel.focusSecondsToday / focusFractionToday`. Auto-
/// hides until at least one Focus event has fired (the upstream
/// guard in `focusSection`).
struct FocusModeCard: View {

    let secondsToday: Int
    let fractionToday: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "moon.zzz.fill")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("DND / Focus mode time", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(PulseFormat.duration(seconds: secondsToday))
                    .font(PulseDesign.heroSecondaryFont)
                    .foregroundStyle(PulseDesign.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "%.0f%% of today",
                                bundle: .pulse,
                                comment: "F-37 FocusModeCard — fraction of elapsed day spent in Focus mode."
                            ),
                            fractionToday * 100
                        )
                    )
                    .font(.footnote.monospacedDigit())
                    Text("DND / Work / Personal / Sleep …", bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .pulseFeaturedCard()
    }
}

/// Narrates today's single longest uninterrupted run in one app — the
/// "深度专注片段" the product review flags as the most under-exploited
/// signal we already collect. Empty state is a Landmark-style nudge; the
/// populated state pairs the raw duration with a `NarrativeEngine`
/// sentence ("≈ 3× a pomodoro") so the card fits the wider narrative
/// program A16 kicks off.
struct DeepFocusCard: View {

    let segment: FocusSegment?

    private static let displayNameCache = BundleDisplayNameCache()
    private static let narrative = NarrativeEngine.standard

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(segment == nil ? 0.35 : 0.85)
                Text("Deep focus today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            if let segment {
                filled(segment)
            } else {
                empty
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func filled(_ segment: FocusSegment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(PulseFormat.duration(seconds: segment.durationSeconds))
                .font(PulseDesign.heroSecondaryFont)
                .monospacedDigit()
                .foregroundStyle(PulseDesign.coral)
            let app = Self.displayNameCache.name(for: segment.bundleId)
            let start = PulseFormat.clockTime(segment.startedAt)
            let end = PulseFormat.clockTime(segment.endedAt)
            Text("\(app) · \(start) – \(end)", bundle: .pulse)
                .font(.body)
                .foregroundStyle(.primary)
                .opacity(0.8)
            if let narrative = Self.narrative.bestMatch(
                metric: .focusDurationSeconds,
                value: Double(segment.durationSeconds)
            ) {
                Text(PulseFormat.narrativeSentence(for: narrative))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var empty: some View {
        Text("Still warming up — your longest focus streak shows up once you've spent 20+ minutes in one app without going idle.", bundle: .pulse)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }
}

/// F-09 — the "专注度环形图". Renders today's per-category foreground
/// time as a donut (deep focus / communication / browsing / other)
/// with the deep-focus percentage in the center and a legend below.
/// Per Q-01 (decision D) the categorisation is auto via
/// `AppCategoryClassifier`; user-whitelist overrides are deferred
/// to v1.3.
struct FocusDonutCard: View {

    let donut: FocusDonut

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: pre-A29 the card showed only
            // a "Focus breakdown" title. The four donut segments —
            // Communication / Creation / Browsing / Other — are
            // auto-classified from each app's bundle id by
            // `AppCategoryClassifier`, so a user looking at a
            // slice labelled "Communication" had no on-card hint
            // for which apps fell into it. The subtitle now grounds
            // the categorisation source.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chart.pie")
                        .foregroundStyle(PulseDesign.coral)
                        .opacity(0.85)
                    Text("Focus breakdown", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Today's foreground time, grouped automatically by the kind of app you were in.", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: 24) {
                FocusDonutShape(donut: donut)
                    .frame(width: 120, height: 120)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(donut.segments) { segment in
                        FocusDonutLegendRow(
                            segment: segment,
                            fraction: donut.totalSeconds > 0
                                ? Double(segment.seconds) / Double(donut.totalSeconds)
                                : 0
                        )
                    }
                }
            }
        }
        .pulseFeaturedCard()
    }
}

struct FocusDonutShape: View {

    let donut: FocusDonut

    var body: some View {
        GeometryReader { geo in
            let diameter = min(geo.size.width, geo.size.height)
            let lineWidth = diameter * 0.18
            ZStack {
                Circle()
                    .strokeBorder(PulseDesign.warmGray(0.08), lineWidth: lineWidth)
                    .frame(width: diameter, height: diameter)
                donutRing(diameter: diameter, lineWidth: lineWidth)
                VStack(spacing: 0) {
                    Text("\(Int((donut.deepFocusFraction * 100).rounded()))%")
                        .font(PulseDesign.heroSecondaryFont)
                        .monospacedDigit()
                        .foregroundStyle(PulseDesign.coral)
                    Text("deep focus", bundle: .pulse)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    @ViewBuilder
    private func donutRing(diameter: CGFloat, lineWidth: CGFloat) -> some View {
        let total = max(donut.totalSeconds, 1)
        var cursor: Double = 0
        ZStack {
            ForEach(donut.segments) { segment in
                let fraction = Double(segment.seconds) / Double(total)
                let startFraction = cursor
                let endFraction = cursor + fraction
                let _ = (cursor = endFraction)
                if segment.seconds > 0 {
                    Circle()
                        .trim(from: startFraction, to: endFraction)
                        .stroke(
                            FocusDonutCategoryPalette.color(for: segment.category),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt)
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: diameter, height: diameter)
                }
            }
        }
    }
}

struct FocusDonutLegendRow: View {

    let segment: FocusDonutSegment
    let fraction: Double

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(FocusDonutCategoryPalette.color(for: segment.category))
                .frame(width: 8, height: 8)
            Text(Self.title(for: segment.category))
                .font(.footnote)
            Spacer()
            Text("\(Int((fraction * 100).rounded()))% · \(PulseFormat.duration(seconds: segment.seconds))")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    /// Manually localised label — same catalog-compile workaround
    /// as `KeyboardPeakCard.Tier.localizedLabel`.
    private static func title(for category: AppCategory) -> String {
        let zh = Locale.prefersChinese
        switch category {
        case .deepFocus:     return zh ? "深度专注" : "Deep focus"
        case .communication: return zh ? "沟通协作" : "Communication"
        case .browsing:      return zh ? "浏览网页" : "Browsing"
        case .other:         return zh ? "其它"     : "Other"
        }
    }
}

enum FocusDonutCategoryPalette {
    static func color(for category: AppCategory) -> Color {
        switch category {
        case .deepFocus:     return PulseDesign.coral
        case .communication: return PulseDesign.amber
        case .browsing:      return PulseDesign.sage
        case .other:         return PulseDesign.warmGray(0.4)
        }
    }
}

/// F-12 — Dashboard card that headlines today's busiest typing minute.
/// Shows KPM + the clock time it hit + a descriptive tier label
/// ("hunt-and-peck" → "sprint"). Empty state matches DeepFocusCard's
/// so the Focus section reads consistently on day-zero.
///
/// Tier bands are deliberately coarse (five steps) — 5 WPM resolution
/// is pointless for "whoa, did I type that fast?" payoff. Values and
/// anchor names match the WPM ladder every touch-typing tutorial uses,
/// divided by ~5 chars/word to land in keys-per-minute.
struct KeyboardPeakCard: View {

    let peak: KeyPressPeakMinute?

    enum Tier: Int, CaseIterable {
        case huntAndPeck    // < 120 KPM ≈ < 24 WPM
        case casual         // 120 – 200 KPM ≈ 24 – 40 WPM
        case touchTypist    // 200 – 300 KPM ≈ 40 – 60 WPM
        case fast           // 300 – 400 KPM ≈ 60 – 80 WPM
        case sprint         // ≥ 400 KPM

        static func classify(_ kpm: Int) -> Tier {
            switch kpm {
            case ..<120:  return .huntAndPeck
            case ..<200:  return .casual
            case ..<300:  return .touchTypist
            case ..<400:  return .fast
            default:      return .sprint
            }
        }

        /// Manually localised label. Same catalog-compile
        /// workaround as `GoalPresetLocalizer` — the xcstrings
        /// pipeline drops dot-separated keys, so pivot on
        /// `Locale.prefersChinese` in Swift.
        var localizedLabel: String {
            let zh = Locale.prefersChinese
            switch self {
            case .huntAndPeck:  return zh ? "逐键寻找节奏"     : "hunt-and-peck pace"
            case .casual:       return zh ? "日常写作节奏"     : "casual typing pace"
            case .touchTypist:  return zh ? "盲打流畅节奏"     : "touch-typist pace"
            case .fast:         return zh ? "快速打字节奏"     : "fast-typist pace"
            case .sprint:       return zh ? "键盘冲刺节奏"     : "keyboard-sprint pace"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: pre-A32 the card showed only
            // "Peak typing minute" + the KPM hero. Users without
            // unit literacy ("what is a KPM?") had to read the
            // tier-pace label below the hero to back-derive the
            // meaning. Subtitle now grounds the metric and the
            // acronym in one line.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "keyboard")
                        .foregroundStyle(PulseDesign.coral)
                        .opacity(peak == nil ? 0.35 : 0.85)
                    Text("Peak typing minute", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Today's fastest minute, in keystrokes per minute (KPM).", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let peak {
                filled(peak)
            } else {
                empty
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func filled(_ peak: KeyPressPeakMinute) -> some View {
        let tier = Tier.classify(peak.kpm)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(PulseFormat.integer(peak.kpm))
                    .font(PulseDesign.heroSecondaryFont)
                    .monospacedDigit()
                    .foregroundStyle(PulseDesign.coral)
                Text("KPM", bundle: .pulse)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            Text("at \(PulseFormat.clockTime(peak.minuteStart))", bundle: .pulse)
                .font(.body)
                .foregroundStyle(.primary)
                .opacity(0.8)
            Text(tier.localizedLabel)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var empty: some View {
        Text("No typing yet — once you've pressed a key this card will show today's busiest minute.", bundle: .pulse)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }
}

/// Dashboard card that summarises today's session rhythm — how many
/// sessions, avg / median duration, a classification label ranging
/// from "quick checker" to "deep worker". Backed by `SessionPosture`
/// per review §3.6 ("are you 5-min-per-jump or 40-min-per-slab?").
struct UsagePostureCard: View {

    let posture: SessionPosture

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Today's rhythm", bundle: .pulse)
                .font(PulseDesign.cardTitleFont)
            if posture.sessionCount == 0 {
                Text("Not enough app-switch data yet — keep using your Mac and this card will tell you whether today is a checker day or a deep-worker day.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            } else {
                filled
            }
        }
        .pulseFeaturedCard()
    }

    private var filled: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 28) {
                stat(
                    label: Text("Sessions", bundle: .pulse),
                    value: "\(posture.sessionCount)"
                )
                stat(
                    label: Text("Median", bundle: .pulse),
                    value: PulseFormat.duration(seconds: posture.medianDurationSeconds)
                )
                stat(
                    label: Text("Average", bundle: .pulse),
                    value: PulseFormat.duration(seconds: posture.averageDurationSeconds)
                )
                stat(
                    label: Text("Longest", bundle: .pulse),
                    value: PulseFormat.duration(seconds: posture.longestDurationSeconds)
                )
                Spacer()
            }
            Text(Self.classificationSentence(for: posture), bundle: .pulse)
                .font(.body)
                .foregroundStyle(Self.classificationColor(for: posture))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func stat(label: Text, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            label
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Text(value)
                .font(PulseDesign.metricFont)
        }
    }

    /// Color each classification according to its "depth":
    ///   deep-worker  → Sage (positive, steady)
    ///   steady-flow  → Sage
    ///   short-form   → Amber (not bad, just shallow)
    ///   checker      → Amber (more shallow)
    private static func classificationColor(for posture: SessionPosture) -> Color {
        posture.medianDurationSeconds >= 15 * 60 ? PulseDesign.sage : PulseDesign.amber
    }

    private static func classificationSentence(for posture: SessionPosture) -> LocalizedStringKey {
        let median = posture.medianDurationSeconds
        if median >= 30 * 60 {
            return "Deep-worker mode — most of your sessions today run half an hour or more."
        } else if median >= 15 * 60 {
            return "Steady flow — sessions are long enough to settle into real work."
        } else if median >= 5 * 60 {
            return "Short-form work — lots of 5-to-15-minute sessions today."
        } else {
            return "Checker mode — mostly quick dips today, not long-form focus."
        }
    }
}

/// F-10 — a full-day horizontal band showing which app had focus at
/// each moment. The bar spans 24h (not the partial-day slice) so the
/// user can visually place "now" against the whole day. The trailing
/// `dayEnd → midnight` portion stays visually empty — a stretched
/// 15h bar on a 15h-of-today timeline would be misleading.
///
/// Bundle colors come from a deterministic palette lookup
/// (`DayTimelineCard.color(for:)`) so the same app stays the same
/// color across refresh ticks, locales, and process restarts.
struct DayTimelineCard: View {

    let timeline: DayTimeline?

    private static let displayNameCache = BundleDisplayNameCache()
    private static let barHeight: CGFloat = 32
    /// `Set<Int>` (was `[Int]`) so the `.contains(hour)` membership
    /// check inside the 24-cell axis ForEach is O(1) instead of a
    /// linear scan over a 4-element array per cell. Same pattern as
    /// `WeekHourlyHeatmap.hourLabels` after the round-9 perf pass.
    private static let hourLabels: Set<Int> = [0, 6, 12, 18]

    private static let palette: [Color] = [
        PulseDesign.sage,
        PulseDesign.coral,
        PulseDesign.amber,
        .blue,
        .purple,
        .teal,
        .indigo,
        .pink
    ]

    var body: some View {
        if let timeline, !timeline.isEmpty {
            populated(timeline)
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func populated(_ timeline: DayTimeline) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "clock")
                    .foregroundStyle(PulseDesign.sage)
                    .opacity(0.85)
                Text("Today's timeline", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            bar(timeline)
                .frame(height: Self.barHeight)
            axis
            legend(timeline)
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func bar(_ timeline: DayTimeline) -> some View {
        // `TimelineView(.periodic(by: 60))` re-evaluates every
        // minute, which is plenty for a 24-hour-wide bar — the
        // "now" needle moves about 0.07% of the bar's width per
        // minute. SwiftUI hands us `context.date` so we don't have
        // to thread Date.now through the model just to draw a
        // single line.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            GeometryReader { proxy in
                let totalWidth = proxy.size.width
                let daySpan: TimeInterval = 86_400
                let nowOffset = context.date.timeIntervalSince(timeline.dayStart)
                let nowIsToday = nowOffset >= 0 && nowOffset < daySpan
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.08))
                    ForEach(Array(timeline.segments.enumerated()), id: \.offset) { _, segment in
                        let offset = segment.startedAt.timeIntervalSince(timeline.dayStart)
                        let width = max(1, CGFloat(Double(segment.durationSeconds) / daySpan) * totalWidth)
                        Self.color(for: segment.bundleId)
                            .opacity(0.85)
                            .frame(width: width)
                            .offset(x: CGFloat(offset / daySpan) * totalWidth)
                    }
                    // Pre-A29 the bar offered no "where are we now"
                    // anchor — a user looking at a sparse afternoon
                    // had to count from the 12 axis tick to figure
                    // out whether the gap on the right was "evening
                    // hasn't happened yet" or "evening was idle". A
                    // 1.5 pt coral needle now marks the current
                    // time, but only when the timeline's date range
                    // actually contains the current moment (so
                    // historical-day variants of this card don't
                    // get a misleading marker).
                    if nowIsToday {
                        Rectangle()
                            .fill(PulseDesign.coral.opacity(0.85))
                            .frame(width: 1.5)
                            .offset(x: CGFloat(nowOffset / daySpan) * totalWidth)
                            .accessibilityHidden(true)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    @ViewBuilder
    private var axis: some View {
        HStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { hour in
                // Pre-A29 these ticks rendered at `system: 9` —
                // the same below-readable size the chronotype +
                // heatmap axis labels carried before. Bumped to
                // `caption2 + medium` for consistency with the
                // round-2 / round-3 axis-tick treatment.
                Text(Self.hourLabels.contains(hour) ? "\(hour)" : "")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func legend(_ timeline: DayTimeline) -> some View {
        let top = timeline.topBundles(limit: 3)
        if !top.isEmpty {
            HStack(spacing: 16) {
                ForEach(Array(top.enumerated()), id: \.offset) { _, entry in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Self.color(for: entry.bundleId).opacity(0.85))
                            .frame(width: 8, height: 8)
                        Text(Self.displayNameCache.name(for: entry.bundleId))
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(PulseFormat.duration(seconds: entry.totalSeconds))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.top, 2)
        }
    }

    // MARK: - Colour mapping

    /// Deterministic palette pick — same bundle id always gets the
    /// same color across refresh ticks, locale changes, and process
    /// restarts. Avoids `String.hashValue` (per-process randomised
    /// seed) and the ordering drift that would come with it.
    static func color(for bundleId: String) -> Color {
        var sum = 0
        for scalar in bundleId.unicodeScalars {
            sum &+= Int(scalar.value)
        }
        return palette[abs(sum) % palette.count]
    }
}

/// F-26 — today's rest recap. Walks completed `idle_entered` /
/// `idle_exited` pairs (and any still-open idle segment) and
/// surfaces count + longest + total. Complements the A15 "Idle time"
/// summary tile — the tile is a single aggregate number, this card
/// explains its shape (one 90-minute rest or ten 9-minute micro-pauses
/// are very different usage patterns).
///
/// Renders nothing when no rest has been recorded today — the A15
/// tile already carries the "0 minutes idle" case, a dedicated empty
/// card would be noise.
struct RestCard: View {

    let rest: RestDay

    var body: some View {
        if rest.count == 0 {
            EmptyView()
        } else {
            populated
        }
    }

    private var populated: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "cup.and.saucer")
                    .foregroundStyle(PulseDesign.sage)
                    .opacity(0.85)
                Text("Rests today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            HStack(spacing: 28) {
                stat(
                    label: Text("Count", bundle: .pulse),
                    value: "\(rest.count)"
                )
                stat(
                    label: Text("Longest", bundle: .pulse),
                    value: PulseFormat.duration(seconds: rest.longestSeconds)
                )
                stat(
                    label: Text("Total", bundle: .pulse),
                    value: PulseFormat.duration(seconds: rest.totalSeconds)
                )
                Spacer()
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func stat(label: Text, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            label
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Text(value)
                .font(PulseDesign.metricFont)
        }
    }
}

/// F-22 — today's "passive consumption" (screen-on idle while an app
/// was foregrounded). Surfaces the dominant bundle so the one-line
/// story reads "30 min while Safari was in front" — the classic
/// video / long-form read signature. Auto-hides when the day has no
/// qualifying time via the parent `if passive.totalSeconds > 0`.
struct PassiveConsumptionCard: View {

    let passive: PassiveConsumption

    private static let displayNameCache = BundleDisplayNameCache()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "play.rectangle")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Passive consumption today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            Text(PulseFormat.duration(seconds: passive.totalSeconds))
                .font(PulseDesign.heroSecondaryFont)
                .monospacedDigit()
                .foregroundStyle(PulseDesign.coral)
            if let top = passive.topBundle {
                let share = passive.totalSeconds > 0
                    ? Double(top.seconds) / Double(passive.totalSeconds)
                    : 0
                let app = Self.displayNameCache.name(for: top.bundleId)
                let percent = Int((share * 100).rounded())
                Text("Mostly while \(app) was in front (\(percent)%)", bundle: .pulse)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .opacity(0.8)
            }
            Text("Screen-on time with no input — watched, read, or stepped away while the app kept the foreground.", bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .pulseFeaturedCard()
    }
}

// MARK: - F-40 — Chronotype card

/// F-40 — surfaces the user's chronotype label ("morning person /
/// night owl") with a small 24-hour activity sparkline beneath. Reads
/// `DashboardModel.chronotype`, which the model populates from
/// `EventStore.chronotype(...)` on the same refresh path. Auto-hides
/// upstream when there's not enough activity to classify.
struct ChronotypeCard: View {

    let chronotype: Chronotype

    /// Hour-formatter (`HH:00` style) shared across the card so both
    /// the centre-hour and the peak-hour annotations match.
    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .current
        f.dateFormat = "HH"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: chronotype.label.systemImage)
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Chronotype", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(chronotype.label.titleKey, bundle: .pulse)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(PulseDesign.coral)
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "Most active around %lld:00 · last %lld days",
                            bundle: .pulse,
                            comment: "F-40 ChronotypeCard — subtitle anchoring the label to the hour-of-day peak."
                        ),
                        Int64(chronotype.peakHour),
                        Int64(chronotype.windowDays)
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            ChronotypeSparkline(hourly: chronotype.hourlyActiveSeconds)
                .frame(height: 56)
        }
        .pulseFeaturedCard()
    }
}

/// 24-bar sparkline of activity-by-hour. Bars use coral with alpha
/// proportional to the hour's share of the window's total activity.
private struct ChronotypeSparkline: View {
    let hourly: [Int]

    /// Single pass over the 24 hourly values, producing both the
    /// peak value (height-normalisation denominator) and the peak's
    /// index (full-coral visual highlight). Lives in a non-ViewBuilder
    /// computed property because `body`'s `@ViewBuilder` context can't
    /// host `for` loops — pre-A36 the body did two separate
    /// O(24) scans (`hourly.max()` *and* `hourly.enumerated().max(by:)`)
    /// purely because each was an expression rather than control
    /// flow. Folded here, called once at the top of `body`.
    private var peakStats: (peak: Int, peakIndex: Int?) {
        var peakValue: Int = 0
        var peakOffset: Int = -1
        for (idx, value) in hourly.enumerated() {
            if value > peakValue {
                peakValue = value
                peakOffset = idx
            }
        }
        return (max(1, peakValue), peakValue > 0 ? peakOffset : nil)
    }

    var body: some View {
        let stats = peakStats
        let peak = stats.peak
        let peakIndex = stats.peakIndex
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    let intensity = Double(hourly[hour]) / Double(peak)
                    let isPeak = (hour == peakIndex && hourly[hour] > 0)
                    VStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(
                                isPeak
                                    ? PulseDesign.coral
                                    : PulseDesign.coral.opacity(0.30 + intensity * 0.55)
                            )
                            .frame(height: max(2, intensity * (geo.size.height - 12)))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                        // Pre-A28 the tick labels were `size: 9` — readable
                        // on a 27" iMac, borderline on a 13" laptop. Bumped
                        // to caption2 + medium so the 0/6/12/18 anchors are
                        // scannable at the dashboard's normal viewing
                        // distance, matching the hour-axis treatment in
                        // the WeekHourlyHeatmap (round 2).
                        if hour % 6 == 0 {
                            Text("\(hour)")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(" ")
                                .font(.caption2)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

extension ChronotypeLabel {
    var titleKey: LocalizedStringKey {
        switch self {
        case .lateNight: return "Late-night worker"
        case .earlyBird: return "Early bird"
        case .morning:   return "Morning person"
        case .afternoon: return "Afternoon worker"
        case .evening:   return "Evening / night owl"
        }
    }

    /// SF Symbol that rides the card title alongside the verbal
    /// label. Picked so each chronotype has a distinct shape.
    var systemImage: String {
        switch self {
        case .lateNight: return "moon.stars.fill"
        case .earlyBird: return "sunrise.fill"
        case .morning:   return "sun.max.fill"
        case .afternoon: return "sun.haze.fill"
        case .evening:   return "moon.fill"
        }
    }
}

// MARK: - F-42 — Activity weight curve

/// F-42 — daily active-hours curve over 30 days. The "digital weight"
/// metaphor: the user's daily attention has a measurable total like
/// body weight, and seeing the trend tells a story no single-day card
/// can. Reads `DashboardModel.activityWeight` (always 30 elements; the
/// pre-section guard hides this whole card if every value is zero).
struct ActivityWeightCard: View {

    let points: [ActivityWeightPoint]

    private var avgHours: Double {
        let nonzero = points.filter { $0.activeHours > 0 }
        guard !nonzero.isEmpty else { return 0 }
        return nonzero.reduce(0) { $0 + $1.activeHours } / Double(nonzero.count)
    }

    private var peak: ActivityWeightPoint? {
        points.max(by: { $0.activeHours < $1.activeHours })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Daily active hours", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            subtitle
            Chart(points) { point in
                AreaMark(
                    x: .value("Day", point.day, unit: .day),
                    y: .value("Hours", point.activeHours)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            PulseDesign.coral.opacity(0.22),
                            PulseDesign.coral.opacity(0.02)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                LineMark(
                    x: .value("Day", point.day, unit: .day),
                    y: .value("Hours", point.activeHours)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(PulseDesign.coral)
            }
            .chartYAxis {
                AxisMarks(position: .leading) { mark in
                    AxisValueLabel()
                    AxisGridLine().foregroundStyle(PulseDesign.warmGray(0.10))
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                }
            }
            .frame(height: 140)
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private var subtitle: some View {
        if let peak, avgHours > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "Avg %1$.1f h/day · peak %2$.1f h on %3$@",
                            bundle: .pulse,
                            comment: "F-42 ActivityWeightCard — subtitle. %1$.1f is the average daily active hours, %2$.1f is the peak day's hours, %3$@ is a localized short date for the peak day."
                        ),
                        avgHours,
                        peak.activeHours,
                        Self.peakDateFormatter.string(from: peak.day)
                    )
                )
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
                if let delta = weekOverWeekDelta() {
                    DeltaChip(deltaFraction: delta)
                }
            }
        }
    }

    /// Computes the user's last-7-days average vs the 7 days before
    /// that, returning a fractional change suitable for `DeltaChip`.
    /// Returns `nil` when the trailing windows are too sparse for a
    /// meaningful comparison (under 14 points, or zero baseline) so a
    /// week-one user doesn't see a misleading 100% chip on Day 8.
    private func weekOverWeekDelta() -> Double? {
        guard points.count >= 14 else { return nil }
        let recent = points.suffix(7)
        let prior = points.dropLast(7).suffix(7)
        guard prior.count == 7 else { return nil }
        let recentSum = recent.reduce(0.0) { $0 + $1.activeHours }
        let priorSum = prior.reduce(0.0) { $0 + $1.activeHours }
        guard priorSum > 0 else { return nil }
        return (recentSum - priorSum) / priorSum
    }

    private static let peakDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .current
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()
}

/// F-27 — how many times the MacBook lid has been opened today,
/// with a seven-day sparkline for context. Desktop users get no
/// `lid_*` system events; when the 7-day history is empty the card
/// hides itself (no "0 opens" filler on a Mac Studio).
///
/// Semantically one lid-open = one "returned to the Mac" moment —
/// a concrete session count, not a noisy toggle tally.
struct LidCard: View {

    let todayOpens: Int
    let trend: [Int]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: "MacBook lid" alone left users
            // wondering why this number was on the dashboard at
            // all. The subtitle now grounds the metric — each lid
            // open is a session boundary on a notebook, so the
            // count answers "how many times did I sit back down at
            // my Mac today?".
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .foregroundStyle(PulseDesign.sage)
                        .opacity(todayOpens > 0 ? 0.85 : 0.45)
                    Text("MacBook lid", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Each lid open marks a return to your Mac.", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(todayOpens)")
                        .font(PulseDesign.heroSecondaryFont)
                        .monospacedDigit()
                        .foregroundStyle(todayOpens > 0 ? PulseDesign.sage : .secondary)
                    Text("opens today", bundle: .pulse)
                        .font(PulseDesign.labelFont)
                        .tracking(0.3)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if trend.count >= 2 {
                    VStack(alignment: .trailing, spacing: 6) {
                        let pastAvg = Self.pastAverage(trend)
                        Text(
                            String.localizedStringWithFormat(
                                NSLocalizedString(
                                    "Avg past 7 days: %@",
                                    bundle: .pulse,
                                    comment: "F-27 LidCard — 7-day average lid-open count, already formatted."
                                ),
                                pastAvg
                            )
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        let series = trend.map(Double.init)
                        ZStack(alignment: .bottom) {
                            Sparkline(points: series, closed: true)
                                .fill(PulseDesign.sage.opacity(0.10))
                            Sparkline(points: series, closed: false)
                                .stroke(PulseDesign.sage, style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))
                        }
                        .frame(width: 80, height: 22)
                    }
                }
            }
        }
        .pulseFeaturedCard()
    }

    /// Average over the **prior** days in the trend (excludes today,
    /// which is the last slot). Formatted with one decimal when the
    /// result has a fractional part, integer otherwise — matches the
    /// SummaryCard conventions without reaching for `NumberFormatter`
    /// overhead on a tiny two-digit value.
    static func pastAverage(_ trend: [Int]) -> String {
        let past = trend.dropLast()
        guard !past.isEmpty else { return "0" }
        let avg = Double(past.reduce(0, +)) / Double(past.count)
        if avg.rounded() == avg {
            return String(Int(avg))
        }
        return String(format: "%.1f", avg)
    }
}

/// F-11 — 52-week continuity grid. One square per day, Sun-to-Sat
/// columns (locale-aware via `Calendar.firstWeekday`), colored by the
/// day's active-hour count. Headline = current streak; a secondary
/// "Longest: N" pairs the "don't break the chain" framing with proof
/// that the user has achieved long runs before.
struct ContinuityCard: View {

    let streak: ContinuityStreak?

    private static let cellSize: CGFloat = 10
    private static let cellSpacing: CGFloat = 3
    private static let cellCornerRadius: CGFloat = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: "Continuity" alone is abstract —
            // a new user has to read the whole card to learn that the
            // streak counts days with at least 4 active hours. The
            // subtitle now spells the qualification rule out so
            // the streak number above is unambiguous.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "square.grid.3x3.topleft.filled")
                        .foregroundStyle(PulseDesign.sage)
                        .opacity(hasAnyActivity ? 0.85 : 0.35)
                    Text("Continuity", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Days in a row with 4+ active hours", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let streak, hasAnyActivity {
                filled(streak)
            } else {
                empty
            }
        }
        .pulseFeaturedCard()
    }

    private var hasAnyActivity: Bool {
        (streak?.days.contains { $0.activeHours > 0 }) ?? false
    }

    @ViewBuilder
    private func filled(_ streak: ContinuityStreak) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(streak.currentStreak)")
                            .font(PulseDesign.heroSecondaryFont)
                            .monospacedDigit()
                            .foregroundStyle(streak.currentStreak > 0 ? PulseDesign.sage : .secondary)
                        // Milestone flame: subtle once the streak
                        // crosses a full week, gains weight + colour
                        // shift at fortnight + month thresholds. The
                        // flame replaces nothing — the number stays
                        // exactly where it was — so users with short
                        // streaks see no visual change.
                        if let tier = Self.milestoneTier(for: streak.currentStreak) {
                            Image(systemName: "flame.fill")
                                .font(.system(size: tier.glyphSize, weight: .medium))
                                .foregroundStyle(tier.glyphColor)
                                .help(Text(tier.helpKey, bundle: .pulse))
                        }
                    }
                    Text("current streak", bundle: .pulse)
                        .font(PulseDesign.labelFont)
                        .tracking(0.3)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "Longest: %lld",
                                bundle: .pulse,
                                comment: "Continuity card — longest streak in the window. %lld is days."
                            ),
                            Int64(streak.longestStreak)
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "%lld of %lld days qualified",
                                bundle: .pulse,
                                comment: "Continuity card — qualifying days in the window. First %lld is qualifying, second is total."
                            ),
                            Int64(streak.qualifyingDays),
                            Int64(streak.windowDays)
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                }
            }
            grid(streak)
            if streak.currentStreak == 0, let today = streak.days.last, today.activeHours > 0 {
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "Today: %lld active hours so far — a few more to qualify.",
                            bundle: .pulse,
                            comment: "Continuity card — footer shown when today has activity but has not yet crossed the threshold."
                        ),
                        Int64(today.activeHours)
                    )
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var empty: some View {
        Text("Every day you use your Mac for more than four hours lights up a square. Keep coming back — this card fills in over time.", bundle: .pulse)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }

    @ViewBuilder
    private func grid(_ streak: ContinuityStreak) -> some View {
        let columns = Self.layout(days: streak.days, calendar: .current)
        // Tight column spacing; fixed cell size. The whole grid
        // naturally becomes ~53 columns × (cellSize + cellSpacing) wide.
        HStack(alignment: .top, spacing: Self.cellSpacing) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                VStack(spacing: Self.cellSpacing) {
                    ForEach(0..<7, id: \.self) { row in
                        RoundedRectangle(cornerRadius: Self.cellCornerRadius)
                            .fill(Self.color(for: column[row], threshold: 4))
                            .frame(width: Self.cellSize, height: Self.cellSize)
                    }
                }
            }
        }
    }

    // MARK: - Layout + coloring

    /// Assigns every `ContinuityDay` to a `(column, row)` slot so the
    /// rightmost column holds the current week, columns run left →
    /// right from oldest to newest, and rows are weekdays starting at
    /// `Calendar.firstWeekday`. Missing slots end up as `nil`.
    static func layout(days: [ContinuityDay], calendar: Calendar) -> [[ContinuityDay?]] {
        guard let newest = days.last else { return [] }
        let firstWeekday = calendar.firstWeekday
        func weekdayRow(_ date: Date) -> Int {
            let raw = calendar.component(.weekday, from: date) // 1..7
            return (raw - firstWeekday + 7) % 7
        }
        let newestRow = weekdayRow(newest.day)
        let newestDayStart = calendar.startOfDay(for: newest.day)

        var cellsByColFromRight: [Int: [Int: ContinuityDay]] = [:]
        var maxColFromRight = 0
        for day in days {
            let row = weekdayRow(day.day)
            let dayStart = calendar.startOfDay(for: day.day)
            let daysFromNewest = calendar.dateComponents([.day], from: dayStart, to: newestDayStart).day ?? 0
            // Days between the two week-start anchors; see design note
            // in the card documentation.
            let daysBetweenWeekStarts = daysFromNewest + row - newestRow
            let colFromRight = max(0, daysBetweenWeekStarts / 7)
            maxColFromRight = max(maxColFromRight, colFromRight)
            cellsByColFromRight[colFromRight, default: [:]][row] = day
        }
        let totalCols = maxColFromRight + 1
        var grid: [[ContinuityDay?]] = Array(repeating: Array(repeating: nil, count: 7), count: totalCols)
        for (colFromRight, rows) in cellsByColFromRight {
            let col = totalCols - 1 - colFromRight
            for (row, day) in rows {
                grid[col][row] = day
            }
        }
        return grid
    }

    /// 5-step gradient keyed to active-hour count, anchored to
    /// `PulseDesign.sage`. 0 hours renders as a faint surface tint so
    /// the grid's weekday structure stays visible on a blank slate.
    static func color(for day: ContinuityDay?, threshold: Int) -> Color {
        guard let day else { return Color.secondary.opacity(0.08) }
        let hours = day.activeHours
        if hours == 0 {
            return Color.secondary.opacity(0.08)
        } else if hours < threshold {
            // Some activity, didn't clear the bar.
            return PulseDesign.sage.opacity(0.25)
        } else if hours < threshold * 2 {
            return PulseDesign.sage.opacity(0.5)
        } else if hours < threshold * 3 {
            return PulseDesign.sage.opacity(0.75)
        } else {
            return PulseDesign.sage
        }
    }

    /// Three-tier streak milestone — week / fortnight / month — that
    /// drives the small flame the card now renders next to the streak
    /// number. Returns `nil` for streaks under a week so users with
    /// short runs see no visual change. Glyph size and colour escalate
    /// at each tier so a 30-day streak feels measurably more
    /// celebrated than a 7-day one.
    static func milestoneTier(for streak: Int) -> StreakTier? {
        switch streak {
        case ..<7:    return nil
        case 7..<14:  return .weekly
        case 14..<30: return .fortnight
        default:      return .monthly
        }
    }

    /// Visual specification per milestone tier. Held alongside the
    /// `milestoneTier` switch so a future 100-day tier or similar
    /// drops in by adding one case + one entry here.
    enum StreakTier {
        case weekly, fortnight, monthly

        var glyphSize: CGFloat {
            switch self {
            case .weekly:    return 16
            case .fortnight: return 18
            case .monthly:   return 22
            }
        }

        var glyphColor: Color {
            switch self {
            case .weekly:    return PulseDesign.sage
            case .fortnight: return PulseDesign.coral.opacity(0.85)
            case .monthly:   return PulseDesign.coral
            }
        }

        var helpKey: LocalizedStringKey {
            switch self {
            case .weekly:    return "A full week-long streak — keep going."
            case .fortnight: return "Two weeks in a row — that's the new normal now."
            case .monthly:   return "A whole month of qualifying days. Rare and earned."
            }
        }
    }
}

/// Bundle passed to `MouseTrajectoryCard` — the raw histogram plus the
/// latest display snapshot so the rendered tile honors the display's
/// physical aspect ratio. `snapshot` may be `nil` on a first launch
/// where no `display_snapshots` row has been written yet; the card
/// falls back to a square tile in that case.
struct MouseTrajectoryTileData: Sendable, Equatable {
    let histogram: MouseDisplayHistogram
    let snapshot: DisplayInfo?
}

/// F-04 — mouse-trail density heatmap per display. One tile per
/// display with any activity in `DashboardModel.trajectoryDays`. Each
/// tile renders its `MouseDensityRenderer` output on a background
/// `.task(id:)` so the main actor keeps moving while the CGImage is
/// produced. The card is omitted entirely when no display has cells
/// (see the `trajectoryTiles.isEmpty` guard in `DashboardView`).
/// F-04 dwell vs F-16 click vs F-15 dead-zones toggle on
/// `MouseTrajectoryCard`. Stored on `DashboardModel.trajectoryMode`;
/// flipping it is instant (the dwell + click histograms are kept warm
/// in the model so no refresh round-trip; dead zones derive from the
/// dwell histogram in the renderer).
enum MouseTrajectoryMode: String, Hashable, CaseIterable, Identifiable {
    case dwell, click, deadZones

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .dwell:     return "Dwell"
        case .click:     return "Clicks"
        case .deadZones: return "Untouched"
        }
    }
}

struct MouseTrajectoryCard: View {

    let dwellTiles: [MouseTrajectoryTileData]
    let clickTiles: [MouseTrajectoryTileData]
    /// Currently-selected window size, in days. Bound to
    /// `DashboardModel.trajectoryDays` so changing the picker
    /// triggers a refresh that re-queries `mouseDensity` over the
    /// new range.
    @Binding var days: Int
    /// Dwell vs click mode. Bound to `DashboardModel.trajectoryMode`
    /// so the toggle drives both this card and any future surface
    /// that wants to listen.
    @Binding var mode: MouseTrajectoryMode

    /// Window options exposed by the picker. 1 / 3 / 7 / 30 covers
    /// "today's parking", "the last few days", "this week" (the
    /// pre-A66 default), and "last month" — the four density
    /// stories most users want to see for a cursor heatmap.
    private static let dayOptions = [1, 3, 7, 30]

    /// Tiles for the currently-selected mode. Dead-zones is derived
    /// from the dwell histogram (cells the cursor never touched), so
    /// it shares the dwell tile set; only the renderer's per-cell
    /// colour math flips.
    private var tiles: [MouseTrajectoryTileData] {
        switch mode {
        case .dwell, .deadZones: return dwellTiles
        case .click:             return clickTiles
        }
    }

    private var totalMoves: Int64 {
        tiles.reduce(into: Int64(0)) { $0 += $1.histogram.totalCount }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // A66: subtle breath on the title glyph
                // ("能不能动态来做分析") — at `.menuBar`
                // amplitude (+4 % every 2.4 s) the icon
                // gently pulses, picking up the app's
                // heartbeat motif without scaling the
                // heatmap itself (which would shift layout
                // every tick).
                Image(systemName: "scribble.variable")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                    .pulseHeartbeat(active: true, amplitude: .menuBar)
                Text("Mouse heatmap", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
                Spacer()
                modePicker
                daysPicker
            }
            subtitle
            VStack(spacing: 16) {
                // Pass an ordinal position so the tile labels stay
                // unique when `display_snapshots` has multiple rows
                // claiming `is_primary = 1` (observed in real-Mac
                // dogfooding after a display reconfig). Single-tile
                // state keeps the "Primary display" wording; any
                // multi-tile layout falls back to "Display 1", ….
                ForEach(Array(tiles.enumerated()), id: \.element.histogram.displayId) { index, tile in
                    MouseTrajectoryTile(
                        tile: tile,
                        ordinal: index + 1,
                        isOnlyTile: tiles.count == 1,
                        mode: mode
                    )
                }
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private var subtitle: some View {
        if mode == .deadZones {
            // Dead-zones derives from the dwell histogram, but the
            // "interesting" stat is what % of the screen the cursor
            // never visited — totalMoves doesn't speak to that.
            // Fall back to a static description anchored to the
            // current window.
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Untouched regions · last %lld days",
                        bundle: .pulse,
                        comment: "F-15 MouseTrajectoryCard — dead-zones subtitle."
                    ),
                    Int64(days)
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
        } else if totalMoves > 0 {
            let formatted = totalMoves.formatted(.number)
            let template: String = {
                switch mode {
                case .dwell:
                    return NSLocalizedString(
                        "%1$@ moves · last %2$lld days",
                        bundle: .pulse,
                        comment: "F-04 MouseTrajectoryCard — dwell-mode subtitle."
                    )
                case .click:
                    return NSLocalizedString(
                        "%1$@ clicks · last %2$lld days",
                        bundle: .pulse,
                        comment: "F-16 MouseTrajectoryCard — click-mode subtitle."
                    )
                case .deadZones:
                    return ""  // unreachable — handled above.
                }
            }()
            Text(
                String.localizedStringWithFormat(
                    template,
                    formatted,
                    Int64(days)
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
        } else {
            Text(
                mode == .dwell
                    ? "No mouse movement recorded yet."
                    : "No mouse clicks recorded yet.",
                bundle: .pulse
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    /// Right-aligned `Menu` picker on the title row. Listed with a
    /// checkmark next to the active option so the user sees the
    /// current state at a glance.
    /// Segmented dwell/click switch. Compact `.segmented` style sits
    /// alongside the days picker on the title row; the two together
    /// answer "what am I looking at?" + "over how long?".
    private var modePicker: some View {
        Picker("", selection: $mode) {
            ForEach(MouseTrajectoryMode.allCases) { value in
                Text(value.titleKey, bundle: .pulse).tag(value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var daysPicker: some View {
        Menu {
            ForEach(Self.dayOptions, id: \.self) { value in
                Button {
                    days = value
                } label: {
                    HStack {
                        Text(Self.daysLabel(value))
                        if value == days {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(Self.daysLabel(days))
                    .font(PulseDesign.labelFont)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private static func daysLabel(_ days: Int) -> String {
        String.localizedStringWithFormat(
            NSLocalizedString(
                "Last %lld days",
                bundle: .pulse,
                comment: "F-04 MouseTrajectoryCard — picker option label."
            ),
            Int64(days)
        )
    }
}

/// One tile inside `MouseTrajectoryCard`. Renders the display's
/// hot-spot view, with a "limited movement" placeholder for tiles
/// below the sparse threshold. Aspect ratio comes from the latest
/// `display_snapshots` row for this display; tiles fall back to a
/// square when no snapshot is available yet.
private struct MouseTrajectoryTile: View {

    let tile: MouseTrajectoryTileData
    /// 1-based position in the parent's tile list; used to label
    /// "Display 1 / 2 / …" when more than one tile is visible.
    let ordinal: Int
    /// `true` when this is the only tile rendered — the parent
    /// flips to this when the user has a single display, which lets
    /// the card keep its concise "Primary display" label instead
    /// of the noisier "Display 1".
    let isOnlyTile: Bool
    /// Currently-selected card mode. The tile passes it through to
    /// `MouseTrailMosaic.render` which switches its per-cell colour
    /// math accordingly (dwell / click / dead-zones).
    let mode: MouseTrajectoryMode

    /// Aggregation grid for the mosaic. 16 × 10 ≈ 16:10 display
    /// aspect; on wider monitors the cells stretch horizontally,
    /// which preserves the "screen pixels" reading without
    /// fragmenting into noise.
    ///
    /// Bumps:
    ///   - A54: 16 × 10 → 32 × 20 ("还是太粗 能细节一点吗")
    ///   - A56: 32 × 20 → 64 × 40 ("可以再密一些")
    ///   - A57: 64 × 40 → 40 × 25 ("有点太密 生理不适了")
    ///   - A58: 40 × 25 → 32 × 20 ("45还是有点多")
    ///   - A64: 32 × 20 → 24 × 15 ("再粗一点吧") + tile height
    ///     bump — 32 × 20 was reading as visual noise once the
    ///     A63 dark-on-light ramp pushed every active cell to a
    ///     visible saturation. Each cell is now ~ 14pt at the
    ///     standard tile width, large enough to register
    ///     individually.
    private static let mosaicCellsX = 24
    private static let mosaicCellsY = 15

    private var aspectRatio: CGFloat {
        if let snapshot = tile.snapshot, snapshot.heightPoints > 0 {
            return CGFloat(snapshot.widthPoints) / CGFloat(snapshot.heightPoints)
        }
        return 1.0
    }

    private var displayLabel: String {
        if isOnlyTile {
            return NSLocalizedString(
                "Primary display",
                bundle: .pulse,
                comment: "F-04 MouseTrajectoryCard — tile label for the sole display."
            )
        }
        return String.localizedStringWithFormat(
            NSLocalizedString(
                "Display %lld",
                bundle: .pulse,
                comment: "F-04 MouseTrajectoryCard — tile label for the n-th display."
            ),
            Int64(ordinal)
        )
    }

    /// `true` when the histogram has so few hits that the mosaic
    /// reads as broken; below this we show the "limited movement"
    /// placeholder instead.
    private static let sparseThreshold: Int64 = 200

    private var isSparse: Bool {
        tile.histogram.totalCount < Self.sparseThreshold
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(displayLabel)
                    .font(PulseDesign.labelFont)
                    .tracking(0.3)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(tile.histogram.totalCount.formatted(.number))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(PulseDesign.displaySurface)
                if isSparse {
                    sparsePlaceholder
                } else {
                    MouseTrailMosaic(
                        histogram: tile.histogram,
                        cellsX: Self.mosaicCellsX,
                        cellsY: Self.mosaicCellsY,
                        mode: mode
                    )
                    .padding(6)
                }
                // A61: dropped the explicit coral border. With the
                // bilinear-smoothed single-hue heatmap the
                // strokeBorder was reading as visual noise around
                // an already busy figure ("界面还是很脏"). The
                // dark plate alone is enough to anchor the tile.
            }
            .aspectRatio(aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: Self.maxTileHeight)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Centred caption shown inside the tile when
    /// `tile.histogram.totalCount < sparseThreshold`. Better signal
    /// than a near-invisible mosaic on a display the user only
    /// briefly visited.
    private var sparsePlaceholder: some View {
        // Sits on top of the `displaySurface` plate which is
        // light cream in light mode and near-black in dark
        // mode — `.secondary` adapts correctly to both, no
        // need for the hard-coded `Color.white` we used pre-A63
        // when the plate was always dark.
        VStack(spacing: 4) {
            Image(systemName: "scribble")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("Limited movement on this display yet.", bundle: .pulse)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        }
    }

    /// Tile height cap. A64 bumped from 220 → 280 alongside the
    /// 32 × 20 → 24 × 15 grid coarsening ("范围再大一点") — at
    /// the same coarse cell count the bigger frame gives each
    /// cell roughly 18pt on a 16:10 display, large enough that
    /// the per-cell colour reads cleanly without the figure
    /// fragmenting into noise. Two stacked tiles still fit
    /// inside the Input section without forcing the whole
    /// card into a sub-scroll.
    private static let maxTileHeight: CGFloat = 280
}

/// F-04 — chunky-mosaic redesign of the mouse-trail tile.
///
/// Earlier versions rendered the 128 × 128 cell histogram as a
/// 512×512 `CGImage` heatmap, then a SwiftUI `Canvas` driving 640
/// per-cell `fill` calls. Both produced scroll lag for different
/// reasons:
///
/// 1. The 512² `CGImage` was resampled with `.interpolation(.high)`
///    on every scroll-layout pass.
/// 2. The `Canvas` closure re-ran whenever `body` re-ran — and the
///    Dashboard's 5-second poll plus any sibling `@State` change
///    re-ran `body`. `.drawingGroup()` flattens the result but does
///    not memoise the closure.
///
/// Fix (A55): collapse the histogram into a tiny `cellsX × cellsY`
/// pixel buffer (32 × 20 = 640 bytes RGBA) on a background `.task`
/// keyed by the histogram, store the resulting `CGImage` in
/// `@State`, and display it via `Image(decorative:).resizable()
/// .interpolation(.medium)`. SwiftUI/CoreGraphics resamples the
/// tiny image up to whatever the tile measures during scroll —
/// effectively free, no redraw work in the view body.
/// Composite identity for `MouseTrailMosaic`'s `.task(id:)`. Re-renders
/// whenever EITHER the histogram or the active mode changes — flipping
/// the dwell/click/dead-zones toggle re-runs the render with the same
/// data but different per-cell colour math.
struct TrajectoryRenderKey: Hashable {
    let histogram: MouseDisplayHistogram
    let mode: MouseTrajectoryMode
}

struct MouseTrailMosaic: View {

    let histogram: MouseDisplayHistogram
    let cellsX: Int
    let cellsY: Int
    /// Render mode. `.dwell` and `.click` both produce the standard
    /// sage → coral heatmap (sourced from whichever histogram the
    /// parent supplies). `.deadZones` inverts: cells with NO activity
    /// in `histogram` get tinted, cells with activity stay
    /// transparent — "where you've never been on this screen".
    let mode: MouseTrajectoryMode

    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .interpolation(.none)
            } else {
                // No image yet (first render or empty cells) —
                // the plate from the parent shows through.
                Color.clear
            }
        }
        // Re-render whenever EITHER the histogram or the mode
        // changes. Mode-only changes are the toggle flip
        // (instant, just re-renders with different colour math
        // against the same matrix).
        .task(id: TrajectoryRenderKey(histogram: histogram, mode: mode)) {
            let rendered = Self.render(
                histogram: histogram,
                cellsX: cellsX,
                cellsY: cellsY,
                mode: mode
            )
            await MainActor.run { self.image = rendered }
        }
    }

    /// Build a `cellsX × cellsY` premultiplied-RGBA `CGImage` whose
    /// pixels encode the same `sage → coral` ramp the keyboard
    /// heatmap uses (`KeyboardHeatmapKey`), keyed by the
    /// log-normalised hit count. One pixel per mosaic cell — the
    /// upscale to tile size happens in the GPU during display.
    ///
    /// Ramp history (kept for context — every change shipped in
    /// response to dogfood):
    ///   - A55: single coral, alpha-curved
    ///   - A57: sage → amber → coral
    ///   - A60: + near-white halo at peak
    ///   - A61: back to single coral, transparent floor
    ///   - A62: warm sunset `amber → coral → halo`
    ///   - A63: `coral → dark-wine` against light cream plate
    ///   - A65: matched to `KeyboardHeatmapKey`'s `sage → coral`
    ///     formula (current) so the two heatmaps read as the same
    ///     visualisation language across the Input section.
    nonisolated static func render(
        histogram: MouseDisplayHistogram,
        cellsX: Int,
        cellsY: Int,
        mode: MouseTrajectoryMode = .dwell
    ) -> CGImage? {
        guard cellsX > 0, cellsY > 0 else { return nil }

        // Aggregate the 128 × 128 source cells into the mosaic
        // grid. O(non-zero cells) — typically a few hundred even
        // for a busy 7-day window.
        var matrix = [Int64](repeating: 0, count: cellsX * cellsY)
        let src = max(1, histogram.gridSize)
        var peak: Int64 = 0
        for cell in histogram.cells where cell.count > 0 {
            let mx = min(cellsX - 1, cell.binX * cellsX / src)
            let my = min(cellsY - 1, cell.binY * cellsY / src)
            let idx = my * cellsX + mx
            matrix[idx] &+= cell.count
            if matrix[idx] > peak { peak = matrix[idx] }
        }

        let pixelCount = cellsX * cellsY
        var pixels = [UInt8](repeating: 0, count: pixelCount * 4)

        // F-15 dead-zones: invert the matrix. Cells with NO activity
        // get tinted (the user has never been here on this screen);
        // cells with activity stay transparent so the plate shows
        // through. Sage tint at α 0.55 — clearly distinct from the
        // dwell/click sage→coral palette so a quick glance can tell
        // "I'm in dead-zones mode" without reading the toggle.
        if mode == .deadZones {
            for i in 0..<pixelCount where matrix[i] == 0 {
                let off = i * 4
                let alpha = 0.55
                let r = 0.55, g = 0.70, b = 0.55  // sage 0x86C3A0-ish
                pixels[off]     = UInt8((r * alpha * 255).rounded())
                pixels[off + 1] = UInt8((g * alpha * 255).rounded())
                pixels[off + 2] = UInt8((b * alpha * 255).rounded())
                pixels[off + 3] = UInt8((alpha * 255).rounded())
            }
            // Build the CGImage even when every cell is dead — that
            // IS the story to tell ("nothing on this screen yet").
            return Self.makeImage(pixels: pixels, cellsX: cellsX, cellsY: cellsY)
        }

        guard peak > 0 else { return nil }
        let peakLog = log1p(Double(peak))

        // A65: identical colour formula to `KeyboardHeatmapKey`
        // ("热力图的配色能不能跟键盘统一") so the keyboard heatmap
        // and mouse heatmap read as the same visualisation
        // language. The keyboard cell uses:
        //
        //   r = (1 - i) * 0.55 + i * 0.95
        //   g = (1 - i) * 0.70 + i * 0.45
        //   b = (1 - i) * 0.55 + i * 0.35
        //   α = 0.25 + i * 0.65
        //
        // i.e. lerp from a sage-olive low to a warm-coral high
        // with alpha 0.25 → 0.90. We keep the mouse-specific
        // `log1p` + gamma-1.6 normalisation because mouse data
        // is heavily skewed (one or two hot regions dominate
        // the long tail), but feed the resulting `intensity`
        // into the same RGB lerp.
        for i in 0..<pixelCount {
            let count = matrix[i]
            guard count > 0 else { continue }
            let raw = log1p(Double(count)) / peakLog
            let gammaed = pow(max(0.0, min(1.0, raw)), 1.6)
            // A66: cubic smoothstep on top of the gamma-curved
            // intensity ("渐变能不能再优雅一些"). `t² · (3 − 2t)`
            // has zero derivative at both 0 and 1 — colour
            // changes accelerate toward the middle of the
            // intensity range and ease in/out at the edges,
            // which softens the visible cell-to-cell colour
            // jumps without changing the ramp endpoints.
            let intensity = gammaed * gammaed * (3 - 2 * gammaed)

            let r  = (1.0 - intensity) * 0.55 + intensity * 0.95
            let g  = (1.0 - intensity) * 0.70 + intensity * 0.45
            let bC = (1.0 - intensity) * 0.55 + intensity * 0.35
            let alpha = 0.25 + intensity * 0.65

            let off = i * 4
            pixels[off]     = UInt8((r  * alpha * 255).rounded())
            pixels[off + 1] = UInt8((g  * alpha * 255).rounded())
            pixels[off + 2] = UInt8((bC * alpha * 255).rounded())
            pixels[off + 3] = UInt8((alpha * 255).rounded())
        }

        return Self.makeImage(pixels: pixels, cellsX: cellsX, cellsY: cellsY)
    }

    /// Builds a premultiplied-RGBA `CGImage` from the supplied pixel
    /// buffer. Factored out so dwell/click and dead-zones modes share
    /// the same final step.
    nonisolated private static func makeImage(
        pixels: [UInt8],
        cellsX: Int,
        cellsY: Int
    ) -> CGImage? {
        let bytesPerRow = cellsX * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: cellsX,
            height: cellsY,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// F-08 — the "键盘热力图". Renders a US-QWERTY grid with per-key
/// counts as a `sage → coral` intensity ramp. Empty / opt-out
/// states:
///
/// - **Not opted in (`pulse.collection.captureKeycodes == false`)**:
///   shows a short explanation + toggle CTA. Flipping the toggle
///   writes the preference; the live event tap checks the same key
///   on every keyDown and starts folding keycodes into the buffer.
///   Per Q-06 / docs/05-privacy.md §4.1, capture is explicitly opt-in.
// MARK: - F-19 — Keyboard rhythm sparkline

// MARK: - F-20 — Dual-hand keystroke balance

/// F-20 — split bar showing what fraction of your keystrokes were hit
/// by which hand over the last 7 days. Reads
/// `DashboardModel.handBalance`; the model nil-outs below the
/// classified-total threshold so a low-data-day fluke doesn't read as
/// "you favour right hand 100%".
struct HandBalanceCard: View {

    let balance: HandBalance

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Hand balance · last 7 days", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Left %1$.0f%% · Right %2$.0f%% · %3$lld classified keystrokes",
                        bundle: .pulse,
                        comment: "F-20 HandBalanceCard — subtitle. %1$.0f and %2$.0f are percentages summing to 100; %3$lld is the count of classified keystrokes."
                    ),
                    balance.leftFraction * 100,
                    balance.rightFraction * 100,
                    balance.classifiedTotal
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
            HandBalanceBar(balance: balance)
                .frame(height: 18)
            // Layout disclaimer. The classification is a static
            // map from key codes to "left half" / "right half"
            // anchored on the US-QWERTY layout — Dvorak / Colemak
            // / international layouts will produce technically
            // accurate counts that don't match the user's
            // physical hands. Pre-A31 the card said nothing about
            // this; users who noticed the asymmetry on a
            // non-QWERTY keyboard had no way to tell whether it
            // was a real signal or a layout artifact. The
            // footnote sets expectations without forcing a
            // disabled state on layouts we can't verify.
            Text("Based on US-QWERTY key positions — bars may not reflect physical hands on Dvorak or Colemak.", bundle: .pulse)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .pulseFeaturedCard()
    }
}

/// Horizontal split bar — sage left / coral right. Width proportional
/// to the classified fraction of each hand. A thin centerline stays
/// visible at the 50% mark to make the deviation read.
private struct HandBalanceBar: View {
    let balance: HandBalance

    private static let sageLeft = Color(
        red: 0.55, green: 0.70, blue: 0.55  // sage 0x86C3A0-ish
    )

    var body: some View {
        GeometryReader { geo in
            let leftWidth = CGFloat(balance.leftFraction) * geo.size.width
            let rightWidth = CGFloat(balance.rightFraction) * geo.size.width
            ZStack(alignment: .leading) {
                // Left hand fill (sage).
                Rectangle()
                    .fill(Self.sageLeft.opacity(0.85))
                    .frame(width: leftWidth)
                // Right hand fill (coral), positioned after left.
                Rectangle()
                    .fill(PulseDesign.coral.opacity(0.85))
                    .frame(width: rightWidth)
                    .offset(x: leftWidth)
                // Centerline at 50% — gives the eye a deviation
                // anchor without needing a separate gridline.
                Rectangle()
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 1)
                    .offset(x: geo.size.width / 2 - 0.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
}

/// F-19 — last-60-minute typing-cadence sparkline. The roadmap's
/// inter-keystroke-interval distribution can't survive past
/// `rollRawToSecond` (raw events are purged), so we surface the
/// closest preserved signal: per-minute KPM over the rolling hour.
/// Reads `DashboardModel.keyboardRhythm`; the inputSection guard
/// hides the card whole when the window has zero presses.
struct KeyboardRhythmCard: View {

    let rhythm: KeyboardRhythm

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "metronome")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Typing tempo · last hour", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            // Pre-A30 the data subtitle was "Avg N KPM · peak M KPM",
            // which assumed unit literacy users may not have. The
            // reworded line embeds the unit ("keystrokes per minute")
            // and the windowing rule ("when typing"), so a quiet
            // 60-minute span doesn't read as "0 KPM = no typing"
            // when in fact `avgKPMActive` only averages non-empty
            // minutes.
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Avg %1$.0f · peak %2$lld keystrokes per minute, when typing",
                        bundle: .pulse,
                        comment: "F-19 KeyboardRhythmCard — subtitle. %1$.0f is average KPM across active minutes; %2$lld is peak KPM. 'when typing' explicitly states the active-minute windowing."
                    ),
                    rhythm.avgKPMActive,
                    Int64(rhythm.peakKPM)
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
            KeyboardRhythmSparkline(samples: rhythm.samples, peak: max(1, rhythm.peakKPM))
                .frame(height: 56)
        }
        .pulseFeaturedCard()
    }
}

/// 60-bar sparkline of presses-per-minute. Heights normalised to the
/// observed peak so even a quiet hour reads with structure (the bar
/// alpha gives the "volume" cue separately).
private struct KeyboardRhythmSparkline: View {
    let samples: [KeyboardRhythm.Sample]
    let peak: Int

    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 1) {
                ForEach(samples) { sample in
                    let intensity = Double(sample.pressCount) / Double(peak)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(PulseDesign.coral.opacity(0.30 + intensity * 0.55))
                        .frame(height: max(2, intensity * geo.size.height))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

// MARK: - APM curve

/// APM (actions per minute) line chart for the last hour. Combines
/// key presses and mouse clicks into a single "input intensity" curve
/// so the user can see how their engagement varied over the past 60 minutes.
/// Reads `DashboardModel.apmCurve`; the input-section guard hides this card
/// when the window has zero total actions.
struct ApmCard: View {

    let curve: ApmCurve

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "bolt.horizontal")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Actions per minute · last hour", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Avg %1$.0f · peak %2$lld actions per minute, when active",
                        bundle: .pulse,
                        comment: "APM card subtitle. %1$.0f is average APM across active minutes; %2$lld is peak APM. 'when active' states the active-minute windowing."
                    ),
                    curve.avgAPMActive,
                    Int64(curve.peakAPM)
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
            Chart(curve.samples) { sample in
                AreaMark(
                    x: .value("Minute", sample.minuteStart, unit: .minute),
                    y: .value("APM", sample.apm)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            PulseDesign.coral.opacity(0.20),
                            PulseDesign.coral.opacity(0.02)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                LineMark(
                    x: .value("Minute", sample.minuteStart, unit: .minute),
                    y: .value("APM", sample.apm)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(PulseDesign.coral)
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisValueLabel()
                    AxisGridLine().foregroundStyle(PulseDesign.warmGray(0.10))
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute, count: 15)) { _ in
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .frame(height: 120)
        }
        .pulseFeaturedCard()
    }
}

// MARK: - F-18 — Mouse-speed sparkline

/// F-18 — last-60-minute mouse-speed sparkline. Reads
/// `DashboardModel.mouseSpeedRhythm`; the input-section guard hides
/// the card whole when the window has zero move events.
struct MouseSpeedCard: View {

    let rhythm: MouseSpeedRhythm

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "speedometer")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Mouse speed · last hour", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            // Pre-A30 the subtitle was "Avg N mm/s · peak M mm/s",
            // which required unit literacy a typical user doesn't
            // have for mouse speed. The reworded line still uses
            // mm/s but spells out "millimetres per second, while
            // moving" so users who think in inches/sec or just
            // "fast or slow" can still parse the magnitude. "While
            // moving" matches `avgMmPerSecondActive`'s exclusion of
            // stationary samples.
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "Avg %1$.1f · peak %2$.1f millimetres per second, while moving",
                        bundle: .pulse,
                        comment: "F-18 MouseSpeedCard — subtitle. %1$.1f is average mm/s across active minutes; %2$.1f is peak mm/s. 'while moving' explicitly states the active-minute windowing."
                    ),
                    rhythm.avgMmPerSecondActive,
                    rhythm.peakMmPerSecond
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
            MouseSpeedSparkline(samples: rhythm.samples, peak: max(0.1, rhythm.peakMmPerSecond))
                .frame(height: 56)
        }
        .pulseFeaturedCard()
    }
}

private struct MouseSpeedSparkline: View {
    let samples: [MouseSpeedRhythm.Sample]
    let peak: Double

    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 1) {
                ForEach(samples) { sample in
                    let intensity = sample.mmPerSecond / peak
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(PulseDesign.coral.opacity(0.30 + intensity * 0.55))
                        .frame(height: max(2, intensity * geo.size.height))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

/// - **Opted in but empty**: "Typing data will start accumulating…"
///   Once the user has actually typed with capture on, the grid
///   renders. No mock / demo data ever shows here.
struct KeyboardHeatmapCard: View {

    let keyCodes: [KeyCodeCount]

    @AppStorage("pulse.collection.captureKeycodes")
    private var captureEnabled: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "rectangle.3.offgrid")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(captureEnabled ? 0.85 : 0.35)
                Text("Keyboard heatmap", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            if !captureEnabled {
                optInState
            } else if keyCodes.isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .pulseFeaturedCard()
    }

    private var optInState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keycode capture is off by default. Enable it to see which keys you press most — only counts per key leave the event tap, never content or timing.", bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                captureEnabled = true
            } label: {
                Text("Enable keyboard heatmap", bundle: .pulse)
            }
        }
        .padding(.vertical, 4)
    }

    private var emptyState: some View {
        Text("Typing data will start accumulating on the next keydown. Come back after a writing session.", bundle: .pulse)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }

    private var grid: some View {
        let byKey = Dictionary(uniqueKeysWithValues: keyCodes.map { ($0.keyCode, $0.count) })
        let maxCount = max(1, keyCodes.map(\.count).max() ?? 1)
        return VStack(spacing: 8) {
            VStack(spacing: 4) {
                ForEach(Self.rows.indices, id: \.self) { idx in
                    HStack(spacing: 4) {
                        ForEach(Self.rows[idx], id: \.keyCode) { key in
                            KeyboardHeatmapKey(
                                label: key.label,
                                count: byKey[key.keyCode] ?? 0,
                                maxCount: maxCount
                            )
                        }
                    }
                }
            }
            // Color-intensity legend, matching the WeekHourlyHeatmap
            // strip the round-2 polish landed on the Rhythm pane. The
            // five legend cells use the same per-key tint formula as
            // `KeyboardHeatmapKey`, so the strip is a literal sample
            // of the live colour ramp — no second source of truth to
            // drift. Without this, users could see the gradient but
            // had no on-card hint that "warmer = more presses".
            HStack(spacing: 6) {
                Text("less", bundle: .pulse)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 2) {
                    ForEach(0..<5, id: \.self) { step in
                        let intensity = Double(step) / 4.0
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Self.legendColor(intensity: intensity))
                            .frame(width: 14, height: 10)
                    }
                }
                Text("more", bundle: .pulse)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.top, 2)
        }
    }

    /// Mirrors the per-key tint computation in `KeyboardHeatmapKey.body`
    /// so the legend strip below the grid samples the same ramp the
    /// keys themselves render with. Kept inline (not promoted to a
    /// shared helper on `KeyboardHeatmapKey`) so the two formulas
    /// stay legibly side-by-side; if the per-key colour ever changes
    /// shape, this entry updates with it.
    private static func legendColor(intensity clamped: Double) -> Color {
        let intensity = max(0, min(1, clamped))
        return Color(
            red:   (1.0 - intensity) * 0.55 + intensity * 0.95,
            green: (1.0 - intensity) * 0.70 + intensity * 0.45,
            blue:  (1.0 - intensity) * 0.55 + intensity * 0.35,
            opacity: 0.25 + intensity * 0.65
        )
    }

    private struct Key: Hashable {
        let keyCode: UInt16
        let label: String
    }

    /// Rows of the US-QWERTY layout we render. Deliberately
    /// truncated to the keys with visible count payoff — function
    /// keys / numpad / modifiers add clutter without insight.
    private static let rows: [[Key]] = [
        [
            Key(keyCode: 50,  label: "`"),
            Key(keyCode: 18,  label: "1"),
            Key(keyCode: 19,  label: "2"),
            Key(keyCode: 20,  label: "3"),
            Key(keyCode: 21,  label: "4"),
            Key(keyCode: 23,  label: "5"),
            Key(keyCode: 22,  label: "6"),
            Key(keyCode: 26,  label: "7"),
            Key(keyCode: 28,  label: "8"),
            Key(keyCode: 25,  label: "9"),
            Key(keyCode: 29,  label: "0"),
            Key(keyCode: 27,  label: "-"),
            Key(keyCode: 24,  label: "="),
            Key(keyCode: 51,  label: "⌫")
        ],
        [
            Key(keyCode: 48,  label: "⇥"),
            Key(keyCode: 12,  label: "Q"),
            Key(keyCode: 13,  label: "W"),
            Key(keyCode: 14,  label: "E"),
            Key(keyCode: 15,  label: "R"),
            Key(keyCode: 17,  label: "T"),
            Key(keyCode: 16,  label: "Y"),
            Key(keyCode: 32,  label: "U"),
            Key(keyCode: 34,  label: "I"),
            Key(keyCode: 31,  label: "O"),
            Key(keyCode: 35,  label: "P"),
            Key(keyCode: 33,  label: "["),
            Key(keyCode: 30,  label: "]"),
            Key(keyCode: 42,  label: "\\")
        ],
        [
            Key(keyCode: 0,   label: "A"),
            Key(keyCode: 1,   label: "S"),
            Key(keyCode: 2,   label: "D"),
            Key(keyCode: 3,   label: "F"),
            Key(keyCode: 5,   label: "G"),
            Key(keyCode: 4,   label: "H"),
            Key(keyCode: 38,  label: "J"),
            Key(keyCode: 40,  label: "K"),
            Key(keyCode: 37,  label: "L"),
            Key(keyCode: 41,  label: ";"),
            Key(keyCode: 39,  label: "'"),
            Key(keyCode: 36,  label: "↩")
        ],
        [
            Key(keyCode: 6,   label: "Z"),
            Key(keyCode: 7,   label: "X"),
            Key(keyCode: 8,   label: "C"),
            Key(keyCode: 9,   label: "V"),
            Key(keyCode: 11,  label: "B"),
            Key(keyCode: 45,  label: "N"),
            Key(keyCode: 46,  label: "M"),
            Key(keyCode: 43,  label: ","),
            Key(keyCode: 47,  label: "."),
            Key(keyCode: 44,  label: "/")
        ],
        [
            Key(keyCode: 49,  label: "␣")
        ]
    ]
}

/// One key tile in `KeyboardHeatmapCard`'s grid. Colour intensity
/// is `count / maxCount` clamped to [0, 1], ramped sage → coral on
/// top of a faint warmGray base so zero-count keys stay visible
/// but muted.
struct KeyboardHeatmapKey: View {

    let label: String
    let count: Int
    let maxCount: Int

    var body: some View {
        let intensity = min(1.0, Double(count) / Double(max(1, maxCount)))
        let tint = Color(
            red:   (1.0 - intensity) * 0.55 + intensity * 0.95,
            green: (1.0 - intensity) * 0.70 + intensity * 0.45,
            blue:  (1.0 - intensity) * 0.55 + intensity * 0.35,
            opacity: 0.25 + intensity * 0.65
        )
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(tint)
            Text(label)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(intensity > 0.55 ? Color.white : Color.primary.opacity(0.7))
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - F-32 — Clipboard usage frequency

/// F-32 — counts how often the system pasteboard changed today + a
/// 24-bar hour-of-day sparkline beneath. Reads
/// `DashboardModel.clipboardChangesToday` /
/// `DashboardModel.clipboardHourly`. **No clipboard content** is
/// ever read — only `NSPasteboard.changeCount` increments.
struct ClipboardCard: View {

    let count: Int
    let hourly: [Int]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Clipboard activity today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(PulseFormat.integer(count))
                    .font(PulseDesign.heroSecondaryFont)
                    .foregroundStyle(PulseDesign.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text("copies / cuts", bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    // Playful pace tier escalating with the day's
                    // count. Same ladder pattern KeyboardPeak,
                    // ChaoticMoment + clicks tile use, kept in one
                    // line so the card's three "rows" (hero +
                    // descriptor / privacy / sparkline) stay tidy.
                    Text(Self.paceTier(for: count), bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(PulseDesign.coral.opacity(0.85))
                }
                Spacer(minLength: 0)
            }
            // Privacy reassurance line. Pre-A30 this lived as a
            // tiny `.caption2 + .tertiary` aside next to "copies /
            // cuts", which made the most sensitive promise on the
            // card the easiest to miss. Promoted to a full row
            // with a lock glyph and `.footnote + .secondary` so the
            // claim reads as a deliberate guarantee — clipboard
            // monitoring is the #1 thing users worry about for
            // an app that watches input, and the reassurance now
            // matches that weight.
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(PulseDesign.sage.opacity(0.85))
                Text("Frequency only — Pulse never reads what's on the pasteboard.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ClipboardHourlySparkline(hourly: hourly)
                .frame(height: 44)
        }
        .pulseFeaturedCard()
    }

    /// Maps the day's pasteboard-change count to a playful pace tier.
    /// The card is only shown when `count > 0` (parent guard), so the
    /// floor tier still has something to celebrate. Same ladder
    /// pattern as KeyboardPeak / ChaoticMoment / clicks tile.
    static func paceTier(for count: Int) -> LocalizedStringKey {
        switch count {
        case ..<10:   return "a quiet pasteboard day"
        case ..<30:   return "casual copy-paste flow"
        case ..<80:   return "steady pasteboard work"
        case ..<200:  return "a heavy copy-paste day"
        default:      return "pasteboard at full throttle"
        }
    }
}

private struct ClipboardHourlySparkline: View {
    let hourly: [Int]

    var body: some View {
        let peak = max(1, hourly.max() ?? 1)
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    let intensity = Double(hourly[hour]) / Double(peak)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(PulseDesign.coral.opacity(0.30 + intensity * 0.55))
                        .frame(height: max(2, intensity * geo.size.height))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

/// F-33 — the "快捷键使用榜". Bar list of today's most-used cmd/ctrl/
/// opt shortcut combos. Auto-hides at day-zero via the parent's
/// `if !model.shortcutsToday.isEmpty`. Combo strings are rendered
/// into human-friendly form (`cmd+c` → `⌘C`) inline so the list
/// reads like the system's menu-bar shortcut hints.
struct ShortcutLeaderboardCard: View {

    let rows: [ShortcutUsageRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: the leaderboard is capped at
            // 5 in the query (`shortcutLeaderboard(..., limit: 5)`),
            // matching `AppRankingChart`. Pre-A30 the title alone
            // didn't anchor the cap, so a user looking at five
            // rows couldn't tell whether ⌘S was missing because
            // it didn't fire or because it ranked sixth. Same
            // self-documenting subtitle treatment round 3 added
            // to the AppRankingChart.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "command.circle")
                        .foregroundStyle(PulseDesign.coral)
                        .opacity(0.85)
                    Text("Top shortcuts today", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Top 5 by count today", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let maxCount = Double(rows.first?.count ?? 1)
            VStack(spacing: 8) {
                ForEach(rows) { row in
                    ShortcutLeaderboardRow(row: row, maxCount: maxCount)
                }
            }
        }
        .pulseFeaturedCard()
    }
}

struct ShortcutLeaderboardRow: View {

    let row: ShortcutUsageRow
    let maxCount: Double

    var body: some View {
        let fraction = maxCount > 0 ? Double(row.count) / maxCount : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.display(combo: row.combo))
                    .font(.body.monospaced())
                Spacer()
                Text(PulseFormat.integer(row.count))
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(PulseDesign.warmGray(0.08))
                    Capsule()
                        .fill(PulseDesign.coral)
                        .frame(width: geo.size.width * CGFloat(max(0.02, fraction)))
                }
            }
            .frame(height: 4)
        }
    }

    /// Render a canonical combo string (`cmd+shift+s`) as the glyph
    /// form macOS users recognise (`⇧⌘S`). Falls back to the raw
    /// string when a component isn't in the table.
    static func display(combo: String) -> String {
        let parts = combo.split(separator: "+").map(String.init)
        guard !parts.isEmpty else { return combo }
        var modifiers = ""
        var keyPart = ""
        for part in parts {
            switch part {
            case "ctrl":   modifiers += "⌃"
            case "opt":    modifiers += "⌥"
            case "shift":  modifiers += "⇧"
            case "cmd":    modifiers += "⌘"
            default:
                keyPart = keyDisplay(for: part)
            }
        }
        return modifiers + keyPart
    }

    private static func keyDisplay(for name: String) -> String {
        switch name {
        case "return":        return "↩"
        case "tab":           return "⇥"
        case "space":         return "␣"
        case "delete":        return "⌫"
        case "escape":        return "⎋"
        case "forwardDelete": return "⌦"
        case "left":          return "←"
        case "right":         return "→"
        case "up":            return "↑"
        case "down":          return "↓"
        case "backtick":      return "`"
        case "minus":         return "-"
        case "equal":         return "="
        case "leftBracket":   return "["
        case "rightBracket":  return "]"
        case "quote":         return "'"
        case "semicolon":     return ";"
        case "backslash":     return "\\"
        case "comma":         return ","
        case "slash":         return "/"
        case "period":        return "."
        default:
            return name.uppercased()
        }
    }
}

struct AppRankingChart: View {

    let rows: [AppUsageRow]

    private static let displayNameCache = BundleDisplayNameCache()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: pre-A28 the card showed only
            // "Top apps", which left users guessing whether the bars
            // were the top 5, top 20 or every app they used today.
            // The subtitle now anchors the cap so the user knows
            // exactly what's on screen.
            VStack(alignment: .leading, spacing: 2) {
                Text("Top apps", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
                Text("Top 5 by time today", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Text("No app activity recorded yet today.", bundle: .pulse)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                Chart(rows) { row in
                    BarMark(
                        x: .value("Seconds", row.secondsUsed),
                        y: .value("App", displayName(for: row.bundleId))
                    )
                    .foregroundStyle(PulseDesign.coral.opacity(0.85))
                    .cornerRadius(3)
                    .annotation(position: .trailing) {
                        Text(PulseFormat.duration(seconds: row.secondsUsed))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis {
                    // Custom `AxisValueLabel` body so long app
                    // names ("Microsoft Outlook", "Visual Studio
                    // Code", zh-Hans full names like
                    // "微信开发者工具") truncate cleanly with a
                    // tail ellipsis instead of pushing the bar
                    // chart sideways or wrapping unpredictably.
                    //
                    // Round 3 introduced this with `centered: true`
                    // — the wrong dial. `centered:` applies to
                    // *quantitative* axes (it centres the label
                    // between two grid lines); on a categorical
                    // y-axis it pushed the label *into the chart
                    // area* on top of the bar, where it overlapped
                    // the bar's trailing duration annotation for
                    // any short row (e.g. "Google Chrome   26 分钟"
                    // colliding with the "Google Chrome" name).
                    // The default placement (no `centered:`) puts
                    // the label in the leading gutter, vertically
                    // aligned with the bar — what the layout
                    // actually wants.
                    AxisMarks(position: .leading) { value in
                        AxisValueLabel {
                            if let label = value.as(String.self) {
                                Text(label)
                                    .font(.footnote)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
                .frame(height: max(120, CGFloat(rows.count) * 32))
            }
        }
        .pulseFeaturedCard()
    }

    private func displayName(for bundleId: String) -> String {
        Self.displayNameCache.name(for: bundleId)
    }
}

// MARK: - F-13 — App switching Sankey

/// F-13 — visualises today's foreground app switches as a Sankey
/// ribbon diagram: source apps (left column) → target apps (right
/// column), ribbon width proportional to the number of `A → B`
/// transitions observed. Source data comes from
/// `EventStore.appTransitions(start:end:limit:)`, populated on the
/// dashboard refresh path; the card auto-hides when no transitions
/// land in the window (fresh install / minutes after launch).
///
/// The renderer is a hand-rolled SwiftUI `Canvas` because SwiftUI
/// Charts has no built-in `SankeyMark`; ribbons are stroked cubic
/// Béziers with thickness proportional to count + low opacity so
/// crossings stay legible. App names ride either side via plain
/// `Text` overlays, keyed off `BundleDisplayNameCache` so the
/// resolution path matches `AppRankingChart`.
struct AppSankeyCard: View {

    let transitions: [AppTransition]

    private static let displayNameCache = BundleDisplayNameCache()
    fileprivate static let nodeWidth: CGFloat = 6
    fileprivate static let nodePadding: CGFloat = 4
    fileprivate static let labelGutter: CGFloat = 110

    /// Single-pass fold over `transitions` that produces the three
    /// values `body` needs: total switch count, unique source-bundle
    /// count, unique target-bundle count. Pre-A35 these were three
    /// independent computed properties — `totalSwitches` did one
    /// reduce, `uniqueSourceCount` allocated `[String]` + `Set<String>`,
    /// `uniqueTargetCount` did the same again. Each `body`
    /// re-evaluation paid the full price three times. Now one walk
    /// + two dedupe sets, computed once at the top of `body` and
    /// reused.
    private struct Stats {
        let totalSwitches: Int
        let uniqueSourceCount: Int
        let uniqueTargetCount: Int
    }

    private var stats: Stats {
        var sources = Set<String>()
        var targets = Set<String>()
        sources.reserveCapacity(transitions.count)
        targets.reserveCapacity(transitions.count)
        var total = 0
        for t in transitions {
            total += t.count
            sources.insert(t.fromBundle)
            targets.insert(t.toBundle)
        }
        return Stats(
            totalSwitches: total,
            uniqueSourceCount: sources.count,
            uniqueTargetCount: targets.count
        )
    }

    var body: some View {
        let s = stats
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "arrow.left.arrow.right")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("App switches today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            // First-time users couldn't decode the Sankey shape:
            // *what* are the columns, *what* does ribbon thickness
            // mean? The card showed only a count subtitle ("N
            // switches across M pairs"). New caption sentence
            // names the columns and the ribbon convention so the
            // diagram is parseable on first encounter.
            Text("Each ribbon goes from the app you left to the app you opened next; thicker ribbons mean more frequent switches.", bundle: .pulse)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            subtitle(s)
            SankeyDiagram(
                layout: makeLayout(),
                displayName: { Self.displayNameCache.name(for: $0) }
            )
            .frame(height: max(220, CGFloat(s.uniqueSourceCount + s.uniqueTargetCount) * 14))
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func subtitle(_ s: Stats) -> some View {
        if s.totalSwitches > 0 {
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "%lld switches across %lld pairs · today",
                        bundle: .pulse,
                        comment: "F-13 AppSankeyCard — subtitle. %1$lld is the number of transitions counted, %2$lld is the number of unique (from→to) pairs."
                    ),
                    Int64(s.totalSwitches),
                    Int64(transitions.count)
                )
            )
            .font(PulseDesign.labelFont)
            .tracking(0.3)
            .foregroundStyle(.secondary)
        } else {
            EmptyView()
        }
    }

    /// Pre-computes node positions + ribbon attach points based on the
    /// transition data. Pure data — the Canvas just renders what
    /// comes out of here, which keeps the renderer easy to dogfood
    /// against alternate layouts later.
    private func makeLayout() -> SankeyLayout {
        SankeyLayout.compute(
            transitions: transitions,
            nodeWidth: Self.nodeWidth,
            nodePadding: Self.nodePadding
        )
    }
}

/// Hand-rolled Sankey layout + render — `Canvas` underneath, `Text`
/// overlays for the per-node labels. Kept separate from
/// `AppSankeyCard` so the layout math is testable in isolation.
private struct SankeyDiagram: View {
    let layout: SankeyLayout
    let displayName: (String) -> String

    /// Two-line `SankeyNodeLabel` (display name + total) wants ~ 26pt
    /// of vertical space. Used as the min-spacing constraint when
    /// resolving label positions to avoid the long-tail collisions
    /// observed in dogfood ("应用切换的有文字重合").
    private static let labelHeight: CGFloat = 26

    var body: some View {
        GeometryReader { geo in
            let frame = SankeyFrame(
                size: geo.size,
                labelGutter: AppSankeyCard.labelGutter,
                nodeWidth: AppSankeyCard.nodeWidth
            )
            // Resolve label Y positions per column with a min-spacing
            // pass — tail nodes that can't fit a label drop their
            // text but keep their bar (so the data point is still
            // visible, just unlabelled). The bar Y stays anchored at
            // its true node center; only the label moves.
            let sourceLabelY = SankeyLayout.resolveLabelPositions(
                nodes: layout.sources,
                canvasHeight: frame.canvasHeight,
                labelHeight: Self.labelHeight
            )
            let targetLabelY = SankeyLayout.resolveLabelPositions(
                nodes: layout.targets,
                canvasHeight: frame.canvasHeight,
                labelHeight: Self.labelHeight
            )
            ZStack(alignment: .topLeading) {
                // Ribbons — drawn first so labels sit on top.
                Canvas { ctx, _ in
                    for ribbon in layout.ribbons {
                        let path = ribbon.path(in: frame)
                        ctx.fill(
                            path,
                            with: .color(PulseDesign.coral.opacity(0.18))
                        )
                    }
                }
                // Source bars (always drawn) + labels (drawn only if
                // the resolver found space for them).
                ForEach(layout.sources) { node in
                    if let labelY = sourceLabelY[node.id] {
                        SankeyNodeLabel(
                            text: displayName(node.id),
                            total: node.total,
                            side: .leading
                        )
                        .frame(width: frame.labelGutter, alignment: .trailing)
                        .position(x: frame.labelGutter / 2, y: labelY)
                    }
                    Rectangle()
                        .fill(PulseDesign.coral.opacity(0.85))
                        .frame(
                            width: AppSankeyCard.nodeWidth,
                            height: max(2, frame.heightOf(node: node))
                        )
                        .position(
                            x: frame.sourceX,
                            y: frame.sourceColumnY(for: node)
                        )
                }
                // Target bars + (resolved) labels.
                ForEach(layout.targets) { node in
                    if let labelY = targetLabelY[node.id] {
                        SankeyNodeLabel(
                            text: displayName(node.id),
                            total: node.total,
                            side: .trailing
                        )
                        .frame(width: frame.labelGutter, alignment: .leading)
                        .position(
                            x: frame.size.width - frame.labelGutter / 2,
                            y: labelY
                        )
                    }
                    Rectangle()
                        .fill(PulseDesign.coral.opacity(0.85))
                        .frame(
                            width: AppSankeyCard.nodeWidth,
                            height: max(2, frame.heightOf(node: node))
                        )
                        .position(
                            x: frame.targetX,
                            y: frame.targetColumnY(for: node)
                        )
                }
            }
        }
    }
}

/// Per-node label. `.leading` side flips the text alignment so source
/// labels read right-aligned (toward the ribbon column) and target
/// labels read left-aligned. Both show the bundle's display name on
/// the first line and its total flow on the second.
private struct SankeyNodeLabel: View {
    enum Side { case leading, trailing }

    let text: String
    let total: Int
    let side: Side

    var body: some View {
        VStack(alignment: side == .leading ? .trailing : .leading, spacing: 1) {
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Text(PulseFormat.integer(total))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: side == .leading ? .trailing : .leading)
        .padding(.horizontal, 6)
    }
}

/// Geometric helpers for rendering the diagram. Stored as a value
/// so the layout math is one read away when the Canvas runs.
/// `fileprivate` rather than `private` because `SankeyLayout.Ribbon`
/// (internal) takes a `SankeyFrame` parameter — Swift access control
/// requires the param type to be at least as accessible as the
/// declaring entity.
fileprivate struct SankeyFrame {
    let size: CGSize
    let labelGutter: CGFloat
    let nodeWidth: CGFloat

    /// X coordinate of the source-side node bar (right edge of the
    /// source label gutter).
    var sourceX: CGFloat { labelGutter + nodeWidth / 2 }

    /// X coordinate of the target-side node bar (left edge of the
    /// target label gutter).
    var targetX: CGFloat { size.width - labelGutter - nodeWidth / 2 }

    /// Height of the area available for stacked nodes / ribbons.
    var canvasHeight: CGFloat { size.height }

    func sourceColumnY(for node: SankeyLayout.Node) -> CGFloat {
        node.yStart * canvasHeight + heightOf(node: node) / 2
    }

    func targetColumnY(for node: SankeyLayout.Node) -> CGFloat {
        node.yStart * canvasHeight + heightOf(node: node) / 2
    }

    func heightOf(node: SankeyLayout.Node) -> CGFloat {
        max(2, (node.yEnd - node.yStart) * canvasHeight)
    }
}

/// Pure layout data structure consumed by `SankeyDiagram`. All
/// vertical positions are normalised `[0, 1]` so the diagram
/// scales cleanly with whatever frame the parent gives it.
struct SankeyLayout: Equatable {

    struct Node: Equatable, Identifiable {
        let id: String
        let total: Int
        let yStart: Double
        let yEnd: Double
    }

    struct Ribbon: Equatable, Identifiable {
        let id: String
        let count: Int
        /// Vertical center of the ribbon's slice on the source node, normalised.
        let fromYCenter: Double
        /// Same on the target side.
        let toYCenter: Double
        /// Ribbon thickness, normalised to canvas height.
        let thickness: Double

        /// Builds the ribbon path inside the supplied `SankeyFrame`.
        /// A horizontal cubic Bézier with mid-point control points;
        /// `thickness * canvasHeight` becomes the path's vertical
        /// extent at each end. `fileprivate` because the parameter
        /// type is fileprivate.
        fileprivate func path(in frame: SankeyFrame) -> Path {
            let h = thickness * frame.canvasHeight
            let halfH = h / 2
            let xL = frame.sourceX + frame.nodeWidth / 2
            let xR = frame.targetX - frame.nodeWidth / 2
            let yL = fromYCenter * frame.canvasHeight
            let yR = toYCenter * frame.canvasHeight
            let cx1 = xL + (xR - xL) * 0.5
            let cx2 = xL + (xR - xL) * 0.5
            var p = Path()
            // Top edge — left to right via a horizontal cubic.
            p.move(to: CGPoint(x: xL, y: yL - halfH))
            p.addCurve(
                to: CGPoint(x: xR, y: yR - halfH),
                control1: CGPoint(x: cx1, y: yL - halfH),
                control2: CGPoint(x: cx2, y: yR - halfH)
            )
            // Right edge — straight down.
            p.addLine(to: CGPoint(x: xR, y: yR + halfH))
            // Bottom edge — right to left via a horizontal cubic.
            p.addCurve(
                to: CGPoint(x: xL, y: yL + halfH),
                control1: CGPoint(x: cx2, y: yR + halfH),
                control2: CGPoint(x: cx1, y: yL + halfH)
            )
            // Left edge closes the shape.
            p.closeSubpath()
            return p
        }
    }

    let sources: [Node]
    let targets: [Node]
    let ribbons: [Ribbon]

    /// Pure transformation: a sorted list of `AppTransition`s into a
    /// laid-out Sankey. Source nodes stack vertically by descending
    /// outflow, target nodes by descending inflow, padding is in
    /// canvas-normalised units so the result composes inside any
    /// frame size.
    static func compute(
        transitions: [AppTransition],
        nodeWidth: CGFloat,
        nodePadding: CGFloat
    ) -> SankeyLayout {
        guard !transitions.isEmpty else {
            return SankeyLayout(sources: [], targets: [], ribbons: [])
        }

        // Aggregate side totals.
        var sourceTotals: [String: Int] = [:]
        var targetTotals: [String: Int] = [:]
        for t in transitions {
            sourceTotals[t.fromBundle, default: 0] += t.count
            targetTotals[t.toBundle, default: 0] += t.count
        }
        let totalFlow = transitions.reduce(0) { $0 + $1.count }

        // Pad each node by ~ 1.5 % of canvas height between rows; if
        // the column packs more than ~ 30 nodes the padding shrinks
        // automatically because totals dominate.
        let sourcePad = min(0.015, 0.4 / Double(max(1, sourceTotals.count)))
        let targetPad = min(0.015, 0.4 / Double(max(1, targetTotals.count)))
        let sourceFlowFraction = max(0.001, 1.0 - sourcePad * Double(sourceTotals.count - 1))
        let targetFlowFraction = max(0.001, 1.0 - targetPad * Double(targetTotals.count - 1))

        // Build sorted source nodes.
        var sourceNodes: [Node] = []
        var sourceIndex: [String: Int] = [:]
        var y: Double = 0
        for (bundle, total) in sourceTotals.sorted(by: nodeOrdering) {
            let h = Double(total) / Double(totalFlow) * sourceFlowFraction
            sourceNodes.append(Node(id: bundle, total: total, yStart: y, yEnd: y + h))
            sourceIndex[bundle] = sourceNodes.count - 1
            y += h + sourcePad
        }
        // Build sorted target nodes.
        var targetNodes: [Node] = []
        var targetIndex: [String: Int] = [:]
        y = 0
        for (bundle, total) in targetTotals.sorted(by: nodeOrdering) {
            let h = Double(total) / Double(totalFlow) * targetFlowFraction
            targetNodes.append(Node(id: bundle, total: total, yStart: y, yEnd: y + h))
            targetIndex[bundle] = targetNodes.count - 1
            y += h + targetPad
        }

        // Stack ribbons within each node by deterministic order
        // (source bundle asc, then count desc, then target bundle asc).
        let sortedTransitions = transitions.sorted { lhs, rhs in
            if lhs.fromBundle != rhs.fromBundle { return lhs.fromBundle < rhs.fromBundle }
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.toBundle < rhs.toBundle
        }
        var sourceUsed: [String: Double] = [:]
        var targetUsed: [String: Double] = [:]
        var ribbons: [Ribbon] = []
        ribbons.reserveCapacity(sortedTransitions.count)
        for t in sortedTransitions {
            guard
                let sIdx = sourceIndex[t.fromBundle],
                let tIdx = targetIndex[t.toBundle]
            else { continue }
            let thickness = Double(t.count) / Double(totalFlow) * sourceFlowFraction
            let sNode = sourceNodes[sIdx]
            let tNode = targetNodes[tIdx]
            let fromTop = sNode.yStart + (sourceUsed[t.fromBundle] ?? 0)
            let toTop = tNode.yStart + (targetUsed[t.toBundle] ?? 0)
            ribbons.append(
                Ribbon(
                    id: "\(t.fromBundle)→\(t.toBundle)",
                    count: t.count,
                    fromYCenter: fromTop + thickness / 2,
                    toYCenter: toTop + thickness / 2,
                    thickness: thickness
                )
            )
            sourceUsed[t.fromBundle, default: 0] += thickness
            targetUsed[t.toBundle, default: 0] += thickness
        }

        return SankeyLayout(sources: sourceNodes, targets: targetNodes, ribbons: ribbons)
    }

    /// Larger total first, then bundle id for tie-break determinism.
    private static func nodeOrdering(
        _ lhs: (key: String, value: Int),
        _ rhs: (key: String, value: Int)
    ) -> Bool {
        if lhs.value != rhs.value { return lhs.value > rhs.value }
        return lhs.key < rhs.key
    }

    /// Single-pass label collision avoidance for one Sankey column.
    /// Walks nodes top-to-bottom; each label's centre starts at its
    /// node centre but is pushed down whenever the previous label's
    /// bottom edge exceeds the new label's top edge. Labels that
    /// would push past the bottom of the canvas are dropped from the
    /// returned dictionary — the caller renders the corresponding
    /// node's bar without a label, preserving the data point's
    /// visual presence without overlapping text.
    ///
    /// Why one-pass-from-top instead of a balanced two-pass: in the
    /// observed dogfood data the long tail is a few tiny nodes at the
    /// bottom of each column. Pushing them down past the visible
    /// area is exactly the right behaviour — the user sees the top
    /// labels intact, the long tail's bars without labels. A
    /// balanced pass would steal vertical space from the well-fit
    /// large nodes for no real benefit.
    static func resolveLabelPositions(
        nodes: [Node],
        canvasHeight: CGFloat,
        labelHeight: CGFloat
    ) -> [String: CGFloat] {
        var resolved: [String: CGFloat] = [:]
        var lastLabelBottom: CGFloat = 0
        for node in nodes.sorted(by: { $0.yStart < $1.yStart }) {
            let nodeCenter = ((node.yStart + node.yEnd) / 2) * canvasHeight
            let desiredTop = nodeCenter - labelHeight / 2
            let actualTop = max(desiredTop, lastLabelBottom)
            let actualBottom = actualTop + labelHeight
            // Drop the label if it doesn't fit inside the canvas at
            // all. Returning early keeps subsequent labels'
            // `lastLabelBottom` un-advanced, which prevents one
            // suppressed tail node from cascading suppression to
            // nothing if the canvas barely overflowed.
            if actualBottom > canvasHeight { continue }
            resolved[node.id] = actualTop + labelHeight / 2
            lastLabelBottom = actualBottom
        }
        return resolved
    }
}

// MARK: - F-14 — App combination "work stacks"

/// F-14 — surfaces recurring multi-app combinations from
/// `EventStore.appCombinations(...)`. Reads a list of (sorted bundle
/// ids, occurrence count) rows; renders each as a horizontal row of
/// app-name pills with the bucket count + estimated time on the
/// right. The pills wrap onto multiple lines via a hand-rolled flow
/// `Layout` so 4-5 app stacks don't truncate into ellipses.
///
/// Auto-hides when no combination passes the `minSize ≥ 2` filter
/// (fresh install / single-app days).
struct AppCombinationsCard: View {

    let combinations: [AppCombination]

    /// Each occurrence is a 10-minute bucket where the set was
    /// observed; multiplying by 10 gives an approximate "minutes
    /// in this stack" — a rough but useful denominator for the user.
    private static let bucketMinutes: Int = 10

    private static let displayNameCache = BundleDisplayNameCache()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                    .foregroundStyle(PulseDesign.coral)
                    .opacity(0.85)
                Text("Apps you used together today", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
            }
            Text("Apps you cycled through in the same 10-minute window.", bundle: .pulse)
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                ForEach(combinations) { combo in
                    AppCombinationRow(
                        combination: combo,
                        bucketMinutes: Self.bucketMinutes,
                        displayName: { Self.displayNameCache.name(for: $0) }
                    )
                }
            }
        }
        .pulseFeaturedCard()
    }
}

/// One row inside `AppCombinationsCard`: app pills on the left,
/// occurrence count + estimated minutes on the right.
private struct AppCombinationRow: View {

    let combination: AppCombination
    let bucketMinutes: Int
    let displayName: (String) -> String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CombinationPillFlow(bundles: combination.bundles, displayName: displayName)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 1) {
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "≈ %lld min",
                            bundle: .pulse,
                            comment: "F-14 — rough time spent in a work stack, derived from bucket count × bucket size."
                        ),
                        Int64(combination.occurrences * bucketMinutes)
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "%lld windows",
                            bundle: .pulse,
                            comment: "F-14 — number of 10-minute buckets where this stack was observed."
                        ),
                        Int64(combination.occurrences)
                    )
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .layoutPriority(1)
        }
        .padding(.vertical, 4)
    }
}

/// Flow-layout `Layout` that wraps app pills onto multiple lines
/// when the row's width is exceeded. SwiftUI doesn't ship a flow
/// HStack on macOS 14, so we roll a small one — same idiom Apple
/// uses in their `Layout` documentation samples.
private struct CombinationPillFlow: View {

    let bundles: [String]
    let displayName: (String) -> String

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(bundles, id: \.self) { bundle in
                AppPill(label: displayName(bundle))
            }
        }
    }
}

/// One app pill: small rounded rect + display name. Coral tint at
/// low opacity for the fill, matches the rest of the Apps section's
/// visual language.
private struct AppPill: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(PulseDesign.coral.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(PulseDesign.coral.opacity(0.30), lineWidth: 0.5)
            )
            .foregroundStyle(.primary)
    }
}

/// Minimal flow `Layout` (macOS 13+). Places children left-to-right,
/// wrapping to a new line when the next child would exceed the
/// available width. Used by `CombinationPillFlow`.
private struct FlowLayout: Layout {

    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let width = proposal.width ?? .infinity
        return layout(in: width, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let layout = layout(in: bounds.width, subviews: subviews)
        for (idx, point) in layout.points.enumerated() {
            subviews[idx].place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                proposal: ProposedViewSize(width: nil, height: nil)
            )
        }
    }

    private func layout(in width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + lineHeight), points)
    }
}

// MARK: - F-21 — Most chaotic multitasking minute

/// F-21 — single-line "your busiest minute" call-out. Surfaces today's
/// peak app-switch density: a hero number (`N switches`), the wall-
/// clock time of the minute, and the apps involved as a wrapping pill
/// row (reuses `AppPill` from F-14). Auto-hides at the model layer
/// when no minute crosses the threshold.
struct ChaoticMomentCard: View {

    let moment: ChaoticMoment

    private static let displayNameCache = BundleDisplayNameCache()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + subtitle pair: "Busiest minute today" alone
            // could be misread as typing-busy or click-heavy. The
            // metric is specifically *app-switch density*, so the
            // subtitle now spells that out — keeps the playful
            // "busiest" framing in the title while making the
            // signal unambiguous on first read.
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "tornado")
                        .foregroundStyle(PulseDesign.coral)
                        .opacity(0.85)
                    Text("Busiest minute today", bundle: .pulse)
                        .font(PulseDesign.cardTitleFont)
                }
                Text("Today's minute with the most app switches.", bundle: .pulse)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(PulseFormat.integer(moment.switchCount))
                    .font(PulseDesign.heroSecondaryFont)
                    .foregroundStyle(PulseDesign.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text("switches", bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "around %@",
                                bundle: .pulse,
                                comment: "F-21 — wall-clock time anchor for the busiest minute, e.g. \"around 14:32\"."
                            ),
                            Self.timeFormatter.string(from: moment.minuteStart)
                        )
                    )
                    .font(.footnote.monospacedDigit())
                    // Playful weather-tier descriptor escalates with
                    // the switch count. Keeps the whimsical "tornado"
                    // motif of the title icon and gives users a
                    // qualitative read alongside the raw number.
                    Text(Self.weatherTier(for: moment.switchCount), bundle: .pulse)
                        .font(.footnote)
                        .foregroundStyle(PulseDesign.coral.opacity(0.85))
                }
            }
            CombinationPillFlow(
                bundles: moment.bundles,
                displayName: { Self.displayNameCache.name(for: $0) }
            )
        }
        .pulseFeaturedCard()
    }

    /// Maps the busiest minute's switch count to a "weather" label
    /// — one localised line that escalates with intensity. The card
    /// only renders when the count clears `minSwitches: 3` upstream
    /// so the "light breeze" tier still has something to celebrate;
    /// the top tier ("an all-out frenzy") deliberately doesn't reuse
    /// the word "tornado" since the title icon is already
    /// `tornado`. Same pattern KeyboardPeakCard.Tier and the new
    /// `clicksNarrative` use.
    static func weatherTier(for switches: Int) -> LocalizedStringKey {
        switch switches {
        case ..<6:    return "a light breeze of switches"
        case ..<11:   return "a gusty minute"
        case ..<21:   return "a small storm of switches"
        case ..<41:   return "a full-blown thunderstorm"
        default:      return "an all-out switching frenzy"
        }
    }
}

/// Resolves macOS bundle identifiers (e.g. `com.apple.Safari`) to the
/// human-readable display name visible to the user (e.g. "Safari").
/// Looks up the installed app via `NSWorkspace`, reads
/// `CFBundleDisplayName` / `CFBundleName` from the target bundle, and
/// memoises the result because every Dashboard refresh hits the same
/// handful of bundle IDs. Falls back to the raw bundle string for apps
/// that aren't installed (or aren't resolvable) so the UI never shows
/// an empty row.
final class BundleDisplayNameCache: @unchecked Sendable {

    /// `OSAllocatedUnfairLock` (macOS 13+) is meaningfully cheaper than
    /// `NSLock` for short critical sections — `os_unfair_lock_lock`
    /// is ~5 ns on the contended-zero path vs ~30+ ns for `NSLock`,
    /// and the API folds the cache state into the lock so the
    /// "lock / read / unlock" dance becomes a single `withLock`
    /// closure call.
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    /// Pre-A35 the lookup did three separate lock acquisitions:
    /// `lock` → check → `unlock`, then `lock` → write → `unlock`
    /// after the resolve. Two of those locks are now folded into
    /// `withLock` blocks; the I/O still happens *outside* the lock
    /// (so a slow `urlForApplication` doesn't stall other threads
    /// hitting the cache). On cache hit the path is one `withLock`
    /// and one closure return — the dashboard re-renders that
    /// touch every visible app name on every refresh tick now do
    /// roughly one-third of the lock work they used to.
    func name(for bundleId: String) -> String {
        if let cached = lock.withLock({ $0[bundleId] }) {
            return cached
        }
        // Resolve outside the lock — `urlForApplication(withBundleIdentifier:)`
        // can hit Launch Services on a cold cache and isn't fast.
        let resolved = Self.resolve(bundleId)
        // Insert under the lock; if another thread raced and beat us,
        // honour their result so callers all see one stable string
        // per bundle id (the resolver is deterministic, so the
        // strings will match anyway, but the consistency is cheap).
        return lock.withLock { state in
            if let existing = state[bundleId] { return existing }
            state[bundleId] = resolved
            return resolved
        }
    }

    private static func resolve(_ bundleId: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId),
              let bundle = Bundle(url: url) else {
            return bundleId
        }
        if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !display.isEmpty {
            return display
        }
        if let plain = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
           !plain.isEmpty {
            return plain
        }
        return bundleId
    }
}

struct CountersView: View {

    let snapshot: HealthSnapshot

    var body: some View {
        // Pre-A27 these labels read like syslog rows ("Mouse moves
        // (raw)", "Key events (raw)", "Total flushes", "DB size",
        // "Last write"). The "(raw)" qualifier was a relic from
        // when the popover briefly showed both the in-memory buffer
        // count *and* a rolled-up minute total side-by-side; only
        // the live count survived the layout simplification, so the
        // qualifier is now noise. The rest are renamed to the words
        // an end user would actually use to describe what they see —
        // keystrokes / database writes / last saved / database size.
        VStack(alignment: .leading, spacing: 4) {
            row(labelKey: "Mouse moves",     value: snapshot.l0Counts.mouseMoves)
            row(labelKey: "Mouse clicks",    value: snapshot.l0Counts.mouseClicks)
            row(labelKey: "Key presses",     value: snapshot.l0Counts.keyEvents)
            row(labelKey: "Database writes", value: snapshot.writer.totalFlushes)
            if let last = snapshot.lastWriteAt {
                rowText(labelKey: "Last saved", value: PulseFormat.ago(from: last, to: snapshot.capturedAt))
            } else {
                rowText(labelKey: "Last saved", value: String(localized: "never", bundle: .pulse))
            }
            if let bytes = snapshot.databaseFileSizeBytes {
                rowText(labelKey: "Database size", value: PulseFormat.bytes(bytes))
            }
        }
        .font(.footnote)
    }

    @ViewBuilder
    private func row(labelKey: LocalizedStringKey, value: Int) -> some View {
        HStack {
            Text(labelKey, bundle: .pulse)
            Spacer()
            Text(PulseFormat.integer(value))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private func rowText(labelKey: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(labelKey, bundle: .pulse)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
    }
}

struct PermissionList: View {

    let snapshot: PermissionSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Only the two permissions Pulse actually depends on are
            // shown here. Calendars / Location / Notifications are
            // declared for future features but exposing them as
            // "未决定" today reads as if the user has outstanding
            // setup when they don't — keep them hidden until they
            // gate real functionality.
            ForEach(PermissionList.visible, id: \.self) { permission in
                HStack {
                    Text(localizedPermissionName(permission))
                    Spacer()
                    Text(localizedPermissionStatus(snapshot.statuses[permission] ?? .unknown))
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            }
        }
    }

    static let visible: [Permission] = [.inputMonitoring, .accessibility]
}

/// Shown only when one or more required permissions aren't granted.
/// Lists the missing permissions and provides a single-click path into
/// the relevant System Settings pane via `Permission.systemSettingsURL`.
/// The B4/A5 roadmap note about mid-session permission loss motivates
/// this — the user has to recover, and guiding them to the exact pane
/// is a major onboarding / error-recovery win.
struct PermissionAssistantView: View {

    let snapshot: PermissionSnapshot

    var body: some View {
        let missing = snapshot.missingRequired
        if missing.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("Permissions needed", bundle: .pulse)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.footnote)
                .foregroundStyle(PulseDesign.amber)
                Text("Pulse can't collect without the following permissions. Grant them in System Settings, then relaunch Pulse.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(missing, id: \.self) { permission in
                    Button {
                        if let url = permission.systemSettingsURL {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label {
                            Text("Open \(localizedPermissionName(permission)) settings", bundle: .pulse)
                        } icon: {
                            Image(systemName: "arrow.up.forward.app")
                        }
                        .font(.footnote)
                    }
                    .buttonStyle(.link)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(PulseDesign.amber.opacity(0.10))
            )
        }
    }
}

/// Stable string keys for Pulse's UserDefaults-backed preferences.
/// Centralised here so the Settings panel and any consumer touch the
/// same spelling — mismatches would silently divorce the UI from the
/// stored value.
enum PulsePreferenceKey {
    static let dashboardRefreshIntervalSeconds = "pulse.dashboard.refreshIntervalSeconds"
    static let heatmapDays = "pulse.dashboard.heatmapDays"
    /// F-45 — mirrors `ThresholdAlertsController.screenTimeThresholdKey`
    /// / `noBreakThresholdKey`. Duplicated here so SettingsView can
    /// bind `@AppStorage` without pulling the controller onto the
    /// main-actor graph. `0` means the alert is disabled.
    static let alertScreenTimeSeconds = "pulse.alerts.screenTimeSeconds"
    static let alertNoBreakSeconds = "pulse.alerts.noBreakSeconds"
    /// F-08 / D-K2 — opt-in keycode capture flag. Mirrored verbatim
    /// in `CGEventTapSource` (which reads `UserDefaults` directly on
    /// every `.keyDown` rather than taking a dependency). Default
    /// `false` per Q-06 / docs/05-privacy.md §4.1.
    static let captureKeycodes = "pulse.collection.captureKeycodes"
}

extension UserDefaults {
    /// Seed defaults for every Pulse preference. Called from
    /// `AppDelegate.init` before any consumer reads UserDefaults so the
    /// first run reads sane values instead of `0` / `nil`.
    static func registerPulseDefaults() {
        UserDefaults.standard.register(defaults: [
            PulsePreferenceKey.dashboardRefreshIntervalSeconds: DashboardModel.defaultRefreshIntervalSeconds,
            PulsePreferenceKey.heatmapDays: DashboardModel.defaultHeatmapDays
        ])
    }
}

struct SettingsView: View {

    @AppStorage(PulsePreferenceKey.dashboardRefreshIntervalSeconds)
    private var refreshIntervalSeconds: Double = DashboardModel.defaultRefreshIntervalSeconds
    @AppStorage(PulsePreferenceKey.heatmapDays)
    private var heatmapDays: Int = DashboardModel.defaultHeatmapDays
    @AppStorage(PulsePreferenceKey.alertScreenTimeSeconds)
    private var alertScreenTimeSeconds: Int = 0
    @AppStorage(PulsePreferenceKey.alertNoBreakSeconds)
    private var alertNoBreakSeconds: Int = 0
    @ObservedObject var goalsStore: GoalsStore
    /// Powers the Diagnostics section at the bottom of Settings.
    /// Pre-A61 the same `DiagnosticsCard` lived under a Health
    /// sidebar item; that sidebar row only ever held this one card,
    /// so it became wasted real estate. The card moved here where
    /// the rest of the "what's Pulse doing?" controls live.
    @ObservedObject var healthModel: HealthModel
    let onOpenPrivacyAudit: () -> Void
    let onPurgeRange: (Date, Date) throws -> RangePurgeResult
    let onCheckForUpdates: () -> Void
    /// F-24 — opens the year-wrapped window. Same trigger pattern as
    /// `onOpenPrivacyAudit`; AppDelegate fans the Void out to a
    /// `PassthroughSubject` and the MenuBarLabel listener calls
    /// `openWindow(id: "yearWrapped")`.
    let onShowYearWrapped: () -> Void

    @State private var isPresentingPurgeSheet = false

    var body: some View {
        Form {
            Section {
                Picker(selection: $refreshIntervalSeconds) {
                    Text("1 second",   bundle: .pulse).tag(1.0)
                    Text("5 seconds",  bundle: .pulse).tag(5.0)
                    Text("10 seconds", bundle: .pulse).tag(10.0)
                    Text("30 seconds", bundle: .pulse).tag(30.0)
                } label: {
                    Text("Refresh every", bundle: .pulse)
                }
                Text("How often the Dashboard window re-queries the local database. Reducing the interval uses a tiny bit more CPU; raising it is fine for passive monitoring.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker(selection: $heatmapDays) {
                    Text("3 days",  bundle: .pulse).tag(3)
                    Text("7 days",  bundle: .pulse).tag(7)
                    Text("14 days", bundle: .pulse).tag(14)
                    Text("30 days", bundle: .pulse).tag(30)
                } label: {
                    Text("Heatmap window", bundle: .pulse)
                }
                Text("How many past days the weekly heatmap covers. Longer windows make each cell smaller; shorter windows emphasise recent pattern.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Dashboard", bundle: .pulse)
            }

            // Privacy promoted to second-from-top in A27. The
            // section used to sit below Goals / Alerts / Recap,
            // which buried the trust story under personalisation
            // settings — and Privacy is the *first* concern users
            // come to a Settings window with for an app that
            // observes their input. Moving it up signals that
            // Pulse takes the question seriously, and the two
            // actions here ("Show what Pulse has recorded…" /
            // "Clear data in a time range…") are the most
            // affirmative answers to it.
            Section {
                Button(action: onOpenPrivacyAudit) {
                    Text("Show what Pulse has recorded…", bundle: .pulse)
                }
                Button(role: .destructive) {
                    isPresentingPurgeSheet = true
                } label: {
                    Text("Clear data in a time range…", bundle: .pulse)
                }
            } header: {
                Text("Privacy", bundle: .pulse)
            } footer: {
                Text("Opens a window that lists the raw row counts and the full system-event log from the past hour — read live from Pulse's local data file.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .sheet(isPresented: $isPresentingPurgeSheet) {
                RangePurgeSheet(
                    onPurgeRange: onPurgeRange,
                    onDismiss: { isPresentingPurgeSheet = false }
                )
            }

            Section {
                ForEach(GoalPresets.all) { preset in
                    Toggle(isOn: Binding(
                        get: { goalsStore.isEnabled(preset.id) },
                        set: { goalsStore.setEnabled(preset.id, enabled: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(GoalPresetLocalizer.title(for: preset))
                            Text(GoalPresetLocalizer.subtitle(for: preset))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Goals", bundle: .pulse)
            } footer: {
                Text("Toggled goals appear at the top of the Dashboard with a progress bar. Nothing here triggers notifications.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: Binding(
                    get: { alertScreenTimeSeconds > 0 },
                    set: { alertScreenTimeSeconds = $0 ? 8 * 60 * 60 : 0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Warn me when today's screen time exceeds 8 hours", bundle: .pulse)
                        Text("Fires at most once per day as a local notification.", bundle: .pulse)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: Binding(
                    get: { alertNoBreakSeconds > 0 },
                    set: { alertNoBreakSeconds = $0 ? 2 * 60 * 60 : 0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Nudge me after 2 hours with no break", bundle: .pulse)
                        Text("A short idle segment resets the counter.", bundle: .pulse)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Alerts", bundle: .pulse)
            } footer: {
                Text("Alerts stay local — Pulse never sends anything over the network. macOS may ask for notification permission the first time an alert triggers.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                // F-24 — opens a window with year-to-date highlights
                // ("Wrapped" / "Year So Far"). The data is read on
                // open — every Pulse already has access to its own
                // numbers. No new collection.
                Button(action: onShowYearWrapped) {
                    Text("Open year so far…", bundle: .pulse)
                }
            } header: {
                Text("Recap", bundle: .pulse)
            } footer: {
                Text("Year-to-date totals — keystrokes, mouse distance, top apps, longest focus session — rendered as a single page you can save as an image.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text("Version", bundle: .pulse)
                    Spacer()
                    Text(PulsePlatform.buildFingerprint)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Button(action: onCheckForUpdates) {
                    Text("Check for updates…", bundle: .pulse)
                }
            } header: {
                Text("About", bundle: .pulse)
            } footer: {
                Text("Update checks are always manual. Pulse never reaches the network on its own.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                // Pre-A61 this card had its own sidebar row
                // ("Health"). The sidebar row was the only thing in
                // its pane, so it sat awkward and empty most of the
                // time. The card itself is genuinely useful when
                // something's silently broken (e.g. permissions
                // revoked, writer wedged), so it lives here in
                // Settings — the same place a power user already
                // looks for "what's Pulse doing?" controls.
                DiagnosticsCard(snapshot: healthModel.snapshot)
            } header: {
                Text("Diagnostics", bundle: .pulse)
            } footer: {
                Text("Live counts read straight from Pulse's local data file. A warning appears if Pulse hasn't written anything in the past minute — usually a sign that a permission was revoked.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 480)
    }
}

// MARK: - Range-purge sheet (F-47)

/// Modal presented from Settings → Privacy. Two date pickers plus
/// a destructive confirmation flow — no keyboard-shortcut "Clear"
/// default action, no silent commit. The sheet stays presented on
/// success so the user sees the "X rows deleted" result and can
/// close on their own terms.
struct RangePurgeSheet: View {

    let onPurgeRange: (Date, Date) throws -> RangePurgeResult
    let onDismiss: () -> Void

    @State private var startDate: Date = Calendar.current.startOfDay(for: Date())
    @State private var endDate: Date = Date()
    @State private var isConfirming: Bool = false
    @State private var resultMessage: String? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Clear a time range", bundle: .pulse)
                .font(PulseDesign.cardTitleFont)

            VStack(alignment: .leading, spacing: 10) {
                DatePicker(
                    selection: $startDate,
                    displayedComponents: [.date, .hourAndMinute]
                ) {
                    Text("From", bundle: .pulse)
                        .frame(width: 56, alignment: .leading)
                }
                DatePicker(
                    selection: $endDate,
                    in: startDate...,
                    displayedComponents: [.date, .hourAndMinute]
                ) {
                    Text("To", bundle: .pulse)
                        .frame(width: 56, alignment: .leading)
                }
            }

            Text("Every row whose timestamp falls between these moments will be permanently deleted from every data table. An audit note (\"data_purged\") is added to system_events so the Privacy window still shows that a purge occurred. This cannot be undone.", bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let resultMessage {
                Text(verbatim: resultMessage)
                    .font(.footnote)
                    .foregroundStyle(PulseDesign.sage)
            }
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.footnote)
                    .foregroundStyle(PulseDesign.coral)
            }

            HStack {
                Button {
                    onDismiss()
                } label: {
                    Text("Close", bundle: .pulse)
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(role: .destructive) {
                    isConfirming = true
                } label: {
                    Text("Clear…", bundle: .pulse)
                }
                .disabled(endDate <= startDate)
            }
        }
        .padding(20)
        .frame(minWidth: 380)
        .confirmationDialog(
            Text("Delete every event between those moments?", bundle: .pulse),
            isPresented: $isConfirming
        ) {
            Button(role: .destructive) {
                performPurge()
            } label: {
                Text("Delete permanently", bundle: .pulse)
            }
            Button(role: .cancel) {
                isConfirming = false
            } label: {
                Text("Cancel", bundle: .pulse)
            }
        }
    }

    private func performPurge() {
        do {
            let result = try onPurgeRange(startDate, endDate)
            errorMessage = nil
            resultMessage = String.localizedStringWithFormat(
                NSLocalizedString(
                    "Deleted %lld rows across all tables.",
                    bundle: .pulse,
                    comment: "F-47 range-purge success message. %lld is the total rows deleted."
                ),
                Int64(result.deletedRowCount)
            )
        } catch {
            resultMessage = nil
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Daily briefing (A18)

/// Target day for the briefing. Today is only exposed for debug /
/// manual-open paths; the automatic first-wake flow always uses
/// `.yesterday`.
enum BriefingDay {
    case yesterday
    case today

    func startAndEnd(now: Date = Date(), calendar: Calendar = .current) -> (Date, Date) {
        let todayStart = calendar.startOfDay(for: now)
        switch self {
        case .today:
            let end = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
            return (todayStart, end)
        case .yesterday:
            let start = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
            return (start, todayStart)
        }
    }
}

/// Owns the data shown in the daily briefing window. Loaded on demand
/// (`load(for:)`) rather than polled — the window is a one-shot reveal,
/// not a live dashboard.
@MainActor
final class DailyBriefingModel: ObservableObject {

    @Published private(set) var summary: TodaySummary?
    @Published private(set) var longestFocus: FocusSegment?
    @Published private(set) var day: Date?
    @Published private(set) var errorMessage: String?

    private let store: EventStore?

    init(store: EventStore?) {
        self.store = store
    }

    func load(for target: BriefingDay, now: Date = Date()) async {
        guard let store else {
            errorMessage = String(localized: "Database not available.", bundle: .pulse)
            return
        }
        let (start, end) = target.startAndEnd(now: now)
        do {
            let summary = try store.todaySummary(start: start, end: end, capUntil: end)
            let focus = try store.longestFocusSegment(on: start, now: end)
            self.summary = summary
            self.longestFocus = focus
            self.day = start
            self.errorMessage = nil
        } catch {
            self.errorMessage = String.localizedStringWithFormat(
                NSLocalizedString("Failed to load summary: %@", bundle: .pulse, comment: ""),
                error.localizedDescription
            )
        }
    }
}

struct DailyBriefingView: View {

    @ObservedObject var model: DailyBriefingModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding([.top, .leading, .trailing], 24)
            Divider()
                .overlay(PulseDesign.warmGray(0.14))
                .padding(.top, 18)
            if let summary = model.summary {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        MileageHeroCard(
                            distanceMillimeters: summary.totalMouseDistanceMillimeters
                        )
                        BriefingStatRow(summary: summary)
                        if let focus = model.longestFocus {
                            BriefingFocusRow(segment: focus)
                        }
                    }
                    .padding(22)
                }
            } else if let error = model.errorMessage {
                Text(error)
                    .foregroundStyle(PulseDesign.critical)
                    .padding(24)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(40)
            }
            Spacer(minLength: 0)
            Divider()
                .overlay(PulseDesign.warmGray(0.14))
            HStack {
                Spacer()
                Button {
                    dismissWindow(id: "briefing")
                } label: {
                    Text("Got it", bundle: .pulse)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(PulseDesign.coral)
                .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .background(PulseDesign.surface)
        .task { await model.load(for: .yesterday) }
        .frame(minWidth: 440, minHeight: 460)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Yesterday in Pulse", bundle: .pulse)
                .font(.system(.title2, design: .rounded, weight: .semibold))
            // Pre-A33 the subtitle was just a localised date
            // ("Wed, May 7, 2026") — accurate, dull, no different
            // tomorrow than today. The briefing is a celebration, so
            // the subtitle now leads with whichever of yesterday's
            // numbers can carry a dramatic comparison: distance →
            // landmark, focus → film/pomodoro/workday, keystrokes →
            // novella/short story. The date drops to a tertiary line
            // below so users still have it for orientation.
            if let summary = model.summary, let day = model.day {
                if let dramatic = Self.dramaticOpener(summary: summary, focus: model.longestFocus) {
                    Text(dramatic)
                        .font(.subheadline)
                        .foregroundStyle(PulseDesign.coral)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(Self.headerDateFormatter.string(from: day))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let day = model.day {
                Text(Self.headerDateFormatter.string(from: day))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Picks the most dramatic single-sentence narrative we can
    /// truthfully say about yesterday, in priority order:
    /// distance → focus duration → keystrokes → scrolls. Returns
    /// `nil` when every available metric is below its narrative
    /// floor — a genuinely quiet day shouldn't get a forced
    /// celebration line; the date subtitle still anchors the view.
    static func dramaticOpener(summary: TodaySummary, focus: FocusSegment?) -> String? {
        let library = LandmarkLibrary.standard
        let narrative = NarrativeEngine.standard

        // Distance — most dramatic anchor when present, falls back
        // to "0 mm = fingernail width" only when meters >= 1 so a
        // < 1m day doesn't claim a milestone.
        let meters = summary.totalMouseDistanceMillimeters / 1_000.0
        if meters >= 1 {
            let comparison = library.bestMatch(forMeters: meters)
            return PulseFormat.landmarkComparisonSentence(for: comparison)
        }

        // Focus segment — use the longest stretch's narrative if
        // we have one and it's at least a short film's worth.
        if let focus,
           focus.durationSeconds >= 15 * 60,
           let match = narrative.bestMatch(metric: .focusDurationSeconds, value: Double(focus.durationSeconds)) {
            return PulseFormat.narrativeSentence(for: match)
        }

        // Keystrokes — a short-story-or-larger headline reads
        // celebratory; below that the engine returns `nil` and we
        // fall through.
        if let match = narrative.bestMatch(metric: .keystrokes, value: Double(summary.totalKeyPresses)) {
            return PulseFormat.narrativeSentence(for: match)
        }

        // Scrolls — last fallback before dropping the line
        // entirely. Anchored at "blog post" so a 30-tick day isn't
        // overstated.
        if let match = narrative.bestMatch(metric: .scrollTicks, value: Double(summary.totalScrollTicks)) {
            return PulseFormat.narrativeSentence(for: match)
        }

        return nil
    }

    private static let headerDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate("yyyyMMMdEEE")
        return formatter
    }()
}

/// Stat block inside the briefing window. Pre-A27 this was a flat
/// 5-row list of footnote-sized "label → number" pairs that read like
/// a developer log next to the briefing's celebratory tone — same
/// numbers, no visual lift. The stats now sit in a 2-column grid of
/// little tiles, each with a small uppercase label and a `title3`
/// coral number, so the user reads them as five distinct beats of
/// "yesterday in numbers" instead of as a stat-table.
struct BriefingStatRow: View {

    let summary: TodaySummary

    var body: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]
        VStack(alignment: .leading, spacing: 14) {
            Text("Yesterday in numbers", bundle: .pulse)
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 12) {
                tile("Keystrokes",  PulseFormat.integer(summary.totalKeyPresses))
                tile("Clicks",      PulseFormat.integer(summary.totalMouseClicks))
                tile("Scrolls",     PulseFormat.integer(summary.totalScrollTicks))
                tile("Active time", PulseFormat.duration(seconds: summary.totalActiveSeconds))
                tile("Idle time",   PulseFormat.duration(seconds: summary.totalIdleSeconds))
            }
        }
        .pulseFeaturedCard()
    }

    @ViewBuilder
    private func tile(_ titleKey: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titleKey, bundle: .pulse)
                .font(.caption.weight(.medium))
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.title3, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(PulseDesign.coral)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(PulseDesign.warmGray(0.05))
        )
    }
}

/// One-liner spotlight on the longest focus segment of the day covered
/// by the briefing, styled to echo the Dashboard's `DeepFocusCard`.
struct BriefingFocusRow: View {

    let segment: FocusSegment
    private static let displayNameCache = BundleDisplayNameCache()

    var body: some View {
        let app = Self.displayNameCache.name(for: segment.bundleId)
        let start = PulseFormat.clockTime(segment.startedAt)
        let end = PulseFormat.clockTime(segment.endedAt)
        VStack(alignment: .leading, spacing: 6) {
            Text("Deep focus today", bundle: .pulse)
                .font(PulseDesign.labelFont)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Text(PulseFormat.duration(seconds: segment.durationSeconds))
                .font(PulseDesign.heroSecondaryFont)
                .monospacedDigit()
                .foregroundStyle(PulseDesign.coral)
            Text("\(app) · \(start) – \(end)", bundle: .pulse)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(PulseDesign.cardPadding * 0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PulseDesign.cardCornerRadius)
                .fill(PulseDesign.coral.opacity(0.06))
        )
    }
}

// MARK: - Privacy audit (A22)

/// Owns the latest snapshot of raw writes the Pulse collector has made
/// in the last hour. Reloaded on user demand — this is a verification
/// tool, not a live dashboard; polling would undermine the "here is
/// exactly what was captured" story.
@MainActor
final class PrivacyAuditModel: ObservableObject {

    @Published private(set) var snapshot: PrivacyAuditSnapshot?
    @Published private(set) var errorMessage: String?

    private let store: EventStore?

    init(store: EventStore?) {
        self.store = store
    }

    /// Rebuilds the snapshot from disk. Safe to call repeatedly; the
    /// read transaction is cheap because raw tables are small.
    func reload(now: Date = Date(), windowSeconds: TimeInterval = 3600) async {
        guard let store else {
            errorMessage = String(localized: "Database not available.", bundle: .pulse)
            return
        }
        do {
            let snap = try await Task.detached {
                try store.buildPrivacyAuditSnapshot(
                    now: now,
                    windowSeconds: windowSeconds
                )
            }.value
            self.snapshot = snap
            self.errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Window that lists the raw per-table row counts and the full
/// `system_events` ledger for the last hour. Lets the user verify the
/// `05-privacy.md` claims in-app, not just in a promise file.
struct PrivacyAuditView: View {

    @ObservedObject var model: PrivacyAuditModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if let snap = model.snapshot {
                countsGrid(snap)
                Divider().overlay(PulseDesign.warmGray(0.14))
                systemEventsSection(snap)
            } else if let error = model.errorMessage {
                Text(error)
                    .foregroundStyle(PulseDesign.critical)
            } else {
                HStack {
                    ProgressView()
                    Text("Reading the database…", bundle: .pulse)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Divider().overlay(PulseDesign.warmGray(0.14))
            footer
        }
        .padding(22)
        .background(PulseDesign.surface)
        .frame(minWidth: 560, minHeight: 520)
        .task {
            if model.snapshot == nil { await model.reload() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What Pulse has recorded", bundle: .pulse)
                .font(.system(.title2, design: .rounded, weight: .semibold))
            Text(
                "Every count and row below is read live from Pulse's local data file — this window shows the raw truth, not a summary kept on the side.",
                bundle: .pulse
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private func countsGrid(_ snap: PrivacyAuditSnapshot) -> some View {
        let columns = [
            GridItem(.flexible(), alignment: .leading),
            GridItem(.flexible(), alignment: .trailing)
        ]
        return VStack(alignment: .leading, spacing: 8) {
            Text(PrivacyAuditView.rangeDescription(snap))
                .font(.caption)
                .foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 8) {
                countRow(
                    label: Text("Mouse move samples", bundle: .pulse),
                    value: snap.mouseMoveCount
                )
                countRow(
                    label: Text("Mouse click samples", bundle: .pulse),
                    value: snap.mouseClickCount
                )
                countRow(
                    label: Text("Key press samples", bundle: .pulse),
                    value: snap.keyPressCount
                )
                countRow(
                    label: Text("Key codes stored", bundle: .pulse),
                    value: snap.keyCodesRecorded,
                    highlight: snap.keyCodesRecorded == 0 ? PulseDesign.sage : PulseDesign.amber
                )
            }
            HStack {
                Button {
                    Task { await model.reload() }
                } label: {
                    Text("Reload", bundle: .pulse)
                }
                .buttonStyle(.bordered)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        [PrivacyAuditView.databaseDirectoryURL()]
                    )
                } label: {
                    Text("Show database in Finder", bundle: .pulse)
                }
                .buttonStyle(.bordered)
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func countRow(label: Text, value: Int, highlight: Color? = nil) -> some View {
        label.font(.body)
        Text("\(value)")
            .font(.body.monospacedDigit())
            .foregroundStyle(highlight ?? .primary)
    }

    private func systemEventsSection(_ snap: PrivacyAuditSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("System events (latest first)", bundle: .pulse)
                    .font(PulseDesign.cardTitleFont)
                Spacer()
                Text("\(snap.systemEvents.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if snap.systemEvents.isEmpty {
                // Pre-A26: "No events in this window." Clear to a
                // developer; cryptic for an end user who's never met
                // the term "system event". The new copy explains what
                // the table *would* show (sleep / wake / lid open
                // close / Focus mode flips) and why the window can
                // be empty (you simply haven't done any of those in
                // the past hour) — so the empty state reads as
                // expected behaviour rather than a missing feature.
                Text("No system events in the past hour. This table fills in when your Mac sleeps, wakes, locks, opens or closes the lid, or flips a Focus mode.", bundle: .pulse)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(snap.systemEvents.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(PulseFormat.clockTimeWithSeconds(row.timestamp))
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 68, alignment: .leading)
                                Text(row.category)
                                    .font(.footnote.monospacedDigit())
                                    .frame(width: 144, alignment: .leading)
                                // Payload was `.lineLimit(1) + .middle`,
                                // so longer rows showed mid-string
                                // ellipses ("Focus…enabled") that were
                                // useless to the user — they couldn't
                                // tell what was clipped without
                                // copying the row out. `.lineLimit(2)`
                                // lets the rare long payload wrap to a
                                // second line; `.textSelection(.enabled)`
                                // lets the user grab the literal value
                                // for inspection without bouncing
                                // through the database directly.
                                Text(row.payload ?? "—")
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 1)
                        }
                    }
                    .padding(10)
                }
                .frame(minHeight: 200, maxHeight: 280)
                .background(
                    RoundedRectangle(cornerRadius: PulseDesign.cardCornerRadius * 0.75)
                        .fill(PulseDesign.warmGray(0.06))
                )
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Old footer ("the only potential exception is the
            // future update checker, which will be opt-in") was
            // written before Sparkle landed. Sparkle has been in
            // the build for several releases now and the user
            // should hear the truth, not a stale promise: the only
            // outbound traffic is the GitHub Releases fetch they
            // explicitly trigger via "Check for updates…", and it
            // never happens on its own.
            Text(
                "Pulse runs entirely on your Mac. The only outbound traffic is the GitHub Releases check that runs *only* when you click \"Check for updates…\" — never on a schedule, never in the background.",
                bundle: .pulse
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func rangeDescription(_ snap: PrivacyAuditSnapshot) -> String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate("yyyy-MM-dd HH:mm")
        let start = formatter.string(from: snap.windowStart)
        let end = formatter.string(from: snap.windowEnd)
        let template = NSLocalizedString(
            "privacyAudit.window.template",
            bundle: .pulse,
            value: "Window: %@ → %@",
            comment: "Privacy audit window time range"
        )
        return String(format: template, start, end)
    }

    private static func databaseDirectoryURL() -> URL {
        let fm = FileManager.default
        let support = (try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("Pulse", isDirectory: true)
    }
}

#else

@main
enum PulseApp {
    static func main() {
        print("PulseApp compiled for a non-AppKit platform; app UI is macOS-only.")
    }
}

#endif

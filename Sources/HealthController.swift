import AppKit
import CoreGraphics
import QuartzCore
import UserNotifications

// MARK: - 模型与持久化

enum HealthReminderStyle: String, CaseIterable, Codable {
    case gentle
    case overlay
    case strict

    var localizedTitle: String {
        switch self {
        case .gentle: return L("轻柔提示", "Gentle")
        case .overlay: return L("柔和遮罩", "Soft Overlay")
        case .strict: return L("强约束", "Strict")
        }
    }

    var localizedDetail: String {
        switch self {
        case .gentle: return L("仅通过右上角轻提示和菜单栏状态提醒，不遮挡屏幕。", "Non-blocking toast and menu bar cue only.")
        case .overlay: return L("低对比毛玻璃浮层倒计时（散光友好），支持 Esc / 延后 / 跳过。", "Low-contrast frosted overlay (astigmatism-friendly) with Esc, snooze, or skip.")
        case .strict: return L("浮层前 10 秒锁定跳过且限制延后次数，帮助真正离开座位。", "Delays skip for 10s and caps snoozes to enforce real breaks.")
        }
    }
}

enum HealthBreakKind: Equatable {
    case eye
    case stand

    var title: String {
        switch self {
        case .eye: return L("护眼远眺 · 20-20-20", "Eye Rest · 20-20-20")
        case .stand: return L("起身减压 · 放松坐骨神经", "Stand & Decompress")
        }
    }

    var symbol: String {
        switch self {
        case .eye: return "eye.fill"
        case .stand: return "figure.walk"
        }
    }
}

struct HealthSettings: Codable, Equatable {
    var isEnabled: Bool = true
    var showMenuBarItem: Bool = true
    var eyeIntervalMinutes: Int = 20
    var eyeDurationSeconds: Int = 20
    var standIntervalMinutes: Int = 35
    var standDurationSeconds: Int = 120
    var waterGoalMl: Int = 2000
    var waterCupMl: Int = 250
    var waterReminderMinutes: Int = 50
    var reminderStyle: HealthReminderStyle = .overlay
    var smartPauseEnabled: Bool = true
    var buildBreakEnabled: Bool = true
    var systemNotificationEnabled: Bool = true

    static let eyeIntervalOptions = [15, 20, 30]
    static let standIntervalOptions = [30, 35, 45, 60]
    static let waterGoalOptions = [1500, 2000, 2500]
    static let waterCupOptions = [200, 250, 300]

    private static let key = "developerToolboxHealthSettings"

    init(
        isEnabled: Bool = true,
        showMenuBarItem: Bool = true,
        eyeIntervalMinutes: Int = 20,
        eyeDurationSeconds: Int = 20,
        standIntervalMinutes: Int = 35,
        standDurationSeconds: Int = 120,
        waterGoalMl: Int = 2000,
        waterCupMl: Int = 250,
        waterReminderMinutes: Int = 50,
        reminderStyle: HealthReminderStyle = .overlay,
        smartPauseEnabled: Bool = true,
        buildBreakEnabled: Bool = true,
        systemNotificationEnabled: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.showMenuBarItem = showMenuBarItem
        self.eyeIntervalMinutes = eyeIntervalMinutes
        self.eyeDurationSeconds = eyeDurationSeconds
        self.standIntervalMinutes = standIntervalMinutes
        self.standDurationSeconds = standDurationSeconds
        self.waterGoalMl = waterGoalMl
        self.waterCupMl = waterCupMl
        self.waterReminderMinutes = waterReminderMinutes
        self.reminderStyle = reminderStyle
        self.smartPauseEnabled = smartPauseEnabled
        self.buildBreakEnabled = buildBreakEnabled
        self.systemNotificationEnabled = systemNotificationEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        showMenuBarItem = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarItem) ?? true
        eyeIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .eyeIntervalMinutes) ?? 20
        eyeDurationSeconds = try c.decodeIfPresent(Int.self, forKey: .eyeDurationSeconds) ?? 20
        standIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .standIntervalMinutes) ?? 35
        standDurationSeconds = try c.decodeIfPresent(Int.self, forKey: .standDurationSeconds) ?? 120
        waterGoalMl = try c.decodeIfPresent(Int.self, forKey: .waterGoalMl) ?? 2000
        waterCupMl = try c.decodeIfPresent(Int.self, forKey: .waterCupMl) ?? 250
        waterReminderMinutes = try c.decodeIfPresent(Int.self, forKey: .waterReminderMinutes) ?? 50
        reminderStyle = try c.decodeIfPresent(HealthReminderStyle.self, forKey: .reminderStyle) ?? .overlay
        smartPauseEnabled = try c.decodeIfPresent(Bool.self, forKey: .smartPauseEnabled) ?? true
        buildBreakEnabled = try c.decodeIfPresent(Bool.self, forKey: .buildBreakEnabled) ?? true
        systemNotificationEnabled = try c.decodeIfPresent(Bool.self, forKey: .systemNotificationEnabled) ?? true
    }

    static func load() -> HealthSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(HealthSettings.self, from: data) else {
            return HealthSettings()
        }
        return decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

struct HealthDailyStats: Codable, Equatable {
    var dateKey: String
    var eyeBreaksCompleted: Int = 0
    var standBreaksCompleted: Int = 0
    var waterMl: Int = 0
    var waterCups: Int = 0
    var longestSitMinutes: Int = 0

    private static let key = "developerToolboxHealthDailyStats"
    private static let gregorianCalendar = Calendar(identifier: .gregorian)

    static func todayKey(from date: Date = Date()) -> String {
        let comps = gregorianCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    static func load(for date: Date = Date()) -> HealthDailyStats {
        let today = todayKey(from: date)
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(HealthDailyStats.self, from: data),
              decoded.dateKey == today else {
            return HealthDailyStats(dateKey: today)
        }
        return decoded
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

struct HealthSnapshot {
    let settings: HealthSettings
    let stats: HealthDailyStats
    let isPaused: Bool
    let pauseReason: String?
    let eyeElapsedSeconds: Int
    let eyeRemainingSeconds: Int
    let standElapsedSeconds: Int
    let standRemainingSeconds: Int
    let continuousSitSeconds: Int
    let standSnoozeStreak: Int
    let minutesSinceLastWater: Int
    let activeBreak: HealthBreakKind?
    let activeBreakRemainingSeconds: Int
    let isSittingOverdue: Bool
}

// MARK: - 健康助手控制器

final class HealthController: NSObject, NSMenuDelegate, UNUserNotificationCenterDelegate {
    static let standDecompressionTips: [(zh: String, en: String)] = [
        ("起身缓慢走动 2 分钟，减轻坐骨神经与梨状肌持续受压。", "Walk gently for 2 minutes to relieve pressure on the sciatic nerve."),
        ("靠墙站立 1 分钟，双肩自然下沉，放松下背与骨盆。", "Stand against a wall for 1 minute with relaxed shoulders to ease lower back tension."),
        ("站立轻柔活动髋部与骨盆，避免久坐后突然大幅弯腰。", "Gently mobilize your hips while standing—avoid sudden deep forward bends."),
        ("回座前检查：双脚平放地面、不翘二郎腿、臀部坐满椅面。", "Before sitting back: feet flat on the floor, legs uncrossed, hips back in the chair."),
    ]

    static let eyeComfortTips: [(zh: String, en: String)] = [
        ("眺望 6 米外景物 20 秒，并有意识缓慢完整眨眼 5 次，缓解散光对焦疲劳与干眼。", "Look 20 ft away for 20 seconds and blink slowly 5 times to ease astigmatism strain."),
        ("散光在纯黑高对比界面下更容易出现光晕重影，白天可用 ⇧⌘D 试试浅色或柔和主题。", "High-contrast dark screens can amplify astigmatism halation—try Light mode (⇧⌘D) during the day."),
        ("保持屏幕顶部略低于视线水平，减少眼球暴露面积和泪膜蒸发。", "Keep the top of your screen slightly below eye level to reduce dry eyes."),
    ]

    private(set) var settings: HealthSettings
    private(set) var stats: HealthDailyStats

    private var eyeElapsedSeconds: Int = 0
    private var standElapsedSeconds: Int = 0
    private var continuousSitSeconds: Int = 0
    private var waterElapsedSeconds: Int = 0
    private var eyeSnoozeStreak: Int = 0
    private var standSnoozeStreak: Int = 0

    private var isManuallyPaused = false
    private var pausedUntil: Date?
    private var isSystemAsleep = false
    private var isMeetingDeferred = false
    private var idleAutoResetEyeHandled = false
    private var idleAutoResetStandHandled = false

    private var lastFullscreenCheckDate: Date = .distantPast
    private var cachedFullscreenActive = false

    private var activeBreak: HealthBreakKind?
    private var activeBreakRemainingSeconds: Int = 0
    private var activeBreakTotalSeconds: Int = 0
    private var activeBreakElapsedSeconds: Int = 0
    private var tipCursor: Int = 0

    /// 智能防打扰自然离座阈值：避免看文档/读代码短暂停顿被误判为离座并清零计时。
    static let naturalEyeAwaySeconds: TimeInterval = 60
    static let naturalStandAwaySeconds: TimeInterval = 180

    private var buildStartDate: Date?
    private var didNudgeCurrentBuild = false

    private var tickTimer: Timer?
    private var timerActivity: NSObjectProtocol?
    private var lastTickDate: Date?
    private var healthStatusItem: NSStatusItem?
    private var lastMenuBarSignature: String?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private var overlayWindow: HealthBreakOverlayWindow?
    private var bannerWindow: HealthFloatingBannerWindow?
    private weak var healthPageView: HealthPageView?
    private weak var headerControls: HealthHeaderControls?

    var onOpenHealthPage: (() -> Void)?
    var onSettingsChanged: ((HealthSettings) -> Void)?

    private let isHeadlessTest: Bool

    override init() {
        self.isHeadlessTest = CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--snapshot")
        self.settings = HealthSettings.load()
        self.stats = HealthDailyStats.load()
        super.init()
    }

    deinit {
        stop()
    }

    // MARK: - 生命周期

    func start() {
        guard !isHeadlessTest else { return }
        configureSystemNotifications()
        if settings.systemNotificationEnabled {
            requestSystemNotificationAuthorization()
        }
        installWorkspaceObservers()
        syncTimerAndMenuBar()
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
        lastTickDate = nil
        endTimerActivity()
        dismissOverlay(animated: false)
        dismissBanner(animated: false)
        removeMenuBarItem()
        for observer in [sleepObserver, wakeObserver, resignObserver, activeObserver].compactMap({ $0 }) {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        sleepObserver = nil
        wakeObserver = nil
        resignObserver = nil
        activeObserver = nil
    }

    private func beginTimerActivity() {
        guard timerActivity == nil else { return }
        timerActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Developer Toolbox health reminder timer"
        )
    }

    private func endTimerActivity() {
        if let activity = timerActivity {
            ProcessInfo.processInfo.endActivity(activity)
            timerActivity = nil
        }
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = true
            self?.lastTickDate = nil
            self?.emitSnapshot()
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = false
            self?.resetAfterAway()
            self?.emitSnapshot()
        }
        resignObserver = nc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = true
            self?.lastTickDate = nil
            self?.emitSnapshot()
        }
        activeObserver = nc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = false
            self?.resetAfterAway()
            self?.emitSnapshot()
        }
    }

    private func resetAfterAway() {
        eyeElapsedSeconds = 0
        standElapsedSeconds = 0
        continuousSitSeconds = 0
        eyeSnoozeStreak = 0
        standSnoozeStreak = 0
        lastTickDate = nil
    }

    // MARK: - 视图工厂与按需刷新

    func makeHeaderControls() -> NSView {
        let controls = HealthHeaderControls(
            onQuickWater: { [weak self] in self?.logWater() },
            onTogglePause: { [weak self] in self?.togglePause() }
        )
        headerControls = controls
        controls.apply(snapshot())
        return controls
    }

    func makeContentView() -> NSView {
        let view = HealthPageView(
            snapshot: snapshot(),
            onLogWater: { [weak self] in self?.logWater() },
            onUndoWater: { [weak self] in self?.undoWater() },
            onTriggerEyeBreak: { [weak self] in self?.startBreak(.eye, manual: true) },
            onTriggerStandBreak: { [weak self] in self?.startBreak(.stand, manual: true) },
            onTestNotification: { [weak self] in self?.sendTestSystemNotification() },
            onOpenNotificationSettings: { [weak self] in self?.openSystemNotificationSettings() },
            onUpdateSettings: { [weak self] mutate in self?.updateSettings(mutate) }
        )
        healthPageView = view
        return view
    }

    func refreshUI() {
        emitSnapshot(forceUI: true)
    }

    // MARK: - 状态快照与配置更新

    func snapshot() -> HealthSnapshot {
        let eyeTotal = max(60, settings.eyeIntervalMinutes * 60)
        let standTotal = max(60, settings.standIntervalMinutes * 60)
        let paused = isEffectivelyPaused
        let reason: String? = {
            if !settings.isEnabled { return L("已关闭", "Disabled") }
            if isSystemAsleep { return L("息屏已暂停", "Paused (Display Asleep)") }
            if isManuallyPaused {
                if let until = pausedUntil {
                    let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
                    return L("已暂停 \(mins) 分钟", "Paused (\(mins)m left)")
                }
                return L("已暂停", "Paused")
            }
            if isMeetingDeferred { return L("会议/全屏中已自动顺延", "Deferred (Meeting / Fullscreen)") }
            return nil
        }()

        return HealthSnapshot(
            settings: settings,
            stats: stats,
            isPaused: paused,
            pauseReason: reason,
            eyeElapsedSeconds: eyeElapsedSeconds,
            eyeRemainingSeconds: max(0, eyeTotal - eyeElapsedSeconds),
            standElapsedSeconds: standElapsedSeconds,
            standRemainingSeconds: max(0, standTotal - standElapsedSeconds),
            continuousSitSeconds: continuousSitSeconds,
            standSnoozeStreak: standSnoozeStreak,
            minutesSinceLastWater: waterElapsedSeconds / 60,
            activeBreak: activeBreak,
            activeBreakRemainingSeconds: activeBreakRemainingSeconds,
            isSittingOverdue: continuousSitSeconds >= 60 * 60 || standSnoozeStreak >= 2
        )
    }

    var isEffectivelyPaused: Bool {
        if !settings.isEnabled || isSystemAsleep { return true }
        if isManuallyPaused {
            if let until = pausedUntil, Date() >= until {
                isManuallyPaused = false
                pausedUntil = nil
                return false
            }
            return true
        }
        return false
    }

    func updateSettings(_ mutate: (inout HealthSettings) -> Void) {
        var next = settings
        mutate(&next)
        guard next != settings else { return }
        let enabledChanged = next.isEnabled != settings.isEnabled
        let notifTurnedOn = next.systemNotificationEnabled && !settings.systemNotificationEnabled
        settings = next
        settings.save()
        if enabledChanged && !settings.isEnabled {
            dismissOverlay(animated: true)
            dismissBanner(animated: true)
            activeBreak = nil
        }
        if !settings.smartPauseEnabled {
            isMeetingDeferred = false
        }
        if notifTurnedOn {
            configureSystemNotifications()
            requestSystemNotificationAuthorization()
        }
        syncTimerAndMenuBar()
        emitSnapshot(forceUI: true)
        onSettingsChanged?(settings)
    }

    func togglePause(minutes: Int? = nil) {
        if let minutes {
            isManuallyPaused = true
            pausedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
            ToastCenter.shared.show(
                L("健康提醒已暂停 \(minutes) 分钟", "Wellness paused for \(minutes)m"),
                style: .info
            )
        } else if isManuallyPaused {
            isManuallyPaused = false
            pausedUntil = nil
            ToastCenter.shared.show(L("健康提醒已恢复", "Wellness resumed"), style: .success)
        } else {
            isManuallyPaused = true
            pausedUntil = nil
            ToastCenter.shared.show(L("健康提醒已暂停", "Wellness paused"), style: .info)
        }
        emitSnapshot(forceUI: true)
    }

    // MARK: - 喝水打卡

    func logWater(amountMl: Int? = nil, showFeedback: Bool = true) {
        rolloverIfNeeded()
        let delta = max(50, amountMl ?? settings.waterCupMl)
        stats.waterMl += delta
        stats.waterCups += 1
        stats.save()
        waterElapsedSeconds = 0
        if showFeedback && !isHeadlessTest {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            let reachedGoal = stats.waterMl >= settings.waterGoalMl && (stats.waterMl - delta) < settings.waterGoalMl
            ToastCenter.shared.show(
                reachedGoal ? L("今日喝水目标已达成", "Daily hydration goal reached") : L("已记录喝水 +\(delta) ml", "Logged +\(delta) ml water"),
                detail: L("今日累计 \(stats.waterMl) / \(settings.waterGoalMl) ml（\(stats.waterCups) 杯）", "Today: \(stats.waterMl) / \(settings.waterGoalMl) ml (\(stats.waterCups) cups)"),
                style: .success
            )
        }
        emitSnapshot(forceUI: true)
    }

    func undoWater() {
        rolloverIfNeeded()
        guard stats.waterMl > 0 else { return }
        let delta = min(stats.waterMl, settings.waterCupMl)
        stats.waterMl = max(0, stats.waterMl - delta)
        stats.waterCups = max(0, stats.waterCups - 1)
        stats.save()
        emitSnapshot(forceUI: true)
    }

    // MARK: - 构建间隙微健康联动

    func notifyBuildStarted(name: String, at date: Date = Date()) {
        buildStartDate = date
        didNudgeCurrentBuild = false
    }

    func notifyBuildFinished() {
        buildStartDate = nil
        didNudgeCurrentBuild = false
    }

    // MARK: - 休息触发与结束

    func startBreak(_ kind: HealthBreakKind, manual: Bool = false) {
        rolloverIfNeeded()
        let duration = kind == .eye ? settings.eyeDurationSeconds : settings.standDurationSeconds
        activeBreak = kind
        activeBreakTotalSeconds = duration
        activeBreakRemainingSeconds = duration
        activeBreakElapsedSeconds = 0

        if !manual && settings.reminderStyle == .gentle {
            if kind == .eye {
                let title = L("护眼时间到 · 远眺 20 秒", "Eye rest · Look away for 20s")
                let detail = L("看 6 米外景物并缓慢眨眼几次", "Focus 20 ft away and blink slowly")
                deliverReminderNotification(
                    identifier: "health.eye",
                    categoryIdentifier: Self.eyeCategoryID,
                    title: title,
                    body: detail,
                    fallbackSymbol: "eye.fill",
                    fallbackAccent: NSColor(srgbRed: 48 / 255, green: 158 / 255, blue: 152 / 255, alpha: 1),
                    fallbackActionTitle: L("打开倒计时", "Start Timer"),
                    fallbackAction: { [weak self] in self?.startBreak(.eye, manual: true) },
                    fallbackDuration: 8.0
                )
            } else {
                let tip = currentStandTip()
                let title = L("已连续久坐 \(max(1, continuousSitSeconds / 60)) 分钟，起身走走", "Sitting for \(max(1, continuousSitSeconds / 60))m — stand up")
                deliverReminderNotification(
                    identifier: "health.stand",
                    categoryIdentifier: Self.standCategoryID,
                    title: title,
                    body: tip,
                    fallbackSymbol: "figure.walk",
                    fallbackAccent: NSColor(srgbRed: 214 / 255, green: 138 / 255, blue: 42 / 255, alpha: 1),
                    fallbackActionTitle: L("开始 2 分钟", "Start 2m"),
                    fallbackAction: { [weak self] in self?.startBreak(.stand, manual: true) },
                    fallbackDuration: 10.0
                )
            }
            if kind == .eye {
                eyeElapsedSeconds = 0
                eyeSnoozeStreak = 0
                stats.eyeBreaksCompleted += 1
                stats.save()
            } else {
                standElapsedSeconds = 0
            }
            activeBreak = nil
            emitSnapshot()
            return
        }

        if !manual && settings.systemNotificationEnabled {
            let title = kind == .eye
                ? L("护眼时间到 · 20-20-20", "Eye Rest · 20-20-20")
                : L("起身减压 · 已连坐 \(max(1, continuousSitSeconds / 60)) 分钟", "Stand Break · Sitting \(max(1, continuousSitSeconds / 60))m")
            let body = kind == .eye
                ? L("请远眺 6 米外景物 20 秒，放松双眼焦距。", "Look 20 ft away for 20 seconds to relax eye strain.")
                : L("起身缓慢走动 2 分钟，减轻下背与坐骨神经压力。", "Stand and walk gently for 2 minutes to relieve lower back tension.")
            postSystemNotificationOnly(
                identifier: kind == .eye ? "health.eye.overlay" : "health.stand.overlay",
                categoryIdentifier: kind == .eye ? Self.eyeCategoryID : Self.standCategoryID,
                title: title,
                body: body
            )
        }

        showOverlay(for: kind, duration: duration)
        emitSnapshot()
    }

    func completeActiveBreak() {
        guard let kind = activeBreak else { return }
        rolloverIfNeeded()
        activeBreak = nil
        dismissOverlay(animated: true)

        switch kind {
        case .eye:
            eyeElapsedSeconds = 0
            eyeSnoozeStreak = 0
            stats.eyeBreaksCompleted += 1
            stats.save()
            if !isHeadlessTest {
                ToastCenter.shared.show(L("护眼休息已完成", "Eye rest completed"), style: .success)
            }
        case .stand:
            standElapsedSeconds = 0
            continuousSitSeconds = 0
            standSnoozeStreak = 0
            eyeElapsedSeconds = 0
            eyeSnoozeStreak = 0
            stats.standBreaksCompleted += 1
            stats.save()
            if !isHeadlessTest {
                ToastCenter.shared.show(L("起身减压已完成", "Stand break completed"), style: .success)
            }
        }
        emitSnapshot(forceUI: true)
    }

    func snoozeActiveBreak(minutes: Int = 5) {
        guard let kind = activeBreak else { return }
        activeBreak = nil
        dismissOverlay(animated: true)

        switch kind {
        case .eye:
            let target = max(0, settings.eyeIntervalMinutes * 60 - minutes * 60)
            eyeElapsedSeconds = target
            eyeSnoozeStreak += 1
        case .stand:
            let target = max(0, settings.standIntervalMinutes * 60 - minutes * 60)
            standElapsedSeconds = target
            standSnoozeStreak += 1
        }
        if !isHeadlessTest {
            ToastCenter.shared.show(
                L("已延后 \(minutes) 分钟", "Snoozed for \(minutes)m"),
                detail: (kind == .stand && standSnoozeStreak >= 2) ? L("已连续延后 \(standSnoozeStreak) 次，记得尽快离座活动", "Snoozed \(standSnoozeStreak) times in a row — try to stand soon") : nil,
                style: (kind == .stand && standSnoozeStreak >= 2) ? .warning : .info
            )
        }
        emitSnapshot(forceUI: true)
    }

    func skipActiveBreak() {
        guard let kind = activeBreak else { return }
        activeBreak = nil
        dismissOverlay(animated: true)

        switch kind {
        case .eye:
            eyeElapsedSeconds = 0
            eyeSnoozeStreak += 1
        case .stand:
            standElapsedSeconds = 0
            standSnoozeStreak += 1
        }
        emitSnapshot(forceUI: true)
    }

    // MARK: - 定时心跳与空闲检测

    private func syncTimerAndMenuBar() {
        if settings.isEnabled && !isHeadlessTest {
            beginTimerActivity()
            if tickTimer == nil {
                lastTickDate = Date()
                let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.tick()
                }
                timer.tolerance = 0.25
                RunLoop.main.add(timer, forMode: .common)
                tickTimer = timer
            }
            if settings.showMenuBarItem {
                ensureMenuBarItem()
            } else {
                removeMenuBarItem()
            }
        } else {
            tickTimer?.invalidate()
            tickTimer = nil
            lastTickDate = nil
            endTimerActivity()
            removeMenuBarItem()
        }
    }

    private func tick() {
        let now = Date()
        let deltaSeconds: Int
        if let prev = lastTickDate {
            let rawDelta = now.timeIntervalSince(prev)
            // 防止系统短暂卡顿或 App Nap 节流导致计时严重偏慢，同时截断休眠后的大跳变
            deltaSeconds = max(1, min(60, Int(rawDelta.rounded())))
        } else {
            deltaSeconds = 1
        }
        lastTickDate = now
        rolloverIfNeeded(date: now)

        if let until = pausedUntil, now >= until {
            isManuallyPaused = false
            pausedUntil = nil
        }

        if activeBreak != nil {
            activeBreakElapsedSeconds += deltaSeconds
            activeBreakRemainingSeconds = max(0, activeBreakRemainingSeconds - deltaSeconds)
            let idleNow = currentSystemIdleSeconds()
            overlayWindow?.update(
                remainingSeconds: activeBreakRemainingSeconds,
                totalSeconds: activeBreakTotalSeconds,
                elapsedSeconds: activeBreakElapsedSeconds,
                isUserAway: idleNow >= 5,
                strictMode: settings.reminderStyle == .strict
            )
            if activeBreakRemainingSeconds <= 0 {
                completeActiveBreak()
            } else {
                emitSnapshot()
            }
            return
        }

        guard !isEffectivelyPaused else {
            emitSnapshot()
            return
        }

        let idleSeconds = currentSystemIdleSeconds()
        let meetingOrFullscreen = settings.smartPauseEnabled && checkMeetingOrPresentationActive(now: now)
        processTick(idleSeconds: idleSeconds, isMeetingOrFullscreen: meetingOrFullscreen, now: now, deltaSeconds: deltaSeconds)
    }

    /// 可被单元测试直接调用的纯逻辑步进函数（支持墙钟增量 deltaSeconds）。
    func processTick(idleSeconds: TimeInterval, isMeetingOrFullscreen: Bool, now: Date = Date(), deltaSeconds: Int = 1) {
        rolloverIfNeeded(date: now)
        isMeetingDeferred = isMeetingOrFullscreen
        let step = max(1, deltaSeconds)

        if settings.smartPauseEnabled {
            // 离开键鼠 >= 60 秒才视为自然护眼，避免看代码/文档 20 秒就清零计时
            if idleSeconds >= Self.naturalEyeAwaySeconds {
                if !idleAutoResetEyeHandled {
                    if eyeElapsedSeconds >= 180 {
                        if eyeElapsedSeconds >= max(60, settings.eyeIntervalMinutes * 60 - 180) {
                            stats.eyeBreaksCompleted += 1
                            stats.save()
                        }
                        eyeElapsedSeconds = 0
                        eyeSnoozeStreak = 0
                    }
                    idleAutoResetEyeHandled = true
                }
            } else {
                idleAutoResetEyeHandled = false
            }

            // 离开键鼠 >= 180 秒（3 分钟）才视为自然起身离座
            if idleSeconds >= Self.naturalStandAwaySeconds {
                if !idleAutoResetStandHandled {
                    if standElapsedSeconds >= 600 {
                        stats.standBreaksCompleted += 1
                        stats.save()
                    }
                    standElapsedSeconds = 0
                    continuousSitSeconds = 0
                    standSnoozeStreak = 0
                    idleAutoResetStandHandled = true
                }
                emitSnapshot()
                return
            } else {
                idleAutoResetStandHandled = false
            }
        }

        // 活跃使用中：按真实墙钟增量累计
        eyeElapsedSeconds += step
        standElapsedSeconds += step
        continuousSitSeconds += step
        waterElapsedSeconds += step

        let sitMinutes = continuousSitSeconds / 60
        if sitMinutes > stats.longestSitMinutes {
            stats.longestSitMinutes = sitMinutes
            stats.save()
        }

        // 编译间隙微休息：构建持续 >= 15 秒且距离上次护眼 >= 5 分钟时轻提示
        if settings.buildBreakEnabled, let started = buildStartDate, !didNudgeCurrentBuild,
           now.timeIntervalSince(started) >= 15, eyeElapsedSeconds >= 300 {
            didNudgeCurrentBuild = true
            if !isHeadlessTest {
                deliverReminderNotification(
                    identifier: "health.build.eye",
                    categoryIdentifier: Self.eyeCategoryID,
                    title: L("正在构建 · 顺便护眼 20 秒", "Building · Quick 20s eye rest"),
                    body: L("远眺窗外并完整眨眼几次，减轻散光疲劳", "Look away and blink slowly while the build finishes"),
                    fallbackSymbol: "eye.fill",
                    fallbackAccent: NSColor(srgbRed: 48 / 255, green: 158 / 255, blue: 152 / 255, alpha: 1),
                    fallbackDuration: 6.0
                )
            }
        }

        // 会议或全屏演示时顺延，不打断（仅在开启免打扰规则时生效）
        if settings.smartPauseEnabled && isMeetingOrFullscreen {
            emitSnapshot()
            return
        }

        let standInterval = max(60, settings.standIntervalMinutes * 60)
        let eyeInterval = max(60, settings.eyeIntervalMinutes * 60)
        let waterInterval = max(60, settings.waterReminderMinutes * 60)

        if standElapsedSeconds >= standInterval {
            startBreak(.stand)
            return
        }
        if eyeElapsedSeconds >= eyeInterval {
            startBreak(.eye)
            return
        }
        if waterElapsedSeconds >= waterInterval && stats.waterMl < settings.waterGoalMl {
            waterElapsedSeconds = 0
            if !isHeadlessTest {
                let cupMl = settings.waterCupMl
                deliverReminderNotification(
                    identifier: "health.water",
                    categoryIdentifier: Self.waterCategoryID,
                    title: L("该喝口水了", "Time for a sip of water"),
                    body: L("今日已喝 \(stats.waterMl) / \(settings.waterGoalMl) ml，顺便起身接水活动一下", "Today: \(stats.waterMl) / \(settings.waterGoalMl) ml — great excuse to stand up"),
                    fallbackSymbol: "drop.fill",
                    fallbackAccent: NSColor(srgbRed: 46 / 255, green: 138 / 255, blue: 224 / 255, alpha: 1),
                    fallbackActionTitle: L("喝水 +\(cupMl)ml", "Drink +\(cupMl)ml"),
                    fallbackAction: { [weak self] in self?.logWater() },
                    fallbackDuration: 8.0
                )
            }
        }

        emitSnapshot()
    }

    private func rolloverIfNeeded(date: Date = Date()) {
        let today = HealthDailyStats.todayKey(from: date)
        if stats.dateKey != today {
            stats = HealthDailyStats(dateKey: today)
            stats.save()
            continuousSitSeconds = 0
            eyeSnoozeStreak = 0
            standSnoozeStreak = 0
        }
    }

    private func currentSystemIdleSeconds() -> TimeInterval {
        guard let anyEvent = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
    }

    /// 仅包含纯粹的音视频会议软件，避免日常聊天/文档办公软件（飞书、钉钉、Teams 等）前台时误判拦截提醒。
    private static let meetingBundleIdentifiers: Set<String> = [
        "us.zoom.xos",
        "com.apple.FaceTime",
        "com.tencent.meeting",
        "com.cisco.webexmeetingsapp",
    ]

    private func checkMeetingOrPresentationActive(now: Date) -> Bool {
        // 前台会议软件检测轻量，每秒即可实时判断
        if let front = NSWorkspace.shared.frontmostApplication,
           let bundleID = front.bundleIdentifier,
           Self.meetingBundleIdentifiers.contains(bundleID) {
            return true
        }
        // CGWindowListCopyWindowInfo 走 WindowServer IPC，按 10 秒节流（临近提醒前 3 秒内即时复核）
        let eyeLeft = max(0, settings.eyeIntervalMinutes * 60 - eyeElapsedSeconds)
        let standLeft = max(0, settings.standIntervalMinutes * 60 - standElapsedSeconds)
        let nearBreak = min(eyeLeft, standLeft) <= 3
        if nearBreak || now.timeIntervalSince(lastFullscreenCheckDate) >= 10 {
            lastFullscreenCheckDate = now
            cachedFullscreenActive = Self.isOtherAppFullscreen()
        }
        return cachedFullscreenActive
    }

    /// 仅检查当前前台应用是否真正处于原生全屏（覆盖菜单栏），避免壁纸工具/普通最大化窗口误判。
    private static func isOtherAppFullscreen() -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let frontPID = frontApp.processIdentifier
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard frontPID != selfPID else { return false }
        let ignoredOwners: Set<String> = ["Finder", "Window Server", "Dock"]
        if let name = frontApp.localizedName, ignoredOwners.contains(name) { return false }

        guard let options = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              !NSScreen.screens.isEmpty else {
            return false
        }
        let screenSizes = NSScreen.screens.map(\.frame.size)
        for info in options {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == frontPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else { continue }
            // 原生全屏窗口会覆盖菜单栏（CG 坐标系下贴近屏幕顶边且完整占满该屏宽高）
            let matchesAnyScreen = screenSizes.contains { size in
                abs(rect.width - size.width) < 2 && abs(rect.height - size.height) < 2
            }
            if matchesAnyScreen {
                return true
            }
        }
        return false
    }

    // MARK: - 遮罩窗口管理

    private func currentStandTip() -> String {
        let pair = Self.standDecompressionTips[tipCursor % Self.standDecompressionTips.count]
        tipCursor += 1
        return L(pair.zh, pair.en)
    }

    private func currentEyeTip() -> String {
        let pair = Self.eyeComfortTips[tipCursor % Self.eyeComfortTips.count]
        tipCursor += 1
        return L(pair.zh, pair.en)
    }

    private func showOverlay(for kind: HealthBreakKind, duration: Int) {
        guard !isHeadlessTest else { return }
        dismissOverlay(animated: false)
        let tip = kind == .eye ? currentEyeTip() : currentStandTip()
        let streak = kind == .eye ? eyeSnoozeStreak : standSnoozeStreak
        let allowSnooze = settings.reminderStyle != .strict || streak < 1
        let panel = HealthBreakOverlayWindow(
            kind: kind,
            tip: tip,
            totalSeconds: duration,
            waterCupMl: settings.waterCupMl,
            strictMode: settings.reminderStyle == .strict,
            allowSnooze: allowSnooze,
            onSnooze: { [weak self] in self?.snoozeActiveBreak(minutes: 5) },
            onSkip: { [weak self] in self?.skipActiveBreak() },
            onDrinkWater: { [weak self] in self?.logWater() }
        )
        overlayWindow = panel
        panel.presentAnimated()
    }

    private func dismissOverlay(animated: Bool) {
        guard let panel = overlayWindow else { return }
        overlayWindow = nil
        panel.dismiss(animated: animated)
    }

    private func playFallbackAlertSound() {
        guard !isHeadlessTest else { return }
        if let sound = NSSound(named: NSSound.Name("Glass")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    /// 不依赖主窗口可见性的顶层悬浮提醒横幅，解决主窗口关闭/后台或系统通知不可见时提醒静默丢失的问题。
    private func presentReminderBanner(
        symbol: String,
        accent: NSColor,
        title: String,
        detail: String?,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        duration: TimeInterval = 7.0,
        playSound: Bool = true
    ) {
        guard !isHeadlessTest else { return }
        dismissBanner(animated: false)
        if playSound {
            playFallbackAlertSound()
        }
        let banner = HealthFloatingBannerWindow(
            symbol: symbol,
            accent: accent,
            title: title,
            detail: detail,
            actionTitle: actionTitle,
            onAction: { [weak self] in
                self?.dismissBanner(animated: true)
                onAction?()
            },
            onDismiss: { [weak self] in
                self?.dismissBanner(animated: true)
            }
        )
        bannerWindow = banner
        banner.presentAnimated(autoDismissAfter: duration)
    }

    private func dismissBanner(animated: Bool) {
        guard let banner = bannerWindow else { return }
        bannerWindow = nil
        banner.dismiss(animated: animated)
    }

    // MARK: - macOS 系统通知（UserNotifications）

    private static let eyeCategoryID = "HEALTH_EYE_REMINDER"
    private static let standCategoryID = "HEALTH_STAND_REMINDER"
    private static let waterCategoryID = "HEALTH_WATER_REMINDER"

    private static let actionStartEye = "ACTION_START_EYE"
    private static let actionStartStand = "ACTION_START_STAND"
    private static let actionDrinkWater = "ACTION_DRINK_WATER"
    private static let actionSnoozeEye = "ACTION_SNOOZE_EYE"
    private static let actionSnoozeStand = "ACTION_SNOOZE_STAND"

    private var canUseUserNotifications: Bool {
        !isHeadlessTest
            && Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
    }

    private func configureSystemNotifications() {
        guard canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let startEye = UNNotificationAction(identifier: Self.actionStartEye, title: L("立即护眼 20 秒", "Start 20s Eye Rest"), options: [.foreground])
        let snoozeEye = UNNotificationAction(identifier: Self.actionSnoozeEye, title: L("延后 5 分钟", "Snooze 5m"), options: [])
        let eyeCategory = UNNotificationCategory(identifier: Self.eyeCategoryID, actions: [startEye, snoozeEye], intentIdentifiers: [], options: [])

        let startStand = UNNotificationAction(identifier: Self.actionStartStand, title: L("立即起身 2 分钟", "Start 2m Stand Break"), options: [.foreground])
        let drinkWater = UNNotificationAction(identifier: Self.actionDrinkWater, title: L("喝水打卡", "Log Water"), options: [])
        let snoozeStand = UNNotificationAction(identifier: Self.actionSnoozeStand, title: L("延后 5 分钟", "Snooze 5m"), options: [])
        let standCategory = UNNotificationCategory(identifier: Self.standCategoryID, actions: [startStand, drinkWater, snoozeStand], intentIdentifiers: [], options: [])

        let waterCategory = UNNotificationCategory(identifier: Self.waterCategoryID, actions: [drinkWater], intentIdentifiers: [], options: [])
        center.setNotificationCategories([eyeCategory, standCategory, waterCategory])
    }

    func requestSystemNotificationAuthorization(completion: ((Bool) -> Void)? = nil) {
        guard canUseUserNotifications else {
            completion?(false)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                completion?(granted)
            }
        }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func sendTestSystemNotification() {
        guard !isHeadlessTest else { return }
        configureSystemNotifications()
        let testTitle = L("健康提醒已就绪", "Wellness Notifications Ready")
        let testBody = L("之后护眼、起身和喝水都会通过 macOS 系统通知提醒你。", "Eye rest, stand breaks, and hydration alerts will arrive as macOS notifications.")
        guard canUseUserNotifications else {
            presentReminderBanner(
                symbol: "bell.badge.fill",
                accent: UI.workbenchAccent,
                title: L("健康提醒测试", "Wellness Reminder Test"),
                detail: L("当前以非 .app 模式运行，已使用顶层悬浮横幅展示。", "Running outside .app bundle; showing floating banner fallback."),
                duration: 5.0
            )
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] notifSettings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch notifSettings.authorizationStatus {
                case .authorized, .provisional:
                    if notifSettings.alertStyle == .none {
                        self.presentReminderBanner(
                            symbol: "bell.badge.fill",
                            accent: UI.workbenchAccent,
                            title: testTitle,
                            detail: L("系统通知样式当前为「无」，已自动降级为顶层悬浮横幅。", "macOS alert style is set to None; showing floating banner fallback."),
                            duration: 6.0
                        )
                        ToastCenter.shared.show(
                            L("系统通知横幅样式为「无」", "System notification style is None"),
                            detail: L("请在系统设置 → 通知中将「开发工具箱」改为横幅或提醒", "Set Developer Toolbox alerts to Banners or Alerts in System Settings"),
                            style: .warning,
                            duration: 6.0
                        )
                        self.openSystemNotificationSettings()
                        return
                    }
                    self.postSystemNotificationRequest(
                        identifier: "health.test.\(Int(Date().timeIntervalSince1970))",
                        categoryIdentifier: Self.waterCategoryID,
                        title: testTitle,
                        body: testBody
                    ) { [weak self] error in
                        guard let self else { return }
                        if let error {
                            self.presentReminderBanner(
                                symbol: "bell.badge.fill",
                                accent: UI.workbenchAccent,
                                title: testTitle,
                                detail: L("系统通知投递失败，已自动降级为悬浮横幅（\(error.localizedDescription)）", "System notification failed; showing banner fallback (\(error.localizedDescription))"),
                                duration: 6.0
                            )
                            ToastCenter.shared.show(
                                L("系统通知投递失败，已降级为悬浮横幅", "System notification failed; fell back to banner"),
                                detail: error.localizedDescription,
                                style: .warning,
                                duration: 5.0
                            )
                        } else {
                            ToastCenter.shared.show(
                                L("已发送测试系统通知", "Test system notification sent"),
                                detail: L("若开启专注模式，可在右上角通知中心查看", "If Focus mode is on, check Notification Center at the top-right"),
                                style: .success
                            )
                        }
                    }
                case .notDetermined:
                    self.requestSystemNotificationAuthorization { granted in
                        if granted {
                            self.sendTestSystemNotification()
                        } else {
                            self.presentReminderBanner(
                                symbol: "bell.badge.fill",
                                accent: UI.workbenchAccent,
                                title: testTitle,
                                detail: L("未授予系统通知权限，将使用顶层悬浮横幅提醒。", "Notification permission denied; using floating banner fallback."),
                                duration: 6.0
                            )
                            ToastCenter.shared.show(
                                L("未授予系统通知权限", "Notification permission not granted"),
                                detail: L("请在系统设置 → 通知中允许「开发工具箱」", "Allow Developer Toolbox in System Settings → Notifications"),
                                style: .warning,
                                duration: 5.0
                            )
                        }
                    }
                case .denied:
                    self.presentReminderBanner(
                        symbol: "bell.badge.fill",
                        accent: UI.workbenchAccent,
                        title: testTitle,
                        detail: L("macOS 已关闭通知权限，当前由顶层悬浮横幅兜底提醒。", "macOS notifications are disabled; floating banner fallback is active."),
                        duration: 6.0
                    )
                    ToastCenter.shared.show(
                        L("macOS 已关闭开发工具箱的通知权限", "macOS notifications are disabled"),
                        detail: L("点击「系统通知设置」开启横幅与提示音", "Open System Notification Settings to enable banners & sound"),
                        style: .warning,
                        duration: 5.0
                    )
                    self.openSystemNotificationSettings()
                @unknown default:
                    break
                }
            }
        }
    }

    private func deliverReminderNotification(
        identifier: String,
        categoryIdentifier: String,
        title: String,
        body: String,
        fallbackSymbol: String,
        fallbackAccent: NSColor,
        fallbackActionTitle: String? = nil,
        fallbackAction: (() -> Void)? = nil,
        fallbackDuration: TimeInterval = 8.0
    ) {
        let showFallback = { [weak self] in
            self?.presentReminderBanner(
                symbol: fallbackSymbol,
                accent: fallbackAccent,
                title: title,
                detail: body,
                actionTitle: fallbackActionTitle,
                onAction: fallbackAction,
                duration: fallbackDuration
            )
        }
        guard settings.systemNotificationEnabled, canUseUserNotifications else {
            showFallback()
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] notifSettings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch notifSettings.authorizationStatus {
                case .authorized, .provisional:
                    // 若系统设置里通知横幅样式被设为「无」，直接降级到顶层悬浮横幅 + 提示音，避免静默漏报
                    guard notifSettings.alertStyle != .none else {
                        showFallback()
                        return
                    }
                    self.postSystemNotificationRequest(
                        identifier: "\(identifier).\(Int(Date().timeIntervalSince1970))",
                        categoryIdentifier: categoryIdentifier,
                        title: title,
                        body: body
                    ) { error in
                        if error != nil {
                            showFallback()
                        }
                    }
                case .notDetermined:
                    self.requestSystemNotificationAuthorization { granted in
                        if granted {
                            self.postSystemNotificationRequest(
                                identifier: "\(identifier).\(Int(Date().timeIntervalSince1970))",
                                categoryIdentifier: categoryIdentifier,
                                title: title,
                                body: body
                            ) { error in
                                if error != nil {
                                    showFallback()
                                }
                            }
                        } else {
                            showFallback()
                        }
                    }
                default:
                    showFallback()
                }
            }
        }
    }

    private func postSystemNotificationOnly(identifier: String, categoryIdentifier: String, title: String, body: String) {
        guard settings.systemNotificationEnabled, canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] notifSettings in
            DispatchQueue.main.async {
                guard let self else { return }
                if (notifSettings.authorizationStatus == .authorized || notifSettings.authorizationStatus == .provisional),
                   notifSettings.alertStyle != .none {
                    self.postSystemNotificationRequest(
                        identifier: "\(identifier).\(Int(Date().timeIntervalSince1970))",
                        categoryIdentifier: categoryIdentifier,
                        title: title,
                        body: body
                    )
                }
            }
        }
    }

    private func postSystemNotificationRequest(
        identifier: String,
        categoryIdentifier: String,
        title: String,
        body: String,
        completion: ((Error?) -> Void)? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier
        if #available(macOS 12.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            DispatchQueue.main.async {
                completion?(error)
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            switch response.actionIdentifier {
            case Self.actionStartEye:
                if self.activeBreak != .eye {
                    self.startBreak(.eye, manual: true)
                }
            case Self.actionStartStand:
                if self.activeBreak != .stand {
                    self.startBreak(.stand, manual: true)
                }
            case Self.actionDrinkWater:
                self.logWater()
            case Self.actionSnoozeEye:
                if self.activeBreak == .eye {
                    self.snoozeActiveBreak(minutes: 5)
                } else {
                    self.eyeElapsedSeconds = max(0, self.settings.eyeIntervalMinutes * 60 - 5 * 60)
                    self.eyeSnoozeStreak += 1
                    self.emitSnapshot(forceUI: true)
                }
            case Self.actionSnoozeStand:
                if self.activeBreak == .stand {
                    self.snoozeActiveBreak(minutes: 5)
                } else {
                    self.standElapsedSeconds = max(0, self.settings.standIntervalMinutes * 60 - 5 * 60)
                    self.standSnoozeStreak += 1
                    self.emitSnapshot(forceUI: true)
                }
            case UNNotificationDefaultActionIdentifier:
                self.onOpenHealthPage?()
            default:
                break
            }
            completionHandler()
        }
    }

    // MARK: - 菜单栏快捷入口（按需构建菜单 + 状态变更去重）

    private func ensureMenuBarItem() {
        if healthStatusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            item.menu = menu
            healthStatusItem = item
            lastMenuBarSignature = nil
        }
        updateMenuBarButton(snapshot())
    }

    private func removeMenuBarItem() {
        if let item = healthStatusItem {
            NSStatusBar.system.removeStatusItem(item)
            healthStatusItem = nil
            lastMenuBarSignature = nil
        }
    }

    private func updateMenuBarButton(_ snap: HealthSnapshot) {
        guard let button = healthStatusItem?.button else { return }
        let symbolName: String
        if snap.isPaused {
            symbolName = "heart"
        } else if snap.activeBreak != nil {
            symbolName = snap.activeBreak == .eye ? "eye.fill" : "figure.walk"
        } else if snap.isSittingOverdue {
            symbolName = "figure.stand"
        } else {
            symbolName = "heart.fill"
        }

        let titleText: String
        if snap.isPaused {
            titleText = ""
        } else if snap.activeBreak != nil {
            titleText = " " + Self.formatClock(snap.activeBreakRemainingSeconds)
        } else {
            let nextSec = min(snap.eyeRemainingSeconds, snap.standRemainingSeconds)
            let mins = max(1, Int(ceil(Double(nextSec) / 60.0)))
            titleText = " \(mins)m"
        }

        let signature = "\(symbolName)|\(snap.isSittingOverdue)|\(titleText)|\(snap.stats.waterMl)|\(snap.pauseReason ?? "")"
        guard signature != lastMenuBarSignature else { return }
        lastMenuBarSignature = signature

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: L("健康助手", "Wellness"))
        image?.isTemplate = !snap.isSittingOverdue
        button.image = image
        button.contentTintColor = snap.isSittingOverdue ? .systemOrange : nil
        button.imagePosition = .imageLeading
        button.title = titleText
        if let reason = snap.pauseReason {
            button.toolTip = L(
                "健康助手 · \(reason) · 喝水 \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml",
                "Wellness · \(reason) · Water \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml"
            )
        } else {
            button.toolTip = L(
                "健康助手 · 喝水 \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml",
                "Wellness · Water \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml"
            )
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let snap = snapshot()
        menu.removeAllItems()

        let statusLine = snap.pauseReason ?? L(
            "护眼 \(Self.formatClock(snap.eyeRemainingSeconds)) · 起身 \(Self.formatClock(snap.standRemainingSeconds))",
            "Eye \(Self.formatClock(snap.eyeRemainingSeconds)) · Stand \(Self.formatClock(snap.standRemainingSeconds))"
        )
        let headerItem = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let waterInfo = NSMenuItem(
            title: L("今日喝水：\(snap.stats.waterMl) / \(snap.settings.waterGoalMl) ml（\(snap.stats.waterCups) 杯）",
                     "Hydration: \(snap.stats.waterMl) / \(snap.settings.waterGoalMl) ml (\(snap.stats.waterCups) cups)"),
            action: nil,
            keyEquivalent: ""
        )
        waterInfo.isEnabled = false
        menu.addItem(waterInfo)
        menu.addItem(.separator())

        let drinkItem = NSMenuItem(
            title: L("喝水 +\(snap.settings.waterCupMl) ml", "Log Water +\(snap.settings.waterCupMl) ml"),
            action: #selector(menuLogWater),
            keyEquivalent: ""
        )
        drinkItem.target = self
        menu.addItem(drinkItem)

        let eyeItem = NSMenuItem(
            title: L("立即护眼远眺 (\(snap.settings.eyeDurationSeconds) 秒)", "Start Eye Rest (\(snap.settings.eyeDurationSeconds)s)"),
            action: #selector(menuTriggerEyeBreak),
            keyEquivalent: ""
        )
        eyeItem.target = self
        menu.addItem(eyeItem)

        let standItem = NSMenuItem(
            title: L("立即起身减压", "Start Stand Break"),
            action: #selector(menuTriggerStandBreak),
            keyEquivalent: ""
        )
        standItem.target = self
        menu.addItem(standItem)

        menu.addItem(.separator())
        if snap.isPaused {
            let resumeItem = NSMenuItem(title: L("恢复健康提醒", "Resume Reminders"), action: #selector(menuTogglePause), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)
        } else {
            let pause30 = NSMenuItem(title: L("暂停 30 分钟", "Pause for 30m"), action: #selector(menuPause30), keyEquivalent: "")
            pause30.target = self
            menu.addItem(pause30)
            let pause60 = NSMenuItem(title: L("暂停 1 小时", "Pause for 1h"), action: #selector(menuPause60), keyEquivalent: "")
            pause60.target = self
            menu.addItem(pause60)
        }

        menu.addItem(.separator())
        let openItem = NSMenuItem(title: L("打开健康助手…", "Open Wellness…"), action: #selector(menuOpenHealthPage), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
    }

    @objc private func menuLogWater() { logWater() }
    @objc private func menuTriggerEyeBreak() { startBreak(.eye, manual: true) }
    @objc private func menuTriggerStandBreak() { startBreak(.stand, manual: true) }
    @objc private func menuTogglePause() { togglePause() }
    @objc private func menuPause30() { togglePause(minutes: 30) }
    @objc private func menuPause60() { togglePause(minutes: 60) }
    @objc private func menuOpenHealthPage() { onOpenHealthPage?() }

    // MARK: - 刷新界面

    private func emitSnapshot(forceUI: Bool = false) {
        let isPageVisible = healthPageView?.window?.isVisible == true
            && healthPageView?.isHiddenOrHasHiddenAncestor == false
        let needsMenuBar = healthStatusItem != nil
        guard forceUI || isPageVisible || needsMenuBar else { return }
        let snap = snapshot()
        if forceUI || isPageVisible {
            healthPageView?.apply(snap)
            headerControls?.apply(snap)
        }
        if needsMenuBar {
            updateMenuBarButton(snap)
        }
    }

    static func formatClock(_ seconds: Int) -> String {
        let safe = max(0, seconds)
        let mins = safe / 60
        let secs = safe % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    // MARK: - 自检辅助

    static func runUnitSelfTest() -> Bool {
        let controller = HealthController()
        let savedSettings = HealthSettings.load()
        let savedStats = HealthDailyStats.load()
        defer {
            savedSettings.save()
            savedStats.save()
        }

        controller.settings = HealthSettings(
            isEnabled: true,
            showMenuBarItem: false,
            eyeIntervalMinutes: 20,
            eyeDurationSeconds: 20,
            standIntervalMinutes: 35,
            standDurationSeconds: 120,
            waterGoalMl: 2000,
            waterCupMl: 250,
            waterReminderMinutes: 50,
            reminderStyle: .overlay,
            smartPauseEnabled: true,
            buildBreakEnabled: true
        )
        let day1 = Date(timeIntervalSince1970: 1_760_000_000)
        let day2 = day1.addingTimeInterval(86_400)
        controller.stats = HealthDailyStats(dateKey: HealthDailyStats.todayKey(from: day1))

        // 1. 喝水记录与撤销
        controller.logWater(amountMl: 250, showFeedback: false)
        guard controller.stats.waterMl == 250, controller.stats.waterCups == 1 else { return false }
        controller.undoWater()
        guard controller.stats.waterMl == 0, controller.stats.waterCups == 0 else { return false }

        // 2. 短暂阅读（空闲 25 秒）不会误清零护眼计时；离开 >= 60 秒重置护眼；离开 >= 180 秒计入起身减压
        controller.eyeElapsedSeconds = 400
        controller.processTick(idleSeconds: 25, isMeetingOrFullscreen: false, now: day1, deltaSeconds: 10)
        guard controller.eyeElapsedSeconds == 410 else { return false }

        controller.processTick(idleSeconds: 65, isMeetingOrFullscreen: false, now: day1)
        guard controller.eyeElapsedSeconds == 1 else { return false }

        controller.standElapsedSeconds = 720
        controller.continuousSitSeconds = 720
        controller.processTick(idleSeconds: 185, isMeetingOrFullscreen: false, now: day1)
        guard controller.stats.standBreaksCompleted == 1,
              controller.continuousSitSeconds == 0,
              controller.standElapsedSeconds == 0 else { return false }

        // 3. 会议/全屏防打扰：到达阈值时不弹出休息遮罩
        controller.eyeElapsedSeconds = 20 * 60
        controller.processTick(idleSeconds: 0, isMeetingOrFullscreen: true, now: day1)
        guard controller.activeBreak == nil, controller.isMeetingDeferred else { return false }

        // 4. 编译间隙护眼微提醒：单次构建满 15 秒且距上次护眼 >= 5 分钟触发且仅触发一次
        controller.eyeElapsedSeconds = 300
        controller.notifyBuildStarted(name: "Android Debug", at: day1)
        controller.processTick(idleSeconds: 0, isMeetingOrFullscreen: false, now: day1.addingTimeInterval(16))
        guard controller.didNudgeCurrentBuild else { return false }
        controller.notifyBuildFinished()
        guard !controller.didNudgeCurrentBuild, controller.buildStartDate == nil else { return false }

        // 5. 连续延后 2 次触发久坐预警，完成后重置
        controller.startBreak(.stand, manual: true)
        controller.snoozeActiveBreak(minutes: 5)
        controller.startBreak(.stand, manual: true)
        controller.snoozeActiveBreak(minutes: 5)
        guard controller.snapshot().standSnoozeStreak == 2,
              controller.snapshot().isSittingOverdue else { return false }

        controller.startBreak(.stand, manual: true)
        controller.completeActiveBreak()
        guard controller.snapshot().standSnoozeStreak == 0,
              controller.stats.standBreaksCompleted == 2 else { return false }

        // 6. 跨日自动清零统计
        controller.stats.waterMl = 500
        controller.processTick(idleSeconds: 0, isMeetingOrFullscreen: false, now: day2)
        guard controller.stats.dateKey == HealthDailyStats.todayKey(from: day2),
              controller.stats.waterMl == 0,
              controller.stats.standBreaksCompleted == 0 else { return false }

        // 7. 忽略免打扰规则时：即使空闲/会议/全屏也不重置、不顺延，照常触发提醒
        controller.settings.smartPauseEnabled = false
        controller.eyeElapsedSeconds = 20 * 60 - 1
        controller.processTick(idleSeconds: 200, isMeetingOrFullscreen: true, now: day2)
        guard controller.activeBreak == .eye else { return false }
        controller.skipActiveBreak()

        // 8. 旧版配置 JSON 向后兼容（缺省 systemNotificationEnabled 默认为 true）
        let legacyJSON = #"{"isEnabled":true,"showMenuBarItem":true,"eyeIntervalMinutes":20,"eyeDurationSeconds":20,"standIntervalMinutes":35,"standDurationSeconds":120,"waterGoalMl":2000,"waterCupMl":250,"waterReminderMinutes":50,"reminderStyle":"overlay","smartPauseEnabled":true,"buildBreakEnabled":true}"#
        guard let decoded = try? JSONDecoder().decode(HealthSettings.self, from: Data(legacyJSON.utf8)),
              decoded.systemNotificationEnabled else { return false }

        return formatClock(125) == "02:05"
    }
}

// MARK: - 散光友好低对比柔暗休息浮层

private final class HealthBreakOverlayWindow: NSPanel {
    private let ringView: HealthProgressRingView
    private let countdownLabel: NSTextField
    private let awayHintLabel: NSTextField
    private let defaultAwayHint: String
    private let skipButton: ActionButton
    private var waterButton: ActionButton?
    private let cardContainer = NSView()
    private let onSkipHandler: () -> Void
    private var keyMonitor: Any?

    init(
        kind: HealthBreakKind,
        tip: String,
        totalSeconds: Int,
        waterCupMl: Int,
        strictMode: Bool,
        allowSnooze: Bool,
        onSnooze: @escaping () -> Void,
        onSkip: @escaping () -> Void,
        onDrinkWater: @escaping () -> Void
    ) {
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let accent: NSColor = kind == .eye
            ? NSColor(srgbRed: 96 / 255, green: 178 / 255, blue: 168 / 255, alpha: 1)
            : NSColor(srgbRed: 224 / 255, green: 164 / 255, blue: 92 / 255, alpha: 1)

        self.onSkipHandler = onSkip
        self.ringView = HealthProgressRingView(size: 132, lineWidth: 9, accent: accent)
        self.countdownLabel = NSTextField(labelWithString: HealthController.formatClock(totalSeconds))
        self.defaultAwayHint = kind == .stand
            ? L("离开键鼠自动计入有效起身，无需手动点击完成", "Step away from keyboard/mouse — completes automatically")
            : L("放松双眼焦距，倒计时结束后自动回到工作", "Relax your eye focus — returns automatically when done")
        self.awayHintLabel = UI.label(defaultAwayHint, size: 12, color: NSColor(white: 0.78, alpha: 1))
        self.skipButton = ActionButton(L("跳过", "Skip"), handler: onSkip)

        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false

        let root = NSView(frame: NSRect(origin: .zero, size: screenFrame.size))
        root.wantsLayer = true
        // 低对比柔暗冷灰底色（避免纯黑死黑或刺眼纯白，对散光更友好）
        root.layer?.backgroundColor = NSColor(srgbRed: 24 / 255, green: 28 / 255, blue: 34 / 255, alpha: 0.78).cgColor

        let blur = NSVisualEffectView(frame: root.bounds)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 0.98 : 0.88
        blur.autoresizingMask = [.width, .height]
        root.addSubview(blur)

        cardContainer.wantsLayer = true
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.layer?.cornerRadius = 18
        cardContainer.layer?.cornerCurve = .continuous
        cardContainer.layer?.backgroundColor = NSColor(srgbRed: 34 / 255, green: 40 / 255, blue: 48 / 255, alpha: 0.94).cgColor
        cardContainer.layer?.borderWidth = 1
        cardContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        cardContainer.layer?.shadowColor = NSColor.black.cgColor
        cardContainer.layer?.shadowOpacity = 0.28
        cardContainer.layer?.shadowRadius = 24
        cardContainer.layer?.shadowOffset = CGSize(width: 0, height: -8)

        let badge = IconBadge(symbol: kind.symbol, tint: accent, size: 36, solid: false)
        let titleLabel = UI.label(kind.title, size: 22, weight: .semibold, color: NSColor(white: 0.94, alpha: 1))

        countdownLabel.font = .monospacedDigitSystemFont(ofSize: 32, weight: .semibold)
        countdownLabel.textColor = NSColor(white: 0.94, alpha: 1)
        countdownLabel.alignment = .center
        countdownLabel.translatesAutoresizingMaskIntoConstraints = false
        ringView.addSubview(countdownLabel)
        NSLayoutConstraint.activate([
            countdownLabel.centerXAnchor.constraint(equalTo: ringView.centerXAnchor),
            countdownLabel.centerYAnchor.constraint(equalTo: ringView.centerYAnchor),
        ])
        ringView.setProgress(0, animated: false)

        let tipLabel = NSTextField(wrappingLabelWithString: tip)
        tipLabel.font = .systemFont(ofSize: 15, weight: .medium)
        tipLabel.textColor = NSColor(white: 0.88, alpha: 1)
        tipLabel.alignment = .center
        tipLabel.maximumNumberOfLines = 3
        tipLabel.preferredMaxLayoutWidth = 420

        awayHintLabel.alignment = .center

        var actionButtons: [NSView] = []
        if kind == .stand {
            let waterBtn = ActionButton(L("顺便喝水 +\(waterCupMl)ml", "Drink +\(waterCupMl)ml"), symbol: "drop.fill", style: .prominent) { [weak self] in
                onDrinkWater()
                self?.waterButton?.title = L("已记录 +\(waterCupMl)ml", "Logged +\(waterCupMl)ml")
                self?.waterButton?.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            }
            waterButton = waterBtn
            actionButtons.append(waterBtn)
        }
        if allowSnooze {
            let snoozeButton = ActionButton(L("延后 5 分钟", "Snooze 5m"), symbol: "clock.arrow.circlepath", handler: onSnooze)
            actionButtons.append(snoozeButton)
        }
        skipButton.isEnabled = !strictMode
        if strictMode {
            skipButton.title = L("跳过 (10s)", "Skip (10s)")
        }
        actionButtons.append(skipButton)

        let actionsRow = UI.hstack(actionButtons, spacing: 10)

        let stack = UI.vstack([badge, titleLabel, ringView, tipLabel, awayHintLabel, actionsRow], spacing: 16, alignment: .centerX)
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 32, bottom: 26, right: 32)
        stack.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(stack)
        root.addSubview(cardContainer)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),
            cardContainer.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            cardContainer.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            cardContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 500),
            cardContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
        ])

        contentView = root
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        removeKeyMonitor()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53 else { return event } // Esc
            if self.skipButton.isEnabled {
                self.onSkipHandler()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    func update(remainingSeconds: Int, totalSeconds: Int, elapsedSeconds: Int, isUserAway: Bool, strictMode: Bool) {
        countdownLabel.stringValue = HealthController.formatClock(remainingSeconds)
        let progress = totalSeconds > 0 ? CGFloat(totalSeconds - remainingSeconds) / CGFloat(totalSeconds) : 1
        ringView.setProgress(progress, animated: true)

        if isUserAway {
            awayHintLabel.stringValue = L("检测到你已离座，正在平稳计时…", "Stepped away detected — great break in progress…")
            awayHintLabel.textColor = NSColor(srgbRed: 120 / 255, green: 214 / 255, blue: 158 / 255, alpha: 1)
        } else {
            awayHintLabel.stringValue = defaultAwayHint
            awayHintLabel.textColor = NSColor(white: 0.78, alpha: 1)
        }

        if strictMode {
            let lockLeft = max(0, 10 - elapsedSeconds)
            if lockLeft > 0 {
                skipButton.isEnabled = false
                skipButton.title = L("跳过 (\(lockLeft)s)", "Skip (\(lockLeft)s)")
            } else {
                skipButton.isEnabled = true
                skipButton.title = L("跳过", "Skip")
            }
        }
    }

    func presentAnimated() {
        installKeyMonitor()
        alphaValue = 0
        orderFrontRegardless()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 1
            return
        }

        cardContainer.layoutSubtreeIfNeeded()
        if let layer = cardContainer.layer {
            let scale = CASpringAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.94
            scale.toValue = 1.0
            scale.mass = 0.85
            scale.stiffness = 320
            scale.damping = 26
            scale.duration = scale.settlingDuration
            layer.add(scale, forKey: "overlayCardEnter")
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            animator().alphaValue = 1
        }
    }

    func dismiss(animated: Bool) {
        removeKeyMonitor()
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: {
            self.orderOut(nil)
        })
    }
}

// MARK: - 独立顶层悬浮提醒横幅（主窗口关闭/后台时依然可见）

private final class HealthFloatingBannerWindow: NSPanel {
    private let cardView: HealthBannerCardView
    private var dismissTimer: Timer?
    private var remainingDuration: TimeInterval = 7.0
    private let onDismissHandler: () -> Void
    private var isDismissing = false

    init(
        symbol: String,
        accent: NSColor,
        title: String,
        detail: String?,
        actionTitle: String?,
        onAction: (() -> Void)?,
        onDismiss: @escaping () -> Void
    ) {
        self.onDismissHandler = onDismiss
        self.cardView = HealthBannerCardView(
            symbol: symbol,
            accent: accent,
            title: title,
            detail: detail,
            actionTitle: actionTitle,
            onAction: onAction,
            onClose: onDismiss,
            onHoverChange: { _ in }
        )

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 356, height: 84),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false

        cardView.onHoverChange = { [weak self] hovering in
            if hovering {
                self?.pauseAutoDismiss()
            } else {
                self?.scheduleAutoDismiss(after: 2.5)
            }
        }

        contentView = cardView
        cardView.layoutSubtreeIfNeeded()
        let fitting = cardView.fittingSize
        let width = max(320, min(380, ceil(fitting.width)))
        let height = max(68, ceil(fitting.height))

        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(x: visible.maxX - width - 16, y: visible.maxY - height - 14)
        setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: false)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    func presentAnimated(autoDismissAfter duration: TimeInterval) {
        remainingDuration = max(2.0, duration)
        alphaValue = 0
        orderFrontRegardless()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 1
        } else {
            let finalFrame = frame
            var startFrame = finalFrame
            startFrame.origin.y += 10
            setFrame(startFrame, display: false)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                animator().alphaValue = 1
                animator().setFrame(finalFrame, display: true)
            }
        }

        scheduleAutoDismiss(after: remainingDuration)
    }

    private func pauseAutoDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.onDismissHandler()
        }
    }

    func dismiss(animated: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        dismissTimer?.invalidate()
        dismissTimer = nil

        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: {
            self.orderOut(nil)
        })
    }
}

private final class HealthBannerCardView: NSView {
    var onHoverChange: (Bool) -> Void
    private var trackingAreaRef: NSTrackingArea?
    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        symbol: String,
        accent: NSColor,
        title: String,
        detail: String?,
        actionTitle: String?,
        onAction: (() -> Void)?,
        onClose: @escaping () -> Void,
        onHoverChange: @escaping (Bool) -> Void
    ) {
        self.onHoverChange = onHoverChange
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        let badge = IconBadge(symbol: symbol, tint: accent, size: 28)
        let titleLabel = UI.label(title, size: 13, weight: .semibold)
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        let closeBtn = ActionButton("", symbol: "xmark", style: .icon, handler: onClose)
        closeBtn.toolTip = L("关闭", "Dismiss")

        let headerRow = UI.hstack([titleLabel, UI.spacer(), closeBtn], spacing: 6)
        var textViews: [NSView] = [headerRow]

        if let detail, !detail.isEmpty {
            let detailLabel = NSTextField(wrappingLabelWithString: detail)
            detailLabel.font = .systemFont(ofSize: 11.5)
            detailLabel.textColor = .secondaryLabelColor
            detailLabel.maximumNumberOfLines = 2
            detailLabel.preferredMaxLayoutWidth = 260
            textViews.append(detailLabel)
        }

        if let actionTitle, let onAction {
            let actionBtn = ActionButton(actionTitle, style: .prominent, handler: onAction)
            let actionRow = UI.hstack([actionBtn, UI.spacer()], spacing: 0)
            textViews.append(actionRow)
        }

        let contentStack = UI.vstack(textViews, spacing: 6)
        let mainRow = UI.hstack([badge, contentStack], spacing: 10)
        mainRow.alignment = .top
        mainRow.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 12)
        mainRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainRow)

        NSLayoutConstraint.activate([
            mainRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainRow.topAnchor.constraint(equalTo: topAnchor),
            mainRow.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
            widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange(false)
    }

    override func updateLayer() {
        guard let layer else { return }
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(reduceTransparency ? 1.0 : 0.96).cgColor
        layer.borderWidth = increaseContrast ? 1.5 : 1
        layer.borderColor = NSColor.separatorColor.withAlphaComponent(increaseContrast ? 0.65 : 0.34).cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 16
        layer.shadowOffset = CGSize(width: 0, height: -5)
    }
}

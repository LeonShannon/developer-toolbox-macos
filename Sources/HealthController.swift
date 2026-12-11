import AppKit
import CoreGraphics
import QuartzCore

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

    static let eyeIntervalOptions = [15, 20, 30]
    static let standIntervalOptions = [30, 35, 45, 60]
    static let waterGoalOptions = [1500, 2000, 2500]
    static let waterCupOptions = [200, 250, 300]

    private static let key = "developerToolboxHealthSettings"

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

final class HealthController: NSObject, NSMenuDelegate {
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

    private var buildStartDate: Date?
    private var didNudgeCurrentBuild = false

    private var tickTimer: Timer?
    private var healthStatusItem: NSStatusItem?
    private var lastMenuBarSignature: String?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private var overlayWindow: HealthBreakOverlayWindow?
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
        installWorkspaceObservers()
        syncTimerAndMenuBar()
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
        dismissOverlay(animated: false)
        removeMenuBarItem()
        for observer in [sleepObserver, wakeObserver, resignObserver, activeObserver].compactMap({ $0 }) {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        sleepObserver = nil
        wakeObserver = nil
        resignObserver = nil
        activeObserver = nil
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = true
            self?.emitSnapshot()
        }
        wakeObserver = nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = false
            self?.resetAfterAway()
            self?.emitSnapshot()
        }
        resignObserver = nc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isSystemAsleep = true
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
        settings = next
        settings.save()
        if enabledChanged && !settings.isEnabled {
            dismissOverlay(animated: true)
            activeBreak = nil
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
                ToastCenter.shared.show(
                    L("护眼时间到 · 远眺 20 秒", "Eye rest · Look away for 20s"),
                    detail: L("看 6 米外景物并缓慢眨眼几次", "Focus 20 ft away and blink slowly"),
                    style: .info,
                    duration: 6.0
                )
            } else {
                let tip = currentStandTip()
                ToastCenter.shared.show(
                    L("已连续久坐 \(max(1, continuousSitSeconds / 60)) 分钟，起身走走", "Sitting for \(max(1, continuousSitSeconds / 60))m — stand up"),
                    detail: tip,
                    style: .warning,
                    duration: 8.0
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
            if tickTimer == nil {
                let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.tick()
                }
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
            removeMenuBarItem()
        }
    }

    private func tick() {
        let now = Date()
        rolloverIfNeeded(date: now)

        if let until = pausedUntil, now >= until {
            isManuallyPaused = false
            pausedUntil = nil
        }

        if activeBreak != nil {
            activeBreakElapsedSeconds += 1
            activeBreakRemainingSeconds = max(0, activeBreakRemainingSeconds - 1)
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
        processTick(idleSeconds: idleSeconds, isMeetingOrFullscreen: meetingOrFullscreen, now: now)
    }

    /// 可被单元测试直接调用的纯逻辑步进函数（步长 1 秒）。
    func processTick(idleSeconds: TimeInterval, isMeetingOrFullscreen: Bool, now: Date = Date()) {
        rolloverIfNeeded(date: now)
        isMeetingDeferred = isMeetingOrFullscreen

        if settings.smartPauseEnabled {
            // 离开电脑 >= 20 秒：自然护眼
            if idleSeconds >= TimeInterval(settings.eyeDurationSeconds) {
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

            // 离开电脑 >= 90 秒：自然起身减压
            if idleSeconds >= 90 {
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

        // 活跃使用中：累计时间
        eyeElapsedSeconds += 1
        standElapsedSeconds += 1
        continuousSitSeconds += 1
        waterElapsedSeconds += 1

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
                ToastCenter.shared.show(
                    L("正在构建 · 顺便护眼 20 秒", "Building · Quick 20s eye rest"),
                    detail: L("远眺窗外并完整眨眼几次，减轻散光疲劳", "Look away and blink slowly while the build finishes"),
                    style: .info,
                    duration: 5.5
                )
            }
        }

        // 会议或全屏演示时顺延，不打断
        if isMeetingOrFullscreen {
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
                ToastCenter.shared.show(
                    L("该喝口水了", "Time for a sip of water"),
                    detail: L("今日已喝 \(stats.waterMl) / \(settings.waterGoalMl) ml，顺便起身接水活动一下", "Today: \(stats.waterMl) / \(settings.waterGoalMl) ml — great excuse to stand up"),
                    style: .info,
                    duration: 5.0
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

    private static let meetingBundleIdentifiers: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.apple.FaceTime",
        "com.tencent.meeting",
        "com.alibaba.DingTalkMac",
        "com.bytedance.lark",
        "com.electron.lark",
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

    private static func isOtherAppFullscreen() -> Bool {
        guard let options = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let screen = NSScreen.main else {
            return false
        }
        let screenBounds = screen.frame
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for info in options {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != selfPID,
                  let ownerName = info[kCGWindowOwnerName as String] as? String,
                  ownerName != "Finder", ownerName != "Window Server", ownerName != "Dock" else { continue }
            if abs(rect.width - screenBounds.width) < 2 && abs(rect.height - screenBounds.height) < 2 {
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

        let signature = "\(symbolName)|\(snap.isSittingOverdue)|\(titleText)|\(snap.stats.waterMl)"
        guard signature != lastMenuBarSignature else { return }
        lastMenuBarSignature = signature

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: L("健康助手", "Wellness"))
        image?.isTemplate = !snap.isSittingOverdue
        button.image = image
        button.contentTintColor = snap.isSittingOverdue ? .systemOrange : nil
        button.imagePosition = .imageLeading
        button.title = titleText
        button.toolTip = L(
            "健康助手 · 喝水 \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml",
            "Wellness · Water \(snap.stats.waterMl)/\(snap.settings.waterGoalMl)ml"
        )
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
        let snap = snapshot()
        let isPageVisible = healthPageView?.window?.isVisible == true
            && healthPageView?.isHiddenOrHasHiddenAncestor == false
        if forceUI || isPageVisible {
            healthPageView?.apply(snap)
            headerControls?.apply(snap)
        }
        updateMenuBarButton(snap)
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

        // 2. 空闲 95 秒自动计入起身减压并清空久坐时长
        controller.standElapsedSeconds = 720
        controller.continuousSitSeconds = 720
        controller.processTick(idleSeconds: 95, isMeetingOrFullscreen: false, now: day1)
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

        level = .floating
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

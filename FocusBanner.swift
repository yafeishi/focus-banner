import AppKit
import CoreGraphics
import ServiceManagement

private extension NSScreen {
    var displayUUID: String? {
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = deviceDescription[screenNumber] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

private func elapsedTime(_ interval: TimeInterval) -> String {
    let seconds = Int64(max(0, interval))
    return String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
}

struct FocusGoal: Codable, Equatable {
    var id = UUID()
    var title: String
    var startedAt: Date?
    var pausedAt: Date?
    var pausedTime: TimeInterval?
    /// Set when the goal was paused because the Mac went to sleep, so waking resumes only these goals.
    var pausedBySleep: Bool?

    var isPaused: Bool { pausedAt != nil }
    var displayTitle: String { isPaused ? "已暂停 · \(title)" : title }

    func seconds(at now: Date) -> TimeInterval {
        let end = pausedAt ?? now
        return max(0, end.timeIntervalSince(startedAt ?? end) - (pausedTime ?? 0))
    }

    func duration(at now: Date) -> String { elapsedTime(seconds(at: now)) }

    mutating func togglePause(at now: Date) {
        if let pausedAt {
            pausedTime = (pausedTime ?? 0) + max(0, now.timeIntervalSince(pausedAt))
            self.pausedAt = nil
        } else {
            pausedAt = now
        }
        pausedBySleep = nil
    }
}

struct CompletedGoal: Codable, Equatable {
    let goal: FocusGoal
    let finishedAt: Date
}

struct FocusState: Codable, Equatable {
    private(set) var goals: [FocusGoal] = []
    private(set) var idleSince: Date?
    private var completed: [CompletedGoal]?
    var history: [CompletedGoal] { completed ?? [] }

    init(now: Date = Date()) {
        idleSince = now
    }

    @discardableResult
    mutating func startPreviouslyUntimedGoals(at now: Date) -> Bool {
        let untimed = goals.indices.filter { goals[$0].startedAt == nil }
        for index in untimed { goals[index].startedAt = now }
        return !untimed.isEmpty
    }

    mutating func saveGoal(_ input: String, editing id: UUID? = nil, now: Date = Date()) {
        let title = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let id {
            guard let index = goals.firstIndex(where: { $0.id == id }) else { return }
            goals[index].title = title
        } else {
            goals.append(FocusGoal(title: title, startedAt: now))
        }
        idleSince = nil
    }

    mutating func togglePause(_ id: UUID, now: Date = Date()) {
        guard let index = goals.firstIndex(where: { $0.id == id }) else { return }
        goals[index].togglePause(at: now)
    }

    mutating func setAllPaused(_ paused: Bool, now: Date = Date()) {
        for index in goals.indices where goals[index].isPaused != paused {
            goals[index].togglePause(at: now)
        }
    }

    /// Pauses every running goal when the Mac goes to sleep, such as when the lid is closed.
    @discardableResult
    mutating func pauseForSleep(at now: Date = Date()) -> Bool {
        var changed = false
        for index in goals.indices where !goals[index].isPaused {
            goals[index].togglePause(at: now)
            goals[index].pausedBySleep = true
            changed = true
        }
        return changed
    }

    /// Resumes the goals that sleep paused; goals the user paused stay paused.
    @discardableResult
    mutating func resumeAfterSleep(at now: Date = Date()) -> Bool {
        var changed = false
        for index in goals.indices where goals[index].isPaused && goals[index].pausedBySleep == true {
            goals[index].togglePause(at: now)
            changed = true
        }
        return changed
    }

    mutating func endGoal(_ id: UUID, now: Date = Date()) {
        guard let index = goals.firstIndex(where: { $0.id == id }) else { return }
        let finished = CompletedGoal(goal: goals.remove(at: index), finishedAt: now)
        if completed == nil { completed = [] }
        completed?.append(finished)
        if goals.isEmpty { idleSince = now }
    }

    func idleDuration(at now: Date) -> String? {
        guard let idleSince else { return nil }
        return elapsedTime(now.timeIntervalSince(idleSince))
    }
}

final class FocusStore {
    private let defaults: UserDefaults
    private var persisted: Data?
    var state: FocusState {
        didSet { save() }
    }

    init(defaults: UserDefaults, now: Date = Date()) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "focusState"),
           let saved = try? PropertyListDecoder().decode(FocusState.self, from: data) {
            var migrated = saved
            let changed = migrated.startPreviouslyUntimedGoals(at: now)
            state = migrated
            persisted = data
            if changed { save() }
        } else {
            var migrated = FocusState(now: defaults.object(forKey: "idleSince") as? Date ?? now)
            migrated.saveGoal(defaults.string(forKey: "goal") ?? "", now: now)
            state = migrated
            save()
        }
    }

    private func save() {
        guard let data = try? PropertyListEncoder().encode(state), data != persisted else { return }
        persisted = data
        defaults.set(data, forKey: "focusState")
    }

    /// Adopts a state saved by another process, such as the command-line interface.
    func reload() -> Bool {
        guard let data = defaults.data(forKey: "focusState"), data != persisted,
              let external = try? PropertyListDecoder().decode(FocusState.self, from: data) else { return false }
        persisted = data
        state = external
        return true
    }
}

struct CommandError: Error {
    let message: String
}

let commandUsage = """
    专注提示命令行接口，供 agent 与脚本调用，结果以 JSON 输出：
      FocusBanner list                   查看进行中的目标和各自用时
      FocusBanner add <目标>             新增目标并开始计时，返回 id
      FocusBanner done <序号|id>         结束目标，返回用时
      FocusBanner pause <序号|id|all>    暂停计时
      FocusBanner resume <序号|id|all>   继续计时
      FocusBanner history [条数]         查看已完成记录，可只取最近几条
    序号与 id 以 list 的输出为准。
    """

/// Applies one command from an agent or script and returns the JSON reply.
func runCommand(_ arguments: [String], on state: inout FocusState, now: Date) throws -> [String: Any] {
    let timestamps = ISO8601DateFormatter()
    timestamps.timeZone = .current
    func describe(_ goal: FocusGoal, at end: Date) -> [String: Any] {
        var entry: [String: Any] = ["id": goal.id.uuidString, "title": goal.title,
                                    "elapsedSeconds": Int(goal.seconds(at: end))]
        if let startedAt = goal.startedAt { entry["startedAt"] = timestamps.string(from: startedAt) }
        return entry
    }
    func describeFinished(_ record: CompletedGoal) -> [String: Any] {
        var entry = describe(record.goal, at: record.finishedAt)
        entry["finishedAt"] = timestamps.string(from: record.finishedAt)
        return entry
    }
    func goal(_ reference: String) throws -> FocusGoal {
        if let number = Int(reference), number > 0, number <= state.goals.count {
            return state.goals[number - 1]
        }
        if let match = state.goals.first(where: { $0.id.uuidString.caseInsensitiveCompare(reference) == .orderedSame }) {
            return match
        }
        throw CommandError(message: "没有找到目标「\(reference)」，请先用 list 查看序号或 id。")
    }

    let target = arguments.dropFirst().joined(separator: " ")
    var reply: [String: Any] = [:]
    switch arguments.first {
    case "list":
        break
    case "add":
        let count = state.goals.count
        state.saveGoal(target, now: now)
        guard state.goals.count > count, let added = state.goals.last else {
            throw CommandError(message: "目标内容不能为空。")
        }
        reply["id"] = added.id.uuidString
    case "done":
        state.endGoal(try goal(target).id, now: now)
        reply["finished"] = state.history.last.map(describeFinished)
    case "pause", "resume":
        let paused = arguments.first == "pause"
        if target == "all" {
            state.setAllPaused(paused, now: now)
        } else {
            let chosen = try goal(target)
            if chosen.isPaused != paused { state.togglePause(chosen.id, now: now) }
        }
    case "history":
        guard let limit = target.isEmpty ? Int.max : Int(target), limit >= 0 else {
            throw CommandError(message: "条数需要是非负整数。")
        }
        return ["history": state.history.suffix(limit).map(describeFinished)]
    default:
        throw CommandError(message: "未知命令「\(arguments.first ?? "")」。\n\(commandUsage)")
    }
    reply["goals"] = state.goals.enumerated().map { index, goal -> [String: Any] in
        var entry = describe(goal, at: now)
        entry["index"] = index + 1
        entry["paused"] = goal.isPaused
        return entry
    }
    if let idleSince = state.idleSince { reply["idleSeconds"] = Int(max(0, now.timeIntervalSince(idleSince))) }
    return reply
}

final class BannerSurface: NSView {
    private var dragStart: (pointer: NSPoint, origin: NSPoint)?
    var isDragging: Bool { dragStart != nil }
    var didDrag: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStart = (NSEvent.mouseLocation, window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragStart else { return }
        let pointer = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: dragStart.origin.x + pointer.x - dragStart.pointer.x,
                                      y: dragStart.origin.y + pointer.y - dragStart.pointer.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard let dragStart else { return }
        self.dragStart = nil
        if let window, window.frame.origin != dragStart.origin { didDrag?() }
    }

    func cancelDrag() { dragStart = nil }
}

final class GoalListView: NSView {
    override var isFlipped: Bool { true }
}

final class BannerPanel: NSPanel {
    private let titleLabel = NSTextField(labelWithString: "")
    private let timerLabel = NSTextField(labelWithString: "")
    private let idleRow = NSStackView()
    private let countLabel = NSTextField(labelWithString: "")
    private let goalClip = NSClipView()
    private let goalDocument = GoalListView()
    private let background = BannerSurface()
    private var displayedTitles: [String]?
    private var goalLabels: [NSTextField] = []
    private var durationLabels: [NSTextField] = []
    private var durationColumnWidth: CGFloat = 86
    private var durationFont = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium)
    private(set) var firstVisibleGoal = 0
    private var nextScroll: Date?
    private var visibleRows = 0
    private var measuredWidth: CGFloat = 220
    private var rowHeight: CGFloat = 34
    private var appliedScale: CGFloat = 1

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 220, height: 60),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        animationBehavior = .none
        level = .statusBar
        setShowsInFullScreen(true)
        appearance = NSAppearance(named: .darkAqua)

        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.96).cgColor
        background.layer?.cornerRadius = 16
        background.layer?.borderWidth = 1
        background.layer?.borderColor = NSColor(white: 1, alpha: 0.15).cgColor
        contentView = background

        titleLabel.font = .systemFont(ofSize: 31, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 23, weight: .medium)
        timerLabel.textColor = NSColor(white: 0.8, alpha: 1)
        timerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        idleRow.orientation = .horizontal
        idleRow.alignment = .centerY
        idleRow.spacing = 16
        idleRow.addArrangedSubview(titleLabel)
        idleRow.addArrangedSubview(timerLabel)
        idleRow.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(idleRow)
        NSLayoutConstraint.activate([
            idleRow.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            idleRow.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20),
            idleRow.centerYAnchor.constraint(equalTo: background.centerYAnchor)
        ])

        countLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        countLabel.textColor = NSColor(white: 0.82, alpha: 1)
        countLabel.alignment = .center
        background.addSubview(countLabel)
        goalClip.drawsBackground = false
        goalClip.documentView = goalDocument
        background.addSubview(goalClip)
    }

    func setShowsInFullScreen(_ enabled: Bool) {
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if enabled { behavior.insert(.fullScreenAuxiliary) }
        collectionBehavior = behavior
    }

    var didDrag: (() -> Void)? {
        get { background.didDrag }
        set { background.didDrag = newValue }
    }

    func applyAppearance(opacity: Int, clickThrough: Bool) {
        alphaValue = CGFloat(opacity) / 100
        if clickThrough { background.cancelDrag() }
        ignoresMouseEvents = clickThrough
    }

    /// Scales the banner and its type by the same amount, keeping text filled to the frame.
    func applyScale(_ percent: Int) {
        let scale = CGFloat(percent) / 100
        guard scale != appliedScale else { return }
        appliedScale = scale
        rowHeight = (34 * scale).rounded()
        background.layer?.cornerRadius = (16 * scale).rounded(.toNearestOrAwayFromZero)
        titleLabel.font = .systemFont(ofSize: (31 * scale).rounded(), weight: .semibold)
        timerLabel.font = .monospacedDigitSystemFont(ofSize: (23 * scale).rounded(), weight: .medium)
        countLabel.font = .monospacedDigitSystemFont(ofSize: (16 * scale).rounded(), weight: .semibold)
        durationFont = .monospacedDigitSystemFont(ofSize: (17 * scale).rounded(), weight: .medium)
        displayedTitles = nil
    }

    override func orderOut(_ sender: Any?) {
        background.cancelDrag()
        super.orderOut(sender)
    }

    func render(state: FocusState, on screen: NSScreen, position: NSPoint? = nil,
                rowLimit: Int = 3, now: Date = Date()) {
        let titles = state.goals.map(\.displayTitle)
        let multiple = titles.count > 1
        let rows = multiple ? min(rowLimit, titles.count) : 0
        let listChanged = titles != displayedTitles || rows != visibleRows
        let duration = state.goals.first?.duration(at: now) ?? state.idleDuration(at: now) ?? "00:00:00"
        let timerWidthChanged = timerLabel.stringValue.count != duration.count

        if !multiple && timerLabel.stringValue != duration { timerLabel.stringValue = duration }
        if listChanged {
            idleRow.isHidden = multiple
            titleLabel.stringValue = titles.first ?? "无所事事"
            countLabel.isHidden = !multiple
            goalClip.isHidden = !multiple
            rebuildGoals(multiple ? titles : [], rows: rows, running: state.goals.filter { !$0.isPaused }.count, now: now)
        }

        let screenFrame = screen.frame
        let topInset = max(34, screen.safeAreaInsets.top + 8)
        if !multiple && (listChanged || timerWidthChanged) {
            measuredWidth = ceil(idleRow.fittingSize.width) + 40
        }
        let durationChanged = multiple && updateDurations(state.goals, now: now)
        let widthLimit = min(screenFrame.width - 24, appliedScale == 1 ? 1040 : (1040 * appliedScale).rounded())
        let width = min(measuredWidth + (multiple ? durationColumnWidth : 0), widthLimit)
        let singleHeight: CGFloat = appliedScale == 1 ? 60 : max(36, (60 * appliedScale).rounded())
        let listPadding: CGFloat = appliedScale == 1 ? 20 : max(12, (20 * appliedScale).rounded())
        let height = multiple ? CGFloat(rows) * rowHeight + listPadding : singleHeight
        let center = position.map { screenFrame.minX + $0.x * screenFrame.width } ?? screenFrame.midX
        let top = position.map { screenFrame.minY + $0.y * screenFrame.height } ?? screenFrame.maxY - topInset
        let x = min(max(center - width / 2, screenFrame.minX + 12), screenFrame.maxX - width - 12)
        let y = min(max(top - height, screenFrame.minY + 8), screenFrame.maxY - topInset - height)
        let target = appliedScale == 1
            ? NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height)
            : NSRect(x: x, y: y, width: width, height: height).integral
        if !background.isDragging && frame != target { setFrame(target, display: true) }
        if multiple && (listChanged || durationChanged || abs(goalClip.frame.width - (frame.width - (118 * appliedScale).rounded())) > 1) {
            layoutGoals(rows: rows)
        }
        if let nextScroll, now >= nextScroll, !background.isDragging {
            advanceGoals(total: titles.count, rows: rows, now: now)
        }
        displayedTitles = titles
        visibleRows = rows
    }

    private func rebuildGoals(_ titles: [String], rows: Int, running: Int, now: Date) {
        (goalLabels + durationLabels).forEach { $0.removeFromSuperview() }
        firstVisibleGoal = 0
        nextScroll = titles.count > rows ? now.addingTimeInterval(3) : nil
        countLabel.stringValue = running == 0 ? "已暂停\n\(titles.count) 项" : "进行中\n\(running) 项"
        countLabel.maximumNumberOfLines = 2
        let scrollingTitles = titles.count > rows ? titles + titles.prefix(rows) : titles
        goalLabels = scrollingTitles.map { title in
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: (24 * appliedScale).rounded(), weight: .semibold)
            label.textColor = .white
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            goalDocument.addSubview(label)
            return label
        }
        durationLabels = goalLabels.map { _ in
            let label = NSTextField(labelWithString: "")
            label.font = durationFont
            label.textColor = NSColor(white: 0.8, alpha: 1)
            label.alignment = .right
            goalDocument.addSubview(label)
            return label
        }
        if let longest = goalLabels.map({ $0.intrinsicContentSize.width }).max() {
            measuredWidth = max((240 * appliedScale).rounded(), ceil(longest) + (118 * appliedScale).rounded())
        }
    }

    private func updateDurations(_ goals: [FocusGoal], now: Date) -> Bool {
        let values = goals.map { $0.duration(at: now) }
        let longest = values.map(\.count).max() ?? 8
        let sample = String(repeating: "0", count: longest - 4) + ":00:00"
        let width = ceil((sample as NSString).size(withAttributes: [.font: durationFont]).width) + 4
        let changed = width != durationColumnWidth
        durationColumnWidth = width
        for (index, label) in durationLabels.enumerated() {
            let value = values[index % values.count]
            if label.stringValue != value { label.stringValue = value }
        }
        return changed
    }

    private func layoutGoals(rows: Int) {
        let gutter = (118 * appliedScale).rounded()
        let countWidth = (70 * appliedScale).rounded()
        let countHeight = max(28, (44 * appliedScale).rounded())
        let width = max(1, frame.width - gutter)
        countLabel.frame = NSRect(x: (14 * appliedScale).rounded(), y: (frame.height - countHeight) / 2,
                                  width: countWidth, height: countHeight)
        goalClip.frame = NSRect(x: gutter - (20 * appliedScale).rounded(),
                                y: (frame.height - CGFloat(rows) * rowHeight) / 2,
                                width: width, height: CGFloat(rows) * rowHeight)
        goalDocument.frame = NSRect(x: 0, y: 0, width: width, height: CGFloat(goalLabels.count) * rowHeight)
        let timerHeight = max(14, (24 * appliedScale).rounded())
        for (index, label) in goalLabels.enumerated() {
            let y = CGFloat(index) * rowHeight
            let timerWidth = min(durationColumnWidth, width)
            label.frame = NSRect(x: 0, y: y + 2, width: max(0, width - timerWidth - 14), height: rowHeight - 2)
            durationLabels[index].frame = NSRect(x: width - timerWidth,
                                                 y: y + max(1, (rowHeight - timerHeight) / 2),
                                                 width: timerWidth, height: timerHeight)
        }
        goalClip.scroll(to: NSPoint(x: 0, y: CGFloat(firstVisibleGoal) * rowHeight))
    }

    private func advanceGoals(total: Int, rows: Int, now: Date) {
        guard total > rows else { return }
        if firstVisibleGoal == total {
            goalClip.scroll(to: .zero)
            firstVisibleGoal = 0
        }
        firstVisibleGoal += 1
        let destination = NSPoint(x: 0, y: CGFloat(firstVisibleGoal) * rowHeight)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            goalClip.scroll(to: destination)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.28
                goalClip.animator().setBoundsOrigin(destination)
            }
        }
        nextScroll = now.addingTimeInterval(3)
    }
}

final class GoalPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v",
           let editor = firstResponder as? NSTextView, editor.isEditable {
            editor.pasteAsPlainText(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class FocusApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    private lazy var store = FocusStore(defaults: defaults)
    private var banner: BannerPanel?
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var editor: GoalPanel?
    private var historyPanel: GoalPanel?
    private var historyText: NSTextView?
    private var input: NSTextField?
    private var editingGoalID: UUID?
    private let addItem = NSMenuItem(title: "新增当前目标…", action: #selector(addGoal), keyEquivalent: "")
    private let threeRows = NSMenuItem(title: "显示 3 项", action: #selector(changeRows(_:)), keyEquivalent: "")
    private let fiveRows = NSMenuItem(title: "显示 5 项", action: #selector(changeRows(_:)), keyEquivalent: "")
    private var rowLimit: Int { defaults.integer(forKey: "goalRows") == 5 ? 5 : 3 }
    private let showItem = NSMenuItem(title: "显示顶部提示", action: #selector(toggleBanner), keyEquivalent: "")
    private let snoozeItem = NSMenuItem(title: "暂时隐藏", action: nil, keyEquivalent: "")
    private let restoreItem = NSMenuItem(title: "立即显示提示条", action: #selector(restoreBanner), keyEquivalent: "")
    private let snoozeMinutes = [5, 15, 30, 60]

    private func isSnoozed(at now: Date = Date()) -> Bool {
        guard let until = defaults.object(forKey: "bannerHiddenUntil") as? Date else { return false }
        return now < until
    }
    private let clickThroughItem = NSMenuItem(title: "鼠标穿透提示条", action: #selector(toggleClickThrough), keyEquivalent: "")
    private let opacitySlider = NSSlider(value: 100, minValue: 40, maxValue: 100, target: nil, action: nil)
    private let opacityValue = NSTextField(labelWithString: "100%")
    private let sizeSlider = NSSlider(value: 100, minValue: 70, maxValue: 180, target: nil, action: nil)
    private let sizeValue = NSTextField(labelWithString: "100%")
    private var bannerOpacity: Int {
        let value = defaults.integer(forKey: "bannerOpacity")
        return (40...100).contains(value) ? value : 100
    }
    private var bannerScale: Int {
        let saved = defaults.integer(forKey: "bannerScale")
        let legacyFont = defaults.integer(forKey: "bannerFontScale")
        let value = (70...180).contains(saved) ? saved : legacyFont
        return (70...180).contains(value) ? value : 100
    }
    private var clickThrough: Bool { defaults.bool(forKey: "bannerClickThrough") }
    private var position: NSPoint? {
        guard let coordinates = defaults.array(forKey: "bannerPosition") as? [Double], coordinates.count == 2 else { return nil }
        return NSPoint(x: coordinates[0], y: coordinates[1])
    }
    private let fullScreenItem = NSMenuItem(title: "在全屏空间显示", action: #selector(toggleFullScreen), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["bannerVisible": true, "showInFullScreen": true])
        if CommandLine.arguments.contains("--self-test") {
            DispatchQueue.main.async {
                self.runSelfTests()
                NSApp.terminate(nil)
            }
            return
        }

        if CommandLine.arguments.contains("--enable-login-item") {
            guard #available(macOS 13.0, *) else { exit(1) }
            let service = SMAppService.mainApp
            do {
                if service.status == .notRegistered || service.status == .notFound { try service.register() }
                print("Login item status: \(service.status.rawValue)")
                exit(service.status == .enabled ? 0 : 2)
            } catch {
                FileHandle.standardError.write(Data("Login item registration failed: \(error)\n".utf8))
                exit(1)
            }
        }

        // Goals still marked as paused by sleep were left behind by a shutdown or crash while asleep.
        store.state.resumeAfterSleep()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "FocusBanner"
        item.button?.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "专注提示")
        item.button?.toolTip = "专注提示"
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(addItem)
        menu.addItem(.separator())
        menu.addItem(showItem)
        let snoozeMenu = NSMenu()
        for minutes in snoozeMinutes {
            let option = NSMenuItem(title: "\(minutes) 分钟", action: #selector(snoozeBanner(_:)), keyEquivalent: "")
            option.tag = minutes
            option.target = self
            snoozeMenu.addItem(option)
        }
        snoozeMenu.addItem(.separator())
        let manualHide = NSMenuItem(title: "直到手动恢复", action: #selector(hideUntilRestored), keyEquivalent: "")
        manualHide.target = self
        snoozeMenu.addItem(manualHide)
        snoozeItem.submenu = snoozeMenu
        menu.addItem(snoozeItem)
        menu.addItem(restoreItem)
        menu.addItem(clickThroughItem)
        menu.addItem(NSMenuItem(title: "恢复顶部居中", action: #selector(resetPosition), keyEquivalent: ""))
        menu.addItem(makeOpacityItem())
        menu.addItem(makeScaleItem(title: "显示大小", value: sizeValue, slider: sizeSlider,
                                  action: #selector(changeBannerScale(_:))))
        menu.addItem(fullScreenItem)
        let rowMenu = NSMenu()
        for item in [threeRows, fiveRows] {
            item.target = self
            rowMenu.addItem(item)
        }
        let rowItem = NSMenuItem(title: "多目标显示数量", action: nil, keyEquivalent: "")
        rowItem.submenu = rowMenu
        menu.addItem(rowItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "已完成记录…", action: #selector(showHistory), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出专注提示", action: #selector(quit), keyEquivalent: "q"))
        for menuItem in menu.items where menuItem.action != nil { menuItem.target = self }
        item.menu = menu
        statusItem = item

        NotificationCenter.default.addObserver(self, selector: #selector(updateBanner),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemWillSleep),
                                                          name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        let clock = Timer(timeInterval: 0.5, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
        updateBanner()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        addGoal()
        return false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.representedObject is UUID || item.tag == 1 {
            menu.removeItem(item)
        }
        let goals = store.state.goals
        if !goals.isEmpty {
            let editMenu = NSMenu()
            let pauseMenu = NSMenu()
            for (index, goal) in goals.enumerated() {
                let visibleTitle = goal.title.count > 48 ? String(goal.title.prefix(48)) + "…" : goal.title
                let numberedTitle = "\(index + 1). \(visibleTitle)"
                let endTitle = goals.count == 1 ? "结束当前目标" : "结束「\(numberedTitle)」"
                menu.insertItem(goalMenuItem(endTitle, goal: goal, action: #selector(endGoal(_:))), at: index + 1)
                editMenu.addItem(goalMenuItem(numberedTitle, goal: goal, action: #selector(editGoal(_:))))
                let pauseAction = goal.isPaused ? "继续" : "暂停"
                pauseMenu.addItem(goalMenuItem("\(pauseAction)「\(numberedTitle)」", goal: goal,
                                             action: #selector(togglePause(_:))))
            }
            var controls: [NSMenuItem] = []
            if goals.count > 1 && goals.contains(where: { !$0.isPaused }) {
                controls.append(NSMenuItem(title: "全部暂停", action: #selector(pauseAll), keyEquivalent: ""))
            }
            if goals.count > 1 && goals.contains(where: \.isPaused) {
                controls.append(NSMenuItem(title: "全部继续", action: #selector(resumeAll), keyEquivalent: ""))
            }
            if goals.count == 1, let pauseItem = pauseMenu.items.first {
                pauseMenu.removeItem(pauseItem)
                pauseItem.title = goals[0].isPaused ? "继续当前目标" : "暂停当前目标"
                controls.append(pauseItem)
            } else {
                let pauseItem = NSMenuItem(title: "逐项暂停或继续", action: nil, keyEquivalent: "")
                pauseItem.submenu = pauseMenu
                controls.append(pauseItem)
            }
            let editItem = NSMenuItem(title: "编辑目标…", action: nil, keyEquivalent: "")
            editItem.submenu = editMenu
            controls.append(editItem)
            for (offset, item) in controls.enumerated() {
                item.tag = 1
                item.target = self
                menu.insertItem(item, at: goals.count + 1 + offset)
            }
        }
        clickThroughItem.state = clickThrough ? .on : .off
        opacitySlider.integerValue = bannerOpacity
        opacityValue.stringValue = "\(bannerOpacity)%"
        sizeSlider.integerValue = bannerScale
        sizeValue.stringValue = "\(bannerScale)%"
        let bannerEnabled = defaults.bool(forKey: "bannerVisible")
        showItem.state = bannerEnabled ? .on : .off
        let bannerHidden = !bannerEnabled || isSnoozed()
        snoozeItem.isHidden = bannerHidden
        restoreItem.isHidden = !bannerHidden
        fullScreenItem.state = defaults.bool(forKey: "showInFullScreen") ? .on : .off
        threeRows.state = rowLimit == 3 ? .on : .off
        fiveRows.state = rowLimit == 5 ? .on : .off
    }

    private func goalMenuItem(_ title: String, goal: FocusGoal, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.representedObject = goal.id
        item.toolTip = goal.title
        item.target = self
        return item
    }

    @objc private func changeRows(_ item: NSMenuItem) {
        defaults.set(item === fiveRows ? 5 : 3, forKey: "goalRows")
        updateBanner()
    }

    /// Closing the lid puts the Mac to sleep; pause running goals so time asleep is not counted.
    @objc private func systemWillSleep() {
        guard store.state.pauseForSleep() else { return }
        _ = defaults.synchronize()
        updateBanner()
    }

    /// Opening the lid wakes the Mac; resume only the goals that sleep paused.
    @objc private func systemDidWake() {
        store.state.resumeAfterSleep()
        updateBanner()
    }

    @objc private func tick() {
        if store.reload() {
            if let editingGoalID, !store.state.goals.contains(where: { $0.id == editingGoalID }) { closeEditor() }
            updateHistory()
        }
        updateBanner()
    }

    @objc private func updateBanner() {
        let screens = NSScreen.screens
        let savedDisplay = defaults.string(forKey: "bannerDisplayUUID")
        let savedScreen = savedDisplay.flatMap { uuid in screens.first { $0.displayUUID == uuid } }
        guard defaults.bool(forKey: "bannerVisible"), !isSnoozed(), let screen = savedScreen ?? screens.first else {
            if banner?.isVisible == true { banner?.orderOut(nil) }
            return
        }
        if banner == nil {
            let panel = BannerPanel()
            panel.setShowsInFullScreen(defaults.bool(forKey: "showInFullScreen"))
            panel.didDrag = { [weak self] in self?.saveBannerPosition() }
            banner = panel
        }
        banner?.applyAppearance(opacity: bannerOpacity, clickThrough: clickThrough)
        banner?.applyScale(bannerScale)
        let landingPosition = savedDisplay == nil || savedScreen != nil ? position : nil
        banner?.render(state: store.state, on: screen, position: landingPosition, rowLimit: rowLimit)
        if banner?.isVisible == false { banner?.orderFrontRegardless() }
    }

    @objc private func toggleBanner() {
        defaults.removeObject(forKey: "bannerHiddenUntil")
        defaults.set(!defaults.bool(forKey: "bannerVisible"), forKey: "bannerVisible")
        updateBanner()
    }

    @objc private func snoozeBanner(_ item: NSMenuItem) {
        guard snoozeMinutes.contains(item.tag) else { return }
        defaults.set(Date().addingTimeInterval(TimeInterval(item.tag * 60)), forKey: "bannerHiddenUntil")
        updateBanner()
    }

    @objc private func hideUntilRestored() {
        defaults.removeObject(forKey: "bannerHiddenUntil")
        defaults.set(false, forKey: "bannerVisible")
        updateBanner()
    }

    @objc private func restoreBanner() {
        defaults.removeObject(forKey: "bannerHiddenUntil")
        defaults.set(true, forKey: "bannerVisible")
        updateBanner()
    }

    private func saveBannerPosition(at pointer: NSPoint = NSEvent.mouseLocation) {
        guard let banner, let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? banner.screen else { return }
        let bounds = screen.frame
        defaults.set(screen.displayUUID, forKey: "bannerDisplayUUID")
        defaults.set([(banner.frame.midX - bounds.minX) / bounds.width,
                      (banner.frame.maxY - bounds.minY) / bounds.height], forKey: "bannerPosition")
        updateBanner()
    }

    @objc private func toggleClickThrough() {
        defaults.set(!clickThrough, forKey: "bannerClickThrough")
        updateBanner()
    }

    private func makeOpacityItem() -> NSMenuItem {
        makeScaleItem(title: "提示条不透明度", value: opacityValue, slider: opacitySlider,
                      action: #selector(changeOpacity(_:)))
    }

    private func makeScaleItem(title: String, value: NSTextField, slider: NSSlider, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 244, height: 49))
        let label = NSTextField(labelWithString: title)
        label.frame = NSRect(x: 15, y: 26, width: 160, height: 17)
        value.alignment = .right
        value.frame = NSRect(x: 177, y: 26, width: 52, height: 17)
        slider.frame = NSRect(x: 15, y: 4, width: 214, height: 20)
        slider.autoresizingMask = [.width]
        slider.setAccessibilityLabel(title)
        slider.isContinuous = true
        slider.target = self
        slider.action = action
        view.addSubview(label)
        view.addSubview(value)
        view.addSubview(slider)
        item.view = view
        item.isEnabled = true
        return item
    }

    @objc private func changeOpacity(_ slider: NSSlider) {
        let value = slider.integerValue
        defaults.set(value, forKey: "bannerOpacity")
        opacityValue.stringValue = "\(value)%"
        updateBanner()
    }

    @objc private func changeBannerScale(_ slider: NSSlider) {
        let value = min(180, max(70, slider.integerValue))
        defaults.set(value, forKey: "bannerScale")
        defaults.removeObject(forKey: "bannerFontScale")
        sizeValue.stringValue = "\(value)%"
        updateBanner()
    }

    @objc private func resetPosition() {
        defaults.removeObject(forKey: "bannerPosition")
        defaults.removeObject(forKey: "bannerDisplayUUID")
        updateBanner()
    }

    @objc private func toggleFullScreen() {
        defaults.set(!defaults.bool(forKey: "showInFullScreen"), forKey: "showInFullScreen")
        banner?.orderOut(nil)
        banner = nil
        updateBanner()
    }

    @objc private func togglePause(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        store.state.togglePause(id)
        updateBanner()
    }

    @objc private func pauseAll() {
        store.state.setAllPaused(true)
        updateBanner()
    }

    @objc private func resumeAll() {
        store.state.setAllPaused(false)
        updateBanner()
    }

    @objc private func endGoal(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        if editingGoalID == id { closeEditor() }
        store.state.endGoal(id)
        updateHistory()
        updateBanner()
    }

    @objc private func showHistory() {
        if historyPanel == nil {
            let panel = GoalPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
                                  styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            panel.title = "已完成记录"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

            let scroll = NSTextView.scrollableTextView()
            let text = scroll.documentView as? NSTextView
            text?.isEditable = false
            text?.font = .systemFont(ofSize: 15)
            text?.textContainerInset = NSSize(width: 16, height: 16)
            panel.contentView = scroll
            panel.center()
            historyPanel = panel
            historyText = text
        }
        updateHistory()
        historyPanel?.orderFrontRegardless()
        historyPanel?.makeKey()
    }

    private func updateHistory() {
        guard let text = historyText else { return }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let entries = store.state.history.reversed().map { entry in
            let finished = formatter.string(from: entry.finishedAt)
            let duration = entry.goal.duration(at: entry.finishedAt)
            return "\(entry.goal.title)\n用时 \(duration)  ·  完成于 \(finished)"
        }
        text.string = entries.isEmpty ? "完成目标后，总用时会出现在这里。" : entries.joined(separator: "\n\n")
    }

    @objc private func addGoal() {
        showEditor(goal: "")
    }

    @objc private func editGoal(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID,
              let goal = store.state.goals.first(where: { $0.id == id }) else { return }
        showEditor(goal: goal.title, editing: id)
    }

    private func showEditor(goal: String, editing id: UUID? = nil) {
        if let editor, editor.isVisible, editingGoalID == id {
            editor.makeKeyAndOrderFront(nil)
            return
        }
        closeEditor()
        editingGoalID = id
        let panel = GoalPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 145),
                              styleMask: [.titled, .closable, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.title = id == nil ? "新增当前目标" : "编辑当前目标"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let field = NSTextField(string: goal)
        field.placeholderString = "例如：整理今天的会议纪要"
        field.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel("当前目标")
        field.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: "输入当前目标")
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        let cancel = NSButton(title: "取消", target: self, action: #selector(closeEditor))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(saveGoal))
        save.keyEquivalent = "\r"
        panel.defaultButtonCell = save.cell as? NSButtonCell
        let buttons = NSStackView(views: [cancel, save])
        buttons.spacing = 10
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 145))
        panel.contentView = content
        [label, field, buttons].forEach { content.addSubview($0) }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            field.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            field.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        editor = panel
        input = field
        panel.initialFirstResponder = field
        panel.center()
        panel.orderFrontRegardless()
        panel.makeKey()
        field.selectText(nil)
    }

    @objc private func saveGoal() {
        guard let input else { return }
        let title = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            NSSound.beep()
            return
        }
        store.state.saveGoal(title, editing: editingGoalID)
        closeEditor()
        updateBanner()
    }

    @objc private func closeEditor() {
        editor?.close()
        editor = nil
        input = nil
        editingGoalID = nil
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func runSelfTests() {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                FileHandle.standardError.write(Data("Self-test failed: \(message)\n".utf8))
                exit(1)
            }
        }
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let suite = "FocusBanner.Test.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suite) else { preconditionFailure("Test defaults unavailable") }
        defer { testDefaults.removePersistentDomain(forName: suite) }
        testDefaults.set("  整理纪要  ", forKey: "goal")
        let testStore = FocusStore(defaults: testDefaults, now: start)
        check(testStore.state.goals.map(\.title) == ["整理纪要"], "migrate the previous goal")
        let first = testStore.state.goals[0].id
        testStore.state.saveGoal("整理纪要", now: start.addingTimeInterval(1))
        testStore.state.saveGoal("  核对数据  ", editing: first, now: start.addingTimeInterval(2))
        check(testStore.state.goals.map(\.title) == ["核对数据", "整理纪要"], "edit only the chosen goal")
        let midway = start.addingTimeInterval(5)
        check(testStore.state.goals.map { $0.duration(at: midway) } == ["00:00:05", "00:00:04"],
              "parallel timers keep separate start times and editing does not reset them")
        check(FocusStore(defaults: testDefaults).state == testStore.state, "restore both goals and their identities")
        testStore.state.endGoal(first, now: midway)
        check(testStore.state.goals.map(\.title) == ["整理纪要"] && testStore.state.idleSince == nil,
              "finishing one goal leaves the other active")
        testStore.state.endGoal(testStore.state.goals[0].id, now: start.addingTimeInterval(10))
        testStore.state.endGoal(first, now: start.addingTimeInterval(20))
        check(FocusStore(defaults: testDefaults).state.idleDuration(at: start.addingTimeInterval(21)) == "00:00:11",
              "finishing the last goal starts the saved idle timer")
        check(testStore.state.idleDuration(at: start) == "00:00:00", "clock moved backwards")
        let history = FocusStore(defaults: testDefaults).state.history
        check(history.map { $0.goal.duration(at: $0.finishedAt) } == ["00:00:05", "00:00:09"],
              "completed durations survive relaunch and missing IDs do not create records")

        check(NSScreen.screens.first != nil, "display is available")
        let screen = NSScreen.screens[0]
        let panel = BannerPanel()
        panel.render(state: testStore.state, on: screen, now: start.addingTimeInterval(21))
        check(panel.collectionBehavior.contains(.fullScreenAuxiliary), "full-screen flag enabled")
        check(!panel.ignoresMouseEvents && !panel.canBecomeKey, "banner accepts dragging without stealing focus")
        check(abs(panel.frame.midX - screen.frame.midX) <= 1 && panel.frame.height == 60, "banner centered on screen")
        testStore.state.saveGoal(String(repeating: "长目标", count: 100))
        for index in 2...6 { testStore.state.saveGoal("目标 \(index)") }
        panel.render(state: testStore.state, on: screen, now: start)
        check(panel.frame.height == 122 && panel.frame.width <= min(1040, screen.frame.width - 24) + 1,
              "three rows fit on screen even with a long goal")
        panel.applyScale(150)
        panel.render(state: testStore.state, on: screen, now: start)
        check(panel.frame.height == 184, "banner and type scale together")
        let scaledTitle = panel.contentView?.subviews.compactMap { $0 as? NSTextField }.first { $0.font?.pointSize == 24 }
        check(scaledTitle != nil, "type stays filled to the scaled frame")
        panel.applyScale(100)
        panel.render(state: testStore.state, on: screen, now: start)
        check(panel.frame.height == 122, "the original banner size is restored")
        panel.render(state: testStore.state, on: screen, rowLimit: 5, now: start)
        check(panel.frame.height == 190, "switch to five rows")
        for step in 1...7 {
            panel.render(state: testStore.state, on: screen, rowLimit: 5,
                         now: start.addingTimeInterval(Double(step * 3)))
            check(panel.firstVisibleGoal == (step - 1) % 6 + 1, "scroll through the list and wrap around")
        }
        testStore.state.endGoal(testStore.state.goals[0].id)
        testStore.state.endGoal(testStore.state.goals[0].id)
        panel.render(state: testStore.state, on: screen, rowLimit: 5, now: start)
        check(panel.frame.height == 156 && panel.firstVisibleGoal == 0,
              "completion shrinks the banner and refreshes the scroll position")
        panel.setShowsInFullScreen(false)
        check(!panel.collectionBehavior.contains(.fullScreenAuxiliary), "full-screen flag disabled")
        panel.applyAppearance(opacity: 60, clickThrough: true)
        panel.render(state: testStore.state, on: screen, position: NSPoint(x: 0.5, y: 0.5))
        check(panel.ignoresMouseEvents && abs(panel.alphaValue - 0.6) < 0.01
              && abs(panel.frame.maxY - screen.frame.midY) <= 1,
              "the banner restores its position, opacity and click-through mode")
        panel.applyAppearance(opacity: 100, clickThrough: false)
        check(!panel.ignoresMouseEvents && panel.alphaValue == 1, "restore normal dragging and full opacity")
        showEditor(goal: "示例目标")
        check(editor?.isVisible == true, "goal editor is visible")
        check(editor?.firstResponder is NSTextView, "goal editor accepts keyboard input")
        check(input?.stringValue == "示例目标", "goal editor is initialized with the current goal")
        if let pasteEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                            timestamp: 0, windowNumber: editor?.windowNumber ?? 0,
                                            context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                            isARepeat: false, keyCode: 9) {
            check(editor?.performKeyEquivalent(with: pasteEvent) == true, "Command-V reaches the goal field editor")
        } else {
            check(false, "construct the Command-V event")
        }
        check(editor?.initialFirstResponder === input, "goal field is the editor's initial responder")
        check(editor?.defaultButtonCell?.action == #selector(saveGoal), "the default button saves the goal")
        closeEditor()
        struct PreviousGoal: Encodable { let id: UUID; let title: String }
        struct PreviousState: Encodable { let goals: [PreviousGoal] }
        let oldState = PreviousState(goals: [PreviousGoal(id: first, title: "旧版进行中目标")])
        testDefaults.set(try? PropertyListEncoder().encode(oldState), forKey: "focusState")
        let upgraded = FocusStore(defaults: testDefaults, now: start)
        check(upgraded.state.goals.first?.id == first && upgraded.state.goals.first?.startedAt == start,
              "migrate untimed goals without losing their identity")
        check(FocusStore(defaults: testDefaults, now: midway).state.goals.first?.duration(at: midway) == "00:00:05",
              "migrated timers keep their start time after relaunch")
        var paused = FocusState(now: start)
        paused.saveGoal("第一项", now: start)
        paused.saveGoal("第二项", now: start.addingTimeInterval(1))
        let pausedID = paused.goals[0].id
        paused.togglePause(pausedID, now: start.addingTimeInterval(3))
        check(paused.goals.map { $0.duration(at: midway) } == ["00:00:03", "00:00:04"], "pause one independently")
        paused.setAllPaused(true, now: midway)
        testStore.state = paused
        paused = FocusStore(defaults: testDefaults).state
        check(paused.goals.allSatisfy(\.isPaused) && paused.idleSince == nil, "pause all and restore after restart")
        check(paused.goals.map { $0.duration(at: midway.addingTimeInterval(10)) } == ["00:00:03", "00:00:04"],
              "batch pause leaves already paused goals frozen")
        paused.setAllPaused(false, now: midway.addingTimeInterval(10))
        paused.togglePause(pausedID, now: midway.addingTimeInterval(12))
        paused.endGoal(pausedID, now: midway.addingTimeInterval(30))
        check(paused.history.first?.goal.duration(at: midway.addingTimeInterval(30)) == "00:00:05",
              "finish while paused and exclude all paused intervals")
        check(!paused.goals[0].isPaused && paused.goals[0].duration(at: midway.addingTimeInterval(12)) == "00:00:06",
              "batch resume resumes independent timers")
        var sleeping = FocusState(now: start)
        sleeping.saveGoal("合盖前进行", now: start)
        sleeping.saveGoal("手动暂停", now: start)
        sleeping.saveGoal("已结束", now: start)
        sleeping.togglePause(sleeping.goals[1].id, now: start.addingTimeInterval(2))
        sleeping.endGoal(sleeping.goals[2].id, now: start.addingTimeInterval(3))
        let sleepAt = start.addingTimeInterval(10)
        let wakeAt = start.addingTimeInterval(70)
        sleeping.pauseForSleep(at: sleepAt)
        check(sleeping.goals.allSatisfy(\.isPaused), "going to sleep pauses every running goal")
        check(sleeping.goals.map { $0.duration(at: wakeAt) } == ["00:00:10", "00:00:02"],
              "time asleep with the lid closed is not counted")
        testStore.state = sleeping
        let restoredSleep = FocusStore(defaults: testDefaults).state
        check(restoredSleep.goals.map(\.pausedBySleep) == [true, nil],
              "the sleep pause flag survives a relaunch")
        sleeping.resumeAfterSleep(at: wakeAt)
        check(sleeping.goals.map(\.isPaused) == [false, true],
              "waking resumes only the goals that sleep paused")
        check(sleeping.goals[0].duration(at: wakeAt.addingTimeInterval(5)) == "00:00:15"
              && sleeping.goals[1].duration(at: wakeAt.addingTimeInterval(5)) == "00:00:02",
              "timers continue from where sleep stopped them")
        var resumedByHand = FocusState(now: start)
        resumedByHand.saveGoal("手动继续", now: start)
        resumedByHand.pauseForSleep(at: start.addingTimeInterval(5))
        resumedByHand.setAllPaused(false, now: start.addingTimeInterval(8))
        resumedByHand.resumeAfterSleep(at: start.addingTimeInterval(20))
        check(!resumedByHand.goals[0].isPaused
              && resumedByHand.goals[0].duration(at: start.addingTimeInterval(20)) == "00:00:17",
              "a manual resume during a sleep pause is kept when the Mac wakes")
        let opacityItem = makeOpacityItem()
        let sizeItem = makeScaleItem(title: "显示大小", value: sizeValue, slider: sizeSlider,
                                    action: #selector(changeBannerScale(_:)))
        check(opacityItem.view?.subviews.contains(opacitySlider) == true && opacitySlider.isContinuous
              && sizeItem.view?.subviews.contains(sizeSlider) == true && sizeSlider.isContinuous,
              "the menu exposes one continuous control that scales the banner and its type together")
        let testApp = FocusApp(defaults: testDefaults)
        testDefaults.set(true, forKey: "bannerVisible")
        testApp.updateBanner()
        check(testApp.banner?.isVisible == true, "the banner is visible before snoozing")
        let beforeSnooze = testApp.store.state
        let option = NSMenuItem()
        for minutes in testApp.snoozeMinutes {
            option.tag = minutes
            let now = Date()
            testApp.snoozeBanner(option)
            let deadline = now.addingTimeInterval(TimeInterval(minutes * 60))
            check(testApp.banner?.isVisible == false && testApp.isSnoozed(at: deadline.addingTimeInterval(-1))
                  && !testApp.isSnoozed(at: deadline.addingTimeInterval(1)), "the selected duration controls expiration")
            testApp.restoreBanner()
            check(testApp.banner?.isVisible == true && !testApp.isSnoozed(), "restore the banner early")
        }
        testApp.hideUntilRestored()
        let reopened = FocusApp(defaults: testDefaults)
        reopened.updateBanner()
        check(reopened.banner == nil && !reopened.isSnoozed(), "manual hide stays hidden across restarts without a deadline")
        testApp.restoreBanner()
        check(testApp.banner?.isVisible == true, "restore after manual hide")
        testApp.snoozeBanner(option)
        testDefaults.set(Date().addingTimeInterval(-1), forKey: "bannerHiddenUntil")
        testApp.tick()
        check(testApp.banner?.isVisible == true && testApp.store.state == beforeSnooze,
              "expiration restores the banner without changing goal timers")
        let external = FocusStore(defaults: testDefaults)
        let removed = external.state.goals[0].id
        testApp.showEditor(goal: "即将被命令行结束", editing: removed)
        external.state.endGoal(removed)
        testApp.tick()
        check(testApp.store.state == external.state && testApp.editor == nil,
              "the running app adopts goals changed by another process")
        if let destination = NSScreen.screens.dropFirst().first, let uuid = destination.displayUUID,
           let banner = testApp.banner {
            let pointer = NSPoint(x: destination.frame.midX, y: destination.frame.midY)
            banner.setFrameOrigin(NSPoint(x: pointer.x - banner.frame.width / 2, y: pointer.y))
            testApp.saveBannerPosition(at: pointer)
            testApp.tick()
            check(testDefaults.string(forKey: "bannerDisplayUUID") == uuid && destination.frame.contains(banner.frame),
                  "dropping on a second display keeps the banner there on refresh")
            print("Second-display placement check passed.")
        }
        testDefaults.set("disconnected-display", forKey: "bannerDisplayUUID")
        testDefaults.set([0.5, 0.5], forKey: "bannerPosition")
        testApp.tick()
        check(abs((testApp.banner?.frame.midX ?? 0) - screen.frame.midX) <= 1
              && (testApp.banner?.frame.maxY ?? 0) > screen.frame.midY
              && testDefaults.string(forKey: "bannerDisplayUUID") == "disconnected-display",
              "a missing display falls back to the default location without forgetting the saved display")
        testApp.resetPosition()
        check(testApp.position == nil && testDefaults.string(forKey: "bannerDisplayUUID") == nil,
              "reset clears both saved display and position")
        testApp.banner?.orderOut(nil)

        var scripted = FocusState(now: start)
        let added = try? runCommand(["add", "写", "周报"], on: &scripted, now: start)
        check(scripted.goals.map(\.title) == ["写 周报"] && added?["id"] as? String == scripted.goals[0].id.uuidString,
              "a command adds a goal and reports its id")
        _ = try? runCommand(["add", "回邮件"], on: &scripted, now: start)
        _ = try? runCommand(["pause", "1"], on: &scripted, now: start.addingTimeInterval(4))
        _ = try? runCommand(["pause", "1"], on: &scripted, now: start.addingTimeInterval(6))
        check(scripted.goals.map(\.isPaused) == [true, false], "pausing by number does not toggle a paused goal")
        _ = try? runCommand(["resume", "all"], on: &scripted, now: start.addingTimeInterval(10))
        let finished = try? runCommand(["done", scripted.goals[0].id.uuidString.lowercased()], on: &scripted,
                                       now: start.addingTimeInterval(12))
        check((finished?["finished"] as? [String: Any])?["elapsedSeconds"] as? Int == 6
              && (finished?["goals"] as? [[String: Any]])?.map { $0["title"] as? String } == ["回邮件"],
              "finishing by id reports the time spent and the remaining goals")
        check((try? runCommand(["done", "9"], on: &scripted, now: start)) == nil
              && (try? runCommand(["add", " "], on: &scripted, now: start)) == nil
              && (try? runCommand(["stop"], on: &scripted, now: start)) == nil && scripted.goals.count == 1,
              "unknown goals, empty titles and unknown commands change nothing")
        _ = try? runCommand(["done", "1"], on: &scripted, now: start.addingTimeInterval(12))
        let idle = try? runCommand(["list"], on: &scripted, now: start.addingTimeInterval(15))
        let recent = try? runCommand(["history", "1"], on: &scripted, now: start)
        check(idle?["idleSeconds"] as? Int == 3
              && (recent?["history"] as? [[String: Any]])?.map { $0["title"] as? String } == ["回邮件"],
              "list reports idle time and history returns the latest records")
        testDefaults.set(130, forKey: "bannerFontScale")
        sizeSlider.integerValue = 150
        testApp.changeBannerScale(sizeSlider)
        check(testDefaults.integer(forKey: "bannerScale") == 150
              && testDefaults.object(forKey: "bannerFontScale") == nil
              && testApp.banner?.frame.height == 91,
              "the single size control updates the banner and retires the separate font setting")
        var lid = FocusState(now: start)
        lid.saveGoal("合盖任务", now: start)
        testStore.state = lid
        testApp.tick()
        testApp.systemWillSleep()
        check(testApp.store.state.goals.allSatisfy(\.isPaused)
              && FocusStore(defaults: testDefaults).state.goals.allSatisfy(\.isPaused),
              "the app pauses running goals when the Mac goes to sleep")
        testApp.systemDidWake()
        check(testApp.store.state.goals.allSatisfy { !$0.isPaused },
              "the app resumes sleep-paused goals when the Mac wakes")
        print("Parallel timers, pause/resume, sleep pause, history, layout, opacity, unified size, paste, temporary hide and command checks passed.")
    }
}

/// Serves a command typed after the executable name, without starting the menu bar app.
func serveCommandLine(_ arguments: [String]) {
    guard let command = arguments.first, !command.hasPrefix("-") else { return }
    if command == "help" {
        print(commandUsage)
        exit(0)
    }
    let store = FocusStore(defaults: .standard)
    var state = store.state
    do {
        let reply = try runCommand(arguments, on: &state, now: Date())
        if state != store.state {
            store.state = state
            guard UserDefaults.standard.synchronize() else { throw CommandError(message: "无法保存目标。") }
        }
        let json = try JSONSerialization.data(withJSONObject: reply,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: json, as: UTF8.self))
        exit(0)
    } catch {
        let message = (error as? CommandError)?.message ?? "\(error)"
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(1)
    }
}

serveCommandLine(Array(CommandLine.arguments.dropFirst()))

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = FocusApp()
app.delegate = delegate
app.run()

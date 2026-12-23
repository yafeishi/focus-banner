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
    /// When true the goal keeps running (or staying paused) but is omitted from the banner.
    var hiddenOnBanner: Bool?

    var isPaused: Bool { pausedAt != nil }
    var isHiddenOnBanner: Bool { hiddenOnBanner == true }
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

    mutating func setHidden(_ id: UUID, _ hidden: Bool) {
        guard let index = goals.firstIndex(where: { $0.id == id }) else { return }
        goals[index].hiddenOnBanner = hidden ? true : nil
    }

    mutating func setAllHidden(_ hidden: Bool) {
        for index in goals.indices { goals[index].hiddenOnBanner = hidden ? true : nil }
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
      FocusBanner rename <序号|id> <新标题>  修改目标标题，保留原计时
      FocusBanner pause <序号|id|all>    暂停计时
      FocusBanner resume <序号|id|all>   继续计时
      FocusBanner hide-goal <序号|id|all>  从提示条隐藏指定目标（不影响计时）
      FocusBanner show-goal <序号|id|all>  在提示条恢复显示指定目标
      FocusBanner history [条数]         查看已完成记录，可只取最近几条
      FocusBanner hide [分钟]            隐藏提示条：不填则直到 show；填分钟数则暂时隐藏
      FocusBanner show                   立即显示提示条
      FocusBanner status                 查看提示条的显示设置
      FocusBanner opacity <40-100>       设置提示条不透明度
      FocusBanner size <70-180>          设置提示条与字体大小
      FocusBanner click-through <on|off> 设置鼠标穿透
      FocusBanner fullscreen <on|off>    设置是否在全屏空间显示
      FocusBanner rows <3|5>             设置多目标显示数量
      FocusBanner reset-position         恢复顶部居中
    序号与 id 以 list 的输出为准。
    """

/// Reads and writes the display settings that the menu bar items control.
func displayStatus(in defaults: UserDefaults, now: Date = Date()) -> [String: Any] {
    let hiddenUntil = defaults.object(forKey: "bannerHiddenUntil") as? Date
    let visiblePreference = defaults.object(forKey: "bannerVisible") as? Bool ?? true
    let savedScale = defaults.integer(forKey: "bannerScale")
    let legacyFontScale = defaults.integer(forKey: "bannerFontScale")
    let scale = (70...180).contains(savedScale) ? savedScale : ((70...180).contains(legacyFontScale) ? legacyFontScale : 100)
    let opacity = defaults.integer(forKey: "bannerOpacity")
    let fullScreen = defaults.object(forKey: "showInFullScreen") as? Bool ?? true
    var status: [String: Any] = [
        "visible": visiblePreference && !(hiddenUntil.map { now < $0 } ?? false),
        "opacity": (40...100).contains(opacity) ? opacity : 100,
        "size": scale,
        "clickThrough": defaults.bool(forKey: "bannerClickThrough"),
        "fullScreen": fullScreen,
        "rows": defaults.integer(forKey: "goalRows") == 5 ? 5 : 3,
        "centered": defaults.object(forKey: "bannerPosition") == nil
    ]
    if let hiddenUntil, now < hiddenUntil {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        status["hiddenUntil"] = formatter.string(from: hiddenUntil)
    }
    return status
}

/// Applies one menu-style display command, or returns nil when it is not a display command.
func runDisplayCommand(_ arguments: [String], defaults: UserDefaults, now: Date = Date()) throws -> [String: Any]? {
    guard let command = arguments.first else { return nil }
    let rest = Array(arguments.dropFirst())
    func toggle(_ value: String?) throws -> Bool {
        switch value?.lowercased() ?? "" {
        case "on", "true", "1": return true
        case "off", "false", "0": return false
        default: throw CommandError(message: "用法：\(command) <on|off>。")
        }
    }
    switch command {
    case "hide":
        if let raw = rest.first {
            guard let minutes = Int(raw), minutes > 0 else {
                throw CommandError(message: "用法：hide [分钟数]，分钟数需要是正整数；不填则直到 show 才恢复。")
            }
            defaults.set(now.addingTimeInterval(TimeInterval(minutes * 60)), forKey: "bannerHiddenUntil")
        } else {
            defaults.removeObject(forKey: "bannerHiddenUntil")
            defaults.set(false, forKey: "bannerVisible")
        }
    case "show":
        defaults.removeObject(forKey: "bannerHiddenUntil")
        defaults.set(true, forKey: "bannerVisible")
    case "opacity":
        guard let raw = rest.first, let value = Int(raw), (40...100).contains(value) else {
            throw CommandError(message: "不透明度范围是 40–100。")
        }
        defaults.set(value, forKey: "bannerOpacity")
    case "size":
        guard let raw = rest.first, let value = Int(raw), (70...180).contains(value) else {
            throw CommandError(message: "显示大小范围是 70–180。")
        }
        defaults.set(value, forKey: "bannerScale")
        defaults.removeObject(forKey: "bannerFontScale")
    case "rows":
        guard let raw = rest.first, let value = Int(raw), value == 3 || value == 5 else {
            throw CommandError(message: "多目标显示数量只能是 3 或 5。")
        }
        defaults.set(value, forKey: "goalRows")
    case "click-through":
        defaults.set(try toggle(rest.first), forKey: "bannerClickThrough")
    case "fullscreen":
        defaults.set(try toggle(rest.first), forKey: "showInFullScreen")
    case "reset-position":
        defaults.removeObject(forKey: "bannerPosition")
        defaults.removeObject(forKey: "bannerDisplayUUID")
    case "status":
        break
    default:
        return nil
    }
    guard defaults.synchronize() else { throw CommandError(message: "无法保存显示设置。") }
    return ["display": displayStatus(in: defaults, now: now)]
}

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
    case "rename":
        let pieces = Array(arguments.dropFirst())
        guard pieces.count >= 2 else {
            throw CommandError(message: "用法：rename <序号|id> <新标题>。")
        }
        let chosen = try goal(pieces[0])
        let newTitle = pieces.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else { throw CommandError(message: "目标内容不能为空。") }
        state.saveGoal(newTitle, editing: chosen.id, now: now)
        reply["renamed"] = ["id": chosen.id.uuidString, "title": newTitle]
    case "pause", "resume":
        let paused = arguments.first == "pause"
        if target == "all" {
            state.setAllPaused(paused, now: now)
        } else {
            let chosen = try goal(target)
            if chosen.isPaused != paused { state.togglePause(chosen.id, now: now) }
        }
    case "hide-goal", "show-goal":
        let hidden = arguments.first == "hide-goal"
        guard !target.isEmpty else {
            throw CommandError(message: "用法：\(arguments.first ?? "") <序号|id|all>。")
        }
        if target == "all" {
            state.setAllHidden(hidden)
        } else {
            state.setHidden(try goal(target).id, hidden)
        }
        reply["hidden"] = hidden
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
        entry["hiddenOnBanner"] = goal.isHiddenOnBanner
        return entry
    }
    if let idleSince = state.idleSince { reply["idleSeconds"] = Int(max(0, now.timeIntervalSince(idleSince))) }
    return reply
}

struct ResizeEdges: OptionSet {
    let rawValue: Int
    static let left = ResizeEdges(rawValue: 1 << 0)
    static let right = ResizeEdges(rawValue: 1 << 1)
    static let top = ResizeEdges(rawValue: 1 << 2)
    static let bottom = ResizeEdges(rawValue: 1 << 3)
}

/// The frame at the start of a border drag, used to keep the opposite edge stationary.
struct ResizeAnchor {
    let edges: ResizeEdges
    let frame: NSRect
}

final class BannerSurface: NSView {
    private enum DragMode {
        case move
        case resize(ResizeEdges)
    }
    private struct DragStart {
        let pointer: NSPoint
        let origin: NSPoint
        let size: NSSize
        let percent: Int
    }
    private var dragStart: DragStart?
    private var dragMode: DragMode?
    var contextMenu: NSMenu?
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu }

    private var edgeZone: CGFloat { 10 * ((window as? BannerPanel)?.scaleFactor ?? 1) }
    /// True only while dragging the banner itself, so layout updates can still resize the window.
    var isDragging: Bool {
        if case .move? = dragMode { return true }
        return false
    }
    var isResizing: Bool {
        if case .resize? = dragMode { return true }
        return false
    }
    var didDrag: (() -> Void)?
    var didResize: ((Int) -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let zone = min(edgeZone, min(bounds.width, bounds.height) / 3)
        guard bounds.width > zone * 2, bounds.height > zone * 2 else { return }
        let w = bounds.width
        let h = bounds.height
        addCursorRect(NSRect(x: zone, y: zone, width: w - zone * 2, height: h - zone * 2), cursor: .openHand)
        addCursorRect(NSRect(x: 0, y: zone, width: zone, height: h - zone * 2), cursor: resizeCursor(for: .left))
        addCursorRect(NSRect(x: w - zone, y: zone, width: zone, height: h - zone * 2), cursor: resizeCursor(for: .right))
        addCursorRect(NSRect(x: zone, y: 0, width: w - zone * 2, height: zone), cursor: resizeCursor(for: .bottom))
        addCursorRect(NSRect(x: zone, y: h - zone, width: w - zone * 2, height: zone), cursor: resizeCursor(for: .top))
        addCursorRect(NSRect(x: 0, y: 0, width: zone, height: zone), cursor: resizeCursor(for: [.left, .bottom]))
        addCursorRect(NSRect(x: w - zone, y: h - zone, width: zone, height: zone),
                      cursor: resizeCursor(for: [.right, .top]))
        addCursorRect(NSRect(x: w - zone, y: 0, width: zone, height: zone), cursor: resizeCursor(for: [.right, .bottom]))
        addCursorRect(NSRect(x: 0, y: h - zone, width: zone, height: zone), cursor: resizeCursor(for: [.left, .top]))
    }

    private func resizeCursor(for edges: ResizeEdges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch (edges.contains(.left), edges.contains(.right), edges.contains(.top), edges.contains(.bottom)) {
            case (true, _, true, _): position = .topLeft
            case (_, true, true, _): position = .topRight
            case (true, _, _, true): position = .bottomLeft
            case (_, true, _, true): position = .bottomRight
            case (true, _, _, _): position = .left
            case (_, true, _, _): position = .right
            case (_, _, true, _): position = .top
            default: position = .bottom
            }
            return NSCursor.frameResize(position: position, directions: .all)
        }
        let horizontal = edges.contains(.left) || edges.contains(.right)
        let vertical = edges.contains(.top) || edges.contains(.bottom)
        if horizontal && vertical { return .resizeUpDown }
        return horizontal ? .resizeLeftRight : .resizeUpDown
    }

    /// Which border or corner sits under a point in view coordinates; empty means the middle area.
    func resizeEdges(at point: NSPoint) -> ResizeEdges {
        var edges: ResizeEdges = []
        if point.x <= edgeZone { edges.insert(.left) }
        if point.x >= bounds.width - edgeZone { edges.insert(.right) }
        if point.y <= edgeZone { edges.insert(.bottom) }
        if point.y >= bounds.height - edgeZone { edges.insert(.top) }
        return edges
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let point = convert(event.locationInWindow, from: nil)
        let edges = resizeEdges(at: point)
        dragMode = edges.isEmpty ? .move : .resize(edges)
        dragStart = DragStart(pointer: NSEvent.mouseLocation, origin: window.frame.origin,
                              size: window.frame.size, percent: (window as? BannerPanel)?.scalePercent ?? 100)
        (window as? BannerPanel)?.setResizeAnchor(edges.isEmpty ? nil : ResizeAnchor(edges: edges, frame: window.frame))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragStart, let dragMode else { return }
        let pointer = NSEvent.mouseLocation
        switch dragMode {
        case .move:
            window.setFrameOrigin(NSPoint(x: dragStart.origin.x + pointer.x - dragStart.pointer.x,
                                          y: dragStart.origin.y + pointer.y - dragStart.pointer.y))
        case .resize(let edges):
            let dx = pointer.x - dragStart.pointer.x
            let dy = pointer.y - dragStart.pointer.y
            var ratios: [CGFloat] = []
            if edges.contains(.right) { ratios.append((dragStart.size.width + dx) / max(1, dragStart.size.width)) }
            if edges.contains(.left) { ratios.append((dragStart.size.width - dx) / max(1, dragStart.size.width)) }
            if edges.contains(.top) { ratios.append((dragStart.size.height + dy) / max(1, dragStart.size.height)) }
            if edges.contains(.bottom) { ratios.append((dragStart.size.height - dy) / max(1, dragStart.size.height)) }
            guard !ratios.isEmpty else { return }
            let ratio = ratios.reduce(0, +) / CGFloat(ratios.count)
            let percent = min(180, max(70, Int((CGFloat(dragStart.percent) * ratio).rounded())))
            if percent != (window as? BannerPanel)?.scalePercent { didResize?(percent) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let dragStart, let mode = dragMode else { return }
        let panel = window as? BannerPanel
        self.dragStart = nil
        self.dragMode = nil
        panel?.setResizeAnchor(nil)
        if case .resize = mode {
            // Persist the anchored position even when the dragged edges kept the origin unchanged.
            didDrag?()
            window?.invalidateCursorRects(for: self)
        } else if let window, window.frame.origin != dragStart.origin {
            didDrag?()
        }
    }

    func cancelDrag() {
        dragMode = nil
        dragStart = nil
        (window as? BannerPanel)?.setResizeAnchor(nil)
    }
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
    private(set) var scalePercent: Int = 100
    var scaleFactor: CGFloat { appliedScale }
    private(set) var resizeAnchor: ResizeAnchor?
    private var idleLeadingConstraint: NSLayoutConstraint?
    private var idleTrailingConstraint: NSLayoutConstraint?

    func setResizeAnchor(_ anchor: ResizeAnchor?) { resizeAnchor = anchor }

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
        let leading = idleRow.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20)
        let trailing = idleRow.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20)
        idleLeadingConstraint = leading
        idleTrailingConstraint = trailing
        NSLayoutConstraint.activate([
            leading, trailing,
            idleRow.centerYAnchor.constraint(equalTo: background.centerYAnchor)
        ])

        countLabel.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        countLabel.textColor = NSColor(white: 0.82, alpha: 1)
        countLabel.alignment = .center
        background.addSubview(countLabel)
        goalClip.drawsBackground = false
        goalClip.wantsLayer = true
        let fade = CAGradientLayer()
        fade.colors = [NSColor.clear.cgColor, NSColor.white.cgColor, NSColor.white.cgColor, NSColor.clear.cgColor]
        fade.locations = [0, 0.08, 0.92, 1]
        goalClip.layer?.mask = fade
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

    var didResize: ((Int) -> Void)? {
        get { background.didResize }
        set { background.didResize = newValue }
    }

    var contextMenu: NSMenu? {
        get { background.contextMenu }
        set { background.contextMenu = newValue }
    }

    func applyAppearance(opacity: Int, clickThrough: Bool) {
        alphaValue = CGFloat(opacity) / 100
        if clickThrough { background.cancelDrag() }
        ignoresMouseEvents = clickThrough
    }

    /// Scales the banner and its type by the same amount, keeping text filled to the frame.
    func applyScale(_ percent: Int) {
        scalePercent = percent
        let scale = CGFloat(percent) / 100
        guard scale != appliedScale else { return }
        appliedScale = scale
        rowHeight = (34 * scale).rounded()
        idleRow.spacing = (16 * scale).rounded()
        idleLeadingConstraint?.constant = 20 * scale
        idleTrailingConstraint?.constant = -20 * scale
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
        let shown = state.goals.filter { !$0.isHiddenOnBanner }
        let hiddenCount = state.goals.count - shown.count
        let allHidden = hiddenCount > 0 && shown.isEmpty
        let titles = allHidden ? ["\(hiddenCount) 项已隐藏"] : shown.map { $0.isPaused ? "⏸ \($0.title)" : $0.title }
        let pausedFlags = allHidden ? [false] : shown.map(\.isPaused)
        let multiple = !allHidden && titles.count > 1
        let rows = multiple ? min(rowLimit, titles.count) : 0
        let listChanged = titles != displayedTitles || rows != visibleRows
        let duration = allHidden
            ? elapsedTime(state.goals.reduce(0) { $0 + $1.seconds(at: now) })
            : shown.first?.duration(at: now) ?? state.idleDuration(at: now) ?? "00:00:00"
        let timerWidthChanged = timerLabel.stringValue.count != duration.count

        if !multiple && timerLabel.stringValue != duration { timerLabel.stringValue = duration }
        if listChanged {
            idleRow.isHidden = multiple
            titleLabel.stringValue = allHidden ? titles[0] : (shown.first?.displayTitle ?? "无所事事")
            countLabel.isHidden = !multiple
            goalClip.isHidden = !multiple
            rebuildGoals(multiple ? titles : [], paused: multiple ? pausedFlags : [], rows: rows,
                         running: shown.filter { !$0.isPaused }.count, now: now)
        }

        let screenFrame = screen.frame
        let topInset = max(34, screen.safeAreaInsets.top + 8)
        if !multiple && (listChanged || timerWidthChanged) {
            measuredWidth = ceil(idleRow.fittingSize.width) + (40 * appliedScale).rounded()
        }
        let durationChanged = multiple && updateDurations(shown, now: now)
        let widthLimit = min(screenFrame.width - 24, appliedScale == 1 ? 1040 : (1040 * appliedScale).rounded())
        let width = min(measuredWidth + (multiple ? durationColumnWidth : 0), widthLimit)
        let singleHeight: CGFloat = appliedScale == 1 ? 60 : max(36, (60 * appliedScale).rounded())
        let listPadding: CGFloat = appliedScale == 1 ? 20 : max(12, (20 * appliedScale).rounded())
        let height = multiple ? CGFloat(rows) * rowHeight + listPadding : singleHeight
        // Allow parking the banner partly off-screen (e.g. only a third visible at the right edge),
        // while always keeping a grip-sized strip reachable and the menu bar item as a fallback.
        let minVisibleWidth = min(80, width * 0.25)
        let minVisibleHeight = min(36, height * 0.35)
        func clampX(_ raw: CGFloat) -> CGFloat {
            min(max(raw, screenFrame.minX + minVisibleWidth - width), screenFrame.maxX - minVisibleWidth)
        }
        func clampY(_ raw: CGFloat) -> CGFloat {
            min(max(raw, screenFrame.minY + minVisibleHeight - height), screenFrame.maxY - topInset - height)
        }
        let center = position.map { screenFrame.minX + $0.x * screenFrame.width } ?? screenFrame.midX
        let top = position.map { screenFrame.minY + $0.y * screenFrame.height } ?? screenFrame.maxY - topInset
        var x = clampX(center - width / 2)
        var y = clampY(top - height)
        if let anchor = resizeAnchor {
            if anchor.edges.contains(.left) { x = anchor.frame.maxX - width }
            else if anchor.edges.contains(.right) { x = anchor.frame.minX }
            if anchor.edges.contains(.top) { y = anchor.frame.minY }
            else if anchor.edges.contains(.bottom) { y = anchor.frame.maxY - height }
            x = clampX(x)
            y = clampY(y)
        }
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

    private func rebuildGoals(_ titles: [String], paused: [Bool], rows: Int, running: Int, now: Date) {
        (goalLabels + durationLabels).forEach { $0.removeFromSuperview() }
        firstVisibleGoal = 0
        nextScroll = titles.count > rows ? now.addingTimeInterval(3) : nil
        countLabel.stringValue = running == 0 ? "已暂停\n\(titles.count) 项"
            : running == titles.count ? "进行中\n\(running) 项"
            : "进行中 \(running)\n共 \(titles.count) 项"
        countLabel.maximumNumberOfLines = 2
        let scrollingTitles = titles.count > rows ? titles + titles.prefix(rows) : titles
        let scrollingPaused = paused.count > rows ? paused + paused.prefix(rows) : paused
        goalLabels = scrollingTitles.enumerated().map { index, title in
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: (24 * appliedScale).rounded(), weight: .semibold)
            label.textColor = scrollingPaused[index] ? NSColor(white: 0.48, alpha: 1) : .white
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            goalDocument.addSubview(label)
            return label
        }
        durationLabels = scrollingPaused.enumerated().map { index, isPaused in
            let label = NSTextField(labelWithString: "")
            label.font = durationFont
            label.textColor = isPaused ? NSColor(white: 0.4, alpha: 1) : NSColor(white: 0.8, alpha: 1)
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
        goalClip.layer?.mask?.frame = goalClip.bounds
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
    private var appliedFullScreen: Bool?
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
                FileHandle.standardError.write(Data("SMAppService failed (\(error)), falling back to LaunchAgent.\n".utf8))
                installLoginAgent()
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
        clickThroughItem.toolTip = "开启后提示条不接收鼠标事件；如需移动或缩放，请先关闭鼠标穿透"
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
            let displayMenu = NSMenu()
            for (index, goal) in goals.enumerated() {
                let visibleTitle = goal.title.count > 48 ? String(goal.title.prefix(48)) + "…" : goal.title
                let stateLabel = (goal.isPaused ? "暂停中" : "进行中") + (goal.isHiddenOnBanner ? "·已隐藏" : "")
                let numberedTitle = "\(index + 1). \(visibleTitle)（\(stateLabel)）"
                let endTitle = goals.count == 1 ? "结束当前目标（\(stateLabel)）" : "结束「\(numberedTitle)」"
                menu.insertItem(goalMenuItem(endTitle, goal: goal, action: #selector(endGoal(_:))), at: index + 1)
                editMenu.addItem(goalMenuItem(numberedTitle, goal: goal, action: #selector(editGoal(_:))))
                let pauseAction = goal.isPaused ? "继续" : "暂停"
                pauseMenu.addItem(goalMenuItem("\(pauseAction)「\(numberedTitle)」", goal: goal,
                                             action: #selector(togglePause(_:))))
                let displayAction = goal.isHiddenOnBanner ? "显示" : "隐藏"
                displayMenu.addItem(goalMenuItem("\(displayAction)「\(numberedTitle)」", goal: goal,
                                                 action: #selector(toggleGoalHidden(_:))))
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
            let displayItem = NSMenuItem(title: "在提示条中显示或隐藏", action: nil, keyEquivalent: "")
            displayItem.submenu = displayMenu
            controls.append(displayItem)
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
        showItem.state = (defaults.bool(forKey: "bannerVisible") && !isSnoozed()) ? .on : .off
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

    private func updateStatusItem() {
        let shown = defaults.bool(forKey: "bannerVisible") && !isSnoozed()
        statusItem?.button?.alphaValue = shown ? 1 : 0.4
        statusItem?.button?.toolTip = shown ? "专注提示" : "专注提示（已隐藏）"
    }

    @objc private func updateBanner() {
        updateStatusItem()
        let screens = NSScreen.screens
        let savedDisplay = defaults.string(forKey: "bannerDisplayUUID")
        let savedScreen = savedDisplay.flatMap { uuid in screens.first { $0.displayUUID == uuid } }
        guard defaults.bool(forKey: "bannerVisible"), !isSnoozed(), let screen = savedScreen ?? screens.first else {
            if banner?.isVisible == true { banner?.orderOut(nil) }
            return
        }
        let fullScreen = defaults.object(forKey: "showInFullScreen") as? Bool ?? true
        if banner == nil || appliedFullScreen != fullScreen {
            banner?.orderOut(nil)
            let panel = BannerPanel()
            panel.contextMenu = statusItem?.menu
            panel.setShowsInFullScreen(fullScreen)
            panel.didDrag = { [weak self] in self?.saveBannerPosition() }
            panel.didResize = { [weak self] percent in
                guard let self else { return }
                self.defaults.set(percent, forKey: "bannerScale")
                self.defaults.removeObject(forKey: "bannerFontScale")
                self.updateBanner()
            }
            banner = panel
            appliedFullScreen = fullScreen
        }
        banner?.applyAppearance(opacity: bannerOpacity, clickThrough: clickThrough)
        banner?.applyScale(bannerScale)
        let landingPosition = savedDisplay == nil || savedScreen != nil ? position : nil
        banner?.render(state: store.state, on: screen, position: landingPosition, rowLimit: rowLimit)
        if banner?.isVisible == false { banner?.orderFrontRegardless() }
    }

    @objc private func toggleBanner() {
        let bannerShown = defaults.bool(forKey: "bannerVisible") && !isSnoozed()
        defaults.removeObject(forKey: "bannerHiddenUntil")
        defaults.set(!bannerShown, forKey: "bannerVisible")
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

    @objc private func toggleGoalHidden(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID,
              let goal = store.state.goals.first(where: { $0.id == id }) else { return }
        store.state.setHidden(id, !goal.isHiddenOnBanner)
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
        check((183...184).contains(Int(panel.frame.height)), "banner and type scale together")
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
        let grip = min(80, panel.frame.width * 0.25)
        let parkRight = NSPoint(x: 1.2, y: 0.95)
        panel.render(state: testStore.state, on: screen, position: parkRight, now: start)
        let visibleRight = screen.frame.maxX - panel.frame.minX
        check(panel.frame.maxX > screen.frame.maxX && abs(visibleRight - grip) <= 1,
              "the banner can be parked mostly off the right edge with a reachable strip left on screen")
        let parkLeft = NSPoint(x: -0.2, y: 0.95)
        panel.render(state: testStore.state, on: screen, position: parkLeft, now: start)
        check(panel.frame.minX < screen.frame.minX && abs((panel.frame.maxX - screen.frame.minX) - grip) <= 1,
              "the banner can also be parked mostly off the left edge")
        panel.render(state: testStore.state, on: screen, now: start)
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
        let scaledHeight = testApp.banner?.frame.height ?? 0
        check(testDefaults.integer(forKey: "bannerScale") == 150
              && testDefaults.object(forKey: "bannerFontScale") == nil
              && (90...91).contains(Int(scaledHeight)),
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
        var renameState = FocusState(now: start)
        renameState.saveGoal("旧名字", now: start)
        let renameID = renameState.goals[0].id
        let beforeRename = renameState.goals[0].duration(at: start.addingTimeInterval(30))
        let renameReply = try? runCommand(["rename", "1", "新", "名字"], on: &renameState,
                                          now: start.addingTimeInterval(30))
        check(renameState.goals[0].title == "新 名字" && renameState.goals[0].id == renameID
              && renameState.goals[0].duration(at: start.addingTimeInterval(30)) == beforeRename
              && renameReply?["renamed"] != nil,
              "rename changes only the goal title and keeps the timer")
        check((try? runCommand(["rename", "1", " "], on: &renameState, now: start)) == nil
              && renameState.goals[0].title == "新 名字",
              "an empty rename leaves the goal unchanged")
        _ = try? runDisplayCommand(["hide"], defaults: testDefaults, now: start)
        check(testDefaults.object(forKey: "bannerVisible") as? Bool == false
              && displayStatus(in: testDefaults, now: start)["visible"] as? Bool == false,
              "hide without minutes hides the banner until shown")
        _ = try? runDisplayCommand(["show"], defaults: testDefaults, now: start)
        check(testDefaults.object(forKey: "bannerHiddenUntil") == nil
              && testDefaults.object(forKey: "bannerVisible") as? Bool == true
              && displayStatus(in: testDefaults, now: start)["visible"] as? Bool == true,
              "show restores the banner immediately")
        _ = try? runDisplayCommand(["hide", "15"], defaults: testDefaults, now: start)
        let hiddenUntil = testDefaults.object(forKey: "bannerHiddenUntil") as? Date
        check(hiddenUntil == start.addingTimeInterval(900)
              && displayStatus(in: testDefaults, now: start)["visible"] as? Bool == false
              && displayStatus(in: testDefaults, now: start.addingTimeInterval(901))["visible"] as? Bool == true,
              "hide with minutes sets a temporary deadline")
        _ = try? runDisplayCommand(["show"], defaults: testDefaults, now: start)
        _ = try? runDisplayCommand(["opacity", "60"], defaults: testDefaults, now: start)
        _ = try? runDisplayCommand(["size", "150"], defaults: testDefaults, now: start)
        _ = try? runDisplayCommand(["rows", "5"], defaults: testDefaults, now: start)
        _ = try? runDisplayCommand(["click-through", "on"], defaults: testDefaults, now: start)
        let settings = displayStatus(in: testDefaults, now: start)
        check(settings["opacity"] as? Int == 60 && settings["size"] as? Int == 150
              && settings["rows"] as? Int == 5 && settings["clickThrough"] as? Bool == true,
              "display commands change the same settings as the menu")
        check((try? runDisplayCommand(["opacity", "10"], defaults: testDefaults, now: start)) == nil
              && testDefaults.integer(forKey: "bannerOpacity") == 60,
              "out-of-range display settings are rejected without changing anything")
        _ = try? runDisplayCommand(["hide"], defaults: testDefaults, now: Date())
        testApp.tick()
        check(testApp.banner?.isVisible == false, "the running app hides after the CLI hide command")
        _ = try? runDisplayCommand(["show"], defaults: testDefaults, now: Date())
        testApp.tick()
        check(testApp.banner?.isVisible == true, "the running app shows the banner after the CLI show command")
        _ = try? runDisplayCommand(["fullscreen", "off"], defaults: testDefaults, now: Date())
        testApp.tick()
        check(testApp.banner?.collectionBehavior.contains(.fullScreenAuxiliary) == false,
              "the fullscreen command reaches the running banner")
        var menuState = FocusState(now: start)
        menuState.saveGoal("运行中的目标", now: start)
        menuState.saveGoal("暂停的目标", now: start)
        menuState.togglePause(menuState.goals[1].id, now: start)
        testApp.store.state = menuState
        let goalMenu = NSMenu()
        for _ in 1...10 { goalMenu.addItem(NSMenuItem(title: "", action: nil, keyEquivalent: "")) }
        testApp.menuNeedsUpdate(goalMenu)
        let endTitles = goalMenu.items.map(\.title).filter { $0.hasPrefix("结束「") }
        check(endTitles.count == 2 && endTitles[0].contains("（进行中）") && endTitles[1].contains("（暂停中）"),
              "menu goal items show whether each goal is running or paused")
        let surface = BannerSurface(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        check(surface.resizeEdges(at: NSPoint(x: 150, y: 50)).isEmpty,
              "dragging the middle of the banner moves it instead of resizing")
        check(surface.resizeEdges(at: NSPoint(x: 3, y: 50)) == [.left]
              && surface.resizeEdges(at: NSPoint(x: 297, y: 50)) == [.right]
              && surface.resizeEdges(at: NSPoint(x: 150, y: 3)) == [.bottom]
              && surface.resizeEdges(at: NSPoint(x: 150, y: 97)) == [.top],
              "each border has a resize zone")
        check(surface.resizeEdges(at: NSPoint(x: 2, y: 2)) == [.left, .bottom]
              && surface.resizeEdges(at: NSPoint(x: 298, y: 98)) == [.right, .top],
              "corners resize from two directions at once")
        panel.applyScale(150)
        check(panel.scalePercent == 150, "the panel exposes the current scale for border dragging")
        let anchorFrame = NSRect(x: 300, y: 200, width: 300, height: 122)
        panel.setResizeAnchor(ResizeAnchor(edges: [.left, .top], frame: anchorFrame))
        panel.render(state: testStore.state, on: screen, position: NSPoint(x: 0.5, y: 0.5), now: start)
        check(abs(panel.frame.maxX - anchorFrame.maxX) <= 1 && abs(panel.frame.minY - anchorFrame.minY) <= 1,
              "border resizing keeps the opposite edges stationary")
        panel.setResizeAnchor(nil)
        let panelMenu = NSMenu()
        panel.contextMenu = panelMenu
        check(panel.contentView?.menu(for: NSEvent()) === panelMenu, "right-clicking the banner opens the menu")
        var mixed = FocusState(now: start)
        mixed.saveGoal("进行中一", now: start)
        mixed.saveGoal("进行中二", now: start)
        mixed.saveGoal("已暂停的", now: start)
        mixed.togglePause(mixed.goals[2].id, now: start)
        panel.render(state: mixed, on: screen, rowLimit: 3, now: start)
        func labels(in view: NSView) -> [NSTextField] {
            view.subviews.compactMap { $0 as? NSTextField } + view.subviews.flatMap { labels(in: $0) }
        }
        let goalTexts = panel.contentView.map { labels(in: $0).map(\.stringValue) } ?? []
        let countText = goalTexts.first { $0.hasPrefix("进行中 ") || $0.hasPrefix("已暂停\n") }
        check(countText?.contains("进行中 2") == true && countText?.contains("共 3 项") == true
              && goalTexts.contains { $0.hasPrefix("⏸ 已暂停的") },
              "mixed pause state is shown in the counter and with a dimmed marker on each goal")
        panel.applyScale(100)
        testDefaults.set(true, forKey: "bannerVisible")
        testDefaults.set(Date().addingTimeInterval(600), forKey: "bannerHiddenUntil")
        testApp.menuNeedsUpdate(goalMenu)
        check(showItem.state == .off,
              "the show menu item reflects temporary hiding")
        testApp.toggleBanner()
        check(testDefaults.object(forKey: "bannerHiddenUntil") == nil
              && testDefaults.bool(forKey: "bannerVisible") == true && testApp.banner?.isVisible == true,
              "toggling while snoozed restores the banner")
        testApp.toggleBanner()
        check(testDefaults.bool(forKey: "bannerVisible") == false && testApp.banner?.isVisible == false,
              "toggling again hides until manually restored")
        testApp.toggleBanner()
        check(testDefaults.bool(forKey: "bannerVisible") == true, "toggling once more restores the banner")
        var hiddenState = FocusState(now: start)
        hiddenState.saveGoal("上屏目标", now: start)
        hiddenState.saveGoal("隐藏目标", now: start)
        let hiddenID = hiddenState.goals[1].id
        let hideReply = try? runCommand(["hide-goal", "2"], on: &hiddenState, now: start.addingTimeInterval(7))
        check(hiddenState.goals[1].isHiddenOnBanner && !hiddenState.goals[0].isHiddenOnBanner
              && !hiddenState.goals[1].isPaused
              && hiddenState.goals[1].duration(at: start.addingTimeInterval(7)) == "00:00:07"
              && (hideReply?["goals"] as? [[String: Any]])?.map { $0["hiddenOnBanner"] as? Bool } == [false, true],
              "hiding one goal keeps its timer running and reports its hidden flag")
        panel.render(state: hiddenState, on: screen, rowLimit: 3, now: start.addingTimeInterval(7))
        let visibleTexts = panel.contentView.map { labels(in: $0).map(\.stringValue) } ?? []
        check(!visibleTexts.contains { $0.contains("隐藏目标") } && visibleTexts.contains { $0.contains("上屏目标") },
              "the banner omits a hidden goal while showing the remaining one")
        _ = try? runCommand(["hide-goal", "all"], on: &hiddenState, now: start.addingTimeInterval(8))
        panel.render(state: hiddenState, on: screen, rowLimit: 3, now: start.addingTimeInterval(8))
        let allHiddenTexts = panel.contentView.map { labels(in: $0).map(\.stringValue) } ?? []
        check(allHiddenTexts.contains("2 项已隐藏"), "hiding every goal shows a compact summary instead of a blank banner")
        menuState = hiddenState
        testApp.store.state = menuState
        let hiddenMenu = NSMenu()
        for _ in 1...10 { hiddenMenu.addItem(NSMenuItem(title: "", action: nil, keyEquivalent: "")) }
        testApp.menuNeedsUpdate(hiddenMenu)
        let hiddenLabels = hiddenMenu.items.map(\.title)
            + hiddenMenu.items.flatMap { $0.submenu?.items.map(\.title) ?? [] }
        check(hiddenLabels.contains { $0.contains("·已隐藏") }
              && hiddenLabels.contains { $0.hasPrefix("显示「") && $0.contains("隐藏目标") },
              "the menu marks hidden goals and offers a way to show them again")
        let displaySubmenu = hiddenMenu.items.compactMap { $0.submenu }.first { $0.items.contains { $0.action == #selector(toggleGoalHidden(_:)) } }
        check(displaySubmenu != nil, "the menu exposes per-goal display toggles")
        _ = try? runCommand(["show-goal", hiddenID.uuidString], on: &hiddenState, now: start.addingTimeInterval(9))
        check(!hiddenState.goals[1].isHiddenOnBanner, "show-goal restores a hidden goal by id")
        _ = try? runCommand(["show-goal", "all"], on: &hiddenState, now: start.addingTimeInterval(10))
        check(hiddenState.goals.allSatisfy { !$0.isHiddenOnBanner }, "show-goal all restores every goal")
        check((try? runCommand(["hide-goal", "empty"], on: &hiddenState, now: start)) == nil,
              "an invalid hide-goal argument changes nothing")
        print("Parallel timers, pause/resume, sleep pause, history, layout, opacity, unified size, rename, per-goal banner visibility, display commands, menu state labels, anchored border resize, right-click menu, mixed pause display, paste, temporary hide and command checks passed.")
    }
}

/// Installs a user LaunchAgent with RunAtLoad so the app starts after each login.
func installLoginAgent() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let agentDir = home.appendingPathComponent("Library/LaunchAgents")
    let plistURL = agentDir.appendingPathComponent("local.workbuddy.focusbanner.plist")
    let appPath = Bundle.main.bundleURL.pathExtension == "app"
        ? Bundle.main.bundlePath
        : home.appendingPathComponent("Applications/专注提示.app").path
    let content = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>local.workbuddy.focusbanner</string>
        <key>ProgramArguments</key>
        <array>
            <string>/usr/bin/open</string>
            <string>-g</string>
            <string>\(appPath)</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
    </dict>
    </plist>
    """
    do {
        try FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
        try content.write(to: plistURL, atomically: true, encoding: .utf8)
    } catch {
        FileHandle.standardError.write(Data("无法写入登录代理：\(error)\n".utf8))
        exit(1)
    }
    func launchctl(_ args: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        try? process.run()
        process.waitUntilExit()
    }
    let uid = String(getuid())
    launchctl(["bootout", "gui/\(uid)/local.workbuddy.focusbanner"])
    launchctl(["bootstrap", "gui/\(uid)", plistURL.path])
    print("登录代理已安装：\(plistURL.path)")
    print("若本次会话提示加载失败，下次登录时会自动启动。")
    exit(0)
}

/// Serves a command typed after the executable name, without starting the menu bar app.
func serveCommandLine(_ arguments: [String]) {
    if arguments.contains("--install-login-agent") { installLoginAgent() }
    guard let command = arguments.first, !command.hasPrefix("-") else { return }
    if command == "help" {
        print(commandUsage)
        exit(0)
    }
    func emit(_ reply: [String: Any]) throws {
        let json = try JSONSerialization.data(withJSONObject: reply,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: json, as: UTF8.self))
    }
    do {
        if let displayReply = try runDisplayCommand(arguments, defaults: .standard) {
            try emit(displayReply)
            exit(0)
        }
        let store = FocusStore(defaults: .standard)
        var state = store.state
        let reply = try runCommand(arguments, on: &state, now: Date())
        if state != store.state {
            store.state = state
            guard UserDefaults.standard.synchronize() else { throw CommandError(message: "无法保存目标。") }
        }
        try emit(reply)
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

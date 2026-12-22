// Detects meetings starting and stopping, and prints one event per line.
//
//   START<TAB>app=zoom.us<TAB>window=Zoom Meeting<TAB>title=SDK Sync<TAB>attendees=Priya, Arjun
//   STOP
//
// The microphone is the trigger. The confirmation is an on-screen meeting
// window, or an app on the microphone that opens it only for a call. The
// microphone alone is not enough: Voice Memos, Siri and QuickTime all open
// it, and none of them is a meeting.
//
// The calendar only supplies the title and the attendees. A denied calendar
// permission degrades the event, it never stops detection.
//
// Usage: watcher [--ignore-while <path>] [--self-test]

import CoreAudio
import CoreGraphics
import EventKit
import Foundation

// MARK: - Pure model

/// The on-screen window that made us call this a meeting.
struct MeetingWindow: Equatable {
    let owner: String
    let name: String
}

enum MeetingEvent: Equatable {
    case start(MeetingWindow)
    case stop
}

/// True when this window belongs to a meeting that is in progress.
///
/// Every rule needs the window name, not only the owner. A running Zoom or
/// Teams app with no call open shows its own name in the title bar, and we
/// must not record that.
func classifyWindow(owner: String, name: String) -> Bool {
    let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

    func ownerHas(_ needle: String) -> Bool { owner.range(of: needle, options: .caseInsensitive) != nil }
    func nameHas(_ needle: String) -> Bool { name.range(of: needle, options: .caseInsensitive) != nil }

    if ownerHas("zoom") && nameHas("Zoom Meeting") { return true }

    // Google Meet titles its tab "Meet - <name>", with either dash, in any
    // browser. The owner is the browser, so the name is the only signal.
    // Anchored at the start, because anywhere in the title also matched a
    // document called "Sprint Meet - agenda" in any app at all.
    if name.hasPrefix("Meet – ") || name.hasPrefix("Meet - ") { return true }

    if ownerHas("Slack") && nameHas("Huddle") { return true }

    // Teams and Webex both name the window after the call. A window that
    // carries only the name of the app is an app that is open, not a call.
    if ownerHas("Microsoft Teams") || ownerHas("Webex") {
        return !name.isEmpty && name.compare(owner, options: .caseInsensitive) != .orderedSame
    }

    return false
}

/// A process on the microphone. A browser or an Electron app captures audio
/// in a helper it started, so the parent's pid is the one that owns windows.
struct MicHolder: Equatable {
    let bundleID: String
    let pid: pid_t
    let parentPID: pid_t

    func owns(_ window: ScreenWindow) -> Bool {
        window.ownerPID == pid || window.ownerPID == parentPID
    }
}

struct ScreenWindow: Equatable {
    let owner: String
    let ownerPID: pid_t
    let name: String
}

/// Apps that open the microphone only for a call. A Slack huddle runs inside
/// the main Slack window, which is named after the channel on show, so no
/// window rule can see it. Zoom names its window "Zoom Meeting" only in some
/// versions and layouts.
let callOnlyApps: [(bundlePrefix: String, owner: String, name: String)] = [
    ("com.tinyspeck.slackmacgap", "Slack", "Slack huddle"),
    ("us.zoom.", "zoom.us", "Zoom Meeting"),
]

/// The meeting behind the microphone, or nil when nothing says there is one.
func findMeeting(holders: [MicHolder], windows: [ScreenWindow]) -> MeetingWindow? {
    if let window = windows.first(where: { classifyWindow(owner: $0.owner, name: $0.name) }) {
        return MeetingWindow(owner: window.owner, name: window.name)
    }
    for holder in holders {
        if let app = callOnlyApps.first(where: { holder.bundleID.hasPrefix($0.bundlePrefix) }) {
            return MeetingWindow(owner: app.owner, name: app.name)
        }
    }
    // Teams on the web keeps "Microsoft Teams" in every tab title, idle or
    // not, so the tab counts only while its own browser holds the microphone.
    let teamsTab = windows.first { window in
        window.name.range(of: "Microsoft Teams", options: .caseInsensitive) != nil
            && holders.contains { $0.owns(window) }
    }
    return teamsTab.map { MeetingWindow(owner: $0.owner, name: $0.name) }
}

/// The bundle id prefix of the app in the meeting. Nil for Safari, whose audio process owns no window.
func findMeetingApp(holders: [MicHolder], windows: [ScreenWindow]) -> String? {
    for holder in holders where !holder.bundleID.isEmpty {
        if let app = callOnlyApps.first(where: { holder.bundleID.hasPrefix($0.bundlePrefix) }) {
            return app.bundlePrefix
        }
        let ownsMeeting = windows.contains { window in
            holder.owns(window) && findMeeting(holders: [holder], windows: [window]) != nil
        }
        if ownsMeeting { return holder.bundleID }
    }
    return nil
}

/// Whether a meeting is on the microphone, because another note taker can stay on it after the call.
struct MeetingMicrophone {
    private var app: String?
    private var leftovers: Set<String> = []

    mutating func isActive(holders: [MicHolder], windows: [ScreenWindow], inMeeting: Bool) -> Bool {
        let ids = Set(holders.map(\.bundleID))
        leftovers.formIntersection(ids)
        if !inMeeting && app == nil {
            app = findMeetingApp(holders: holders, windows: windows)
        }
        guard let app else { return !ids.isSubset(of: leftovers) }
        if ids.contains(where: { $0.hasPrefix(app) }) { return true }
        if !inMeeting {
            leftovers = ids
            self.app = nil
        }
        return false
    }
}

/// Says once per stretch of microphone use that something holds it and no
/// rule calls it a meeting, so a missed call is seen while it is still on.
struct MissedCallNotice {
    static let after: TimeInterval = 30

    private var since: Date?
    private var said = false

    mutating func update(unmatched: Bool, now: Date) -> Bool {
        guard unmatched else {
            since = nil
            said = false
            return false
        }
        guard let since else {
            self.since = now
            return false
        }
        guard !said, now.timeIntervalSince(since) >= Self.after else { return false }
        said = true
        return true
    }
}

/// Decides when a meeting starts and stops. Pure on purpose: no timers, no
/// Core Audio, no clock of its own, so `--self-test` can drive it.
///
/// `ignoreActive` is our own recorder holding the microphone. It blocks a
/// start but never a stop, otherwise we would record ourselves recording.
struct MeetingStateMachine {
    /// A meeting app drops the microphone for a moment when the audio device
    /// changes: 0.21s at worst over nine measured switches. Leaving one call
    /// and joining the next took 8.44s at its fastest over five. This sits
    /// between them. At 20s it swallowed every handover, so back-to-back
    /// meetings became one recording.
    static let stopDebounce: TimeInterval = 5

    /// A meeting still running after this long is a recorder nobody stopped.
    /// Ending it writes up what there is and frees the next one to start.
    static let maxMeeting: TimeInterval = 4 * 60 * 60

    private(set) var inMeeting = false
    private var quietSince: Date?
    private var startedAt: Date?
    private var stoppedByHand = false

    private mutating func finish() -> MeetingEvent {
        inMeeting = false
        quietSince = nil
        startedAt = nil
        return .stop
    }

    mutating func update(
        micActive: Bool,
        meetingWindow: MeetingWindow?,
        ignoreActive: Bool,
        stopRequested: Bool,
        now: Date
    ) -> MeetingEvent? {
        guard inMeeting else {
            // `qn stop` means stop, so nothing starts again until the call it
            // ended is over. Without this the next tick sees the same live
            // microphone and the same window, and records straight over it.
            if !micActive { stoppedByHand = false }
            guard !stoppedByHand, micActive, !ignoreActive,
                  let window = meetingWindow else { return nil }
            inMeeting = true
            quietSince = nil
            startedAt = now
            return .start(window)
        }

        if stopRequested {
            stoppedByHand = true
            return finish()
        }

        // The cap does not set `stoppedByHand`: a meeting still running after
        // four hours should be cut and carried on, not abandoned.
        if let startedAt, now.timeIntervalSince(startedAt) >= Self.maxMeeting { return finish() }

        // Inside a meeting the window may be minimised or renamed, so only the
        // microphone decides the end.
        if micActive {
            quietSince = nil
            return nil
        }

        guard let since = quietSince else {
            quietSince = now
            return nil
        }
        guard now.timeIntervalSince(since) >= Self.stopDebounce else { return nil }

        return finish()
    }
}

// MARK: - Event output

/// Tabs separate the fields and newlines separate the events, so no value may
/// contain either one.
func sanitize(_ value: String) -> String {
    var out = ""
    for character in value {
        out.append(character.isNewline || character == "\t" ? " " : character)
    }
    return out.trimmingCharacters(in: .whitespaces)
}

func emit(_ line: String) {
    // The reader is a pipe, and a pipe makes stdout block-buffered. Write the
    // bytes ourselves so every event leaves the process the moment it happens.
    FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

func startLine(window: MeetingWindow, title: String?, attendees: [String]) -> String {
    var fields = ["START", "app=" + sanitize(window.owner), "window=" + sanitize(window.name)]
    if let title, !title.isEmpty {
        fields.append("title=" + sanitize(title))
    }
    if !attendees.isEmpty {
        fields.append("attendees=" + sanitize(attendees.joined(separator: ", ")))
    }
    return fields.joined(separator: "\t")
}

func note(_ message: String) {
    FileHandle.standardError.write("watcher: \(message)\n".data(using: .utf8)!)
}

// MARK: - Microphone

/// Reports whether anything except our own recorder is on the microphone.
///
/// Asking the device instead — `kAudioDevicePropertyDeviceIsRunningSomewhere`
/// — cannot answer that, because our recorder is on the microphone too. The
/// flag stayed true for the whole meeting, the quiet the stop waits for never
/// came, and on the built-in microphone a call never ended at all. Bluetooth
/// earbuds hid it: they drop their link when the meeting app lets go.
///
/// So the question is per process. A device listener still wakes the poll
/// early, and re-attaches when macOS moves to another input device.
final class MicMonitor {
    private let lock = NSLock()
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var listener: AudioObjectPropertyListenerBlock?
    private let onChange: () -> Void

    private static var runningAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    /// Bundle ids that hold the microphone without a meeting behind them.
    ///
    /// ScreenCaptureKit takes the microphone through replayd, so our own
    /// recorder appears under Apple's name here and not ours. Measured with the
    /// recorder running and no meeting app open: the only process on the input
    /// was com.apple.replayd. Any other ScreenCaptureKit capture is hidden with
    /// it, which is right: a screen recording is not a meeting.
    ///
    /// The Sound pane of System Settings opens the input to draw its level
    /// meter, and keeps it for as long as the pane shows. One left open at
    /// 15:07 on 2026-09-17 held the input all afternoon. The call that ended at
    /// 16:19 never looked quiet, so the watch never stopped it, and the
    /// recorder ran on into an empty room until someone quit it by hand.
    static let neverAMeeting: Set<String> = [
        "com.apple.replayd",
        "com.apple.Sound-Settings.extension",
    ]

    /// Whether a process on the input can mean a meeting is running.
    ///
    /// An id this does not know is a meeting. A stranger on the microphone
    /// costs a recording that runs too long, which `qn redo` can still write
    /// up. Guessing the other way costs the meeting itself.
    static func countsAsMeeting(_ bundleID: String) -> Bool {
        !neverAMeeting.contains(bundleID)
    }

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    /// Every process on the microphone that could be a meeting.
    func holders() -> [MicHolder] {
        followDefaultDevice()
        return Self.audioProcesses().compactMap { process in
            guard Self.isOnInput(process) else { return nil }
            let bundleID = Self.bundleID(process)
            guard Self.countsAsMeeting(bundleID) else { return nil }
            let pid = Self.pid(process)
            return MicHolder(bundleID: bundleID, pid: pid, parentPID: Self.parentPID(of: pid))
        }
    }

    private static func pid(_ process: AudioObjectID) -> pid_t {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : -1
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        guard pid > 0 else { return -1 }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return -1 }
        return info.kp_eproc.e_ppid
    }

    /// Keeps the wake-up listener on whichever device macOS now calls default.
    private func followDefaultDevice() {
        let current = Self.defaultInputDevice()
        lock.lock()
        defer { lock.unlock() }
        guard current != device else { return }
        removeListener()
        device = current
        addListener()
    }

    /// Every process Core Audio knows about. Empty when it will not say.
    private static func audioProcesses() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else {
            return []
        }
        var found = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &found) == noErr else {
            return []
        }
        return found
    }

    private static func isOnInput(_ process: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    private static func bundleID(_ process: AudioObjectID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(process, &address, 0, nil, &size, $0)
        }
        return status == noErr ? (name as String) : ""
    }

    private func addListener() {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange() }
        let status = AudioObjectAddPropertyListenerBlock(device, &Self.runningAddress, .main, block)
        if status == noErr {
            listener = block
        } else {
            note("cannot observe the microphone (\(status)); falling back to polling")
        }
    }

    private func removeListener() {
        guard let listener, device != AudioObjectID(kAudioObjectUnknown) else { return }
        AudioObjectRemovePropertyListenerBlock(device, &Self.runningAddress, .main, listener)
        self.listener = nil
    }

    private static func defaultInputDevice() -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
    }
}

// MARK: - Windows

/// Every on-screen window, front to back.
func onScreenWindows() -> [ScreenWindow] {
    guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    return windows.map { window in
        // Without Screen Recording permission macOS hides every window name,
        // and then no rule can match. `--check-permission` is how `qn doctor`
        // asks, so the answer comes from this binary rather than a guess.
        ScreenWindow(
            owner: window[kCGWindowOwnerName as String] as? String ?? "",
            ownerPID: window[kCGWindowOwnerPID as String] as? pid_t ?? -1,
            name: window[kCGWindowName as String] as? String ?? "")
    }
}

// MARK: - Calendar

/// Names the meeting from the calendar. Optional enrichment: any failure here
/// returns nothing and the START event simply carries fewer fields.
final class CalendarLookup {
    private let store = EKEventStore()
    private var authorized = false
    private var complained = false

    /// Joining early and joining late are both normal, so the calendar entry
    /// is allowed to be a little out of step with the microphone.
    private let earlyTolerance: TimeInterval = 5 * 60
    private let lateTolerance: TimeInterval = 15 * 60

    init() {
        requestAccess()
    }

    private func requestAccess() {
        let done = DispatchSemaphore(value: 0)
        store.requestFullAccessToEvents { [weak self] granted, error in
            self?.authorized = granted
            if !granted {
                self?.complain(error?.localizedDescription ?? "permission denied")
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
    }

    private func complain(_ reason: String) {
        guard !complained else { return }
        complained = true
        note("no calendar access (\(reason)); events will have no title or attendees")
    }

    /// Returns the title and the attendee names of the event covering `now`.
    func describe(at now: Date) -> (title: String, attendees: [String])? {
        guard authorized else { return nil }

        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-4 * 60 * 60),
            end: now.addingTimeInterval(4 * 60 * 60),
            calendars: nil)

        let candidates = store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled }
            .filter { event in
                guard let start = event.startDate, let end = event.endDate else { return false }
                return now >= start - earlyTolerance && now <= end + lateTolerance
            }

        // A day holds overlapping entries, so prefer the one that started last
        // before now: that is the call the user just joined.
        guard let event = candidates.max(by: { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }) else {
            return nil
        }

        let attendees = (event.attendees ?? [])
            .filter { !$0.isCurrentUser }
            .compactMap { $0.name }
            .filter { !$0.isEmpty }
        return (event.title ?? "", attendees)
    }
}

// MARK: - Self-test

/// Exercises the two pure parts. Everything else needs a microphone, a screen
/// and a calendar, so it stays out of here.
func runSelfTest() -> Int32 {
    var failures = 0
    func check(_ name: String, _ passed: Bool) {
        failures += passed ? 0 : 1
        emit("\(passed ? "ok  " : "FAIL") \(name)")
    }

    let zoom = MeetingWindow(owner: "zoom.us", name: "Zoom Meeting")
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // Who on the microphone means a meeting. Only the end of a call reads this:
    // one holder that is never dropped keeps every call open for ever.
    check("our own capture is not a meeting",
          !MicMonitor.countsAsMeeting("com.apple.replayd"))
    check("the Sound settings pane is not a meeting",
          !MicMonitor.countsAsMeeting("com.apple.Sound-Settings.extension"))
    check("a meeting app on the microphone is a meeting",
          MicMonitor.countsAsMeeting("us.zoom.xos"))
    // A browser call is on the helper, not the browser. Both must pass.
    check("a browser helper on the microphone is a meeting",
          MicMonitor.countsAsMeeting("com.brave.Browser.helper"))
    // Better a recording that runs long, which qn redo can still write up,
    // than a call that ends the moment an unknown process takes the input.
    check("an unknown holder is a meeting",
          MicMonitor.countsAsMeeting("com.example.whoever"))
    check("a process with no bundle id is a meeting",
          MicMonitor.countsAsMeeting(""))

    // Starting.
    var machine = MeetingStateMachine()
    check("mic on plus zoom window starts a meeting",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0) == .start(zoom))

    machine = MeetingStateMachine()
    check("mic on with no meeting window stays quiet",
          machine.update(micActive: true, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: t0) == nil)

    machine = MeetingStateMachine()
    let memos = MeetingWindow(owner: "Voice Memos", name: "Voice Memos")
    check("mic on with Voice Memos stays quiet",
          machine.update(micActive: true,
                         meetingWindow: classifyWindow(owner: memos.owner, name: memos.name) ? memos : nil,
                         ignoreActive: false, stopRequested: false, now: t0) == nil)

    machine = MeetingStateMachine()
    check("the ignore file blocks the start",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: true, stopRequested: false, now: t0) == nil)

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    check("a second start needs an intervening stop",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: at(5)) == nil)

    // Stopping.
    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: t0)
    check("two quiet seconds do not stop the meeting",
          machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(2)) == nil)
    check("six quiet seconds stop the meeting",
          machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(6)) == .stop)
    check("the meeting is over after the stop", machine.inMeeting == false)

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: false, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: at(3))
    check("the microphone coming back cancels the stop",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: at(20)) == nil)
    check("the meeting survives the audio device switch", machine.inMeeting == true)

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(6))
    check("a stop is emitted once",
          machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(60)) == nil)

    // The cap, which is the only stop a live microphone cannot postpone.
    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    check("a live microphone does not keep a meeting past four hours",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false,
                         now: at(4 * 60 * 60)) == .stop)
    check("the meeting is over after the cap", machine.inMeeting == false)

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    check("a meeting one second under the cap is left alone",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false,
                         now: at(4 * 60 * 60 - 1)) == nil)

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: t0)
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(6))
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false, stopRequested: false, now: at(12))
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false, now: at(13))
    check("the cap is measured from this meeting, not the one before it",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false, stopRequested: false,
                         now: at(4 * 60 * 60)) == nil)

    // `qn stop`.
    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                       stopRequested: false, now: t0)
    check("a stop request ends the meeting at once",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: true, now: at(5)) == .stop)
    check("the meeting is over after a stop request", machine.inMeeting == false)
    check("a live microphone does not start it again",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: false, now: at(7)) == nil)
    check("still nothing minutes later",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: false, now: at(600)) == nil)
    _ = machine.update(micActive: false, meetingWindow: nil, ignoreActive: false,
                       stopRequested: false, now: at(610))
    check("the next call starts once the microphone has been quiet",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: false, now: at(620)) == .start(zoom))

    machine = MeetingStateMachine()
    check("a stop request outside a meeting starts nothing and stops nothing",
          machine.update(micActive: false, meetingWindow: nil, ignoreActive: false,
                         stopRequested: true, now: t0) == nil)
    check("and the next meeting is unaffected",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: false, now: at(5)) == .start(zoom))

    machine = MeetingStateMachine()
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                       stopRequested: false, now: t0)
    _ = machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                       stopRequested: false, now: at(4 * 60 * 60))
    check("the four-hour cap carries on recording, unlike a stop request",
          machine.update(micActive: true, meetingWindow: zoom, ignoreActive: false,
                         stopRequested: false, now: at(4 * 60 * 60 + 2)) == .start(zoom))

    // Window classification.
    let positives: [(String, String)] = [
        ("zoom.us", "Zoom Meeting"),
        ("Google Chrome", "Meet - SDK Sync"),
        ("Safari", "Meet – SDK Sync"),
        ("Microsoft Teams", "Weekly sync | Microsoft Teams"),
        ("Slack", "Huddle in #sdk-team"),
        ("Webex", "Cisco Webex Meeting"),
    ]
    for (owner, name) in positives {
        check("meeting window: \(owner) / \(name)", classifyWindow(owner: owner, name: name))
    }

    let negatives: [(String, String)] = [
        ("Finder", "Downloads"),
        ("Safari", "Apple"),
        ("Voice Memos", "Voice Memos"),
        ("zoom.us", "Zoom"),
        ("Microsoft Teams", "Microsoft Teams"),
        ("Microsoft Teams", ""),
        ("Webex", "Webex"),
        ("Webex", ""),
        ("Slack", "RudderStack"),
        ("QuickTime Player", "Audio Recording"),
        ("Notes", "Sprint Meet - agenda"),
    ]
    for (owner, name) in negatives {
        check("not a meeting window: \(owner) / \(name)", !classifyWindow(owner: owner, name: name))
    }

    // Who is on the microphone, joined to what is on screen.
    let brave = MicHolder(bundleID: "com.brave.Browser.helper", pid: 813, parentPID: 700)
    let slack = MicHolder(bundleID: "com.tinyspeck.slackmacgap.helper", pid: 5471, parentPID: 5466)
    let memosHolder = MicHolder(bundleID: "com.apple.VoiceMemos", pid: 900, parentPID: 1)
    let teamsTab = ScreenWindow(owner: "Brave Browser", ownerPID: 700, name: "Weekly sync | Microsoft Teams")
    let slackMain = ScreenWindow(owner: "Slack", ownerPID: 5466, name: "sdk-team (Channel) - RudderStack - Slack")

    check("a Slack huddle is a meeting with no huddle window",
          findMeeting(holders: [slack], windows: [slackMain])
            == MeetingWindow(owner: "Slack", name: "Slack huddle"))
    check("a Slack huddle window keeps its own title",
          findMeeting(holders: [slack], windows: [ScreenWindow(owner: "Slack", ownerPID: 5466, name: "Huddle in #sdk-team")])
            == MeetingWindow(owner: "Slack", name: "Huddle in #sdk-team"))
    check("Zoom on the microphone is a meeting with no meeting window",
          findMeeting(holders: [MicHolder(bundleID: "us.zoom.xos", pid: 400, parentPID: 1)], windows: [])
            == MeetingWindow(owner: "zoom.us", name: "Zoom Meeting"))
    check("a Teams tab is a meeting while its browser holds the microphone",
          findMeeting(holders: [brave], windows: [teamsTab])
            == MeetingWindow(owner: "Brave Browser", name: "Weekly sync | Microsoft Teams"))
    check("a Teams tab is not a meeting while another app holds the microphone",
          findMeeting(holders: [memosHolder], windows: [teamsTab]) == nil)
    check("a browser on the microphone with no call tab is not a meeting",
          findMeeting(holders: [brave], windows: [ScreenWindow(owner: "Brave Browser", ownerPID: 700, name: "GitHub")]) == nil)
    check("Google Meet still needs no holder match",
          findMeeting(holders: [memosHolder], windows: [ScreenWindow(owner: "Google Chrome", ownerPID: 1, name: "Meet - SDK Sync")])
            == MeetingWindow(owner: "Google Chrome", name: "Meet - SDK Sync"))

    // Whose microphone decides the end.
    let zoomHolder = MicHolder(bundleID: "us.zoom.xos", pid: 400, parentPID: 1)
    let noteTaker = MicHolder(bundleID: "com.example.notetaker.helper", pid: 500, parentPID: 499)
    let safari = MicHolder(bundleID: "com.apple.WebKit.GPU", pid: 600, parentPID: 1)
    let meetTab = ScreenWindow(owner: "Brave Browser", ownerPID: 700, name: "Meet - SDK Sync")

    var microphone = MeetingMicrophone()
    check("the meeting app on the microphone is a live meeting",
          microphone.isActive(holders: [zoomHolder], windows: [], inMeeting: false))
    check("a note taker beside it changes nothing",
          microphone.isActive(holders: [zoomHolder, noteTaker], windows: [], inMeeting: true))
    check("a note taker alone does not keep the meeting open",
          !microphone.isActive(holders: [noteTaker], windows: [], inMeeting: true))
    check("the meeting app coming back keeps the meeting",
          microphone.isActive(holders: [zoomHolder, noteTaker], windows: [], inMeeting: true))
    _ = microphone.isActive(holders: [noteTaker], windows: [], inMeeting: true)
    _ = microphone.isActive(holders: [noteTaker], windows: [], inMeeting: false)
    check("a note taker left behind does not start a meeting, even with a call tab open",
          !microphone.isActive(holders: [noteTaker], windows: [meetTab], inMeeting: false))
    check("the next call starts while the note taker is still there",
          microphone.isActive(holders: [noteTaker, brave], windows: [meetTab], inMeeting: false))
    check("and ends with its own browser",
          !microphone.isActive(holders: [noteTaker], windows: [meetTab], inMeeting: true))

    microphone = MeetingMicrophone()
    let safariTab = ScreenWindow(owner: "Safari", ownerPID: 650, name: "Meet - SDK Sync")
    check("a call no holder can be tied to is live while anyone holds the microphone",
          microphone.isActive(holders: [safari], windows: [safariTab], inMeeting: false)
            && microphone.isActive(holders: [safari], windows: [], inMeeting: true))
    check("and ends when the microphone is free",
          !microphone.isActive(holders: [], windows: [], inMeeting: true))

    // The notice about a call nobody recognised.
    var notice = MissedCallNotice()
    check("an unrecognised holder is not reported at once", notice.update(unmatched: true, now: t0) == false)
    check("nor before thirty seconds", notice.update(unmatched: true, now: at(29)) == false)
    check("it is reported at thirty seconds", notice.update(unmatched: true, now: at(30)) == true)
    check("and only once", notice.update(unmatched: true, now: at(90)) == false)
    _ = notice.update(unmatched: false, now: at(91))
    _ = notice.update(unmatched: true, now: at(92))
    check("the next stretch of microphone use is reported again",
          notice.update(unmatched: true, now: at(122)) == true)

    // Event formatting.
    check("a start line carries the calendar fields",
          startLine(window: zoom, title: "SDK Sync", attendees: ["Priya", "Arjun"])
            == "START\tapp=zoom.us\twindow=Zoom Meeting\ttitle=SDK Sync\tattendees=Priya, Arjun")
    check("a start line without a calendar match drops those fields",
          startLine(window: zoom, title: nil, attendees: [])
            == "START\tapp=zoom.us\twindow=Zoom Meeting")
    check("tabs and newlines never reach the output",
          startLine(window: MeetingWindow(owner: "zoom.us", name: "Zoom\tMeeting"), title: "a\nb", attendees: [])
            == "START\tapp=zoom.us\twindow=Zoom Meeting\ttitle=a b")

    emit(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    return failures == 0 ? 0 : 1
}

// MARK: - Run

/// Joins the microphone, the window list and the calendar to the state machine.
final class Watcher {
    private let ignoreWhile: String?
    private let stopWhen: String?
    private let calendar = CalendarLookup()
    private let queue = DispatchQueue(label: "qn.watcher")
    private var machine = MeetingStateMachine()
    private var microphone = MeetingMicrophone()
    private var missedCall = MissedCallNotice()
    private var monitor: MicMonitor!
    private var timer: DispatchSourceTimer?

    init(ignoreWhile: String?, stopWhen: String?) {
        self.ignoreWhile = ignoreWhile
        self.stopWhen = stopWhen
        // The listener fires on any thread, so it hands the work to the same
        // serial queue as the timer and the state machine stays single-owner.
        monitor = MicMonitor { [unowned self] in self.queue.async { self.tick() } }
    }

    func run() -> Never {
        // The listener answers within milliseconds. The timer covers the case
        // where macOS moves to another input device and the listener on the old
        // one goes quiet.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2)
        timer.setEventHandler { [unowned self] in self.tick() }
        timer.resume()
        self.timer = timer
        dispatchMain()
    }

    private func tick() {
        let now = Date()
        let holders = monitor.holders()
        // The window list is the expensive call, so only ask for it when the
        // microphone says something might be happening.
        let windows = holders.isEmpty ? [] : onScreenWindows()
        let micActive = microphone.isActive(holders: holders, windows: windows, inMeeting: machine.inMeeting)
        let window = micActive ? findMeeting(holders: holders, windows: windows) : nil
        let ignoreActive = ignoreWhile.map { FileManager.default.fileExists(atPath: $0) } ?? false

        // The titles make the next missing rule a fact, not a guess. They go
        // to this terminal only, never into a note.
        if missedCall.update(unmatched: micActive && window == nil && !ignoreActive && !machine.inMeeting, now: now) {
            for holder in holders {
                let titles = windows.filter { holder.owns($0) && !$0.name.isEmpty }.map(\.name)
                note("\(holder.bundleID) is on the microphone, and no rule calls it a meeting."
                     + " Its windows: \(titles.isEmpty ? "none on screen" : titles.joined(separator: " | "))."
                     + " If this is a call, run: qn record")
            }
        }
        // Taken away as it is read. A request that arrives between meetings has
        // nothing to stop, and must not stop the next one instead.
        var stopRequested = false
        if let stopWhen, FileManager.default.fileExists(atPath: stopWhen) {
            stopRequested = true
            try? FileManager.default.removeItem(atPath: stopWhen)
        }

        let event = machine.update(
            micActive: micActive, meetingWindow: window, ignoreActive: ignoreActive,
            stopRequested: stopRequested, now: now)

        switch event {
        case .start(let window):
            let match = calendar.describe(at: now)
            emit(startLine(window: window, title: match?.title, attendees: match?.attendees ?? []))
        case .stop:
            emit("STOP")
        case nil:
            break
        }
    }
}

var ignoreWhile: String?
var stopWhen: String?
var selfTest = false
var checkPermission = false
var arguments = Array(CommandLine.arguments.dropFirst())
while let argument = arguments.first {
    arguments.removeFirst()
    switch argument {
    case "--self-test":
        selfTest = true
    case "--check-permission":
        checkPermission = true
    case "--ignore-while":
        guard let path = arguments.first else {
            note("--ignore-while needs a path")
            exit(2)
        }
        arguments.removeFirst()
        ignoreWhile = path
    case "--stop-when":
        guard let path = arguments.first else {
            note("--stop-when needs a path")
            exit(2)
        }
        arguments.removeFirst()
        stopWhen = path
    default:
        note("unknown argument: \(argument)")
        note("usage: watcher [--ignore-while <path>] [--stop-when <path>]"
             + " [--self-test] [--check-permission]")
        exit(2)
    }
}

// Asked by `qn doctor`. It must come from this binary: macOS grants the
// permission per application, so any other process would answer for itself.
// Preflight only, because prompting belongs to a first run and not to a check.
if checkPermission {
    exit(CGPreflightScreenCaptureAccess() ? 0 : 1)
}

if selfTest {
    exit(runSelfTest())
}

Watcher(ignoreWhile: ignoreWhile, stopWhen: stopWhen).run()

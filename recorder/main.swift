// Records a meeting as two separate audio tracks:
//   them.m4a — everything the meeting app plays through your speakers
//   me.m4a   — your microphone
//
// Keeping the tracks apart is what gives the transcript speaker labels
// without any speaker-identification model.
//
// Usage: recorder <output-dir>     Stops on Ctrl-C (SIGINT) or SIGTERM.
//        recorder --self-test      Runs the pure checks and exits.

import AVFoundation
import CoreAudio
import CoreMedia
import Darwin
import Foundation
import ScreenCaptureKit

// MARK: - One shared time origin

/// The single source time both tracks start their writing session at.
///
/// System audio and microphone samples never arrive at the same instant. If
/// each writer began its session at its own first timestamp, every entry in
/// me.json would sit a few hundred milliseconds away from them.json, and
/// merge.py would interleave the two transcripts in the wrong order. So the
/// first sample to arrive on either track fixes the origin for both.
///
/// The two tracks run on two sample handler queues, so the claim is locked.
final class SharedStart {
    private let lock = NSLock()
    private var origin: CMTime?

    /// Returns the shared origin, claiming it for `pts` if nobody has yet.
    func claim(_ pts: CMTime) -> CMTime {
        lock.lock()
        defer { lock.unlock() }
        if let origin { return origin }
        origin = pts
        return pts
    }
}

/// What a writer must do with one sample. Pure so `--self-test` can drive it.
struct SampleAction: Equatable {
    /// Non-nil when the writer must open its session at this source time first.
    let startSessionAt: CMTime?
    /// False when the sample cannot go into the file and must be counted lost.
    let writeSample: Bool
}

/// Decides the action for one sample.
///
/// `sessionStart` is nil until this writer has opened its session.
/// `sharedOrigin` is the value `SharedStart.claim` returned for this sample,
/// and is only read on the first sample of the track.
///
/// A track that opens second can hold a sample older than the origin. Such a
/// sample cannot be written, because the session already begins later. Losing
/// that one sample keeps both files on the same clock, which is the point.
func sampleAction(pts: CMTime, sessionStart: CMTime?, sharedOrigin: CMTime?) -> SampleAction {
    guard pts.isNumeric else {
        return SampleAction(startSessionAt: nil, writeSample: false)
    }
    if let sessionStart {
        return SampleAction(startSessionAt: nil, writeSample: pts >= sessionStart)
    }
    let start = sharedOrigin ?? pts
    return SampleAction(startSessionAt: start, writeSample: pts >= start)
}

// MARK: - One steady format

/// A writer keeps its first sample rate, so a microphone with another rate played at the wrong speed.
let trackFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

/// Turns every sample into `trackFormat`, whichever device it came from.
final class Resampler {
    private var converter: AVAudioConverter?

    func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sample.formatDescription else { return nil }
        let source = AVAudioFormat(cmAudioFormatDescription: description)
        if converter?.inputFormat != source {
            converter = AVAudioConverter(from: source, to: trackFormat)
        }

        let frames = AVAudioFrameCount(sample.numSamples)
        let room = AVAudioFrameCount(Double(frames) * trackFormat.sampleRate / source.sampleRate) + 64
        guard let converter,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
              let output = AVAudioPCMBuffer(pcmFormat: trackFormat, frameCapacity: room)
        else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr
        else { return nil }

        var given = false
        let status = converter.convert(to: output, error: nil) { _, state in
            state.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : input
        }
        return status == .error ? nil : output
    }
}

/// The buffer as a sample that starts at `time`.
func sampleBuffer(from pcm: AVAudioPCMBuffer, at time: CMTime) -> CMSampleBuffer? {
    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: CMTimeScale(pcm.format.sampleRate)),
        presentationTimeStamp: time, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreate(
        allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
        formatDescription: pcm.format.formatDescription, sampleCount: CMItemCount(pcm.frameLength),
        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
        let sample,
        CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, bufferList: pcm.audioBufferList) == noErr
    else { return nil }
    return sample
}

/// The silence to add before frame `due`, or later lines move earlier. Under 50 ms is normal jitter.
func missingFrames(due: Int, written: Int) -> Int {
    let missing = due - written
    return missing > Int(trackFormat.sampleRate / 20) ? missing : 0
}

// MARK: - One audio track on disk

/// How many samples a track kept and how many it lost.
struct TrackStats {
    var appended = 0
    /// The encoder was not ready, or the writer was not in a writable state.
    var dropped = 0
    /// The sample was older than the shared origin.
    var early = 0
}

/// Describes sample loss on one track, or nil when the track kept everything.
///
/// A lost sample becomes silence of the same length. No downstream health check
/// can see that, which is why the loss has to be reported here.
func lossReport(track: String, stats: TrackStats) -> String? {
    let lost = stats.dropped + stats.early
    guard lost > 0 else { return nil }
    let total = stats.appended + lost
    let percent = Double(lost) * 100 / Double(total)
    let counts = String(format: "%@: lost %d of %d samples (%.1f%%)", track, lost, total, percent)
    // Below one percent the holes are single frames and nobody will hear them.
    // Above it the transcript is missing words, and the user must be told.
    if percent >= 1 {
        return "warning: \(counts) — that audio is gone and the transcript will have gaps"
    }
    return "\(counts) — brief holes, transcript should be intact"
}

final class TrackWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let queue = DispatchQueue(label: "qn.track")
    private let shared: SharedStart
    private let resampler = Resampler()
    private var sessionStart: CMTime?
    private var writtenFrames = 0
    private var counts = TrackStats()
    /// Set inside the queue by `finish`. Without it a sample handler already
    /// blocked on `queue.sync` would append after `markAsFinished`, which
    /// raises an Objective-C exception Swift cannot catch.
    private var finished = false

    let url: URL

    init(url: URL, shared: SharedStart) throws {
        self.url = url
        self.shared = shared
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 96_000,
            ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
    }

    func append(_ sample: CMSampleBuffer) {
        queue.sync {
            guard !finished else { return }
            guard CMSampleBufferDataIsReady(sample) else {
                counts.dropped += 1
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let origin = sessionStart == nil ? shared.claim(pts) : nil
            let action = sampleAction(pts: pts, sessionStart: sessionStart, sharedOrigin: origin)

            if let at = action.startSessionAt {
                guard writer.startWriting() else {
                    counts.dropped += 1
                    return
                }
                writer.startSession(atSourceTime: at)
                sessionStart = at
            }

            guard action.writeSample, let sessionStart else {
                counts.early += 1
                return
            }
            // `expectsMediaDataInRealTime` makes a busy encoder say no, so
            // this branch is normal under load and must be counted, not hidden.
            guard let pcm = resampler.convert(sample),
                  fillHole(before: pts - sessionStart), write(pcm) else {
                counts.dropped += 1
                return
            }
            counts.appended += 1
        }
    }

    /// False when the encoder is too busy to catch up yet. The next sample tries again.
    private func fillHole(before offset: CMTime) -> Bool {
        let due = Int((offset.seconds * trackFormat.sampleRate).rounded())
        var missing = missingFrames(due: due, written: writtenFrames)
        while missing > 0 {
            let frames = min(missing, Int(trackFormat.sampleRate))
            guard let silence = AVAudioPCMBuffer(pcmFormat: trackFormat, frameCapacity: AVAudioFrameCount(frames))
            else { return false }
            silence.frameLength = AVAudioFrameCount(frames)
            for channel in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                memset(channel.mData, 0, Int(channel.mDataByteSize))
            }
            guard write(silence) else { return false }
            missing -= frames
        }
        return true
    }

    private func write(_ pcm: AVAudioPCMBuffer) -> Bool {
        guard let sessionStart, writer.status == .writing, input.isReadyForMoreMediaData,
              let sample = sampleBuffer(
                from: pcm,
                at: sessionStart + CMTime(value: CMTimeValue(writtenFrames),
                                          timescale: CMTimeScale(trackFormat.sampleRate))),
              input.append(sample)
        else { return false }
        writtenFrames += Int(pcm.frameLength)
        return true
    }

    var stats: TrackStats { queue.sync { counts } }

    func finish() {
        let done = DispatchSemaphore(value: 0)
        queue.sync {
            finished = true
            guard sessionStart != nil, writer.status == .writing else {
                done.signal()
                return
            }
            input.markAsFinished()
            writer.finishWriting { done.signal() }
        }
        if done.wait(timeout: .now() + 30) == .timedOut {
            note("warning: \(url.lastPathComponent) did not finish writing within 30s")
            note("warning: \(url.path) has no index yet and may be unplayable")
        }
    }
}

// MARK: - Stream plumbing

final class Sink: NSObject, SCStreamOutput {
    private let system: TrackWriter
    private let mic: TrackWriter

    init(system: TrackWriter, mic: TrackWriter) {
        self.system = system
        self.mic = mic
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: system.append(sample)
        case .microphone: mic.append(sample)
        default: break
        }
    }
}

/// After a stopped stream, the display to move to; nil while ours is still there, so another cause ends the run.
func nextDisplayID(present: [CGDirectDisplayID], capturing: CGDirectDisplayID) -> CGDirectDisplayID? {
    guard !present.contains(capturing) else { return nil }
    return present.first
}

private let coreAudio = AudioObjectID(kAudioObjectSystemObject)

private var defaultInputAddress = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultInputDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)

/// The id ScreenCaptureKit knows the current default microphone by.
func defaultMicrophoneID() -> String? {
    var device = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(coreAudio, &defaultInputAddress, 0, nil, &size, &device) == noErr,
          device != AudioObjectID(kAudioObjectUnknown) else { return nil }

    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var id = "" as CFString
    size = UInt32(MemoryLayout<CFString>.size)
    let status = withUnsafeMutablePointer(to: &id) {
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
    }
    return status == noErr ? id as String : nil
}

/// Owns the live stream; an unplugged monitor or a closed lid must not end a meeting that goes on.
final class Capture: NSObject, SCStreamDelegate {
    private let sink: Sink
    private let stopper: StopWaiter
    private let systemQueue = DispatchQueue(label: "qn.sys")
    private let micQueue = DispatchQueue(label: "qn.mic")
    private let microphoneQueue = DispatchQueue(label: "qn.default-mic")
    private let lock = NSLock()
    private var stream: SCStream?
    private var displayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var microphoneID: String?

    init(sink: Sink, stopper: StopWaiter) {
        self.sink = sink
        self.stopper = stopper
    }

    private func configuration(microphone: String?) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = microphone
        // Video is unused, so ask for the smallest and slowest frames allowed.
        config.width = 2
        config.height = 2
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        return config
    }

    func start(on display: SCDisplay) async throws {
        let microphone = defaultMicrophoneID()
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration(microphone: microphone), delegate: self)
        try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: systemQueue)
        try stream.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: micQueue)
        try await stream.startCapture()
        lock.withLock {
            self.stream = stream
            displayID = display.displayID
            microphoneID = microphone
        }
        // A dock takes the display and the microphone away together.
        useDefaultMicrophone()
    }

    /// ScreenCaptureKit stays on the microphone it started with, and hears nothing once that one is gone.
    func followMicrophone() {
        let status = AudioObjectAddPropertyListenerBlock(coreAudio, &defaultInputAddress, microphoneQueue) { [weak self] _, _ in
            self?.useDefaultMicrophone()
        }
        if status != noErr { note("warning: cannot follow a change of microphone (\(status))") }
    }

    private func useDefaultMicrophone() {
        guard let id = defaultMicrophoneID() else { return }
        let live: SCStream? = lock.withLock {
            guard id != microphoneID else { return nil }
            microphoneID = id
            return stream
        }
        guard let live else { return }
        Task {
            do {
                try await live.updateConfiguration(configuration(microphone: id))
                note("the microphone changed — recording on through the new one")
            } catch {
                note("warning: could not move to the new microphone: \(error.localizedDescription)")
            }
        }
    }

    func stop() async {
        let live = lock.withLock { stream }
        try? await live?.stopCapture()
    }

    /// Waiting on a dead stream records nothing and delays the notes, so move on or end the run.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        note("stream stopped: \(error.localizedDescription)")
        guard !stopper.hasStopped else { return }
        let lost = lock.withLock { displayID }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let present = content.displays.map(\.displayID)
                guard let next = nextDisplayID(present: present, capturing: lost),
                      let display = content.displays.first(where: { $0.displayID == next }) else {
                    end()
                    return
                }
                try await start(on: display)
                note("its display went away — recording on through another one")
            } catch {
                note("could not move to another display: \(error.localizedDescription)")
                end()
            }
        }
    }

    private func end() {
        if stopper.stop() { note("ending the recording — keeping what was captured so far") }
    }
}

// MARK: - Stop on Ctrl-C

final class StopWaiter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false
    private let lock = NSLock()
    private var sources: [DispatchSourceSignal] = []

    /// True once a signal has asked for the stop. Read by `--self-test`.
    var hasStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }

    func arm() {
        // SIGHUP belongs here with the other two. macOS sends it when the
        // terminal window closes, and its default action kills the process on
        // the spot. That leaves an .m4a with no index, and nothing can play or
        // transcribe such a file.
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [weak self] in self?.fire(sig) }
            source.resume()
            sources.append(source)
        }
    }

    /// Ends the recording the way a signal would, for a caller that is not a
    /// signal. Returns true when this was the first request.
    ///
    /// ScreenCaptureKit stopping needs this. The capture is dead, so the run
    /// has to finish its files and let the write-up start. Logging and staying
    /// alive left a recorder holding two dead streams for 34 minutes, and the
    /// meeting it was in had ended.
    @discardableResult
    func stop() -> Bool {
        lock.lock()
        let first = !fired
        fired = true
        let waiting = continuation
        continuation = nil
        lock.unlock()

        if first { waiting?.resume() }
        return first
    }

    private func fire(_ received: Int32) {
        if stop() { return }

        // Only a second ctrl-c means the user will not wait for the encoder.
        // Leave then, and say what it costs. Without this the only way out of
        // a hung encoder is kill -9.
        //
        // Any other repeat is the same request twice, so it must be ignored.
        // ctrl-c on `qn watch` interrupts the whole process group, and
        // watch_cleanup sends the recorder its own SIGTERM milliseconds later.
        // Acting on that second signal destroyed the recording it was ending.
        guard received == SIGINT else { return }

        FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!)
        note("force-quitting — the recording is unfinished and may be unplayable")
        exit(130)
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                c.resume()
                return
            }
            continuation = c
            lock.unlock()
        }
    }
}

// MARK: - Helpers

func note(_ message: String) {
    FileHandle.standardError.write("recorder: \(message)\n".data(using: .utf8)!)
}

func fail(_ message: String) -> Never {
    note(message)
    exit(1)
}

// MARK: - Self test

/// Exercises the logic that decides where both tracks begin, what goes into a
/// track, and what the user is told about lost samples. It needs no stream and
/// no microphone, so it runs on any machine with no permissions.
func runSelfTest() -> Int32 {
    var failures = 0
    func check(_ name: String, _ passed: Bool) {
        failures += passed ? 0 : 1
        print("\(passed ? "ok  " : "FAIL") \(name)")
    }

    func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }

    // The shared origin.
    var shared = SharedStart()
    check("the first claim keeps its own timestamp", shared.claim(time(10)) == time(10))
    check("a later claim gets the first timestamp", shared.claim(time(11)) == time(10))
    check("an earlier claim also gets the first timestamp", shared.claim(time(9)) == time(10))

    // Both tracks land on one origin.
    shared = SharedStart()
    let systemFirst = sampleAction(pts: time(10), sessionStart: nil, sharedOrigin: shared.claim(time(10)))
    let micFirst = sampleAction(pts: time(10.3), sessionStart: nil, sharedOrigin: shared.claim(time(10.3)))
    check("the track that arrives first opens the session", systemFirst.startSessionAt == time(10))
    check("the track that arrives second opens at the same time", micFirst.startSessionAt == time(10))
    check("the second track still writes its first sample", micFirst.writeSample)

    // A track whose first sample predates the origin.
    shared = SharedStart()
    _ = shared.claim(time(10))
    let stale = sampleAction(pts: time(9.8), sessionStart: nil, sharedOrigin: shared.claim(time(9.8)))
    check("a sample older than the origin still opens the session at the origin",
          stale.startSessionAt == time(10))
    check("a sample older than the origin is not written", !stale.writeSample)

    // Steady state.
    let later = sampleAction(pts: time(12), sessionStart: time(10), sharedOrigin: nil)
    check("a running session does not reopen", later.startSessionAt == nil)
    check("a sample after the session start is written", later.writeSample)

    let backwards = sampleAction(pts: time(9), sessionStart: time(10), sharedOrigin: nil)
    check("a sample before a running session is not written", !backwards.writeSample)

    let broken = sampleAction(pts: .invalid, sessionStart: nil, sharedOrigin: nil)
    check("an unusable timestamp never opens a session", broken.startSessionAt == nil)
    check("an unusable timestamp is not written", !broken.writeSample)

    // Earbuds, a hole, then the built-in microphone.
    func tone(_ format: AVAudioFormat, from start: Double, to end: Double) -> [CMSampleBuffer] {
        let step = 0.02
        return stride(from: start, to: end - step / 2, by: step).compactMap { at in
            let frames = AVAudioFrameCount(format.sampleRate * step)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            pcm.frameLength = frames
            for frame in 0..<Int(frames) {
                let value = sin(2 * .pi * 440 * (at + Double(frame) / format.sampleRate)) / 2
                pcm.int16ChannelData?[0][frame] = Int16(value * 32_767)
                pcm.floatChannelData?[0][frame] = Float(value)
            }
            return sampleBuffer(from: pcm, at: time(at))
        }
    }
    func loudness(_ audio: AVAudioPCMBuffer, at second: Double) -> [Float] {
        let first = Int(second * audio.format.sampleRate)
        return (0..<Int(audio.format.channelCount)).map { channel in
            (first..<first + 4_800).map { abs(audio.floatChannelData?[channel][$0] ?? 0) }.max() ?? 0
        }
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("qn-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    if let earbuds = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
       let builtIn = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
       let track = try? TrackWriter(url: url, shared: SharedStart()) {
        for sample in tone(earbuds, from: 10, to: 12) + tone(builtIn, from: 15, to: 17) {
            track.append(sample)
            usleep(2_000)
        }
        track.finish()
        check("a change of microphone loses no sample", track.stats.dropped == 0)
    }
    if let file = try? AVAudioFile(forReading: url),
       let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
       (try? file.read(into: audio)) != nil, audio.frameLength > 48_000 * 6 {
        let seconds = Double(audio.frameLength) / audio.format.sampleRate
        check("the track is as long as the call", abs(seconds - 7) < 0.1)
        check("both sides carry the first microphone", loudness(audio, at: 1).allSatisfy { $0 > 0.3 })
        check("the hole is silence", loudness(audio, at: 3.5).allSatisfy { $0 < 0.01 })
        check("the second microphone is heard when it spoke", loudness(audio, at: 5.5).allSatisfy { $0 > 0.3 })
    } else {
        check("a track with two microphones can be read back", false)
    }
    check("normal jitter needs no silence", missingFrames(due: 48_000 + 960, written: 48_000) == 0)

    // Loss reporting.
    check("a clean track reports nothing",
          lossReport(track: "me.m4a", stats: TrackStats(appended: 100, dropped: 0, early: 0)) == nil)
    check("a tiny loss is reported without a warning",
          lossReport(track: "me.m4a", stats: TrackStats(appended: 1000, dropped: 1, early: 0))?
            .hasPrefix("warning:") == false)
    check("a large loss is reported as a warning",
          lossReport(track: "them.m4a", stats: TrackStats(appended: 90, dropped: 10, early: 0))?
            .hasPrefix("warning:") == true)
    check("early samples count as loss too",
          lossReport(track: "me.m4a", stats: TrackStats(appended: 100, dropped: 0, early: 2)) != nil)

    check("a lost display moves the capture to one that is left",
          nextDisplayID(present: [1], capturing: 2) == 1)
    check("a display still there means another cause, so the run ends",
          nextDisplayID(present: [1, 2], capturing: 2) == nil)
    check("no display left ends the run", nextDisplayID(present: [], capturing: 2) == nil)

    // A dead capture ends the run, the same way a signal does. This is what
    // `didStopWithError` calls, and it must be safe to call twice: both
    // ScreenCaptureKit and the watch can ask within the same moment.
    let dead = StopWaiter()
    check("a stopped capture is not stopped yet", !dead.hasStopped)
    check("the first stop is the one that ends the run", dead.stop())
    check("a stopped capture asks for a clean stop", dead.hasStopped)
    check("a second stop changes nothing", !dead.stop())

    // Signals. Every signal that can reach a recording must end it through
    // the encoder. A signal that kills the process instead costs the whole
    // meeting, because the index is written last.
    //
    // Both checks below are proved by arriving at them at all: an unhandled
    // SIGHUP, or a force-quit on the SIGTERM, would end this process first.
    let stopper = StopWaiter()
    stopper.arm()

    kill(getpid(), SIGHUP)
    var stopped = false
    for _ in 0..<200 {
        stopped = stopper.hasStopped
        if stopped { break }
        usleep(10_000)
    }
    check("a hangup asks for a clean stop", stopped)

    // The duplicate `qn watch` sends: ctrl-c already interrupted the group,
    // and watch_cleanup follows it with a SIGTERM of its own.
    kill(getpid(), SIGTERM)
    usleep(200_000)
    check("a repeated stop signal never force-quits the encoder", true)

    print(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")
    return failures == 0 ? 0 : 1
}

// MARK: - Run

func record(into directory: URL) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let display = content.displays.first else {
        fail("no display found — ScreenCaptureKit needs one even for audio-only capture")
    }

    // One origin for both files, so their timestamps mean the same thing.
    let shared = SharedStart()
    let system = try TrackWriter(url: directory.appendingPathComponent("them.m4a"), shared: shared)
    let mic = try TrackWriter(url: directory.appendingPathComponent("me.m4a"), shared: shared)
    // Armed before the stream exists, because the capture needs it: a stream
    // that dies has to be able to end the run.
    let stopper = StopWaiter()
    stopper.arm()
    let capture = Capture(sink: Sink(system: system, mic: mic), stopper: stopper)
    try await capture.start(on: display)
    capture.followMicrophone()

    let startedAt = Date()
    let ticker = DispatchSource.makeTimerSource(queue: .global())
    ticker.schedule(deadline: .now(), repeating: 1)
    ticker.setEventHandler {
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let line = String(format: "\r  recording %02d:%02d   ctrl-c to stop", elapsed / 60, elapsed % 60)
        FileHandle.standardError.write(line.data(using: .utf8)!)
    }
    ticker.resume()

    await stopper.wait()

    ticker.cancel()
    FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!)

    await capture.stop()
    system.finish()
    mic.finish()

    let systemStats = system.stats
    let micStats = mic.stats

    if let message = lossReport(track: "them.m4a", stats: systemStats) { note(message) }
    if let message = lossReport(track: "me.m4a", stats: micStats) { note(message) }

    if systemStats.appended == 0 {
        note("warning: no system audio captured — check Screen Recording permission")
    }
    if micStats.appended == 0 {
        note("warning: no microphone audio captured — check Microphone permission")
    }
    if systemStats.appended == 0 && micStats.appended == 0 {
        exit(1)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.first == "--self-test" {
    exit(runSelfTest())
}

guard let first = arguments.first, !first.hasPrefix("--") else {
    fail("usage: recorder <output-dir> | recorder --self-test")
}
let outputDirectory = URL(fileURLWithPath: first, isDirectory: true)

let finished = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0
Task {
    do {
        try await record(into: outputDirectory)
    } catch {
        let reason = error.localizedDescription
        if reason.contains("TCC") || reason.lowercased().contains("declin") {
            note("macOS has not granted Screen Recording permission.")
            note("Open System Settings > Privacy & Security > Screen Recording,")
            note("switch it on for the app you run qn from, then quit and reopen that app.")
        } else {
            note("failed: \(reason)")
        }
        exitCode = 1
    }
    finished.signal()
}
finished.wait()
exit(exitCode)

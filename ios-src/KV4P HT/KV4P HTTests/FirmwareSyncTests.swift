import Testing
import Foundation
@testable import KV4P_HT

/// The desired-state half of FW 19, as two builds with that same version run
/// it (kv4p_ht_esp32_wroom_32.ino):
/// - `.v2101` (tag v2.1.0.1) tunes inside the command handler and reports the
///   new sequence at once.
/// - `.main` tunes in the background: the applied sequence lags until the
///   module answers, and a refused channel is reported as lastError 1.
private final class FakeFirmware {
    enum Build: CaseIterable { case v2101, main }

    private static let sessionMask = HOST_STATE_RX_AUDIO_OPEN | HOST_STATE_ENABLE_STATUS_REPORTS
        | HOST_STATE_SQ_OPEN_OVERRIDE

    let build: Build
    var desired: HostDesiredState
    var applied: HostDesiredState
    var session: UInt16 = 0
    var lastError: UInt8 = 0
    var tuning: HostDesiredState?
    var moduleTuned = true  // radioConfigApplied: false after a refusal
    var refuses: (HostDesiredState) -> Bool = { _ in false }
    private(set) var transmitting = false
    private(set) var transmittedOn: [Float] = []

    init(_ build: Build, seed: HostDesiredState) {
        self.build = build
        desired = seed
        applied = seed
    }

    private func sameChannel(_ a: HostDesiredState, _ b: HostDesiredState) -> Bool {
        a.bw == b.bw && a.freqTx == b.freqTx && a.freqRx == b.freqRx && a.ctcssTx == b.ctcssTx
            && a.squelch == b.squelch && a.ctcssRx == b.ctcssRx && a.memoryId == b.memoryId
    }

    func receive(_ s: HostDesiredState) {
        session = s.flags & Self.sessionMask
        let newest = build == .v2101 || tuning != nil ? desired.sequence : applied.sequence
        if s.sequence > newest {
            desired = s
            desired.flags &= ~Self.sessionMask
            lastError = 0
            if build == .v2101 { applied = desired }
        }
        reconcile()
    }

    private func reconcile() {
        let ready = tuning == nil && moduleTuned && sameChannel(applied, desired)
        let key = desired.flags & HOST_STATE_PTT_REQUESTED != 0 && desired.flags & HOST_STATE_TX_ALLOWED != 0
        let wasTransmitting = transmitting
        transmitting = key && ready
        if transmitting && !wasTransmitting { transmittedOn.append(applied.freqTx) }
        if ready {
            applied.sequence = desired.sequence
            lastError = 0
        } else if tuning == nil, lastError == 0 {
            tuning = desired
        }
    }

    /// The module answers the GROUP command in flight (main only).
    func moduleAnswers() {
        guard let t = tuning else { return }
        tuning = nil
        if refuses(t) {
            lastError = 1
            moduleTuned = false
            transmitting = false
        } else {
            applied = t
            moduleTuned = true
            reconcile()
        }
    }

    /// TX watchdog / runaway limit (releaseHostPtt).
    func releaseHostPtt() {
        if desired.flags & HOST_STATE_PTT_REQUESTED != 0 {
            desired.flags &= ~HOST_STATE_PTT_REQUESTED
            desired.sequence += 1
        }
        transmitting = false
    }

    var report: DeviceStateFrame {
        var flags = desired.flags | session
        if transmitting { flags |= DEVICE_STATE_TX_ACTIVE }
        return DeviceStateFrame(
            appliedSequence: build == .v2101 ? desired.sequence : applied.sequence,
            memoryId: applied.memoryId, flags: flags, bw: applied.bw,
            freqTx: applied.freqTx, freqRx: applied.freqRx, ctcssTx: applied.ctcssTx,
            squelch: applied.squelch, ctcssRx: applied.ctcssRx,
            radioModuleStatus: RADIO_STATUS_FOUND, mode: transmitting ? 0 : 1,
            lastError: lastError, rssi: 0)
    }
}

private func channel(_ freq: Float, tx: Float? = nil, seq: UInt32 = 5,
                     bw: UInt8 = DRA818_25K) -> HostDesiredState {
    HostDesiredState(sequence: seq, memoryId: -1,
                     flags: HOST_STATE_RADIO_CONFIG_VALID | HOST_STATE_HIGH_POWER | HOST_STATE_RSSI_ENABLED,
                     bw: bw, freqTx: tx ?? freq, freqRx: freq, ctcssTx: 0, squelch: 3, ctcssRx: 0)
}

/// Controller wired to a fake radio, with a clock the test moves.
private final class Bench {
    let fw: FakeFirmware
    let radio: RadioModuleController
    private(set) var sent: [HostDesiredState] = []
    private(set) var events: [RadioModuleController.Event] = []
    var dropFrames = false
    private let clock: Clock

    private final class Clock { var t: TimeInterval = 100 }

    init(_ build: FakeFirmware.Build, on seed: HostDesiredState = channel(146.52), moduleFound: Bool = true) {
        let clock = Clock()
        self.clock = clock
        fw = FakeFirmware(build, seed: seed)
        radio = RadioModuleController(now: { clock.t })
        radio.attachTransport { [unowned self] s in
            sent.append(s)
            if !dropFrames { fw.receive(s) }
        }
        let report = fw.report
        let state = moduleFound ? report : DeviceStateFrame(
            appliedSequence: 0, memoryId: -1, flags: report.flags, bw: report.bw, freqTx: report.freqTx,
            freqRx: report.freqRx, ctcssTx: 0, squelch: 3, ctcssRx: 0,
            radioModuleStatus: RADIO_STATUS_NOT_FOUND, mode: 2, lastError: 1, rssi: 0)
        radio.seedFirmwareInfo(HelloFrame(
            firmwareVersion: 19, radioModuleFound: moduleFound, windowSize: 4096, rfModuleType: 0,
            minFreq: 134, maxFreq: 174, features: FEATURE_FREEDV_2400B, deviceState: state))
        radio.seedFromDeviceState(state)
        radio.beginUpdate()
        radio.markTransportReady()
        radio.openAudio()
        radio.endUpdate()
        if moduleFound { heartbeat() }
    }

    /// One status report, `after` seconds later.
    func heartbeat(after dt: TimeInterval = 0.5) {
        clock.t += dt
        events += radio.updateDeviceState(fw.report)
    }

    func tune(_ freq: Float) {
        radio.beginUpdate()
        radio.setTxFrequency(freq)
        radio.setRxFrequency(freq)
        radio.endUpdate()
    }

    func answer() { fw.moduleAnswers(); heartbeat(after: 0.05) }
}

private func has(_ s: HostDesiredState?, _ flag: UInt16) -> Bool { s.map { $0.flags & flag != 0 } ?? false }

struct FirmwareSyncTests {

    @Test(arguments: FakeFirmware.Build.allCases)
    fileprivate func tuneSyncsWithoutResending(_ build: FakeFirmware.Build) {
        let b = Bench(build)
        #expect(b.radio.isAppliedStateInSync)
        let before = b.sent.count
        b.tune(147.0)
        for _ in 0..<6 { b.heartbeat(after: 0.1) }  // module still busy on main
        #expect(b.sent.count == before + 1)
        #expect(b.radio.desiredState.freqRx == 147.0)
        b.answer()
        #expect(b.radio.isAppliedStateInSync)
        #expect(b.sent.count == before + 1)
        #expect(b.events.isEmpty)
    }

    @Test func pttDuringTuneWaitsForTheNewChannel() {
        let b = Bench(.main)
        b.tune(147.0)
        b.radio.pttDown()
        b.heartbeat()
        #expect(!b.radio.isVoiceTxActive)
        #expect(b.fw.transmittedOn.isEmpty)
        b.answer()  // the tune
        b.answer()  // anything still queued behind it
        #expect(b.radio.isVoiceTxActive)
        #expect(b.fw.transmittedOn == [147.0])
    }

    // A 12.5 kHz channel needs four decimals; PTT used to resend the
    // three-decimal label.
    @Test(arguments: FakeFirmware.Build.allCases)
    fileprivate func pttNeverMovesTheChannel(_ build: FakeFirmware.Build) {
        let b = Bench(build, on: channel(145.0125, tx: 144.4125, bw: DRA818_12K5))
        b.radio.pttDown()
        b.heartbeat()
        #expect(b.radio.isVoiceTxActive)
        b.radio.pttUp()
        b.heartbeat()
        #expect(b.sent.allSatisfy { $0.freqRx == 145.0125 && $0.freqTx == 144.4125 })
        #expect(b.fw.transmittedOn == [144.4125])
    }

    @Test func refusedTuneGoesBackToTheLastChannel() {
        let b = Bench(.main)
        b.fw.refuses = { $0.freqRx == 147.0 }
        let before = b.sent.count
        b.tune(147.0)
        for _ in 0..<20 where b.events.isEmpty {
            b.fw.moduleAnswers()
            b.heartbeat(after: 0.25)
        }
        #expect(b.events == [.tuneFailed(147.0)])
        // The tune, its resends, and the way back.
        #expect(b.sent.count == before + 1 + RadioModuleController.maxDesiredStateRetries + 1)
        #expect(b.radio.desiredState.freqRx == 146.52)
        b.answer()
        #expect(b.radio.isAppliedStateInSync)
        #expect(b.events.count == 1)

        // Same channel again is a real second try.
        b.fw.refuses = { _ in false }
        b.tune(147.0)
        b.answer()
        #expect(b.fw.applied.freqRx == 147.0)
        #expect(b.radio.isAppliedStateInSync)
    }

    // The memory's voice mode goes back with the channel.
    @Test func refusedTuneRestoresTheVoiceMode() {
        let b = Bench(.main)
        b.fw.refuses = { $0.freqRx == 147.0 }
        b.radio.beginUpdate()
        b.radio.setFreeDv2400b(true)
        b.radio.setTxFrequency(147.0)
        b.radio.setRxFrequency(147.0)
        b.radio.endUpdate()
        #expect(has(b.sent.last, HOST_STATE_FREEDV_2400B))
        for _ in 0..<20 where b.events.isEmpty { b.fw.moduleAnswers(); b.heartbeat(after: 0.25) }
        #expect(b.events == [.tuneFailed(147.0)])
        #expect(b.sent.last?.freqRx == 146.52)
        #expect(!has(b.sent.last, HOST_STATE_FREEDV_2400B))
    }

    @Test func refusedTuneUnkeysHeldPtt() {
        let b = Bench(.main)
        b.fw.refuses = { $0.freqRx == 147.0 }
        b.tune(147.0)
        b.radio.pttDown()
        for _ in 0..<30 where b.events.isEmpty { b.fw.moduleAnswers(); b.heartbeat(after: 0.25) }
        for _ in 0..<4 { b.answer() }
        #expect(!b.radio.isPttRequested)
        #expect(!has(b.sent.last, HOST_STATE_PTT_REQUESTED))
        #expect(b.fw.transmittedOn.isEmpty)
    }

    @Test func deadModuleIsReportedOnceAndStopsRetrying() {
        let b = Bench(.main)
        b.fw.refuses = { _ in true }
        b.tune(147.0)
        for _ in 0..<60 { b.fw.moduleAnswers(); b.heartbeat(after: 0.25) }
        #expect(b.events == [.tuneFailed(147.0), .moduleNotResponding])
        let count = b.sent.count
        for _ in 0..<20 { b.heartbeat() }
        #expect(b.sent.count == count)

        // Picking the channel it's stuck on asks again.
        b.fw.refuses = { _ in false }
        b.tune(146.52)
        #expect(b.sent.count == count + 1)
        b.answer()
        #expect(b.radio.isAppliedStateInSync)
    }

    @Test(arguments: FakeFirmware.Build.allCases)
    fileprivate func radioWatchdogUnkeysTheApp(_ build: FakeFirmware.Build) {
        let b = Bench(build)
        b.radio.pttDown()
        b.heartbeat()
        #expect(b.radio.isVoiceTxActive)
        let before = b.sent.count

        b.fw.releaseHostPtt()
        b.heartbeat()
        #expect(b.events == [.pttReleased])
        #expect(!b.radio.isPttRequested)
        // One frame without PTT, which is what stops the mic.
        #expect(b.sent.count == before + 1)
        #expect(!has(b.sent.last, HOST_STATE_PTT_REQUESTED))
        b.heartbeat()
        #expect(b.radio.isAppliedStateInSync)
        #expect(b.events.count == 1)
        #expect(!b.fw.transmitting)

        b.radio.pttDown()
        b.heartbeat()
        #expect(b.radio.isVoiceTxActive)
        #expect(b.fw.transmitting)
    }

    @Test(arguments: FakeFirmware.Build.allCases)
    fileprivate func quickPttTapIsNotARelease(_ build: FakeFirmware.Build) {
        let b = Bench(build)
        b.radio.pttDown()
        b.radio.pttUp()
        b.heartbeat()
        b.heartbeat()
        #expect(b.events.isEmpty)
        #expect(!b.fw.transmitting)
    }

    @Test func lostFrameIsResentSlowly() {
        let b = Bench(.main)
        b.dropFrames = true
        b.tune(147.0)
        let count = b.sent.count
        for _ in 0..<3 { b.heartbeat() }
        #expect(b.sent.count == count)
        b.dropFrames = false
        b.heartbeat()
        #expect(b.sent.count == count + 1)
        #expect(b.sent.last?.sequence == b.sent.dropLast().last?.sequence)
        b.answer()
        #expect(b.fw.applied.freqRx == 147.0)
        #expect(b.events.isEmpty)
    }

    // Another host won the race for a sequence number: follow the radio.
    @Test func sameSequenceDifferentContentFollowsTheRadio() {
        let b = Bench(.main)
        b.dropFrames = true
        b.radio.pttDown()
        b.dropFrames = false
        b.fw.desired = channel(147.555, seq: b.sent.last!.sequence)
        b.fw.applied = b.fw.desired
        b.heartbeat()
        #expect(b.radio.desiredState.freqRx == 147.555)
        #expect(!b.radio.isPttRequested)
        #expect(b.events == [.pttReleased])
        #expect(b.sent.last?.freqRx == 147.555)
        #expect(has(b.sent.last, HOST_STATE_RX_AUDIO_OPEN))
        #expect(!has(b.sent.last, HOST_STATE_PTT_REQUESTED))
    }

    @Test func radioThatNeverEchoesDoesNotLoop() {
        let b = Bench(.main)
        for _ in 0..<40 {
            let r = b.fw.report
            b.radio.updateDeviceState(DeviceStateFrame(
                appliedSequence: b.sent.last!.sequence, memoryId: r.memoryId,
                flags: r.flags & ~HOST_STATE_RX_AUDIO_OPEN, bw: r.bw, freqTx: r.freqTx, freqRx: r.freqRx,
                ctcssTx: r.ctcssTx, squelch: r.squelch, ctcssRx: r.ctcssRx,
                radioModuleStatus: r.radioModuleStatus, mode: 1, lastError: 0, rssi: 0))
        }
        #expect(b.sent.count < 10)
    }

    @Test func errorLeftByAPacketIsCleared() {
        let b = Bench(.main)
        b.fw.lastError = 1
        let count = b.sent.count
        b.heartbeat()
        b.heartbeat()
        #expect(b.sent.count == count)
        b.heartbeat()
        b.heartbeat()
        #expect(b.sent.count == count + 1)
        b.heartbeat()
        #expect(b.radio.isAppliedStateInSync)
        #expect(b.events.isEmpty)
        #expect(b.radio.desiredState.freqRx == 146.52)
    }

    @Test func missingModuleGetsNothing() {
        let b = Bench(.main, moduleFound: false)
        b.tune(147.0)
        b.radio.pttDown()
        #expect(b.sent.isEmpty)
        #expect(!b.radio.isModuleFound)
        #expect(b.radio.ax25Route(simplexFrequency: 144.39) == nil)
        #expect(b.radio.ax25Route(simplexFrequency: nil) == nil)
    }

    // Either would retune the module and drop the carrier.
    @Test func squelchAndBandwidthWaitForUnkey() {
        let b = Bench(.main)
        b.radio.pttDown()
        b.heartbeat()
        let count = b.sent.count
        b.radio.setSquelch(7)
        b.radio.setBandwidth(DRA818_12K5)
        #expect(b.sent.count == count)
        #expect(b.radio.desiredSquelch == 7)
        #expect(b.fw.transmitting)
        b.radio.pttUp()
        #expect(b.sent.count == count + 1)
        #expect(b.sent.last?.squelch == 7)
        #expect(b.sent.last?.bw == DRA818_12K5)
        #expect(!has(b.sent.last, HOST_STATE_PTT_REQUESTED))
    }

    @Test func monitorIsASessionRequest() {
        let b = Bench(.main)
        b.radio.setMonitor(true)
        b.heartbeat()
        #expect(b.radio.isAppliedStateInSync)
        #expect(b.fw.session & HOST_STATE_SQ_OPEN_OVERRIDE != 0)
        b.radio.setMonitor(false)
        #expect(b.fw.session & HOST_STATE_SQ_OPEN_OVERRIDE == 0)
        b.radio.setMonitor(true)
        b.radio.detachTransport()
        #expect(!has(b.radio.desiredState, HOST_STATE_SQ_OPEN_OVERRIDE))
    }

    @Test func emphasisMapsToItsOwnBit() {
        let b = Bench(.main)
        b.radio.setFilters(emphasis: true, highpass: false, lowpass: false)
        #expect(has(b.sent.last, HOST_STATE_FILTER_PRE))
        #expect(!has(b.sent.last, HOST_STATE_FILTER_LOW | HOST_STATE_FILTER_HIGH))
    }

    // MARK: Packets

    @Test func packetRouteIsTheOnlyBandCheck() {
        // NOAA weather: receive only, but a beacon on its own channel may go.
        let b = Bench(.main, on: channel(162.55))
        #expect(b.radio.ax25Route(simplexFrequency: nil) == nil)
        #expect(b.radio.ax25Route(simplexFrequency: 144.39)
                == .onChannel(freq: 144.39, bw: DRA818_25K, ctcssTx: 0))
        #expect(b.radio.ax25Route(simplexFrequency: 151.82) == nil)
        #expect(b.radio.ax25Route(simplexFrequency: 144.0) == nil)  // emission crosses the edge
    }

    @Test func packetsArePinnedOnSimplexOnly() {
        let simplex = Bench(.main, on: channel(144.39))
        #expect(simplex.radio.ax25Route(simplexFrequency: nil)
                == .onChannel(freq: 144.39, bw: DRA818_25K, ctcssTx: 0))
        let split = Bench(.main, on: channel(146.94, tx: 146.34))
        #expect(split.radio.ax25Route(simplexFrequency: nil) == .current)
    }
}

// MARK: - HELLO

struct HelloTests {
    private func hello(version: UInt16 = 19, features: UInt8 = 0, trailer: [UInt8]) -> Data {
        var d = Data([UInt8(version & 0xFF), UInt8(version >> 8), RADIO_STATUS_FOUND])
        d.append(contentsOf: [0, 16, 0, 0, 0])
        withUnsafeBytes(of: Float(134)) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: Float(174)) { d.append(contentsOf: $0) }
        d.append(features)
        d.append(Data(count: 26))
        d.append(contentsOf: trailer)
        return d
    }

    @Test func readsDeviceName() {
        let name = Array("kv4p-vhf-1A2B3C".utf8)
        #expect(parseHello(hello(trailer: [UInt8(name.count)] + name))?.deviceName == "kv4p-vhf-1A2B3C")
    }

    @Test(arguments: [[], [0], [5, 0x61], [25] + [UInt8](repeating: 0x61, count: 25), [2, 0xFF, 0xFE]] as [[UInt8]])
    func badNameIsIgnoredNotFatal(_ trailer: [UInt8]) throws {
        let h = try #require(parseHello(hello(trailer: trailer)))
        #expect(h.deviceName == nil)
        #expect(h.firmwareVersion == 19)
        #expect(h.windowSize == 4096)
    }

    @Test func versionReadsEvenFromAShortHello() {
        #expect(parseHelloVersion(Data([17, 0])) == 17)
        #expect(parseHelloVersion(Data([17])) == nil)
        #expect(MIN_FIRMWARE_VERSION == 19)
    }

    @Test func hardwareConfigNeedsBothBits() throws {
        func missing(_ f: UInt8) throws -> Bool {
            try #require(parseHello(hello(features: f, trailer: []))).isHardwareConfigMissing
        }
        #expect(try !missing(FEATURE_NVS_MISSING))  // older layout: bit unused
        #expect(try !missing(FEATURE_HAS_NVS_STATUS))
        #expect(try missing(FEATURE_HAS_NVS_STATUS | FEATURE_NVS_MISSING))
    }
}

// MARK: - TX audio queue

struct TxAudioQueueTests {
    private final class Link { var chunks: [Data] = []; var open = true }

    private func make(window: Int, chunk: Int = .max) -> (FlowControlGate, Link) {
        let gate = FlowControlGate(), link = Link()
        gate.onSend = { link.chunks.append($0) }
        gate.canSend = { link.open }
        gate.chunkSize = { chunk }
        gate.setWindow(window)
        return (gate, link)
    }

    @Test func unkeyGoesAheadOfQueuedSpeech() {
        let (gate, link) = make(window: 0)
        gate.submitAudio(Data([1]), duration: 0.015)
        gate.submitAudio(Data([2]), duration: 0.015)
        gate.submit(Data([9]))
        gate.enlargeWindow(by: 10)
        #expect(link.chunks == [Data([9]), Data([1]), Data([2])])
    }

    @Test func controlNeverSplitsAStartedFrame() {
        let (gate, link) = make(window: 100, chunk: 2)
        link.open = false
        gate.submitAudio(Data([1, 2, 3, 4, 5]), duration: 0.015)
        gate.canSend = { link.chunks.count < 1 }  // room for a single chunk
        gate.resume()
        gate.submit(Data([9]))
        gate.dropAudio()  // the started frame still has to finish
        gate.canSend = { true }
        gate.resume()
        #expect(link.chunks == [Data([1, 2]), Data([3, 4]), Data([5]), Data([9])])
        #expect(gate.window == 94)
    }

    @Test func staleSpeechIsDroppedOldestFirst() {
        let (gate, link) = make(window: 0)
        for i in 0..<100 { gate.submitAudio(Data([UInt8(i)]), duration: 0.1) }
        #expect(gate.pending.count == 5)
        gate.enlargeWindow(by: 100)
        #expect(link.chunks.first == Data([95]))
    }

    @Test func batchSizeFollowsTheLink() {
        #expect(TxAudioBatcher.blocks(forWriteLength: 0) == 1)
        #expect(TxAudioBatcher.blocks(forWriteLength: 182) == 1)
        #expect(TxAudioBatcher.blocks(forWriteLength: 244) == 1)
        #expect(TxAudioBatcher.blocks(forWriteLength: 512) == 3)
        // Three blocks have to fit the write that earned them, escapes aside.
        #expect(buildKv4pVendorFrame(command: 0x0C, payload: Data(count: 3 * 128)).count <= 450)
    }

    @Test func batchesOnlyWholeBlocksInOrder() {
        var b = TxAudioBatcher()
        let block = { (n: UInt8) in Data(repeating: n, count: 128) }
        #expect(b.add(block(1), blocks: 3) == nil)
        #expect(b.add(Data(count: 60), blocks: 3) == nil)  // partial: dropped
        #expect(b.add(block(2), blocks: 3) == nil)
        #expect(b.add(block(3), blocks: 3) == block(1) + block(2) + block(3))
        // Nothing from one transmission leaks into the next.
        #expect(b.add(block(4), blocks: 3) == nil)
        b.reset()
        #expect(b.add(block(5), blocks: 1) == block(5))
    }

    @Test func lostAcknowledgementsAreRepairedOnlyWhenIdle() {
        let (gate, link) = make(window: 10)
        gate.submit(Data(count: 8))  // never acknowledged
        gate.submitAudio(Data(count: 5), duration: 0.015)
        #expect(link.chunks.count == 1)
        #expect(!gate.restoreWindowIfIdle())  // something is still waiting
        gate.dropAudio()
        #expect(gate.restoreWindowIfIdle())
        #expect(gate.window == 10)
        #expect(!gate.restoreWindowIfIdle())
    }

    @Test func windowBlockedOnlyWhenWaitingForWindow() {
        let (gate, link) = make(window: 3)
        #expect(!gate.isWindowBlocked)
        gate.submit(Data(count: 4))
        #expect(gate.isWindowBlocked)
        gate.enlargeWindow(by: 1)
        #expect(!gate.isWindowBlocked)
        #expect(link.chunks.count == 1)
    }
}

// MARK: - Radio buttons

struct PhysicalButtonRouterTests {
    private let b1 = DEVICE_STATE_PHYS_PTT_DOWN, b2 = DEVICE_STATE_PHYS_PTT2_DOWN

    @Test func pressAndReleaseFollowTheAssignment() {
        var r = PhysicalButtonRouter()
        let map: [PhysicalButtonAction] = [.ptt, .monitor]
        #expect(r.update(flags: 0, assignments: map, enabled: true) == [])
        #expect(r.update(flags: b1, assignments: map, enabled: true) == [.begin(.ptt, button: 0)])
        #expect(r.update(flags: b1, assignments: map, enabled: true) == [])
        #expect(r.update(flags: b1 | b2, assignments: map, enabled: true) == [.begin(.monitor, button: 1)])
        // Reassigned while held: the release still ends the PTT.
        #expect(r.update(flags: b2, assignments: [.none, .none], enabled: true) == [.end(.ptt, button: 0)])
        #expect(r.update(flags: 0, assignments: map, enabled: true) == [.end(.monitor, button: 1)])
    }

    @Test func buttonHeldAtConnectDoesNotKey() {
        var r = PhysicalButtonRouter()
        #expect(r.update(flags: b1, assignments: [.ptt, .ptt], enabled: true) == [])
        #expect(r.update(flags: 0, assignments: [.ptt, .ptt], enabled: true) == [])
        #expect(r.update(flags: b1, assignments: [.ptt, .ptt], enabled: true) == [.begin(.ptt, button: 0)])
    }

    @Test func backgroundIgnoresPressesUntilTheNextOne() {
        var r = PhysicalButtonRouter()
        let map: [PhysicalButtonAction] = [.ptt, .ptt]
        _ = r.update(flags: 0, assignments: map, enabled: true)
        #expect(r.update(flags: b1, assignments: map, enabled: false) == [])
        #expect(r.update(flags: b1, assignments: map, enabled: true) == [])  // back on screen, still held
        #expect(r.update(flags: 0, assignments: map, enabled: true) == [])

        _ = r.update(flags: b1, assignments: map, enabled: true)
        r.cancel()  // app went to the background mid-press
        #expect(r.update(flags: 0, assignments: map, enabled: true) == [])
    }
}

// MARK: - Small things

struct Firmware19MiscTests {
    @Test func frequenciesShowFourDecimalsOnlyWhenNeeded() {
        #expect(Float(146.52).mhzString == "146.520")
        #expect(Float(145.0125).mhzString == "145.0125")
        #expect(Float(145.0125).mhzString.count == 8)
        #expect(Float(446.00625).mhzString == "446.0063" || Float(446.00625).mhzString == "446.0062")
        #expect(Float(146.94 - 0.6).mhzString == "146.340")
    }

    @Test func removedTimeoutsMapToTheLongestLeft() {
        #expect(TxTimeout.supported(60) == 60)
        #expect(TxTimeout.supported(0) == 180)
        #expect(TxTimeout.supported(600) == 180)
        #expect(TxTimeout.options.allSatisfy { $0 < 200 })  // firmware's own limit
    }

    @Test func ownVoiceTransmissionHoldsABeacon() {
        var gate = BeaconDeferGate()
        #expect(gate.evaluate(.interval, interruptReception: true, squelched: true, talking: true) == .hold)
        #expect(gate.evaluate(.retry, interruptReception: true, squelched: true, talking: true) == .hold)
        #expect(gate.evaluate(.retry, interruptReception: true, squelched: true) == .send)
    }
}

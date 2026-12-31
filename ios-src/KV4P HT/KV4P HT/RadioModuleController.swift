import Foundation

/// Owns the iOS-side desired/applied radio state (port of Android's
/// `RadioModuleController`).
///
/// The transport (BLEManager) only knows how to write frames; this class
/// decides what the next desired-state snapshot should contain and when one
/// must be emitted. UI writes go through the problem-oriented setters, which
/// mutate desired state and send a `HostDesiredState` frame only when
/// something actually changed. Firmware `DEVICE_STATE` frames feed
/// `updateDeviceState(_:)`, which compares them with the last frame sent:
///
/// - applied sequence behind, no error: still tuning. Normal for up to a
///   second on every tune; only resent if it stays that way.
/// - behind with an error: the module refused the channel. Firmware doesn't
///   retry, so the frame is resent a few times, then the last channel that
///   worked is restored.
/// - caught up but different, or ahead: something else changed the radio (its
///   transmit watchdog, another host). Follow the radio, never re-key PTT.
///
/// TX_ALLOWED is derived here, not set by callers: every desired-state change
/// re-checks the TX frequency and bandwidth against `BandPlan` for the HELLO
/// module type and the user's TX band limits (Android calls `updateTxAllowed`
/// on each tune and from `updateTxLimitsForBand` instead).
///
/// Thread-safe: setters may be called from the main thread while transport
/// callbacks arrive on bleQueue. The injected send callback is invoked while
/// the internal lock is held, so it must not call back into this class
/// synchronously (BLEManager dispatches onto bleQueue).
nonisolated final class RadioModuleController: @unchecked Sendable {
    /// Things a device state revealed that the user should hear about.
    enum Event: Equatable, Sendable {
        /// The radio dropped a voice PTT the host still wanted.
        case pttReleased
        /// The module refused this RX frequency (MHz); the last working
        /// channel is being restored.
        case tuneFailed(Float)
        /// The module refuses the last working channel too.
        case moduleNotResponding
    }

    static let maxDesiredStateRetries = 3
    /// A frame still unapplied after this long was probably lost.
    static let lostFrameTimeout: TimeInterval = 2
    /// Spacing between resends after a refused channel. Longer than the
    /// firmware's module timeout (500 ms), so each resend gets its own answer.
    static let failureRetryInterval: TimeInterval = 0.6
    /// How long an error may outlast an applied frame before it's cleared
    /// with a fresh one (a failed packet override leaves one behind).
    static let staleErrorTimeout: TimeInterval = 1

    // Per-connection requests firmware doesn't share between hosts.
    private static let sessionFlags: UInt16 =
        HOST_STATE_RX_AUDIO_OPEN
        | HOST_STATE_ENABLE_STATUS_REPORTS
        | HOST_STATE_SQ_OPEN_OVERRIDE

    private static let desiredDeviceFlagsMask: UInt16 =
        HOST_STATE_RADIO_CONFIG_VALID
        | HOST_STATE_PTT_REQUESTED
        | HOST_STATE_RX_AUDIO_OPEN
        | HOST_STATE_HIGH_POWER
        | HOST_STATE_RSSI_ENABLED
        | HOST_STATE_FILTER_PRE
        | HOST_STATE_FILTER_HIGH
        | HOST_STATE_FILTER_LOW
        | HOST_STATE_TX_ALLOWED
        | HOST_STATE_ENABLE_STATUS_REPORTS
        | HOST_STATE_FREEDV_2400B
        | HOST_STATE_SQ_OPEN_OVERRIDE

    private static let defaultDesiredFlags: UInt16 =
        HOST_STATE_HIGH_POWER | HOST_STATE_RSSI_ENABLED | HOST_STATE_ENABLE_STATUS_REPORTS

    private static let initialDesiredState = HostDesiredState(
        sequence: 0, memoryId: -1, flags: defaultDesiredFlags, bw: DRA818_25K,
        freqTx: 0, freqRx: 0, ctcssTx: 0, squelch: 0, ctcssRx: 0)

    private let lock = NSRecursiveLock()

    private var send: ((HostDesiredState) -> Void)?
    private var firmwareInfo: HelloFrame?
    private var _txBandLimits = TxBandLimits.defaults
    private var _desiredState = RadioModuleController.initialDesiredState
    private var updateDepth = 0
    private var lastDesiredStateSent: HostDesiredState?
    private var lastDeviceState: DeviceStateFrame?
    private var _appliedStateInSync = false
    private var transportReady = false
    // False while the firmware can't talk to its SA818. Nothing is sent then:
    // a desired state would be saved by firmware without ever being tuned.
    private var moduleFound = false
    // Last channel the radio confirmed, restored when a tune is refused.
    private var lastGoodState: HostDesiredState?
    private var lastSendAt: TimeInterval = 0
    private var failureResends = 0
    private var gaveUp = false
    private var staleErrorSince: TimeInterval?
    private var raceAdoptions = 0
    // Sequence of the frame that requested the current PTT.
    private var pttSequence: UInt32?
    // Changing squelch or bandwidth retunes the module, which drops the
    // carrier, so these wait for unkey.
    private var deferredSquelch: UInt8?
    private var deferredBandwidth: UInt8?

    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    // MARK: - Transport lifecycle

    func attachTransport(_ send: @escaping (HostDesiredState) -> Void) {
        withLock {
            self.send = send
            transportReady = false
            moduleFound = true
            lastDesiredStateSent = _desiredState
            resetRecovery()
        }
    }

    func markTransportReady() {
        withLock {
            transportReady = true
            sendDesiredStateIfChanged()
        }
    }

    func detachTransport() {
        withLock {
            send = nil
            transportReady = false
            _desiredState.flags &= ~(HOST_STATE_PTT_REQUESTED | HOST_STATE_SQ_OPEN_OVERRIDE)
            lastDesiredStateSent = nil
            lastDeviceState = nil
            lastGoodState = nil
            firmwareInfo = nil
            _appliedStateInSync = false
            pttSequence = nil
            deferredSquelch = nil
            deferredBandwidth = nil
            resetRecovery()
        }
    }

    // MARK: - Seeding from HELLO

    func seedFirmwareInfo(_ hello: HelloFrame) {
        withLock {
            firmwareInfo = hello
            moduleFound = hello.radioModuleFound
            updateDesiredState { _ in }  // module type moves the TX band
        }
    }

    func seedFromDeviceState(_ state: DeviceStateFrame) {
        withLock {
            lastDeviceState = state
            _desiredState = desiredBaseline(from: state)
            lastGoodState = state.hasRadioConfig && state.lastError == 0 ? _desiredState : nil
            // Strip STATUS_REPORTS from the no-op baseline so the post-HELLO
            // flush always emits at least one frame that (re-)enables reports.
            lastDesiredStateSent = withFlags(_desiredState, _desiredState.flags & ~HOST_STATE_ENABLE_STATUS_REPORTS)
            _appliedStateInSync = isDeviceStateInSync(state, with: lastDesiredStateSent)
            resetRecovery()
            // Firmware persists TX_ALLOWED in NVS; re-derive it for this tune.
            applyTxPolicy(&_desiredState)
        }
    }

    // MARK: - TX band limits

    var txBandLimits: TxBandLimits {
        withLock { _txBandLimits }
    }

    /// New band edges re-derive TX_ALLOWED for the current tune right away.
    func setTxBandLimits(_ limits: TxBandLimits) {
        withLock {
            guard limits != _txBandLimits else { return }
            _txBandLimits = limits
            updateDesiredState { _ in }
        }
    }

    // MARK: - Batched updates

    func beginUpdate() {
        withLock { updateDepth += 1 }
    }

    func endUpdate() {
        withLock {
            guard updateDepth > 0 else { return }
            updateDepth -= 1
            if updateDepth == 0 {
                sendDesiredStateIfChanged(force: gaveUp)
            }
        }
    }

    // MARK: - Desired-state setters (UI writes)

    func pttDown() { setDesiredFlag(HOST_STATE_PTT_REQUESTED, true) }
    func pttUp()   { setDesiredFlag(HOST_STATE_PTT_REQUESTED, false) }

    func setBandwidth(_ bandwidth: UInt8) {
        withLock {
            if isPttRequested { deferredBandwidth = bandwidth; return }
            updateRadioConfig { $0.bw = bandwidth }
        }
    }

    func setTxFrequency(_ txFrequency: Float) {
        updateRadioConfig { $0.freqTx = txFrequency }
    }

    func setRxFrequency(_ rxFrequency: Float) {
        updateRadioConfig { $0.freqRx = rxFrequency }
    }

    func setMemoryId(_ memoryId: Int32) {
        updateRadioConfig { $0.memoryId = memoryId }
    }

    func setTxTone(_ txTone: UInt8) {
        updateRadioConfig { $0.ctcssTx = txTone }
    }

    func setRxTone(_ rxTone: UInt8) {
        updateRadioConfig { $0.ctcssRx = rxTone }
    }

    func setSquelch(_ squelch: UInt8) {
        withLock {
            if isPttRequested { deferredSquelch = squelch; return }
            updateRadioConfig { $0.squelch = squelch }
        }
    }

    /// Voice DSP in firmware, on the voice path only (squelch, APRS and FreeDV
    /// tap the audio before it). FILTER_LOW cuts below 300 Hz (high-pass),
    /// FILTER_HIGH cuts above 3 kHz (low-pass), FILTER_PRE is RX de-emphasis
    /// plus TX pre-emphasis.
    func setFilters(emphasis: Bool, highpass: Bool, lowpass: Bool) {
        withLock {
            var flags = _desiredState.flags & ~(HOST_STATE_FILTER_PRE | HOST_STATE_FILTER_HIGH | HOST_STATE_FILTER_LOW)
            if emphasis { flags |= HOST_STATE_FILTER_PRE }
            if highpass { flags |= HOST_STATE_FILTER_LOW }
            if lowpass  { flags |= HOST_STATE_FILTER_HIGH }
            updateDesiredState { $0.flags = flags }
        }
    }

    /// Monitor: hold squelch open until switched off.
    func setMonitor(_ on: Bool) {
        setDesiredFlag(HOST_STATE_SQ_OPEN_OVERRIDE, on)
    }

    func setHighPower(_ isHighPower: Bool) {
        setDesiredFlag(HOST_STATE_HIGH_POWER, isHighPower)
    }

    /// FreeDV 2400B digital voice. Ignored (forced off) unless the firmware
    /// advertises it in HELLO.
    func setFreeDv2400b(_ on: Bool) {
        setDesiredFlag(HOST_STATE_FREEDV_2400B, on && hasFreeDv2400b)
    }

    func setRssiEnabled(_ on: Bool) {
        setDesiredFlag(HOST_STATE_RSSI_ENABLED, on)
    }

    func openAudio() {
        withLock {
            updateDesiredState { $0.flags |= HOST_STATE_RX_AUDIO_OPEN | HOST_STATE_ENABLE_STATUS_REPORTS }
        }
    }

    func closeAudio() {
        clearDesiredFlags(HOST_STATE_RX_AUDIO_OPEN | HOST_STATE_PTT_REQUESTED | HOST_STATE_ENABLE_STATUS_REPORTS)
    }

    func stop() {
        clearDesiredFlags(HOST_STATE_RX_AUDIO_OPEN | HOST_STATE_PTT_REQUESTED | HOST_STATE_ENABLE_STATUS_REPORTS)
    }

    func flushDesiredState() {
        withLock { sendDesiredStateIfChanged() }
    }

    // MARK: - Firmware device state (UI reads)

    /// Feeds a status frame. Handle the returned events after this returns;
    /// the send callback may already have run under the lock.
    @discardableResult
    func updateDeviceState(_ state: DeviceStateFrame) -> [Event] {
        withLock {
            lastDeviceState = state
            if state.radioModuleStatus == RADIO_STATUS_FOUND { moduleFound = true }
            // Half a batch of UI writes is in; judge the next frame instead.
            guard updateDepth == 0, let lastSent = lastDesiredStateSent else {
                _appliedStateInSync = isDeviceStateInSync(state, with: lastDesiredStateSent)
                return []
            }
            let wasKeyed = isPttRequested
            var events: [Event] = []
            _appliedStateInSync = false

            if state.appliedSequence > lastSent.sequence {
                adopt(state)
            } else if state.appliedSequence < lastSent.sequence {
                if state.lastError == 0 {
                    if now() - lastSendAt >= Self.lostFrameTimeout { resendLastState() }
                } else if let event = recoverFromRefusedConfig(lastSent) {
                    events.append(event)
                }
            } else if state.lastError != 0 {
                clearStaleError()
            } else if isDeviceStateContentInSync(state, with: lastSent) {
                _appliedStateInSync = true
                lastGoodState = lastSent
                raceAdoptions = 0
                resetRecovery()
            } else {
                raceAdoptions += 1
                adopt(state)
            }

            let released = wasKeyed && !isPttRequested
            if released, events.isEmpty { events.append(.pttReleased) }
            // The transport stops the mic on the frame that drops PTT, so one
            // has to go out even when the radio already agrees.
            sendDesiredStateIfChanged(force: released && _appliedStateInSync)
            return events
        }
    }

    var desiredState: HostDesiredState {
        withLock { _desiredState }
    }

    var deviceState: DeviceStateFrame? {
        withLock { lastDeviceState }
    }

    var isAppliedStateInSync: Bool {
        withLock { _appliedStateInSync }
    }

    var isHighPowerEnabled: Bool { hasDesiredFlag(HOST_STATE_HIGH_POWER) }
    var isTxAllowed: Bool { hasDesiredFlag(HOST_STATE_TX_ALLOWED) }
    /// The host wants the transmitter keyed for voice.
    var isPttRequested: Bool { hasDesiredFlag(HOST_STATE_PTT_REQUESTED) }
    /// The radio is keyed because of the current voice PTT, not an older
    /// frame or a packet.
    var isVoiceTxActive: Bool {
        withLock {
            guard let pttSequence, let state = lastDeviceState else { return false }
            return state.appliedSequence >= pttSequence && (state.flags & DEVICE_STATE_TX_ACTIVE) != 0
        }
    }
    var desiredSquelch: UInt8 { withLock { deferredSquelch ?? _desiredState.squelch } }
    var desiredBandwidth: UInt8 { withLock { _desiredState.bw } }

    /// Band check for a TX frequency other than the desired one (e.g. an
    /// APRS beacon frequency) at the desired bandwidth. False before HELLO.
    func canTransmit(onFrequency freq: Float) -> Bool {
        withLock { canTransmit(onFrequency: freq, bandwidth: _desiredState.bw) }
    }

    /// Channel to stamp on an outgoing packet.
    enum Ax25Route: Equatable {
        /// Carries its own simplex channel (COMMAND_HOST_TX_AX25).
        case onChannel(freq: Float, bw: UInt8, ctcssTx: UInt8)
        /// Whatever the radio is tuned to (KISS DATA).
        case current
    }

    /// Where a packet may go out, or nil when it must not. The only band check
    /// `.onChannel` packets get: firmware sends them without looking at
    /// TX_ALLOWED. `simplexFrequency` nil means the current channel, pinned
    /// when it is simplex so a later retune can't take the packet with it.
    func ax25Route(simplexFrequency: Float?) -> Ax25Route? {
        withLock {
            guard moduleFound, firmwareInfo != nil else { return nil }
            let state = _desiredState
            if let freq = simplexFrequency {
                return canTransmit(onFrequency: freq, bandwidth: state.bw)
                    ? .onChannel(freq: freq, bw: state.bw, ctcssTx: 0) : nil
            }
            guard (state.flags & HOST_STATE_TX_ALLOWED) != 0 else { return nil }
            return state.freqTx == state.freqRx
                ? .onChannel(freq: state.freqTx, bw: state.bw, ctcssTx: state.ctcssTx) : .current
        }
    }

    var isSquelched: Bool { hasDeviceFlag(DEVICE_STATE_SQUELCHED) }

    /// The firmware can talk to its radio module.
    var isModuleFound: Bool { withLock { moduleFound } }

    // MARK: - Firmware metadata (from HELLO)

    var firmwareVersion: Int {
        withLock { firmwareInfo.map { Int($0.firmwareVersion) } ?? -1 }
    }

    var minRadioFreq: Float {
        withLock { firmwareInfo?.minFreq ?? 0.0 }
    }

    var maxRadioFreq: Float {
        withLock { firmwareInfo?.maxFreq ?? 999.0 }
    }

    /// Whether the module can tune `freq` (HELLO range). True before HELLO.
    func isTunable(_ freq: Float) -> Bool {
        withLock { firmwareInfo.map { freq >= $0.minFreq && freq <= $0.maxFreq } ?? true }
    }

    var hasHighLowPowerSwitch: Bool {
        withLock { firmwareInfo.map { ($0.features & FEATURE_HL_POWER) != 0 } ?? false }
    }

    var hasFreeDv2400b: Bool {
        withLock { firmwareInfo.map { ($0.features & FEATURE_FREEDV_2400B) != 0 } ?? false }
    }

    /// Voice mode the firmware reports it is running.
    var isFreeDv2400bActive: Bool { hasDeviceFlag(HOST_STATE_FREEDV_2400B) }

    // MARK: - Private

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func withFlags(_ state: HostDesiredState, _ flags: UInt16) -> HostDesiredState {
        var next = state
        next.flags = flags
        return next
    }

    private func desiredBaseline(from state: DeviceStateFrame, clearingRuntimeRequests: Bool = true) -> HostDesiredState {
        guard state.hasRadioConfig else {
            var baseline = Self.initialDesiredState
            baseline.sequence = state.appliedSequence
            return baseline
        }
        var flags = state.flags & Self.desiredDeviceFlagsMask & ~HOST_STATE_PTT_REQUESTED
        if clearingRuntimeRequests {
            flags &= ~HOST_STATE_RX_AUDIO_OPEN
        }
        flags |= HOST_STATE_ENABLE_STATUS_REPORTS
        return HostDesiredState(
            sequence: state.appliedSequence,
            memoryId: state.memoryId,
            flags: flags,
            bw: state.bw,
            freqTx: state.freqTx,
            freqRx: state.freqRx,
            ctcssTx: state.ctcssTx,
            squelch: state.squelch,
            ctcssRx: state.ctcssRx)
    }

    private func isDeviceStateInSync(_ deviceState: DeviceStateFrame?, with desiredState: HostDesiredState?) -> Bool {
        guard let deviceState, let desiredState, deviceState.lastError == 0 else { return false }
        guard deviceState.appliedSequence == desiredState.sequence else { return false }
        return isDeviceStateContentInSync(deviceState, with: desiredState)
    }

    private func isDeviceStateContentInSync(_ deviceState: DeviceStateFrame, with desiredState: HostDesiredState) -> Bool {
        guard deviceState.lastError == 0 else { return false }
        guard (deviceState.flags & Self.desiredDeviceFlagsMask) == (desiredState.flags & Self.desiredDeviceFlagsMask) else {
            return false
        }
        guard (desiredState.flags & HOST_STATE_RADIO_CONFIG_VALID) != 0 else { return true }
        return deviceState.bw == desiredState.bw
            && deviceState.memoryId == desiredState.memoryId
            && deviceState.freqTx == desiredState.freqTx
            && deviceState.freqRx == desiredState.freqRx
            && deviceState.ctcssTx == desiredState.ctcssTx
            && deviceState.squelch == desiredState.squelch
            && deviceState.ctcssRx == desiredState.ctcssRx
    }

    private func updateRadioConfig(_ change: (inout HostDesiredState) -> Void) {
        withLock {
            updateDesiredState { state in
                let before = state
                change(&state)
                if state != before {
                    state.flags |= HOST_STATE_RADIO_CONFIG_VALID
                }
            }
            // Picking the refused channel again is a retry.
            if gaveUp, updateDepth == 0 { sendDesiredStateIfChanged(force: true) }
        }
    }

    private func setDesiredFlag(_ flag: UInt16, _ enabled: Bool) {
        withLock {
            updateDesiredState { state in
                if enabled { state.flags |= flag } else { state.flags &= ~flag }
            }
        }
    }

    private func clearDesiredFlags(_ flags: UInt16) {
        withLock {
            updateDesiredState { $0.flags &= ~flags }
        }
    }

    private func updateDesiredState(_ change: (inout HostDesiredState) -> Void) {
        var next = _desiredState
        change(&next)
        applyTxPolicy(&next)
        if (next.flags & HOST_STATE_PTT_REQUESTED) == 0, deferredSquelch != nil || deferredBandwidth != nil {
            if let deferredSquelch { next.squelch = deferredSquelch }
            if let deferredBandwidth { next.bw = deferredBandwidth }
            deferredSquelch = nil
            deferredBandwidth = nil
            applyTxPolicy(&next)
        }
        if next != _desiredState {
            _desiredState = next
            sendDesiredStateIfChanged()
        }
    }

    private func isConfigTunable(_ state: HostDesiredState) -> Bool {
        (state.flags & HOST_STATE_RADIO_CONFIG_VALID) == 0
            || (isTunable(state.freqTx) && isTunable(state.freqRx))
    }

    private func canTransmit(onFrequency freq: Float, bandwidth: UInt8) -> Bool {
        guard let firmwareInfo else { return false }
        return BandPlan.canTransmit(onFrequency: freq, bandwidth: bandwidth,
                                    rfModuleType: firmwareInfo.rfModuleType,
                                    limits: _txBandLimits,
                                    moduleRange: firmwareInfo.tuneRange)
    }

    // Firmware gates PTT and AX.25 TX on TX_ALLOWED alone. Dropping it also
    // drops any PTT request, so a held/sticky PTT can't follow a tune out of
    // band and key up later when the flag returns.
    private func applyTxPolicy(_ state: inout HostDesiredState) {
        let allowed = (state.flags & HOST_STATE_RADIO_CONFIG_VALID) != 0
            && canTransmit(onFrequency: state.freqTx, bandwidth: state.bw)
        if allowed {
            state.flags |= HOST_STATE_TX_ALLOWED
        } else {
            state.flags &= ~(HOST_STATE_TX_ALLOWED | HOST_STATE_PTT_REQUESTED)
        }
    }

    private func hasDesiredFlag(_ flag: UInt16) -> Bool {
        withLock { (_desiredState.flags & flag) != 0 }
    }

    private func hasDeviceFlag(_ flag: UInt16) -> Bool {
        withLock { lastDeviceState.map { ($0.flags & flag) != 0 } ?? false }
    }

    // MARK: - Sync recovery

    private func resetRecovery() {
        failureResends = 0
        gaveUp = false
        staleErrorSince = nil
    }

    // Takes over the radio's own state (never PTT), keeping this host's
    // session requests. If the radio keeps disagreeing with those, let go.
    private func adopt(_ state: DeviceStateFrame) {
        let session = _desiredState.flags & Self.sessionFlags
        _desiredState = desiredBaseline(from: state, clearingRuntimeRequests: false)
        lastDesiredStateSent = _desiredState
        lastGoodState = _desiredState
        pttSequence = nil
        _appliedStateInSync = true
        resetRecovery()
        updateDesiredState { next in
            if raceAdoptions <= Self.maxDesiredStateRetries {
                next.flags = next.flags & ~Self.sessionFlags | session
            }
        }
    }

    // The module refused `lastSent`: ask again a few times, then go back to
    // the last channel that worked.
    private func recoverFromRefusedConfig(_ lastSent: HostDesiredState) -> Event? {
        guard !gaveUp, _desiredState == lastSent,
              now() - lastSendAt >= Self.failureRetryInterval else { return nil }
        if failureResends < Self.maxDesiredStateRetries {
            failureResends += 1
            resendLastState()
            return nil
        }
        gaveUp = true
        _desiredState.flags &= ~HOST_STATE_PTT_REQUESTED
        guard let good = lastGoodState, !hasSameChannel(good, lastSent) else {
            sendDesiredStateIfChanged(recovering: true)  // only if PTT was on
            return .moduleNotResponding
        }
        _desiredState.bw = good.bw
        _desiredState.freqTx = good.freqTx
        _desiredState.freqRx = good.freqRx
        _desiredState.ctcssTx = good.ctcssTx
        _desiredState.ctcssRx = good.ctcssRx
        _desiredState.squelch = good.squelch
        _desiredState.memoryId = good.memoryId
        // The refused memory may have switched the voice mode too.
        _desiredState.flags = (_desiredState.flags & ~HOST_STATE_FREEDV_2400B)
            | (good.flags & HOST_STATE_FREEDV_2400B)
        deferredSquelch = nil
        deferredBandwidth = nil
        applyTxPolicy(&_desiredState)
        sendDesiredStateIfChanged()
        return .tuneFailed(lastSent.freqRx)
    }

    private func hasSameChannel(_ a: HostDesiredState, _ b: HostDesiredState) -> Bool {
        a.bw == b.bw && a.freqTx == b.freqTx && a.freqRx == b.freqRx
            && a.ctcssTx == b.ctcssTx && a.ctcssRx == b.ctcssRx
            && a.squelch == b.squelch && a.memoryId == b.memoryId
    }

    // Everything sent is applied, so the error belongs to something else (a
    // packet's own channel). A new sequence makes firmware re-check and clear it.
    private func clearStaleError() {
        guard let since = staleErrorSince else { staleErrorSince = now(); return }
        guard now() - since >= Self.staleErrorTimeout,
              failureResends < Self.maxDesiredStateRetries else { return }
        failureResends += 1
        staleErrorSince = now()
        sendDesiredStateIfChanged(force: true, recovering: true)
    }

    // `force` sends even without a change; `recovering` keeps the retry
    // budget, which any other new frame starts over.
    private func sendDesiredStateIfChanged(force: Bool = false, recovering: Bool = false) {
        guard updateDepth == 0, let send, transportReady, moduleFound else { return }
        guard force || _desiredState != lastDesiredStateSent else { return }
        // FW 19 (tag v2.1.0.1) retries a refused SA818 group command forever,
        // and the module refuses out-of-range frequencies, so one would hang
        // the radio. Drop the whole change (a partial one could pair a new RX
        // with a stale TX frequency).
        guard isConfigTunable(_desiredState) else {
            if let lastDesiredStateSent { _desiredState = lastDesiredStateSent }
            return
        }
        let appliedSequence = lastDeviceState?.appliedSequence ?? _desiredState.sequence
        _desiredState.sequence = max(_desiredState.sequence, appliedSequence) &+ 1
        if !isPttRequested {
            pttSequence = nil
        } else if pttSequence == nil {
            pttSequence = _desiredState.sequence
        }
        lastDesiredStateSent = _desiredState
        lastSendAt = now()
        _appliedStateInSync = false
        if !recovering { resetRecovery() }
        send(_desiredState)
    }

    // Same sequence, so firmware ignores it if the first copy did arrive.
    private func resendLastState() {
        guard let send, transportReady, moduleFound,
              let lastSent = lastDesiredStateSent, _desiredState == lastSent else { return }
        lastSendAt = now()
        send(lastSent)
    }
}

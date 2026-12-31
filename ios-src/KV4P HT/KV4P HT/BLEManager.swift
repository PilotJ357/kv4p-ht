import Foundation
@preconcurrency import CoreBluetooth
import CoreLocation

private let BLE_KISS_SERVICE_UUID = CBUUID(string: "00000001-ba2a-46c9-ae49-01b0961f68bb")
private let BLE_KISS_TX_CHAR_UUID = CBUUID(string: "00000003-ba2a-46c9-ae49-01b0961f68bb")
private let BLE_KISS_RX_CHAR_UUID = CBUUID(string: "00000002-ba2a-46c9-ae49-01b0961f68bb")

enum BLEState {
    case idle, scanning, connecting, connected, ready
}

/// A radio turned away for running firmware older than MIN_FIRMWARE_VERSION.
struct OutdatedRadio: Equatable {
    var name: String
    var firmwareVersion: Int
}

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
}

@Observable
class BLEManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var bleState: BLEState = .idle
    var discoveredDevices: [DiscoveredDevice] = []
    var hello: HelloFrame?
    var deviceState: DeviceStateFrame?
    /// Name of the radio being linked: advertised first, then from HELLO.
    var radioName: String?
    /// Set when the last radio was turned away; cleared by the next attempt.
    var outdatedRadio: OutdatedRadio?
    /// Crash summary the radio saved before its last restart. Firmware sends
    /// it after every HELLO until the radio is power-cycled.
    var crashReport: String?
    @ObservationIgnored var audioFrameCount: Int = 0
    var logEntries: [String] = []
    var bleUnavailable = false
    var audioPlaying = false
    var audioAvailable = false
    // True while the simulated demo radio stands in for hardware.
    var isDemo = false
    // Read on main when demo mode starts; demo stations cluster around it.
    @ObservationIgnored var demoLocationProvider: (() -> CLLocationCoordinate2D?)?
    // Called on bleQueue with decoded AX.25 frame bytes (no FCS).
    @ObservationIgnored var onAx25Frame: ((Data) -> Void)?
    // Called on bleQueue after HELLO seeding + transport ready, so the app can
    // re-apply user-level desired state (e.g. squelch) on each (re)connect.
    @ObservationIgnored var onTransportReady: (() -> Void)?
    // Fired (on main) after each device-state frame is applied, with whatever
    // the controller found in it.
    @ObservationIgnored var onDeviceState: ((DeviceStateFrame, [RadioModuleController.Event]) -> Void)?
    // Fired on main when a ready link (or the demo) ends.
    @ObservationIgnored var onLinkLost: (() -> Void)?
    // Fired on main when demo mode starts (true) — before any demo frame is
    // delivered — and ends (false), after the last one.
    @ObservationIgnored var onDemoSessionChanged: ((Bool) -> Void)?

    private let bleQueue = DispatchQueue(label: "kv4p-ht.ble", qos: .userInitiated)
    private let audio = AudioManager()
    // Radio state lives in the controller; this class is transport only.
    @ObservationIgnored private let radio: RadioModuleController
    // Confined to bleQueue.
    @ObservationIgnored private let gate = FlowControlGate()

    func setAudioSampleHook(_ handler: (([Float], Int) -> Void)?) {
        audio.onDecodedSamples = handler
    }

    /// Open/close the phone-side software squelch gate on RX playback.
    func setRxAudioMuted(_ on: Bool) {
        audio.setRxMuted(on)
    }
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var rxChar: CBCharacteristic?
    private var parser = KissParser()
    @ObservationIgnored private var pendingLogEntries: [String] = []
    @ObservationIgnored private var logFlushScheduled = false
    @ObservationIgnored private var transmitting = false
    @ObservationIgnored private var userInitiatedDisconnect = false
    // Confined to bleQueue. Non-nil while demo mode is active.
    @ObservationIgnored private var demo: DemoRadio?
    // Confined to bleQueue. Link-setup watchdog: firmware sends HELLO only on
    // the CCCD subscribe edge, so if iOS reuses a link the firmware never saw
    // drop (CCCD still enabled), no HELLO arrives and setup hangs. Bumping
    // setupToken cancels the pending watchdog.
    // Main-thread only. Smoothed advertisement RSSI per scanned radio and when
    // it was last published to discoveredDevices.
    @ObservationIgnored private var scanRSSI: [UUID: (average: Double, shownAt: Date)] = [:]
    @ObservationIgnored private var helloReceived = false
    @ObservationIgnored private var resubscribeAttempted = false
    @ObservationIgnored private var setupToken = 0
    // Confined to bleQueue. See canWriteNow().
    @ObservationIgnored private var hasWritten = false
    @ObservationIgnored private var writePollArmed = false
    @ObservationIgnored private var stallToken = 0
    @ObservationIgnored private var stallWatchArmed = false
    @ObservationIgnored private var quietToken = 0

    init(radio: RadioModuleController) {
        self.radio = radio
        super.init()
        gate.onSend = { [weak self] chunk in self?.writeChunk(chunk) }
        gate.canSend = { [weak self] in self?.canWriteNow() ?? true }
        gate.chunkSize = { [weak self] in
            self?.peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? .max
        }
        central = CBCentralManager(delegate: self, queue: bleQueue)
        audioAvailable = audio.isAvailable  // nonisolated — no await needed
    }

    func startScan() {
        // Scanning over a live link would show it as disconnected for good.
        guard central.state == .poweredOn, bleState == .idle || bleState == .scanning else { return }
        onMain {
            self.discoveredDevices = []
            self.scanRSSI = [:]
            self.outdatedRadio = nil
            self.bleState = .scanning
        }
        central.scanForPeripherals(withServices: [BLE_KISS_SERVICE_UUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        log("Scanning for KV4P BLE radios...")
    }

    func stopScan() {
        central.stopScan()
        onMain { if self.bleState == .scanning { self.bleState = .idle } }
    }

    func connect(_ device: DiscoveredDevice) {
        stopScan()
        onMain {
            self.outdatedRadio = nil
            self.radioName = device.name
            self.bleState = .connecting
        }
        bleQueue.async { [weak self] in
            guard let self else { return }
            // Drop a pending auto-reconnect to a different radio; its
            // didDisconnect is ignored since it's no longer current.
            if let old = self.peripheral, old.identifier != device.peripheral.identifier {
                self.peripheral = nil
                self.central.cancelPeripheralConnection(old)
            }
            self.userInitiatedDisconnect = false
            self.peripheral = device.peripheral
            self.becomeDelegate(of: device.peripheral)
            self.central.connect(device.peripheral)
            self.log("Connecting to \(device.name)...")
        }
    }

    func disconnect() {
        if isDemo { stopDemo(); return }
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.userInitiatedDisconnect = true
            guard let p = self.peripheral else { return }  // see didDisconnect
            // A connect that never completed gets no didDisconnect.
            let pending = p.state != .connected && p.state != .disconnecting
            self.central.cancelPeripheralConnection(p)
            if pending {
                self.peripheral = nil
                self.userInitiatedDisconnect = false
                self.onMain { self.bleState = .idle }
                self.log("Connect cancelled")
            }
        }
    }

    // MARK: – Demo mode

    // Simulated radio for App Review / trying the app without hardware.
    // Runs through the same HELLO / desired-state / AX.25 paths as a real
    // radio, minus BLE, audio and mic capture. Call from main.
    func connectDemo() {
        guard !isDemo, peripheral == nil else { return }
        let center = demoLocationProvider?() ?? DemoRadio.defaultCenter
        stopScan()
        isDemo = true
        outdatedRadio = nil
        crashReport = nil
        radioName = nil
        onDemoSessionChanged?(true)
        bleState = .connecting
        bleQueue.async { [weak self] in
            guard let self else { return }
            let demo = DemoRadio(queue: self.bleQueue, center: center)
            demo.onDeviceState = { [weak self] ds in self?.applyDeviceState(ds) }
            demo.onAx25Frame = { [weak self] data in self?.deliverAx25Frame(data) }
            self.demo = demo
            self.log("Demo mode — simulated radio, nothing is transmitted")
            // Mimic connect + HELLO latency so the UI walks through its states.
            self.bleQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.demo === demo else { return }
                self.applyHello(demo.hello)
                demo.start()
            }
        }
    }

    private func stopDemo() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.demo?.stop()
            self.demo = nil
            self.radio.detachTransport()
            self.log("Demo mode ended")
            // Queued behind any state updates the demo already posted to main.
            self.onMain {
                self.isDemo = false
                self.onDemoSessionChanged?(false)
                self.bleState = .idle
                self.hello = nil
                self.deviceState = nil
                self.onLinkLost?()
            }
        }
    }

    func recoverAudioIfNeeded() {
        Task { await audio.recoverIfNeeded() }
    }

    // Transport hook for RadioModuleController — the controller decides what
    // to send and when; this only encodes, gates, and writes. Also where the
    // audio handoff happens: mic capture follows the PTT_REQUESTED flag of
    // frames actually emitted.
    private func sendDesiredState(_ state: HostDesiredState) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let demo = self.demo {
                demo.apply(state)
            } else {
                let frame = buildKv4pVendorFrame(command: 0x0D, payload: state.encoded())
                // Speech still queued would only delay the unkey.
                if (state.flags & HOST_STATE_PTT_REQUESTED) == 0 { self.gate.dropAudio() }
                self.gate.submit(frame)
                self.watchForStall()
            }
            let ptt = (state.flags & HOST_STATE_PTT_REQUESTED) != 0
            if self.demo == nil && ptt != self.transmitting {
                if ptt {
                    self.startTransmitting(digital: (state.flags & HOST_STATE_FREEDV_2400B) != 0)
                } else {
                    self.stopTransmitting()
                }
            }
            self.log(String(format: "→ DesiredState seq=%d tx=%.4f rx=%.4f sq=%d flags=0x%04X bw=%d tone=%d",
                            state.sequence, state.freqTx, state.freqRx, state.squelch,
                            state.flags, state.bw, state.ctcssTx))
        }
    }

    // Sends raw AX.25 bytes (no FCS) for the firmware's AFSK modem to
    // transmit; firmware keys and unkeys PTT itself. With `simplexFrequency`
    // the packet goes out simplex on that channel, else on the current one.
    // Returns false, sending nothing, where the controller refuses the channel.
    @discardableResult
    func sendAx25Frame(_ ax25: Data, simplexFrequency: Float? = nil) -> Bool {
        guard let route = radio.ax25Route(simplexFrequency: simplexFrequency) else { return false }
        let frame = switch route {
        case .onChannel(let freq, let bw, let tone):
            buildAx25TxOverrideFrame(ax25, freqTx: freq, bw: bw, ctcssTx: tone)
        case .current:
            buildKissDataFrame(ax25)
        }
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let demo = self.demo {
                demo.receiveAx25(ax25)
            } else {
                self.gate.submit(frame)
                self.watchForStall()
            }
        }
        log("→ AX.25 \(ax25.count)B")
        return true
    }

    @ObservationIgnored private var txAudioFrameCount = 0

    @ObservationIgnored private var txBatcher = TxAudioBatcher()

    private func sendTxAudio(_ adpcmBlock: Data) {
        let writeLength = peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 0
        guard let payload = txBatcher.add(
            adpcmBlock, blocks: TxAudioBatcher.blocks(forWriteLength: writeLength)) else { return }
        let frame = buildKv4pVendorFrame(command: 0x0C, payload: payload)
        // 249 samples per ADPCM block at 16 kHz.
        let blocks = payload.count / TxAudioBatcher.blockSize
        gate.submitAudio(frame, duration: Double(blocks) * 249 / 16_000)
        watchForStall()
        txAudioFrameCount += 1
        if txAudioFrameCount % 25 == 1 {
            print("[BLE] TX audio #\(txAudioFrameCount) payload=\(payload.count)B wire=\(frame.count)B periph=\(peripheral != nil) rxChar=\(rxChar != nil)")
        }
    }

    // FreeDV 2400B: one 7-byte Codec2 1300 frame per command. Firmware only
    // accepts these in TX with HOST_STATE_FREEDV_2400B set, and drops 0x0C
    // ADPCM while the flag is on.
    private func sendTxDigital(_ codec2Frame: Data) {
        gate.submitAudio(buildKv4pVendorFrame(command: 0x0E, payload: codec2Frame), duration: 0.04)
        watchForStall()
        txAudioFrameCount += 1
    }

    // Audio start/stop steps run strictly in order. As separate tasks, a quick
    // PTT tap could run its stop before its start and leave the mic on.
    @ObservationIgnored private var audioWork: Task<Void, Never>?

    private func enqueueAudioWork(_ work: @escaping () async -> Void) {
        let previous = audioWork
        audioWork = Task {
            await previous?.value
            await work()
        }
    }

    private func startTransmitting(digital: Bool) {
        guard !transmitting else { return }
        transmitting = true
        txAudioFrameCount = 0
        txBatcher.reset()
        enqueueAudioWork { [weak self] in
            guard let self else { return }
            await self.audio.stopMicCapture()
            await self.audio.startMicCapture(codec2: digital) { [weak self] frame in
                guard let self else { return }
                self.bleQueue.async {
                    // Captured before the unkey, delivered after it.
                    guard self.transmitting else { return }
                    if digital { self.sendTxDigital(frame) } else { self.sendTxAudio(frame) }
                }
            }
            self.log(digital ? "TX: mic capture started (FreeDV 2400B)" : "TX: mic capture started")
        }
    }

    private func stopTransmitting() {
        guard transmitting else { print("[BLE] stopTransmitting: already stopped"); return }
        transmitting = false
        print("[BLE] stopTransmitting: firing stopMicCapture task")
        enqueueAudioWork { [weak self] in
            guard let self else { print("[BLE] stopTransmitting: self deallocated"); return }
            print("[BLE] stopTransmitting: awaiting stopMicCapture")
            await self.audio.stopMicCapture()
            print("[BLE] stopTransmitting: stopMicCapture done")
            self.log("TX: mic capture stopped")
        }
    }

    // MARK: – CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            onMain { self.bleUnavailable = false }
            log("BLE ready")
        case .poweredOff:
            let demoActive = demo != nil
            onMain {
                self.bleUnavailable = true
                if !demoActive { self.bleState = .idle }
            }
            log("BLE powered off")
        case .unauthorized:
            onMain { self.bleUnavailable = true }
            log("BLE unauthorized — check permissions")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // The advertised name tells radios apart; peripheral.name can be a
        // stale cached one.
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name ?? "KV4P-HT"
        let rssi = RSSI.intValue
        guard rssi != 127 else { return }  // 127 = RSSI unavailable
        onMain {
            // Advertisement RSSI is noisy and, with duplicates allowed, arrives
            // many times a second. Smooth it and publish at most once a second
            // per radio so the picker's signal readout stays readable.
            let id = peripheral.identifier
            let now = Date()
            var filter = self.scanRSSI[id] ?? (average: Double(rssi), shownAt: .distantPast)
            filter.average += 0.25 * (Double(rssi) - filter.average)
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == id }) {
                if self.discoveredDevices[idx].name != name { self.discoveredDevices[idx].name = name }
                if now.timeIntervalSince(filter.shownAt) >= 1 {
                    self.discoveredDevices[idx].rssi = Int(filter.average.rounded())
                    filter.shownAt = now
                }
            } else {
                self.discoveredDevices.append(DiscoveredDevice(
                    id: id, peripheral: peripheral, name: name, rssi: rssi))
                filter.shownAt = now
            }
            self.scanRSSI[id] = filter
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onMain { self.bleState = .connected }
        helloReceived = false
        resubscribeAttempted = false
        hasWritten = false
        log("Connected — discovering services")
        // Firmware drops unsubscribed clients at 10s; don't wait longer.
        armSetupWatchdog(after: 10) { [weak self] in
            self?.dropLinkForRetry("notifications never became active")
        }
        peripheral.discoverServices([BLE_KISS_SERVICE_UUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        self.peripheral = nil
        onMain { self.bleState = .idle }
        log("Connect failed: \(error?.localizedDescription ?? "unknown")")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // A radio we already switched away from (see connect()).
        guard peripheral.identifier == self.peripheral?.identifier else {
            log("Dropped stale link to \(peripheral.name ?? "radio")")
            return
        }
        let shouldReconnect = !userInitiatedDisconnect
        let wasReady = helloReceived
        userInitiatedDisconnect = false
        setupToken &+= 1
        helloReceived = false
        onMain {
            self.bleState = shouldReconnect ? .connecting : .idle
            self.hello = nil
            self.deviceState = nil
            self.audioPlaying = false
            if wasReady { self.onLinkLost?() }
        }
        self.peripheral = nil
        txChar = nil
        rxChar = nil
        audioFrameCount = 0
        transmitting = false
        parser.reset()
        radio.detachTransport()
        gate.reset()
        cancelStallWatch()
        enqueueAudioWork { [weak self] in
            guard let self else { return }
            // stop() must finish before a reconnect's audio.start().
            await self.audio.stop()
            guard shouldReconnect else { return }
            self.bleQueue.async {
                // User disconnected, picked a radio, or started demo while
                // audio was stopping — don't fight them.
                if self.userInitiatedDisconnect {
                    self.userInitiatedDisconnect = false
                    self.onMain { self.bleState = .idle }
                    return
                }
                guard self.peripheral == nil, self.demo == nil else { return }
                // Pending connects never time out; with bluetooth-central
                // background mode iOS wakes us when the radio reappears.
                self.peripheral = peripheral
                self.becomeDelegate(of: peripheral)
                self.central.connect(peripheral)
                self.log("Reconnecting when radio reappears...")
            }
        }
        log(error == nil ? "Disconnected"
                         : "Disconnected unexpectedly: \(error!.localizedDescription)")
    }

    // MARK: – CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            dropLinkForRetry("service discovery failed: \(error.localizedDescription)")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == BLE_KISS_SERVICE_UUID }) else {
            dropLinkForRetry("KISS service missing")
            return
        }
        peripheral.discoverCharacteristics([BLE_KISS_TX_CHAR_UUID, BLE_KISS_RX_CHAR_UUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == BLE_KISS_SERVICE_UUID }) else { return }
        log("KISS service invalidated — rediscovering")
        txChar = nil
        rxChar = nil
        peripheral.discoverServices([BLE_KISS_SERVICE_UUID])
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            dropLinkForRetry("characteristic discovery failed: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics,
              chars.contains(where: { $0.uuid == BLE_KISS_TX_CHAR_UUID }),
              chars.contains(where: { $0.uuid == BLE_KISS_RX_CHAR_UUID })
        else {
            dropLinkForRetry("KISS characteristics missing")
            return
        }
        for char in chars {
            switch char.uuid {
            case BLE_KISS_TX_CHAR_UUID:
                txChar = char
                peripheral.setNotifyValue(true, for: char)
                log("TX char found — subscribing")
            case BLE_KISS_RX_CHAR_UUID:
                rxChar = char
                log("RX char found")
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == BLE_KISS_TX_CHAR_UUID, !helloReceived else { return }
        if let error {
            dropLinkForRetry("notify subscribe failed: \(error.localizedDescription)")
            return
        }
        if characteristic.isNotifying {
            log("TX notifications active — waiting for HELLO (~1s)")
            armSetupWatchdog(after: 3) { [weak self] in
                guard let self else { return }
                guard !self.resubscribeAttempted else {
                    self.dropLinkForRetry("no HELLO after resubscribe")
                    return
                }
                // Likely a reused link whose firmware session never ended.
                // CCCD off→on makes the firmware reset the session and resend
                // HELLO.
                self.resubscribeAttempted = true
                self.log("No HELLO — toggling notifications to restart firmware session")
                peripheral.setNotifyValue(false, for: characteristic)
                self.armSetupWatchdog(after: 5) { [weak self] in
                    self?.dropLinkForRetry("notify toggle stalled")
                }
            }
        } else if resubscribeAttempted {
            // Give the firmware loop time to observe the unsubscribed state.
            bleQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.peripheral === peripheral, !self.helloReceived,
                      peripheral.state == .connected else { return }
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }
        let frames = parser.feed(data)
        for (cmd, payload) in frames {
            switch cmd {
            case 0x06: handleVendorFrame(payload)
            case 0x00: deliverAx25Frame(payload)
            default:   break
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        gate.resume()
    }

    // MARK: – Private

    private func handleVendorFrame(_ payload: Data) {
        guard payload.count >= 6,
              payload.prefix(4) == Data(KV4P_VENDOR_PREFIX),
              payload[4] == KV4P_PROTOCOL_VERSION
        else { return }

        let command = payload[5]
        let body    = payload.dropFirst(6)

        // A reused link can carry a stale firmware session's audio, window
        // and state frames before HELLO; they'd seed the controller and gate
        // with the wrong baseline.
        if !helloReceived && (command == 0x0C || command == 0x0E || command == 0x09 || command == 0x0B) { return }

        switch command {
        case 0x06:
            if let version = parseHelloVersion(Data(body)), version < MIN_FIRMWARE_VERSION {
                rejectOutdatedRadio(version: Int(version))
            } else if let h = parseHello(Data(body)) {
                gate.setWindow(Int(h.windowSize))
                applyHello(h)
            }
        case 0x0C:
            audioFrameCount += 1
            let frameData = Data(body)
            audio.feedAdpcmFrame(frameData)
            // ~64 ADPCM frames/sec; log RX audio level + RSSI once per second to
            // diagnose SA818 front-end overload (peak pinned ~1.0 + clips = the
            // RX audio is clipping, which garbles AFSK/APRS decode).
            if audioFrameCount % 64 == 0 {
                let s = audio.takeRxStats()
                let rssi = deviceState?.rssi ?? 0
                log(String(format: "RX audio: peak=%.2f clips=%d rssi=%d sq=%@",
                           s.peak, s.clips, Int(rssi),
                           radio.isSquelched ? "closed" : "OPEN"))
            }
        case 0x0E:
            // FreeDV 2400B voice; firmware only sends these past its own
            // FreeDV squelch.
            audio.feedCodec2Frame(Data(body))
        case 0x09:
            if let size = parseWindowUpdate(Data(body)) {
                cancelStallWatch()
                gate.enlargeWindow(by: Int(size))
                restoreWindowWhenQuiet()
                watchForStall()
            }
        case 0x0B:
            if let ds = parseDeviceState(Data(body)) {
                applyDeviceState(ds)
            }
        case 0x11:
            if let text = String(bytes: body, encoding: .utf8), !text.isEmpty {
                log("← Crash report from the radio (\(text.count) chars)")
                onMain { self.crashReport = text }
            }
        case 0x01, 0x02, 0x03:
            // Drop the firmware's periodic loop-frequency spam; keep other debug.
            if let s = String(bytes: body, encoding: .utf8),
               !s.contains("measureLoopFrequency") { log("← DBG: \(s)") }
        default:
            break
        }
    }

    // Drops the link without the auto-reconnect: retrying can't help until the
    // radio is reflashed, and this firmware may misread our frames.
    private func rejectOutdatedRadio(version: Int) {
        guard !helloReceived, let p = peripheral else { return }
        helloReceived = true
        setupToken &+= 1
        userInitiatedDisconnect = true
        log("Firmware \(version) is too old (need \(MIN_FIRMWARE_VERSION)) — disconnecting")
        onMain {
            self.outdatedRadio = OutdatedRadio(name: self.radioName ?? p.name ?? "This radio",
                                               firmwareVersion: version)
        }
        central.cancelPeripheralConnection(p)
    }

    // HELLO = FirmwareVersion + initial DeviceState. Seed both into the
    // controller and surface the applied state to the UI before any
    // app-driven changes go out. Shared by the BLE and demo transports.
    private func applyHello(_ h: HelloFrame) {
        helloReceived = true
        setupToken &+= 1
        radio.attachTransport { [weak self] state in self?.sendDesiredState(state) }
        radio.seedFirmwareInfo(h)
        radio.seedFromDeviceState(h.deviceState)
        onMain {
            self.hello = h
            self.deviceState = h.deviceState
            self.crashReport = nil  // a pending one follows HELLO
            if let name = h.deviceName { self.radioName = name }
            self.bleState = .ready
        }
        log(String(format: "← HELLO fw=%d %@ %.0f–%.0f MHz win=%d",
            h.firmwareVersion,
            h.rfModuleType == 0 ? "VHF" : "UHF",
            h.minFreq, h.maxFreq, h.windowSize))
        if demo == nil {
            enqueueAudioWork { [weak self] in
                guard let self else { return }
                await self.audio.start()
                let playing = await self.audio.isPlaying
                self.onMain { self.audioPlaying = playing }
                self.log(playing ? "Audio engine started" : "Audio engine failed to start")
            }
        }
        // App-required desired-state changes only; the controller diffs
        // against the seeded baseline and emits a single update without
        // overwriting unrelated firmware config. TX_ALLOWED was re-derived
        // from the band plan when seeded above and rides in the same frame.
        radio.beginUpdate()
        radio.markTransportReady()
        radio.openAudio()  // ESP32 won't stream audio until RX_AUDIO_OPEN is set
        radio.endUpdate()
        onTransportReady?()
    }

    private func applyDeviceState(_ ds: DeviceStateFrame) {
        let events = radio.updateDeviceState(ds)
        onMain {
            self.deviceState = ds
            self.onDeviceState?(ds, events)
        }
    }

    private func deliverAx25Frame(_ payload: Data) {
        if let f = AX25Frame(decoding: payload),
           let info = String(data: f.payload, encoding: .ascii)
                    ?? String(data: f.payload, encoding: .isoLatin1) {
            log("← AX.25 \(f.source.display)>\(f.destination.display): \(info.prefix(64))")
        } else {
            log("← AX.25 \(payload.count)B (undecodable)")
        }
        onAx25Frame?(payload)
    }

    // Runs onStall on bleQueue unless HELLO arrives, the link drops, or a
    // newer watchdog is armed first.
    private func armSetupWatchdog(after seconds: Double, onStall: @escaping () -> Void) {
        setupToken &+= 1
        let token = setupToken
        bleQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.setupToken == token, !self.helloReceived else { return }
            onStall()
        }
    }

    // Not user-initiated, so didDisconnect queues an auto-reconnect.
    private func dropLinkForRetry(_ reason: String) {
        log("Link stalled (\(reason)) — dropping it to retry")
        setupToken &+= 1
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    // Assigned from bleQueue closures; the main-actor-isolated
    // CBPeripheralDelegate conformance can only be formed in isolated code.
    private func becomeDelegate(of peripheral: CBPeripheral) {
        peripheral.delegate = self
    }

    // Writing while CoreBluetooth's buffer is full silently drops the packet
    // and corrupts the frame around it.
    private func canWriteNow() -> Bool {
        guard let p = peripheral, rxChar != nil else { return true }  // writeChunk drops it
        // Can read false on a new link until something has been written, with
        // no peripheralIsReady to follow.
        if p.canSendWriteWithoutResponse || !hasWritten { return true }
        if !writePollArmed {
            writePollArmed = true
            bleQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.writePollArmed = false
                self?.gate.resume()
            }
        }
        return false
    }

    private func writeChunk(_ data: Data) {
        guard let p = peripheral, let char = rxChar else { return }
        hasWritten = true
        p.writeValue(data, for: char, type: .withoutResponse)
        restoreWindowWhenQuiet()
    }

    // The window only refills when firmware acknowledges bytes. If a packet
    // was lost on the way the two counts never meet again and nothing more
    // can be sent, not even an unkey; a new link starts both over.
    private func watchForStall() {
        guard gate.isWindowBlocked, !stallWatchArmed else { return }
        stallWatchArmed = true
        let token = stallToken
        bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.stallToken == token else { return }
            self.stallWatchArmed = false
            if self.gate.isWindowBlocked { self.dropLinkForRetry("radio stopped granting send window") }
        }
    }

    // Lost acknowledgements shrink the window for good, and voice frames are
    // the first that stop fitting. Two quiet seconds are enough to know.
    private func restoreWindowWhenQuiet() {
        quietToken &+= 1
        let token = quietToken
        bleQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.quietToken == token, self.helloReceived else { return }
            if self.gate.restoreWindowIfIdle() { self.log("Send window restored after lost acknowledgements") }
        }
    }

    private func cancelStallWatch() {
        stallToken &+= 1
        stallWatchArmed = false
    }

    private func onMain(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }

    private func log(_ msg: String) {
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let entry = "[\(ts)] \(msg)"
        print("[BLE] \(entry)")
        pendingLogEntries.append(entry)
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let batch = self.pendingLogEntries
            self.pendingLogEntries = []
            self.logFlushScheduled = false
            self.logEntries.insert(contentsOf: batch.reversed(), at: 0)
            if self.logEntries.count > 100 {
                self.logEntries.removeSubrange(100...)
            }
        }
    }
}

import Foundation
import SwiftUI
import CoreLocation
import AVFoundation

// MARK: - Data Models

enum VoiceMode: String, CaseIterable {
    case vfo, scan
    var label: String {
        switch self {
        case .vfo:  return "VFO"
        case .scan: return "Scan"
        }
    }
}

/// An alert about something the radio or the app did on its own.
struct RadioNotice: Equatable {
    var title: String
    var message: String
}

struct Memory: Identifiable, Codable {
    var id = UUID()
    var name: String
    var group: String
    var freq: Float
    var offset: Float      // MHz, 0 = simplex
    var plTone: Float      // TX tone Hz, 0 = no tone
    var rxTone: Float = 0  // RX tone squelch Hz, 0 = off
    var squelch: UInt8
    var isRepeater: Bool
    var notes: String = ""
    var scanEnabled: Bool = true
    var bandwidth: UInt8 = 0  // 0=wide 25kHz, 1=narrow 12.5kHz (RadioStore.bandwidth encoding)
    var freeDv2400b: Bool = false  // FreeDV 2400B digital voice instead of FM
    // The default APRS memory: retuned when the APRS frequency setting changes.
    var aprsRegionLinked: Bool = false

    var freqString: String { freq.mhzString }
    var offsetString: String {
        if offset == 0 { return "Simplex" }
        return offset > 0 ? String(format: "+%.3f", offset) : String(format: "%.3f", offset)
    }
    var toneString: String {
        RadioStore.toneString(tx: ctcssIndex(for: plTone), rx: ctcssIndex(for: rxTone))
    }
    var metaString: String {
        let mode = freeDv2400b ? " · 2400B" : ""
        if isRepeater { return "Repeater · \(offsetString) · \(toneString)\(mode)" }
        return "Simplex · \(notes.isEmpty ? "Simplex" : notes)\(mode)"
    }

}

extension Memory {
    // Custom decode so memories saved before rxTone/scanEnabled/bandwidth/freeDv2400b existed still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        group = try c.decode(String.self, forKey: .group)
        freq = try c.decode(Float.self, forKey: .freq)
        offset = try c.decode(Float.self, forKey: .offset)
        plTone = try c.decode(Float.self, forKey: .plTone)
        rxTone = try c.decodeIfPresent(Float.self, forKey: .rxTone) ?? 0
        squelch = try c.decode(UInt8.self, forKey: .squelch)
        isRepeater = try c.decode(Bool.self, forKey: .isRepeater)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        scanEnabled = try c.decodeIfPresent(Bool.self, forKey: .scanEnabled) ?? true
        bandwidth = try c.decodeIfPresent(UInt8.self, forKey: .bandwidth) ?? 0
        freeDv2400b = try c.decodeIfPresent(Bool.self, forKey: .freeDv2400b) ?? false
        aprsRegionLinked = try c.decodeIfPresent(Bool.self, forKey: .aprsRegionLinked) ?? false
    }
}

struct CaptionLine: Identifiable {
    let id = UUID()
    var callsign: String
    var time: String
    var text: String
    var active: Bool = false
    // SpeechManager segment feeding this line; nil for non-speech lines.
    var segmentID: Int? = nil
    var date = Date()
    var freq: Float = 0
    var channel: String? = nil
}

// Standard regional APRS frequencies offered in Settings. `setting` is the
// stored aprsBeaconFrequency string.
struct APRSRegion {
    let setting: String
    let label: String       // Settings picker label
    let shortName: String   // used in the default APRS memory's name

    var freq: Float { Float(setting) ?? 0 }
    var memoryName: String { "APRS (\(shortName))" }

    // 1200-baud AFSK channels (the only mode the radio decodes). Japan's
    // 144.640 is its 9600-baud channel; 144.660 is 1200 (#108).
    static let all: [APRSRegion] = [
        APRSRegion(setting: "144.3900", label: "144.3900 (North America)",     shortName: "US"),
        APRSRegion(setting: "144.5750", label: "144.5750 (New Zealand)",       shortName: "NZ"),
        APRSRegion(setting: "144.6400", label: "144.6400 (China)",             shortName: "CN"),
        APRSRegion(setting: "144.6600", label: "144.6600 (Japan)",             shortName: "JP"),
        APRSRegion(setting: "144.8000", label: "144.8000 (Europe/Africa)",     shortName: "EU"),
        APRSRegion(setting: "144.9300", label: "144.9300 (Argentina/Uruguay)", shortName: "AR"),
        APRSRegion(setting: "145.1750", label: "145.1750 (Australia)",         shortName: "AU"),
        APRSRegion(setting: "145.5700", label: "145.5700 (Brazil)",            shortName: "BR"),
        APRSRegion(setting: "145.8250", label: "145.8250 (ISS/satellite)",     shortName: "ISS"),
    ]

    // Auto-generated memory names from earlier tables, still treated as
    // "not renamed by the user".
    static let legacyMemoryNames: Set<String> = ["APRS (AU alt)"]

    static func `for`(_ setting: String) -> APRSRegion? {
        all.first { $0.setting == setting }
    }

    // Region codes (ISO 3166-1) on 144.800: Europe, Russia, Turkey, South Africa.
    private static let codes144800: Set<String> = [
        "AD", "AL", "AT", "BA", "BE", "BG", "BY", "CH", "CY", "CZ", "DE", "DK",
        "EE", "ES", "FI", "FO", "FR", "GB", "GG", "GI", "GR", "HR", "HU", "IE",
        "IM", "IS", "IT", "JE", "LI", "LT", "LU", "LV", "MC", "MD", "ME", "MK",
        "MT", "NL", "NO", "PL", "PT", "RO", "RS", "RU", "SE", "SI", "SK", "SM",
        "TR", "UA", "VA", "XK", "ZA",
    ]

    /// Setting for a fresh install in the given region (ISO 3166-1 code, e.g.
    /// from `Locale.current.region`). Unknown regions get 144.390.
    static func defaultSetting(forRegion code: String?) -> String {
        switch code?.uppercased() {
        case "JP": return "144.6600"
        case "CN": return "144.6400"
        case "NZ": return "144.5750"
        case "AU": return "145.1750"
        case "AR", "UY": return "144.9300"
        case "BR": return "145.5700"
        case let c? where codes144800.contains(c): return "144.8000"
        default: return "144.3900"
        }
    }

    /// Fix for settings saved under the old, mislabeled table: "Japan" was
    /// 144.640 and "Australia" was 144.660. Only moved when the device region
    /// says that's what the user meant; nil means keep the stored setting.
    static func migratedSetting(_ stored: String, region code: String?) -> String? {
        switch (stored, code?.uppercased()) {
        case ("144.6400", "JP"): return "144.6600"
        case ("144.6600", "AU"): return "145.1750"
        default: return nil
        }
    }

    /// The linked APRS memory retuned to `region`. Its name follows the
    /// region unless the user renamed it.
    static func linkedMemory(_ mem: Memory, for region: APRSRegion) -> Memory {
        var mem = mem
        if all.contains(where: { $0.memoryName == mem.name }) || legacyMemoryNames.contains(mem.name) {
            mem.name = region.memoryName
        }
        mem.freq = region.freq
        return mem
    }
}

// MARK: - Radio Store

@Observable
class RadioStore {
    // ── Appearance
    var themeMode: AppThemeMode = .system {
        didSet { if !isInitializing { UserDefaults.standard.set(themeMode.rawValue, forKey: Self.themeModeKey) } }
    }
    // Resolved by ContentView (which has access to the system color scheme);
    // nested views read this via the `.theme` environment value.
    var theme: AppTheme = .dark

    // ── Radio
    // Desired/applied radio state. UI writes go through this controller's
    // setters (via helpers like sendRadioState); BLE is transport only.
    let radio: RadioModuleController
    let ble: BLEManager
    @ObservationIgnored private var isApplyingDeviceStateToUI = false
    @ObservationIgnored private var settingsHydrator = RadioSettingsHydrator()

    // ── Location
    let locationManager = LocationManager()

    // ── Voice
    var voiceMode: VoiceMode = .vfo
    // One-time confirmation that the user holds an amateur license, asked on
    // the first voice PTT press (see PTTGate). Not asked for the Demo Radio.
    var txLicenseAcknowledged: Bool = false {
        didSet { if !isInitializing { UserDefaults.standard.set(txLicenseAcknowledged, forKey: Self.txLicenseAckKey) } }
    }
    // Desired/applied radio squelch level (0 = monitor). Mirrored from
    // firmware state and sent through RadioModuleController on user changes.
    var squelch: UInt8 = 3 {
        didSet {
            if !isInitializing && !isApplyingDeviceStateToUI {
                UserDefaults.standard.set(Int(squelch), forKey: Self.squelchKey)
                ble.setRxAudioMuted(effectiveRxMuted)
                // The user picked a level mid-scan: keep theirs at stop.
                scanRestoreSquelch = nil
            }
        }
    }
    // Squelch 0 bypasses the firmware soft squelch (always open), which
    // would pin scan to its first channel. Scan runs at least this level and
    // puts the user's 0 back on stop, like Android.
    static let scanFallbackSquelch: UInt8 = 7
    @ObservationIgnored private var scanRestoreSquelch: UInt8?
    // Level sent to the radio.
    var effectiveSquelch: UInt8 {
        isScanning && squelch == 0 ? Self.scanFallbackSquelch : squelch
    }
    // Desired VFO channel config; survives without a memory match. Seeded
    // from firmware-applied state on connect and from memory tunes.
    var vfoOffset: Float = 0       // MHz, 0 = simplex
    var vfoToneIndex: UInt8 = 0    // TX CTCSS index, 0 = off
    var vfoRxToneIndex: UInt8 = 0  // RX CTCSS index (tone squelch), 0 = off
    // Observable copy of the controller's desired state: the channel the app
    // is on, and the only one it transmits on. The radio's applied state runs
    // up to a second behind it on every tune. nil until a radio is ready.
    private(set) var desiredState: HostDesiredState?
    var captionsEnabled: Bool = false
    var isScanning: Bool = false
    var scanIndex: Int = 0
    var scanPaused: Bool = false
    @ObservationIgnored private var scanTimer: Timer?
    @ObservationIgnored private var scanGate = ScanDwellGate()

    // ── Memories
    private static let memoriesKey = "savedMemories"
    private static let aprsMemorySeededKey = "aprsMemorySeeded"
    private static let aprsFrequencyTableV2Key = "aprsFrequencyTableV2"
    private var isInitializing = true
    var memories: [Memory] = [] {
        didSet {
            if !isInitializing { saveMemories() }
        }
    }

    // ── APRS
    let aprs = APRSController()
    var aprsFilter: String = "All"
    var selectedEntry: APRSEntry? = nil
    var aprsSymbol: String = "[" {
        didSet { if !isInitializing { saveAprsSettings() } }
    }
    // Position beaconing broadcasts callsign + location publicly and is
    // relayed to the internet by iGates, so it stays off until the user
    // accepts the disclosure in BeaconSettingsView. Never enabled by default.
    var aprsBeaconConsented: Bool = false {
        didSet {
            if !isInitializing {
                if !aprsBeaconConsented { aprsBeaconEnabled = false }
                saveAprsSettings()
            }
        }
    }
    var aprsBeaconEnabled: Bool = false {
        didSet {
            if !isInitializing {
                saveAprsSettings()
                aprs.updateBeaconTimer()
            }
        }
    }
    var aprsBeaconIntervalMin: Int = 15 {
        didSet {
            if !isInitializing {
                saveAprsSettings()
                aprs.updateBeaconTimer()
            }
        }
    }
    var aprsBeaconFrequency: String = "144.3900" {
        didSet {
            if !isInitializing {
                saveAprsSettings()
                ble.setRxAudioMuted(effectiveRxMuted)
                syncAprsMemory()
            }
        }
    }
    // Off: scheduled beacons wait while squelch is open instead of retuning
    // away from (and transmitting over) the signal being received.
    var aprsBeaconInterruptRx: Bool = true {
        didSet { if !isInitializing { saveAprsSettings() } }
    }
    var aprsPositionApprox: Bool = false {
        didSet { if !isInitializing { saveAprsSettings() } }
    }
    var silenceRxOnAprsFreq: Bool = false {
        didSet {
            if !isInitializing {
                saveAprsSettings()
                ble.setRxAudioMuted(effectiveRxMuted)
            }
        }
    }

    // ── APRS notifications
    let notifications = NotificationManager()
    @ObservationIgnored let liveActivity = LiveActivityManager()
    var aprsNotify = APRSNotifySettings() {
        didSet { if !isInitializing { saveNotifySettings() } }
    }
    // Set when a notification's "Open Map" action fires; ContentView switches to
    // the Map tab and MapView centers on this entry, then clears it.
    var pendingMapFocusID: UUID? = nil

    // ── Captions
    var captionLines: [CaptionLine] = []
    let speechManager = SpeechManager()
    private(set) var captionsStatus: CaptionsStatus = .off
    @ObservationIgnored private var isRequestingSpeechAuth = false
    @ObservationIgnored private var captionRetryTask: Task<Void, Never>?
    // No audio reaches the recognizer in background (sample hook removed).
    @ObservationIgnored private var captionsSuspended = false
    private static let captionRetryDelay: Duration = .seconds(2)
    // Captions keep the segment open this long after squelch closes, so a
    // flickering squelch flag doesn't split sentences (see SquelchHangGate).
    @ObservationIgnored private var squelchGate = SquelchHangGate(hangTime: 1.5)
    @ObservationIgnored private var squelchCloseTask: Task<Void, Never>?
    @ObservationIgnored private var lastSquelchFlagChange: Date?

    // ── Settings
    var callsign: String = "" {
        didSet { if !isInitializing { saveAprsSettings() } }
    }
    var aprsSSID: String = "" {
        didSet { if !isInitializing { saveAprsSettings() } }
    }
    var txPower: String = "High" {
        didSet {
            if !isInitializing && !isApplyingDeviceStateToUI {
                radio.setHighPower(isHighPower)
            }
        }
    }
    // Voice pre-/de-emphasis and stop filters run in firmware, which also
    // saves them, so the radio is the source of truth.
    var voiceEmphasis: Bool = false { didSet { pushFilters() } }
    var filterHighPass: Bool = true { didSet { pushFilters() } }
    var filterLowPass: Bool = false { didSet { pushFilters() } }

    private func pushFilters() {
        guard !isInitializing && !isApplyingDeviceStateToUI else { return }
        radio.setFilters(emphasis: voiceEmphasis, highpass: filterHighPass, lowpass: filterLowPass)
    }
    // What the two buttons on the radio's case do.
    var physicalButtons: [PhysicalButtonAction] = [.ptt, .ptt] {
        didSet {
            guard !isInitializing else { return }
            for (key, action) in zip(Self.physicalButtonKeys, physicalButtons) {
                UserDefaults.standard.set(action.rawValue, forKey: key)
            }
        }
    }
    var hasPhysicalButtons: Bool {
        ble.hello.map { ($0.features & FEATURE_PHYS_PTT) != 0 } ?? false
    }
    @ObservationIgnored private var buttonRouter = PhysicalButtonRouter()
    // Radio buttons only act while the app is on screen: never transmit
    // unattended.
    @ObservationIgnored private var isForeground = true
    // FreeDV 2400B digital voice on the current channel. Set in Settings or
    // by tuning a memory (Memory.freeDv2400b). App-owned and
    // persisted: firmware forgets the flag on reboot, so it's re-pushed on
    // every connect.
    var freeDv2400b: Bool = false {
        didSet {
            guard !isInitializing, freeDv2400b != oldValue else { return }
            UserDefaults.standard.set(freeDv2400b, forKey: Self.freeDv2400bKey)
            radio.setFreeDv2400b(freeDv2400b)
        }
    }
    /// Connected firmware can do FreeDV 2400B. Read from the observable
    /// HELLO (not the controller) so the settings row updates on connect.
    var freeDvSupported: Bool {
        ble.hello.map { ($0.features & FEATURE_FREEDV_2400B) != 0 } ?? false
    }
    /// Firmware is actually running FreeDV 2400B (RSSI field is SNR-derived).
    var freeDvActive: Bool {
        ble.deviceState.map { ($0.flags & HOST_STATE_FREEDV_2400B) != 0 } ?? false
    }
    var liveCaptions: Bool = true {
        didSet {
            guard !isInitializing, liveCaptions != oldValue else { return }
            refreshCaptionsStatus()
            requestCaptionsPermissionIfNeeded()
        }
    }
    // Keep finalized caption lines in transcriptLog (on device only).
    var saveTranscripts: Bool = false {
        didSet { if !isInitializing { UserDefaults.standard.set(saveTranscripts, forKey: Self.saveTranscriptsKey) } }
    }
    private(set) var transcriptLog = TranscriptLog()
    var stickyPTT: Bool = false {
        didSet { if !stickyPTT { releasePTT(.screen) } }  // don't strand a latched PTT
    }
    // Voice TX time-out in seconds; see TxTimeout.
    var txTimeoutSeconds: Int = TxTimeout.defaultSeconds {
        didSet { if !isInitializing { UserDefaults.standard.set(txTimeoutSeconds, forKey: Self.txTimeoutKey) } }
    }
    // Amateur TX band plan. A preset fills txBandLimits; .custom keeps the
    // current edges for the user to edit.
    var txBandPlan: TxBandPlan = .unitedStates {
        didSet {
            guard !isInitializing else { return }
            UserDefaults.standard.set(txBandPlan.rawValue, forKey: Self.txBandPlanKey)
            if let limits = txBandPlan.limits { txBandLimits = limits }
        }
    }
    // Amateur TX band edges in MHz (Android's min/max 2 m / 70 cm TX freq).
    // Each change re-derives TX_ALLOWED in the controller.
    var txBandLimits: TxBandLimits = .defaults {
        didSet {
            guard !isInitializing, txBandLimits != oldValue else { return }
            saveTxBandLimits()
            radio.setTxBandLimits(txBandLimits)
        }
    }
    /// Something holding voice PTT down; it stays keyed until all let go.
    enum HoldSource: Hashable { case screen, button(Int) }
    @ObservationIgnored private var pttSources: Set<HoldSource> = []
    // The app is asking the radio to transmit voice. `isOnAir` says whether
    // it does.
    private(set) var voicePTTKeyed = false
    private var txTimeoutTask: Task<Void, Never>?
    // Seconds left before the TOT cuts TX; nil outside the warning window.
    private(set) var txTimeoutRemaining: Int?
    // Held Monitor: squelch forced open.
    var isMonitoring: Bool { !monitorSources.isEmpty }
    private var monitorSources: Set<HoldSource> = []
    // Alert for something that happened without the user asking.
    var notice: RadioNotice?
    // Re-read on foreground: the user can only change it in Settings.
    var micPermission = MicPermission(AVAudioApplication.shared.recordPermission)
    var bandwidth: UInt8 = 0 {  // 0=wide 25kHz, 1=narrow 12.5kHz
        didSet {
            if !isInitializing && !isApplyingDeviceStateToUI {
                radio.setBandwidth(bandwidth == 0 ? DRA818_25K : DRA818_12K5)
            }
        }
    }
    var captionLanguage: String = "English (US)"

    // ── Init
    init() {
        let radio = RadioModuleController()
        self.radio = radio
        self.ble = BLEManager(radio: radio)
        if let data = UserDefaults.standard.data(forKey: Self.memoriesKey),
           let decoded = try? JSONDecoder().decode([Memory].self, from: data) {
            memories = decoded
        } else {
            memories = [
                Memory(name: "Simplex", group: "Calling", freq: 146.52,
                       offset: 0, plTone: 0, squelch: 2,
                       isRepeater: false, notes: "National calling frequency")
            ]
        }
        let deviceRegion = Locale.current.region?.identifier
        if !loadAprsSettings() {
            // Nothing saved: start on the device region's APRS frequency, and
            // persist it so a later region change doesn't move it silently.
            aprsBeaconFrequency = APRSRegion.defaultSetting(forRegion: deviceRegion)
            saveAprsSettings()
        }
        seedAprsMemoryIfNeeded()
        loadNotifySettings()
        if let raw = UserDefaults.standard.string(forKey: Self.themeModeKey),
           let mode = AppThemeMode(rawValue: raw) {
            themeMode = mode
        }
        if let s = UserDefaults.standard.object(forKey: Self.squelchKey) as? Int {
            squelch = UInt8(clamping: s)
        }
        txLicenseAcknowledged = UserDefaults.standard.bool(forKey: Self.txLicenseAckKey)
        if let s = UserDefaults.standard.object(forKey: Self.txTimeoutKey) as? Int {
            txTimeoutSeconds = TxTimeout.supported(s)
        }
        physicalButtons = Self.physicalButtonKeys.map {
            UserDefaults.standard.string(forKey: $0).flatMap(PhysicalButtonAction.init) ?? .ptt
        }
        saveTranscripts = UserDefaults.standard.bool(forKey: Self.saveTranscriptsKey)
        freeDv2400b = UserDefaults.standard.bool(forKey: Self.freeDv2400bKey)
        loadTxBandPlan(region: deviceRegion)
        transcriptLog = TranscriptLog.load()
        isInitializing = false
        migrateAprsFrequencyIfNeeded(region: deviceRegion)
        configureSpeechManager()
        // Location is only used by features the user opted into.
        if aprsBeaconEnabled || aprsNotify.distanceFilterMi != nil {
            locationManager.requestLocation()
        }

        aprs.store = self
        aprs.notifier = notifications
        notifications.configure()
        notifications.onReply = { [weak self] to, text in
            DispatchQueue.main.async { _ = self?.aprs.sendMessage(to: to, text: text) }
        }
        notifications.onMute = { [weak self] base, fromDemo in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.aprsNotify.mutedCallsigns.insert(base).inserted, fromDemo {
                    self.demoMutedCallsigns.insert(base)
                }
            }
        }
        notifications.onOpen = { [weak self] entryID, _, _ in
            DispatchQueue.main.async { self?.pendingMapFocusID = entryID }
        }
        ble.demoLocationProvider = { [weak self] in
            self?.locationManager.location?.coordinate
        }
        ble.onDemoSessionChanged = { [weak self] active in
            if active { self?.beginDemoSession() } else { self?.endDemoSession() }
        }
        ble.onAx25Frame = { [weak self] data in
            DispatchQueue.main.async { self?.aprs.handleAx25Frame(data) }
        }
        // Controller seeds desired state from firmware on HELLO; copy the
        // applied firmware config into the UI settings so the next user
        // action doesn't overwrite firmware state with stale UI defaults.
        ble.onTransportReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.buttonRouter.reset()
                if self.radio.desiredState.flags & HOST_STATE_RADIO_CONFIG_VALID != 0 {
                    self.hydrateUISettingsFromRadio(adoptAll: true)
                    self.radio.setFreeDv2400b(self.freeDv2400b)
                } else {
                    self.tuneDefaultChannel()
                }
                self.syncFromController()
                self.syncLiveActivity()
                self.ble.setRxAudioMuted(self.effectiveRxMuted)
                // Fire any message retries that came due while disconnected.
                self.aprs.processDueRetries()
            }
        }
        ble.onDeviceState = { [weak self] ds, events in
            guard let self else { return }
            self.handle(events)
            self.hydrateUISettingsFromRadio()
            self.syncFromController()
            self.handleButtons(ds)
            self.ble.setRxAudioMuted(self.effectiveRxMuted)
        }
        ble.onLinkLost = { [weak self] in
            guard let self else { return }
            self.monitorSources = []
            self.buttonRouter.reset()
            self.releaseVoicePTT(notice: "Transmit stopped because the radio disconnected.")
            self.desiredState = nil
        }
        aprs.updateBeaconTimer()
    }

    // MARK: - Demo session

    // Stations muted from demo notifications; unmuted when the demo ends.
    // Persisted so a launch after being killed mid-demo can undo them too.
    private static let demoMutesKey = "aprsDemoMutedCallsigns"
    @ObservationIgnored private var demoMutedCallsigns: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(demoMutedCallsigns), forKey: Self.demoMutesKey) }
    }

    // Demo traffic must leave nothing behind in real use (#62): history and
    // the message counter (APRSController), notification cooldowns and
    // banners (NotificationManager), mutes, and the Live Activity count.
    private func beginDemoSession() {
        demoMutedCallsigns = []
        aprs.beginDemoSession()
        notifications.beginDemoSession()
    }

    private func endDemoSession() {
        aprs.endDemoSession()
        notifications.endDemoSession()
        if !demoMutedCallsigns.isEmpty {
            aprsNotify.mutedCallsigns.subtract(demoMutedCallsigns)
            demoMutedCallsigns = []
        }
        liveActivity.end()
    }

    private static let themeModeKey = "themeMode"
    private static let aprsSettingsKey = "aprsSettings"
    private static let notifySettingsKey = "aprsNotifySettings"
    private static let squelchKey = "squelchLevel"
    private static let txLicenseAckKey = "txLicenseAcknowledged"
    private static let txTimeoutKey = "txTimeoutSeconds"
    private static let saveTranscriptsKey = "saveTranscripts"
    private static let freeDv2400bKey = "freeDv2400bEnabled"
    private static let physicalButtonKeys = ["physicalButton1", "physicalButton2"]
    private static let txBandPlanKey = "txBandPlan"
    // Android's AppSetting names.
    private static let txMin2mKey = "min2mTxFreq"
    private static let txMax2mKey = "max2mTxFreq"
    private static let txMin70cmKey = "min70cmTxFreq"
    private static let txMax70cmKey = "max70cmTxFreq"

    private func loadTxBandPlan(region: String?) {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: Self.txBandPlanKey), let plan = TxBandPlan(rawValue: raw) {
            txBandPlan = plan
        } else {
            // Nothing saved: start on the device region's plan, and persist
            // it so a later region change doesn't move it silently.
            txBandPlan = TxBandPlan.defaultPlan(forRegion: region)
            defaults.set(txBandPlan.rawValue, forKey: Self.txBandPlanKey)
        }
        if let limits = txBandPlan.limits {
            txBandLimits = limits
        } else {
            func load(_ key: String) -> Float? {
                (defaults.object(forKey: key) as? NSNumber).map { $0.floatValue }
            }
            // Unordered pairs (hand-edited or stale) fall back per band.
            if let lo = load(Self.txMin2mKey), let hi = load(Self.txMax2mKey), lo < hi {
                txBandLimits.vhfMin = lo
                txBandLimits.vhfMax = hi
            }
            if let lo = load(Self.txMin70cmKey), let hi = load(Self.txMax70cmKey), lo < hi {
                txBandLimits.uhfMin = lo
                txBandLimits.uhfMax = hi
            }
        }
        saveTxBandLimits()
        radio.setTxBandLimits(txBandLimits)
    }

    private func saveTxBandLimits() {
        let defaults = UserDefaults.standard
        defaults.set(txBandLimits.vhfMin, forKey: Self.txMin2mKey)
        defaults.set(txBandLimits.vhfMax, forKey: Self.txMax2mKey)
        defaults.set(txBandLimits.uhfMin, forKey: Self.txMin70cmKey)
        defaults.set(txBandLimits.uhfMax, forKey: Self.txMax70cmKey)
    }

    /// Module range custom edges are checked against: HELLO's once
    /// connected, else the nominal SA818 range.
    func customTxRange(rfModuleType: UInt8) -> ClosedRange<Float> {
        ble.hello.flatMap { $0.rfModuleType == rfModuleType ? $0.tuneRange : nil }
            ?? BandPlan.nominalModuleRange(rfModuleType: rfModuleType)
    }

    /// Sets one custom band's edges; false (nothing saved) if they're
    /// unordered or outside the module's tuning range.
    @discardableResult
    func setCustomTxBand(rfModuleType: UInt8, min: Float, max: Float) -> Bool {
        guard txBandPlan == .custom,
              BandPlan.isValidCustomBand(min: min, max: max,
                                         moduleRange: customTxRange(rfModuleType: rfModuleType))
        else { return false }
        if rfModuleType == 0 {
            txBandLimits.vhfMin = min
            txBandLimits.vhfMax = max
        } else {
            txBandLimits.uhfMin = min
            txBandLimits.uhfMax = max
        }
        return true
    }

    private struct APRSSettings: Codable {
        var callsign: String
        var ssid: String
        var symbol: String
        var beaconEnabled: Bool
        var beaconIntervalMin: Int
        var beaconFrequency: String
        var positionApprox: Bool
        var silenceRxOnAprsFreq: Bool = false
        var beaconConsented: Bool?
        var beaconInterruptRx: Bool?
    }

    // False when nothing has been saved yet.
    private func loadAprsSettings() -> Bool {
        guard let data = UserDefaults.standard.data(forKey: Self.aprsSettingsKey),
              let s = try? JSONDecoder().decode(APRSSettings.self, from: data) else { return false }
        callsign = s.callsign
        aprsSSID = s.ssid
        aprsSymbol = s.symbol
        aprsBeaconConsented = s.beaconConsented ?? false
        // Settings saved before the consent gate existed may have beaconing on.
        aprsBeaconEnabled = s.beaconEnabled && aprsBeaconConsented
        aprsBeaconIntervalMin = s.beaconIntervalMin
        aprsBeaconFrequency = s.beaconFrequency
        aprsBeaconInterruptRx = s.beaconInterruptRx ?? true
        aprsPositionApprox = s.positionApprox
        silenceRxOnAprsFreq = s.silenceRxOnAprsFreq
        return true
    }

    private func saveAprsSettings() {
        let s = APRSSettings(
            callsign: callsign, ssid: aprsSSID, symbol: aprsSymbol,
            beaconEnabled: aprsBeaconEnabled, beaconIntervalMin: aprsBeaconIntervalMin,
            beaconFrequency: aprsBeaconFrequency, positionApprox: aprsPositionApprox,
            silenceRxOnAprsFreq: silenceRxOnAprsFreq, beaconConsented: aprsBeaconConsented,
            beaconInterruptRx: aprsBeaconInterruptRx)
        guard let data = try? JSONEncoder().encode(s) else { return }
        UserDefaults.standard.set(data, forKey: Self.aprsSettingsKey)
    }

    private func loadNotifySettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.notifySettingsKey),
              var s = try? JSONDecoder().decode(APRSNotifySettings.self, from: data) else { return }
        // Undo mutes from a demo session that never ended (app killed), and
        // from builds before demo isolation.
        s.mutedCallsigns.subtract(DemoRadio.stationCallsigns)
        let demoMutes = UserDefaults.standard.stringArray(forKey: Self.demoMutesKey) ?? []
        s.mutedCallsigns.subtract(demoMutes)
        UserDefaults.standard.removeObject(forKey: Self.demoMutesKey)
        aprsNotify = s
    }

    private func saveNotifySettings() {
        guard let data = try? JSONEncoder().encode(aprsNotify) else { return }
        UserDefaults.standard.set(data, forKey: Self.notifySettingsKey)
    }

    // Radio settings follow changes in the controller's desired state, never
    // the applied state on each frame (see RadioSettingsHydrator). adoptAll
    // on a new connection: the UI takes the radio's settings wholesale.
    private func hydrateUISettingsFromRadio(adoptAll: Bool = false) {
        guard radio.deviceState != nil else { return }
        let desired = radio.desiredState
        let update = settingsHydrator.update(from: desired, force: adoptAll)
        isApplyingDeviceStateToUI = true
        defer { isApplyingDeviceStateToUI = false }
        if let v = update.squelch { squelch = v }
        if let v = update.bandwidth { bandwidth = v == DRA818_25K ? 0 : 1 }
        if let v = update.highPower { txPower = (!radio.hasHighLowPowerSwitch || v) ? "High" : "Low" }
        if let v = update.emphasis { voiceEmphasis = v }
        if let v = update.filterHighPass { filterHighPass = v }
        if let v = update.filterLowPass { filterLowPass = v }
        if let vfo = Self.vfoConfig(from: desired) {
            vfoOffset = vfo.offset
            vfoToneIndex = vfo.toneIndex
            vfoRxToneIndex = vfo.rxToneIndex
        }
    }

    // VFO offset and tones of a desired state. Desired, not applied: applied
    // still describes the previous channel right after a tune, and taking it
    // would move the next transmission to the wrong offset.
    nonisolated static func vfoConfig(
        from desired: HostDesiredState
    ) -> (offset: Float, toneIndex: UInt8, rxToneIndex: UInt8)? {
        guard desired.flags & HOST_STATE_RADIO_CONFIG_VALID != 0 else { return nil }
        return (desired.freqTx - desired.freqRx, desired.ctcssTx, desired.ctcssRx)
    }

    // Call after anything that may have changed the controller's state.
    private func syncFromController() {
        let desired = radio.deviceState == nil ? nil : radio.desiredState
        if desired != desiredState { desiredState = desired }
        // The controller drops PTT by itself when the TX channel becomes
        // illegal or the radio lets go of it.
        if voicePTTKeyed, !radio.isPttRequested { endVoicePTT() }
    }

    // A radio with nothing saved (fresh flash) isn't tuned anywhere and its
    // zeroed settings aren't anyone's choice: give it a channel and the app's.
    private func tuneDefaultChannel() {
        guard radio.isModuleFound else { return }
        vfoOffset = 0
        vfoToneIndex = 0
        vfoRxToneIndex = 0
        sendRadioState(freq: defaultFreq)
        _ = settingsHydrator.update(from: radio.desiredState)
    }

    // National simplex calling frequency for the module's band.
    private var defaultFreq: Float {
        ble.hello?.rfModuleType == 1 ? 446.0 : 146.52
    }

    private func handle(_ events: [RadioModuleController.Event]) {
        for event in events {
            switch event {
            case .pttReleased:
                // Already let go, or pressed again since: nothing to explain.
                guard voicePTTKeyed, !radio.isPttRequested else { continue }
                endVoicePTT()
                notice = RadioNotice(title: "Transmit stopped",
                                     message: "The radio stopped transmitting because it wasn't getting audio. Move closer to it and try again.")
            case .tuneFailed(let freq):
                if radio.hasFreeDv2400b {
                    freeDv2400b = radio.desiredState.flags & HOST_STATE_FREEDV_2400B != 0
                }
                // Scan just moves on.
                guard !isScanning else { continue }
                notice = RadioNotice(title: "Can't tune",
                                     message: "The radio didn't accept \(freq.mhzString) MHz, so it's back on the previous channel.")
            case .moduleNotResponding:
                notice = RadioNotice(title: "Radio not responding", message: Self.moduleMissingMessage)
            }
        }
    }

    private func configureSpeechManager() {
        speechManager.configure(language: captionLanguage)

        speechManager.onPartialResult = { [weak self] segmentID, text in
            guard let self else { return }
            if let idx = self.captionLines.lastIndex(where: { $0.segmentID == segmentID }) {
                self.captionLines[idx].text = text
                // A late result for a line that already finalized.
                if !self.captionLines[idx].active { self.logTranscript(self.captionLines[idx]) }
            }
        }

        speechManager.onSegmentFinalized = { [weak self] segmentID in
            self?.finalizeCaptionLine(segmentID: segmentID)
        }

        speechManager.onSegmentSplit = { [weak self] oldID, newID in
            guard let self else { return }
            self.finalizeCaptionLine(segmentID: oldID)
            self.appendNewCaptionLine(segmentID: newID)
        }

        // The analyzer session died while a continuous signal may still
        // hold squelch open; no squelch transition will come, so retry on
        // our own.
        speechManager.onSessionFailed = { [weak self] in
            self?.scheduleCaptionRetry()
        }

        // Language support is only known after an async check.
        speechManager.onAvailabilityChanged = { [weak self] in
            self?.refreshCaptionsStatus()
        }

        refreshCaptionsStatus()
    }

    private func finalizeCaptionLine(segmentID: Int) {
        for i in captionLines.indices where captionLines[i].segmentID == segmentID {
            captionLines[i].active = false
            logTranscript(captionLines[i])
        }
        captionLines.removeAll { $0.text.isEmpty && !$0.active }
        if captionLines.count > 100 {
            captionLines.removeFirst(captionLines.count - 100)
        }
    }

    private func logTranscript(_ line: CaptionLine) {
        guard saveTranscripts else { return }
        transcriptLog.upsert(TranscriptEntry(id: line.id, date: line.date, freq: line.freq,
                                        channel: line.channel, text: line.text))
        transcriptLog.save()
    }

    func deleteTranscripts(ids: Set<UUID>) {
        transcriptLog.remove(ids: ids)
        transcriptLog.save()
    }

    func clearTranscripts() {
        transcriptLog.removeAll()
        transcriptLog.save()
    }

    // Re-derives captionsStatus from the OS, toggle, permission, and
    // on-device support; starts or stops recognition to match. Call when any input
    // may have changed (toggle, permission prompt, returning from Settings).
    func refreshCaptionsStatus() {
        let status = CaptionsStatus.resolve(
            osSupported: SpeechManager.isOSSupported,
            enabled: liveCaptions,
            authorization: speechManager.authorizationStatus,
            supportsOnDevice: speechManager.supportsOnDeviceRecognition)
        if status != captionsStatus { captionsStatus = status }
        if captionsStatus == .listening, !captionsSuspended {
            // Load the model before the first transmission arrives.
            speechManager.startSession()
            startCaptionsIfReceiving()
        } else {
            stopCaptions()
            speechManager.stopSession()
        }
    }

    // Asks for speech recognition at point of intent (Captions sheet opened
    // or toggle turned on), never at launch.
    func requestCaptionsPermissionIfNeeded() {
        guard captionsStatus == .needsPermission, !isRequestingSpeechAuth else { return }
        isRequestingSpeechAuth = true
        speechManager.requestAuthorization { [weak self] _ in
            guard let self else { return }
            self.isRequestingSpeechAuth = false
            self.refreshCaptionsStatus()
        }
    }

    private func startCaptionsIfReceiving() {
        guard captionsStatus == .listening, !captionsSuspended, isReceivingSignal,
              !speechManager.isSegmentActive else { return }
        captionRetryTask?.cancel()
        if let segmentID = speechManager.startSegment() {
            // Segments can start outside a squelch transition (foreground,
            // permission granted); make sure the gate knows we're open.
            _ = squelchGate.update(squelched: false, now: Date())
            appendNewCaptionLine(segmentID: segmentID)
        } else {
            scheduleCaptionRetry()
        }
    }

    private func scheduleCaptionRetry() {
        captionRetryTask?.cancel()
        guard captionsStatus == .listening, !captionsSuspended, isReceivingSignal else { return }
        captionRetryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.captionRetryDelay)
            guard !Task.isCancelled else { return }
            self?.startCaptionsIfReceiving()
        }
    }

    private func stopCaptions() {
        captionRetryTask?.cancel()
        captionRetryTask = nil
        squelchCloseTask?.cancel()
        squelchCloseTask = nil
        squelchGate.reset()
        speechManager.endSegment()
    }

    private func appendNewCaptionLine(segmentID: Int) {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        captionLines.append(CaptionLine(
            callsign: "RX",
            time: formatter.string(from: Date()),
            text: "",
            active: true,
            segmentID: segmentID,
            freq: currentFreq,
            channel: memory(for: currentFreq)?.name
        ))
    }

    // ── Derived helpers
    var isHighPower: Bool { txPower == "High" }

    var currentFreq: Float {
        guard let desiredState, desiredState.flags & HOST_STATE_RADIO_CONFIG_VALID != 0
        else { return defaultFreq }
        return desiredState.freqRx
    }

    var currentFreqString: String { currentFreq.mhzString }

    // Firmware reports RSSI in RX and TX audio level in TX through the same
    // field (full-scale TX audio ≈ 90), so the meter follows both.
    // RSSI in RX, TX audio level in TX; see SMeterScale.
    var signalLevel: Int {
        SMeterScale.bars(rssi: ble.deviceState?.rssi ?? 0)
    }

    var rawRSSI: UInt8 {
        ble.deviceState?.rssi ?? 0
    }

    // TX offset of the current channel; preserves split TX/RX config that has
    // no matching memory.
    var currentTxOffset: Float {
        desiredState.map { $0.freqTx - $0.freqRx } ?? 0
    }

    private var currentTxFreq: Float { currentFreq + currentTxOffset }

    // PTT would do nothing: the radio module is dead, or the TX channel is
    // outside the amateur band so the controller withholds TX_ALLOWED. Built
    // from observed state so the PTT button tracks it; false before HELLO.
    var isTxBlocked: Bool { isModuleMissing || txBlockReason != nil }

    // The firmware can't reach its SA818 module.
    var isModuleMissing: Bool {
        guard let hello = ble.hello else { return false }
        return !hello.radioModuleFound && ble.deviceState?.radioModuleStatus != RADIO_STATUS_FOUND
    }

    static let moduleMissingMessage =
        "The radio module isn't responding. Turn the radio off and on again."

    var txBlockReason: TxBlockReason? {
        txBlockReason(bandwidth: bandwidth == 0 ? DRA818_25K : DRA818_12K5)
    }

    private func txBlockReason(bandwidth bw: UInt8) -> TxBlockReason? {
        guard let hello = ble.hello else { return nil }
        return BandPlan.txBlockReason(
            onFrequency: currentTxFreq,
            bandwidth: bw,
            rfModuleType: hello.rfModuleType,
            limits: txBandLimits,
            moduleRange: hello.tuneRange)
    }

    // Why it's RX ONLY, in a line for under the PTT button and APRS forms.
    var rxOnlyMessage: String? {
        if isModuleMissing {
            guard ble.hello?.isHardwareConfigMissing == true else { return Self.moduleMissingMessage }
            return "The radio module isn't responding, and the radio has no hardware configuration saved. Flash it again at kv4p.com."
        }
        guard let reason = txBlockReason else { return nil }
        return reason.message(
            txFreq: currentTxFreq, rxFreq: currentFreq,
            planLabel: txBandPlan.label, moduleRange: ble.hello?.tuneRange,
            narrowFits: bandwidth == 0 && txBlockReason(bandwidth: DRA818_12K5) == nil)
    }

    // What a voice PTT press does right now. Demo Radio skips the mic and
    // license checks: it never captures audio (BLEManager only starts the mic
    // for a real link) and never transmits RF.
    var voicePTTGate: PTTGate.Decision {
        PTTGate.decide(outOfBand: isTxBlocked, licenseAcked: txLicenseAcknowledged,
                       mic: micPermission, micRequired: !ble.isDemo)
    }

    var currentOffsetString: String {
        let offset = currentTxOffset
        if abs(offset) < 0.0005 { return "Simplex" }
        return offset > 0 ? String(format: "+%.3f", offset) : String(format: "%.3f", offset)
    }

    var currentToneString: String {
        guard let desiredState else { return "Off" }
        return Self.toneString(tx: desiredState.ctcssTx, rx: desiredState.ctcssRx)
    }

    // "PL" = TX only, "TSQL" = same tone both ways, else "TX/RX" Hz pair.
    nonisolated static func toneString(tx: UInt8, rx: UInt8) -> String {
        let txHz = ctcssToneHz(for: tx), rxHz = ctcssToneHz(for: rx)
        switch (txHz, rxHz) {
        case (nil, nil):                return "Off"
        case let (t?, nil):             return String(format: "PL %.1f", t)
        case let (t?, r?) where t == r: return String(format: "TSQL %.1f", t)
        default:
            let hz = { (v: Float?) in v.map { String(format: "%.1f", $0) } ?? "Off" }
            return "\(hz(txHz))/\(hz(rxHz))"
        }
    }

    var rxMode: RadioRxState {
        guard let ds = ble.deviceState else { return .idle }
        switch ds.mode {
        case 0: return .tx
        case 1: return isSquelched ? .idle : isSquelchForcedOpen ? .monitor : .rx
        default: return .idle
        }
    }

    // Last memory tuned from the list or by scan. Breaks ties between
    // memories on the same frequency (imports often duplicate one).
    var lastAppliedMemoryId: UUID? = nil

    func memory(for freq: Float) -> Memory? {
        Self.memory(in: memories, for: freq, preferring: lastAppliedMemoryId)
    }

    nonisolated static func memory(in memories: [Memory], for freq: Float, preferring id: UUID?) -> Memory? {
        let matches = { (m: Memory) in abs(m.freq - freq) < 0.001 }
        if let id, let mem = memories.first(where: { $0.id == id }), matches(mem) { return mem }
        return memories.first(where: matches)
    }

    var activeMemoryId: UUID? {
        memory(for: currentFreq)?.id
    }

    var isSquelched: Bool {
        guard let ds = ble.deviceState else { return true }
        return (ds.flags & DEVICE_STATE_SQUELCHED) != 0
    }

    // The radio itself opened squelch. Monitor opens it on plain noise.
    var isReceivingSignal: Bool { !isSquelched && !isSquelchForcedOpen }

    // Also covers the last frame reported before the radio saw Monitor end.
    private var isSquelchForcedOpen: Bool {
        isMonitoring || (ble.deviceState?.flags ?? 0) & HOST_STATE_SQ_OPEN_OVERRIDE != 0
    }

    // The radio is transmitting because of the current PTT press.
    var isOnAir: Bool {
        // Reads the observable frame so views follow it.
        voicePTTKeyed && ble.deviceState?.mode == 0 && radio.isVoiceTxActive
    }

    var isTunedToAprsFreq: Bool {
        guard aprsBeaconFrequency != "Current",
              let aprsFreq = Float(aprsBeaconFrequency) else { return false }
        return abs(currentFreq - aprsFreq) < 0.0005
    }

    // Standard regional APRS frequencies (the Settings picker's options).
    static let knownAprsFrequencies: [Float] = APRSRegion.all.map(\.freq)

    // APRS counts as active when tuned to the configured APRS frequency or any
    // standard one — covers the "Current" beacon setting too.
    var isAprsActive: Bool {
        isTunedToAprsFreq || Self.knownAprsFrequencies.contains { abs(currentFreq - $0) < 0.0005 }
    }

    // The Live Activity only shows APRS traffic, so it exists only while the
    // radio is connected, the user has it enabled, and we're on an APRS freq.
    // start()/end() are idempotent, so this is safe to call on any change.
    // Mid-reconnect (scanning/connecting, no device state yet) leaves it as-is.
    func syncLiveActivity() {
        let state = ble.bleState
        if state == .idle || !aprsNotify.liveActivityEnabled {
            liveActivity.end()
        } else if state == .ready, desiredState != nil {
            if isAprsActive {
                liveActivity.start(enabled: true)
            } else {
                liveActivity.end()
            }
        }
    }

    var isOnAprsFreq: Bool {
        silenceRxOnAprsFreq && isTunedToAprsFreq
    }

    var effectiveRxMuted: Bool {
        // Holding Monitor asks to hear the channel, packets included.
        !isMonitoring && (isSquelched || isOnAprsFreq)
    }

    func checkSquelchTransition() {
        let now = Date()
        let squelched = !isReceivingSignal
        let action = squelchGate.update(squelched: squelched, now: now)
        // Diagnostic: a short open/closed interval here means the firmware
        // squelch flag is flapping.
        let sinceLast = lastSquelchFlagChange.map { String(format: "%.0f ms", now.timeIntervalSince($0) * 1000) } ?? "n/a"
        lastSquelchFlagChange = now
        print("[Captions] squelch flag \(squelched ? "closed" : "open") after \(sinceLast) -> \(action) (flaps absorbed: \(squelchGate.absorbedFlaps))")

        switch action {
        case .scheduleClose(let after):
            squelchCloseTask?.cancel()
            squelchCloseTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(after))
                guard !Task.isCancelled, let self,
                      self.squelchGate.closeTimerFired(now: Date()) else { return }
                self.stopCaptions()
            }
        case .cancelClose:
            squelchCloseTask?.cancel()
            squelchCloseTask = nil
            // The recognizer may have ended the segment during the hang.
            startCaptionsIfReceiving()
        case .open, .none:
            // Level-based so it stays correct after segments started
            // outside a transition; no-ops when already in the right state.
            if !squelched {
                startCaptionsIfReceiving()
            } else if !squelchGate.isHanging {
                stopCaptions()
            }
        }
    }

    func setupAudioSampleHook() {
        ble.setAudioSampleHook { [weak self] samples, count in
            guard let self, self.liveCaptions else { return }
            self.speechManager.feedSamples(samples, count: count)
        }
    }

    // Backgrounding keeps audio + BLE running; only UI-side work pauses
    // (speech recognition burns CPU and is unreliable in background).
    func enterBackground() {
        // Background audio keeps the mic live, so a latched sticky PTT would
        // stay keyed with nobody watching. Never transmit unattended.
        isForeground = false
        buttonRouter.cancel()
        endMonitor()
        releaseVoicePTT(notice: "Transmit stopped because the app left the foreground.")
        aprs.enterBackground()
        ble.setAudioSampleHook(nil)
        captionsSuspended = true
        stopCaptions()
        speechManager.stopSession()
        // Ensure the Live Activity matches current state — covers the case
        // where the link was already up before the activity could start. It
        // then renders on the Lock Screen.
        syncLiveActivity()
    }

    func enterForeground() {
        isForeground = true
        aprs.enterForeground()
        setupAudioSampleHook()
        ble.recoverAudioIfNeeded()
        captionsSuspended = false
        // Settings may have changed location access while we were away.
        locationManager.refresh()
        // Speech permission may have changed in Settings while away; also
        // resumes captions if a signal is still being received.
        refreshCaptionsStatus()
        refreshMicPermission()
        // Settings may have changed location access while we were away.
        locationManager.refresh()
    }

    func refreshMicPermission() {
        micPermission = MicPermission(AVAudioApplication.shared.recordPermission)
    }

    // Prompts for the mic. Never keys: the press that triggered it is spent
    // on the system alert, so the next press transmits.
    func requestMicPermission() {
        Task {
            _ = await AVAudioApplication.requestRecordPermission()
            refreshMicPermission()
        }
    }

    // Out-of-range channels are skipped rather than stalling the scan.
    var scanList: [Memory] { memories.filter { $0.scanEnabled && isTunable($0) } }

    /// Whether this radio's module can tune the memory's RX and TX frequency.
    func isTunable(_ mem: Memory) -> Bool {
        radio.isTunable(mem.freq) && radio.isTunable(mem.freq + mem.offset)
    }

    /// Why a tune can't go out, or nil. The SA818 rejects frequencies outside
    /// its range, and FW 19 (tag v2.1.0.1) retries that forever.
    nonisolated static func tuneRejection(rx: Float, tx: Float, min lo: Float, max hi: Float) -> String? {
        let range = String(format: "%.0f–%.0f MHz", lo, hi)
        if rx < lo || rx > hi {
            return "\(rx.mhzString) MHz is outside this radio's " + range + " range."
        }
        if tx < lo || tx > hi {
            return "Transmit frequency \(tx.mhzString) MHz is outside this radio's " + range + " range."
        }
        return nil
    }

    func startScan() {
        guard !scanList.isEmpty else { return }
        endMonitor()
        isScanning = true
        scanPaused = false
        scanIndex = 0
        scanRestoreSquelch = squelch == 0 ? 0 : nil
        tuneToScanIndex()
        scheduleScanTick()
    }

    func stopScan() {
        let wasScanning = isScanning
        isScanning = false
        scanPaused = false
        scanTimer?.invalidate()
        scanTimer = nil
        scanGate.reset()
        guard wasScanning else { return }
        // Put back the level scan raised, or the one the user moved the
        // slider to while scan was holding the radio at the fallback.
        if let restore = scanRestoreSquelch {
            squelch = restore
        }
        if radio.desiredSquelch != squelch {
            radio.setSquelch(squelch)
        }
    }

    // Polls the dwell gate; it works off deadlines, so ticks only need to be
    // short next to its 0.5 s dwell.
    private func scheduleScanTick() {
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.scanTick() }
        }
    }

    private func scanTick() {
        let list = scanList
        guard isScanning, !list.isEmpty else { return }
        let ds = ble.deviceState
        let active = isReceivingSignal || ds?.mode == 0 || voicePTTKeyed
        let decision = scanGate.update(appliedRxFreq: ds?.freqRx, active: active, now: Date())
        let paused = decision == .hold
        if scanPaused != paused { scanPaused = paused }
        guard decision == .advance else { return }
        scanIndex = (scanIndex + 1) % list.count
        tuneToScanIndex()
    }

    private func tuneToScanIndex() {
        let list = scanList
        guard scanIndex < list.count else { return }
        let mem = list[scanIndex]
        scanGate.tuned(to: mem.freq, now: Date())
        applyMemory(mem)
    }

    func updateMemory(_ memory: Memory) {
        guard let idx = memories.firstIndex(where: { $0.id == memory.id }) else { return }
        memories[idx] = memory
    }

    func deleteMemory(id: UUID) {
        memories.removeAll { $0.id == id }
    }

    // User-intent helper: pushes the current UI settings + VFO channel
    // config (and optional new frequency) into the controller's desired
    // state as one batch, and unkeys. The controller decides if a DesiredState
    // frame actually goes out. Offset and tone come from the VFO fields —
    // tuning a memory seeds them first via applyMemory. TX_ALLOWED follows the
    // resulting TX freq/bandwidth inside the controller.
    func sendRadioState(freq: Float? = nil) {
        let rxFreq = freq ?? currentFreq
        // Offset is stored as a difference; adding it back may be off by a
        // rounding step, so an unchanged channel keeps its exact TX frequency.
        let txFreq = rxFreq == desiredState?.freqRx && abs(vfoOffset - currentTxOffset) < 0.00005
            ? desiredState?.freqTx ?? rxFreq : rxFreq + vfoOffset
        endVoicePTT()
        if let reason = Self.tuneRejection(rx: rxFreq, tx: txFreq,
                                           min: radio.minRadioFreq, max: radio.maxRadioFreq) {
            // Don't tune (the controller would drop it anyway).
            notice = RadioNotice(title: "Can't tune", message: reason)
            return
        }
        radio.beginUpdate()
        radio.setTxFrequency(txFreq)
        radio.setRxFrequency(rxFreq)
        radio.setSquelch(effectiveSquelch)
        radio.setBandwidth(bandwidth == 0 ? DRA818_25K : DRA818_12K5)
        radio.setTxTone(vfoToneIndex)
        radio.setRxTone(vfoRxToneIndex)
        radio.setFilters(emphasis: voiceEmphasis, highpass: filterHighPass, lowpass: filterLowPass)
        radio.setHighPower(isHighPower)
        radio.setFreeDv2400b(freeDv2400b)
        radio.endUpdate()
        syncFromController()
    }

    // MARK: - Voice PTT

    // PTT changes nothing but the PTT request: the radio transmits on the
    // channel it was last asked for, once it has confirmed it. Returns false
    // if the controller refused. Check voicePTTGate first.
    @discardableResult
    func pressPTT(_ source: HoldSource) -> Bool {
        endMonitor()
        radio.pttDown()
        guard radio.isPttRequested else { return false }
        pttSources.insert(source)
        updateVoiceTx(keyed: true)
        syncFromController()
        return true
    }

    func releasePTT(_ source: HoldSource) {
        guard pttSources.remove(source) != nil, pttSources.isEmpty else { return }
        endVoicePTT()
        syncFromController()
    }

    private func endVoicePTT() {
        pttSources = []
        radio.pttUp()
        updateVoiceTx(keyed: false)
    }

    // Unkeys voice PTT if it's on and explains why.
    func releaseVoicePTT(notice message: String) {
        guard voicePTTKeyed else { return }
        endVoicePTT()
        notice = RadioNotice(title: "Transmit stopped", message: message)
    }

    // MARK: - Monitor

    func startMonitor(_ source: HoldSource) {
        guard ble.bleState == .ready, !isModuleMissing, !voicePTTKeyed, !isScanning else { return }
        monitorSources.insert(source)
        radio.setMonitor(true)
        ble.setRxAudioMuted(effectiveRxMuted)
        syncFromController()
    }

    func stopMonitor(_ source: HoldSource) {
        if monitorSources == [source] { endMonitor() } else { monitorSources.remove(source) }
    }

    // Ends it no matter what is holding it.
    private func endMonitor() {
        guard isMonitoring else { return }
        monitorSources = []
        radio.setMonitor(false)
        ble.setRxAudioMuted(effectiveRxMuted)
        syncFromController()
    }

    // MARK: - Buttons on the radio

    private func handleButtons(_ ds: DeviceStateFrame) {
        let outputs = buttonRouter.update(flags: ds.flags, assignments: physicalButtons,
                                          enabled: isForeground && !isScanning)
        for output in outputs {
            switch output {
            case .begin(.ptt, let button):     pressRadioPTT(button)
            case .end(.ptt, let button):       releasePTT(.button(button))
            case .begin(.monitor, let button): startMonitor(.button(button))
            case .end(.monitor, let button):   stopMonitor(.button(button))
            case .begin(.beacon, _):           Task { await beaconFromRadio() }
            case .begin(.none, _), .end:       break
            }
        }
    }

    // Same gate as the on-screen button, but the user is looking at the radio,
    // so a refusal has to say why.
    private func pressRadioPTT(_ button: Int) {
        let reason: String
        switch voicePTTGate {
        case .key:
            pressPTT(.button(button))
            return
        case .requestMic:
            requestMicPermission()
            return
        case .needsLicenseAck:
            reason = "Press PTT on the Voice screen once to confirm you're licensed. After that the radio's button works too."
        case .micDenied:
            reason = "Allow microphone access in Settings to transmit voice."
        case .outOfBand:
            reason = rxOnlyMessage ?? "This channel is receive only."
        }
        notice = RadioNotice(title: "Can't transmit", message: reason)
    }

    private func beaconFromRadio() async {
        let reason: String
        switch await aprs.sendManualBeacon() {
        case .sent:          return
        case .notReady:      reason = "Set your callsign in Settings first."
        case .noConsent:     reason = "Turn on position beacons in Beacon settings first."
        case .outOfBand:     reason = "The beacon frequency is outside your TX band plan."
        case .staleLocation: reason = "No recent location fix."
        case .noLocation(let access): reason = access.explanation ?? "No location available."
        }
        notice = RadioNotice(title: "Beacon not sent", message: reason)
    }

    // Arms the TOT on key-up edge, disarms on unkey.
    private func updateVoiceTx(keyed: Bool) {
        guard keyed != voicePTTKeyed else { return }
        voicePTTKeyed = keyed
        txTimeoutTask?.cancel()
        txTimeoutTask = nil
        txTimeoutRemaining = nil
        let limit = txTimeoutSeconds
        guard keyed, limit > 0 else { return }
        let start = Date()
        txTimeoutTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                switch TxTimeout.phase(elapsed: Date().timeIntervalSince(start), limit: limit) {
                case .ok:
                    break
                case .warning(let remaining):
                    self.txTimeoutRemaining = remaining
                case .expired:
                    self.releaseVoicePTT(notice: "Transmit stopped after \(TxTimeout.label(limit)) (TX time-out). Change it in Settings.")
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // Batched so the bandwidth/voice-mode didSets and the channel push go out as one
    // DesiredState; the controller re-derives TX_ALLOWED for the new margin.
    func applyMemory(_ mem: Memory) {
        // Check first: its bandwidth and voice mode mustn't land on this channel.
        if let reason = Self.tuneRejection(rx: mem.freq, tx: mem.freq + mem.offset,
                                           min: radio.minRadioFreq, max: radio.maxRadioFreq) {
            endVoicePTT()
            notice = RadioNotice(title: "Can't tune", message: reason)
            return
        }
        lastAppliedMemoryId = mem.id
        radio.beginUpdate()
        vfoOffset = mem.offset
        vfoToneIndex = ctcssIndex(for: mem.plTone)
        vfoRxToneIndex = ctcssIndex(for: mem.rxTone)
        bandwidth = mem.bandwidth
        freeDv2400b = mem.freeDv2400b
        sendRadioState(freq: mem.freq)
        radio.endUpdate()
    }

    // Pill-editor entry point: one desired-state push for offset and both tones.
    func setVfoConfig(offset: Float, toneIndex: UInt8, rxToneIndex: UInt8) {
        vfoOffset = offset
        vfoToneIndex = toneIndex
        vfoRxToneIndex = rxToneIndex
        sendRadioState()
    }

    // ── APRS memory
    // Seeded once (fresh installs and upgrades); deleting it is respected.
    // Built on the configured APRS frequency, falling back to US 144.390.
    private func seedAprsMemoryIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.aprsMemorySeededKey) else { return }
        defaults.set(true, forKey: Self.aprsMemorySeededKey)
        guard !memories.contains(where: \.aprsRegionLinked) else { return }
        let region = APRSRegion.for(aprsBeaconFrequency) ?? APRSRegion.all[0]
        memories.append(Memory(
            name: region.memoryName, group: "APRS", freq: region.freq,
            offset: 0, plTone: 0, squelch: 2, isRepeater: false,
            notes: "APRS", scanEnabled: false, aprsRegionLinked: true))
        saveMemories()
    }

    // Retunes the linked APRS memory to the selected region. "Current" has
    // no region, so the memory keeps its last frequency. A user-renamed
    // memory keeps its name.
    private func syncAprsMemory() {
        guard let region = APRSRegion.for(aprsBeaconFrequency),
              let idx = memories.firstIndex(where: \.aprsRegionLinked) else { return }
        memories[idx] = APRSRegion.linkedMemory(memories[idx], for: region)
    }

    // One-time move off the old, mislabeled APRS table (#108). Also renames
    // an auto-named linked memory to its region's new name.
    private func migrateAprsFrequencyIfNeeded(region: String?) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.aprsFrequencyTableV2Key) else { return }
        defaults.set(true, forKey: Self.aprsFrequencyTableV2Key)
        if let fixed = APRSRegion.migratedSetting(aprsBeaconFrequency, region: region) {
            aprsBeaconFrequency = fixed  // didSet saves and syncs the memory
        } else {
            syncAprsMemory()
        }
    }

    private func saveMemories() {
        let mems = memories
        DispatchQueue.global(qos: .background).async {
            guard let data = try? JSONEncoder().encode(mems) else { return }
            UserDefaults.standard.set(data, forKey: Self.memoriesKey)
        }
    }
}

enum RadioRxState: CaseIterable {
    case idle, rx, monitor, tx
    var label: String {
        switch self {
        case .idle: return "IDLE"
        case .rx:   return "RECEIVING"
        case .monitor: return "MONITOR"
        case .tx:   return "TRANSMIT"
        }
    }
}


import Foundation

// KISS framing constants
nonisolated let KISS_FEND:  UInt8 = 0xC0
nonisolated let KISS_FESC:  UInt8 = 0xDB
nonisolated let KISS_TFEND: UInt8 = 0xDC
nonisolated let KISS_TFESC: UInt8 = 0xDD

// KV4P protocol constants
nonisolated let KV4P_VENDOR_PREFIX:    [UInt8] = [0x4B, 0x56, 0x34, 0x50]
nonisolated let KV4P_PROTOCOL_VERSION: UInt8   = 0x01

/// Oldest firmware this app works with. BLEManager drops the link to anything
/// older and says how to update.
nonisolated let MIN_FIRMWARE_VERSION: UInt16 = 19

// DesiredState flag bits
nonisolated let HOST_STATE_RADIO_CONFIG_VALID:    UInt16 = 1 << 0
nonisolated let HOST_STATE_PTT_REQUESTED:         UInt16 = 1 << 1
nonisolated let HOST_STATE_RX_AUDIO_OPEN:         UInt16 = 1 << 2
nonisolated let HOST_STATE_HIGH_POWER:            UInt16 = 1 << 3
nonisolated let HOST_STATE_RSSI_ENABLED:          UInt16 = 1 << 4
nonisolated let HOST_STATE_FILTER_PRE:            UInt16 = 1 << 5
nonisolated let HOST_STATE_FILTER_HIGH:           UInt16 = 1 << 6
nonisolated let HOST_STATE_FILTER_LOW:            UInt16 = 1 << 7
nonisolated let HOST_STATE_TX_ALLOWED:            UInt16 = 1 << 11
nonisolated let HOST_STATE_ENABLE_STATUS_REPORTS: UInt16 = 1 << 12
// FreeDV 2400B digital voice: firmware runs the modem, host exchanges Codec2
// 1300 frames via vendor command 0x0E. Global (not per-channel), not
// persisted by firmware.
nonisolated let HOST_STATE_FREEDV_2400B:          UInt16 = 1 << 13
// Monitor: hold squelch open regardless of level or tone. Per session, not
// persisted by firmware.
nonisolated let HOST_STATE_SQ_OPEN_OVERRIDE:      UInt16 = 1 << 15

// HELLO feature bits
nonisolated let FEATURE_HL_POWER:       UInt8 = 1 << 0
nonisolated let FEATURE_PHYS_PTT:       UInt8 = 1 << 1
nonisolated let FEATURE_FREEDV_2400B:   UInt8 = 1 << 3
// NVS_MISSING only means something when HAS_NVS_STATUS is also set.
nonisolated let FEATURE_HAS_NVS_STATUS: UInt8 = 1 << 5
nonisolated let FEATURE_NVS_MISSING:    UInt8 = 1 << 6

// DeviceState-only flag bits (reported by firmware)
nonisolated let DEVICE_STATE_PHYS_PTT_DOWN:       UInt16 = 1 << 8
nonisolated let DEVICE_STATE_TX_ACTIVE:           UInt16 = 1 << 9
nonisolated let DEVICE_STATE_SQUELCHED:           UInt16 = 1 << 10
nonisolated let DEVICE_STATE_PHYS_PTT2_DOWN:      UInt16 = 1 << 14

// DRA818/SA818 bandwidth byte values (match firmware)
nonisolated let DRA818_25K:  UInt8 = 0x01
nonisolated let DRA818_12K5: UInt8 = 0x00

// Radio module status chars reported by firmware
nonisolated let RADIO_STATUS_FOUND:     UInt8 = 0x66  // 'f'
nonisolated let RADIO_STATUS_NOT_FOUND: UInt8 = 0x78  // 'x'

// CTCSS tone table — SA818 module indices 1–38
nonisolated let CTCSS_TONES: [Float] = [
    67.0, 71.9, 74.4, 77.0, 79.7, 82.5, 85.4, 88.5,
    91.5, 94.8, 97.4, 100.0, 103.5, 107.2, 110.9, 114.8,
    118.8, 123.0, 127.3, 131.8, 136.5, 141.3, 146.2, 151.4,
    156.7, 162.2, 167.9, 173.8, 179.9, 186.2, 192.8, 203.5,
    210.7, 218.1, 225.7, 233.6, 241.8, 250.3
]

nonisolated func ctcssIndex(for toneHz: Float) -> UInt8 {
    guard toneHz > 0 else { return 0 }
    if let idx = CTCSS_TONES.firstIndex(where: { abs($0 - toneHz) < 0.5 }) {
        return UInt8(idx + 1)
    }
    return 0
}

nonisolated func ctcssToneHz(for index: UInt8) -> Float? {
    guard index >= 1, Int(index) <= CTCSS_TONES.count else { return nil }
    return CTCSS_TONES[Int(index) - 1]
}

nonisolated struct HelloFrame {
    let firmwareVersion: UInt16
    let radioModuleFound: Bool
    let windowSize: UInt32
    let rfModuleType: UInt8   // 0 = VHF, 1 = UHF
    let minFreq: Float        // MHz
    let maxFreq: Float        // MHz
    let features: UInt8
    let deviceState: DeviceStateFrame
    var deviceName: String? = nil  // e.g. "kv4p-vhf-1A2B3C"

    /// The board booted without a saved hardware configuration. Normal on V1
    /// boards, which work fine without one.
    var isHardwareConfigMissing: Bool {
        features & FEATURE_HAS_NVS_STATUS != 0 && features & FEATURE_NVS_MISSING != 0
    }
}

nonisolated struct DeviceStateFrame {
    let appliedSequence: UInt32
    let memoryId: Int32
    let flags: UInt16
    let bw: UInt8
    let freqTx: Float  // MHz
    let freqRx: Float  // MHz
    let ctcssTx: UInt8
    let squelch: UInt8
    let ctcssRx: UInt8
    let radioModuleStatus: UInt8  // 'f' found, 'x' not found, 'u' unknown
    let mode: UInt8    // 0=TX 1=RX 2=STOPPED
    let lastError: UInt8
    let rssi: UInt8

    var hasRadioConfig: Bool { (flags & HOST_STATE_RADIO_CONFIG_VALID) != 0 }
}

// Host-side desired radio state, wire-compatible with Android's
// Protocol.HostDesiredState (22 bytes, little endian).
// nonisolated: built and compared on bleQueue, not the main actor.
nonisolated struct HostDesiredState: Equatable {
    var sequence: UInt32
    var memoryId: Int32
    var flags: UInt16
    var bw: UInt8
    var freqTx: Float  // MHz
    var freqRx: Float  // MHz
    var ctcssTx: UInt8
    var squelch: UInt8
    var ctcssRx: UInt8

    // Byte-append so there are no alignment requirements on any field.
    // (storeBytes crashes in debug builds at unaligned offsets, e.g. Float at offset 11/15.)
    func encoded() -> Data {
        var data = Data()
        withUnsafeBytes(of: sequence.littleEndian) { data.append(contentsOf: $0) }  // 0..3
        withUnsafeBytes(of: memoryId.littleEndian) { data.append(contentsOf: $0) }  // 4..7
        withUnsafeBytes(of: flags.littleEndian)    { data.append(contentsOf: $0) }  // 8..9
        data.append(bw)                                                              // 10
        withUnsafeBytes(of: freqTx)                { data.append(contentsOf: $0) }  // 11..14
        withUnsafeBytes(of: freqRx)                { data.append(contentsOf: $0) }  // 15..18
        data.append(ctcssTx)                                                         // 19
        data.append(squelch)                                                         // 20
        data.append(ctcssRx)                                                         // 21
        return data  // 22 bytes total
    }
}

nonisolated func kissEscape(_ data: Data) -> Data {
    var out = Data()
    for byte in data {
        switch byte {
        case 0xC0: out.append(contentsOf: [0xDB, 0xDC])
        case 0xDB: out.append(contentsOf: [0xDB, 0xDD])
        default:   out.append(byte)
        }
    }
    return out
}

nonisolated func kissUnescape(_ data: Data) -> Data {
    var out = Data()
    var escaping = false
    for byte in data {
        if escaping {
            switch byte {
            case 0xDC: out.append(0xC0)
            case 0xDD: out.append(0xDB)
            default:   out.append(byte)
            }
            escaping = false
        } else if byte == 0xDB {
            escaping = true
        } else {
            out.append(byte)
        }
    }
    return out
}

nonisolated func buildKv4pVendorFrame(command: UInt8, payload: Data) -> Data {
    let header  = Data([0x4B, 0x56, 0x34, 0x50, KV4P_PROTOCOL_VERSION, command])
    let escaped = kissEscape(header + payload)
    return Data([KISS_FEND, 0x06]) + escaped + Data([KISS_FEND])
}

// KISS DATA frame (port 0, cmd 0): raw AX.25 bytes for the firmware's AFSK
// modem to transmit on the applied channel. The firmware self-keys PTT and
// drops the frame unless TX_ALLOWED is set.
nonisolated func buildKissDataFrame(_ ax25: Data) -> Data {
    Data([KISS_FEND, 0x00]) + kissEscape(ax25) + Data([KISS_FEND])
}

// COMMAND_HOST_TX_AX25: AX.25 bytes plus the channel to send them on
// [float freqTx, uint8 bw, uint8 ctcssTx]. Firmware tunes to that channel
// for carrier sense and TX, then restores the normal radio config itself,
// so a frame held by CSMA can never go out on a later-tuned frequency.
// Firmware does not check TX_ALLOWED for these: the host must vet the
// channel (RadioModuleController.ax25Route).
nonisolated func buildAx25TxOverrideFrame(
    _ ax25: Data, freqTx: Float, bw: UInt8, ctcssTx: UInt8
) -> Data {
    var payload = Data()
    withUnsafeBytes(of: freqTx.bitPattern.littleEndian) { payload.append(contentsOf: $0) }
    payload.append(bw)
    payload.append(ctcssTx)
    payload.append(ax25)
    return buildKv4pVendorFrame(command: 0x0F, payload: payload)
}

nonisolated func parseWindowUpdate(_ data: Data) -> UInt32? {
    guard data.count >= 4 else { return nil }
    return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
}

nonisolated func parseHello(_ data: Data) -> HelloFrame? {
    guard data.count >= 43 else { return nil }
    return data.withUnsafeBytes { ptr -> HelloFrame? in
        let ver    = ptr.loadUnaligned(fromByteOffset: 0,  as: UInt16.self).littleEndian
        let status = ptr.loadUnaligned(fromByteOffset: 2,  as: UInt8.self)
        let window = ptr.loadUnaligned(fromByteOffset: 3,  as: UInt32.self).littleEndian
        let rfType = ptr.loadUnaligned(fromByteOffset: 7,  as: UInt8.self)
        let minF   = ptr.loadUnaligned(fromByteOffset: 8,  as: Float.self)
        let maxF   = ptr.loadUnaligned(fromByteOffset: 12, as: Float.self)
        let feat   = ptr.loadUnaligned(fromByteOffset: 16, as: UInt8.self)
        guard let ds = parseDeviceStateAt(ptr, offset: 17) else { return nil }
        return HelloFrame(
            firmwareVersion: ver,
            radioModuleFound: status == 0x66,
            windowSize: window,
            rfModuleType: rfType,
            minFreq: minF,
            maxFreq: maxF,
            features: feat,
            deviceState: ds,
            deviceName: parseHelloName(ptr)
        )
    }
}

// uint8 length (1...24) + UTF-8 name, no terminator, after the fixed 43 bytes.
private nonisolated func parseHelloName(_ ptr: UnsafeRawBufferPointer) -> String? {
    guard ptr.count > 43 else { return nil }
    let n = Int(ptr[43])
    guard (1...24).contains(n), ptr.count >= 44 + n else { return nil }
    return String(bytes: ptr[44..<(44 + n)], encoding: .utf8)
}

/// Firmware version from a HELLO this app may not otherwise be able to parse.
nonisolated func parseHelloVersion(_ data: Data) -> UInt16? {
    guard data.count >= 2 else { return nil }
    return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self).littleEndian }
}

nonisolated func parseDeviceState(_ data: Data) -> DeviceStateFrame? {
    guard data.count >= 26 else { return nil }
    return data.withUnsafeBytes { parseDeviceStateAt($0, offset: 0) }
}

nonisolated func parseDeviceStateAt(_ ptr: UnsafeRawBufferPointer, offset: Int) -> DeviceStateFrame? {
    guard ptr.count >= offset + 26 else { return nil }
    let seq   = ptr.loadUnaligned(fromByteOffset: offset + 0,  as: UInt32.self).littleEndian
    let memId = ptr.loadUnaligned(fromByteOffset: offset + 4,  as: Int32.self).littleEndian
    let flags = ptr.loadUnaligned(fromByteOffset: offset + 8,  as: UInt16.self).littleEndian
    let bw    = ptr.loadUnaligned(fromByteOffset: offset + 10, as: UInt8.self)
    let fTx   = ptr.loadUnaligned(fromByteOffset: offset + 11, as: Float.self)
    let fRx   = ptr.loadUnaligned(fromByteOffset: offset + 15, as: Float.self)
    let cTx   = ptr.loadUnaligned(fromByteOffset: offset + 19, as: UInt8.self)
    let sq    = ptr.loadUnaligned(fromByteOffset: offset + 20, as: UInt8.self)
    let cRx   = ptr.loadUnaligned(fromByteOffset: offset + 21, as: UInt8.self)
    let stat  = ptr.loadUnaligned(fromByteOffset: offset + 22, as: UInt8.self)
    let mode  = ptr.loadUnaligned(fromByteOffset: offset + 23, as: UInt8.self)
    let err   = ptr.loadUnaligned(fromByteOffset: offset + 24, as: UInt8.self)
    let rssi  = ptr.loadUnaligned(fromByteOffset: offset + 25, as: UInt8.self)
    return DeviceStateFrame(
        appliedSequence: seq, memoryId: memId, flags: flags,
        bw: bw, freqTx: fTx, freqRx: fRx,
        ctcssTx: cTx, squelch: sq, ctcssRx: cRx,
        radioModuleStatus: stat, mode: mode, lastError: err, rssi: rssi
    )
}

// Transport-level send window mirroring Android's Protocol.Sender flow
// control: the window counts encoded wire bytes the firmware has granted.
// Frames that don't fit are queued until the firmware enlarges the window via
// COMMAND_WINDOW_UPDATE (0x09).
//
// Control frames (desired state, AX.25) keep their order and go ahead of
// queued TX audio, so an unkey never waits behind speech. Audio waiting longer
// than `maxQueuedAudio` is dropped oldest-first: late speech is worthless.
// Frames are written in link-sized chunks, only while the link takes them, and
// a frame that has started always finishes before the next one.
//
// Not thread-safe: confine to a single queue (BLEManager uses bleQueue).
nonisolated final class FlowControlGate {
    static let defaultWindow = 1024
    static let maxQueuedAudio: TimeInterval = 0.5

    private(set) var window: Int = FlowControlGate.defaultWindow
    private var fullWindow = FlowControlGate.defaultWindow
    private var control: [Data] = []
    private var audio: [(frame: Data, duration: TimeInterval)] = []
    private var current: (frame: Data, offset: Int)?

    /// Writes one chunk to the link.
    var onSend: ((Data) -> Void)?
    /// Whether the link takes another write now. Call `resume()` once it does.
    var canSend: () -> Bool = { true }
    var chunkSize: () -> Int = { .max }

    /// Frames not started yet, in send order.
    var pending: [Data] { control + audio.map(\.frame) }

    /// A frame is waiting for the firmware to grant window.
    var isWindowBlocked: Bool {
        guard current == nil, let next = control.first ?? audio.first?.frame else { return false }
        return next.count > window
    }

    func setWindow(_ size: Int) {
        window = size
        fullWindow = size
        drain()
    }

    /// Call when nothing has moved for a while. Firmware has read everything
    /// by then, so window still missing was lost with a dropped update.
    /// Returns true if some was.
    @discardableResult
    func restoreWindowIfIdle() -> Bool {
        guard current == nil, control.isEmpty, audio.isEmpty, window < fullWindow else { return false }
        window = fullWindow
        return true
    }

    func enlargeWindow(by size: Int) {
        window += size
        drain()
    }

    func submit(_ frame: Data) {
        control.append(frame)
        drain()
    }

    func submitAudio(_ frame: Data, duration: TimeInterval) {
        audio.append((frame, duration))
        drain()
        var queued = audio.reduce(0) { $0 + $1.duration }
        while queued > Self.maxQueuedAudio, audio.count > 1 {
            queued -= audio.removeFirst().duration
        }
    }

    func dropAudio() {
        audio.removeAll()
    }

    func resume() { drain() }

    func reset() {
        window = Self.defaultWindow
        fullWindow = Self.defaultWindow
        control.removeAll()
        audio.removeAll()
        current = nil
    }

    private func drain() {
        while true {
            if current == nil {
                guard let next = control.first ?? audio.first?.frame, next.count <= window else { return }
                if control.isEmpty { audio.removeFirst() } else { control.removeFirst() }
                window -= next.count
                current = (next, 0)
            }
            while let (frame, offset) = current, offset < frame.count {
                guard canSend() else { return }
                let end = min(offset + min(max(chunkSize(), 1), frame.count), frame.count)
                current?.offset = end
                onSend?(offset == 0 && end == frame.count ? frame : frame.subdata(in: offset..<end))
            }
            current = nil
        }
    }
}

nonisolated class KissParser {
    private var buffer = Data()
    private var inFrame = false

    func feed(_ data: Data) -> [(UInt8, Data)] {
        var frames: [(UInt8, Data)] = []
        for byte in data {
            if byte == KISS_FEND {
                if inFrame && !buffer.isEmpty {
                    if let frame = processFrame(buffer) { frames.append(frame) }
                }
                buffer.removeAll()
                inFrame = true
            } else if inFrame {
                buffer.append(byte)
            }
        }
        return frames
    }

    func reset() {
        buffer.removeAll()
        inFrame = false
    }

    private func processFrame(_ raw: Data) -> (UInt8, Data)? {
        guard !raw.isEmpty else { return nil }
        let cmdByte  = raw[0]
        let kissPort = cmdByte >> 4
        let kissCmd  = cmdByte & 0x0F
        guard kissPort == 0 else { return nil }
        return (kissCmd, kissUnescape(raw.dropFirst()))
    }
}

/// Packs several ADPCM blocks into one 0x0C command so voice needs fewer BLE
/// writes, which matters while a Bluetooth headset shares the phone's radio.
/// Always whole blocks: v2.1.0.1 loses sync for good on a partial one.
nonisolated struct TxAudioBatcher {
    static let blockSize = 128
    private var pending = Data()

    /// Blocks that fit one write of `writeLength` bytes, up to 3 (47 ms).
    /// Same rule as the Android app.
    static func blocks(forWriteLength writeLength: Int) -> Int {
        min(max(writeLength / 150, 1), 3)
    }

    /// Returns a payload once `blocks` blocks are waiting.
    mutating func add(_ block: Data, blocks: Int) -> Data? {
        guard block.count == Self.blockSize else { return nil }
        pending.append(block)
        guard pending.count >= blocks * Self.blockSize else { return nil }
        defer { pending = Data() }
        return pending
    }

    mutating func reset() { pending = Data() }
}

import Testing
import Foundation
@testable import KV4P_HT

// Offset and tones follow the desired channel, which is where PTT transmits.
struct VfoHydrationTests {

    private func desired(freqTx: Float, freqRx: Float, ctcssTx: UInt8 = 0, ctcssRx: UInt8 = 0,
                         flags: UInt16 = HOST_STATE_RADIO_CONFIG_VALID) -> HostDesiredState {
        HostDesiredState(sequence: 1, memoryId: -1, flags: flags, bw: DRA818_25K,
                         freqTx: freqTx, freqRx: freqRx, ctcssTx: ctcssTx, squelch: 2, ctcssRx: ctcssRx)
    }

    @Test func repeaterStateHydratesOffsetAndTone() throws {
        let vfo = try #require(RadioStore.vfoConfig(
            from: desired(freqTx: 146.34, freqRx: 146.94, ctcssTx: 12, ctcssRx: 14)))
        #expect(abs(vfo.offset - -0.6) < 0.0005)
        #expect(vfo.toneIndex == 12)
        #expect(vfo.rxToneIndex == 14)
    }

    @Test func unconfiguredRadioHydratesNothing() {
        #expect(RadioStore.vfoConfig(from: desired(freqTx: 0, freqRx: 0, flags: 0)) == nil)
    }

    // #124: pill shows RX tone squelch alongside the TX tone.
    @Test func toneStringCoversTxRxCombos() {
        #expect(RadioStore.toneString(tx: 0, rx: 0) == "Off")
        #expect(RadioStore.toneString(tx: 12, rx: 0) == "PL 100.0")
        #expect(RadioStore.toneString(tx: 12, rx: 12) == "TSQL 100.0")
        #expect(RadioStore.toneString(tx: 12, rx: 14) == "100.0/107.2")
        #expect(RadioStore.toneString(tx: 0, rx: 12) == "Off/100.0")
    }
}

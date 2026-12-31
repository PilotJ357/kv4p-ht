import Foundation

/// What a button on the radio's case does. Firmware only reports presses; the
/// app decides.
nonisolated enum PhysicalButtonAction: String, CaseIterable, Identifiable, Sendable {
    case ptt, monitor, beacon, none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ptt:     "PTT"
        case .monitor: "Monitor"
        case .beacon:  "Beacon now"
        case .none:    "None"
        }
    }
}

/// Turns the button bits of each status frame into press and release actions.
///
/// Only edges count, so a button already held when the link comes up, or still
/// held after the app stopped a transmission, does nothing until it's released
/// and pressed again. A release always ends what its press began, even if the
/// button was reassigned in between.
nonisolated struct PhysicalButtonRouter {
    enum Output: Equatable {
        case begin(PhysicalButtonAction, button: Int)
        case end(PhysicalButtonAction, button: Int)
    }

    private static let masks: [UInt16] = [DEVICE_STATE_PHYS_PTT_DOWN, DEVICE_STATE_PHYS_PTT2_DOWN]

    // nil until the first frame of a connection.
    private var down: [Bool]?
    private var active: [PhysicalButtonAction?] = [nil, nil]

    /// `enabled` false ignores presses (app in the background, scanning) but
    /// still tracks the buttons.
    mutating func update(flags: UInt16, assignments: [PhysicalButtonAction], enabled: Bool) -> [Output] {
        let now = Self.masks.map { flags & $0 != 0 }
        defer { down = now }
        guard let down else { return [] }
        var out: [Output] = []
        for i in now.indices where now[i] != down[i] {
            if now[i] {
                guard enabled, assignments[i] != .none else { continue }
                active[i] = assignments[i]
                out.append(.begin(assignments[i], button: i))
            } else if let action = active[i] {
                active[i] = nil
                out.append(.end(action, button: i))
            }
        }
        return out
    }

    /// Forget held buttons: their releases will do nothing.
    mutating func cancel() { active = [nil, nil] }

    /// New connection.
    mutating func reset() { self = PhysicalButtonRouter() }
}

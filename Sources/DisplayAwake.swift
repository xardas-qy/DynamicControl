import Foundation
import IOKit.pwr_mgt

/// One process-owned assertion. Never changes the Mac's power settings.
@MainActor
final class DisplayAwake {
    typealias Acquire = (inout IOPMAssertionID) -> IOReturn
    typealias Release = (IOPMAssertionID) -> IOReturn
    private let acquire: Acquire
    private let release: Release
    private(set) var assertion: IOPMAssertionID?
    var isEnabled: Bool { assertion != nil }

    init(acquire: @escaping Acquire = { id in
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "DisplayControl keep display awake" as CFString, &id
        )
    }, release: @escaping Release = { IOPMAssertionRelease($0) }) {
        self.acquire = acquire
        self.release = release
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard isEnabled != enabled else { return true }
        let status: IOReturn
        if let assertion {
            status = release(assertion)
            // Retain the handle after a failed release so the user can retry.
            if status == kIOReturnSuccess { self.assertion = nil }
        } else {
            var id: IOPMAssertionID = 0
            status = acquire(&id)
            if status == kIOReturnSuccess { assertion = id }
        }
        trace("power", "keepDisplayAwake requested=\(enabled) active=\(isEnabled) status=\(status)")
        return isEnabled == enabled
    }
}

import Carbon
import XCTest
@testable import HeyCamera

final class ShortcutTests: XCTestCase {
    @MainActor
    func testCarbonEventsRouteEveryActionAndIgnoreForeignSignatures() throws {
        var actions: [CameraShortcut] = []
        let shortcuts = CameraShortcuts { actions.append($0) }
        func send(_ action: CameraShortcut, signature: OSType = 0x4843414D, pressed: Bool) throws {
            var event: EventRef?
            XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(pressed ? kEventHotKeyPressed : kEventHotKeyReleased),
                                       0, EventAttributes(kEventAttributeNone), &event), noErr)
            let value = try XCTUnwrap(event)
            defer { ReleaseEvent(value) }
            var id = EventHotKeyID(signature: signature, id: action.rawValue)
            XCTAssertEqual(SetEventParameter(value, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                            MemoryLayout<EventHotKeyID>.size, &id), noErr)
            _ = SendEventToEventTarget(value, GetApplicationEventTarget())
        }
        try send(.freeze, signature: 0x48544C4B, pressed: true)
        XCTAssertTrue(actions.isEmpty)
        for action in CameraShortcut.allCases {
            try send(action, pressed: true)
            try send(action, pressed: true)
            try send(action, pressed: false)
        }
        XCTAssertEqual(actions, CameraShortcut.allCases)
        withExtendedLifetime(shortcuts) {}
    }

    @MainActor
    func testHoldingFreezeTriggersOnlyOnceUntilReleased() {
        var actions: [CameraShortcut] = []
        let shortcuts = CameraShortcuts { actions.append($0) }
        shortcuts.handle(.freeze, pressed: true)
        shortcuts.handle(.freeze, pressed: true)
        shortcuts.handle(.freeze, pressed: true)
        XCTAssertEqual(actions, [.freeze])
        shortcuts.handle(.freeze, pressed: false)
        shortcuts.handle(.freeze, pressed: true)
        XCTAssertEqual(actions, [.freeze, .freeze])
    }

    @MainActor
    func testDifferentShortcutsHaveIndependentReleaseState() {
        var actions: [CameraShortcut] = []
        let shortcuts = CameraShortcuts { actions.append($0) }
        shortcuts.handle(.panel, pressed: true)
        shortcuts.handle(.compact, pressed: true)
        shortcuts.handle(.panel, pressed: false)
        shortcuts.handle(.compact, pressed: true)
        shortcuts.handle(.disable, pressed: false)
        shortcuts.handle(.disable, pressed: true)
        shortcuts.handle(.panel, pressed: true)
        XCTAssertEqual(actions, [.panel, .compact, .disable, .panel])
    }
}

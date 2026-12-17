import Carbon

// macOS virtual key codes: P, B, F, D. Avoid the other Hey apps' Hyper bindings.
enum CameraShortcut: UInt32, CaseIterable {
    case panel = 35, compact = 11, freeze = 3, disable = 2
    var key: String {
        switch self {
        case .panel: return "P"
        case .compact: return "B"
        case .freeze: return "F"
        case .disable: return "D"
        }
    }
    var title: String {
        switch self {
        case .panel: return "Open / close expanded panel"
        case .compact: return "Compact / full panel"
        case .freeze: return "Freeze / resume"
        case .disable: return "Disable output"
        }
    }
}

final class CameraShortcuts {
    private static let signature: OSType = 0x4843414D // HCAM
    private var handler: EventHandlerRef?
    private var shortcuts: [EventHotKeyRef] = []
    private var held: Set<CameraShortcut> = []
    private let onAction: (CameraShortcut) -> Void
    private(set) var unavailable: [CameraShortcut] = []

    init(onAction: @escaping (CameraShortcut) -> Void) {
        self.onAction = onAction
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == CameraShortcuts.signature, let action = CameraShortcut(rawValue: id.id) else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<CameraShortcuts>.fromOpaque(user).takeUnretainedValue()
            owner.handle(action, pressed: GetEventKind(event) == UInt32(kEventHotKeyPressed))
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { unavailable = CameraShortcut.allCases; return }
        for action in CameraShortcut.allCases {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(action.rawValue, UInt32(controlKey | cmdKey | optionKey | shiftKey),
                                   EventHotKeyID(signature: Self.signature, id: action.rawValue),
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                shortcuts.append(ref)
            } else { unavailable.append(action) }
        }
    }
    func handle(_ action: CameraShortcut, pressed: Bool) {
        if pressed {
            guard held.insert(action).inserted else { return }
            onAction(action)
        } else { held.remove(action) }
    }
    deinit {
        for shortcut in shortcuts { UnregisterEventHotKey(shortcut) }
        if let handler { RemoveEventHandler(handler) }
    }
}

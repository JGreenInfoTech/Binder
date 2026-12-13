import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI

public enum HotKeyAction: UInt32, CaseIterable, Sendable {
    case captureSelection = 1
    case openBinder = 2

    var defaultsKey: String {
        switch self {
        case .captureSelection: return "binder.hotKey.captureSelection"
        case .openBinder: return "binder.hotKey.openBinder"
        }
    }

    var defaultCombo: HotKeyCombo {
        switch self {
        case .captureSelection: return .defaultCapture
        case .openBinder: return .defaultOpenBinder
        }
    }
}

public struct HotKeyCombo: Codable, Sendable, Equatable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    /// Default Capture: ⌃⌥B
    public static let defaultCapture = HotKeyCombo(
        keyCode: UInt32(kVK_ANSI_B),
        carbonModifiers: UInt32(controlKey | optionKey)
    )

    /// Default Open Binder: ⌃⌥O
    public static let defaultOpenBinder = HotKeyCombo(
        keyCode: UInt32(kVK_ANSI_O),
        carbonModifiers: UInt32(controlKey | optionKey)
    )

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    public init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        self.keyCode = UInt32(keyCode)
        var mods: UInt32 = 0
        if modifierFlags.contains(.command) { mods |= UInt32(cmdKey) }
        if modifierFlags.contains(.option) { mods |= UInt32(optionKey) }
        if modifierFlags.contains(.control) { mods |= UInt32(controlKey) }
        if modifierFlags.contains(.shift) { mods |= UInt32(shiftKey) }
        self.carbonModifiers = mods
    }

    public var displayString: String {
        var out = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { out += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { out += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { out += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { out += "⌘" }
        out += Self.keyLabel(for: keyCode)
        return out
    }

    private static func keyLabel(for keyCode: UInt32) -> String {
        let map: [UInt32: String] = [
            UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
            UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
            UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
            UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
            UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
            UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
            UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
            UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
            UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
            UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
            UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
            UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
            UInt32(kVK_ANSI_9): "9", UInt32(kVK_Space): "Space"
        ]
        return map[keyCode] ?? "Key(\(keyCode))"
    }
}

/// Lightweight multi-action global hotkey manager using Carbon `RegisterEventHotKey`.
@MainActor
final class GlobalHotKeyManager {
    private static let signature: OSType = 0x424E4452 // 'BNDR'

    private var hotKeyRefs: [HotKeyAction: EventHotKeyRef] = [:]
    private var handlers: [HotKeyAction: () -> Void] = [:]
    private var combos: [HotKeyAction: HotKeyCombo] = [:]
    private var eventHandlerRef: EventHandlerRef?

    init() {
        for action in HotKeyAction.allCases {
            if let data = UserDefaults.standard.data(forKey: action.defaultsKey),
               let saved = try? JSONDecoder().decode(HotKeyCombo.self, from: data) {
                combos[action] = saved
            } else {
                combos[action] = action.defaultCombo
            }
        }
    }

    func combo(for action: HotKeyAction) -> HotKeyCombo {
        combos[action] ?? action.defaultCombo
    }

    func register(action: HotKeyAction, handler: @escaping () -> Void) {
        handlers[action] = handler
        installEventHandlerIfNeeded()
        applyHotKey(combo(for: action), for: action)
    }

    func update(combo: HotKeyCombo, for action: HotKeyAction) {
        combos[action] = combo
        if let data = try? JSONEncoder().encode(combo) {
            UserDefaults.standard.set(data, forKey: action.defaultsKey)
        }
        applyHotKey(combo, for: action)
    }

    func unregister(action: HotKeyAction) {
        if let ref = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, let action = HotKeyAction(rawValue: hotKeyID.id) else {
                    return noErr
                }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.handlers[action]?()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func applyHotKey(_ combo: HotKeyCombo, for action: HotKeyAction) {
        unregister(action: action)
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        var ref: EventHotKeyRef?
        if RegisterEventHotKey(
            combo.keyCode,
            combo.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        ) == noErr, let ref {
            hotKeyRefs[action] = ref
        }
    }
}

/// Click-to-record shortcut button for SettingsView.
struct HotKeyRecorderButton: View {
    @Binding var combo: HotKeyCombo
    var onChange: (HotKeyCombo) -> Void

    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            isRecording ? stopRecording() : startRecording()
        } label: {
            Text(isRecording ? "Press shortcut…" : combo.displayString)
                .font(BinderTheme.badgeFont)
                .frame(minWidth: 110)
        }
        .buttonStyle(.bordered)
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard !flags.isEmpty else { return nil }
            let next = HotKeyCombo(keyCode: event.keyCode, modifierFlags: flags)
            combo = next
            onChange(next)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

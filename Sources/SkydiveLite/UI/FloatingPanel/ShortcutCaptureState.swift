/// Tracks physical key releases independently of shortcut validation.
struct ShortcutCaptureState {
    private(set) var keys: Set<UInt16> = []
    private(set) var modifiers: UInt32 = 0

    var allReleased: Bool { keys.isEmpty && modifiers == 0 }

    mutating func keyDown(_ code: UInt16, modifiers: UInt32) {
        keys.insert(code)
        self.modifiers = modifiers
    }

    mutating func keyUp(_ code: UInt16, modifiers: UInt32) {
        keys.remove(code)
        self.modifiers = modifiers
    }

    mutating func flagsChanged(_ modifiers: UInt32) {
        self.modifiers = modifiers
    }
}

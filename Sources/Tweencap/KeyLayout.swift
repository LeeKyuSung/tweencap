import Carbon.HIToolbox

/// Reads single-key shortcuts by key position rather than by the typed character.
///
/// With a non-Latin input source such as Korean, `charactersIgnoringModifiers` gives that script's letter (the D key
/// types ㅇ), so the app's letter shortcuts did nothing. Translating the key code with the current ASCII-capable
/// keyboard layout (the one the input source is based on) gives the Latin letter on that key, the same way macOS
/// matches menu shortcuts. With a Latin layout (US, AZERTY, Dvorak) this is the letter printed on the key.
enum KeyLayout {
    static func asciiCharacter(keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = layoutData.withUnsafeBytes { buffer -> OSStatus in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, chars.count, &length,
                                  &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }
}

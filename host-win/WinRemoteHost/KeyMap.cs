namespace WinRemote;

/// Mac virtual keycodes (what the iOS client sends; Carbon kVK_*) to Windows
/// virtual keys. Plan 1.4 has the table.
static class KeyMap
{
    public const ushort VK_SHIFT = 0xA0 /* LShift */, VK_CONTROL = 0xA2 /* LCtrl */, VK_MENU = 0xA4 /* LAlt */,
        VK_LWIN = 0x5B, VK_RETURN = 0x0D;

    /// v2-only keycode for the Windows key (no Mac equivalent).
    public const ushort MacWinKey = 0xF0;

    static readonly Dictionary<ushort, ushort> Map = Build();

    static Dictionary<ushort, ushort> Build()
    {
        var m = new Dictionary<ushort, ushort>
        {
            [36] = 0x0D, [48] = 0x09, [53] = 0x1B, [51] = 0x08, [117] = 0x2E, [49] = 0x20,
            [123] = 0x25, [124] = 0x27, [125] = 0x28, [126] = 0x26,
            [115] = 0x24, [119] = 0x23, [116] = 0x21, [121] = 0x22, [114] = 0x2D, // Help -> Insert
            [57] = 0x14, // Caps Lock
            // Punctuation: ; = , - . / ` [ \ ] '
            [41] = 0xBA, [24] = 0xBB, [43] = 0xBC, [27] = 0xBD, [47] = 0xBE, [44] = 0xBF,
            [50] = 0xC0, [33] = 0xDB, [42] = 0xDC, [30] = 0xDD, [39] = 0xDE,
        };
        // Letters: kVK_ANSI_A.. are not alphabetical.
        var letters = new (char c, ushort code)[]
        {
            ('A', 0), ('S', 1), ('D', 2), ('F', 3), ('H', 4), ('G', 5), ('Z', 6), ('X', 7), ('C', 8), ('V', 9),
            ('B', 11), ('Q', 12), ('W', 13), ('E', 14), ('R', 15), ('Y', 16), ('T', 17), ('O', 31), ('U', 32),
            ('I', 34), ('P', 35), ('L', 37), ('J', 38), ('K', 40), ('N', 45), ('M', 46),
        };
        foreach (var (c, code) in letters) m[code] = c;
        var digits = new (char c, ushort code)[]
        {
            ('1', 18), ('2', 19), ('3', 20), ('4', 21), ('6', 22), ('5', 23), ('9', 25), ('7', 26), ('8', 28), ('0', 29),
        };
        foreach (var (c, code) in digits) m[code] = c;
        // F1-F12
        ushort[] f = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111];
        for (int i = 0; i < f.Length; i++) m[f[i]] = (ushort)(0x70 + i);
        return m;
    }

    public static bool TryGetVk(ushort macCode, out ushort vk) => Map.TryGetValue(macCode, out vk);

    /// Mac modifier keycodes sent as keys of their own: Cmd (55) and Control
    /// (59) are both Ctrl on Windows, so Cmd+C still copies.
    public static bool IsModifierKeycode(ushort macCode, out ushort vk)
    {
        vk = macCode switch
        {
            55 or 59 or 62 => VK_CONTROL,
            56 or 60 => VK_SHIFT,
            58 or 61 => VK_MENU,
            MacWinKey => VK_LWIN,
            _ => (ushort)0,
        };
        return vk != 0;
    }

    /// Modifier bits from the client: 1 Cmd, 2 Shift, 4 Option, 8 Control, 16 Win.
    public static IEnumerable<ushort> ModifierVks(ushort mods)
    {
        if ((mods & (1 | 8)) != 0) yield return VK_CONTROL;
        if ((mods & 4) != 0) yield return VK_MENU;
        if ((mods & 2) != 0) yield return VK_SHIFT;
        if ((mods & 16) != 0) yield return VK_LWIN;
    }

    /// Keys that need KEYEVENTF_EXTENDEDKEY.
    public static bool IsExtended(ushort vk) => vk is
        0x21 or 0x22 or 0x23 or 0x24 or 0x25 or 0x26 or 0x27 or 0x28 // PgUp PgDn End Home arrows
        or 0x2D or 0x2E                                               // Insert Delete
        or 0xA3 or 0xA5 or 0x5B or 0x5C;                              // RCtrl RAlt LWin RWin

    public static string Name(ushort vk) => vk switch
    {
        0x08 => "Backspace", 0x09 => "Tab", 0x0D => "Enter", 0x14 => "CapsLock", 0x1B => "Esc", 0x20 => "Space",
        0x21 => "PgUp", 0x22 => "PgDn", 0x23 => "End", 0x24 => "Home",
        0x25 => "Left", 0x26 => "Up", 0x27 => "Right", 0x28 => "Down", 0x2D => "Insert", 0x2E => "Delete",
        0x5B => "LWin", 0xA0 => "LShift", 0xA2 => "LCtrl", 0xA4 => "LAlt",
        >= 0x30 and <= 0x39 => ((char)vk).ToString(),
        >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        _ => $"0x{vk:X2}",
    };
}

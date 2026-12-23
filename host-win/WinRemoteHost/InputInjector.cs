using System.IO;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using static WinRemote.Win32;

namespace WinRemote;

/// Turns client input messages into SendInput calls (plan 1.4).
///
/// Coordinates: normalized positions map onto the streamed monitor (StreamedMonitor),
/// then onto 0..65535 across the virtual desktop. Relative moves are applied as
/// absolute = cursor + delta, clamped to that monitor, so Windows' "Enhance
/// pointer precision" doesn't stack on the client's own acceleration.
///
/// Keys: Mac keycodes from the client map to virtual keys (KeyMap). Modifier
/// bits: 1 (Cmd) and 8 (Control) -> Ctrl, 4 (Option) -> Alt, 2 -> Shift,
/// 16 -> Win. A modifier keycode sent on its own (55/56/58/59/0xF0) is held
/// until its key-up, so Alt+Tab with a latched Alt works.
///
/// Everything this injector presses is tracked and released by ReleaseAll(),
/// which runs when the client disconnects.
///
/// Dry-run mode logs each INPUT record instead of sending it. Logs never carry
/// typed text in live mode (only counts).
sealed class InputInjector : IDisposable
{
    readonly Action<string> _log;
    readonly bool _dryRun;
    readonly double _scrollFactor;     // wheel units per client scroll point
    readonly double _pointerScale;     // pixels per client point for relative moves
    readonly object _lock = new();

    readonly HashSet<ushort> _heldKeys = new();  // VKs we pressed and haven't released
    bool _leftDown, _rightDown;
    double _accWheel, _accHWheel;
    int _x, _y;   // last position we set, in desktop pixels
    bool _haveCursor;
    bool _warnedBlocked;

    // Momentum after a phased scroll ends (Windows has no injectable phase).
    Timer? _momentum;
    double _velX, _velY;               // client points per second
    long _lastScrollTicks;
    long _momentumStart;

    public InputInjector(bool dryRun, double scrollFactor, double pointerScale, Action<string> log)
    {
        _dryRun = dryRun;
        _scrollFactor = scrollFactor;
        _pointerScale = pointerScale;
        _log = log;
    }

    public void Handle(MessageType type, byte[] p)
    {
        lock (_lock)
        {
            switch (type)
            {
                case MessageType.MouseMove:
                    if (p.Length >= 8) MoveNormalized(F32(p, 0), F32(p, 4), "move");
                    break;
                case MessageType.MouseDown:
                case MessageType.MouseUp:
                    {
                        bool down = type == MessageType.MouseDown;
                        bool right = p.Length > 0 && p[0] == 1;
                        if (p.Length >= 9) MoveNormalized(F32(p, 1), F32(p, 5), down ? "down-at" : "up-at");
                        Button(right, down);
                        break;
                    }
                case MessageType.MouseMoveRel:
                    if (p.Length >= 8) MoveRelative(F32(p, 0), F32(p, 4));
                    break;
                case MessageType.Scroll:
                    if (p.Length >= 8) { StopMomentum(); Wheel(F32(p, 0), F32(p, 4), 0); }
                    break;
                case MessageType.ScrollPhased:
                    if (p.Length >= 9) ScrollPhased(F32(p, 0), F32(p, 4), p[8], p.Length >= 10 ? p[9] : (byte)0);
                    break;
                case MessageType.Key:
                    if (p.Length >= 5)
                        Key(p[0] == 1, BinaryPrimitives.ReadUInt16BigEndian(p.AsSpan(1)),
                            BinaryPrimitives.ReadUInt16BigEndian(p.AsSpan(3)));
                    break;
                case MessageType.Text:
                    TypeText(Encoding.UTF8.GetString(p));
                    break;
            }
        }
    }

    static float F32(byte[] p, int o) => BinaryPrimitives.ReadSingleBigEndian(p.AsSpan(o));

    // MARK: mouse

    void MoveNormalized(float nx, float ny, string what)
    {
        var m = StreamedMonitor.Rect;
        int x = m.Left + (int)Math.Round(Math.Clamp(nx, 0f, 1f) * (m.Width - 1));
        int y = m.Top + (int)Math.Round(Math.Clamp(ny, 0f, 1f) * (m.Height - 1));
        MoveTo(x, y, what);
    }

    void MoveRelative(float dx, float dy)
    {
        var m = StreamedMonitor.Rect;
        int cx = _x, cy = _y;
        if (!_dryRun && GetCursorPos(out var cp)) { cx = cp.X; cy = cp.Y; }
        else if (!_haveCursor) { cx = m.Left + m.Width / 2; cy = m.Top + m.Height / 2; }
        int x = Math.Clamp(cx + (int)Math.Round(dx * _pointerScale), m.Left, m.Right - 1);
        int y = Math.Clamp(cy + (int)Math.Round(dy * _pointerScale), m.Top, m.Bottom - 1);
        MoveTo(x, y, "move-rel");
    }

    void MoveTo(int x, int y, string what)
    {
        _x = x; _y = y; _haveCursor = true;
        var v = VirtualScreen();
        int ax = (int)Math.Round((x - v.Left) * 65535.0 / Math.Max(1, v.Width - 1));
        int ay = (int)Math.Round((y - v.Top) * 65535.0 / Math.Max(1, v.Height - 1));
        Send(Mouse(ax, ay, 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK),
             $"{what} -> pixel ({x},{y}) abs ({ax},{ay})");
    }

    void Button(bool right, bool down)
    {
        uint flag = right ? (down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP)
                          : (down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP);
        if (right) _rightDown = down; else _leftDown = down;
        Send(Mouse(0, 0, 0, flag), $"{(right ? "right" : "left")} {(down ? "down" : "up")}");
    }

    // MARK: scroll

    void ScrollPhased(float dx, float dy, byte phase, byte modifiers)
    {
        long now = Stopwatch.GetTimestamp();
        if (phase == 1) StopMomentum();
        if (phase is 1 or 2)
        {
            double dt = _lastScrollTicks == 0 ? 0 : (now - _lastScrollTicks) / (double)Stopwatch.Frequency;
            if (dt > 0 && dt < 0.1)
            {
                // Smoothed velocity of the finger, for the momentum tail.
                _velX = 0.6 * (dx / dt) + 0.4 * _velX;
                _velY = 0.6 * (dy / dt) + 0.4 * _velY;
            }
            else { _velX = 0; _velY = 0; }
            _lastScrollTicks = now;
            Wheel(dx, dy, modifiers);
        }
        else if (phase == 4)
        {
            Wheel(dx, dy, modifiers);
            bool recent = (now - _lastScrollTicks) / (double)Stopwatch.Frequency < 0.08;
            _lastScrollTicks = 0;
            // A pinch (modifier held) never coasts: momentum zoom feels broken.
            if (recent && modifiers == 0 && Math.Max(Math.Abs(_velX), Math.Abs(_velY)) > 150) StartMomentum();
        }
    }

    void StartMomentum()
    {
        _momentumStart = Stopwatch.GetTimestamp();
        Log($"momentum start v=({_velX:0},{_velY:0}) pt/s");
        _momentum ??= new Timer(_ => MomentumTick(), null, Timeout.Infinite, Timeout.Infinite);
        _momentum.Change(16, 16);
    }

    void MomentumTick()
    {
        lock (_lock)
        {
            const double tau = 0.18, duration = 0.4, dt = 0.016;
            double t = (Stopwatch.GetTimestamp() - _momentumStart) / (double)Stopwatch.Frequency;
            double k = Math.Exp(-t / tau);
            if (t > duration || Math.Max(Math.Abs(_velX), Math.Abs(_velY)) * k < 20) { StopMomentum(); return; }
            Wheel((float)(_velX * k * dt), (float)(_velY * k * dt), 0);
        }
    }

    void StopMomentum()
    {
        _momentum?.Change(Timeout.Infinite, Timeout.Infinite);
        _velX = _velY = 0;
    }

    /// Positive dy scrolls content as on macOS (natural direction from the
    /// client), which is a positive WHEEL delta; horizontal is mirrored.
    void Wheel(float dx, float dy, byte modifiers)
    {
        _accWheel += dy * _scrollFactor;
        _accHWheel += -dx * _scrollFactor;
        int wy = (int)Math.Truncate(_accWheel), wx = (int)Math.Truncate(_accHWheel);
        _accWheel -= wy; _accHWheel -= wx;
        if (wy == 0 && wx == 0) return;
        var autoMods = PressModifiers(modifiers);   // pinch = Cmd+scroll -> Ctrl+wheel (zoom)
        if (wy != 0) Send(Mouse(0, 0, unchecked((uint)wy), MOUSEEVENTF_WHEEL), $"wheel {wy}{ModNote(modifiers)}");
        if (wx != 0) Send(Mouse(0, 0, unchecked((uint)wx), MOUSEEVENTF_HWHEEL), $"hwheel {wx}{ModNote(modifiers)}");
        ReleaseAuto(autoMods);
    }

    static string ModNote(ushort mods) => mods == 0 ? "" : $" with modifiers {mods}";

    // MARK: keys

    void Key(bool down, ushort macCode, ushort mods)
    {
        if (KeyMap.IsModifierKeycode(macCode, out var modVk))
        {
            // A modifier on its own: held until its key-up (latching).
            if (down) KeyDown(modVk, $"mac {macCode} (held modifier)");
            else KeyUp(modVk, $"mac {macCode} (held modifier)");
            return;
        }
        if (!KeyMap.TryGetVk(macCode, out var vk))
        {
            Log($"key: no Windows mapping for mac keycode {macCode}; ignored");
            return;
        }
        if (down && vk == VK_DELETE && IsCtrlAlt(mods) && SecureAttention is { } sas)
        {
            // Ctrl+Alt+Del can't be injected (Windows ignores it from SendInput);
            // it goes to the service's SendSAS instead, and nothing is pressed.
            _sasSwallowed = true;
            Log(sas() ? "Ctrl+Alt+Del: Secure Attention Sequence requested" : "Ctrl+Alt+Del: no secure-desktop service to send it");
            return;
        }
        if (!down && vk == VK_DELETE && _sasSwallowed) { _sasSwallowed = false; return; }
        if (down)
        {
            var auto = PressModifiers(mods);
            KeyDown(vk, $"mac {macCode}{ModNote(mods)}");
            _pendingAuto[vk] = auto;
        }
        else
        {
            KeyUp(vk, $"mac {macCode}");
            if (_pendingAuto.Remove(vk, out var auto)) ReleaseAuto(auto);
        }
    }

    readonly Dictionary<ushort, List<ushort>> _pendingAuto = new();

    const ushort VK_DELETE = 0x2E;
    bool _sasSwallowed;

    /// Ctrl+Alt+Del handler (SendSAS through the service). Returns false if
    /// it couldn't be sent. Null: the keys are injected like any other.
    public Func<bool>? SecureAttention { get; set; }

    /// Ctrl and Alt both down, from the message's modifier bits (1 Cmd or 8
    /// Control = Ctrl, 4 Option = Alt) or from latched modifier keys.
    internal bool IsCtrlAlt(ushort mods)
    {
        bool ctrl = (mods & (1 | 8)) != 0 || _heldKeys.Contains(0xA2) || _heldKeys.Contains(0xA3) || _heldKeys.Contains(0x11);
        bool alt = (mods & 4) != 0 || _heldKeys.Contains(0xA4) || _heldKeys.Contains(0xA5) || _heldKeys.Contains(0x12);
        return ctrl && alt;
    }

    /// Presses the modifiers in `mods` that aren't already held; returns them.
    List<ushort> PressModifiers(ushort mods)
    {
        var pressed = new List<ushort>();
        foreach (var vk in KeyMap.ModifierVks(mods))
        {
            if (_heldKeys.Contains(vk) || pressed.Contains(vk)) continue;
            KeyDown(vk, "modifier");
            pressed.Add(vk);
        }
        return pressed;
    }

    void ReleaseAuto(List<ushort> pressed)
    {
        for (int i = pressed.Count - 1; i >= 0; i--) KeyUp(pressed[i], "modifier");
    }

    void KeyDown(ushort vk, string why)
    {
        _heldKeys.Add(vk);
        Send(Keyboard(vk, false), $"key down {KeyMap.Name(vk)} (vk 0x{vk:X2}) {why}");
    }

    void KeyUp(ushort vk, string why)
    {
        _heldKeys.Remove(vk);
        Send(Keyboard(vk, true), $"key up {KeyMap.Name(vk)} (vk 0x{vk:X2}) {why}");
    }

    /// Type printable ASCII as real virtual keys (with Shift when needed)
    /// instead of VK_PACKET Unicode events. The secure-desktop helper turns
    /// this on: the sign-in and PIN fields are the place a Unicode packet is
    /// most likely to be ignored. Anything else still goes as Unicode.
    public bool TypeAsciiAsKeys { get; set; }

    void TypeText(string text)
    {
        var inputs = new List<INPUT>();
        foreach (var ch in text)
        {
            if (ch == '\n' || ch == '\r')
            {
                if (ch == '\r') continue;
                inputs.Add(Keyboard(KeyMap.VK_RETURN, false));
                inputs.Add(Keyboard(KeyMap.VK_RETURN, true));
                continue;
            }
            if (TypeAsciiAsKeys && ch is >= ' ' and <= '~')
            {
                short scan = VkKeyScanW(ch);
                int shiftState = (scan >> 8) & 0xFF;
                if (scan != -1 && shiftState is 0 or 1)
                {
                    ushort vk = (ushort)(scan & 0xFF);
                    if (shiftState == 1) inputs.Add(Keyboard(KeyMap.VK_SHIFT, false));
                    inputs.Add(Keyboard(vk, false));
                    inputs.Add(Keyboard(vk, true));
                    if (shiftState == 1) inputs.Add(Keyboard(KeyMap.VK_SHIFT, true));
                    continue;
                }
            }
            // One UTF-16 unit per event, so surrogate pairs (emoji) go through intact.
            inputs.Add(new INPUT { type = INPUT_KEYBOARD, ki = new KEYBDINPUT { wScan = ch, dwFlags = KEYEVENTF_UNICODE, dwExtraInfo = ExtraInfoTag } });
            inputs.Add(new INPUT { type = INPUT_KEYBOARD, ki = new KEYBDINPUT { wScan = ch, dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP, dwExtraInfo = ExtraInfoTag } });
        }
        string detail = _dryRun
            ? $"text {text.Length} UTF-16 units: " + string.Join(" ", text.Select(c => $"U+{(int)c:X4}"))
            : $"text {text.Length} UTF-16 units";
        SendMany(inputs.ToArray(), detail);
    }

    // MARK: release

    /// Releases every key and button this injector is holding. Called when the
    /// client disconnects, so a dropped connection mid-drag or mid-Alt+Tab
    /// can't leave the PC with a stuck button or modifier.
    public void ReleaseAll()
    {
        lock (_lock)
        {
            StopMomentum();
            if (_leftDown) Button(false, false);
            if (_rightDown) Button(true, false);
            foreach (var vk in _heldKeys.ToArray()) KeyUp(vk, "release-all");
            _pendingAuto.Clear();
            Log("released all held keys and buttons");
        }
    }

    // MARK: SendInput

    static INPUT Mouse(int dx, int dy, uint data, uint flags) => new()
    {
        type = INPUT_MOUSE,
        mi = new MOUSEINPUT { dx = dx, dy = dy, mouseData = data, dwFlags = flags, dwExtraInfo = ExtraInfoTag },
    };

    static INPUT Keyboard(ushort vk, bool up)
    {
        uint flags = up ? KEYEVENTF_KEYUP : 0;
        if (KeyMap.IsExtended(vk)) flags |= KEYEVENTF_EXTENDEDKEY;
        return new INPUT
        {
            type = INPUT_KEYBOARD,
            ki = new KEYBDINPUT { wVk = vk, wScan = (ushort)MapVirtualKeyW(vk, 0), dwFlags = flags, dwExtraInfo = ExtraInfoTag },
        };
    }

    void Send(INPUT input, string detail) => SendMany([input], detail);

    void SendMany(INPUT[] inputs, string detail)
    {
        if (_dryRun)
        {
            Log($"[dry-run] {detail} ({inputs.Length} INPUT{(inputs.Length == 1 ? "" : "s")})");
            return;
        }
        uint sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());
        if (sent != inputs.Length && !_warnedBlocked)
        {
            _warnedBlocked = true;
            Log($"SendInput delivered {sent}/{inputs.Length} (error {Marshal.GetLastPInvokeError()}): " +
                "the foreground window is probably elevated or the desktop is locked");
        }
        if (Verbose) Log(detail);
    }

    /// Live mode logs every injected event only when asked (--input-log); it
    /// never logs typed characters.
    public bool Verbose { get; set; }

    void Log(string s) => _log($"input: {s}");

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern short VkKeyScanW(char ch);

    public void Dispose()
    {
        ReleaseAll();
        _momentum?.Dispose();
    }
}

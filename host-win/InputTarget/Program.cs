// InputTarget: a test window for the M2 input checks. It logs every keyboard,
// mouse and focus event it receives (and whether the event carries the host's
// injection tag) to a file, and writes its controls' screen rectangles so a
// scripted client can aim at them. It saves nothing anywhere else; close it
// by PID when done.
//
// Usage: InputTarget --log <file> --rects <file>

using System.Runtime.InteropServices;
using System.Text;

string logPath = "", rectPath = "";
for (int i = 0; i < args.Length; i++)
{
    if (args[i] == "--log") logPath = args[++i];
    else if (args[i] == "--rects") rectPath = args[++i];
}
ApplicationConfiguration.Initialize();
var log = new StreamWriter(logPath, false, Encoding.UTF8) { AutoFlush = true };
void L(string s) => log.WriteLine($"{DateTime.Now:HH:mm:ss.fff} {s}");

var form = new Form
{
    Text = "MRW2 input target (test window)", StartPosition = FormStartPosition.Manual,
    Location = new Point(120, 160), Size = new Size(720, 460), TopMost = true, BackColor = Color.FromArgb(30, 34, 46),
};
var box = new TextBox { Name = "testText", Multiline = true, ScrollBars = ScrollBars.Vertical, Location = new Point(16, 16),
    Size = new Size(670, 180), Font = new Font("Segoe UI", 16), AccessibleName = "test text" };
var button = new Button { Name = "testButton", Text = "Test button", Location = new Point(16, 210), Size = new Size(200, 44),
    Font = new Font("Segoe UI", 12), BackColor = Color.LightGray, AccessibleName = "test button" };
var list = new ListBox { Name = "testList", Location = new Point(240, 210), Size = new Size(446, 190), Font = new Font("Segoe UI", 12) };
for (int i = 1; i <= 300; i++) list.Items.Add($"row {i}");
form.Controls.AddRange([box, button, list]);
box.GotFocus += (_, _) => L("focus -> test text box");
button.GotFocus += (_, _) => L("focus -> test button");
list.GotFocus += (_, _) => L("focus -> test list");
button.Click += (_, _) => L("button clicked");


Application.AddMessageFilter(new Filter(L));
form.Shown += (_, _) =>
{
    var sb = new StringBuilder();
    foreach (Control c in new Control[] { box, button, list })
    {
        var r = c.RectangleToScreen(c.ClientRectangle);
        sb.AppendLine($"{c.Name} {r.Left} {r.Top} {r.Right} {r.Bottom}");
    }
    File.WriteAllText(rectPath, sb.ToString());
    L($"shown; pid {Environment.ProcessId}");
};
var timer = new System.Windows.Forms.Timer { Interval = 250 };
int lastTop = -1;
timer.Tick += (_, _) => { if (list.TopIndex != lastTop) { lastTop = list.TopIndex; L($"list top row {lastTop + 1}"); } };
timer.Start();
form.FormClosed += (_, _) => { L($"text box content: \"{box.Text.Replace("\r\n", "\\n")}\""); log.Dispose(); };
Application.Run(form);



sealed class Filter(Action<string> log) : IMessageFilter
{
    [DllImport("user32.dll")] static extern IntPtr GetMessageExtraInfo();
    static readonly IntPtr Tag = 0x4D525732;
    int moves;

    public bool PreFilterMessage(ref Message m)
    {
        string? what = m.Msg switch
        {
            0x0100 => $"WM_KEYDOWN vk=0x{(int)m.WParam:X2}",
            0x0101 => $"WM_KEYUP vk=0x{(int)m.WParam:X2}",
            0x0104 => $"WM_SYSKEYDOWN vk=0x{(int)m.WParam:X2}",
            0x0105 => $"WM_SYSKEYUP vk=0x{(int)m.WParam:X2}",
            0x0102 => $"WM_CHAR U+{(int)m.WParam:X4}",
            0x0201 => $"WM_LBUTTONDOWN at {Pt(m.LParam)}",
            0x0202 => $"WM_LBUTTONUP at {Pt(m.LParam)}",
            0x0204 => $"WM_RBUTTONDOWN at {Pt(m.LParam)}",
            0x0205 => $"WM_RBUTTONUP at {Pt(m.LParam)}",
            0x020A => $"WM_MOUSEWHEEL delta={(short)((long)m.WParam >> 16)} keys=0x{(long)m.WParam & 0xFFFF:X}",
            0x020E => $"WM_MOUSEHWHEEL delta={(short)((long)m.WParam >> 16)} keys=0x{(long)m.WParam & 0xFFFF:X}",
            _ => null,
        };
        if (m.Msg == 0x0200 && ++moves % 10 == 1) what = $"WM_MOUSEMOVE #{moves} at {Pt(m.LParam)} (client coords)";
        if (what is not null)
        {
            bool ours = GetMessageExtraInfo() == Tag;
            log($"{what}{(ours ? " [injected by host]" : " [NOT from host]")}");
        }
        return false;
    }

    static string Pt(IntPtr lp) => $"({(short)((long)lp & 0xFFFF)},{(short)(((long)lp >> 16) & 0xFFFF)})";
}

// WinRemoteTray: runs WinRemoteHost in the background with a tray icon.
//
// - Starts WinRemoteHost.exe (same folder) with any arguments given here plus
//   --quit-on-stdin-eof, hidden, and appends its output to
//   %LOCALAPPDATA%\WinRemoteHost\logs\host.log (rolled to host.1.log at 5 MB).
// - Restarts it after a crash: 1, 2, 4 ... 30 s apart, reset after a minute up.
// - Menu: status, Show pairing QR, Open log folder, Quit. Quit closes the host's
//   standard input so it stops cleanly and releases any held keys.
// - One tray per user session (a named mutex); a second start exits at once.
//
// install.ps1 starts this at logon as the signed-in user, never elevated.

using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Windows.Forms;
using WinRemote;

namespace WinRemoteTray;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        using var single = new Mutex(true, @"Local\WinRemoteTray", out bool first);
        if (!first) return 0;
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using var app = new TrayApp(args);
        Application.Run(app);
        return 0;
    }
}

sealed class TrayApp : ApplicationContext
{
    const long MaxLogBytes = 5 * 1024 * 1024;

    readonly string[] _hostArgs;
    readonly int _port = ProtocolConstants.DefaultPort;
    readonly string? _pairHost;
    readonly string _hostExe = Path.Combine(AppContext.BaseDirectory, "WinRemoteHost.exe");
    readonly string _logDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinRemoteHost", "logs");
    readonly NotifyIcon _icon;
    readonly ToolStripMenuItem _status;
    readonly SynchronizationContext _ui;
    readonly object _logLock = new();
    StreamWriter? _log;
    Process? _child;
    bool _quitting;
    int _failures;
    DateTime _startedAt;
    System.Threading.Timer? _restartTimer;
    QrForm? _qr;

    public TrayApp(string[] args)
    {
        _hostArgs = args;
        for (int i = 0; i + 1 < args.Length; i++)
        {
            if (args[i] == "--port" && int.TryParse(args[i + 1], out var p)) _port = p;
            if (args[i] == "--pair-host") _pairHost = args[i + 1];
        }
        _ui = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();
        OpenLog();

        _status = new ToolStripMenuItem("WinRemoteHost: starting") { Enabled = false };
        var menu = new ContextMenuStrip();
        menu.Items.Add(_status);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Show pairing QR", null, (_, _) => ShowQr());
        menu.Items.Add("Open log folder", null, (_, _) => OpenLogFolder());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Quit", null, (_, _) => Quit());

        Icon icon;
        try { icon = Icon.ExtractAssociatedIcon(Environment.ProcessPath ?? _hostExe) ?? SystemIcons.Application; }
        catch { icon = SystemIcons.Application; }
        _icon = new NotifyIcon { Icon = icon, Text = "WinRemoteHost", ContextMenuStrip = menu, Visible = true };
        _icon.DoubleClick += (_, _) => ShowQr();

        TrayLog($"tray started, pid {Environment.ProcessId}");
        StartChild();
    }

    // MARK: host process

    void StartChild()
    {
        if (_quitting) return;
        try
        {
            var psi = new ProcessStartInfo(_hostExe)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                WorkingDirectory = AppContext.BaseDirectory,
            };
            foreach (var a in _hostArgs) psi.ArgumentList.Add(a);
            psi.ArgumentList.Add("--quit-on-stdin-eof");
            var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
            p.OutputDataReceived += (_, e) => { if (e.Data is not null) Write(e.Data); };
            p.ErrorDataReceived += (_, e) => { if (e.Data is not null) Write("stderr: " + e.Data); };
            p.Exited += (_, _) => _ui.Post(_ => OnChildExited(p), null);
            p.Start();
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            _child = p;
            _startedAt = DateTime.UtcNow;
            TrayLog($"host started, pid {p.Id}");
            SetStatus("running");
        }
        catch (Exception e)
        {
            TrayLog($"could not start the host: {e.Message}");
            ScheduleRestart();
        }
    }

    void OnChildExited(Process p)
    {
        if (!ReferenceEquals(p, _child)) return;
        int code;
        try { code = p.ExitCode; } catch { code = -1; }
        double up = (DateTime.UtcNow - _startedAt).TotalSeconds;
        p.Dispose();
        _child = null;
        if (_quitting) return;
        if (code == 64)
        {
            TrayLog("host exited: bad options (code 64); not restarting. Check the task's arguments.");
            SetStatus("stopped (bad options, see log)");
            return;
        }
        if (up > 60) _failures = 0;
        TrayLog($"host exited with code {code} after {up:0} s");
        ScheduleRestart();
    }

    void ScheduleRestart()
    {
        _failures++;
        int delay = Math.Min(30, 1 << Math.Min(5, _failures - 1));
        TrayLog($"restarting the host in {delay} s");
        SetStatus($"restarting in {delay} s");
        _restartTimer?.Dispose();
        _restartTimer = new System.Threading.Timer(_ => _ui.Post(_ => StartChild(), null), null, delay * 1000, Timeout.Infinite);
    }

    void Quit()
    {
        _quitting = true;
        _restartTimer?.Dispose();
        var p = _child;
        if (p is not null)
        {
            try
            {
                if (!p.HasExited)
                {
                    p.StandardInput.Close();   // the host stops cleanly on EOF
                    if (!p.WaitForExit(5000))
                    {
                        TrayLog("host did not stop within 5 s; ending it");
                        p.Kill();
                        p.WaitForExit(2000);
                    }
                }
            }
            catch (Exception e) { TrayLog($"stopping the host: {e.Message}"); }
        }
        TrayLog("quit from the tray menu");
        _qr?.Close();
        _icon.Visible = false;
        ExitThread();
    }

    // MARK: menu actions

    void ShowQr()
    {
        if (_qr is { IsDisposed: false }) { _qr.Activate(); return; }
        try
        {
            using var id = Identity.LoadOrCreate(false, TrayLog);
            var host = _pairHost ?? Environment.MachineName.ToLowerInvariant();
            var link = new PairingLink(host, _port, id.Key, id.Pin).ToString();
            using var gen = new QRCoder.QRCodeGenerator();
            using var data = gen.CreateQrCode(link, QRCoder.QRCodeGenerator.ECCLevel.M);
            _qr = new QrForm(new QRCoder.PngByteQRCode(data).GetGraphic(8), $"{host}:{_port}");
            _qr.Show();
            TrayLog("pairing QR shown");   // never the link itself
        }
        catch (Exception e)
        {
            TrayLog($"pairing QR failed: {e.Message}");
            MessageBox.Show($"Couldn't read this PC's pairing key: {e.Message}", "WinRemoteHost",
                MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    void OpenLogFolder()
    {
        try { Process.Start(new ProcessStartInfo("explorer.exe", _logDir) { UseShellExecute = true }); }
        catch (Exception e) { TrayLog($"opening the log folder: {e.Message}"); }
    }

    void SetStatus(string s) => _ui.Post(_ => { _status.Text = $"WinRemoteHost: {s}"; _icon.Text = $"WinRemoteHost: {s}"; }, null);

    // MARK: log

    void OpenLog()
    {
        try
        {
            Directory.CreateDirectory(_logDir);
            var path = Path.Combine(_logDir, "host.log");
            if (File.Exists(path) && new FileInfo(path).Length > MaxLogBytes)
                File.Move(path, Path.Combine(_logDir, "host.1.log"), overwrite: true);
            _log = new StreamWriter(new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) { AutoFlush = true };
        }
        catch { _log = null; }   // logging is best effort
    }

    void Write(string line)
    {
        lock (_logLock)
        {
            try { _log?.WriteLine(line); } catch { }
        }
    }

    void TrayLog(string msg) => Write($"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} [tray] {msg}");

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _restartTimer?.Dispose();
            _icon.Dispose();
            lock (_logLock) { _log?.Dispose(); _log = null; }
        }
        base.Dispose(disposing);
    }
}

/// The pairing QR, closed after three minutes so the key isn't left on screen.
sealed class QrForm : Form
{
    public QrForm(byte[] png, string where)
    {
        Text = $"Pair an iPhone or iPad with {where}";
        AutoScaleDimensions = new SizeF(96F, 96F);
        AutoScaleMode = AutoScaleMode.Dpi;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        TopMost = true;
        BackColor = Color.White;
        ClientSize = new Size(400, 500);

        var img = Image.FromStream(new MemoryStream(png));
        var pic = new PictureBox { Image = img, SizeMode = PictureBoxSizeMode.Zoom, Dock = DockStyle.Top, Height = 360 };
        var text = new Label
        {
            Text = "In the app, tap Scan pairing QR and point the camera here.\n\n" +
                   "Anyone who can see this code can pair with this PC. It closes by itself in 3 minutes.",
            Dock = DockStyle.Fill, Padding = new Padding(16, 8, 16, 8), ForeColor = Color.Black,
        };
        var close = new Button { Text = "Close", Dock = DockStyle.Bottom, Height = 40 };
        close.Click += (_, _) => Close();
        // Docking runs from the last control added, so: fill, then bottom, then top.
        Controls.Add(text);
        Controls.Add(close);
        Controls.Add(pic);
        AcceptButton = close;
        CancelButton = close;

        var timer = new System.Windows.Forms.Timer { Interval = 180_000 };
        timer.Tick += (_, _) => Close();
        timer.Start();
        FormClosed += (_, _) => { timer.Dispose(); pic.Image = null; img.Dispose(); };
    }
}

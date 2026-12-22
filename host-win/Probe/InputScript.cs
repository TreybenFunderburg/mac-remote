using System.Buffers.Binary;
using System.Globalization;
using System.Text;
using WinRemote;

/// Scripted input for the probe. One command per line; coordinates are pixels
/// of the streamed display (converted to the normalized 0..1 the protocol uses).
///   wait <ms>
///   move <x> <y>                    mouseMove
///   click left|right <x> <y>        positioned mouseDown + mouseUp
///   down|up left|right [<x> <y>]    mouseDown / mouseUp (no position = at cursor)
///   rel <dx> <dy>                   mouseMoveRel (points)
///   scroll <dx> <dy>                scroll
///   phased <dx> <dy> <phase> [mods] scrollPhased (phase 1 began, 2 changed, 4 ended)
///   key <maccode> [mods]            key down + up (mods: 1 Cmd 2 Shift 4 Opt 8 Ctrl 16 Win)
///   keydown|keyup <maccode> [mods]
///   text <rest of line>             text (\n = newline)
///   snap <name>                     write the current picture (see Program.cs)
///   # comment
static class InputScript
{
    public static async Task RunAsync(string[] lines, int width, int height,
        Func<MessageType, byte[], Task> send, Action<string> snap)
    {
        static float F(string s) => float.Parse(s, CultureInfo.InvariantCulture);
        byte[] Norm(string xs, string ys)
        {
            var b = new byte[8];
            BinaryPrimitives.WriteSingleBigEndian(b, F(xs) / Math.Max(1, width - 1));
            BinaryPrimitives.WriteSingleBigEndian(b.AsSpan(4), F(ys) / Math.Max(1, height - 1));
            return b;
        }
        static byte[] Pair(string a, string b)
        {
            var o = new byte[8];
            BinaryPrimitives.WriteSingleBigEndian(o, F(a));
            BinaryPrimitives.WriteSingleBigEndian(o.AsSpan(4), F(b));
            return o;
        }
        static byte[] Key(bool down, string code, string mods)
        {
            var o = new byte[5];
            o[0] = (byte)(down ? 1 : 0);
            BinaryPrimitives.WriteUInt16BigEndian(o.AsSpan(1), ushort.Parse(code));
            BinaryPrimitives.WriteUInt16BigEndian(o.AsSpan(3), ushort.Parse(mods));
            return o;
        }

        foreach (var raw in lines)
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith('#')) continue;
            var a = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            Console.WriteLine($"{DateTime.Now:HH:mm:ss.fff} > {(a[0] == "text" ? $"text ({line.Length - 5} chars)" : line)}");
            switch (a[0])
            {
                case "wait": await Task.Delay(int.Parse(a[1])); break;
                case "move": await send(MessageType.MouseMove, Norm(a[1], a[2])); break;
                case "click":
                    {
                        byte btn = (byte)(a[1] == "right" ? 1 : 0);
                        var pos = Norm(a[2], a[3]);
                        await send(MessageType.MouseDown, [btn, .. pos]);
                        await Task.Delay(40);
                        await send(MessageType.MouseUp, [btn, .. pos]);
                        break;
                    }
                case "down":
                case "up":
                    {
                        byte btn = (byte)(a[1] == "right" ? 1 : 0);
                        byte[] payload = a.Length >= 4 ? [btn, .. Norm(a[2], a[3])] : [btn];
                        await send(a[0] == "down" ? MessageType.MouseDown : MessageType.MouseUp, payload);
                        break;
                    }
                case "rel": await send(MessageType.MouseMoveRel, Pair(a[1], a[2])); break;
                case "scroll": await send(MessageType.Scroll, Pair(a[1], a[2])); break;
                case "phased":
                    await send(MessageType.ScrollPhased, [.. Pair(a[1], a[2]), byte.Parse(a[3]), (byte)(a.Length > 4 ? byte.Parse(a[4]) : 0)]);
                    break;
                case "key":
                    await send(MessageType.Key, Key(true, a[1], a.Length > 2 ? a[2] : "0"));
                    await Task.Delay(30);
                    await send(MessageType.Key, Key(false, a[1], a.Length > 2 ? a[2] : "0"));
                    break;
                case "keydown": await send(MessageType.Key, Key(true, a[1], a.Length > 2 ? a[2] : "0")); break;
                case "keyup": await send(MessageType.Key, Key(false, a[1], a.Length > 2 ? a[2] : "0")); break;
                case "text":
                    await send(MessageType.Text, Encoding.UTF8.GetBytes(line[5..].Replace("\\n", "\n")));
                    break;
                case "snap": snap(a[1]); break;
                default: Console.WriteLine($"unknown command: {a[0]}"); break;
            }
        }
    }
}

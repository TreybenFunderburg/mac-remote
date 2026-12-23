// Files (0x78-0x7F) wire details shared by the host and the tests. The Swift
// side is client/Sources/Files/FilesWire.swift: keep them equal.
//
// Requests (FilesRequest, JSON): {"id": "<1..64 printable ASCII>", "op": "...", ...}.
// Paths never travel as absolute paths: a request names a root id from the
// `roots` reply and a relative path inside it, "/"-separated ("" = the root).
// The host checks every component and never follows a link (symlink,
// junction, WSL symlink) on the way down.
//
// Ops: roots, list, search (matches stream as FilesProgress), cancel, thumb,
// mkdir, rename, delete, download, close, uploadBegin, uploadFinish,
// uploadCancel, locate (the WSL path and "Look at this file" message for a
// file already on the PC), screenshot, clipboardGet.
//
// Chunks (FilesUpload, FilesData) are binary:
//   [u32 big-endian header length][header JSON (UTF-8)][raw bytes]
// Upload header: {"up": "<token>", "offset": n}. Download header:
// {"dl": "<id>", "offset": n, "eof": bool}. A chunk carries at most
// MaxChunk bytes; files of any size move as many chunks (no file size cap).
//
// Flow control: the phone pulls downloads (FilesRead {dl, offset, length})
// with a few reads outstanding, and sends upload chunks only while
// (sent - acknowledged) <= a small window; the host acknowledges every stored
// chunk with FilesProgress {up, have}. Neither side ever holds a whole file.
// Resume: an upload token names a staged part file that survives
// reconnects (uploadBegin answers how much is already stored); a download
// resumes from the phone's own partial file after a fresh `download` whose
// size and mtime still match.
//
// Face ID: `delete` and an overwriting `uploadFinish` first answer
// {needsConfirm: true, nonce, summary}; the phone repeats the request with
// "nonce" and "proof" = ConfirmProof over (id, action, params), where action
// is "files.delete" (params root, path) or "files.overwrite" (params root,
// path, up).

using System.Buffers.Binary;
using System.Text;
using System.Text.Json;

namespace WinRemote;

public static class FilesWire
{
    /// The largest chunk either side sends or accepts (bytes of file data).
    public const int MaxChunk = 1024 * 1024;
    /// A chunk's JSON header is small; anything bigger is refused.
    public const int MaxHeader = 4096;

    public const string DeleteAction = "files.delete";
    public const string OverwriteAction = "files.overwrite";

    /// [u32 header length][header][data].
    public static byte[] EncodeChunk(object header, ReadOnlySpan<byte> data)
    {
        var h = JsonSerializer.SerializeToUtf8Bytes(header);
        var buf = new byte[4 + h.Length + data.Length];
        BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)h.Length);
        h.CopyTo(buf, 4);
        data.CopyTo(buf.AsSpan(4 + h.Length));
        return buf;
    }

    /// A buffer laid out for a chunk whose data the caller reads straight
    /// into `buf[dataOffset..]` (downloads: no extra copy of the file bytes).
    public static (byte[] buf, int dataOffset) ChunkBuffer(object header, int dataLength)
    {
        var h = JsonSerializer.SerializeToUtf8Bytes(header);
        var buf = new byte[4 + h.Length + dataLength];
        BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)h.Length);
        h.CopyTo(buf, 4);
        return (buf, 4 + h.Length);
    }

    public static bool TryDecodeChunk(byte[] payload, out JsonElement header, out ReadOnlyMemory<byte> data)
    {
        header = default;
        data = default;
        if (payload.Length < 4) return false;
        uint len = BinaryPrimitives.ReadUInt32BigEndian(payload);
        if (len == 0 || len > MaxHeader || 4 + len > payload.Length) return false;
        try
        {
            using var doc = JsonDocument.Parse(payload.AsMemory(4, (int)len));
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return false;
            header = doc.RootElement.Clone();
        }
        catch (JsonException) { return false; }
        data = payload.AsMemory(4 + (int)len);
        return data.Length <= MaxChunk;
    }

    /// Upload tokens are chosen by the phone: 32 lowercase hex characters.
    public static bool ValidToken(string? t) =>
        t is { Length: 32 } && t.All(c => c is (>= '0' and <= '9') or (>= 'a' and <= 'f'));

    public static bool ValidId(string? id) => id is { Length: >= 1 and <= 64 } && id.All(ch => ch > ' ' && ch < 0x7F);
}

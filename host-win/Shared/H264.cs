using System.IO;
using System.Buffers.Binary;

namespace WinRemote;

/// Annex-B <-> AVCC helpers. The wire carries AVCC (4-byte big-endian NAL
/// lengths), as Protocol.swift's videoFrame requires; encoders emit Annex-B.
public static class H264
{
    /// Splits an Annex-B access unit on its 3- or 4-byte start codes.
    public static List<ArraySegment<byte>> SplitAnnexB(byte[] data)
    {
        var nals = new List<ArraySegment<byte>>();
        int i = 0, start = -1;
        while (i + 3 <= data.Length)
        {
            if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1)
            {
                if (start >= 0) nals.Add(Trim(data, start, i));
                i += 3;
                start = i;
            }
            else i++;
        }
        if (start >= 0 && start < data.Length) nals.Add(new ArraySegment<byte>(data, start, data.Length - start));
        return nals;
    }

    // A 4-byte start code leaves a trailing zero on the previous NAL.
    static ArraySegment<byte> Trim(byte[] d, int start, int end)
    {
        while (end > start && d[end - 1] == 0) end--;
        return new ArraySegment<byte>(d, start, end - start);
    }

    public static int NalType(ArraySegment<byte> nal) => nal.Count > 0 ? nal[0] & 0x1F : -1;

    /// videoConfig payload: [u16 spsLen][sps][u16 ppsLen][pps].
    public static byte[] ConfigPayload(ReadOnlySpan<byte> sps, ReadOnlySpan<byte> pps)
    {
        var p = new byte[4 + sps.Length + pps.Length];
        BinaryPrimitives.WriteUInt16BigEndian(p, (ushort)sps.Length);
        sps.CopyTo(p.AsSpan(2));
        BinaryPrimitives.WriteUInt16BigEndian(p.AsSpan(2 + sps.Length), (ushort)pps.Length);
        pps.CopyTo(p.AsSpan(4 + sps.Length));
        return p;
    }

    /// Converts a videoFrame payload ([isKey][AVCC...]) back to Annex-B.
    public static byte[] AvccToAnnexB(ReadOnlySpan<byte> avcc)
    {
        using var ms = new MemoryStream(avcc.Length + 16);
        int i = 0;
        while (i + 4 <= avcc.Length)
        {
            int len = (int)BinaryPrimitives.ReadUInt32BigEndian(avcc[i..]);
            i += 4;
            if (len < 0 || i + len > avcc.Length) break;
            ms.Write([0, 0, 0, 1]);
            ms.Write(avcc.Slice(i, len));
            i += len;
        }
        return ms.ToArray();
    }

    public static readonly byte[] StartCode = [0, 0, 0, 1];
}

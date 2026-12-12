using System;
using System.IO;
using System.IO.Compression;

namespace Ryujinx.HLE.HOS.Services.Caps
{
    /// <summary>
    /// Minimal PNG writer for the screenshot path. SkiaSharp's native library is not
    /// present in every build (there is no libSkiaSharp for tvOS), and a game taking
    /// a photo must not bring the emulator down, so screenshots fall back to this.
    /// </summary>
    static class PngEncoder
    {
        /// <param name="rgba">Tightly packed RGBA8888, <paramref name="width"/> * <paramref name="height"/> * 4 bytes</param>
        public static void Write(Stream stream, ReadOnlySpan<byte> rgba, int width, int height)
        {
            ReadOnlySpan<byte> signature = [0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A];

            stream.Write(signature);

            byte[] header = new byte[13];

            WriteBigEndian(header.AsSpan(0, 4), (uint)width);
            WriteBigEndian(header.AsSpan(4, 4), (uint)height);
            header[8] = 8;  // Bits per channel
            header[9] = 6;  // Colour type: truecolour with alpha

            WriteChunk(stream, "IHDR"u8, header);

            int stride = width * 4;
            byte[] raw = new byte[(stride + 1) * height];

            // Every scanline carries its filter type; 0 is "store as is".
            for (int y = 0; y < height; y++)
            {
                rgba.Slice(y * stride, stride).CopyTo(raw.AsSpan(y * (stride + 1) + 1, stride));
            }

            using MemoryStream deflated = new();

            deflated.WriteByte(0x78);   // zlib header: deflate, 32 KiB window
            deflated.WriteByte(0x01);   // no preset dictionary (0x7801 % 31 == 0)

            using (DeflateStream deflate = new(deflated, CompressionLevel.Fastest, true))
            {
                deflate.Write(raw);
            }

            Span<byte> adler = stackalloc byte[4];

            WriteBigEndian(adler, Adler32(raw));
            deflated.Write(adler);

            WriteChunk(stream, "IDAT"u8, deflated.GetBuffer().AsSpan(0, (int)deflated.Length));
            WriteChunk(stream, "IEND"u8, []);
        }

        private static void WriteChunk(Stream stream, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
        {
            Span<byte> length = stackalloc byte[4];

            WriteBigEndian(length, (uint)data.Length);
            stream.Write(length);
            stream.Write(type);
            stream.Write(data);

            Span<byte> crc = stackalloc byte[4];

            WriteBigEndian(crc, Crc32(type, data));
            stream.Write(crc);
        }

        private static void WriteBigEndian(Span<byte> destination, uint value)
        {
            destination[0] = (byte)(value >> 24);
            destination[1] = (byte)(value >> 16);
            destination[2] = (byte)(value >> 8);
            destination[3] = (byte)value;
        }

        private static readonly uint[] _crcTable = BuildCrcTable();

        private static uint[] BuildCrcTable()
        {
            uint[] table = new uint[256];

            for (uint i = 0; i < table.Length; i++)
            {
                uint value = i;

                for (int bit = 0; bit < 8; bit++)
                {
                    value = (value & 1) != 0 ? 0xEDB88320u ^ (value >> 1) : value >> 1;
                }

                table[i] = value;
            }

            return table;
        }

        private static uint Crc32(ReadOnlySpan<byte> first, ReadOnlySpan<byte> second)
        {
            uint crc = 0xFFFFFFFFu;

            foreach (byte value in first)
            {
                crc = _crcTable[(crc ^ value) & 0xFF] ^ (crc >> 8);
            }

            foreach (byte value in second)
            {
                crc = _crcTable[(crc ^ value) & 0xFF] ^ (crc >> 8);
            }

            return crc ^ 0xFFFFFFFFu;
        }

        private static uint Adler32(ReadOnlySpan<byte> data)
        {
            uint a = 1, b = 0;

            foreach (byte value in data)
            {
                a = (a + value) % 65521;
                b = (b + a) % 65521;
            }

            return (b << 16) | a;
        }
    }
}

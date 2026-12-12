using Ryujinx.Common.Logging;
using Ryujinx.Common.Memory;
using Ryujinx.HLE.HOS.Services.Caps.Types;
using SkiaSharp;
using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace Ryujinx.HLE.HOS.Services.Caps
{
    class CaptureManager
    {
        private readonly string _sdCardPath;

        private uint _shimLibraryVersion;

        private const int ScreenshotWidth = 1280;
        private const int ScreenshotHeight = 720;

        private static bool _imageEncoderMissing;

        public CaptureManager(Switch device)
        {
            _sdCardPath = FileSystem.VirtualFileSystem.GetSdCardPath();
        }

        public ResultCode SetShimLibraryVersion(ServiceCtx context)
        {
            ulong shimLibraryVersion = context.RequestData.ReadUInt64();
#pragma warning disable IDE0059 // Remove unnecessary value assignment
            ulong appletResourceUserId = context.RequestData.ReadUInt64();
#pragma warning restore IDE0059

            // TODO: Service checks if the pid is present in an internal list and returns ResultCode.BlacklistedPid if it is.
            //       The list contents needs to be determined.

            ResultCode resultCode = ResultCode.OutOfRange;

            if (shimLibraryVersion != 0)
            {
                if (_shimLibraryVersion == shimLibraryVersion)
                {
                    resultCode = ResultCode.Success;
                }
                else if (_shimLibraryVersion != 0)
                {
                    resultCode = ResultCode.ShimLibraryVersionAlreadySet;
                }
                else if (shimLibraryVersion == 1)
                {
                    resultCode = ResultCode.Success;

                    _shimLibraryVersion = 1;
                }
            }

            return resultCode;
        }

        public ResultCode SaveScreenShot(byte[] screenshotData, ulong appletResourceUserId, ulong titleId, out ApplicationAlbumEntry applicationAlbumEntry)
        {
            applicationAlbumEntry = default;

            if (screenshotData.Length == 0)
            {
                return ResultCode.NullInputBuffer;
            }

            /*
            // NOTE: On our current implementation, appletResourceUserId starts at 0, disable it for now.
            if (appletResourceUserId == 0)
            {
                return ResultCode.InvalidArgument;
            }
            */

            /*
            // Doesn't occur in our case.
            if (applicationAlbumEntry == null)
            {
                return ResultCode.NullOutputBuffer;
            }
            */

            if (screenshotData.Length >= 0x384000)
            {
                DateTime currentDateTime = DateTime.Now;

                applicationAlbumEntry = new ApplicationAlbumEntry()
                {
                    Size = (ulong)Unsafe.SizeOf<ApplicationAlbumEntry>(),
                    TitleId = titleId,
                    AlbumFileDateTime = new AlbumFileDateTime()
                    {
                        Year = (ushort)currentDateTime.Year,
                        Month = (byte)currentDateTime.Month,
                        Day = (byte)currentDateTime.Day,
                        Hour = (byte)currentDateTime.Hour,
                        Minute = (byte)currentDateTime.Minute,
                        Second = (byte)currentDateTime.Second,
                        UniqueId = 0,
                    },
                    AlbumStorage = AlbumStorage.Sd,
                    ContentType = ContentType.Screenshot,
                    Padding = new Array5<byte>(),
                    Unknown0x1f = 1,
                };

                // NOTE: The hex hash is a HMAC-SHA256 (first 32 bytes) using a hardcoded secret key over the titleId, we can simulate it by hashing the titleId instead.
                string hash = Convert.ToHexString(SHA256.HashData(BitConverter.GetBytes(titleId)))[..0x20];
                string folderPath = Path.Combine(_sdCardPath, "Nintendo", "Album", currentDateTime.Year.ToString("00"), currentDateTime.Month.ToString("00"), currentDateTime.Day.ToString("00"));
                string filePath = GenerateFilePath(folderPath, applicationAlbumEntry, currentDateTime, hash);

                // A game taking a photo (Animal Crossing's camera) must not be able to
                // bring the emulator down, so a failure here is logged and reported as
                // success: the picture the game keeps lives in its own save data, and
                // this file is only for the system album.
                try
                {
                    Directory.CreateDirectory(folderPath);

                    while (File.Exists(filePath))
                    {
                        applicationAlbumEntry.AlbumFileDateTime.UniqueId++;

                        filePath = GenerateFilePath(folderPath, applicationAlbumEntry, currentDateTime, hash);
                    }

                    SaveImage(screenshotData, filePath);
                }
                catch (Exception exception)
                {
                    Logger.Warning?.Print(LogClass.ServiceCaps, $"Screenshot not saved: {exception.GetType().Name} {exception.Message}");
                }

                return ResultCode.Success;
            }

            return ResultCode.NullInputBuffer;
        }

        /// JPEG through SkiaSharp where its native library is there, PNG otherwise:
        /// no libSkiaSharp is built for tvOS, and the type initialiser failure used to
        /// abort the process the moment a game saved a screenshot.
        private static void SaveImage(byte[] screenshotData, string filePath)
        {
            if (!_imageEncoderMissing)
            {
                try
                {
                    using SKBitmap bitmap = new(new SKImageInfo(ScreenshotWidth, ScreenshotHeight, SKColorType.Rgba8888, SKAlphaType.Premul));
                    int dataLen = Math.Min(screenshotData.Length, bitmap.ByteCount);

                    Marshal.Copy(screenshotData, 0, bitmap.GetPixels(), dataLen);

                    // NOTE: The saved JPEG file doesn't have the limitation in the extra EXIF data.
                    using SKData data = bitmap.Encode(SKEncodedImageFormat.Jpeg, 80);
                    using FileStream file = File.OpenWrite(filePath);
                    data.SaveTo(file);

                    return;
                }
                catch (Exception exception) when (exception is DllNotFoundException or TypeInitializationException or EntryPointNotFoundException)
                {
                    _imageEncoderMissing = true;

                    Logger.Warning?.Print(LogClass.ServiceCaps, $"No JPEG encoder in this build ({exception.GetType().Name}); screenshots are saved as PNG");
                }
            }

            string pngPath = Path.ChangeExtension(filePath, ".png");

            using FileStream pngFile = File.Create(pngPath);

            PngEncoder.Write(pngFile, screenshotData.AsSpan(0, Math.Min(screenshotData.Length, ScreenshotWidth * ScreenshotHeight * 4)), ScreenshotWidth, ScreenshotHeight);
        }

        private string GenerateFilePath(string folderPath, ApplicationAlbumEntry applicationAlbumEntry, DateTime currentDateTime, string hash)
        {
            string fileName = $"{currentDateTime:yyyyMMddHHmmss}{applicationAlbumEntry.AlbumFileDateTime.UniqueId:00}-{hash}.jpg";

            return Path.Combine(folderPath, fileName);
        }
    }
}

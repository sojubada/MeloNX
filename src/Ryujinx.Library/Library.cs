using CommandLine;
using LibHac.Tools.FsSystem;
using Ryujinx.Audio.Backends.SDL3;
using Ryujinx.Audio.Backends.Apple;
using Ryujinx.Common.Configuration;
using Ryujinx.Common.Configuration.Hid;
using Ryujinx.Common.Configuration.Hid.Controller;
using Ryujinx.Common.Configuration.Hid.Controller.Motion;
using Ryujinx.Common.Configuration.Hid.Keyboard;
using Ryujinx.Common.GraphicsDriver;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Logging.Targets;
using Ryujinx.Common.SystemInterop;
using Ryujinx.Common.Utilities;
using Ryujinx.Cpu;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.GAL.Multithreading;
using Ryujinx.Graphics.Gpu;
using Ryujinx.Graphics.Gpu.Shader;
using Ryujinx.Graphics.OpenGL;
using Ryujinx.Graphics.Vulkan;
using Ryujinx.Graphics.Vulkan.MoltenVK;
using Ryujinx.HLE;
using Ryujinx.HLE.FileSystem;
using Ryujinx.HLE.HOS;
using Ryujinx.HLE.HOS.Services.Account.Acc;
using Ryujinx.Input;
using Ryujinx.Input.HLE;
using Ryujinx.Input.SDL3;
using SDL;
using static SDL.SDL3;
using SDL3Type = SDL.SDL3;
using Ryujinx.SDL3.Common;
using Silk.NET.Vulkan;
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Threading;
using ConfigGamepadInputId = Ryujinx.Common.Configuration.Hid.Controller.GamepadInputId;
using ConfigStickInputId = Ryujinx.Common.Configuration.Hid.Controller.StickInputId;
using Key = Ryujinx.Common.Configuration.Hid.Key;
using Ryujinx.HLE.HOS.SystemState;
using LibHac.Account;
using LibHac.Common.Keys;
using LibHac.Common;
using LibHac.Fs.Shim;
using LibHac.Ns;
using LibHac.Tools.Fs;
using LibHac.Tools.FsSystem.NcaUtils;
using LibHac.Fs.Fsa;
using LibHac.FsSystem;
using LibHac.Fs;
using Path = System.IO.Path;
using Ryujinx.Common.Configuration.Multiplayer;
using Ryujinx.HLE.Loaders.Npdm;
using System.Globalization;
using System.Text;
using LibHac.Ncm;
using Microsoft.Win32.SafeHandles;
using System.Text.RegularExpressions;
using System.Runtime;
using System.Linq;
using System.Threading.Tasks;
using Ryujinx.Common.Callbacks;
using Ryujinx.Input.Native;
using Ryujinx.HLE.Utilities;

namespace Ryujinx.Library 
{
    class Library
    {
        private static VirtualFileSystem _virtualFileSystem;
        private static ContentManager _contentManager;
        private static AccountManager _accountManager;
        /// The profile store, for WindowBase.ShowPlayerSelectDialog (same assembly).
        internal static AccountManager Accounts => _accountManager;
        private static LibHacHorizonManager _libHacHorizonManager;
        private static UserChannelPersistence _userChannelPersistence;
        private static InputManager _inputManager;
        private static Switch _emulationContext;
        private static WindowBase _window;
        private static WindowsMultimediaTimerResolution _windowsMultimediaTimerResolution;
        private static List<InputConfig> _inputConfiguration;
        private static bool _enableKeyboard;
        private static bool _enableMouse;
        private static nint nativeMetalLayer = nint.Zero;
        private static readonly Lock metalLayerLock = new();
        private static readonly Lock inputConfigurationLock = new();
        private static KeyboardConfigNative? _keyboardConfig = null;

        [UnmanagedCallersOnly(EntryPoint = "main_ryujinx_sdl")]
        public static unsafe int MainExternal(OptionsNative* nativeOptions)
        {
            try
            {
                Options managed = OptionsNativeHelper.FromNative(nativeOptions);
                OptionsNativeHelper.Free(nativeOptions);
                Load(managed);
            }
            catch (Exception e)
            {
                Console.WriteLine(e.ToString());
                return -1;
            }

            return 0;
        }


        [UnmanagedCallersOnly(EntryPoint = "initialize")]
        public static unsafe void Initialize()
        {
            AppDataManager.Initialize(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments));

            Silk.NET.Core.Loader.SearchPathContainer.Platform = Silk.NET.Core.Loader.UnderlyingPlatform.MacOS;

            if (_virtualFileSystem == null)
            {
                _virtualFileSystem = VirtualFileSystem.CreateInstance();
            }

            if (_libHacHorizonManager == null)
            {
                _libHacHorizonManager = new LibHacHorizonManager();
                _libHacHorizonManager.InitializeFsServer(_virtualFileSystem);
                _libHacHorizonManager.InitializeArpServer();
                _libHacHorizonManager.InitializeBcatServer();
                _libHacHorizonManager.InitializeSystemClients();
            }

            if (_contentManager == null)
            {
                _contentManager = new ContentManager(_virtualFileSystem);
            }
            
            if (_accountManager == null)
            {
                _accountManager = new AccountManager(_libHacHorizonManager.RyujinxClient);
            }

            // :3
            NativeLibrary.SetDllImportResolver(typeof(SDL3Type).Assembly, (_, assembly, path) => NativeLibrary.Load("@rpath/SDL3.framework/SDL3", assembly, path));

            _inputManager = new InputManager(new SDL3KeyboardDriver(), new NativeGamepadDriver());
            _inputConfiguration = new List<InputConfig>();
            _enableKeyboard = true;
            _enableMouse = false;
            
            AutoResetEvent invoked = new(false);

            SDL3Driver.MainThreadDispatcher = action =>
            {
                invoked.Reset();

                WindowBase.QueueMainThreadAction(() =>
                {
                    action();

                    invoked.Set();
                });

                invoked.WaitOne();
            };

        }

        [UnmanagedCallersOnly(EntryPoint = "set_native_window")]
        public static unsafe void SetNativeWindow(nint layer) {
            lock (metalLayerLock) 
            {
                nativeMetalLayer = layer;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "set_unbounded_present_target_fps")]
        public static void SetUnboundedPresentTargetFps(int targetFps)
        {
            _emulationContext?.SetUnboundedPresentTargetFps(targetFps);
        }

        [UnmanagedCallersOnly(EntryPoint = "stop_emulation")]
        public static void StopEmulation()
        {
            // Only ask the window loops to stop. ExecutionEntrypoint disposes the
            // emulation context and the window once the render loop has ended;
            // disposing here as well freed the device under the running render thread.
            _window?.Exit();
        }
        
        public static nint GetNativeMetalLayer()
        {
            lock (metalLayerLock)
            {
                return nativeMetalLayer;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "toggle_pause_emulation")]
        public static void TogglePauseEmulation(bool shouldPause)
        {
            // Called from the UI thread; during a quit the system may already be
            // disposed (Menu pressed while shutting down aborted the app).
            try
            {
                if (_emulationContext != null && _emulationContext.System != null)
                {
                    _emulationContext.System.TogglePauseEmulation(shouldPause);
                }
            }
            catch (Exception e)
            {
                Logger.Warning?.Print(LogClass.Application, $"TogglePauseEmulation ignored: {e.GetType().Name}: {e.Message}");
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "load_keyset")]
        public static void ReloadKeySet() 
        {
            _virtualFileSystem.ReloadKeySet();
        }

        [UnmanagedCallersOnly(EntryPoint = "installed_firmware_version")]
        public static nint GetInstalledFirmwareVersionNative()
        {
            var result = GetInstalledFirmwareVersion();
            return Marshal.StringToHGlobalAnsi(result);
        }

        [UnmanagedCallersOnly(EntryPoint = "free_firmware_version")]
        public static void FreeFirmwareVersion(nint versionPtr)
        {
            if (versionPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(versionPtr);
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "install_firmware")]
        public static nint InstallFirmwareNative(nint pathPtr)
        {
            var firmwarePath = Marshal.PtrToStringAnsi(pathPtr);

            try 
            {
                _contentManager.InstallFirmware(firmwarePath);
            } 
            catch (Exception exception)
            {
                return Marshal.StringToHGlobalAnsi(exception.ToString());
            } 
            catch 
            {
                return Marshal.StringToHGlobalAnsi("Unknown Exception.");
            }

            return nint.Zero;
        }

        [UnmanagedCallersOnly(EntryPoint = "get_save_data_path")]
        public static unsafe SaveDataPath GetSaveDataPathNative(nint titleIdPtr, int saveDataType)
        {
            try
            {
                string titleIdString = Marshal.PtrToStringAnsi(titleIdPtr);

                if (!ulong.TryParse(titleIdString, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong titleId) || titleId == 0)
                {
                    return SaveDataPathFailure($"\"{titleIdString}\" is not a valid title id.");
                }

                LibHac.Fs.UserId userId = default;
                LibHac.Fs.SaveDataType type;

                switch (saveDataType)
                {
                    case 1:
                        type = LibHac.Fs.SaveDataType.Device;
                        break;
                    case 2:
                        type = LibHac.Fs.SaveDataType.Bcat;
                        break;
                    default:
                        type = LibHac.Fs.SaveDataType.Account;
                        userId = _accountManager.LastOpenedUser.UserId.ToLibHac();
                        break;
                }

                SaveDataFilter filter = SaveDataFilter.Make(titleId, type, userId, saveDataId: default, index: default);

                if (!TryFindSaveDataId(titleId, in filter, out ulong saveDataId, out string error))
                {
                    return SaveDataPathFailure(error);
                }

                string saveRootPath = Path.Combine(VirtualFileSystem.GetNandPath(), $"user/save/{saveDataId:x16}");

                if (!Directory.Exists(saveRootPath))
                {
                    Directory.CreateDirectory(saveRootPath);
                }

                string committedPath = Path.Combine(saveRootPath, "0");
                string workingPath = Path.Combine(saveRootPath, "1");

                if (!Directory.Exists(committedPath))
                {
                    if (!Directory.Exists(workingPath))
                    {
                        Directory.CreateDirectory(workingPath);
                    }

                    return new SaveDataPath { success = true, value = (sbyte*)Marshal.StringToHGlobalAnsi(workingPath) };
                }

                return new SaveDataPath { success = true, value = (sbyte*)Marshal.StringToHGlobalAnsi(committedPath) };
            }
            catch (Exception exception)
            {
                return SaveDataPathFailure(exception.Message);
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "free_save_data_path")]
        public static unsafe void FreeSaveDataPath(SaveDataPath saveDataPath)
        {
            if (saveDataPath.value != null)
            {
                Marshal.FreeHGlobal((nint)saveDataPath.value);
            }
        }

        private static unsafe SaveDataPath SaveDataPathFailure(string message)
        {
            Logger.Error?.Print(LogClass.Application, $"Unable to resolve the save directory: {message}");

            return new SaveDataPath { success = false, value = (sbyte*)Marshal.StringToHGlobalAnsi(message) };
        }

        private static bool TryFindSaveDataId(ulong titleId, in SaveDataFilter filter, out ulong saveDataId, out string error)
        {
            saveDataId = default;
            error = null;

            var horizonClient = _libHacHorizonManager.RyujinxClient;

            LibHac.Result result = horizonClient.Fs.FindSaveDataWithFilter(out SaveDataInfo saveDataInfo, SaveDataSpaceId.User, in filter);

            if (ResultFs.TargetNotFound.Includes(result))
            {
                Logger.Info?.Print(LogClass.Application, $"Creating save directory for Title: {titleId:x16}");

                BlitStruct<ApplicationControlProperty> controlHolder = new(1);
                ref ApplicationControlProperty control = ref controlHolder.Value;

                control.UserAccountSaveDataSize = 0x4000;
                control.UserAccountSaveDataJournalSize = 0x4000;

                Uid user = _accountManager.LastOpenedUser.UserId.ToLibHacUid();

                result = horizonClient.Fs.EnsureApplicationSaveData(out _, new LibHac.Ncm.ApplicationId(titleId), in control, in user);

                if (result.IsFailure())
                {
                    error = $"The save directory could not be created ({result.ToStringWithName()}).";

                    return false;
                }

                // Try to find the savedata again after creating it
                result = horizonClient.Fs.FindSaveDataWithFilter(out saveDataInfo, SaveDataSpaceId.User, in filter);
            }

            if (result.IsFailure())
            {
                error = $"The save directory could not be found ({result.ToStringWithName()}).";

                return false;
            }

            saveDataId = saveDataInfo.SaveDataId;

            return true;
        }

        [UnmanagedCallersOnly(EntryPoint = "create_account")]
        public static void CreateAccount(IntPtr namePtr, IntPtr imagePtr, int imageLength)
        {
            string name = Marshal.PtrToStringUTF8(namePtr);
            byte[] image = null;

            if (imagePtr != IntPtr.Zero && imageLength > 0)
            {
                image = new byte[imageLength];

                Marshal.Copy(imagePtr, image, 0, imageLength);
            }

            // No avatar picked (tvOS has no avatar picker): the stock profile picture.
            // A null image leaves games with nothing to draw for that player.
            image ??= HLE.HOS.Services.Account.Acc.AccountManager.DefaultUserImage;

            // Switch nicknames are 10 characters; the service pads/cuts at 0x20 bytes.
            if (!string.IsNullOrEmpty(name) && name.Length > 10)
            {
                name = name[..10];
            }

            _accountManager.AddUser(string.IsNullOrWhiteSpace(name) ? "Player" : name, image);
        }

        [UnmanagedCallersOnly(EntryPoint = "delete_account")]
        public static void DeleteAccount(IntPtr userId)
        {
            string name = Marshal.PtrToStringAnsi(userId);

            HLE.HOS.Services.Account.Acc.UserId userIdObj = new HLE.HOS.Services.Account.Acc.UserId(name);

            // The first profile owns the saves made before any of this existed.
            if (userIdObj == HLE.HOS.Services.Account.Acc.AccountManager.DefaultUserId)
            {
                Logger.Warning?.Print(LogClass.Application, "The default user profile cannot be deleted");

                return;
            }

            _accountManager.DeleteUser(userIdObj);
        }

        [UnmanagedCallersOnly(EntryPoint = "open_user")]
        public static void OpenUser(IntPtr userId)
        {
            string name = Marshal.PtrToStringAnsi(userId);

            HLE.HOS.Services.Account.Acc.UserId userIdObj = new HLE.HOS.Services.Account.Acc.UserId(name);
            _accountManager.OpenUser(userIdObj);
        }

        [UnmanagedCallersOnly(EntryPoint = "close_user")]
        public static void CloseUser(IntPtr userId)
        {
            string name = Marshal.PtrToStringAnsi(userId);

            HLE.HOS.Services.Account.Acc.UserId userIdObj = new HLE.HOS.Services.Account.Acc.UserId(name);
            _accountManager.CloseUser(userIdObj);
        }

        [UnmanagedCallersOnly(EntryPoint = "free_avatars")]
        public static unsafe void FreeAvatars(AvatarArray avatarArray)
        {
            if (avatarArray.Avatars != null)
            {
                for (int i = 0; i < avatarArray.Count; i++)
                {
                    if (avatarArray.Avatars[i].ImageData != null)
                        Marshal.FreeHGlobal((IntPtr)avatarArray.Avatars[i].ImageData);
                    
                    if (avatarArray.Avatars[i].FileName != null)
                        Marshal.FreeHGlobal((IntPtr)avatarArray.Avatars[i].FileName);
                }

                Marshal.FreeHGlobal((IntPtr)avatarArray.Avatars);
            }
        }


        [UnmanagedCallersOnly(EntryPoint = "get_avatars")]
        public static unsafe AvatarArray GetAvatars()
        {
            var avatars = AvatarLoader.LoadAvatars(_contentManager, _virtualFileSystem);
            int count = avatars.Count;

            AvatarInfo* avatarInfos = (AvatarInfo*)Marshal.AllocHGlobal(sizeof(AvatarInfo) * count);

            int index = 0;
            foreach (var kvp in avatars)
            {
                string fileName = kvp.Key;
                byte[] imageData = kvp.Value;

                byte* imagePtr = (byte*)Marshal.AllocHGlobal(imageData.Length);
                Marshal.Copy(imageData, 0, (IntPtr)imagePtr, imageData.Length);

                byte[] utf8FileName = Encoding.UTF8.GetBytes(fileName);
                sbyte* fileNamePtr = (sbyte*)Marshal.AllocHGlobal(utf8FileName.Length + 1);
                for (int i = 0; i < utf8FileName.Length; i++)
                {
                    fileNamePtr[i] = (sbyte)utf8FileName[i];
                }
                fileNamePtr[utf8FileName.Length] = 0; 

                avatarInfos[index] = new AvatarInfo
                {
                    ImageData = imagePtr,
                    ImageSize = imageData.Length,
                    FileName = fileNamePtr
                };

                index++;
            }

            return new AvatarArray
            {
                Count = count,
                Avatars = avatarInfos
            };
        }

        [UnmanagedCallersOnly(EntryPoint = "refresh_account_manager")]
        public static void RefreshAccountManager()
        {
            _accountManager.Refresh();
        }

        /// tvOS profile management (TVUsers.swift). Separate entry points from
        /// create_account / open_user: no avatar picker on a TV, so the name is the
        /// only thing asked for, and the ids come back from get_users.
        [UnmanagedCallersOnly(EntryPoint = "add_user")]
        public static void AddUser(IntPtr namePtr)
        {
            if (_accountManager == null)
            {
                Logger.Warning?.Print(LogClass.Application, "User profiles are not ready yet");

                return;
            }

            string name = Marshal.PtrToStringUTF8(namePtr);

            if (string.IsNullOrWhiteSpace(name))
            {
                name = "Player";
            }

            // Switch nicknames are 10 characters; the service pads/cuts at 0x20 bytes.
            if (name.Length > 10)
            {
                name = name[..10];
            }

            _accountManager.AddUser(name, HLE.HOS.Services.Account.Acc.AccountManager.DefaultUserImage);

            Logger.Info?.Print(LogClass.Application, $"User profile added: {name}");
        }

        [UnmanagedCallersOnly(EntryPoint = "delete_user")]
        public static void DeleteUser(IntPtr userIdPtr)
        {
            if (_accountManager == null)
            {
                Logger.Warning?.Print(LogClass.Application, "User profiles are not ready yet");

                return;
            }

            HLE.HOS.Services.Account.Acc.UserId userId = new(Marshal.PtrToStringAnsi(userIdPtr));

            // The first profile owns every save made before profiles existed here.
            if (userId == HLE.HOS.Services.Account.Acc.AccountManager.DefaultUserId)
            {
                Logger.Warning?.Print(LogClass.Application, "The default user profile cannot be deleted");

                return;
            }

            _accountManager.DeleteUser(userId);

            Logger.Info?.Print(LogClass.Application, "User profile deleted");
        }

        [UnmanagedCallersOnly(EntryPoint = "select_user")]
        public static void SelectUser(IntPtr userIdPtr)
        {
            if (_accountManager == null)
            {
                Logger.Warning?.Print(LogClass.Application, "User profiles are not ready yet");

                return;
            }

            HLE.HOS.Services.Account.Acc.UserId userId = new(Marshal.PtrToStringAnsi(userIdPtr));

            _accountManager.OpenUser(userId);
        }

        [UnmanagedCallersOnly(EntryPoint = "get_users")]
        public static unsafe UserArray GetUsers()
        {
            if (_accountManager == null)
            {
                return new UserArray { Count = 0, Users = null };
            }

            HLE.HOS.Services.Account.Acc.UserProfile[] profiles = _accountManager.GetAllUsers().ToArray();
            HLE.HOS.Services.Account.Acc.UserId openedId = _accountManager.LastOpenedUser?.UserId ?? default;

            UserInfo* users = (UserInfo*)Marshal.AllocHGlobal(sizeof(UserInfo) * Math.Max(profiles.Length, 1));

            for (int i = 0; i < profiles.Length; i++)
            {
                HLE.HOS.Services.Account.Acc.UserProfile profile = profiles[i];

                users[i] = new UserInfo
                {
                    UserId = (sbyte*)Marshal.StringToHGlobalAnsi(profile.UserId.ToString()),
                    Name = (sbyte*)AllocUtf8(profile.Name ?? string.Empty),
                    IsOpened = (byte)(profile.UserId == openedId ? 1 : 0)
                };
            }

            return new UserArray
            {
                Count = profiles.Length,
                Users = users
            };
        }

        [UnmanagedCallersOnly(EntryPoint = "free_users")]
        public static unsafe void FreeUsers(UserArray userArray)
        {
            if (userArray.Users == null)
            {
                return;
            }

            for (int i = 0; i < userArray.Count; i++)
            {
                if (userArray.Users[i].UserId != null)
                {
                    Marshal.FreeHGlobal((IntPtr)userArray.Users[i].UserId);
                }

                if (userArray.Users[i].Name != null)
                {
                    Marshal.FreeHGlobal((IntPtr)userArray.Users[i].Name);
                }
            }

            Marshal.FreeHGlobal((IntPtr)userArray.Users);
        }

        private static unsafe IntPtr AllocUtf8(string value)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(value);
            IntPtr ptr = Marshal.AllocHGlobal(bytes.Length + 1);

            Marshal.Copy(bytes, 0, ptr, bytes.Length);
            ((byte*)ptr)[bytes.Length] = 0;

            return ptr;
        }

        /// What a game file holds, for the tvOS library: base games, updates and DLC
        /// are told apart by their content meta, so update and DLC files can be offered
        /// on their game's page instead of showing up as games of their own.
        /// Returns UTF-8 JSON, freed with free_native_string:
        /// [{"TitleId":"0100…","ApplicationId":"0100…","Type":"Application|Patch|AddOnContent","Version":"1.2.3","VersionNumber":65536}]
        [UnmanagedCallersOnly(EntryPoint = "get_content_meta")]
        public static IntPtr GetContentMeta(IntPtr pathPtr)
        {
            string path = Marshal.PtrToStringUTF8(pathPtr);
            System.Text.StringBuilder json = new("[");

            try
            {
                if (!string.IsNullOrEmpty(path) && File.Exists(path))
                {
                    _virtualFileSystem ??= VirtualFileSystem.CreateInstance();

                    using LibHac.Fs.Fsa.IFileSystem pfs = Ryujinx.HLE.Utilities.PartitionFileSystemUtils.OpenApplicationFileSystem(path, _virtualFileSystem);
                    bool first = true;

                    foreach (LibHac.Ncm.ContentMetaType type in new[] { LibHac.Ncm.ContentMetaType.Application, LibHac.Ncm.ContentMetaType.Patch, LibHac.Ncm.ContentMetaType.AddOnContent })
                    {
                        foreach ((ulong applicationId, ContentMetaData content) in Ryujinx.HLE.Loaders.Processes.Extensions.PartitionFileSystemExtensions.GetContentData(pfs, type, _virtualFileSystem, IntegrityCheckLevel.None))
                        {
                            if (!first)
                            {
                                json.Append(',');
                            }

                            first = false;
                            json.Append($"{{\"TitleId\":\"{content.Id:x16}\",\"ApplicationId\":\"{applicationId:x16}\",\"Type\":\"{type}\",\"Version\":\"{content.Version}\",\"VersionNumber\":{content.Version.Version}}}");
                        }
                    }
                }
            }
            catch (Exception exception)
            {
                Logger.Warning?.Print(LogClass.Application, $"Content meta unreadable for {Path.GetFileName(path)}: {exception.GetType().Name} {exception.Message}");
            }

            json.Append(']');

            return AllocUtf8(json.ToString());
        }

        [UnmanagedCallersOnly(EntryPoint = "free_native_string")]
        public static void FreeNativeString(IntPtr value)
        {
            if (value != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(value);
            }
        }

        /// The amiibo reader the running game has opened, or -1 when it is not waiting
        /// for one. Polled by the tvOS pause menu.
        [UnmanagedCallersOnly(EntryPoint = "amiibo_searching_device")]
        public static int AmiiboSearchingDevice()
        {
            try
            {
                if (_emulationContext?.System != null && _emulationContext.System.SearchingForAmiibo(out int deviceId))
                {
                    return deviceId;
                }
            }
            catch (Exception exception)
            {
                Logger.Warning?.Print(LogClass.ServiceNfp, $"amiibo state unavailable: {exception.Message}");
            }

            return -1;
        }

        /// Places a virtual amiibo (head+tail id, 16 hex digits) on the reader the game
        /// is waiting on. Its data lives in system/amiibo/<id>.json, kept across scans.
        [UnmanagedCallersOnly(EntryPoint = "scan_amiibo")]
        public static int ScanAmiibo(IntPtr amiiboIdPtr, int randomUuid)
        {
            string amiiboId = Marshal.PtrToStringUTF8(amiiboIdPtr);

            try
            {
                if (string.IsNullOrEmpty(amiiboId) || _emulationContext?.System == null || !_emulationContext.System.SearchingForAmiibo(out int deviceId))
                {
                    Logger.Warning?.Print(LogClass.ServiceNfp, "amiibo scan ignored: the game is not waiting for one");

                    return 0;
                }

                _emulationContext.System.ScanAmiibo(deviceId, amiiboId, randomUuid != 0);
                Logger.Info?.Print(LogClass.ServiceNfp, $"amiibo {amiiboId} placed on reader {deviceId}");

                return 1;
            }
            catch (Exception exception)
            {
                Logger.Error?.Print(LogClass.ServiceNfp, $"amiibo scan failed: {exception}");

                return 0;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "get_dlc_nca_list")]
        public static unsafe DlcNcaList GetDlcNcaList(nint titleIdPtr, nint pathPtr) 
        {
            var titleId = Marshal.PtrToStringAnsi(titleIdPtr);
            var containerPath = Marshal.PtrToStringAnsi(pathPtr);

            if (string.IsNullOrWhiteSpace(titleId) ||
                string.IsNullOrWhiteSpace(containerPath) ||
                !File.Exists(containerPath) ||
                !ulong.TryParse(titleId, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong titleIdBase))
            {
                return new DlcNcaList { success = false };
            }

            titleIdBase &= ~0x1FFFUL;

            try
            {
                _virtualFileSystem ??= VirtualFileSystem.CreateInstance();

                using IFileSystem pfs = PartitionFileSystemUtils.OpenApplicationFileSystem(containerPath, _virtualFileSystem);
                _virtualFileSystem.ImportTickets(pfs);

                List<DlcNcaListItem> listItems = new();

                foreach (DirectoryEntryEx fileEntry in pfs.EnumerateEntries("/", "*.nca"))
                {
                    using var ncaFile = new UniqueRef<IFile>();

                    pfs.OpenFile(ref ncaFile.Ref, fileEntry.FullPath.ToU8Span(), OpenMode.Read).ThrowIfFailure();

                    Nca nca = TryCreateNca(ncaFile.Get.AsStorage(), containerPath);

                    if (nca == null ||
                        nca.Header.ContentType != NcaContentType.PublicData ||
                        (nca.Header.TitleId & ~0x1FFFUL) != titleIdBase)
                    {
                        continue;
                    }

                    DlcNcaListItem item = new();
                    GameInfoLoader.CopyStringToFixedArray(fileEntry.FullPath, item.Path, 256);
                    item.TitleId = nca.Header.TitleId;
                    listItems.Add(item);
                }

                if (listItems.Count == 0)
                {
                    Console.WriteLine("The specified file does not contain DLC for the selected title!");
                    return new DlcNcaList { success = false };
                }

                return CreateDlcNcaList(listItems);
            }
            catch (MissingKeyException exception)
            {
                Logger.Warning?.Print(LogClass.Application, $"Your key set is missing a key with the name: {exception.Name}");
            }
            catch (InvalidDataException)
            {
                Logger.Warning?.Print(LogClass.Application, $"The header key is incorrect or missing and therefore the NCA header content type check has failed. Errored File: {containerPath}");
            }
            catch (Exception exception)
            {
                Logger.Warning?.Print(LogClass.Application, exception.Message);
            }
            
            return new DlcNcaList { success = false };
        }

        [UnmanagedCallersOnly(EntryPoint = "free_dlc_nca_list")]
        public static unsafe void FreeDlcNcaList(DlcNcaList list)
        {
            if (list.items != null)
            {
                NativeMemory.Free(list.items);
            }
        }

        private static unsafe DlcNcaList CreateDlcNcaList(List<DlcNcaListItem> listItems)
        {
            DlcNcaListItem* items = (DlcNcaListItem*)NativeMemory.AllocZeroed(
                (nuint)listItems.Count,
                (nuint)sizeof(DlcNcaListItem));

            for (int index = 0; index < listItems.Count; index++)
            {
                items[index] = listItems[index];
            }

            return new DlcNcaList
            {
                success = true,
                size = (uint)listItems.Count,
                items = items,
            };
        }

        private static Nca TryCreateNca(IStorage ncaStorage, string containerPath)
        {
            try
            {
                return new Nca(_virtualFileSystem.KeySet, ncaStorage);
            }
            catch (Exception)
            {
                // ignored
            }

            return null;
        }

        public static string GetInstalledFirmwareVersion()
        {
            try
            {
                var version = _contentManager.GetCurrentFirmwareVersion();

                if (version != null)
                {
                    return version.VersionString;
                }

                return String.Empty;
            } catch
            {
                return String.Empty;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "set_keyboard_config")]
        public static void SetKeyboardConfig(KeyboardConfigNative config) 
        {
            _keyboardConfig = config;
        }
        
        [UnmanagedCallersOnly(EntryPoint = "attach_gamepad")]
        public static nint AttachGamepad(nint namePtr, nint idPtr, int playerIndex, ControllerType controllerType)
        {
            if (namePtr == nint.Zero)
                return nint.Zero;
            
            string name = Marshal.PtrToStringAnsi(namePtr);
            string inputId = idPtr.ToInt64().ToString("X");

            lock (inputConfigurationLock)
            {
                nint result = 0;
                if (idPtr != nint.Zero)
                {
                    result = NativeGamepadDriver.AttachGamepad(name, idPtr);
                    if (result == nint.Zero)
                        return nint.Zero;
                }

                if (playerIndex < 0 || playerIndex > 8)
                {
                    Logger.Warning?.Print(LogClass.Application, $"AttachGamepad: invalid playerIndex {playerIndex} for \"{inputId}\"");
                    return result;
                } 
                else if (playerIndex == 8)
                {
                    Logger.Info?.Print(LogClass.Application, $"AttachGamepad: Using Handheld for \"{inputId}\"");
                }

                var assignedIndex = (PlayerIndex)playerIndex;
                InputConfig config = HandlePlayerConfiguration(inputId, assignedIndex, controllerType);
                
                if (config != null)
                {
                    _inputConfiguration ??= new List<InputConfig>();
                    _inputConfiguration.RemoveAll(c => c.PlayerIndex == assignedIndex || c.Id == inputId);
                    _inputConfiguration.Add(config);
                    
                    Logger.Info?.Print(LogClass.Application,
                        $"AttachGamepad: assigned \"{inputId}\" to {assignedIndex} as {controllerType}. " +
                        $"Total configs: {_inputConfiguration.Count}");

                    EnsureKeyboardFallback();
                    
                    _window?.NpadManager.ReloadConfiguration(_inputConfiguration, _enableKeyboard, _enableMouse);
                }

                return result;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "detach_gamepad")]
        public static void DetachGamepad(nint idPtr)
        {
            lock (inputConfigurationLock)
            {
                NativeGamepadDriver.DetachGamepad(idPtr);

                if (idPtr == nint.Zero)
                    return;
                
                string inputId = idPtr.ToInt64().ToString("X");
                if (inputId == null)
                    return;

                int removed = _inputConfiguration?.RemoveAll(c => c.Id == inputId) ?? 0;

                if (removed > 0)
                {
                    Logger.Info?.Print(LogClass.Application,
                        $"DetachGamepad: removed \"{inputId}\". " +
                        $"Remaining configs: {_inputConfiguration?.Count ?? 0}");

                    EnsureKeyboardFallback();

                    _window?.NpadManager.ReloadConfiguration(
                        _inputConfiguration ?? new List<InputConfig>(),
                        _enableKeyboard,
                        _enableMouse);
                }
            }
        }
        

        public static Common.Configuration.Hid.Keyboard.StandardKeyboardInputConfig KeyboardInputConfig() 
        {
            return new StandardKeyboardInputConfig
            {
                Version        = InputConfig.CurrentVersion,
                Backend        = InputBackendType.WindowKeyboard,
                Id             = "0",
                PlayerIndex    = PlayerIndex.Player1,
                ControllerType = ControllerType.JoyconPair,
                LeftJoycon = new LeftJoyconCommonConfig<Key>
                {
                    DpadUp      = ((Key?)_keyboardConfig?.LeftJoycon.DpadUp)      ?? Key.Up,
                    DpadDown    = ((Key?)_keyboardConfig?.LeftJoycon.DpadDown)    ?? Key.Down,
                    DpadLeft    = ((Key?)_keyboardConfig?.LeftJoycon.DpadLeft)    ?? Key.Left,
                    DpadRight   = ((Key?)_keyboardConfig?.LeftJoycon.DpadRight)   ?? Key.Right,
                    ButtonMinus = ((Key?)_keyboardConfig?.LeftJoycon.ButtonMinus) ?? Key.Minus,
                    ButtonL     = ((Key?)_keyboardConfig?.LeftJoycon.ButtonL)     ?? Key.E,
                    ButtonZl    = ((Key?)_keyboardConfig?.LeftJoycon.ButtonZl)    ?? Key.Q,
                    ButtonSl    = ((Key?)_keyboardConfig?.LeftJoycon.ButtonSl)    ?? Key.Unbound,
                    ButtonSr    = ((Key?)_keyboardConfig?.LeftJoycon.ButtonSr)    ?? Key.Unbound,
                },
                LeftJoyconStick = new JoyconConfigKeyboardStick<Key>
                {
                    StickUp     = ((Key?)_keyboardConfig?.LeftJoyconStick.StickUp)     ?? Key.W,
                    StickDown   = ((Key?)_keyboardConfig?.LeftJoyconStick.StickDown)   ?? Key.S,
                    StickLeft   = ((Key?)_keyboardConfig?.LeftJoyconStick.StickLeft)   ?? Key.A,
                    StickRight  = ((Key?)_keyboardConfig?.LeftJoyconStick.StickRight)  ?? Key.D,
                    StickButton = ((Key?)_keyboardConfig?.LeftJoyconStick.StickButton) ?? Key.F,
                },
                RightJoycon = new RightJoyconCommonConfig<Key>
                {
                    ButtonA     = ((Key?)_keyboardConfig?.RightJoycon.ButtonA) ?? Key.Z,
                    ButtonB     = ((Key?)_keyboardConfig?.RightJoycon.ButtonB) ?? Key.X,
                    ButtonX     = ((Key?)_keyboardConfig?.RightJoycon.ButtonX) ?? Key.C,
                    ButtonY     = ((Key?)_keyboardConfig?.RightJoycon.ButtonY) ?? Key.V,
                    ButtonPlus  = ((Key?)_keyboardConfig?.RightJoycon.ButtonPlus) ?? Key.Plus,
                    ButtonR     = ((Key?)_keyboardConfig?.RightJoycon.ButtonR) ?? Key.U,
                    ButtonZr    = ((Key?)_keyboardConfig?.RightJoycon.ButtonZr)   ?? Key.O,
                    ButtonSl    = ((Key?)_keyboardConfig?.RightJoycon.ButtonSl)   ?? Key.Unbound,
                    ButtonSr    = ((Key?)_keyboardConfig?.RightJoycon.ButtonSr)   ?? Key.Unbound,
                },
                RightJoyconStick = new JoyconConfigKeyboardStick<Key>
                {
                    StickUp     = ((Key?)_keyboardConfig?.RightJoyconStick.StickUp)     ?? Key.I,
                    StickDown   = ((Key?)_keyboardConfig?.RightJoyconStick.StickDown)   ?? Key.K,
                    StickLeft   = ((Key?)_keyboardConfig?.RightJoyconStick.StickLeft)   ?? Key.J,
                    StickRight  = ((Key?)_keyboardConfig?.RightJoyconStick.StickRight)  ?? Key.L,
                    StickButton = ((Key?)_keyboardConfig?.RightJoyconStick.StickButton) ?? Key.H,
                },
            };
        }

        private static void EnsureKeyboardFallback()
        {
            if (_inputConfiguration != null && _inputConfiguration.Count > 0)
                return;

            _inputConfiguration ??= new List<InputConfig>();

            var keyboardConfig = KeyboardInputConfig();

            _inputConfiguration.Add(keyboardConfig);
            Logger.Info?.Print(LogClass.Application, "No input configs, fallback keyboard for Player1.");
        }

        private static InputConfig HandlePlayerConfiguration(
            string inputId,
            PlayerIndex index,
            ControllerType controllerType)
        {
            if (inputId == null)
            {
                Logger.Info?.Print(LogClass.Application, $"{index} not configured");
                return null;
            }

            IGamepad gamepad = _inputManager.KeyboardDriver.GetGamepad(inputId);
            bool isKeyboard = true;

            if (gamepad == null)
            {
                gamepad = _inputManager.GamepadDriver.GetGamepad(inputId);
                isKeyboard = false;

                if (gamepad == null)
                {
                    Logger.Error?.Print(LogClass.Application, $"{index} gamepad not found (\"{inputId}\")");

                    inputId = "0";
                    gamepad = _inputManager.KeyboardDriver.GetGamepad(inputId);
                    isKeyboard = true;
                }
            }

            gamepad.Dispose();

            InputConfig config;

            if (isKeyboard)
            {
                config = KeyboardInputConfig();
            }
            else
            {
                Console.WriteLine($"Configuring {inputId} as {controllerType} ({index})");

                config = new StandardControllerInputConfig
                {
                    Version          = InputConfig.CurrentVersion,
                    Backend          = InputBackendType.GamepadSDL2,
                    Id               = null,
                    ControllerType   = controllerType,
                    DeadzoneLeft     = 0.0f,
                    DeadzoneRight    = 0.0f,
                    RangeLeft        = 1.0f,
                    RangeRight       = 1.0f,
                    TriggerThreshold = 0.5f,
                    LeftJoycon = new LeftJoyconCommonConfig<ConfigGamepadInputId>
                    {
                        DpadUp      = ConfigGamepadInputId.DpadUp,
                        DpadDown    = ConfigGamepadInputId.DpadDown,
                        DpadLeft    = ConfigGamepadInputId.DpadLeft,
                        DpadRight   = ConfigGamepadInputId.DpadRight,
                        ButtonMinus = ConfigGamepadInputId.Minus,
                        ButtonL     = ConfigGamepadInputId.LeftShoulder,
                        ButtonZl    = ConfigGamepadInputId.LeftTrigger,
                        ButtonSl    = ConfigGamepadInputId.Unbound,
                        ButtonSr    = ConfigGamepadInputId.Unbound,
                    },
                    LeftJoyconStick = new JoyconConfigControllerStick<ConfigGamepadInputId, ConfigStickInputId>
                    {
                        Joystick      = ConfigStickInputId.Left,
                        StickButton   = ConfigGamepadInputId.LeftStick,
                        InvertStickX  = false,
                        InvertStickY  = false,
                        Rotate90CW    = false,
                    },
                    RightJoycon = new RightJoyconCommonConfig<ConfigGamepadInputId>
                    {
                        ButtonA     = ConfigGamepadInputId.A,
                        ButtonB     = ConfigGamepadInputId.B,
                        ButtonX     = ConfigGamepadInputId.X,
                        ButtonY     = ConfigGamepadInputId.Y,
                        ButtonPlus  = ConfigGamepadInputId.Plus,
                        ButtonR     = ConfigGamepadInputId.RightShoulder,
                        ButtonZr    = ConfigGamepadInputId.RightTrigger,
                        ButtonSl    = ConfigGamepadInputId.Unbound,
                        ButtonSr    = ConfigGamepadInputId.Unbound,
                    },
                    RightJoyconStick = new JoyconConfigControllerStick<ConfigGamepadInputId, ConfigStickInputId>
                    {
                        Joystick      = ConfigStickInputId.Right,
                        StickButton   = ConfigGamepadInputId.RightStick,
                        InvertStickX  = false,
                        InvertStickY  = false,
                        Rotate90CW    = false,
                    },
                    Motion = new StandardMotionConfigController
                    {
                        MotionBackend = MotionInputBackendType.GamepadDriver,
                        EnableMotion  = true,
                        Sensitivity   = 100,
                        GyroDeadzone  = 1,
                    },
                    Rumble = new RumbleConfigController
                    {
                        StrongRumble  = 1f,
                        WeakRumble    = 1f,
                        EnableRumble  = true,
                    },
                };
            }

            if (config is StandardControllerInputConfig controllerConfig)
            {
                if (controllerConfig.RangeLeft <= 0.0f && controllerConfig.RangeRight <= 0.0f)
                {
                    controllerConfig.RangeLeft  = 1.0f;
                    controllerConfig.RangeRight = 1.0f;

                    Logger.Info?.Print(LogClass.Application, $"{config.PlayerIndex} stick range reset. Save the profile now to update your configuration");
                }
            }
            
            config.Id = inputId;
            config.PlayerIndex = index;

            string inputTypeName = isKeyboard ? "Keyboard" : "Gamepad";
            Logger.Info?.Print(LogClass.Application, $"{config.PlayerIndex} configured with {inputTypeName} \"{config.Id}\"");

            return config;
        }
        
        static void Load(Options option)
        {
            _libHacHorizonManager = new LibHacHorizonManager();
            _libHacHorizonManager.InitializeFsServer(_virtualFileSystem);
            _libHacHorizonManager.InitializeArpServer();
            _libHacHorizonManager.InitializeBcatServer();
            _libHacHorizonManager.InitializeSystemClients();

            _accountManager = new AccountManager(_libHacHorizonManager.RyujinxClient, option.UserProfile);
            _userChannelPersistence = new UserChannelPersistence();

            GraphicsConfig.EnableMacroJit = false;
            GraphicsConfig.EnableShaderCache = !option.DisableShaderCache;
            GraphicsConfig.EnableAsyncShaderCompilation = option.EnableAsyncShaderCompilation;
            GraphicsConfig.EnableTextureRecompression = option.EnableTextureRecompression;
            GraphicsConfig.ResScale = option.ResScale;
            GraphicsConfig.MaxAnisotropy = option.MaxAnisotropy;
            GraphicsConfig.ShadersDumpPath = option.GraphicsShadersDumpPath;
            GraphicsConfig.EnableMacroHLE = !option.DisableMacroHLE;
            GraphicsConfig.EnableColorSpacePassthrough = true;
            GraphicsConfig.EnableHostMemoryBudgetTracking = option.EnableHostMemoryBudgetTracking;

            EnsureKeyboardFallback();

            Logger.SetEnable(LogLevel.Debug, option.LoggingEnableDebug);
            Logger.SetEnable(LogLevel.Stub, !option.LoggingDisableStub);
            Logger.SetEnable(LogLevel.Info, !option.LoggingDisableInfo);
            Logger.SetEnable(LogLevel.Warning, !option.LoggingDisableWarning);
            Logger.SetEnable(LogLevel.Error, option.LoggingEnableError);
            Logger.SetEnable(LogLevel.Trace, option.LoggingEnableTrace);
            Logger.SetEnable(LogLevel.Guest, !option.LoggingDisableGuest);
            Logger.SetEnable(LogLevel.AccessLog, option.LoggingEnableFsAccessLog);


            AppDomain.CurrentDomain.UnhandledException += (sender, e) =>
            {
                var ex = e.ExceptionObject as Exception;
                var trace = new System.Diagnostics.StackTrace(ex, true);
                var frame = trace.GetFrame(0);
                var file = frame?.GetFileName();
                var line = frame?.GetFileLineNumber();

                Logger.Info?.Print(LogClass.Application,
                    $"Unhandled exception: {ex}\nFile: {file}\nLine: {line}");

            };

            if (OperatingSystem.IsMacOS() || (OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()))
            {
                if (option.GraphicsBackend == GraphicsBackend.OpenGl)
                {
                    option.GraphicsBackend = GraphicsBackend.Vulkan;
                    Logger.Warning?.Print(LogClass.Application, "OpenGL is not supported on Apple platforms, switching to Vulkan!");
                }
            }

            DriverUtilities.InitDriverConfig(option.BackendThreading == BackendThreading.Off);
            _virtualFileSystem.ReloadKeySet();

            while (true)
            {
                LoadApplication(option);

                if (_userChannelPersistence.PreviousIndex == -1 || !_userChannelPersistence.ShouldRestart)
                    break;

                _userChannelPersistence.ShouldRestart = false;
            }

            // tvOS: every quit so far finished all of the shutdown above and then the
            // app vanished before returning to Swift, with no crash report. Log each
            // remaining step and keep a failure here from taking the app down.
            if (OperatingSystem.IsTvOS())
            {
                // The input manager is created once at app start and reused by every
                // game, so it is not disposed here. Disposing it also hung every quit:
                // SDL3Driver.Dispose joins its event thread, which waits for the render
                // loop (already gone) to run its main-thread action.
                // The forced aggressive GC + finalizer wait runs finalizers of objects
                // whose native side (Vulkan device, guest memory) is already gone; the
                // memory is reclaimed anyway by the next collection.
                Logger.Info?.Print(LogClass.Application, "Shutdown: done (input kept, no forced GC on tvOS)");
                return;
            }

            _inputManager.Dispose();

            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);

            GC.WaitForPendingFinalizers();
            
            GC.Collect();
        }
        
        private static WindowBase CreateWindow(Options options)
        {
            return new MoltenVKWindow(_inputManager, options.LoggingGraphicsDebugLevel, options.AspectRatio, options.EnableMouse, options.HideCursorMode);
        }
        
        private static IRenderer CreateRenderer(Options options, WindowBase window)
        {
            if (options.GraphicsBackend == GraphicsBackend.Vulkan)
            {
                string preferredGpuId = string.Empty;
                Vk api = Vk.GetApi();

                if (!string.IsNullOrEmpty(options.PreferredGPUVendor))
                {
                    string preferredGpuVendor = options.PreferredGPUVendor.ToLowerInvariant();
                    var devices = VulkanRenderer.GetPhysicalDevices(api);
                    foreach (var device in devices)
                    {
                        if (device.Vendor.ToLowerInvariant() == preferredGpuVendor)
                        {
                            preferredGpuId = device.Id;
                            break;
                        }
                    }
                }

                if (window is MoltenVKWindow mvulkanWindow)
                    return new VulkanRenderer(api,
                        (instance, vk) => new SurfaceKHR((ulong)(mvulkanWindow.CreateWindowSurface(instance.Handle))),
                        mvulkanWindow.GetRequiredInstanceExtensions, preferredGpuId);
            }

            return new OpenGLRenderer();
        }
        
        private static Switch InitializeEmulationContext(WindowBase window, IRenderer renderer, Options options)
        {
            renderer = renderer.TryMakeThreaded(options.BackendThreading);

            bool appleHV;
            if (!OperatingSystem.IsIOSVersionAtLeast(16, 4) && options.UseHypervisor)
                appleHV = true;
            else if ((OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()))
                appleHV = false;
            else
                appleHV = options.UseHypervisor;

            var configuration = new HleConfiguration(
                MemoryConfiguration.MemoryConfiguration4GiB,
                options.SystemLanguage,
                options.SystemRegion,
                options.DisableVSync ? Ryujinx.Common.Configuration.VSyncMode.Unbounded : options.VSyncMode,
                !options.DisableDockedMode,
                !options.DisablePTC,
                ITickSource.RealityTickScalar,
                options.EnableInternetAccess,
                !options.DisableFsIntegrityChecks ? IntegrityCheckLevel.ErrorOnInvalid : IntegrityCheckLevel.None,
                options.FsGlobalAccessLogMode,
                options.SystemTimeOffset,
                options.SystemTimeZone,
                options.MemoryManagerMode,
                options.IgnoreMissingServices,
                options.AspectRatio,
                options.AudioVolume,
                appleHV,
                options.MultiplayerLanInterfaceId,
                options.ldnMitm ? MultiplayerMode.LdnMitm : MultiplayerMode.Disabled,
                false, // MultiplayerDisableP2p
                string.Empty, // Passphrase
                string.Empty, // Server
                false,
                0,
                false,
                options.CustomVSyncInterval
            ).ConfigureMultiplayerLanInterface(
                options.MultiplayerLanInterfaceAddress,
                options.MultiplayerLanInterfaceSubnetMask
            ).Configure(
                _virtualFileSystem,
                _libHacHorizonManager,
                _contentManager,
                _accountManager,
                _userChannelPersistence,
                renderer,
                new AppleHardwareDeviceDriver(),
                window
            );

            return new Switch(configuration);
        }
        
        private static void SetupProgressHandler()
        {
            if (_emulationContext.Processes.ActiveApplication.DiskCacheLoadState != null)
            {
                _emulationContext.Processes.ActiveApplication.DiskCacheLoadState.StateChanged -= ProgressHandler;
                _emulationContext.Processes.ActiveApplication.DiskCacheLoadState.StateChanged += ProgressHandler;
            }

            _emulationContext.Gpu.ShaderCacheStateChanged -= ProgressHandler;
            _emulationContext.Gpu.ShaderCacheStateChanged += ProgressHandler;
        }
        
        private static void ProgressHandler<T>(T state, int current, int total) where T : Enum
        {
            string jsonData = state switch
            {
                LoadState => $"[\"PTC\",{current},{total}]",
                ShaderCacheState => $"[\"Shaders\",{current},{total}]",
                _ => throw new ArgumentException($"Unknown Progress Handler type {typeof(T)}"),
            };
            
            byte[] jsonBytes = Encoding.UTF8.GetBytes(jsonData);
            nint unmanagedPointer = Marshal.AllocHGlobal(jsonBytes.Length);

            try
            {
                Marshal.Copy(jsonBytes, 0, unmanagedPointer, jsonBytes.Length);
                
                CallbackRegistry.Invoke("ProgressWithPTCorShaderCache", unmanagedPointer, (int)jsonBytes.Length);
            }
            finally
            {
                Marshal.FreeHGlobal(unmanagedPointer);
            }
        }
        
        private static void ExecutionEntrypoint()
        {
            if (OperatingSystem.IsWindows())
                _windowsMultimediaTimerResolution = new WindowsMultimediaTimerResolution(1);

            DisplaySleep.Prevent();

            _window.Initialize(_emulationContext, _inputConfiguration, _enableKeyboard, _enableMouse);
            _window.Execute();

            // Shutdown steps are logged one by one: on tvOS a game quit sometimes
            // never got to "emulation ended", and this shows where it stopped.
            Logger.Info?.Print(LogClass.Application, "Shutdown: render loop ended, disposing the emulation context");
            _emulationContext.Dispose();
            Logger.Info?.Print(LogClass.Application, "Shutdown: emulation context disposed, disposing the GPU");

            // MeloNX never disposed the GPU context, so every game left its renderer
            // behind: all Metal textures and buffers (1 GB after 20 minutes of Mario),
            // the render thread waiting forever, and an unsaved pipeline cache (every
            // launch logged "0.00 KiB main data"). The next game in the same run then
            // died while loading (12/19 log). Same order as Ryujinx's AppHost: the
            // emulation context first, then the GPU, whose dispose also releases the
            // render loop still parked in ThreadedRenderer.RenderLoop.
            try
            {
                _emulationContext.DisposeGpu();
                Logger.Info?.Print(LogClass.Application, "Shutdown: GPU disposed, disposing the window");
            }
            catch (Exception exception)
            {
                Logger.Error?.Print(LogClass.Application, $"Shutdown: GPU dispose failed: {exception}");
            }

            _window.Dispose();
            Logger.Info?.Print(LogClass.Application, "Shutdown: window disposed");

            // Drop the disposed objects: the app detaches/reattaches pads right after
            // a game ends, and NpadManager.ReloadConfiguration on the old window wrote
            // into the old game's HID shared memory, already unmapped (the app died
            // silently every time the library came back on tvOS).
            _window = null;
            _emulationContext = null;

            if (OperatingSystem.IsWindows())
            {
                _windowsMultimediaTimerResolution?.Dispose();
                _windowsMultimediaTimerResolution = null;
            }
        }
        
        private static bool LoadApplication(Options options)
        {
            string path = options.InputPath;

            Logger.RestartTime();

            WindowBase window = CreateWindow(options);

            if (window is MoltenVKWindow mvulkanWindow)
                mvulkanWindow.SetNativeWindow(nativeMetalLayer);

            IRenderer renderer = CreateRenderer(options, window);

            _window = window;
            _window.IsFullscreen = options.IsFullscreen;
            _window.DisplayId = options.DisplayId;
            _window.IsExclusiveFullscreen = options.IsExclusiveFullscreen;
            _window.ExclusiveFullscreenWidth = options.ExclusiveFullscreenWidth;
            _window.ExclusiveFullscreenHeight = options.ExclusiveFullscreenHeight;
            _window.AntiAliasing = options.AntiAliasing;
            _window.ScalingFilter = options.ScalingFilter;
            _window.ScalingFilterLevel = options.ScalingFilterLevel;
            _window.MetalFxUpscaleFactor = options.MetalFxUpscaleFactor;
            renderer.Window?.SetColorSpacePassthrough(true);

            _emulationContext = InitializeEmulationContext(window, renderer, options);

            SystemVersion firmwareVersion = _contentManager.GetCurrentFirmwareVersion();
            Logger.Notice.Print(LogClass.Application, $"Using Firmware Version: {firmwareVersion?.VersionString}");

            if (path.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            {
                ulong id = Convert.ToUInt64(path, 16);
                string contentPath = _contentManager.GetInstalledContentPath(id, StorageId.BuiltInSystem, NcaContentType.Program);
                path = contentPath;
            }

            bool isFirmwareTitle = false;
            if (path.StartsWith("@SystemContent"))
            {
                path = VirtualFileSystem.SwitchPathToSystemPath(path);
                isFirmwareTitle = true;
            }

            if (Directory.Exists(path))
            {
                string[] romFsFiles = Directory.GetFiles(path, "*.istorage");
                if (romFsFiles.Length == 0)
                    romFsFiles = Directory.GetFiles(path, "*.romfs");

                if (romFsFiles.Length > 0)
                {
                    Logger.Info?.Print(LogClass.Application, "Loading as cart with RomFS.");
                    if (!_emulationContext.LoadCart(path, romFsFiles[0])) { _emulationContext.Dispose(); return false; }
                }
                else
                {
                    Logger.Info?.Print(LogClass.Application, "Loading as cart WITHOUT RomFS.");
                    if (!_emulationContext.LoadCart(path)) { _emulationContext.Dispose(); return false; }
                }
            }
            else if (File.Exists(path))
            {
                switch (Path.GetExtension(path).ToLowerInvariant())
                {
                    case ".xci":
                        Logger.Info?.Print(LogClass.Application, "Loading as XCI.");
                        if (!_emulationContext.LoadXci(path)) { _emulationContext.Dispose(); return false; }
                        break;
                    case ".nca":
                        Logger.Info?.Print(LogClass.Application, "Loading as NCA.");
                        if (!_emulationContext.LoadNca(path)) { _emulationContext.Dispose(); return false; }
                        break;
                    case ".nsp":
                    case ".pfs0":
                        Logger.Info?.Print(LogClass.Application, "Loading as NSP.");
                        if (!_emulationContext.LoadNsp(path)) { _emulationContext.Dispose(); return false; }
                        break;
                    default:
                        if (isFirmwareTitle)
                        {
                            Logger.Info?.Print(LogClass.Application, "Loading as Firmware Title (NCA).");
                            if (!_emulationContext.LoadNca(path)) { _emulationContext.Dispose(); return false; }
                        }
                        else
                        {
                            Logger.Info?.Print(LogClass.Application, "Loading as Homebrew.");
                            try
                            {
                                if (!_emulationContext.LoadProgram(path)) { _emulationContext.Dispose(); return false; }
                            }
                            catch (ArgumentOutOfRangeException)
                            {
                                Logger.Error?.Print(LogClass.Application, "The specified file is not supported by Ryujinx.");
                                _emulationContext.Dispose();
                                return false;
                            }
                        }
                        break;
                }
            }
            else
            {
                Logger.Warning?.Print(LogClass.Application, $"Couldn't load '{options.InputPath}'. Please specify a valid XCI/NCA/NSP/PFS0/NRO file.");
                _emulationContext.Dispose();
                return false;
            }

            SetupProgressHandler();
            ExecutionEntrypoint();
            return true;
        }
        
        
        // GameInfo
        [UnmanagedCallersOnly(EntryPoint = "get_game_info")]
        public static GameInfoNative GetGameInfoNative(int descriptor, nint extensionPtr)
        {
            if (_virtualFileSystem == null)
                _virtualFileSystem = VirtualFileSystem.CreateInstance();

            var extension = Marshal.PtrToStringAnsi(extensionPtr);
            using var stream = OpenFile(descriptor);   // fd stays open (ownsHandle: false); Swift closes it

            return GameInfoLoader.GetGameInfoNative(_virtualFileSystem, stream, extension);
        }

        private static FileStream OpenFile(int descriptor)
        {
            var safeHandle = new SafeFileHandle(descriptor, false);

            return new FileStream(safeHandle, FileAccess.ReadWrite);
        }


        public unsafe struct DlcNcaListItem 
        {
            public fixed byte Path[256];
            public ulong TitleId;
        }

        public unsafe struct SaveDataPath
        {
            public bool success;
            public sbyte* value;
        }

        public unsafe struct DlcNcaList
        {
            public bool success;
            public uint size;
            public unsafe DlcNcaListItem* items;
        }

        [StructLayout(LayoutKind.Sequential)]
        public unsafe struct AvatarInfo
        {
            public byte* ImageData;    
            public int ImageSize;     
            public sbyte* FileName;  
        }

        [StructLayout(LayoutKind.Sequential)]
        public unsafe struct UserInfo
        {
            public sbyte* UserId;
            public sbyte* Name;
            public byte IsOpened;
        }

        [StructLayout(LayoutKind.Sequential)]
        public unsafe struct UserArray
        {
            public int Count;
            public UserInfo* Users;
        }

        [StructLayout(LayoutKind.Sequential)]
        public unsafe struct AvatarArray
        {
            public int Count;          
            public AvatarInfo* Avatars; 
        }
    }
}

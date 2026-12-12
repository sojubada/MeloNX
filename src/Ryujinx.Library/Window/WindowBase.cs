using Ryujinx.Common.Configuration;
using Ryujinx.Common.Configuration.Hid;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Callbacks;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.GAL.Multithreading;
using Ryujinx.Graphics.Gpu;
using Ryujinx.HLE.HOS.Applets;
using Ryujinx.HLE.HOS.Services.Account.Acc;
using Ryujinx.HLE.HOS.Services.Am.AppletOE.ApplicationProxyService.ApplicationProxy.Types;
using Ryujinx.HLE.UI;
using Ryujinx.Input;
using Ryujinx.Input.HLE;
using Ryujinx.Input.Native;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using AntiAliasing = Ryujinx.Common.Configuration.AntiAliasing;
using ScalingFilter = Ryujinx.Common.Configuration.ScalingFilter;
using Switch = Ryujinx.HLE.Switch;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using System.Buffers.Binary;
// using Ryujinx.Ava.UI.Models;


namespace Ryujinx.Library
{
    abstract partial class WindowBase: IHostUIHandler, IDisposable
    {
        protected const int DefaultWidth = 1280;
        protected const int DefaultHeight = 720;
        private const int TargetFps = 60;

        private static readonly ConcurrentQueue<Action> _mainThreadActions = new();

        public static void QueueMainThreadAction(Action action)
        {
            _mainThreadActions.Enqueue(action);
        }

        public bool _isPaused;
        public ManualResetEvent _pauseEvent;

        public NpadManager NpadManager;
        public TouchScreenManager TouchScreenManager;
        public Switch Device;
        public IRenderer Renderer;

        public IntPtr WindowHandle;

        public IHostUITheme HostUITheme { get; }
        public static int Width { get; private set; }
        public static int Height { get; private set; }
        public int DisplayId { get; set; }
        public bool IsFullscreen { get; set; }
        public bool IsExclusiveFullscreen { get; set; }
        public int ExclusiveFullscreenWidth { get; set; }
        public int ExclusiveFullscreenHeight { get; set; }
        public AntiAliasing AntiAliasing { get; set; }
        public ScalingFilter ScalingFilter { get; set; }
        public int ScalingFilterLevel { get; set; }
        public float MetalFxUpscaleFactor { get; set; } = 2.0f;

        public NativeTouchDriver MouseDriver;
        private readonly InputManager _inputManager;
        private readonly IKeyboard _keyboardInterface;
        private readonly GraphicsDebugLevel _glLogLevel;
        private readonly Stopwatch _chrono;
        private readonly long _ticksPerFrame;
        private readonly CancellationTokenSource _gpuCancellationTokenSource;
        public ManualResetEvent _exitEvent;
        public ManualResetEvent _gpuDoneEvent;
        private readonly AutoResetEvent _inputUpdatedEvent;
        private volatile StatisticsRequest? _latestStatistics;
        private CancellationTokenSource? _statisticsCts;


        private long _ticks;
        public bool _isActive;
        private bool _isStopped;

        public bool _ranFirstFrame;

        private string _gpuDriverName;

        public AspectRatio _aspectRatio;
        private readonly bool _enableMouse;


        public WindowBase(
            InputManager inputManager,
            GraphicsDebugLevel glLogLevel,
            AspectRatio aspectRatio,
            bool enableMouse,
            HideCursorMode hideCursorMode)
        {
            MouseDriver = new NativeTouchDriver(hideCursorMode);
            _inputManager = inputManager;
            _inputManager.SetMouseDriver(MouseDriver);
            NpadManager = _inputManager.CreateNpadManager();
            TouchScreenManager = _inputManager.CreateTouchScreenManager();
            _keyboardInterface = (IKeyboard)_inputManager.KeyboardDriver.GetGamepad("0");
            _glLogLevel = glLogLevel;
            _chrono = new Stopwatch();
            _ticksPerFrame = Stopwatch.Frequency / TargetFps;
            _gpuCancellationTokenSource = new CancellationTokenSource();
            _exitEvent = new ManualResetEvent(false);
            _gpuDoneEvent = new ManualResetEvent(false);
            _inputUpdatedEvent = new AutoResetEvent(false);
            _pauseEvent = new ManualResetEvent(true);
            _aspectRatio = aspectRatio;
            _enableMouse = enableMouse;
            HostUITheme = new NativeHostUiTheme();
            NativeGamepadDriver.OnInputUpdated += SignalInputUpdated;

            Width = DefaultWidth;
            Height = DefaultHeight;
        }

        private void SignalInputUpdated()
        {
            _inputUpdatedEvent.Set();
        }

        public void Initialize(Switch device, List<InputConfig> inputConfigs, bool enableKeyboard, bool enableMouse)
        {
            Device = device;

            IRenderer renderer = Device.Gpu.Renderer;

            if (renderer is ThreadedRenderer tr)
            {
                renderer = tr.BaseRenderer;
            }

            Renderer = renderer;

            NpadManager.Initialize(device, inputConfigs, enableKeyboard, enableMouse);
            TouchScreenManager.Initialize(device);
        }

        [UnmanagedCallersOnly(EntryPoint = "set_view_size")]
        static unsafe void set_view_size(int width, int height)
        {
            Width = width;
            Height = height;


        }

        private void InitializeWindow()
        {
            Width = ExclusiveFullscreenWidth;
            Height = ExclusiveFullscreenHeight;

            MouseDriver.SetClientSize(Width, Height);
        }

        protected abstract void InitializeWindowRenderer();

        protected abstract void InitializeRenderer();

        protected abstract void FinalizeWindowRenderer();

        protected abstract void SwapBuffers();

        private string GetGpuDriverName()
        {
            return Renderer.GetHardwareInfo().GpuDriver;
        }

        private void SetAntiAliasing()
        {
            Renderer?.Window.SetAntiAliasing(AntiAliasing);
        }

        private void SetScalingFilter()
        {
            Renderer?.Window.SetScalingFilter(ScalingFilter);
            Renderer?.Window.SetScalingFilterLevel(ScalingFilterLevel);
            Renderer?.Window.SetMetalFxUpscaleFactor(MetalFxUpscaleFactor);
        }

        public void Render()
        {
            InitializeWindowRenderer();

            Device.Gpu.Renderer.Initialize(_glLogLevel);

            InitializeRenderer();

            SetAntiAliasing();

            SetScalingFilter();

            _gpuDriverName = GetGpuDriverName();

            _ranFirstFrame = false;

            Device.Gpu.Renderer.RunLoop(() =>
            {
                Device.Gpu.SetGpuThread();
                Device.Gpu.InitializeShaderCache(_gpuCancellationTokenSource.Token);

                while (_isActive)
                {
                    if (_isStopped)
                    {
                        return;
                    }

                    _pauseEvent.WaitOne();

                    _ticks += _chrono.ElapsedTicks;

                    _chrono.Restart();

                    if (Device.WaitFifo())
                    {
                        Device.Statistics.RecordFifoStart();
                        Device.ProcessFrame();
                        Device.Statistics.RecordFifoEnd();
                    }

                    if (Device.PresentLoop(SwapBuffers))
                    {
                        if (!_ranFirstFrame)
                        { 
                            _ranFirstFrame = true;
                            SendStatistics(false);
                         }
                        
                    }

                    if (_ticks >= _ticksPerFrame)
                    {
                        string dockedMode = Device.System.State.DockedMode ? "Docked" : "Handheld";
                        float scale = GraphicsConfig.ResScale;
                        if (scale != 1)
                        {
                            dockedMode += $" ({scale}x)";
                        }

                        
                        SendStatistics();

                        /*
                            Device.EnableDeviceVsync,
                            dockedMode,
                            Device.Configuration.AspectRatio.ToText(),
                            $"Game: {Device.Statistics.GetGameFrameRate():00.00} FPS ({Device.Statistics.GetGameFrameTime():00.00} ms)",
                            $"FIFO: {Device.Statistics.GetFifoPercent():0.00} %",
                            $"GPU: {_gpuDriverName}"));
                        */
                        
                        _ticks = Math.Min(_ticks - _ticksPerFrame, _ticksPerFrame);
                    }
                }

                if (Device.Gpu.Renderer is ThreadedRenderer threaded)
                {
                    threaded.FlushThreadedCommands();
                }

                _gpuDoneEvent.Set();
            });

            FinalizeWindowRenderer();
        }

        private int _exitRequested;

        /// <summary>
        /// Asks the main and render loops to stop. Safe to call more than once and from
        /// any thread; it does not block. Resources are released by Dispose() and by the
        /// caller of Execute() after both loops have ended (the device used to be disposed
        /// here first, while the render thread could still be using it).
        /// </summary>
        public void Exit()
        {
            if (Interlocked.Exchange(ref _exitRequested, 1) != 0)
            {
                return;
            }

            _isStopped = true;
            _isActive = false;

            _gpuCancellationTokenSource.Cancel();
            _pauseEvent?.Set();          // a paused render loop would never see the stop
            _inputUpdatedEvent.Set();
        }

        public static void ProcessMainThreadQueue()
        {
            while (_mainThreadActions.TryDequeue(out Action action))
            {
                action();
            }
        }

        public void MainLoop()
        {
            while (_isActive)
            {
                UpdateFrame();

                ProcessMainThreadQueue();

                _inputUpdatedEvent.WaitOne(1);
            }

            _exitEvent.Set();
        }

        private bool UpdateFrame()
        {
            if (!_isActive)
            {
                return true;
            }

            if (_isStopped)
            {
                return false;
            }

            NpadManager.Update();

            bool hasTouch;

            MouseDriver.SetClientSize(Width, Height);

            hasTouch = TouchScreenManager.UpdateMultiTouch(_inputManager.MouseDriver.GetGamepad("") as ITouchScreen, true);

            if (!hasTouch)
            {
                TouchScreenManager.Update(false);
            }

            Device.Hid.DebugPad.Update();

            MouseDriver.UpdatePosition();

            return true;
        }

        public void Execute()
        {
            _chrono.Restart();
            _isActive = true;

            InitializeWindow();

            Thread renderLoopThread = new(Render)
            {
                Name = "GUI.RenderLoop",
            };
            renderLoopThread.Start();

            MainLoop();

            _gpuDoneEvent.WaitOne();
            _gpuDoneEvent.Dispose();

            Exit();
            _exitEvent.Dispose();
        }

        public bool DisplayInputDialog(SoftwareKeyboardUIArgs args, out string userText)
        {
            userText = null;

            if ((OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()))
            {
                string result = null;
                using ManualResetEventSlim inputReceived = new(false);

                bool shown = AlertHelper.ShowAlertWithTextInput(args.HeaderText, args.SubtitleText, args.GuideText, inputText =>
                {
                    result = inputText;
                    inputReceived.Set();
                });

                // No handler in the app: waiting here froze the game at its name screen.
                if (shown)
                {
                    inputReceived.Wait();
                }
                else
                {
                    Ryujinx.Common.Logging.Logger.Warning?.Print(Ryujinx.Common.Logging.LogClass.Application, "Software keyboard: no text input handler, returning the default text");
                }

                userText = result;
            }

            return true;
        }

        public void SendStatistics(bool before = true)
        {
            static double Sanitize(double v) =>
                double.IsFinite(v) ? Math.Round(v, 2) : 0.0;

            Span<byte> bytes = stackalloc byte[33];

            double fps = before ? Sanitize(Device.Statistics.GetGameFrameRate()) : 0d;
            double frameTime = before ? Sanitize(Device.Statistics.GetGameFrameTime()) : 0d;
            double fifo = before ? Sanitize(Device.Statistics.GetFifoPercent())   : 0d;

            BinaryPrimitives.WriteDoubleLittleEndian(bytes[0..],  fps);
            BinaryPrimitives.WriteDoubleLittleEndian(bytes[8..],  frameTime);
            bytes[16] = (byte)(_ranFirstFrame ? 1 : 0);
            BinaryPrimitives.WriteDoubleLittleEndian(bytes[17..], fifo);

            unsafe {
                fixed (byte* ptr = bytes)
                {
                    CallbackRegistry.Invoke("push_statistics", ptr, bytes.Length);
                }
            }
        }

        public bool DisplayMessageDialog(string title, string message)
        {
            if ((OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()))
            {
                Console.WriteLine($"Alert: {title}, message: {message}");

                AlertHelper.ShowAlert(title, message, false);
            }

            return true;
        }
    
        public bool DisplayMessageDialog(ControllerAppletUIArgs args)
        {
            string playerCount = args.PlayerCountMin == args.PlayerCountMax
                ? $"exactly {args.PlayerCountMin}"
                : $"{args.PlayerCountMin}-{args.PlayerCountMax}";

            string message = $"Application requests {playerCount} player(s) with:\n\n"
                           + $"TYPES: {args.SupportedStyles}\n\n"
                           + $"PLAYERS: {string.Join(", ", args.SupportedPlayers)}\n\n"
                           + (args.IsDocked ? "Docked mode set. Handheld is also invalid.\n\n" : "")
                           + "Please reconfigure Input now and then press OK.";

            if (OperatingSystem.IsTvOS())
            {
                // ControllerApplet re-asks in a tight loop while this returns true and
                // the request is not met. tvOS has no input settings screen to change
                // the pads, so the game hung on its title screen writing this message
                // millions of times (device log: 13M lines, 800 MB). Answer like the
                // Switch's controller screen closed with B: the applet returns the pads
                // that are connected and the game decides what to do.
                Console.WriteLine($"Controller Applet: {playerCount} player(s) requested ({args.SupportedStyles}); returning the connected pads");
                return false;
            }

            return DisplayMessageDialog("Controller Applet", message);
        }

        public bool DisplayCabinetDialog(out string userText)
        {
            userText = null;

            if ((OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()))
            {
                string result = null;
                using ManualResetEventSlim inputReceived = new(false);

                AlertHelper.ShowAlertWithTextInput("Amiibo", "Enter a name for the Amiibo", string.Empty, inputText =>
                {
                    result = inputText;
                    inputReceived.Set();
                });

                inputReceived.Wait();
                userText = result;
            }

            return true;
        }

        public void DisplayCabinetMessageDialog()
        {
            DisplayMessageDialog("Amiibo", "Please scan your Amiibo now.");
        }

        public bool DisplayErrorAppletDialog(string title, string message, string[] buttonsText, (uint Module, uint Description)? errorCode = null)
        {
            string errorSuffix = errorCode.HasValue
                ? $"\n\nError Code: {errorCode.Value.Module:X4}-{errorCode.Value.Description:X4}"
                : string.Empty;

            Logger.Error?.Print(LogClass.Application, $"{title}: {message}{errorSuffix}");

            DisplayMessageDialog(title, message + errorSuffix);

            return true;
        }

        public IDynamicTextInputHandler CreateDynamicTextInputHandler()
        {
            return new NativeDynamicTextInputHandler();
        }

        public void ExecuteProgram(Switch device, ProgramSpecifyKind kind, ulong value)
        {
            device.Configuration.UserChannelPersistence.ExecuteProgram(kind, value);

            Exit();
        }

        public Ryujinx.HLE.HOS.Services.Account.Acc.UserProfile ShowPlayerSelectDialog()
        {
            // Local multiplayer (Animal Crossing party play) and games that ask which
            // profile owns a save bring this up. With one profile there is nothing to
            // choose, so the old behaviour stands and nothing pops up mid-game.
            if (OperatingSystem.IsIOS() || OperatingSystem.IsTvOS())
            {
                Ryujinx.HLE.HOS.Services.Account.Acc.AccountManager accounts = Library.Accounts;

                if (accounts != null)
                {
                    Ryujinx.HLE.HOS.Services.Account.Acc.UserProfile[] profiles = accounts.GetAllUsers().ToArray();

                    if (profiles.Length > 1)
                    {
                        Ryujinx.HLE.HOS.Services.Account.Acc.UserId openedId = accounts.LastOpenedUser?.UserId ?? default;

                        AlertHelper.UserSelectEntry[] entries = new AlertHelper.UserSelectEntry[profiles.Length];

                        for (int i = 0; i < profiles.Length; i++)
                        {
                            entries[i] = new AlertHelper.UserSelectEntry
                            {
                                UserId = profiles[i].UserId.ToString(),
                                Name = profiles[i].Name ?? string.Empty,
                                IsOpened = profiles[i].UserId == openedId
                            };
                        }

                        string picked = null;
                        using ManualResetEventSlim pickReceived = new(false);

                        bool shown = AlertHelper.ShowUserSelect("플레이어 선택", entries, userId =>
                        {
                            picked = userId;
                            pickReceived.Set();
                        });

                        // No handler in the app: waiting here would freeze the game.
                        if (shown)
                        {
                            pickReceived.Wait();

                            Ryujinx.HLE.HOS.Services.Account.Acc.UserProfile selected =
                                profiles.FirstOrDefault(profile => profile.UserId.ToString() == picked);

                            if (selected != null)
                            {
                                Ryujinx.Common.Logging.Logger.Info?.Print(Ryujinx.Common.Logging.LogClass.Application, $"Player select: {selected.Name}");

                                return selected;
                            }

                            // Cancelled: tell the game instead of leaving it waiting.
                            Ryujinx.Common.Logging.Logger.Info?.Print(Ryujinx.Common.Logging.LogClass.Application, "Player select: cancelled");

                            return null;
                        }

                        Ryujinx.Common.Logging.Logger.Warning?.Print(Ryujinx.Common.Logging.LogClass.Application, "Player select: no handler in the app, using the current user");
                    }
                }
            }

            return AccountSaveDataManager.GetLastUsedUser();
        }

        public void TakeScreenshot()
        {
            Logger.Warning?.Print(LogClass.Application, "TakeScreenshot is not supported in headless mode.");
        }

        public void Dispose()
        {
            Dispose(true);
        }

        protected virtual void Dispose(bool disposing)
        {
            if (disposing)
            {
                _isActive = false;
                _inputUpdatedEvent.Set();
                NativeGamepadDriver.OnInputUpdated -= SignalInputUpdated;   // also covers the old Exit() unsubscribe
                TouchScreenManager?.Dispose();
                NpadManager.Dispose();
            }
        }

        internal sealed class StatisticsRequest
        {
            public double FPS { get; set; } = 0d;
            public double FrameTime { get; set; } = 0d;
            public bool Started { get; set; } = false;
            public double FIFO { get; set; } = 0d;
        }
    }
}

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;

namespace CokacRemoteViewer
{
    /// <summary>
    /// Takes the keyboard while the remote screen is in front, with a low-level keyboard hook:
    /// it sees each key before Windows acts on it, so Alt+Tab, the Windows key, Ctrl+Esc and
    /// the like can go to the host. The hook exists only while the viewer is in front.
    ///
    /// The hook runs on a thread of its own. Windows waits for it on every key and drops a
    /// hook that is slow to answer, so it must not depend on what the window is doing.
    /// </summary>
    public sealed class KeyCapture : IDisposable
    {
        /// <summary>A key for the host. Called on the window's thread, in order.</summary>
        public event Action<Forward> Forwarded;
        public event Action NativePaste;
        public event Action Released;
        public event Action StateChanged;

        public bool Armed { get { lock (gate) return router.Armed; } }
        public bool HookFailed { get; private set; }
        /// <summary>The page shows the remote screen and this app is in front.</summary>
        public bool RemoteInFront { get { return active && remoteShowing; } }

        private readonly object gate = new object();
        private readonly KeyRouter router = new KeyRouter();
        private readonly HashSet<int> loggedDown = new HashSet<int>();
        private readonly SynchronizationContext window;
        private readonly HookProc callback; // kept from the garbage collector while Windows holds it
        private readonly ManualResetEvent threadReady = new ManualResetEvent(false);
        private readonly System.Windows.Forms.Timer leftoverTimer;
        private uint threadId;
        private IntPtr hook;                // hook thread only
        private volatile bool hookWanted;
        private IntPtr viewerWindow;
        private bool active, remoteShowing, released;
        private int suspendCount;

        public KeyCapture()
        {
            window = SynchronizationContext.Current;
            callback = OnKey;
            leftoverTimer = new System.Windows.Forms.Timer { Interval = 3000 };
            leftoverTimer.Tick += delegate
            {
                // The release of a key taken from Windows never came.
                leftoverTimer.Stop();
                lock (gate) router.ForgetSwallowedKeys();
                UpdateHook();
            };
            var thread = new Thread(HookThread) { IsBackground = true, Name = "keyboard hook", Priority = ThreadPriority.AboveNormal };
            thread.Start();
            threadReady.WaitOne();
        }

        // Everything down to the event handling is called on the window's thread.

        /// <summary>Whether the viewer window is the foreground window and not minimized.</summary>
        public void SetActive(bool value, IntPtr handle)
        {
            lock (gate) viewerWindow = handle;
            if (value == active) return;
            active = value;
            Log.Write("viewer window " + (value ? "active" : "inactive"));
            if (value) released = false;
            Update();
        }

        public void SetRemoteShowing(bool value)
        {
            if (value == remoteShowing) return;
            remoteShowing = value;
            Log.Write("remote screen " + (value ? "showing" : "not showing"));
            Update();
        }

        /// <summary>Leaves the keyboard to a dialog or menu of this app while it is open.</summary>
        public void BeginSuspend(string reason)
        {
            suspendCount++;
            Log.Write("local dialog opened: " + reason);
            Update();
        }

        public void EndSuspend(string reason)
        {
            suspendCount = Math.Max(0, suspendCount - 1);
            Log.Write("local dialog closed: " + reason);
            Update();
        }

        /// <summary>The PC was locked: the releases of held keys go to the lock screen.</summary>
        public void KeysLost()
        {
            LetGo();
            lock (gate) router.ForgetSwallowedKeys();
            UpdateHook();
        }

        public void Dispose()
        {
            leftoverTimer.Dispose();
            hookWanted = false;
            NativeMethods.PostThreadMessage(threadId, NativeMethods.WM_QUIT, IntPtr.Zero, IntPtr.Zero);
        }

        private void Update()
        {
            bool shouldArm = active && remoteShowing && suspendCount == 0 && !released;
            if (shouldArm != Armed)
            {
                if (shouldArm)
                {
                    List<int> held = Enumerable.Range(0x08, 0xF7)
                        // 0x10-0x12 repeat what the left and right keys of their own say.
                        .Where(vk => (vk < 0x10 || vk > 0x12) && NativeMethods.GetAsyncKeyState(vk) < 0).ToList();
                    bool caps = (NativeMethods.GetKeyState(0x14) & 1) != 0;
                    lock (gate) router.Arm(held, caps);
                    if (held.Count > 0) Log.Write("held before capture: " + string.Join(" ", held.Select(vk => "0x" + vk.ToString("x2"))));
                }
                else
                {
                    lock (gate) router.Disarm();
                    LetGo();
                }
                Log.Write("armed=" + shouldArm + " (active=" + active + " remoteShowing=" + remoteShowing +
                          " suspend=" + suspendCount + " released=" + released + ")");
            }
            UpdateHook();
            if (StateChanged != null) StateChanged();
        }

        private void LetGo()
        {
            List<Forward> held;
            lock (gate)
            {
                held = router.ReleaseHeldKeys();
                loggedDown.Clear();
            }
            foreach (Forward forward in held) Send(forward);
        }

        private void Send(Forward forward)
        {
            if (Forwarded != null) Forwarded(forward);
        }

        /// <summary>
        /// The hook stays a little longer than capture if a key it took is still down, so that
        /// its repeats do not land in the app that comes next.
        /// </summary>
        private void UpdateHook()
        {
            bool leftover;
            lock (gate) leftover = !router.Armed && router.IsTracking;
            leftoverTimer.Stop();
            if (leftover) leftoverTimer.Start();
            bool wanted = active || leftover;
            if (wanted == hookWanted) return;
            hookWanted = wanted;
            // Hooks are called newest first. Making a new one each time the viewer comes to the
            // front puts it ahead of the other programs' hooks.
            NativeMethods.PostThreadMessage(threadId, NativeMethods.WM_APP, IntPtr.Zero, IntPtr.Zero);
        }

        // Hook thread.

        private void HookThread()
        {
            NativeMethods.MSG message;
            NativeMethods.PeekMessage(out message, IntPtr.Zero, 0, 0, 0); // makes the message queue
            threadId = NativeMethods.GetCurrentThreadId();
            threadReady.Set();
            while (NativeMethods.GetMessage(out message, IntPtr.Zero, 0, 0) > 0)
            {
                if (message.message != NativeMethods.WM_APP) continue;
                if (hookWanted && hook == IntPtr.Zero)
                {
                    hook = NativeMethods.SetWindowsHookEx(NativeMethods.WH_KEYBOARD_LL, callback,
                                                          NativeMethods.GetModuleHandle(null), 0);
                    bool failed = hook == IntPtr.Zero;
                    Log.Write(failed ? "keyboard hook failed: " + new Win32Exception().Message : "keyboard hook installed");
                    window.Post(delegate
                    {
                        HookFailed = failed;
                        if (StateChanged != null) StateChanged();
                    }, null);
                }
                else if (!hookWanted) Unhook();
            }
            Unhook();
        }

        private void Unhook()
        {
            if (hook == IntPtr.Zero) return;
            NativeMethods.UnhookWindowsHookEx(hook);
            hook = IntPtr.Zero;
            Log.Write("keyboard hook removed");
        }

        private IntPtr OnKey(int code, IntPtr wParam, IntPtr lParam)
        {
            if (code == 0)
            {
                var key = (NativeMethods.KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(NativeMethods.KBDLLHOOKSTRUCT));
                if (Handle(key)) return new IntPtr(1);
            }
            return NativeMethods.CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
        }

        /// <summary>True if Windows must not see the event.</summary>
        private bool Handle(NativeMethods.KBDLLHOOKSTRUCT key)
        {
            bool down = (key.flags & NativeMethods.LLKHF_UP) == 0;
            int vk = (int)key.vkCode;
            int scan = (int)key.scanCode;
            if (scan == 0)
            {
                // Media keys, and programs that type for the user, may give no scan code.
                scan = (int)NativeMethods.MapVirtualKey(key.vkCode, NativeMethods.MAPVK_VK_TO_VSC_EX);
                if (scan == 0) scan = 0x10000 | vk; // no such key on a keyboard: known by its virtual key only
            }
            else if ((key.flags & NativeMethods.LLKHF_EXTENDED) != 0) scan |= 0xE000;

            Outcome outcome;
            bool log, armed, done;
            lock (gate)
            {
                armed = router.Armed;
                // The window may have gone to the back a moment ago without having said so yet.
                bool foreground = NativeMethods.GetForegroundWindow() == viewerWindow;
                if (!router.IsTracking && !(armed && foreground)) return false;
                if (armed && !foreground && down) return false;
                outcome = router.Route(scan, vk, down);
                log = ShouldLog(scan, vk, down, outcome);
                done = !router.Armed && !router.IsTracking;
            }
            if (log)
                Log.Write("key " + (down ? "down" : "up") + " vk=0x" + vk.ToString("x2") + " scan=0x" + scan.ToString("x") +
                          " armed=" + armed + " consume=" + outcome.Consume +
                          " forwards=[" + string.Join(" ", outcome.Forwards) + "]");
            if (outcome.Forwards.Count > 0 || outcome.Release)
                window.Post(delegate { Deliver(outcome); }, null);
            if (done) window.Post(delegate { UpdateHook(); }, null); // the last leftover key is up
            return outcome.Consume;
        }

        /// <summary>
        /// Logged: Ctrl and Windows key chords and modifiers. Plain typing is never written to
        /// the log (it may be a password typed on the host).
        /// </summary>
        private bool ShouldLog(int scan, int vk, bool down, Outcome outcome)
        {
            if (outcome.Forwards.Any(f => KeyRouter.IsModifier(f.Entry)) || outcome.Release) return !outcome.Forwards.Any(f => f.IsRepeat);
            bool chord = (router.Modifiers & (Modifiers.Control | Modifiers.Meta)) != 0;
            if (!down) return loggedDown.Remove(scan);
            return chord && outcome.Forwards.Count > 0 && loggedDown.Add(scan);
        }

        /// <summary>On the window's thread.</summary>
        private void Deliver(Outcome outcome)
        {
            foreach (Forward forward in outcome.Forwards) Send(forward);
            if (outcome.NativePaste && NativePaste != null) NativePaste();
            if (outcome.Release)
            {
                Log.Write("release chord: handing the keyboard back to Windows");
                released = true;
                Update();
                if (Released != null) Released();
            }
        }

        public delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);
    }

    internal static class NativeMethods
    {
        public const int WH_KEYBOARD_LL = 13;
        public const uint WM_QUIT = 0x0012, WM_APP = 0x8000;
        public const uint LLKHF_EXTENDED = 0x01, LLKHF_UP = 0x80;
        public const uint MAPVK_VK_TO_VSC_EX = 4;

        [StructLayout(LayoutKind.Sequential)]
        public struct KBDLLHOOKSTRUCT
        {
            public uint vkCode, scanCode, flags, time;
            public IntPtr extraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MSG
        {
            public IntPtr hwnd;
            public uint message;
            public IntPtr wParam, lParam;
            public uint time;
            public int x, y;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern IntPtr SetWindowsHookEx(int id, KeyCapture.HookProc callback, IntPtr module, uint threadId);
        [DllImport("user32.dll")]
        public static extern bool UnhookWindowsHookEx(IntPtr hook);
        [DllImport("user32.dll")]
        public static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        public static extern IntPtr GetModuleHandle(string name);
        [DllImport("kernel32.dll")]
        public static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")]
        public static extern int GetMessage(out MSG message, IntPtr window, uint min, uint max);
        [DllImport("user32.dll")]
        public static extern bool PeekMessage(out MSG message, IntPtr window, uint min, uint max, uint remove);
        [DllImport("user32.dll")]
        public static extern bool PostThreadMessage(uint threadId, uint message, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")]
        public static extern short GetAsyncKeyState(int vk);
        [DllImport("user32.dll")]
        public static extern short GetKeyState(int vk);
        [DllImport("user32.dll")]
        public static extern uint MapVirtualKey(uint code, uint mapType);
        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();
    }
}

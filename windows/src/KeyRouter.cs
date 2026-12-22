using System;
using System.Collections.Generic;
using System.Linq;

namespace CokacRemoteViewer
{
    [Flags]
    public enum Modifiers
    {
        None = 0,
        Shift = 1,
        Control = 2,
        Alt = 4,
        Meta = 8,
        CapsLock = 16,
        All = Shift | Control | Alt | Meta,
    }

    public sealed class Forward
    {
        public readonly KeyMap.Entry Entry;
        public readonly bool Down;
        public readonly bool IsRepeat;
        public readonly Modifiers Modifiers;

        public Forward(KeyMap.Entry entry, bool down, bool isRepeat, Modifiers modifiers)
        {
            Entry = entry;
            Down = down;
            IsRepeat = isRepeat;
            Modifiers = modifiers;
        }

        public override string ToString()
        {
            return (Down ? "+" : "-") + Entry.Code + (IsRepeat ? "*" : "");
        }
    }

    public sealed class Outcome
    {
        public bool Consume;
        public List<Forward> Forwards = new List<Forward>();
        /// <summary>The release chord was pressed: hand the keyboard back to Windows.</summary>
        public bool Release;
        /// <summary>Ctrl+V was forwarded: the app should also trigger a native paste in the page.</summary>
        public bool NativePaste;
    }

    /// <summary>
    /// Decides, for every keyboard event, whether Windows may see it or whether it goes to
    /// the host. No Windows API in here, so the rules can be unit tested.
    ///
    /// Rule: while armed, nothing reaches Windows. Keys the host understands are forwarded,
    /// the rest are dropped. The one exception is the release chord Ctrl+Alt+Shift+Win+Esc.
    ///
    /// Windows does not learn about a key whose press the hook ate, so its own modifier
    /// state cannot be used while armed: the router keeps that state itself.
    /// </summary>
    public sealed class KeyRouter
    {
        private readonly Dictionary<int, KeyMap.Entry> forwardedDown = new Dictionary<int, KeyMap.Entry>();
        private readonly HashSet<int> swallowedDown = new HashSet<int>();
        /// <summary>Virtual keys that were already down when capture was armed.</summary>
        private readonly HashSet<int> heldBefore = new HashSet<int>();
        private bool capsLockOn;

        public bool Armed { get; private set; }

        /// <summary>Whether releases are still owed for keys whose press this router took.</summary>
        public bool IsTracking { get { return forwardedDown.Count + swallowedDown.Count > 0; } }

        public Modifiers Modifiers
        {
            get
            {
                Modifiers result = capsLockOn ? Modifiers.CapsLock : Modifiers.None;
                foreach (KeyMap.Entry entry in forwardedDown.Values) result |= ModifierOf(entry);
                foreach (int vk in heldBefore) result |= ModifierOf(vk);
                return result;
            }
        }

        public void Arm(IEnumerable<int> heldVirtualKeys, bool capsLock)
        {
            if (Armed) return;
            Armed = true;
            capsLockOn = capsLock;
            heldBefore.Clear();
            heldBefore.UnionWith(heldVirtualKeys);
        }

        public void Disarm()
        {
            Armed = false;
            heldBefore.Clear();
        }

        /// <summary>
        /// Lets go of every key still held on the host. Windows never saw those presses, so
        /// what the keys still send (repeats, the release) is eaten.
        /// </summary>
        public List<Forward> ReleaseHeldKeys()
        {
            List<Forward> result = forwardedDown
                .OrderBy(pair => ModifierOf(pair.Value) != Modifiers.None).ThenBy(pair => pair.Key)
                .Select(pair => new Forward(pair.Value, false, false, Modifiers.None)).ToList();
            swallowedDown.UnionWith(forwardedDown.Keys);
            forwardedDown.Clear();
            return result;
        }

        /// <summary>Forgets keys whose release will never be seen (the PC was locked, for example).</summary>
        public void ForgetSwallowedKeys()
        {
            swallowedDown.Clear();
        }

        /// <param name="scan">Set 1 scan code, extended keys as 0xE0xx.</param>
        public Outcome Route(int scan, int vk, bool down)
        {
            // Not keys: the Ctrl that Windows adds in front of AltGr and the Shift it adds
            // around the numeric keypad.
            if ((scan & 0x0F00) == 0x0200) return new Outcome { Consume = Armed };
            return down ? KeyDown(scan, vk) : KeyUp(scan, vk);
        }

        private Outcome KeyDown(int scan, int vk)
        {
            KeyMap.Entry entry;
            if (forwardedDown.TryGetValue(scan, out entry))
            {
                var repeat = new Outcome { Consume = true };
                if (!IsToggleOrModifier(entry)) repeat.Forwards.Add(new Forward(entry, true, true, Modifiers));
                return repeat;
            }
            if (swallowedDown.Contains(scan)) return new Outcome { Consume = true };
            if (!Armed) return new Outcome();
            // Auto-repeat of a key Windows saw going down. It is not a new press.
            if (heldBefore.Contains(vk)) return new Outcome { Consume = true };

            if (scan == KeyMap.Escape && (Modifiers & Modifiers.All) == Modifiers.All)
            {
                swallowedDown.Add(scan);
                return new Outcome { Consume = true, Release = true };
            }

            entry = KeyMap.Find(scan, vk);
            if (entry == null)
            {
                swallowedDown.Add(scan);
                return new Outcome { Consume = true };
            }

            var outcome = new Outcome { Consume = true };
            if (scan == KeyMap.HangulMakeOnly || scan == KeyMap.HanjaMakeOnly)
            {
                // No release will come, so send both now.
                outcome.Forwards.Add(new Forward(entry, true, false, Modifiers));
                outcome.Forwards.Add(new Forward(entry, false, false, Modifiers));
                return outcome;
            }
            if (scan == KeyMap.CapsLock) capsLockOn = !capsLockOn;
            forwardedDown.Add(scan, entry);
            Modifiers now = Modifiers;
            outcome.Forwards.Add(new Forward(entry, true, false, now));
            // The chords for which the page waits for a paste event (web/input.js).
            outcome.NativePaste = scan == KeyMap.KeyV
                && (now & (Modifiers.Control | Modifiers.Alt | Modifiers.Meta)) == Modifiers.Control;
            return outcome;
        }

        private Outcome KeyUp(int scan, int vk)
        {
            if (swallowedDown.Remove(scan)) return new Outcome { Consume = true };
            KeyMap.Entry entry;
            if (forwardedDown.TryGetValue(scan, out entry))
            {
                forwardedDown.Remove(scan);
                var outcome = new Outcome { Consume = true };
                outcome.Forwards.Add(new Forward(entry, false, false, Modifiers));
                return outcome;
            }
            // Pressed before arming: Windows saw the press, so let it see the release.
            heldBefore.Remove(vk);
            return new Outcome();
        }

        public static bool IsModifier(KeyMap.Entry entry)
        {
            return ModifierOf(entry) != Modifiers.None;
        }

        private static bool IsToggleOrModifier(KeyMap.Entry entry)
        {
            return IsModifier(entry) || entry.Code == "CapsLock" || entry.Code == "NumLock"
                || entry.Code == "ScrollLock" || entry.Key == "HangulMode" || entry.Key == "HanjaMode";
        }

        private static Modifiers ModifierOf(KeyMap.Entry entry)
        {
            switch (entry.Key)
            {
                case "Shift": return Modifiers.Shift;
                case "Control": return Modifiers.Control;
                case "Alt": return Modifiers.Alt;
                case "Meta": return Modifiers.Meta;
                default: return Modifiers.None;
            }
        }

        private static Modifiers ModifierOf(int vk)
        {
            switch (vk)
            {
                case 0xA0: case 0xA1: return Modifiers.Shift;
                case 0xA2: case 0xA3: return Modifiers.Control;
                case 0xA4: case 0xA5: return Modifiers.Alt;
                case 0x5B: case 0x5C: return Modifiers.Meta;
                default: return Modifiers.None;
            }
        }
    }
}

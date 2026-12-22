using System.Collections.Generic;

namespace CokacRemoteViewer
{
    /// <summary>
    /// Windows scan codes (set 1, extended keys as 0xE0xx) to W3C KeyboardEvent.code / key
    /// values, which is what the host's web viewer sends to the host. Scan codes name the
    /// physical key, so the result does not depend on the keyboard layout of this PC.
    /// </summary>
    public static class KeyMap
    {
        public sealed class Entry
        {
            public readonly string Code;
            public readonly string Key;
            public readonly string ShiftedKey;
            public readonly int LegacyKeyCode;
            public readonly int Location;

            public Entry(string code, string key, string shiftedKey, int legacyKeyCode, int location)
            {
                Code = code;
                Key = key;
                ShiftedKey = shiftedKey ?? key;
                LegacyKeyCode = legacyKeyCode;
                Location = location;
            }
        }

        public const int Escape = 0x01;
        public const int KeyV = 0x2F;
        public const int CapsLock = 0x3A;
        /// <summary>Korean keyboards that send only the press of these two keys, never the release.</summary>
        public const int HanjaMakeOnly = 0xF1;
        public const int HangulMakeOnly = 0xF2;

        public const int VkHangul = 0x15;
        public const int VkHanja = 0x19;

        public static readonly Dictionary<int, Entry> Keys = Build();

        /// <summary>The entry for a key, or null if the host has no code for it.</summary>
        public static Entry Find(int scan, int vk)
        {
            Entry entry;
            if (!Keys.TryGetValue(scan, out entry)) return null;
            // On most Korean PCs the right Alt and Ctrl keys are the Hangul and Hanja keys.
            // Chromium reports those as code=AltRight key=HangulMode, and the host's page
            // relies on that to tell them from a real right Alt.
            if (vk == VkHangul) return new Entry(entry.Code, "HangulMode", null, vk, entry.Location);
            if (vk == VkHanja) return new Entry(entry.Code, "HanjaMode", null, vk, entry.Location);
            return entry;
        }

        private static Dictionary<int, Entry> Build()
        {
            var map = new Dictionary<int, Entry>();

            Row(map, 0x10, "qwertyuiop");
            Row(map, 0x1E, "asdfghjkl");
            Row(map, 0x2C, "zxcvbnm");

            const string digits = "1234567890", shifted = "!@#$%^&*()";
            for (int i = 0; i < digits.Length; i++)
                Add(map, 0x02 + i, "Digit" + digits[i], digits[i].ToString(), shifted[i].ToString(), digits[i]);

            Add(map, 0x0C, "Minus", "-", "_", 189);
            Add(map, 0x0D, "Equal", "=", "+", 187);
            Add(map, 0x1A, "BracketLeft", "[", "{", 219);
            Add(map, 0x1B, "BracketRight", "]", "}", 221);
            Add(map, 0x2B, "Backslash", "\\", "|", 220);
            Add(map, 0x27, "Semicolon", ";", ":", 186);
            Add(map, 0x28, "Quote", "'", "\"", 222);
            Add(map, 0x33, "Comma", ",", "<", 188);
            Add(map, 0x34, "Period", ".", ">", 190);
            Add(map, 0x35, "Slash", "/", "?", 191);
            Add(map, 0x29, "Backquote", "`", "~", 192);
            Add(map, 0x56, "IntlBackslash", "\\", "|", 226);
            Add(map, 0x73, "IntlRo", "\\", "_", 193);
            Add(map, 0x7D, "IntlYen", "\\", "|", 255);
            Add(map, 0x70, "KanaMode", "KanaMode", null, 21);
            Add(map, 0x79, "Convert", "Convert", null, 28);
            Add(map, 0x7B, "NonConvert", "NonConvert", null, 29);
            foreach (int scan in new[] { 0x72, HangulMakeOnly }) Add(map, scan, "Lang1", "HangulMode", null, VkHangul);
            foreach (int scan in new[] { 0x71, HanjaMakeOnly }) Add(map, scan, "Lang2", "HanjaMode", null, VkHanja);

            Add(map, 0x1C, "Enter", "Enter", null, 13);
            Add(map, 0x0F, "Tab", "Tab", null, 9);
            Add(map, 0x39, "Space", " ", null, 32);
            Add(map, 0x0E, "Backspace", "Backspace", null, 8);
            Add(map, Escape, "Escape", "Escape", null, 27);
            Add(map, 0xE053, "Delete", "Delete", null, 46);
            Add(map, 0xE052, "Insert", "Insert", null, 45);
            Add(map, 0xE047, "Home", "Home", null, 36);
            Add(map, 0xE04F, "End", "End", null, 35);
            Add(map, 0xE049, "PageUp", "PageUp", null, 33);
            Add(map, 0xE051, "PageDown", "PageDown", null, 34);
            Add(map, 0xE04B, "ArrowLeft", "ArrowLeft", null, 37);
            Add(map, 0xE04D, "ArrowRight", "ArrowRight", null, 39);
            Add(map, 0xE050, "ArrowDown", "ArrowDown", null, 40);
            Add(map, 0xE048, "ArrowUp", "ArrowUp", null, 38);
            Add(map, 0xE05D, "ContextMenu", "ContextMenu", null, 93);
            Add(map, 0xE037, "PrintScreen", "PrintScreen", null, 44);
            Add(map, 0x54, "PrintScreen", "PrintScreen", null, 44);   // with Alt held
            Add(map, 0x46, "ScrollLock", "ScrollLock", null, 145);
            Add(map, 0x45, "Pause", "Pause", null, 19);
            Add(map, 0xE046, "Pause", "Pause", null, 19);             // with Ctrl held

            Add(map, 0xE05B, "MetaLeft", "Meta", null, 91, 1);
            Add(map, 0xE05C, "MetaRight", "Meta", null, 92, 2);
            Add(map, 0x2A, "ShiftLeft", "Shift", null, 16, 1);
            Add(map, 0x36, "ShiftRight", "Shift", null, 16, 2);
            Add(map, 0xE036, "ShiftRight", "Shift", null, 16, 2);     // how the hook reports it
            Add(map, 0x38, "AltLeft", "Alt", null, 18, 1);
            Add(map, 0xE038, "AltRight", "Alt", null, 18, 2);
            Add(map, 0x1D, "ControlLeft", "Control", null, 17, 1);
            Add(map, 0xE01D, "ControlRight", "Control", null, 17, 2);
            Add(map, CapsLock, "CapsLock", "CapsLock", null, 20);

            Add(map, 0xE030, "AudioVolumeUp", "AudioVolumeUp", null, 175);
            Add(map, 0xE02E, "AudioVolumeDown", "AudioVolumeDown", null, 174);
            Add(map, 0xE020, "AudioVolumeMute", "AudioVolumeMute", null, 173);
            Add(map, 0xE022, "MediaPlayPause", "MediaPlayPause", null, 179);
            Add(map, 0xE024, "MediaStop", "MediaStop", null, 178);
            Add(map, 0xE019, "MediaTrackNext", "MediaTrackNext", null, 176);
            Add(map, 0xE010, "MediaTrackPrevious", "MediaTrackPrevious", null, 177);

            int[] functionKeys = {
                0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58,
                0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x76,
            };
            for (int i = 0; i < functionKeys.Length; i++)
                Add(map, functionKeys[i], "F" + (i + 1), "F" + (i + 1), null, 112 + i);

            int[] numpadDigits = { 0x52, 0x4F, 0x50, 0x51, 0x4B, 0x4C, 0x4D, 0x47, 0x48, 0x49 };
            for (int i = 0; i < numpadDigits.Length; i++)
                Add(map, numpadDigits[i], "Numpad" + i, i.ToString(), null, 96 + i, 3);
            Add(map, 0x53, "NumpadDecimal", ".", null, 110, 3);
            Add(map, 0x37, "NumpadMultiply", "*", null, 106, 3);
            Add(map, 0x4E, "NumpadAdd", "+", null, 107, 3);
            Add(map, 0xE035, "NumpadDivide", "/", null, 111, 3);
            Add(map, 0x4A, "NumpadSubtract", "-", null, 109, 3);
            Add(map, 0x59, "NumpadEqual", "=", null, 187, 3);
            Add(map, 0x7E, "NumpadComma", ",", null, 194, 3);
            Add(map, 0xE01C, "NumpadEnter", "Enter", null, 13, 3);
            Add(map, 0xE045, "NumLock", "NumLock", null, 144, 3);

            return map;
        }

        private static void Row(Dictionary<int, Entry> map, int firstScan, string letters)
        {
            for (int i = 0; i < letters.Length; i++)
            {
                string upper = letters[i].ToString().ToUpperInvariant();
                Add(map, firstScan + i, "Key" + upper, letters[i].ToString(), upper, upper[0]);
            }
        }

        private static void Add(Dictionary<int, Entry> map, int scan, string code, string key, string shifted,
                                int legacy, int location = 0)
        {
            map.Add(scan, new Entry(code, key, shifted, legacy, location));
        }
    }
}

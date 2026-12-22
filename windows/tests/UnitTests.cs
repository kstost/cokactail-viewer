using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using CokacRemoteViewer;

/// <summary>Built and run by "build.ps1 -Test". No test framework: a failed check throws.</summary>
internal static class UnitTests
{
    private const int A = 0x1E, C = 0x2E, V = 0x2F, Tab = 0x0F, Esc = 0x01, Caps = 0x3A;
    private const int Ctrl = 0x1D, Shift = 0x2A, Alt = 0x38, RightAlt = 0xE038, Win = 0xE05B;

    private static int Main()
    {
        int failed = 0;
        foreach (MethodInfo test in typeof(UnitTests).GetMethods(BindingFlags.NonPublic | BindingFlags.Static)
                     .Where(m => m.Name.StartsWith("Test")))
        {
            try { test.Invoke(null, null); Console.WriteLine("ok    " + test.Name); }
            catch (TargetInvocationException e) { failed++; Console.WriteLine("FAIL  " + test.Name + ": " + e.InnerException); }
        }
        return failed == 0 ? 0 : 1;
    }

    private static KeyRouter Armed(params int[] held)
    {
        var router = new KeyRouter();
        router.Arm(held, false);
        return router;
    }

    private static string Codes(Outcome outcome) { return string.Join(" ", outcome.Forwards); }

    private static void Equal<T>(T expected, T actual)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new Exception("expected <" + expected + ">, got <" + actual + ">");
    }

    private static void TestUnarmedPassesEverything()
    {
        var router = new KeyRouter();
        foreach (int scan in new[] { A, Win, Esc, 0xE030 })
        {
            Equal(false, router.Route(scan, 0, true).Consume);
            Equal(false, router.Route(scan, 0, false).Consume);
        }
        Equal(false, router.IsTracking);
    }

    private static void TestPressRepeatAndReleaseGoToTheHost()
    {
        KeyRouter router = Armed();
        Outcome down = router.Route(A, 0x41, true);
        Equal(true, down.Consume);
        Equal("+KeyA", Codes(down));
        Equal("+KeyA*", Codes(router.Route(A, 0x41, true)));
        Equal(true, router.IsTracking);
        Equal("-KeyA", Codes(router.Route(A, 0x41, false)));
        Equal(false, router.IsTracking);
    }

    private static void TestAltTabAndTheWindowsKeyGoToTheHost()
    {
        KeyRouter router = Armed();
        Equal("+AltLeft", Codes(router.Route(Alt, 0xA4, true)));
        Outcome tab = router.Route(Tab, 0x09, true);
        Equal(true, tab.Consume);
        Equal(Modifiers.Alt, tab.Forwards[0].Modifiers);
        Equal("-AltLeft", Codes(router.Route(Alt, 0xA4, false)));
        Equal("-Tab", Codes(router.Route(Tab, 0x09, false)));
        Equal("+MetaLeft", Codes(router.Route(Win, 0x5B, true)));
        Equal(true, router.Route(Win, 0x5B, false).Consume);
    }

    private static void TestHeldModifiersDoNotRepeat()
    {
        KeyRouter router = Armed();
        router.Route(Ctrl, 0xA2, true);
        Outcome again = router.Route(Ctrl, 0xA2, true);
        Equal(true, again.Consume);
        Equal("", Codes(again));
    }

    private static void TestAKeyPressedBeforeArmingIsLeftToWindows()
    {
        KeyRouter router = Armed(0x0D, 0xA2);
        // Its repeats are not new presses for the host, and Windows gets the release it waits for.
        Outcome repeat = router.Route(0x1C, 0x0D, true);
        Equal(true, repeat.Consume);
        Equal("", Codes(repeat));
        Equal(false, router.Route(0x1C, 0x0D, false).Consume);
        Equal("+Enter", Codes(router.Route(0x1C, 0x0D, true)));
        // A modifier held since before still counts.
        Equal(Modifiers.Control, router.Route(C, 0x43, true).Forwards[0].Modifiers);
        Equal(false, router.Route(Ctrl, 0xA2, false).Consume);
        Equal(Modifiers.None, router.Modifiers);
    }

    private static void TestKeysWithoutAHostCodeAreDropped()
    {
        KeyRouter router = Armed();
        const int browserHome = 0xE032;
        Equal(true, router.Route(browserHome, 0xAC, true).Consume);
        Equal("", Codes(router.Route(browserHome, 0xAC, true)));
        Equal(true, router.Route(browserHome, 0xAC, false).Consume);
        Equal(false, router.IsTracking);
    }

    private static void TestReleaseChordHandsTheKeyboardBack()
    {
        KeyRouter router = Armed();
        router.Route(Ctrl, 0xA2, true);
        router.Route(Alt, 0xA4, true);
        router.Route(Shift, 0xA0, true);
        Equal(false, router.Route(A, 0x41, true).Release);
        router.Route(A, 0x41, false);
        router.Route(Win, 0x5B, true);
        Outcome chord = router.Route(Esc, 0x1B, true);
        Equal(true, chord.Release);
        Equal(true, chord.Consume);
        Equal("", Codes(chord));

        router.Disarm();
        List<Forward> released = router.ReleaseHeldKeys();
        Equal("-ControlLeft -ShiftLeft -AltLeft -MetaLeft", string.Join(" ", released));
        Equal(0, router.ReleaseHeldKeys().Count);
        // The keys are still down. Windows never saw them, so it is not shown the rest either.
        Equal(true, router.Route(Esc, 0x1B, true).Consume);
        foreach (int scan in new[] { Esc, Ctrl, Alt, Shift, Win })
        {
            Outcome up = router.Route(scan, 0, false);
            Equal(true, up.Consume);
            Equal("", Codes(up));
        }
        Equal(false, router.IsTracking);
        Equal(false, router.Route(A, 0x41, true).Consume);
    }

    private static void TestEscapeWithFewerModifiersGoesToTheHost()
    {
        KeyRouter router = Armed();
        router.Route(Ctrl, 0xA2, true);
        router.Route(Shift, 0xA0, true);
        Equal("+Escape", Codes(router.Route(Esc, 0x1B, true)));
    }

    private static void TestOnlyCtrlVAsksForANativePaste()
    {
        KeyRouter router = Armed();
        Equal(false, router.Route(V, 0x56, true).NativePaste);
        router.Route(V, 0x56, false);
        router.Route(Ctrl, 0xA2, true);
        Equal(true, router.Route(V, 0x56, true).NativePaste);
        Equal(false, router.Route(V, 0x56, true).NativePaste); // repeat
        router.Route(V, 0x56, false);
        router.Route(Win, 0x5B, true);
        Equal(false, router.Route(V, 0x56, true).NativePaste);
    }

    private static void TestCapsLockStateIsKeptHere()
    {
        KeyRouter router = Armed();
        Outcome on = router.Route(Caps, 0x14, true);
        Equal("+CapsLock", Codes(on));
        Equal("", Codes(router.Route(Caps, 0x14, true)));
        Equal("-CapsLock", Codes(router.Route(Caps, 0x14, false)));
        Equal(Modifiers.CapsLock, router.Route(A, 0x41, true).Forwards[0].Modifiers);
        router.Route(A, 0x41, false);
        router.Route(Caps, 0x14, true);
        Equal(Modifiers.None, router.Modifiers);
    }

    private static void TestKoreanKeys()
    {
        KeyRouter router = Armed();
        // The right Alt key of a Korean PC: known by its key value, as in Chromium.
        Forward hangul = router.Route(RightAlt, KeyMap.VkHangul, true).Forwards[0];
        Equal("AltRight", hangul.Entry.Code);
        Equal("HangulMode", hangul.Entry.Key);
        Equal(Modifiers.None, hangul.Modifiers);
        Equal("-AltRight", Codes(router.Route(RightAlt, KeyMap.VkHangul, false)));
        Equal("Alt", router.Route(RightAlt, 0xA5, true).Forwards[0].Entry.Key);
        router.Route(RightAlt, 0xA5, false);
        // A key of its own that only ever sends the press.
        for (int i = 0; i < 2; i++) Equal("+Lang1 -Lang1", Codes(router.Route(KeyMap.HangulMakeOnly, KeyMap.VkHangul, true)));
        Equal(false, router.IsTracking);
    }

    private static void TestTheCtrlOfAltGrIsNotAKey()
    {
        KeyRouter router = Armed();
        Outcome fake = router.Route(0x21D, 0xA2, true);
        Equal(true, fake.Consume);
        Equal("", Codes(fake));
        Equal(Modifiers.None, router.Modifiers);
        Equal(false, new KeyRouter().Route(0x21D, 0xA2, true).Consume);
    }

    private static void TestKeyNames()
    {
        var expected = new Dictionary<int, string>
        {
            { 0x10, "KeyQ" }, { 0x32, "KeyM" }, { 0x0B, "Digit0" }, { 0x3B, "F1" }, { 0x58, "F12" }, { 0x76, "F24" },
            { 0x47, "Numpad7" }, { 0xE047, "Home" }, { 0x52, "Numpad0" }, { 0xE01C, "NumpadEnter" }, { 0x36, "ShiftRight" },
            { 0xE036, "ShiftRight" }, { 0x45, "Pause" }, { 0xE045, "NumLock" }, { 0xE037, "PrintScreen" }, { 0xE022, "MediaPlayPause" },
        };
        foreach (KeyValuePair<int, string> pair in expected) Equal(pair.Value, KeyMap.Find(pair.Key, 0).Code);
    }

    private static void TestDispatchedKey()
    {
        KeyRouter router = Armed();
        router.Route(Shift, 0xA0, true);
        string script = PageBridge.DispatchKey(router.Route(A, 0x41, true).Forwards[0]);
        foreach (string part in new[] { "\"type\":\"keydown\"", "\"code\":\"KeyA\"", "\"key\":\"A\"", "\"shift\":true", "\"ctrl\":false" })
            Equal(true, script.Contains(part));
    }

    private static void TestMessages()
    {
        Dictionary<string, object> body;
        Equal("trvState", PageBridge.Parse("{\"name\":\"trvState\",\"body\":{\"remote\":true}}", out body));
        Equal(true, (bool)body["remote"]);
        foreach (string bad in new[] { "", "1", "\"x\"", "[]", "{}", "{\"name\":1,\"body\":{}}", "{\"name\":\"x\",\"body\":2}", "{" })
            Equal(null, PageBridge.Parse(bad, out body));
        Equal("{\"id\":3,\"text\":null}", PageBridge.ClipboardReply(3, null));
    }

    private static void TestAddresses()
    {
        var expected = new Dictionary<string, string>
        {
            { "my-pc.tail.ts.net", "https://my-pc.tail.ts.net:7443/" },
            { "  my-pc.tail.ts.net:8443 ", "https://my-pc.tail.ts.net:8443/" },
            { "https://my-pc.tail.ts.net", "https://my-pc.tail.ts.net:7443/" },
            { "https://my-pc.tail.ts.net:443/", "https://my-pc.tail.ts.net/" },
            { "http://100.64.0.1", "http://100.64.0.1/" },
            { "my-pc?token=a:1", "https://my-pc:7443/?token=a:1" },
        };
        foreach (KeyValuePair<string, string> pair in expected) Equal(pair.Value, HostAddress.Normalize(pair.Key).AbsoluteUri);
        foreach (string bad in new[] { null, "", "  ", "ftp://host", "file:///C:/", "https://", "a b" })
            Equal(null, HostAddress.Normalize(bad));

        Uri host = HostAddress.Normalize("my-pc");
        Equal(true, HostAddress.SameOrigin("https://MY-PC:7443/x?y", host));
        foreach (string other in new[] { "https://my-pc/", "http://my-pc:7443/", "https://my-pc.evil:7443/", "about:blank", "" })
            Equal(false, HostAddress.SameOrigin(other, host));
        Equal("https://a.ts.net:7443/", HostAddress.FromArguments(new[] { "--devtools", "-x", "a", "a.ts.net" }).AbsoluteUri);
    }

    private static void TestRecentHostsKeepNoSecret()
    {
        string folder = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());
        try
        {
            var recent = new RecentHosts(Path.Combine(folder, "recent.txt"));
            Equal(0, recent.List.Count);
            for (int i = 0; i < 10; i++) recent.Add(new Uri("https://user:pass@host" + i + ":7443/x?token=secret#y"));
            recent.Add(new Uri("https://host5:7443/"));
            Equal(8, recent.List.Count);
            Equal("https://host5:7443/ https://host9:7443/", string.Join(" ", recent.List.Take(2)));
            Equal(1, recent.List.Count(host => host.Contains("host5")));
            Equal(false, File.ReadAllText(Path.Combine(folder, "recent.txt")).Contains("secret"));
        }
        finally { Directory.Delete(folder, true); }
    }

    private static void TestLogKeepsTwoFiles()
    {
        string folder = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());
        try
        {
            Log.Limit = 2000;
            Log.Start(Path.Combine(folder, "log.txt"));
            for (int i = 0; i < 60; i++) Log.Write("line " + i + "\nsame line");
            Log.Stop();
            string[] lines = File.ReadAllLines(Path.Combine(folder, "log.txt"));
            Equal(true, lines[lines.Length - 1].EndsWith("Z line 59 same line"));
            Equal(true, new FileInfo(Path.Combine(folder, "log.txt")).Length <= 2000);
            Equal(true, new FileInfo(Path.Combine(folder, "log.previous.txt")).Length <= 2000);
            Equal(2, Directory.GetFiles(folder).Length);
        }
        finally { Directory.Delete(folder, true); }
    }
}

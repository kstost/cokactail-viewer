# CokacRemote Viewer for Windows

The Windows version of the [Mac app](../README.md): the host's own web viewer in a window of its own, with **every key going to the host** while the remote screen is in front. `Alt+Tab`, the Windows key, `Win+D`, `Ctrl+Esc`, `Alt+F4` and the rest act on the remote computer, not on this PC.

It needs Windows 10 or 11, x64, with the [WebView2 runtime](https://developer.microsoft.com/microsoft-edge/webview2/), which Windows 11 and up-to-date Windows 10 PCs already have, and [Tailscale](https://tailscale.com) signed in to the host's tailnet.

There is no released build: [build it](#build), then run `CokacRemoteViewer.exe` from the folder it is in. It is not code-signed, so Windows SmartScreen warns about it on another PC.

## Use

1. Enter the host's address, for example `my-mac.your-tailnet.ts.net` (`https://` and `:7443` can be left out). The last host is opened automatically next time. An address can also be given on the command line.
2. Type the host's password on its sign-in form.
3. To get the keyboard back, press **`Ctrl+Alt+Shift+Win+Esc`**. The window is minimized; bring it back to capture again. The mouse always works, including on the menu.

In full screen, move the mouse to the top edge for the menu. The menus and messages are in Korean, as in the Mac app.

On a Mac host, the Windows key is `⌘` and Alt is `⌥`. The host page's settings can swap Ctrl and `⌘`.

## How keys are handled

A low-level keyboard hook sees each key before Windows acts on it. Keys are identified by their position (scan code), so the keyboard layout of this PC does not matter. The hook exists only while the viewer is in front; keys typed in other programs do not pass through it. If a key is still held when the viewer goes to the back, the hook stays until that key is up, for at most three seconds, so that its repeats do not reach the next program.

Keys the host has no code for are dropped. Capture is off while the sign-in form, a menu, or one of the app's own dialogs is up, and while another window is in front.

The app cannot take these:

- **`Ctrl+Alt+Del` and `Win+L`**: Windows handles them itself. For a Windows host the page sends `Ctrl+Alt+Del` when you press `Ctrl+Alt+End`.
- **Keys while a program run as administrator is in front**, and keys handled in the keyboard's hardware, such as `Fn` and most brightness keys.
- **Programs that hook the keyboard later, or below this level**, may see a key first. The app makes a new hook, ahead of the others, each time it comes to the front.

## Clipboard, links and files

As in the Mac app: `Ctrl+V` gives the page a real paste event with text, images and files. The page reads this PC's clipboard text only while the remote screen is in front. Links leave for the default browser if they are `http` or `https`, and are refused otherwise. Downloads go to the Downloads folder.

Settings, the page's data and the log are in `%LOCALAPPDATA%\CokacRemoteViewer`. The log (`log.txt`, and `log.previous.txt` past 5 MiB, in UTC) has the entries described in [the main README](../README.md#diagnostic-log). It records shortcuts and modifier keys, never plain typing or clipboard text.

## What differs from the Mac app

- The page runs in Chromium (WebView2), so the video codecs and the behaviour are those of Edge and Chrome. The `playout-delay` extension, which the Mac app removes because of a WebKit fault, is left in.
- No permission is asked for; Windows has none for keyboard hooks.
- System shortcuts are not switched off, only intercepted, so nothing has to be restored after a crash.

## What has been tested

GitHub Actions (`.github/workflows/build-windows.yml`) builds the app and runs the unit tests, the page script tests, and `tests/smoke.py`, which starts the real app on a Windows desktop against a stand-in for the host's page and types at it: sign-in, typing, system shortcuts, paste, clipboard, links, dialogs, full screen, and the release chord.

It has **not** been tested with a real host over Tailscale, with a physical keyboard, on Windows 10, with several monitors, or with Korean keyboards.

## Build

```powershell
.\windows\build.ps1            # windows\build\CokacRemoteViewer\CokacRemoteViewer.exe
.\windows\build.ps1 -Test      # and run the unit tests
.\windows\build.ps1 -Package   # and write the ZIP and its checksum to dist\
```

Nothing has to be installed: it uses the C# compiler of .NET Framework 4.8, which is part of Windows, and downloads the WebView2 SDK from NuGet once, checked against a hash. The version number and the page scripts come from the Mac app's `Info.plist` and Swift sources, so the two stay in step.

| File | Role |
|---|---|
| `src/KeyRouter.cs` | The rules: pass a key on, send it to the host, or drop it (no Windows API) |
| `src/KeyMap.cs` | Scan codes to the W3C `KeyboardEvent.code` values the host uses |
| `src/KeyCapture.cs` | The keyboard hook and when it is on |
| `src/ViewerForm.cs` | The window, menus, WebView2, clipboard and full screen |
| `src/page.js`, `src/PageBridge.cs` | The page side of the app, wrapped around the scripts shared with the Mac app |

`node --test windows/tests/page.test.mjs` tests the page script after a build. `python windows/tests/smoke.py` takes over the keyboard, clipboard and screen for about half a minute, so run it on a machine you are not using.

Start the app with `--devtools` to allow the browser's developer tools (right-click, Inspect).

# CokacRemote Viewer

A macOS app for connecting to a computer that runs a **CokacRemote** or **TailRemote** host.

## Why it exists

Those hosts are normally used from a browser: you open the host's address in Chrome and the remote desktop appears in the tab. That works, but macOS keeps the system shortcuts for itself. Press `⌘Tab` and your own Mac switches apps. Press `⌘Q` and your browser quits. `⌘Space`, `⌘W`, `⌘H`, Mission Control and the screenshot shortcuts never reach the remote computer either, because the operating system acts on them before the browser sees them.

CokacRemote Viewer closes that gap. It shows the host's own web viewer in a window of its own and, while the remote screen is in front, sends **every key to the host**, system shortcuts included. Your Mac reacts to none of them.

Everything else is the host's web viewer as you know it from the browser: the same picture, sound, clipboard, file transfer and settings.

## Install

A signed and notarized build is on the [Releases](https://github.com/kstost/cokactail-viewer/releases) page. Open the DMG and drag CokacRemote Viewer to Applications. It needs macOS 13 or later.

## Use

1. On first launch the app asks for **Accessibility** permission. Turn on "CokacRemote Viewer" in System Settings → Privacy & Security → Accessibility. The app does not connect to a host until you do: without the permission every key would be handled by your Mac, as in a browser. It carries on by itself as soon as the permission is on.
2. Enter the host's address, for example `my-mac.your-tailnet.ts.net` (`https://` and `:7443` can be left out). The last host opens automatically on launch. Choose **연결 → 호스트에 연결…** to open another host in its own window.
   - **현재 호스트 저장…** names, renames or removes the current host. Only the display name and origin are saved.
   - **저장한 호스트** opens a saved host or brings its existing window forward. Keyboard and clipboard transfers follow the focused remote window.
3. If the host asks for a password or an access token, type it. A CokacRemote host asks for its remote password again whenever the app is restarted or the page is reloaded.

To quit the app, connect to another host or use local full screen, first take the keyboard back with `⌃⌥⇧⌘⎋`, then use the menu or the mouse. The window's green button and the menus always work with the mouse.

The app's menus and messages are in Korean.

## How keys are handled

When the remote screen is visible and this app is frontmost, the keyboard is **captured**:

- Ordinary keys, combinations with `⌘` `⌃` `⌥` `⇧`, modifiers pressed alone, Caps Lock, Fn (🌐), function keys, and the volume and playback keys are **all** intercepted at the HID level, before WindowServer acts on them. `⌘Tab`, `⌘Space`, `⌘Q`, `⌘W`, `⌘H`, `⌃←/→`, `⌘⇧3/4/5`, `⌘⌥⎋` and `⌃Space` all go to the host.
- Keys the host has no code for (brightness, keyboard backlight, eject, and the dedicated Mission Control, Launchpad and Dictation keys) are not passed to your Mac either. They are dropped.
- **The one exception is `⌃⌥⇧⌘⎋`.** It releases every key still held on the host, stops capturing, and hides the app so that macOS has the keyboard again. Click the app or bring it to the front to capture again.

Capture is off only in the cases below.

| When | Why |
|---|---|
| Another app is in front | The event tap is switched off entirely. Keys typed in other apps never pass through this one. |
| The viewer window is minimized, or another window of this app has the keyboard | Keys should not go to a remote screen you are not looking at. |
| The host's sign-in form is showing | It is the only text field on the page, so typing has to stay local. |
| One of this app's own dialogs is open | The connect dialog, an error, or a file chooser. |

## Clipboard

- **This Mac → host:** `⌘V` is captured for the host too, and then the app performs a real paste in the page. The viewer's clipboard sync therefore behaves exactly as it does in Chrome.
- **Host → this Mac:** the page's `navigator.clipboard.writeText` is received by the app and written to the system clipboard. Only requests from the connected host's page are honoured.
- **Reading this Mac's clipboard:** when the host's clipboard changes, the page reads this Mac's clipboard text to keep the two in step. The app answers that read itself. Left to WebKit, a scripted clipboard read shows a small "Paste" button and freezes the whole page, picture included, until it is clicked, which cannot be done from the keyboard while every key goes to the host. The app answers only while it is in front and showing the remote screen, so text copied in other apps while the viewer is in the background is not handed to the host.

## When the picture freezes

The host's web viewer changes the video receiver's `jitterBufferTarget` as conditions change. In WebKit, when that value goes from a positive number back to automatic, it can combine with the RTP `playout-delay` extension so that decoding continues but no new frame is shown; this was reproduced. In [WebKit's playout timing](https://github.com/WebKit/WebKit/blob/main/Source/ThirdParty/libwebrtc/Source/webrtc/modules/video_coding/timing/timing.cc) and its [render queue](https://github.com/WebKit/WebKit/blob/main/Source/ThirdParty/libwebrtc/Source/webrtc/video/render/video_render_frames.cc), a render time of zero, meaning "show now", can be treated as earlier than the previous frame's time.

The app removes only that extension from the video section of the SDP it sends to the host, on the first connection and when audio is renegotiated. Codec choice, bandwidth control, audio, the input channel and the browser's local SDP are left as they are. Playout delay is then decided by the receiver, so latency can differ from one environment to another.

While a connected remote screen is visible, the app compares video reception, decoding and presentation once a second. If something is wrong in two consecutive samples:

- If video packets or frames keep arriving but decoding has stopped, it asks the host for a keyframe. When the screen is still and nothing is being sent, it asks only if there was recent input. Requests are at least 5 seconds apart.
- If decoding continues and only presentation has stopped, it writes that to the log. It does not clear the video source or reconnect.
- If the video is paused, it resumes playback, keeping the video source, audio and input channel.

If the picture looks frozen while the counters look normal, choose **보기 → 영상 다시 표시** (View → Show video again) with the mouse. This writes a `manual refresh` mark to the log and asks for a keyframe, at most once every 5 seconds. The presentation callback counts frames handed to the compositor, so it cannot confirm what actually reached the display.

### Diagnostic log

The app writes to `~/.cokacremoteclient/log.txt` in UTC. The file is appended to across launches; past 5 MiB the existing content is kept as `log.previous.txt` in the same folder. Read the lines from just before a problem to just after recovery together.

| Entry | Meaning |
|---|---|
| `offer kind=initial playoutDelay=removed` | The extension was removed from the video offer sent to the host. `absent` if it was not there. |
| `timing playoutDelay=off` / `jitterTargetMs` | The host's answer confirms the extension is gone. The receiver target is in milliseconds, or `auto`. |
| `emitted` / `rendered` / `playerFrames` | Frames that left the video jitter buffer, frames rendered by WebRTC, and frames counted by the video element. |
| `frameTime` / `frameRtp` | Media time and RTP timestamp from the last presentation callback. |
| `stream pc…` | Connection number, codec, bytes received, decode rate (`fps`), presentation rate (`shown`), playback clock, loss and delay. `-` means not measurable. |
| `GAP NO-MEDIA` / `FRAME-GAP` / `DECODE-GAP` | Nothing received after input / decoding stopped while received bytes grew / decoding stopped while complete frames grew. |
| `GAP PRESENT-GAP` / `CLOCK-GAP` / `PAUSED` | Presentation callbacks stopped / no presentation statistics and the playback clock stopped / playback paused. |
| `ACTION` / `RESUMED` | What the app did / the stage at which progress was seen again, and how long it took. |
| `timer gapMs` / `main timer gapMs` | Timer delay in the web page or in the app. Read it together with sleep and window state. |

The video diagnostics record only whether there was recent input, never which keys. Other lines in the log can contain host names, shortcuts and modifier keys, so when sharing it, pick out the `stream` lines for the period you need.

## Safeguards

- **System shortcuts:** to back up the HID tap, the app turns every macOS system shortcut off while capturing (app switching, Spotlight, Mission Control, Spaces, screenshots, input source switching, keyboard focus, zoom and so on), using the private API `CGSSetSymbolicHotKeyEnabled`, which AltTab also uses. They are restored the moment capture stops, and shortcuts that were already off are left alone.
- **Caps Lock:** with "Use the Caps Lock key to switch to and from ABC", macOS switches this Mac's input source from the keyboard itself, before any event tap. So while capturing, the app has the keyboard driver report Caps Lock as F20 (with `hidutil`; your own key mappings are kept) and sends it to the host as Caps Lock. A helper process restores the mapping when capture stops, also if the app crashes or is force-quit. If the key cannot be remapped, it still goes to the host, but this Mac switches too; the log says why.
- **Abnormal exit:** on a crash, a signal handler restores the shortcuts at once. If the app was force-quit before it could, the next launch restores them. If `⌘Tab` stops working, start this app once and quit it.
- **If the app hangs:** macOS switches off an event tap that stops responding, so the keyboard returns to your Mac. You can then force-quit with `⌘⌥⎋`.
- **Secure keyboard entry:** while Secure Event Input is on, macOS hides ordinary keys from every event tap and gives them to the frontmost app, after other apps' global shortcuts have had their turn. WebKit switches it on for the host's sign-in field and can leave it on after signing in, until the app is switched away from and back; on the remote screen the app switches its own off again. When another app holds it (a password manager, for example), the app cannot switch it off: it takes the keys from its own event stream, before any menu or view acts on them, and sends them to the host, so `⌘Q` still goes to the host, but a global shortcut registered by a third app on this Mac can win. A warning naming the app that holds it is shown under the window title for as long as that lasts. The log marks such keys with `via=app`.
- **Links:** a link that leaves the host opens in your default browser, and only if it is an `http` or `https` link.

## Known limits

- **Other apps that take keys first:** each time it comes to the front the app puts its event tap ahead of every other app's. A tool that grabs the keyboard below that level (Karabiner-Elements and similar, which seize the device itself) still sees keys first, and so do the accessibility features built into the keyboard driver: pressing Shift five times toggles Sticky Keys on this Mac if that shortcut is enabled in System Settings.
- **Caps Lock as the input source key:** switching the host's input source with Caps Lock needs CokacRemote 1.3.6 or later on the host.
- **Keys handled in hardware:** the power button, Touch ID and the Caps Lock light cannot be intercepted. Some behaviour of the 🌐 key may also be handled in hardware and escape capture.
- **Video codec:** the app uses WebKit, the Safari engine, so unlike Chrome it may connect with H.264 instead of HEVC.
- **WebKit element full screen:** in full screen entered with the viewer's own full-screen button, `Esc` goes to the host as well. Leave with the toolbar or `⌃⌥⇧⌘⎋`.

## Build from source

Requires Swift 5.10 or later and a `Developer ID Application` certificate.

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
open "/Applications/CokacRemote Viewer.app"
```

| File | Role |
|---|---|
| `KeyRouter.swift` | The rules: pass a key on, send it to the host, or drop it (no AppKit dependency) |
| `KeyMap.swift` | macOS key codes to the W3C `KeyboardEvent.code` values the host uses |
| `KeyCapture.swift` | The HID event tap, system shortcuts, crash guard, and secure-input detection |
| `StreamMonitor.swift` | Video progress checks, recovery, and the diagnostic log |
| `CapsLockRemap.swift` | Reports Caps Lock as another key while capturing, so this Mac does not act on it |
| `ViewerController.swift` | The WebKit window, page state and clipboard bridge, downloads, file chooser |
| `AppDelegate.swift` | Menus, permission, and app activation |

To test the video state decisions and recovery, run `node --test Tests/StreamMonitor.test.mjs` in the project root. To test the key rules, run `swift test` on a Mac.

Safari's Web Inspector can attach to the page only after `defaults write com.cokacdir.cokacremote.viewer WebInspector -bool YES` and a restart of the app.

### WebKit playout-delay regression test

An optional test, run on Linux, that connects a real TailRTC sender to Playwright WebKit. It needs Swift, CMake, the OpenSSL 3 development files, FFmpeg with libx264, and Python Playwright with WebKit. It also needs the `tailrtc` folder of the host repository ([cokactail](https://github.com/kstost/cokactail)), which is licensed under AGPL-3.0; pass its path with `--rtc`.

```sh
python3 Tests/playout/replay.py --ip <this computer's IPv4 address>
```

It plays a single-colour H.264 video while switching the receiver target automatic → 30 ms → automatic → 50 ms → automatic, and checks that `decoded` and `shown` rise together in each stage, before and after the fix.

### Making a release

Raise the version in `Packaging/Info.plist`, commit, and run `scripts/make-dmg.sh` on a Mac. It finds the certificate and the notarization profile, builds, signs and notarizes, writes the DMG, `SHA256SUMS.txt` and release notes to `dist/`, and tags the commit `v<version>`. It does not push or publish; it ends by printing the commands for that. `scripts/make-dmg.sh --help` lists the options.

## Disclaimer

CokacRemote Viewer is provided free of charge, "AS IS", without warranty of any kind, either express or implied. The software may contain bugs, errors, security vulnerabilities, or other defects and is not guaranteed to operate correctly, reliably, or securely under all circumstances.

**Use this software entirely at your own risk.**

To the maximum extent permitted by applicable law, the developers and contributors shall not be held liable for any damages or losses arising from the use of or inability to use this software, including but not limited to data loss, data corruption, privacy breaches, unauthorized access, unintended remote actions, system failures, financial losses, business interruptions, or any other direct, indirect, incidental, or consequential damages.

Users are responsible for maintaining appropriate backups, implementing adequate security measures, and ensuring that the software is suitable for their intended use.

## License

CokacRemote Viewer is released under the [GNU Affero General Public License v3.0](LICENSE). The source code is at <https://github.com/kstost/cokactail-viewer>.

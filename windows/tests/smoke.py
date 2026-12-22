"""Runs the built app against a stand-in for the host's page and types real keys at it.

For a build server: it takes over the keyboard, the clipboard and the screen for about half a
minute. Needs a Windows desktop session and only the Python standard library.

    python windows/tests/smoke.py [--screenshots FOLDER]
"""
import argparse, ctypes, http.server, json, os, pathlib, queue, socket, subprocess, sys, threading, time
from ctypes import wintypes

ROOT = pathlib.Path(__file__).resolve().parents[1]
EXE = ROOT / 'build' / 'CokacRemoteViewer' / 'CokacRemoteViewer.exe'
LOG = pathlib.Path(os.environ['LOCALAPPDATA']) / 'CokacRemoteViewer' / 'log.txt'

# The parts of the host's page the app touches, and the way web/input.js takes a paste:
# on Ctrl+V it moves the focus to an editable element and waits 80 ms for a paste event.
PAGE = '''<!DOCTYPE html><meta charset="utf-8"><title>host</title>
<style>body{margin:0;background:#246;color:#fff;font:24px sans-serif}#stage{height:100vh}</style>
<main id="viewer"><div id="stage" tabindex="0">remote screen<textarea id="catcher" style="position:fixed;left:-99px"></textarea></div>
<div id="connection"><form id="authForm"><input id="authToken" type="password"></form></div></main>
<script>
const $ = id => document.getElementById(id);
const send = (what, data = {}) => fetch('/report', { method: 'POST', body: JSON.stringify({ what, ...data }) });
let queue = Promise.resolve();
const report = (what, data) => { queue = queue.then(() => send(what, data)); };
$('stage').addEventListener('keydown', key);
$('stage').addEventListener('keyup', key);
function key(e) {
  if (!e.code) return;
  report('key', { type: e.type, code: e.code, key: e.key, ctrl: e.ctrlKey, alt: e.altKey, meta: e.metaKey, shift: e.shiftKey });
  if (e.type === 'keydown' && e.code === 'KeyV' && e.ctrlKey) {
    $('catcher').focus({ preventScroll: true });
    const timer = setTimeout(() => { report('paste', { text: null }); $('stage').focus(); }, 80);
    addEventListener('paste', p => {
      clearTimeout(timer);
      p.preventDefault();
      report('paste', { text: p.clipboardData.getData('text/plain') });
      $('stage').focus();
    }, { once: true });
  } else e.preventDefault();
}
$('stage').addEventListener('click', () => { if (window.wantFullScreen) $('stage').requestFullscreen(); });
$('authToken').addEventListener('input', e => report('typed', { text: e.target.value }));
new EventSource('/commands').onmessage = async e => {
  try { report('result', { value: await eval(e.data) ?? null }); } catch (x) { report('result', { error: String(x) }); }
};
report('loaded');
</script>'''

user32 = ctypes.WinDLL('user32', use_last_error=True)
kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
user32.GetForegroundWindow.restype = user32.FindWindowW.restype = wintypes.HWND
for name in ('IsIconic', 'SetForegroundWindow', 'IsWindow'):
    getattr(user32, name).argtypes = [wintypes.HWND]
user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [('vk', wintypes.WORD), ('scan', wintypes.WORD), ('flags', wintypes.DWORD),
                ('time', wintypes.DWORD), ('extra', ctypes.c_size_t)]


class INPUT(ctypes.Structure):
    class _U(ctypes.Union):
        _fields_ = [('ki', KEYBDINPUT), ('pad', ctypes.c_byte * 32)]
    _fields_ = [('type', wintypes.DWORD), ('u', _U)]


CTRL, ALT, SHIFT, WIN = 0x1D, 0x38, 0x2A, 0xE05B
ESC, TAB, ENTER, A, B, C, V = 0x01, 0x0F, 0x1C, 0x1E, 0x30, 0x2E, 0x2F
HOME, END = 0xE047, 0xE04F


def press(scan, down):
    """One key by scan code, as from a keyboard."""
    event = INPUT(type=1)
    event.u.ki = KEYBDINPUT(0, scan & 0xFF, 8 | (1 if scan > 0xFF else 0) | (0 if down else 2), 0, 0)
    assert user32.SendInput(1, ctypes.byref(event), ctypes.sizeof(INPUT)) == 1, ctypes.get_last_error()
    time.sleep(0.03)


def chord(*scans):
    for scan in scans: press(scan, True)
    for scan in reversed(scans): press(scan, False)


def type_text(text):
    for char in text:
        for flags in (4, 6):
            event = INPUT(type=1)
            event.u.ki = KEYBDINPUT(0, ord(char), flags, 0, 0)
            assert user32.SendInput(1, ctypes.byref(event), ctypes.sizeof(INPUT)) == 1
        time.sleep(0.01)


def foreground_title():
    text = ctypes.create_unicode_buffer(200)
    user32.GetWindowTextW(user32.GetForegroundWindow(), text, 200)
    return text.value


def window_rect(window):
    rect = wintypes.RECT()
    user32.GetWindowRect(window, ctypes.byref(rect))
    return rect.left, rect.top, rect.right, rect.bottom


reports, commands = queue.Queue(), queue.Queue()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        if self.path == '/commands':
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            while True:  # until the server stops
                self.wfile.write(f'data: {commands.get()}\n\n'.encode())
                self.wfile.flush()
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(PAGE.encode())

    def do_POST(self):
        reports.put(json.loads(self.rfile.read(int(self.headers['Content-Length']))))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


def expect(what, timeout=10):
    """The next report of a kind; anything else on the way is an error."""
    report = reports.get(timeout=timeout)
    assert report['what'] == what, f'expected {what}, got {report}'
    return report


def keys(count):
    return [('+' if r['type'] == 'keydown' else '-') + r['code'] for r in (expect('key') for _ in range(count))]


def in_page(script):
    commands.put(script)
    result = expect('result')
    assert 'error' not in result, result
    return result['value']


def quiet(seconds=0.5):
    time.sleep(seconds)
    assert reports.empty(), f'unexpected {reports.get()}'


def wait_for(condition, what, timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        value = condition()
        if value: return value
        time.sleep(0.05)
    raise AssertionError('timed out waiting for ' + what)


def equal(actual, expected):
    assert actual == expected, f'expected {expected!r}, got {actual!r}'


def powershell(script, **env):
    return subprocess.run(['powershell', '-NoProfile', '-STA', '-Command',
                           '[Console]::OutputEncoding=[Text.Encoding]::UTF8;' + script],
                          capture_output=True, encoding='utf-8', check=True, env={**os.environ, **env}).stdout


def main():
    sys.stdout.reconfigure(encoding='utf-8')
    options = argparse.ArgumentParser()
    options.add_argument('--screenshots')
    folder = options.parse_args().screenshots

    def screenshot(name):
        if not folder: return
        os.makedirs(folder, exist_ok=True)
        powershell('Add-Type -AssemblyName System.Windows.Forms,System.Drawing;'
                   '$s=[Windows.Forms.Screen]::PrimaryScreen.Bounds;$b=New-Object Drawing.Bitmap $s.Width,$s.Height;'
                   '[Drawing.Graphics]::FromImage($b).CopyFromScreen(0,0,0,0,$b.Size);$b.Save($env:SHOT)',
                   SHOT=os.path.abspath(os.path.join(folder, name + '.png')))

    log_start = LOG.stat().st_size if LOG.exists() else 0
    log = lambda: LOG.read_bytes()[log_start:].decode() if LOG.exists() else ''
    armed = lambda: [line for line in log().splitlines() if ' armed=True (' in line or ' armed=False (' in line]
    is_armed = lambda: bool(armed()) and ' armed=True (' in armed()[-1]

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as unused:
        unused.bind(('127.0.0.1', 0))
        nobody = unused.getsockname()[1]
    app = subprocess.Popen([str(EXE), f'http://127.0.0.1:{nobody}/'])
    try:
        # A host that does not answer: the app says so and asks for another address.
        wait_for(lambda: 'load error' in log(), 'the error', timeout=60)
        dialog = wait_for(lambda: user32.FindWindowW('#32770', 'CokacRemote Viewer'), 'the error dialog')
        time.sleep(1)
        if user32.GetForegroundWindow() != dialog:
            press(ALT, True); press(ALT, False)
            user32.SetForegroundWindow(dialog)
        time.sleep(3)
        equal(log().count('navigation started'), 1)  # nothing goes on behind the message
        screenshot('0-no-answer')
        chord(ESC)
        wait_for(lambda: foreground_title() == 'CokacRemote \ud638\uc2a4\ud2b8\uc5d0 \uc5f0\uacb0', 'the connect dialog')
        time.sleep(0.5)
        chord(END); chord(SHIFT, HOME)
        type_text(f'http://127.0.0.1:{server.server_port}')
        screenshot('0-connect')
        chord(ENTER)
        expect('loaded', timeout=30)
        print('ok    a host that does not answer, then another address', flush=True)
        window = wait_for(lambda: user32.FindWindowW(None, 'CokacRemote Viewer \u2014 127.0.0.1'), 'the window')

        def to_front():
            # Windows lets a program change the foreground window right after it had input.
            press(ALT, True); press(ALT, False)
            user32.SetForegroundWindow(window)
            wait_for(lambda: user32.GetForegroundWindow() == window, 'the window in front')

        def step(name):
            print('ok   ', name, flush=True)

        if user32.GetForegroundWindow() != window: to_front()
        time.sleep(1)
        assert not is_armed()
        chord(A); chord(SHIFT, B)
        equal([expect('typed')['text'], expect('typed')['text']], ['a', 'aB'])
        screenshot('1-sign-in')
        step('typing stays local on the sign-in form')

        in_page("$('connection').hidden = true")
        wait_for(is_armed, 'capture')
        chord(A)
        equal(keys(2), ['+KeyA', '-KeyA'])
        screenshot('2-remote')
        step('typing goes to the remote screen')

        chord(WIN)
        chord(ALT, TAB)
        chord(CTRL, ESC)
        chord(WIN, B)
        chord(ALT, ESC)
        equal(keys(18), ['+MetaLeft', '-MetaLeft', '+AltLeft', '+Tab', '-Tab', '-AltLeft',
                         '+ControlLeft', '+Escape', '-Escape', '-ControlLeft',
                         '+MetaLeft', '+KeyB', '-KeyB', '-MetaLeft', '+AltLeft', '+Escape', '-Escape', '-AltLeft'])
        time.sleep(1)
        equal(user32.GetForegroundWindow(), window)
        step('system shortcuts go to the remote screen and do nothing here')

        powershell('Set-Clipboard $env:CLIP', CLIP='\ud55c\uae00 clip')
        press(CTRL, True); press(V, True)
        equal(keys(2), ['+ControlLeft', '+KeyV'])
        equal(expect('paste')['text'].strip(), '\ud55c\uae00 clip')
        press(V, False); press(CTRL, False)
        equal(keys(2), ['-KeyV', '-ControlLeft'])
        step('Ctrl+V gives the page a real paste event')

        equal(in_page('navigator.clipboard.readText()').strip(), '\ud55c\uae00 clip')
        in_page("navigator.clipboard.writeText('from the host\\nline 2')")
        wait_for(lambda: powershell('Get-Clipboard').split() == ['from', 'the', 'host', 'line', '2'], 'the clipboard')
        step('the page reads and writes the clipboard through the app')

        in_page("void (location.href = 'ms-settings:about')")
        wait_for(lambda: 'external link not opened' in log() or 'external program not started' in log(), 'the refused link')
        time.sleep(1)
        equal(user32.GetForegroundWindow(), window)
        equal(in_page('1 + 1'), 2)
        step('a link that starts another program is refused')

        in_page("void setTimeout(() => { alert('from the page'); report('closed'); }, 500)")
        wait_for(lambda: not is_armed(), 'the keyboard for the dialog')
        time.sleep(0.5)
        chord(ENTER)
        expect('closed')
        wait_for(is_armed, 'capture')
        time.sleep(0.2)
        step('a dialog of the page gets the keyboard')

        before = window_rect(window)
        in_page('window.wantFullScreen = true')
        user32.SetCursorPos((before[0] + before[2]) // 2, (before[1] + before[3]) // 2)
        user32.mouse_event(2, 0, 0, 0, 0); user32.mouse_event(4, 0, 0, 0, 0)
        whole = (0, 0, user32.GetSystemMetrics(0), user32.GetSystemMetrics(1))
        wait_for(lambda: window_rect(window) == whole, 'full screen')
        wait_for(is_armed, 'capture')
        chord(ESC)
        equal(keys(2), ['+Escape', '-Escape'])
        equal(in_page('!!document.fullscreenElement'), True)
        screenshot('2-full-screen')
        in_page('window.wantFullScreen = false; void document.exitFullscreen()')
        wait_for(lambda: window_rect(window) == before, 'the window as it was')
        step('full screen')

        for scan in (CTRL, ALT, SHIFT, WIN): press(scan, True)
        equal(keys(4), ['+ControlLeft', '+AltLeft', '+ShiftLeft', '+MetaLeft'])
        press(ESC, True)
        wait_for(lambda: user32.IsIconic(window), 'the window to be minimized')
        equal(sorted(keys(4)), ['-AltLeft', '-ControlLeft', '-MetaLeft', '-ShiftLeft'])
        for scan in (ESC, WIN, SHIFT, ALT, CTRL): press(scan, False)
        wait_for(lambda: 'keyboard hook removed' in log(), 'the hook to go', timeout=2)
        equal([vk for vk in (0x10, 0x11, 0x12, 0x5B) if user32.GetAsyncKeyState(vk) & 0x8000], [])
        chord(C)
        quiet()
        assert in_page('navigator.clipboard.readText().catch(e => e.name)') == 'NotAllowedError'
        step('the release chord gives the keyboard back')

        user32.ShowWindow(window, 9)  # SW_RESTORE
        to_front()
        wait_for(is_armed, 'capture')
        time.sleep(0.5)
        while not reports.empty(): reports.get()  # the Alt that to_front() may have pressed
        chord(C)
        equal(keys(2), ['+KeyC', '-KeyC'])
        screenshot('3-restored')
        step('the keyboard is taken again when the window comes back')

        text = log()
        assert 'KeyV' in text and 'KeyA' not in text, 'the log must have chords and no plain typing'
        assert 'clip' not in text.replace('clipboard', ''), 'the log must not have clipboard text'
        step('the log has no typed text')

        user32.PostMessageW(window, 0x10, 0, 0)  # WM_CLOSE
        equal(app.wait(15), 0)
        step('the app quits')
    except BaseException:
        screenshot('failure')
        chord(CTRL, B)  # shows in the log what happens to a key
        time.sleep(0.5)
        print('foreground', user32.GetForegroundWindow(), 'reports', list(reports.queue))
        raise
    finally:
        if app.poll() is None: app.kill()
        for scan in (ESC, WIN, SHIFT, ALT, CTRL): press(scan, False)
        print('--- log\n' + log())


if __name__ == '__main__':
    main()

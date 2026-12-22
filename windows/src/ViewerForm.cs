using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using Microsoft.Win32;

namespace CokacRemoteViewer
{
    public sealed class ViewerForm : Form
    {
        public const string ReleaseChord = "Ctrl+Alt+Shift+Win+Esc";
        private const string Title = "CokacRemote Viewer";
        private const string RuntimePage = "https://developer.microsoft.com/microsoft-edge/webview2/";

        private readonly string folder;
        private readonly RecentHosts recentHosts;
        private readonly KeyCapture capture;
        private readonly MenuStrip menu;
        private readonly Panel topEdge;
        private readonly Timer menuTimer;
        private WebView2 webView;
        private Uri current;
        private bool activated, loginShowing, showingError, pageReady;
        private bool fullScreen, pageFullScreen;
        private FormBorderStyle normalBorder;
        private FormWindowState normalState;
        private Rectangle normalBounds;
        private DateTime lastRendererExit = DateTime.MinValue;

        public ViewerForm(string folder, Uri address)
        {
            this.folder = folder;
            recentHosts = new RecentHosts(Path.Combine(folder, "recent.txt"));
            current = address;
            if (current == null && recentHosts.List.Count > 0) current = new Uri(recentHosts.List[0]);

            Text = Title;
            Font = SystemFonts.MessageBoxFont;
            Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            AutoScaleDimensions = new SizeF(96, 96);
            AutoScaleMode = AutoScaleMode.Dpi;
            ClientSize = new Size(1280, 800);
            MinimumSize = new Size(480, 320);
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Color.Black;

            menu = BuildMenu();
            // In full screen the menu is out of the way until the mouse touches the top edge.
            topEdge = new Panel { Dock = DockStyle.Top, Height = 2, BackColor = Color.Black, Visible = false };
            topEdge.MouseEnter += delegate { menu.Visible = true; menuTimer.Start(); };
            menuTimer = new Timer { Interval = 300 };
            menuTimer.Tick += delegate { HideMenuInFullScreen(); };
            Controls.Add(topEdge);
            Controls.Add(menu);
            MainMenuStrip = menu;

            CreateHandleNow();
            capture = new KeyCapture();
            capture.Forwarded += forward => Evaluate(PageBridge.DispatchKey(forward));
            capture.NativePaste += PasteFromClipboard;
            capture.Released += delegate { WindowState = FormWindowState.Minimized; };
            capture.StateChanged += ShowTitle;
            menu.MenuActivate += delegate { capture.BeginSuspend("menu"); };
            menu.MenuDeactivate += delegate { capture.EndSuspend("menu"); };
            SystemEvents.SessionSwitch += OnSessionSwitch;
            Shown += delegate { Start(); };
        }

        /// <summary>The keyboard hook posts to this window's thread, which needs its message queue.</summary>
        private void CreateHandleNow()
        {
            IntPtr unused = Handle;
        }

        private async void Start()
        {
            if (await CreateWebView()) Connect();
        }

        private void Connect()
        {
            if (current != null) Load(current); else PromptConnect();
        }

        private async Task<bool> CreateWebView()
        {
            pageReady = false;
            if (webView != null)
            {
                Controls.Remove(webView);
                webView.Dispose();
            }
            webView = new WebView2 { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.Black };
            Controls.Add(webView);
            webView.BringToFront(); // docked last, below the menu
            Exception failure = null;
            try
            {
                // Without auto-reload: Chromium would go on connecting behind the error message.
                var options = new CoreWebView2EnvironmentOptions(
                    "--autoplay-policy=no-user-gesture-required --disable-auto-reload");
                CoreWebView2Environment environment = await CoreWebView2Environment.CreateAsync(
                    null, Path.Combine(folder, "WebView2"), options);
                await webView.EnsureCoreWebView2Async(environment);
                await Configure(webView.CoreWebView2);
                Log.Write("WebView2 " + environment.BrowserVersionString);
                pageReady = true;
                webView.Focus();
                return true;
            }
            catch (WebView2RuntimeNotFoundException e) { failure = e; }
            catch (COMException e) { failure = e; }
            catch (InvalidOperationException e) { failure = e; }
            Log.Write("WebView2 not started: " + failure);
            if (failure is WebView2RuntimeNotFoundException)
            {
                if (Ask("Microsoft Edge WebView2 런타임이 필요합니다.\n\n다운로드 페이지를 열까요? 설치한 뒤 이 앱을 다시 실행하세요.",
                        MessageBoxButtons.YesNo, MessageBoxIcon.Warning) == DialogResult.Yes)
                    OpenExternally(RuntimePage);
            }
            else Ask("화면을 표시할 수 없습니다.\n\n" + failure.Message, MessageBoxButtons.OK, MessageBoxIcon.Error);
            Close();
            return false;
        }

        private async Task Configure(CoreWebView2 core)
        {
            CoreWebView2Settings settings = core.Settings;
            settings.AreBrowserAcceleratorKeysEnabled = false;
            settings.AreDefaultScriptDialogsEnabled = false;
            settings.AreDevToolsEnabled = Array.IndexOf(Environment.GetCommandLineArgs(), "--devtools") > 0;
            settings.AreHostObjectsAllowed = false;
            settings.IsBuiltInErrorPageEnabled = false;
            settings.IsGeneralAutofillEnabled = false;
            settings.IsPasswordAutosaveEnabled = false;
            settings.IsStatusBarEnabled = false;
            settings.IsSwipeNavigationEnabled = false;
            settings.IsPinchZoomEnabled = false;
            settings.IsZoomControlEnabled = false;

            core.WebMessageReceived += OnMessage;
            core.NavigationStarting += OnNavigationStarting;
            core.NavigationCompleted += OnNavigationCompleted;
            core.NewWindowRequested += (sender, e) => { e.Handled = true; OpenExternally(e.Uri); };
            // mailto:, ms-settings: and the like would start other programs, from a frame too.
            core.LaunchingExternalUriScheme += (sender, e) => { e.Cancel = true; Log.Write("external program not started"); };
            core.ScriptDialogOpening += OnScriptDialog;
            core.ProcessFailed += OnProcessFailed;
            core.ContainsFullScreenElementChanged += delegate
            {
                pageFullScreen = core.ContainsFullScreenElement;
                ApplyFullScreen();
            };
            await core.AddScriptToExecuteOnDocumentCreatedAsync(PageBridge.DocumentScript);
        }

        // Window

        protected override void OnActivated(EventArgs e)
        {
            base.OnActivated(e);
            activated = true;
            if (webView != null) webView.Focus();
            UpdateActive();
            if (loginShowing) Evaluate(PageBridge.FocusLogin);
        }

        protected override void OnDeactivate(EventArgs e)
        {
            base.OnDeactivate(e);
            activated = false;
            UpdateActive();
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            UpdateActive();
        }

        private void UpdateActive()
        {
            if (capture == null) return; // still in the constructor
            capture.SetActive(activated && WindowState != FormWindowState.Minimized, Handle);
        }

        protected override void OnFormClosed(FormClosedEventArgs e)
        {
            SystemEvents.SessionSwitch -= OnSessionSwitch;
            capture.SetActive(false, Handle); // lets go of what is still held on the host
            capture.Dispose();
            base.OnFormClosed(e);
        }

        private void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
        {
            BeginInvoke((Action)delegate
            {
                Log.Write("session " + e.Reason);
                capture.KeysLost();
                UpdateActive();
            });
        }

        private void ShowTitle()
        {
            string title = current == null ? Title : Title + " — " + current.Host;
            if (capture.HookFailed) title += "  (키보드를 가로채지 못했습니다. 시스템 단축키가 이 PC에서 동작합니다)";
            if (Text != title) Text = title;
        }

        private void ApplyFullScreen()
        {
            bool wanted = fullScreen || pageFullScreen;
            bool now = FormBorderStyle == FormBorderStyle.None;
            if (wanted == now) return;
            Log.Write("full screen " + (wanted ? "on" : "off"));
            if (wanted)
            {
                normalBorder = FormBorderStyle;
                normalState = WindowState;
                normalBounds = WindowState == FormWindowState.Normal ? Bounds : RestoreBounds;
                Rectangle screen = Screen.FromControl(this).Bounds;
                WindowState = FormWindowState.Normal;
                FormBorderStyle = FormBorderStyle.None;
                Bounds = screen;
                menu.Visible = false;
                topEdge.Visible = true;
            }
            else
            {
                menuTimer.Stop();
                topEdge.Visible = false;
                menu.Visible = true;
                FormBorderStyle = normalBorder;
                Bounds = normalBounds;
                WindowState = normalState;
            }
        }

        private void ToggleFullScreen()
        {
            if (pageFullScreen)
            {
                fullScreen = false;
                Evaluate("document.exitFullscreen()");
                return;
            }
            fullScreen = !fullScreen;
            ApplyFullScreen();
        }

        private void HideMenuInFullScreen()
        {
            bool open = false;
            foreach (ToolStripMenuItem item in menu.Items) open |= item.DropDown.Visible;
            if (open || PointToClient(Cursor.Position).Y <= menu.Bottom + 4) return;
            menuTimer.Stop();
            if (FormBorderStyle == FormBorderStyle.None) menu.Visible = false;
        }

        // Connecting

        private new void Load(Uri address)
        {
            if (!pageReady) return;
            current = address;
            recentHosts.Add(address);
            capture.SetRemoteShowing(false);
            ShowTitle();
            if (HostAddress.SameOrigin(webView.CoreWebView2.Source, address) && address.Query.Length == 0)
                webView.CoreWebView2.Reload();
            else
                webView.CoreWebView2.Navigate(address.AbsoluteUri);
            webView.Focus();
        }

        private void PromptConnect()
        {
            List<string> recent = recentHosts.List;
            string text = current != null ? HostAddress.Origin(current) : recent.Count > 0 ? recent[0] : "";
            capture.BeginSuspend("connect dialog");
            using (var dialog = new ConnectDialog(recent, text))
            {
                bool accepted = dialog.ShowDialog(this) == DialogResult.OK;
                capture.EndSuspend("connect dialog");
                if (accepted) Load(dialog.Address);
            }
        }

        private void ReloadPage()
        {
            Connect();
        }

        private void ShowLoadError(string reason)
        {
            Log.Write("load error: " + reason);
            capture.SetRemoteShowing(false);
            if (showingError) return;
            showingError = true;
            // Not from inside a WebView2 event: a dialog there would block the browser.
            BeginInvoke((Action)delegate
            {
                DialogResult answer = Ask("호스트에 연결하지 못했습니다.\n" + (current == null ? "" : current.Host) + "\n\n" + reason
                    + "\n\n[다시 시도]를 누르면 다시 연결하고, [취소]를 누르면 다른 주소를 입력합니다.",
                    MessageBoxButtons.RetryCancel, MessageBoxIcon.Warning);
                showingError = false;
                if (answer == DialogResult.Retry) ReloadPage(); else PromptConnect();
            });
        }

        private DialogResult Ask(string text, MessageBoxButtons buttons, MessageBoxIcon icon)
        {
            capture.BeginSuspend("message");
            try { return MessageBox.Show(this, text, Title, buttons, icon); }
            finally { capture.EndSuspend("message"); }
        }

        /// <summary>
        /// Opens a link that leaves the host in the default browser. Web links only: the page
        /// must not be able to start other programs or open files on this PC.
        /// </summary>
        private static void OpenExternally(string link)
        {
            Uri uri;
            if (!Uri.TryCreate(link, UriKind.Absolute, out uri)
                || (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp))
            {
                Log.Write("external link not opened");
                return;
            }
            try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }).Dispose(); }
            catch (System.ComponentModel.Win32Exception e) { Log.Write("external link not opened: " + e.Message); }
            catch (NullReferenceException) { } // handed to a browser that was already running
        }

        private void OnNavigationStarting(object sender, CoreWebView2NavigationStartingEventArgs e)
        {
            if (!e.Uri.StartsWith("about:", StringComparison.Ordinal) && !HostAddress.SameOrigin(e.Uri, current))
            {
                e.Cancel = true;
                OpenExternally(e.Uri);
                return;
            }
            Log.Write("navigation started");
            loginShowing = false;
            capture.SetRemoteShowing(false);
        }

        private void OnNavigationCompleted(object sender, CoreWebView2NavigationCompletedEventArgs e)
        {
            // Cancelled loads and loads that turned into downloads are not failures.
            if (e.IsSuccess || e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled
                || e.WebErrorStatus == CoreWebView2WebErrorStatus.ConnectionAborted) return;
            // The host answered, with an error page of its own.
            if (e.HttpStatusCode != 0) return;
            ShowLoadError("호스트가 켜져 있는지, 이 PC가 Tailscale에 연결되어 있는지, 주소가 맞는지 확인하세요. ("
                + e.WebErrorStatus + ")");
        }

        private async void OnProcessFailed(object sender, CoreWebView2ProcessFailedEventArgs e)
        {
            Log.Write("browser process failed: " + e.ProcessFailedKind + " " + e.Reason);
            if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited)
            {
                capture.SetRemoteShowing(false);
                await Task.Yield(); // the control cannot be replaced from inside its own event
                if (await CreateWebView()) ShowLoadError("페이지를 표시하는 프로그램이 종료되었습니다.");
            }
            else if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited)
            {
                capture.SetRemoteShowing(false);
                bool again = DateTime.UtcNow - lastRendererExit < TimeSpan.FromSeconds(15);
                lastRendererExit = DateTime.UtcNow;
                // Twice in a row: ask instead of reloading in a loop.
                if (again) ShowLoadError("페이지를 표시하는 프로그램이 연달아 종료되었습니다.");
                else BeginInvoke((Action)ReloadPage);
            }
        }

        private void OnScriptDialog(object sender, CoreWebView2ScriptDialogOpeningEventArgs e)
        {
            CoreWebView2Deferral deferral = e.GetDeferral();
            BeginInvoke((Action)delegate
            {
                using (deferral)
                {
                    bool confirm = e.Kind == CoreWebView2ScriptDialogKind.Confirm;
                    if (e.Kind == CoreWebView2ScriptDialogKind.Beforeunload) e.Accept();
                    else if (Ask(e.Message, confirm ? MessageBoxButtons.OKCancel : MessageBoxButtons.OK, MessageBoxIcon.None)
                             == DialogResult.OK && e.Kind != CoreWebView2ScriptDialogKind.Prompt) e.Accept();
                }
            });
        }

        // Page

        private async void Evaluate(string script)
        {
            await Run(core => core.ExecuteScriptAsync(script));
        }

        private async Task Run(Func<CoreWebView2, Task<string>> action)
        {
            if (!pageReady) return;
            try { await action(webView.CoreWebView2); }
            catch (COMException e) { Log.Write("page call failed: " + e.Message); }
            catch (InvalidOperationException e) { Log.Write("page call failed: " + e.Message); }
        }

        /// <summary>
        /// The page has just been given Ctrl+V and waits a moment for a paste event, as in a
        /// browser. The empty script makes sure the page has handled the key first.
        /// </summary>
        private async void PasteFromClipboard()
        {
            await Run(core => core.ExecuteScriptAsync("0"));
            await Run(core => core.CallDevToolsProtocolMethodAsync("Input.dispatchKeyEvent", PageBridge.PasteCommand));
        }

        private void OnMessage(object sender, CoreWebView2WebMessageReceivedEventArgs e)
        {
            if (!HostAddress.SameOrigin(e.Source, current)) return;
            Dictionary<string, object> body;
            string name = PageBridge.Parse(e.WebMessageAsJson, out body);
            object value;
            switch (name)
            {
                case "trvState":
                    capture.SetRemoteShowing(body.TryGetValue("remote", out value) && true.Equals(value));
                    bool login = body.TryGetValue("login", out value) && true.Equals(value);
                    if (login) { webView.Focus(); Evaluate(PageBridge.FocusLogin); }
                    else if (loginShowing) Evaluate(PageBridge.BlurLogin);
                    loginShowing = login;
                    break;
                case "trvClipboard":
                    if (body.TryGetValue("text", out value) && value is string) WriteClipboard((string)value);
                    break;
                case "trvClipboardRead":
                    if (body.TryGetValue("id", out value) && value is int)
                        ((CoreWebView2)sender).PostWebMessageAsJson(PageBridge.ClipboardReply(value, ReadClipboard()));
                    break;
                case "trvStats":
                    if (body.TryGetValue("line", out value) && value is string)
                    {
                        var line = (string)value;
                        Log.Write("stream " + line.Substring(0, Math.Min(line.Length, 1200)));
                    }
                    break;
            }
        }

        private static void WriteClipboard(string text)
        {
            if (Encoding.UTF8.GetByteCount(text) > PageBridge.MaxClipboardBytes) return;
            try
            {
                if (text.Length == 0) Clipboard.Clear();
                else Clipboard.SetDataObject(text.Replace("\r\n", "\n").Replace("\n", "\r\n"), true, 10, 50);
            }
            catch (ExternalException e) { Log.Write("clipboard not written: " + e.Message); }
        }

        /// <summary>
        /// This PC's clipboard text for the page's clipboard sync. Null (refused) while the
        /// remote screen is not in front: what is copied in other programs stays on this PC.
        /// Only the length is logged.
        /// </summary>
        private string ReadClipboard()
        {
            if (!capture.RemoteInFront)
            {
                Log.Write("clipboard read by page: refused, remote screen not in front");
                return null;
            }
            try
            {
                string text = Clipboard.GetText(TextDataFormat.UnicodeText).Replace("\r\n", "\n");
                int size = Encoding.UTF8.GetByteCount(text);
                Log.Write("clipboard read by page: " + size + " bytes");
                return size <= PageBridge.MaxClipboardBytes ? text : "";
            }
            catch (ExternalException e)
            {
                Log.Write("clipboard not read: " + e.Message);
                return null;
            }
        }

        // Menu

        private MenuStrip BuildMenu()
        {
            var connection = new ToolStripMenuItem("연결(&C)");
            connection.DropDownItems.Add(Item("호스트에 연결(&O)…", Keys.Control | Keys.Shift | Keys.O, PromptConnect));
            connection.DropDownItems.Add(Item("새로 고침(&R)", Keys.Control | Keys.Shift | Keys.R, ReloadPage));
            connection.DropDownItems.Add(new ToolStripSeparator());
            connection.DropDownItems.Add(Item("끝내기(&X)", Keys.None, Close));

            var view = new ToolStripMenuItem("보기(&V)");
            view.DropDownItems.Add(Item("영상 다시 표시(&S)", Keys.None, delegate
            {
                Log.Write("manual video refresh requested");
                Evaluate(PageBridge.RefreshVideo);
            }));
            view.DropDownItems.Add(Item("전체 화면(&F)", Keys.F11, ToggleFullScreen));

            var help = new ToolStripMenuItem("도움말(&H)");
            help.DropDownItems.Add(new ToolStripMenuItem("이 PC로 돌아가기: " + ReleaseChord) { Enabled = false });
            help.DropDownItems.Add(Item("로그 폴더 열기(&L)", Keys.None, delegate { Process.Start("explorer.exe", "\"" + folder + "\""); }));
            help.DropDownItems.Add(Item("정보(&A)", Keys.None, delegate
            {
                Ask(Title + " " + Application.ProductVersion + "\n\nhttps://github.com/kstost/cokactail-viewer\nGNU Affero General Public License v3.0",
                    MessageBoxButtons.OK, MessageBoxIcon.Information);
            }));

            var strip = new MenuStrip { Dock = DockStyle.Top, BackColor = SystemColors.Control };
            strip.Items.AddRange(new ToolStripItem[] { connection, view, help });
            return strip;
        }

        private static ToolStripMenuItem Item(string text, Keys shortcut, Action action)
        {
            var item = new ToolStripMenuItem(text) { ShortcutKeys = shortcut };
            item.Click += delegate { action(); };
            return item;
        }
    }
}

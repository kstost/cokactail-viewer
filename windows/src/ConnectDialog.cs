using System;
using System.Collections.Generic;
using System.Drawing;
using System.Windows.Forms;

namespace CokacRemoteViewer
{
    public sealed class ConnectDialog : Form
    {
        private readonly ComboBox address;

        public Uri Address { get; private set; }

        public ConnectDialog(IEnumerable<string> recent, string current)
        {
            Text = "CokacRemote 호스트에 연결";
            Font = SystemFonts.MessageBoxFont;
            AutoScaleDimensions = new SizeF(96, 96);
            AutoScaleMode = AutoScaleMode.Dpi;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            StartPosition = FormStartPosition.CenterParent;
            MaximizeBox = MinimizeBox = ShowInTaskbar = false;
            ClientSize = new Size(460, 142);

            var help = new Label
            {
                Text = "호스트 주소를 입력하세요.\n예: my-pc.your-tailnet.ts.net (포트를 생략하면 :7443)",
                Bounds = new Rectangle(16, 14, 428, 40),
            };
            address = new ComboBox { Bounds = new Rectangle(16, 60, 428, 24), Name = "address" };
            foreach (string host in recent) address.Items.Add(host);
            address.Text = current ?? "";
            var connect = new Button { Text = "연결", Bounds = new Rectangle(264, 100, 86, 28), Name = "connect" };
            var cancel = new Button { Text = "취소", Bounds = new Rectangle(358, 100, 86, 28), DialogResult = DialogResult.Cancel };
            connect.Click += delegate
            {
                Address = HostAddress.Normalize(address.Text);
                if (Address != null) DialogResult = DialogResult.OK;
                else MessageBox.Show(this, address.Text, "주소를 이해하지 못했습니다", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            };
            AcceptButton = connect;
            CancelButton = cancel;
            Controls.AddRange(new Control[] { address, connect, cancel, help });
        }
    }
}

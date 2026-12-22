using System;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("CokacRemote Viewer")]
[assembly: AssemblyProduct("CokacRemote Viewer")]
[assembly: AssemblyCopyright("GNU Affero General Public License v3.0")]

namespace CokacRemoteViewer
{
    internal static class Program
    {
        [STAThread]
        private static void Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            string folder = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CokacRemoteViewer");
            Log.Start(Path.Combine(folder, "log.txt"));
            Log.Write("version " + Application.ProductVersion + " Windows " + Environment.OSVersion.Version);
            AppDomain.CurrentDomain.UnhandledException += (sender, e) =>
            {
                Log.Write("crash: " + e.ExceptionObject);
                Log.Stop();
            };
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
            Application.Run(new ViewerForm(folder, HostAddress.FromArguments(args)));
            Log.Stop();
        }
    }
}

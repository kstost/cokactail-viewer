using System;
using System.Collections.Concurrent;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace CokacRemoteViewer
{
    /// <summary>
    /// Appends to one file across launches and keeps the latest two 5 MiB segments. A
    /// background thread does the writing, so neither the keyboard hook nor the window waits.
    /// </summary>
    public static class Log
    {
        public static string FilePath;
        public static long Limit = 5 * 1024 * 1024;

        private static readonly BlockingCollection<string> queue = new BlockingCollection<string>();
        private static Thread writer;

        public static void Start(string path)
        {
            FilePath = path;
            writer = new Thread(Run) { IsBackground = true, Name = "log" };
            writer.Start();
            Write("---- CokacRemote Viewer launch ----");
        }

        public static void Write(string message)
        {
            if (writer == null || queue.IsAddingCompleted) return;
            string time = DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);
            try { queue.Add(time + " " + message.Replace('\n', ' ').Replace('\r', ' ') + "\n"); }
            catch (InvalidOperationException) { } // the app is quitting
        }

        /// <summary>Writes what is left. Nothing is logged after this.</summary>
        public static void Stop()
        {
            if (writer == null) return;
            queue.CompleteAdding();
            writer.Join(2000);
        }

        private static void Run()
        {
            foreach (string line in queue.GetConsumingEnumerable())
            {
                try
                {
                    byte[] data = Encoding.UTF8.GetBytes(line);
                    Directory.CreateDirectory(Path.GetDirectoryName(FilePath));
                    var file = new FileInfo(FilePath);
                    if (file.Exists && file.Length + data.Length > Limit)
                    {
                        string previous = Path.Combine(file.DirectoryName, "log.previous.txt");
                        File.Delete(previous);
                        File.Move(FilePath, previous);
                    }
                    // Shared, so that a second viewer window can log to the same file.
                    using (var stream = new FileStream(FilePath, FileMode.Append, FileAccess.Write,
                                                       FileShare.ReadWrite | FileShare.Delete))
                        stream.Write(data, 0, data.Length);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }
    }
}

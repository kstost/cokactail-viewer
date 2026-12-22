using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace CokacRemoteViewer
{
    public static class HostAddress
    {
        /// <summary>
        /// Accepts "my-pc.tailnet.ts.net", "my-pc.tailnet.ts.net:7443" or a full URL.
        /// Null if it is not an address. Without a port, https means 7443.
        /// </summary>
        public static Uri Normalize(string raw)
        {
            string text = (raw ?? "").Trim();
            if (text.Length == 0) return null;
            if (!text.Contains("://")) text = "https://" + text;
            Uri uri;
            if (!Uri.TryCreate(text, UriKind.Absolute, out uri)) return null;
            if (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp) return null;
            if (uri.Host.Length == 0) return null;
            // Uri does not tell "no port" from an explicit :443.
            string authority = text.Substring(text.IndexOf("://", StringComparison.Ordinal) + 3).Split('/', '?', '#')[0];
            if (uri.Scheme == Uri.UriSchemeHttps && !Regex.IsMatch(authority, @":\d+$"))
                return new UriBuilder(uri) { Port = 7443 }.Uri;
            return uri;
        }

        public static bool SameOrigin(Uri a, Uri b)
        {
            return a != null && b != null && a.Scheme == b.Scheme && a.Port == b.Port
                && string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase);
        }

        public static bool SameOrigin(string a, Uri b)
        {
            Uri uri;
            return Uri.TryCreate(a, UriKind.Absolute, out uri) && SameOrigin(uri, b);
        }

        /// <summary>Only the origin, so that a "?token=" secret is never written to disk.</summary>
        public static string Origin(Uri uri)
        {
            return uri.GetComponents(UriComponents.Scheme | UriComponents.Host | UriComponents.StrongPort,
                                     UriFormat.UriEscaped) + "/";
        }

        /// <summary>The address given on the command line: the first argument that is one.</summary>
        public static Uri FromArguments(string[] args)
        {
            for (int i = 0; i < args.Length; i++)
            {
                if (args[i].StartsWith("-", StringComparison.Ordinal))
                {
                    if (i + 1 < args.Length && !args[i + 1].StartsWith("-", StringComparison.Ordinal)) i++;
                    continue;
                }
                Uri uri = Normalize(args[i]);
                if (uri != null) return uri;
            }
            return null;
        }
    }

    /// <summary>The last eight hosts, newest first.</summary>
    public sealed class RecentHosts
    {
        private readonly string path;

        public RecentHosts(string path)
        {
            this.path = path;
        }

        public List<string> List
        {
            get
            {
                try { return File.ReadAllLines(path).Where(line => HostAddress.Normalize(line) != null).Take(8).ToList(); }
                catch (IOException) { return new List<string>(); }
                catch (UnauthorizedAccessException) { return new List<string>(); }
            }
        }

        public void Add(Uri uri)
        {
            string origin = HostAddress.Origin(uri);
            List<string> hosts = List;
            hosts.Remove(origin);
            hosts.Insert(0, origin);
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                File.WriteAllLines(path, hosts.Take(8));
            }
            catch (IOException e) { Log.Write("recent hosts not saved: " + e.Message); }
            catch (UnauthorizedAccessException e) { Log.Write("recent hosts not saved: " + e.Message); }
        }
    }
}

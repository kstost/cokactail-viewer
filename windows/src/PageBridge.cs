using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Web.Script.Serialization;

namespace CokacRemoteViewer
{
    public static class PageBridge
    {
        public const int MaxClipboardBytes = 16 * 1024 * 1024;

        public const string RefreshVideo = "window.dispatchEvent(new Event('trv-refresh-video'))";
        public const string FocusLogin = "(function(){var f=document.getElementById('authToken');if(f)f.focus();})()";
        public const string BlurLogin =
            "(function(){var f=document.getElementById('authToken');if(f&&document.activeElement===f)f.blur();})()";

        /// <summary>
        /// Runs the "paste" editing command in the page: a real paste event with this PC's
        /// clipboard. No key or code, so the page does not take it for a key press.
        /// </summary>
        public const string PasteCommand = "{\"type\":\"rawKeyDown\",\"commands\":[\"paste\"]}";

        // Dispatches the key on the viewer's stage, focusing it first, so that the viewer's
        // paste capture and focus checks behave as for a typed key. Same as in the Mac app.
        private const string DispatchFunction =
            "(function(p){var s=document.getElementById('stage'),a=document.activeElement,t;"
            + "if(s){if(!(a&&s.contains(a))){try{s.focus({preventScroll:true});}catch(e){}a=document.activeElement;}"
            + "t=(a&&s.contains(a))?a:s;}else{t=a||document.body;}if(!t)return;"
            + "t.dispatchEvent(new KeyboardEvent(p.type,{code:p.code,key:p.key,keyCode:p.keyCode,which:p.keyCode,"
            + "location:p.location,repeat:p.repeat,metaKey:p.meta,ctrlKey:p.ctrl,altKey:p.alt,shiftKey:p.shift,"
            + "modifierCapsLock:p.caps,bubbles:true,cancelable:true,composed:true}));})";

        private static readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };

        public static string DocumentScript
        {
            get
            {
                using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("page.js"))
                using (var reader = new StreamReader(stream))
                    return reader.ReadToEnd();
            }
        }

        public static string DispatchKey(Forward forward)
        {
            bool shift = (forward.Modifiers & Modifiers.Shift) != 0;
            KeyMap.Entry entry = forward.Entry;
            return DispatchFunction + "(" + json.Serialize(new Dictionary<string, object>
            {
                { "type", forward.Down ? "keydown" : "keyup" },
                { "code", entry.Code },
                { "key", shift ? entry.ShiftedKey : entry.Key },
                { "keyCode", entry.LegacyKeyCode },
                { "location", entry.Location },
                { "repeat", forward.IsRepeat },
                { "meta", (forward.Modifiers & Modifiers.Meta) != 0 },
                { "ctrl", (forward.Modifiers & Modifiers.Control) != 0 },
                { "alt", (forward.Modifiers & Modifiers.Alt) != 0 },
                { "shift", shift },
                { "caps", (forward.Modifiers & Modifiers.CapsLock) != 0 },
            }) + ");";
        }

        /// <summary>The name and body of a message from page.js; the name is null if it is not one.</summary>
        public static string Parse(string message, out Dictionary<string, object> body)
        {
            body = null;
            Dictionary<string, object> parsed;
            try { parsed = json.DeserializeObject(message) as Dictionary<string, object>; }
            catch (System.ArgumentException) { return null; }
            catch (System.InvalidOperationException) { return null; }
            object name, value;
            if (parsed == null || !parsed.TryGetValue("name", out name) || !parsed.TryGetValue("body", out value)) return null;
            body = value as Dictionary<string, object>;
            return body == null ? null : name as string;
        }

        public static string ClipboardReply(object id, string text)
        {
            return json.Serialize(new Dictionary<string, object> { { "id", id }, { "text", text } });
        }
    }
}

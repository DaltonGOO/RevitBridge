using System;
using System.Collections.Generic;
using System.Linq;
using Autodesk.Revit.UI;
using Autodesk.Revit.UI.Events;

namespace RevitBridge
{
    /// <summary>
    /// Records every dialog Revit is about to show and, while auto mode is on, answers it so nobody
    /// has to click. Auto mode always expires, so it can never be left on to swallow the dialogs
    /// of someone working in Revit by hand.
    /// </summary>
    internal static class DialogWatcher
    {
        private const int MaxLog = 200;

        private static readonly Dictionary<string, int> Answers = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase)
        {
            ["Ok"] = 1, ["Cancel"] = 2, ["Retry"] = 4, ["Yes"] = 6, ["No"] = 7, ["Close"] = 8,
            ["CommandLink1"] = 1001, ["CommandLink2"] = 1002, ["CommandLink3"] = 1003, ["CommandLink4"] = 1004,
        };

        private static readonly object Gate = new object();
        private static readonly List<Dictionary<string, object?>> Log = new List<Dictionary<string, object?>>();
        private static List<KeyValuePair<string, int>> _rules = new List<KeyValuePair<string, int>>();
        private static int? _default;
        private static DateTime _autoUntilUtc = DateTime.MinValue;

        public static void Attach(UIControlledApplication app) => app.DialogBoxShowing += OnDialog;

        public static void Detach(UIControlledApplication app) => app.DialogBoxShowing -= OnDialog;

        /// <summary>Turns auto-answering on for a limited time. Rules match on the dialog id or its text.</summary>
        public static void SetAuto(string? defaultAnswer, IEnumerable<KeyValuePair<string, string>>? rules, int seconds)
        {
            var parsed = (rules ?? Enumerable.Empty<KeyValuePair<string, string>>())
                .Select(r => new KeyValuePair<string, int>(r.Key, Parse(r.Value))).ToList();
            int? fallback = string.IsNullOrWhiteSpace(defaultAnswer) ? (int?)null : Parse(defaultAnswer!);

            lock (Gate)
            {
                _rules = parsed;
                _default = fallback;
                _autoUntilUtc = DateTime.UtcNow.AddSeconds(Math.Max(1, Math.Min(seconds <= 0 ? 300 : seconds, 3600)));
            }
        }

        public static void SetOff()
        {
            lock (Gate) { _autoUntilUtc = DateTime.MinValue; }
        }

        public static void Clear()
        {
            lock (Gate) { Log.Clear(); }
        }

        public static Dictionary<string, object?> State()
        {
            lock (Gate)
            {
                var left = (_autoUntilUtc - DateTime.UtcNow).TotalSeconds;
                return new Dictionary<string, object?>
                {
                    ["mode"] = left > 0 ? "auto" : "off",
                    ["secondsLeft"] = left > 0 ? (int)left : 0,
                    ["log"] = Log.ToList(),
                };
            }
        }

        private static int Parse(string answer)
        {
            if (Answers.TryGetValue(answer.Trim(), out var code)) return code;
            if (int.TryParse(answer, out code)) return code;
            throw new ArgumentException($"Unknown dialog answer '{answer}'. Use one of: {string.Join(", ", Answers.Keys)}, or a number.");
        }

        private static string Name(int code)
        {
            foreach (var pair in Answers) if (pair.Value == code) return pair.Key;
            return code.ToString();
        }

        private static void OnDialog(object? sender, DialogBoxShowingEventArgs e)
        {
            string kind = "dialog", message = "";
            if (e is TaskDialogShowingEventArgs task) { kind = "taskDialog"; message = task.Message ?? ""; }
            else if (e is MessageBoxShowingEventArgs box) { kind = "messageBox"; message = box.Message ?? ""; }
            string id = e.DialogId ?? "";
            string outcome = "shown to the user";

            lock (Gate)
            {
                if (DateTime.UtcNow < _autoUntilUtc)
                {
                    int? code = _default;
                    foreach (var rule in _rules)
                    {
                        if (id.IndexOf(rule.Key, StringComparison.OrdinalIgnoreCase) >= 0 ||
                            message.IndexOf(rule.Key, StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            code = rule.Value;
                            break;
                        }
                    }

                    if (code != null)
                    {
                        try
                        {
                            e.OverrideResult(code.Value);
                            outcome = "answered " + Name(code.Value);
                        }
                        catch (Exception ex)
                        {
                            outcome = "could not answer: " + ex.Message;
                        }
                    }
                }

                Log.Add(new Dictionary<string, object?>
                {
                    ["time"] = DateTime.Now.ToString("HH:mm:ss"),
                    ["kind"] = kind,
                    ["id"] = id,
                    ["message"] = message,
                    ["outcome"] = outcome,
                });
                if (Log.Count > MaxLog) Log.RemoveRange(0, Log.Count - MaxLog);
            }
        }
    }
}

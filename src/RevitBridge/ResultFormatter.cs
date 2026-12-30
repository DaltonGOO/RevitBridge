using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using Autodesk.Revit.DB;

namespace RevitBridge
{
    /// <summary>
    /// Turns whatever the invoked code returned into plain dictionaries, lists and primitives that
    /// serialize safely. Revit objects are summarized rather than walked property by property.
    /// </summary>
    internal static class ResultFormatter
    {
        private const int MaxDepth = 10;
        private const int MaxItems = 1000;

        public static object? Format(object? value) => Format(value, 0);

        private static object? Format(object? value, int depth)
        {
            if (value == null) return null;
            if (depth > MaxDepth) return value.ToString();

            switch (value)
            {
                case string or bool or decimal:
                    return value;
                case Enum e:
                    return e.ToString();
                case ElementId id:
                    return id.Value;
                case XYZ p:
                    return new Dictionary<string, object?> { ["x"] = p.X, ["y"] = p.Y, ["z"] = p.Z };
                case UV uv:
                    return new Dictionary<string, object?> { ["u"] = uv.U, ["v"] = uv.V };
                case Element element:
                    return new Dictionary<string, object?>
                    {
                        ["id"] = element.Id.Value,
                        ["name"] = Safe(() => element.Name),
                        ["category"] = Safe(() => element.Category?.Name),
                        ["class"] = element.GetType().Name,
                    };
                case IDictionary dictionary:
                {
                    var map = new Dictionary<string, object?>();
                    foreach (DictionaryEntry entry in dictionary)
                        map[entry.Key.ToString() ?? ""] = Format(entry.Value, depth + 1);
                    return map;
                }
                case ITuple tuple:
                {
                    var items = new List<object?>();
                    for (var i = 0; i < tuple.Length; i++) items.Add(Format(tuple[i], depth + 1));
                    return items;
                }
                case IEnumerable sequence:
                {
                    var items = new List<object?>();
                    foreach (var item in sequence)
                    {
                        if (items.Count == MaxItems)
                        {
                            items.Add($"... truncated at {MaxItems} items");
                            break;
                        }
                        items.Add(Format(item, depth + 1));
                    }
                    return items;
                }
            }

            var type = value.GetType();
            if (type.IsPrimitive) return value;

            if (IsAnonymous(type))
            {
                var map = new Dictionary<string, object?>();
                foreach (var property in type.GetProperties(BindingFlags.Public | BindingFlags.Instance))
                    map[property.Name] = Format(property.GetValue(value), depth + 1);
                return map;
            }

            return value.ToString();
        }

        private static bool IsAnonymous(Type type) =>
            type.Name.StartsWith("<>", StringComparison.Ordinal) &&
            type.IsDefined(typeof(CompilerGeneratedAttribute), false);

        private static string? Safe(Func<string?> read)
        {
            try { return read(); }
            catch { return null; }
        }
    }
}

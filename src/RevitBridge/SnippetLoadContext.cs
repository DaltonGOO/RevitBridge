using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.Loader;
using Autodesk.Revit.UI;

namespace RevitBridge
{
    /// <summary>
    /// A fresh load context per run. Assemblies are read into memory, so the files on disk are
    /// never locked and each run sees the latest build, even if an older copy of the same add-in
    /// is already loaded in Revit.
    /// </summary>
    internal sealed class SnippetLoadContext : AssemblyLoadContext
    {
        private static readonly string RevitDir =
            Path.GetDirectoryName(typeof(UIApplication).Assembly.Location) ?? "";

        // ...\dotnet\shared\Microsoft.NETCore.App\8.0.x -> ...\dotnet\shared
        private static readonly string RuntimeRoot =
            Path.GetFullPath(Path.Combine(Path.GetDirectoryName(typeof(object).Assembly.Location) ?? "", "..", ".."));

        private readonly string _mainPath;
        private readonly string _directory;

        public SnippetLoadContext(string mainPath)
            : base("RevitBridge:" + Path.GetFileName(mainPath), isCollectible: true)
        {
            _mainPath = Path.GetFullPath(mainPath);
            _directory = Path.GetDirectoryName(_mainPath) ?? "";
        }

        public Assembly LoadMain() => LoadFromBytes(_mainPath);

        protected override Assembly? Load(AssemblyName assemblyName)
        {
            var name = assemblyName.Name;
            if (string.IsNullOrEmpty(name)) return null;

            // Revit's and .NET's own assemblies must be shared with the host, never copied.
            if (IsHostAssembly(name)) return null;

            var candidate = Path.Combine(_directory, name + ".dll");
            return File.Exists(candidate) ? LoadFromBytes(candidate) : null;
        }

        private static bool IsHostAssembly(string name)
        {
            var loaded = Default.Assemblies.FirstOrDefault(a =>
                !a.IsDynamic && string.Equals(a.GetName().Name, name, StringComparison.OrdinalIgnoreCase));
            if (loaded == null || string.IsNullOrEmpty(loaded.Location)) return false;

            return IsUnder(loaded.Location, RevitDir) || IsUnder(loaded.Location, RuntimeRoot);
        }

        private static bool IsUnder(string path, string root) =>
            root.Length > 0 && path.StartsWith(root.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase);

        private Assembly LoadFromBytes(string path)
        {
            using var assembly = new MemoryStream(File.ReadAllBytes(path));
            var symbolsPath = Path.ChangeExtension(path, ".pdb");
            if (!File.Exists(symbolsPath)) return LoadFromStream(assembly);

            // Symbols give file and line numbers in stack traces.
            using var symbols = new MemoryStream(File.ReadAllBytes(symbolsPath));
            return LoadFromStream(assembly, symbols);
        }
    }
}

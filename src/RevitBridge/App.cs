using System;
using System.IO;
using Autodesk.Revit.UI;

namespace RevitBridge
{
    /// <summary>Starts the bridge server when Revit starts and stops it when Revit closes.</summary>
    public class App : IExternalApplication
    {
        internal static readonly string HomeDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "RevitBridge");

        private BridgeServer? _server;

        public Result OnStartup(UIControlledApplication application)
        {
            try
            {
                var mainThread = new MainThread();
                mainThread.Attach(ExternalEvent.Create(mainThread));

                DialogWatcher.Attach(application);

                _server = new BridgeServer(mainThread, application.ControlledApplication.VersionNumber);
                _server.Start();
                Log($"Started on port {_server.Port} (Revit {application.ControlledApplication.VersionNumber})");
            }
            catch (Exception ex)
            {
                // Never block Revit startup because the bridge could not start.
                Log("Startup failed: " + ex);
            }

            return Result.Succeeded;
        }

        public Result OnShutdown(UIControlledApplication application)
        {
            try { DialogWatcher.Detach(application); _server?.Dispose(); }
            catch (Exception ex) { Log("Shutdown failed: " + ex); }
            return Result.Succeeded;
        }

        internal static void Log(string message)
        {
            try
            {
                Directory.CreateDirectory(HomeDir);
                File.AppendAllText(
                    Path.Combine(HomeDir, "bridge.log"),
                    $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] {message}{Environment.NewLine}");
            }
            catch
            {
                // Logging must never throw.
            }
        }
    }
}

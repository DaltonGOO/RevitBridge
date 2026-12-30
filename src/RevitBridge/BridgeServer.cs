using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading.Tasks;
using Autodesk.Revit.UI;

namespace RevitBridge
{
    /// <summary>
    /// Loopback-only HTTP server. Every request must carry the per-session token that is written
    /// to %LOCALAPPDATA%\RevitBridge\instances\{pid}.json, readable only by the current user.
    /// </summary>
    internal sealed class BridgeServer : IDisposable
    {
        private const string TokenHeader = "X-RevitBridge-Token";

        private static readonly JsonSerializerOptions Json = new JsonSerializerOptions
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            PropertyNameCaseInsensitive = true,
            NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        };

        private readonly MainThread _mainThread;
        private readonly string _revitVersion;
        private readonly string _token = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        private readonly string _instanceFile;
        private HttpListener? _listener;
        private volatile bool _stopping;

        public BridgeServer(MainThread mainThread, string revitVersion)
        {
            _mainThread = mainThread;
            _revitVersion = revitVersion;
            _instanceFile = Path.Combine(App.HomeDir, "instances", Environment.ProcessId + ".json");
        }

        public int Port { get; private set; }

        public void Start()
        {
            Exception? last = null;
            for (var attempt = 0; attempt < 5 && _listener == null; attempt++)
            {
                var port = FindFreePort();
                var listener = new HttpListener();
                listener.Prefixes.Add($"http://127.0.0.1:{port}/");
                try
                {
                    listener.Start();
                    _listener = listener;
                    Port = port;
                }
                catch (HttpListenerException ex)
                {
                    last = ex; // Port was taken between probing and binding; try another.
                }
            }

            if (_listener == null) throw new InvalidOperationException("Could not bind a loopback port.", last);

            WriteInstanceFile();
            _ = Task.Run(AcceptLoop);
        }

        public void Dispose()
        {
            _stopping = true;
            try { _listener?.Close(); } catch { /* already closed */ }
            try { File.Delete(_instanceFile); } catch { /* best effort */ }
        }

        private static int FindFreePort()
        {
            var probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            try { return ((IPEndPoint)probe.LocalEndpoint).Port; }
            finally { probe.Stop(); }
        }

        private void WriteInstanceFile()
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_instanceFile)!);
            var info = new Dictionary<string, object?>
            {
                ["pid"] = Environment.ProcessId,
                ["port"] = Port,
                ["token"] = _token,
                ["revitVersion"] = _revitVersion,
                ["revitDir"] = Path.GetDirectoryName(typeof(UIApplication).Assembly.Location),
                ["bridgeVersion"] = BridgeVersion,
                ["started"] = DateTime.UtcNow.ToString("o"),
            };
            File.WriteAllText(_instanceFile, JsonSerializer.Serialize(info, Json));
        }

        private static string BridgeVersion =>
            typeof(BridgeServer).Assembly.GetName().Version?.ToString(3) ?? "0.0.0";

        private async Task AcceptLoop()
        {
            while (!_stopping)
            {
                HttpListenerContext context;
                try
                {
                    context = await _listener!.GetContextAsync().ConfigureAwait(false);
                }
                catch (Exception ex)
                {
                    if (!_stopping) App.Log("Accept loop stopped: " + ex.Message);
                    return;
                }

                _ = Task.Run(() => Handle(context));
            }
        }

        private async Task Handle(HttpListenerContext context)
        {
            var clock = Stopwatch.StartNew();
            var status = 200;
            Dictionary<string, object?> payload;

            try
            {
                if (!TokenMatches(context.Request.Headers[TokenHeader]))
                {
                    status = 401;
                    payload = Failure("Unauthorized", $"Missing or wrong {TokenHeader} header.", null);
                }
                else
                {
                    payload = await Route(context.Request).ConfigureAwait(false);
                }
            }
            catch (Exception ex)
            {
                payload = Failure(ex);
            }

            payload["elapsedMs"] = clock.ElapsedMilliseconds;

            try
            {
                var bytes = JsonSerializer.SerializeToUtf8Bytes(payload, Json);
                context.Response.StatusCode = status;
                context.Response.ContentType = "application/json; charset=utf-8";
                context.Response.ContentLength64 = bytes.Length;
                await context.Response.OutputStream.WriteAsync(bytes, 0, bytes.Length).ConfigureAwait(false);
                context.Response.Close();
            }
            catch (Exception ex)
            {
                App.Log("Could not write response: " + ex.Message);
            }
        }

        private bool TokenMatches(string? supplied)
        {
            if (string.IsNullOrEmpty(supplied)) return false;
            return CryptographicOperations.FixedTimeEquals(
                Encoding.UTF8.GetBytes(supplied), Encoding.UTF8.GetBytes(_token));
        }

        private async Task<Dictionary<string, object?>> Route(HttpListenerRequest request)
        {
            var path = request.Url!.AbsolutePath.TrimEnd('/').ToLowerInvariant();

            if (request.HttpMethod == "GET" && path == "/ping")
            {
                // Answered without touching Revit, so it works even while Revit is busy.
                return Success(new Dictionary<string, object?>
                {
                    ["pid"] = Environment.ProcessId,
                    ["revitVersion"] = _revitVersion,
                    ["bridgeVersion"] = BridgeVersion,
                }, "");
            }

            if (request.HttpMethod == "GET" && path == "/status")
            {
                var result = await _mainThread.RunAsync(Runner.Status, TimeSpan.FromSeconds(15)).ConfigureAwait(false);
                return Success(result, "");
            }

            // Dialog state is answered without touching Revit, so it works while a dialog blocks Revit.
            if (request.HttpMethod == "GET" && path == "/dialogs")
            {
                return Success(DialogWatcher.State(), "");
            }

            if (request.HttpMethod == "POST" && path == "/dialogs")
            {
                var policy = await ReadBody<DialogPolicy>(request).ConfigureAwait(false) ?? new DialogPolicy();
                if (policy.Clear) DialogWatcher.Clear();
                if (string.Equals(policy.Mode, "auto", StringComparison.OrdinalIgnoreCase))
                    DialogWatcher.SetAuto(policy.Default, policy.Rules, policy.Seconds);
                else if (string.Equals(policy.Mode, "off", StringComparison.OrdinalIgnoreCase))
                    DialogWatcher.SetOff();
                return Success(DialogWatcher.State(), "");
            }

            if (request.HttpMethod == "POST" && path == "/shutdown")
            {
                var shutdown = await ReadBody<ShutdownRequest>(request).ConfigureAwait(false) ?? new ShutdownRequest();
                var result = await _mainThread.RunAsync(app => Runner.Shutdown(app, shutdown.DiscardChanges), TimeSpan.FromSeconds(20)).ConfigureAwait(false);
                return Success(result, "");
            }

            if (request.HttpMethod == "POST" && path == "/invoke")
            {
                InvokeRequest? invoke;
                using (var reader = new StreamReader(request.InputStream, Encoding.UTF8))
                {
                    invoke = JsonSerializer.Deserialize<InvokeRequest>(await reader.ReadToEndAsync().ConfigureAwait(false), Json);
                }

                if (invoke == null) return Failure("BadRequest", "Request body is empty.", null);

                var timeout = TimeSpan.FromSeconds(invoke.TimeoutSeconds > 0 ? invoke.TimeoutSeconds : 60);
                var run = (RunResult)(await _mainThread.RunAsync(app => Runner.Invoke(app, invoke), timeout).ConfigureAwait(false))!;

                if (run.Error == null) return Success(run.Result, run.Output);

                var failure = Failure(run.Error.Type, run.Error.Message, run.Error.StackTrace);
                failure["output"] = run.Output;
                return failure;
            }

            return Failure("NotFound", $"No route for {request.HttpMethod} {path}. Routes: GET /ping, GET /status, GET /dialogs, POST /dialogs, POST /invoke, POST /shutdown.", null);
        }

        private static async Task<T?> ReadBody<T>(HttpListenerRequest request) where T : class
        {
            using var reader = new StreamReader(request.InputStream, Encoding.UTF8);
            var text = await reader.ReadToEndAsync().ConfigureAwait(false);
            return string.IsNullOrWhiteSpace(text) ? null : JsonSerializer.Deserialize<T>(text, Json);
        }

        private static Dictionary<string, object?> Success(object? result, string output) =>
            new Dictionary<string, object?> { ["ok"] = true, ["result"] = result, ["output"] = output };

        private static Dictionary<string, object?> Failure(Exception ex) =>
            Failure(ex.GetType().FullName ?? "Exception", ex.Message, ex.StackTrace);

        private static Dictionary<string, object?> Failure(string type, string message, string? stackTrace) =>
            new Dictionary<string, object?>
            {
                ["ok"] = false,
                ["output"] = "",
                ["error"] = new Dictionary<string, object?>
                {
                    ["type"] = type,
                    ["message"] = message,
                    ["stackTrace"] = stackTrace,
                },
            };
    }
}

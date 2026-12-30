using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using Autodesk.Revit.DB;
using Autodesk.Revit.UI;

namespace RevitBridge
{
    internal sealed class InvokeRequest
    {
        /// <summary>Full path of the DLL to load. It is read into memory, so the file is never locked.</summary>
        public string AssemblyPath { get; set; } = "";
        public string TypeName { get; set; } = "";
        public string MethodName { get; set; } = "Run";
        /// <summary>Passed to the first string parameter of the method, if it has one.</summary>
        public string? Args { get; set; }
        /// <summary>Run inside a TransactionGroup that is rolled back afterwards, leaving the model untouched.</summary>
        public bool Rollback { get; set; }
        public int TimeoutSeconds { get; set; }
    }

    internal sealed class DialogPolicy
    {
        /// <summary>"auto" answers dialogs for a limited time, "off" shows them to the user. Empty leaves the mode alone.</summary>
        public string? Mode { get; set; }
        /// <summary>Answer for dialogs no rule matches, e.g. "Ok" or "Cancel". Empty leaves those dialogs on screen.</summary>
        public string? Default { get; set; }
        /// <summary>Text found in the dialog id or message, mapped to the answer to give.</summary>
        public Dictionary<string, string>? Rules { get; set; }
        public int Seconds { get; set; }
        public bool Clear { get; set; }
    }

    internal sealed class ShutdownRequest
    {
        public bool DiscardChanges { get; set; }
    }

    internal sealed class ErrorInfo
    {
        public string Type = "";
        public string Message = "";
        public string? StackTrace;

        public static ErrorInfo From(Exception ex) => new ErrorInfo
        {
            Type = ex.GetType().FullName ?? "Exception",
            Message = ex.Message,
            StackTrace = ex.ToString(),
        };
    }

    internal sealed class RunResult
    {
        public object? Result;
        public string Output = "";
        public ErrorInfo? Error;
    }

    /// <summary>The work that runs on Revit's main thread.</summary>
    internal static class Runner
    {
        public static object? Status(UIApplication uiapp)
        {
            var app = uiapp.Application;
            var doc = uiapp.ActiveUIDocument?.Document;

            return new Dictionary<string, object?>
            {
                ["revitVersion"] = app.VersionNumber,
                ["revitBuild"] = app.VersionBuild,
                ["activeDocument"] = doc?.Title,
                ["activeDocumentPath"] = doc?.PathName,
                ["activeView"] = doc?.ActiveView?.Name,
                ["openDocuments"] = app.Documents.Cast<Document>().Where(d => !d.IsLinked).Select(d => new Dictionary<string, object?>
                {
                    ["title"] = d.Title,
                    ["path"] = d.PathName,
                    ["unsavedChanges"] = d.IsModified,
                }).ToList(),
            };
        }

        /// <summary>Closes Revit the normal way. Refuses when a document has unsaved changes, unless told to discard them.</summary>
        public static object? Shutdown(UIApplication uiapp, bool discardChanges)
        {
            var unsaved = uiapp.Application.Documents.Cast<Document>()
                .Where(d => !d.IsLinked && d.IsModified).Select(d => d.Title).ToList();
            if (unsaved.Count > 0 && !discardChanges)
                throw new InvalidOperationException(
                    "Not closing Revit: unsaved changes in " + string.Join(", ", unsaved) + ". Save them, or ask again with discard.");

            // Answer "No" to the save prompts on the way out. With nothing unsaved there are none.
            DialogWatcher.SetAuto("No", null, 120);
            uiapp.PostCommand(RevitCommandId.LookupPostableCommandId(PostableCommand.ExitRevit));
            return unsaved.Count == 0 ? "Revit is closing." : "Revit is closing. Discarding changes in " + string.Join(", ", unsaved) + ".";
        }

        public static object? Invoke(UIApplication uiapp, InvokeRequest request)
        {
            var run = new RunResult();
            var originalOut = Console.Out;
            var originalError = Console.Error;
            var captured = new StringWriter();
            Console.SetOut(captured);
            Console.SetError(captured);

            TransactionGroup? group = null;
            try
            {
                if (!File.Exists(request.AssemblyPath))
                    throw new FileNotFoundException("Assembly not found: " + request.AssemblyPath);

                var assembly = new SnippetLoadContext(request.AssemblyPath).LoadMain();
                var type = assembly.GetType(request.TypeName, throwOnError: false)
                    ?? throw new TypeLoadException(
                        $"Type '{request.TypeName}' not found in {Path.GetFileName(request.AssemblyPath)}. Use the full name including namespace.");
                var method = FindMethod(type, request.MethodName);

                if (request.Rollback)
                {
                    var doc = uiapp.ActiveUIDocument?.Document
                        ?? throw new InvalidOperationException("Rollback needs an open document.");
                    group = new TransactionGroup(doc, "RevitBridge run");
                    group.Start();
                }

                var target = method.IsStatic ? null : Activator.CreateInstance(type, nonPublic: true);
                var value = method.Invoke(target, BuildArguments(method, uiapp, request.Args));

                // Format before any rollback: elements created by the code stop being valid after it.
                run.Result = ResultFormatter.Format(value);
            }
            catch (TargetInvocationException ex) when (ex.InnerException != null)
            {
                run.Error = ErrorInfo.From(ex.InnerException);
            }
            catch (Exception ex)
            {
                run.Error = ErrorInfo.From(ex);
            }
            finally
            {
                if (group != null)
                {
                    try
                    {
                        if (group.HasStarted() && !group.HasEnded()) group.RollBack();
                    }
                    catch (Exception ex)
                    {
                        run.Error ??= ErrorInfo.From(ex);
                    }
                    group.Dispose();
                }

                Console.SetOut(originalOut);
                Console.SetError(originalError);
                run.Output = captured.ToString();
            }

            return run;
        }

        private static MethodInfo FindMethod(Type type, string name)
        {
            const BindingFlags all = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;
            var matches = type.GetMethods(all).Where(m => m.Name == name).ToList();

            if (matches.Count == 1) return matches[0];
            if (matches.Count == 0)
                throw new MissingMethodException($"Method '{name}' not found on {type.FullName}.");
            throw new AmbiguousMatchException($"{type.FullName} has {matches.Count} methods named '{name}'. Give the one to test a unique name.");
        }

        /// <summary>Fills each parameter by its type, so the method can ask for whichever Revit objects it needs.</summary>
        private static object?[] BuildArguments(MethodInfo method, UIApplication uiapp, string? args)
        {
            return method.GetParameters().Select(p =>
            {
                var t = p.ParameterType;
                if (t == typeof(UIApplication)) return uiapp;
                if (t == typeof(UIDocument)) return uiapp.ActiveUIDocument;
                if (t == typeof(Document)) return uiapp.ActiveUIDocument?.Document;
                if (t == typeof(Autodesk.Revit.ApplicationServices.Application)) return uiapp.Application;
                if (t == typeof(string)) return (object?)args;
                if (p.HasDefaultValue) return p.DefaultValue;
                throw new ArgumentException(
                    $"Cannot supply parameter '{p.Name}' of type {t.Name}. Supported: UIApplication, UIDocument, Document, Application, string.");
            }).ToArray();
        }
    }
}

---
name: revit-bridge
description: Run and test C# code inside the user's live Revit session through RevitBridge. Use when working on a Revit add-in or the Revit API and you need to check that code works in real Revit - query the open model, call a method from a freshly built add-in DLL, try an API call, or verify a change with all model edits rolled back.
---

# RevitBridge

RevitBridge is an add-in loaded in the user's Revit (2025+). It runs code on Revit's main thread
and returns the result, console output, and any exception. Use it to verify add-in work in real
Revit instead of guessing from the API docs.

The client is `rb.ps1`, next to this file. Call it like this:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.claude\skills\revit-bridge\rb.ps1" <command> ...
```

## Commands

| Command | What it does |
| --- | --- |
| `status` | Revit version, active document, active view, open documents. Run this first. |
| `ping` | Answers even when Revit is busy. Use it to tell "not running" from "blocked by a dialog". |
| `instances` | Lists running Revit sessions that have the bridge. |
| `run <file.cs>` | Compiles a snippet and runs it in Revit. |
| `invoke <dll> -Type <Namespace.Class> -Method <Name>` | Calls a method in an already built DLL. |

Options: `-Rollback` undoes every model change afterwards. `-Reference "a.dll;b.dll"` lets a
snippet use the add-in's own classes. `-ArgsJson '<text>'` is handed to the code as a string.
`-RevitVersion 2026` picks a session when several are open. `-Timeout 120` (seconds, default 60).
`-Raw` prints the JSON response.

Exit code is 0 on success and 1 on a build error, an exception, or a timeout.

## Snippets (`run`)

A snippet is the body of a method. These variables exist: `uiapp` (UIApplication), `uidoc`
(UIDocument, null with no document open), `doc` (Document, same), `args` (string). `System`,
`System.Linq`, `System.Collections.Generic`, `System.Text`, `Autodesk.Revit.DB` and
`Autodesk.Revit.UI` are imported; add more with `using` lines at the top. `return` a value to see
it. `Console.WriteLine` output is captured too.

```csharp
var walls = new FilteredElementCollector(doc).OfClass(typeof(Wall)).Cast<Wall>().ToList();
Console.WriteLine($"{walls.Count} walls");
return walls.GroupBy(w => w.WallType.Name).ToDictionary(g => g.Key, g => g.Count());
```

Return values come back as JSON. Elements become `{id, name, category, class}`, `ElementId`
becomes its number, `XYZ` becomes `{x, y, z}`. Anonymous objects, dictionaries and lists work.
Other objects come back as `ToString()`, so project what you need into an anonymous object.

Write snippets to the session scratchpad directory, not into the user's repo.

## Testing an add-in

Build the add-in, then call into the fresh DLL. The bridge reads DLLs into memory, so it never
locks the build output, and each run uses the newest build even if an older copy of the same
add-in is installed in Revit. No Revit restart is needed between builds.

```powershell
dotnet build C:\dev\MyAddin
rb.ps1 run check.cs -Reference "C:\dev\MyAddin\bin\Debug\net8.0-windows\MyAddin.dll" -Rollback
```

`invoke` fills method parameters by type: `UIApplication`, `UIDocument`, `Document`,
`Application`, and `string` (gets `-ArgsJson`). The method can be static or on a class with a
parameterless constructor.

## Rules that matter

- **Changing the model needs a transaction.** Open one in the snippet
  (`using var t = new Transaction(doc, "x"); t.Start(); ... t.Commit();`).
- **Use `-Rollback` when testing code that edits the model**, unless the user wants the change
  kept. It wraps the run in a TransactionGroup and rolls it back; transactions inside still
  commit normally from the code's point of view. Return what you need to see, because created
  elements are gone afterwards. Without `-Rollback`, edits are real and land in the user's open
  model - ask before making them.
- **Never show a modal dialog** (`TaskDialog.Show`, `MessageBox`, a WPF `ShowDialog`). It blocks
  Revit until the user clicks, and the run times out.
- **`IExternalCommand.Execute` cannot be called directly**, because `ExternalCommandData` cannot
  be constructed. Test the logic the command calls instead; suggest moving it into a method that
  takes `UIApplication` or `Document` if it is all inline.
- A timeout that says Revit did not become idle means a dialog is open or the user is in the
  middle of a command. Ask the user to finish or close it. Do not retry in a loop.
- If no Revit is found: the user needs to start Revit and, on the first start after install,
  choose "Always Load" for RevitBridge. Startup problems are logged to
  `%LOCALAPPDATA%\RevitBridge\bridge.log`.

## Seeing the view

To check something visually, export the active view to a PNG and read the file:

```csharp
var dir = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "RevitBridge");
System.IO.Directory.CreateDirectory(dir);
var options = new ImageExportOptions
{
    ExportRange = ExportRange.CurrentView,
    FilePath = System.IO.Path.Combine(dir, "view"),
    HLRandWFViewsFileType = ImageFileType.PNG,
    ShadowViewsFileType = ImageFileType.PNG,
    ZoomType = ZoomFitType.FitToPage,
    PixelSize = 1600,
};
doc.ExportImage(options);
return System.IO.Directory.GetFiles(dir, "view*.png")
    .OrderByDescending(System.IO.File.GetLastWriteTime).FirstOrDefault();
```

Source and installer: https://github.com/DaltonGOO/RevitBridge

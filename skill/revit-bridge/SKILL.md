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
| `start [-RevitVersion 2026] [-Open model.rvt]` | Starts Revit and waits until it is ready. Exits with code 2 and prints the popup if one is in the way. |
| `wait` | Waits until Revit is ready. Use it after answering a startup popup. |
| `stop [-DiscardChanges] [-Force]` | Closes Revit the normal way. Refuses if a document has unsaved changes. |
| `restart` | `stop`, then `start`. Needed after installing or updating an add-in that Revit loads at startup. |
| `windows` | Lists the popups open in Revit, with their text and buttons. Works even when Revit is blocked or still starting. |
| `click -Button "<text>" [-Window "<text in the popup>"]` | Presses a button on a popup. |
| `dialogs` | Shows the log of dialogs Revit raised, and whether each was answered or left for the user. |
| `dialogs -Auto [-Default Ok] [-Rules "text=Answer;..."] [-Seconds 300]` | Answers Revit's dialogs automatically for a while. `dialogs -Off` stops it. |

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

## Popups, and starting and stopping Revit

Handle Revit's popups yourself. Do not leave them for the user to click.

- **Something seems stuck** (a timeout, or `start` exits with code 2): run `windows`. It prints each
  popup's text and buttons. Answer with `click -Button "..."`, then `wait` or retry.
- **Unsigned add-in prompt at startup** ("The publisher of this add-in could not be verified"):
  click `Always Load` for the user's own add-ins and ones this session built. For anything you
  don't recognise, ask the user.
- **Dialogs your test will raise** (a command's TaskDialogs, save prompts): turn on auto-answer
  first, e.g. `dialogs -Auto -Clear -Rules "Saved=Ok;caught up=CommandLink1" -Seconds 120`. A rule
  matches text in the dialog's id or message. Answers: `Ok`, `Cancel`, `Yes`, `No`, `Close`,
  `Retry`, `CommandLink1` to `CommandLink4` (command links count from the top). Without `-Default`,
  dialogs no rule matches stay on screen. Afterwards run `dialogs` to read what appeared and how it
  was answered; this is also how to assert on a command's dialog text. Auto-answer switches itself
  off after `-Seconds` so it can't swallow the user's own dialogs later; turn it off sooner with
  `dialogs -Off` when done.
- **Avoid `-Default`.** Write a rule for each dialog you expect and leave the rest on screen. A
  blanket default once answered Revit's own warning dialog (`Dialog_Revit_DocWarnDialog`, e.g.
  "Multiple Spaces are in the same enclosed region") in a way that cancelled a link reload, and
  the test then failed for a reason that had nothing to do with the add-in. For Revit's own
  warning and error dialogs, use `windows` and `click -Button "OK"`.
- A TaskDialog's `message` in the log is its main instruction only, so write rules against that
  line. Add-in TaskDialogs usually have an empty id.
- Auto-answer only sees dialogs Revit raises through its API (TaskDialogs and message boxes). A
  WPF or WinForms window opened by an add-in shows up in `windows` instead; use `click`.
- To test a changed linked model, replace the linked file on disk while the host is closed, then
  open the host. Opening a model that loads a changed link can raise warnings; expect a popup.
- **To run a real ribbon command**, post it from a snippet and let auto-answer handle its dialogs:
  `uiapp.PostCommand(RevitCommandId.LookupCommandId("CustomCtrl_%CustomCtrl_%<Tab>%<Panel>%<ButtonName>"))`.
  The command runs after the snippet returns, with real `ExternalCommandData`.
- **Restart Revit** with `restart` after changing an add-in that is loaded at startup. `stop`
  refuses when a document has unsaved changes. Only pass `-DiscardChanges` for documents you
  created for testing, never for the user's work; ask them to save instead. `-Force` ends the
  process if Revit will not close.
- Revit 2026 loads a new `.addin` manifest as soon as it appears in the Addins folder, and raises
  the unsigned prompt right then.

## Rules that matter

- **Changing the model needs a transaction.** Open one in the snippet
  (`using var t = new Transaction(doc, "x"); t.Start(); ... t.Commit();`).
- **Use `-Rollback` when testing code that edits the model**, unless the user wants the change
  kept. It wraps the run in a TransactionGroup and rolls it back; transactions inside still
  commit normally from the code's point of view. Return what you need to see, because created
  elements are gone afterwards. Without `-Rollback`, edits are real and land in the user's open
  model - ask before making them.
- **Don't show a modal dialog from a snippet** (`TaskDialog.Show`, `MessageBox`, a WPF
  `ShowDialog`) unless auto-answer is on for it. It blocks Revit and the run times out.
- **`IExternalCommand.Execute` cannot be called directly**, because `ExternalCommandData` cannot
  be constructed. Test the logic the command calls instead; suggest moving it into a method that
  takes `UIApplication` or `Document` if it is all inline.
- A timeout that says Revit did not become idle means a popup is open or the user is in the
  middle of a command. Run `windows`. If there is no popup, the user is working: ask them.
- If no Revit is found, run `start`. Startup problems are logged to
  `%LOCALAPPDATA%\RevitBridge\bridge.log`.
- If the user has their own work open in Revit, don't stop or restart it without asking.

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

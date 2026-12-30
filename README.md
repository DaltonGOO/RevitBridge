# RevitBridge

Run and test C# code inside a live Revit session, from the command line.

RevitBridge is for building Revit add-ins with an AI coding agent such as Claude Code. The agent
writes code, and instead of guessing whether it works, it runs it in your open Revit model and
reads back the result, the console output, or the exception. No Revit restart between builds.

```
agent / terminal ──rb.ps1──► http://127.0.0.1 ──► RevitBridge add-in ──► Revit API (main thread)
```

## What it does

- **Run a snippet.** Write a few lines of C#, get the return value back as JSON.
- **Call into your add-in.** Point at a freshly built DLL and invoke a method. DLLs are read into
  memory, so the build output is never locked and every run uses the newest build.
- **Test without changing the model.** `-Rollback` undoes every edit the code made.
- **Report failures properly.** Compiler errors and exceptions come back with file and line.

## Requirements

- Revit 2025 or newer
- .NET 8 SDK
- Windows PowerShell 5.1 (ships with Windows)

## Install

Close Revit, then:

```powershell
git clone https://github.com/DaltonGOO/RevitBridge.git
cd RevitBridge
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This builds the add-in, installs it for every Revit 2025+ on the machine, and copies a
[Claude Code skill](skill/revit-bridge/SKILL.md) to `~\.claude\skills\revit-bridge` so Claude
knows the bridge exists and how to use it. Pass `-NoSkill` to skip that part.

Start Revit and choose **Always Load** when it asks about the unsigned RevitBridge add-in.

## Use

The client is `skill\revit-bridge\rb.ps1`.

```powershell
rb.ps1 status                          # Revit version, active document and view
rb.ps1 run examples\model_summary.cs   # compile and run a snippet
rb.ps1 run examples\rollback_demo.cs -Rollback
rb.ps1 run check.cs -Reference "C:\dev\MyAddin\bin\Debug\net8.0-windows\MyAddin.dll"
rb.ps1 invoke "C:\dev\MyAddin\bin\Debug\net8.0-windows\MyAddin.dll" -Type MyAddin.Checks -Method CountDucts
```

A snippet is a method body. `uiapp`, `uidoc`, `doc` and `args` are defined, and the usual Revit
and LINQ namespaces are imported:

```csharp
var walls = new FilteredElementCollector(doc).OfClass(typeof(Wall)).Cast<Wall>().ToList();
Console.WriteLine($"{walls.Count} walls");
return walls.GroupBy(w => w.WallType.Name).ToDictionary(g => g.Key, g => g.Count());
```

```
--- output ---
42 walls
--- result (118 ms) ---
{
    "Generic - 8\"":  30,
    "Exterior - Brick on CMU":  12
}
```

The client also drives Revit itself, so nobody has to sit and click:

```powershell
rb.ps1 start -RevitVersion 2026        # start Revit and wait until it is ready
rb.ps1 windows                         # list open popups, with their text and buttons
rb.ps1 click -Button "Always Load"     # press a button on a popup
rb.ps1 dialogs -Auto -Rules "Saved=Ok" # answer Revit's dialogs automatically for a while
rb.ps1 dialogs                         # log of the dialogs Revit raised
rb.ps1 restart                         # close Revit and start it again
```

`stop` and `restart` refuse to close Revit while a document has unsaved changes, unless you pass
`-DiscardChanges`. Auto-answer always switches itself off after a set time.

`invoke` calls a static method, or an instance method on a class with a parameterless
constructor. Parameters are filled by type: `UIApplication`, `UIDocument`, `Document`,
`Application`, and `string` (receives `-ArgsJson`).

See the [skill file](skill/revit-bridge/SKILL.md) for every option and the rules for writing
code that runs well through the bridge.

## Limits

- `IExternalCommand.Execute` cannot be called directly, because Revit does not let add-ins
  construct `ExternalCommandData`. Put the command's logic in a method that takes
  `UIApplication` or `Document` and test that.
- Code runs when Revit is idle. If a popup is open or a command is in progress, the request
  times out. `windows` shows what is in the way.
- Auto-answer covers dialogs Revit raises through its API. Windows an add-in opens itself are
  handled with `windows` and `click`.
- Async methods are not awaited.

## Security

The bridge runs arbitrary code inside Revit, so access is restricted:

- It listens on `127.0.0.1` only, on a random port.
- Every request must carry a random token that is generated at each Revit start and stored in
  `%LOCALAPPDATA%\RevitBridge\instances\`, which only your Windows account can read.

Anything running as your Windows user can use the bridge, the same as it could run any other
program as you. Do not install it on a shared account.

## Uninstall

Delete `RevitBridge.addin` and the `RevitBridge` folder from
`%APPDATA%\Autodesk\Revit\Addins\<version>\`, and delete `~\.claude\skills\revit-bridge`.

## License

MIT

<#
.SYNOPSIS
    Client for RevitBridge: run and test code inside a live Revit session.

.EXAMPLE
    rb.ps1 status
    rb.ps1 run snippet.cs
    rb.ps1 run snippet.cs -Rollback
    rb.ps1 run snippet.cs -Reference "C:\dev\MyAddin\bin\Debug\MyAddin.dll"
    rb.ps1 invoke "C:\dev\MyAddin\bin\Debug\MyAddin.dll" -Type MyAddin.Checks -Method CountDucts
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('status', 'ping', 'instances', 'run', 'invoke', 'windows', 'click', 'dialogs', 'start', 'stop', 'restart', 'wait')]
    [string]$Command = 'status',

    # run: path of a .cs snippet. invoke: path of the DLL.
    [Parameter(Position = 1)]
    [string]$Path,

    # run: snippet text, instead of a file.
    [string]$Code,

    # run: DLLs the snippet uses (your add-in). Separate several with ';'.
    [string]$Reference,

    # invoke: full type name, including namespace.
    [string]$Type,

    # invoke: method name.
    [string]$Method = 'Run',

    # Passed to the code as a string (the 'args' variable in a snippet).
    [string]$ArgsJson,

    # Roll back every model change the code makes.
    [switch]$Rollback,

    # Pick a Revit when several are running, e.g. 2026.
    [string]$RevitVersion,

    # Seconds to wait for Revit to run the code.
    [int]$Timeout = 60,

    # Print the raw JSON response.
    [switch]$Raw,

    # click: text in the popup's title or body, to pick one popup when several are open.
    [string]$Window,

    # click: text of the button to press, e.g. "Always Load" or "OK".
    [string]$Button,

    # dialogs: answer Revit's dialogs automatically for -Seconds, instead of showing them.
    [switch]$Auto,

    # dialogs: stop answering automatically.
    [switch]$Off,

    # dialogs: empty the log of dialogs seen.
    [switch]$Clear,

    # dialogs -Auto: answer for dialogs no rule matches (Ok, Cancel, Yes, No, Close, CommandLink1..4). Empty leaves them on screen.
    [string]$Default,

    # dialogs -Auto: "text in the dialog=Answer; other text=Answer".
    [string]$Rules,

    # dialogs -Auto: how long auto-answering stays on.
    [int]$Seconds = 300,

    # start, restart: a model to open.
    [string]$Open,

    # stop, restart: close Revit even though documents have unsaved changes. Those changes are lost.
    [switch]$DiscardChanges,

    # stop, restart: end the Revit process if it will not close normally.
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$bridgeHome = Join-Path $env:LOCALAPPDATA 'RevitBridge'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Stop-WithMessage([string]$message) {
    [Console]::Error.WriteLine($message)
    exit 1
}

function Get-BridgeInstances {
    $dir = Join-Path $bridgeHome 'instances'
    $live = @()
    if (Test-Path $dir) {
        foreach ($file in Get-ChildItem $dir -Filter *.json) {
            try { $info = Get-Content $file.FullName -Raw | ConvertFrom-Json } catch { continue }
            $process = Get-Process -Id $info.pid -ErrorAction SilentlyContinue
            if ($process -and $process.ProcessName -like 'Revit*') {
                $live += $info
            }
            else {
                # Left behind by a Revit that crashed or was killed.
                Remove-Item $file.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }
    return $live
}

function Select-BridgeInstance {
    $all = @(Get-BridgeInstances)
    if ($RevitVersion) { $all = @($all | Where-Object { $_.revitVersion -eq $RevitVersion }) }
    if ($all.Count -eq 0) {
        $which = 'Revit'
        if ($RevitVersion) { $which = "Revit $RevitVersion" }
        Stop-WithMessage "No running $which with RevitBridge loaded. Start Revit; on the first start, choose 'Always Load' when asked about the RevitBridge add-in. If Revit is already open, check $bridgeHome\bridge.log."
    }
    return ($all | Sort-Object started -Descending | Select-Object -First 1)
}

function Invoke-Bridge($instance, [string]$httpMethod, [string]$route, $body) {
    $request = @{
        Uri             = "http://127.0.0.1:$($instance.port)$route"
        Method          = $httpMethod
        Headers         = @{ 'X-RevitBridge-Token' = $instance.token }
        TimeoutSec      = $Timeout + 20
        UseBasicParsing = $true
    }
    if ($body) {
        $request.Body = $utf8.GetBytes(($body | ConvertTo-Json -Depth 5 -Compress))
        $request.ContentType = 'application/json; charset=utf-8'
    }
    return (Invoke-WebRequest @request).Content
}

function Write-BridgeResponse([string]$content) {
    if ($Raw) {
        Write-Output $content
        $parsed = $content | ConvertFrom-Json
        if (-not $parsed.ok) { exit 1 }
        return
    }

    $response = $content | ConvertFrom-Json
    if ($response.output) {
        Write-Output '--- output ---'
        Write-Output $response.output.TrimEnd()
    }

    if ($response.ok) {
        Write-Output "--- result ($($response.elapsedMs) ms) ---"
        if ($null -eq $response.result) { Write-Output '(null)' }
        elseif ($response.result -is [string]) { Write-Output $response.result }
        else { Write-Output (ConvertTo-Json -InputObject $response.result -Depth 20) }
    }
    else {
        Write-Output "--- ERROR: $($response.error.type) ---"
        Write-Output $response.error.message
        if ($response.error.stackTrace) { Write-Output $response.error.stackTrace }
        exit 1
    }
}

function Get-RevitProcesses {
    $all = @(Get-Process -Name Revit -ErrorAction SilentlyContinue)
    if ($RevitVersion) { $all = @($all | Where-Object { $_.Path -like "*\Revit $RevitVersion\*" }) }
    return $all
}

function Initialize-Automation {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    if (-not ('RevitBridgeNative' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class RevitBridgeNative
{
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr w, IntPtr l);
}
'@
    }
}

# The named parts of a popup, split into things to press and things to read.
# Revit's own dialogs draw their buttons as panes of class CCPushButton, so the control type alone is not enough.
function Get-PopupParts($popup) {
    $type = [System.Windows.Automation.ControlType]
    $buttons = @(); $texts = @()
    foreach ($e in $popup.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
        try {
            $c = $e.Current
            if (-not $c.Name) { continue }
            if ($c.ControlType -eq $type::Button -or $c.ClassName -eq 'CCPushButton' -or $c.ClassName -eq 'Button' -or $c.AutomationId -like 'CommandButton_*') { $buttons += $e }
            elseif ($c.ControlType -eq $type::Text -or $c.ControlType -eq $type::Edit -or $c.ControlType -eq $type::Document) { $texts += $c.Name }
        }
        catch { }
    }
    return @{ Buttons = $buttons; Texts = $texts }
}

# Popups that belong to Revit, read from outside the process with Windows UI Automation.
# This works before the bridge has loaded and while a popup is blocking Revit.
function Get-RevitPopups {
    Initialize-Automation
    $auto = [System.Windows.Automation.AutomationElement]
    $scope = [System.Windows.Automation.TreeScope]
    $type = [System.Windows.Automation.ControlType]
    $isWindow = New-Object System.Windows.Automation.PropertyCondition($auto::ControlTypeProperty, $type::Window)
    $popups = @()

    foreach ($process in Get-RevitProcesses) {
        $byProcess = New-Object System.Windows.Automation.PropertyCondition($auto::ProcessIdProperty, $process.Id)
        $candidates = @()
        foreach ($top in $auto::RootElement.FindAll($scope::Children, $byProcess)) {
            $name = ''; $class = ''
            try { $name = $top.Current.Name; $class = $top.Current.ClassName } catch { continue }
            if ($name -match '^Autodesk Revit \d{4}' -or $class -eq 'Window') {
                # The main window: far too big to walk. Only its own popups matter.
                $candidates += @($top.FindAll($scope::Children, $isWindow))
            }
            else { $candidates += $top }
        }

        foreach ($candidate in $candidates) {
            try {
                $parts = Get-PopupParts $candidate
                $buttons = @($parts.Buttons)
                if ($buttons.Count -eq 0) { continue }   # splash screens and tool windows
                $body = (@($parts.Texts) -join ' | ')
                if ($body.Length -gt 700) { $body = $body.Substring(0, 700) + '...' }
                $popups += [pscustomobject]@{
                    ProcessId = $process.Id
                    Title     = $candidate.Current.Name
                    Text      = $body
                    Buttons   = $buttons
                    Element   = $candidate
                }
            }
            catch { }
        }
    }
    return $popups
}

function Get-ButtonLabel($button) {
    return (($button.Current.Name -replace '&', '') -split "`r?`n")[0].Trim()
}

function Write-Popups($popups) {
    foreach ($p in $popups) {
        Write-Output "POPUP  `"$($p.Title)`"  (Revit pid $($p.ProcessId))"
        if ($p.Text) { Write-Output "  $($p.Text)" }
        Write-Output ('  buttons: ' + (($p.Buttons | ForEach-Object { '[' + (Get-ButtonLabel $_) + ']' }) -join ' '))
    }
}

function Find-BridgeInstance {
    $all = @(Get-BridgeInstances)
    if ($RevitVersion) { $all = @($all | Where-Object { $_.revitVersion -eq $RevitVersion }) }
    if ($all.Count -eq 0) { return $null }
    return ($all | Sort-Object started -Descending | Select-Object -First 1)
}

# Waits until Revit has the bridge loaded and is idle. Stops early when a popup is in the way.
function Wait-RevitReady([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    $seen = ''
    while ((Get-Date) -lt $deadline) {
        $instance = Find-BridgeInstance
        if ($instance) {
            try {
                $reply = (Invoke-WebRequest -Uri "http://127.0.0.1:$($instance.port)/status" -Headers @{ 'X-RevitBridge-Token' = $instance.token } -TimeoutSec 25 -UseBasicParsing).Content | ConvertFrom-Json
                if ($reply.ok) {
                    Write-Output "Revit $($instance.revitVersion) is ready (pid $($instance.pid), bridge $($instance.bridgeVersion))."
                    return
                }
            }
            catch { }
        }
        elseif (@(Get-RevitProcesses).Count -eq 0) {
            Stop-WithMessage 'Revit is not running.'
        }

        # A popup that is still there on the second look is waiting for an answer.
        $popups = @(Get-RevitPopups)
        $now = ($popups | ForEach-Object { $_.Title + $_.Text }) -join '~'
        if ($popups.Count -gt 0 -and $now -eq $seen) {
            Write-Output 'Revit is waiting on a popup. Answer it with: rb.ps1 click -Button "<button>", then rb.ps1 wait.'
            Write-Popups $popups
            exit 2
        }
        $seen = $now
        Start-Sleep -Seconds 3
    }
    Stop-WithMessage "Revit was not ready after $seconds seconds. Check rb.ps1 windows and $bridgeHome\bridge.log."
}

function Start-Revit {
    $version = $RevitVersion
    if (-not $version) {
        $version = Get-ChildItem 'C:\Program Files\Autodesk' -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^Revit (\d{4})$' -and (Test-Path (Join-Path $_.FullName 'Revit.exe')) } |
            ForEach-Object { $_.Name -replace '^Revit ', '' } | Sort-Object | Select-Object -Last 1
    }
    $exe = "C:\Program Files\Autodesk\Revit $version\Revit.exe"
    if (-not (Test-Path $exe)) { Stop-WithMessage "Revit $version is not installed." }
    $script:RevitVersion = $version

    if (@(Get-RevitProcesses).Count -gt 0) {
        Write-Output "Revit $version is already running."
    }
    elseif ($Open) {
        if (-not (Test-Path $Open)) { Stop-WithMessage "Model not found: $Open" }
        Start-Process $exe -ArgumentList ('"' + (Resolve-Path $Open).Path + '"')
    }
    else { Start-Process $exe }

    Wait-RevitReady ([Math]::Max($Timeout, 300))
}

function Stop-Revit {
    $processes = @(Get-RevitProcesses)
    if ($processes.Count -eq 0) { Write-Output 'Revit is not running.'; return }

    $instance = Find-BridgeInstance
    if ($instance) {
        $script:RevitVersion = $instance.revitVersion
        $processes = @($processes | Where-Object { $_.Id -eq $instance.pid })
        # Revit only takes the request when it is idle, so keep asking for a while if it is busy.
        $accepted = $false
        for ($try = 0; $try -lt 4 -and -not $accepted; $try++) {
            if (@($processes | Where-Object { -not $_.HasExited }).Count -eq 0) { break }
            $reply = $null
            try { $reply = (Invoke-Bridge $instance 'POST' '/shutdown' @{ discardChanges = [bool]$DiscardChanges }) | ConvertFrom-Json } catch { }
            if ($reply -and -not $reply.ok -and $reply.error.type -ne 'System.TimeoutException') {
                # Unsaved work: never go on to end the process.
                Stop-WithMessage $reply.error.message
            }
            if ($reply -and $reply.ok) { Write-Output $reply.result; $accepted = $true }
        }
    }
    elseif (-not $Force) {
        Stop-WithMessage 'Revit is running without the bridge, so unsaved work cannot be checked. Close it by hand, or use -Force to end it.'
    }

    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        if (@($processes | Where-Object { -not $_.HasExited }).Count -eq 0) { Write-Output 'Revit closed.'; return }
        Start-Sleep -Seconds 2
    }

    if (-not $Force) {
        Write-Output 'Revit did not close. Use -Force to end it.'
        Write-Popups @(Get-RevitPopups)
        exit 1
    }
    foreach ($p in $processes) { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force } }
    Write-Output 'Revit did not close by itself, so the process was ended.'
}

# Wraps a snippet (a method body) in a class, builds it, and returns the DLL path.
function Build-Snippet($instance, [string]$source, [string]$sourceName, [string[]]$references) {
    $scratch = Join-Path $bridgeHome "scratch\$($instance.revitVersion)"
    New-Item -ItemType Directory -Force $scratch | Out-Null

    # 'using' directives move to the top of the file. Their lines are left blank in the body
    # so compiler errors and stack traces keep the snippet's own line numbers.
    $usings = New-Object System.Collections.Generic.List[string]
    $body = foreach ($line in ($source -split "`r?`n")) {
        if ($line -match '^\s*using\s+(static\s+)?[A-Za-z_][\w.]*(\s*=\s*[\w.<>, ]+)?\s*;\s*$') {
            $usings.Add($line.Trim())
            ''
        }
        else { $line }
    }

    $template = @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using Autodesk.Revit.DB;
using Autodesk.Revit.UI;
__USINGS__

public static class Snippet
{
    public static object Run(UIApplication uiapp, string args)
    {
        UIDocument uidoc = uiapp.ActiveUIDocument;
        Document doc = uidoc == null ? null : uidoc.Document;
#line 1 "__NAME__"
__BODY__
#line default
        return null;
    }
}
'@
    $wrapped = $template.Replace('__USINGS__', ($usings -join "`r`n")).Replace('__NAME__', $sourceName).Replace('__BODY__', ($body -join "`r`n"))

    $referenceItems = foreach ($reference in $references) {
        $full = (Resolve-Path $reference).Path
        $name = [IO.Path]::GetFileNameWithoutExtension($full)
        "    <Reference Include=`"$name`"><HintPath>$full</HintPath><Private>true</Private></Reference>"
    }

    $project = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>$(if ([int]$instance.revitVersion -ge 2027) { 'net10.0-windows' } else { 'net8.0-windows' })</TargetFramework>
    <AssemblyName>Snippet</AssemblyName>
    <UseWPF>true</UseWPF>
    <LangVersion>latest</LangVersion>
    <Nullable>disable</Nullable>
    <ImplicitUsings>disable</ImplicitUsings>
    <PlatformTarget>x64</PlatformTarget>
    <DebugType>portable</DebugType>
    <OutputPath>out\</OutputPath>
    <AppendTargetFrameworkToOutputPath>false</AppendTargetFrameworkToOutputPath>
    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
    <GenerateAssemblyInfo>false</GenerateAssemblyInfo>
    <GenerateDependencyFile>false</GenerateDependencyFile>
    <SatelliteResourceLanguages>en</SatelliteResourceLanguages>
    <NoWarn>CS0162;CS0168;CS0219</NoWarn>
    <MSBuildWarningsAsMessages>MSB3277;MSB3270</MSBuildWarningsAsMessages>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Snippet.g.cs" />
    <Reference Include="RevitAPI"><HintPath>$($instance.revitDir)\RevitAPI.dll</HintPath><Private>false</Private></Reference>
    <Reference Include="RevitAPIUI"><HintPath>$($instance.revitDir)\RevitAPIUI.dll</HintPath><Private>false</Private></Reference>
$($referenceItems -join "`r`n")
  </ItemGroup>
</Project>
"@

    $projectPath = Join-Path $scratch 'Snippet.csproj'
    $existing = ''
    if (Test-Path $projectPath) { $existing = [IO.File]::ReadAllText($projectPath) }
    if ($existing -ne $project) {
        # References changed: start clean so no stale DLL is picked up from the output folder.
        foreach ($folder in 'out', 'obj') {
            $target = Join-Path $scratch $folder
            if (Test-Path $target) { Remove-Item $target -Recurse -Force }
        }
        [IO.File]::WriteAllText($projectPath, $project, $utf8)
    }
    [IO.File]::WriteAllText((Join-Path $scratch 'Snippet.g.cs'), $wrapped, $utf8)

    $buildOutput = & dotnet build $projectPath -nologo -v q -clp:NoSummary
    if ($LASTEXITCODE -ne 0) {
        # Written straight to the console: this function's output stream is its return value.
        [Console]::Out.WriteLine('--- BUILD FAILED ---')
        $buildOutput | Where-Object { $_ -match '\S' } | Select-Object -Unique | ForEach-Object { [Console]::Out.WriteLine($_) }
        exit 1
    }

    return (Join-Path $scratch 'out\Snippet.dll')
}

switch ($Command) {
    'instances' {
        $all = @(Get-BridgeInstances)
        if ($all.Count -eq 0) { Write-Output 'No running Revit with RevitBridge loaded.' }
        else { $all | Select-Object pid, revitVersion, port, bridgeVersion, started | Format-Table -AutoSize }
    }

    'windows' {
        if (@(Get-RevitProcesses).Count -eq 0) { Stop-WithMessage 'Revit is not running.' }
        $popups = @(Get-RevitPopups)
        if ($popups.Count -eq 0) { Write-Output 'No popups are open in Revit.' }
        else { Write-Popups $popups }
    }

    'click' {
        if (-not $Button) { Stop-WithMessage 'click needs -Button "<text on the button>".' }
        $popups = @(Get-RevitPopups)
        if ($Window) { $popups = @($popups | Where-Object { $_.Title -like "*$Window*" -or $_.Text -like "*$Window*" }) }
        if ($popups.Count -eq 0) { Stop-WithMessage 'No matching popup is open in Revit.' }
        if ($popups.Count -gt 1) {
            Write-Popups $popups
            Stop-WithMessage 'More than one popup is open. Pick one with -Window "<text in it>".'
        }

        $popup = $popups[0]
        $exact = @($popup.Buttons | Where-Object { (Get-ButtonLabel $_) -eq $Button })
        $hits = $exact
        if ($hits.Count -eq 0) { $hits = @($popup.Buttons | Where-Object { (Get-ButtonLabel $_) -like "*$Button*" }) }
        if ($hits.Count -ne 1) {
            Write-Popups $popups
            Stop-WithMessage "Expected one button matching `"$Button`", found $($hits.Count)."
        }

        $target = $hits[0]
        $label = Get-ButtonLabel $target
        $pattern = $null
        $handle = $target.Current.NativeWindowHandle
        if ($target.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
        elseif ($handle -ne 0) { [RevitBridgeNative]::PostMessage([IntPtr]$handle, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null }   # BM_CLICK
        else { Stop-WithMessage "The [$label] button cannot be pressed from outside Revit." }
        Write-Output "Clicked [$label] on `"$($popup.Title)`"."
    }

    'dialogs' {
        $instance = Select-BridgeInstance
        if ($Auto -or $Off -or $Clear) {
            $body = @{ clear = [bool]$Clear; seconds = $Seconds }
            if ($Auto) {
                $body.mode = 'auto'
                if ($Default) { $body.default = $Default }
                $map = @{}
                foreach ($rule in ($Rules -split ';' | Where-Object { $_ -match '=' })) {
                    $at = $rule.LastIndexOf('=')
                    $map[$rule.Substring(0, $at).Trim()] = $rule.Substring($at + 1).Trim()
                }
                if ($map.Count -gt 0) { $body.rules = $map }
            }
            elseif ($Off) { $body.mode = 'off' }
            $content = Invoke-Bridge $instance 'POST' '/dialogs' $body
        }
        else { $content = Invoke-Bridge $instance 'GET' '/dialogs' $null }

        if ($Raw) { Write-Output $content }
        else {
            $state = ($content | ConvertFrom-Json)
            if (-not $state.ok) { Write-BridgeResponse $content }
            $state = $state.result
            if ($state.mode -eq 'auto') { Write-Output "Auto-answering dialogs for another $($state.secondsLeft) s." }
            else { Write-Output 'Dialogs are shown to the user (auto-answer is off).' }
            if (@($state.log).Count -eq 0) { Write-Output 'No dialogs seen.' }
            foreach ($entry in $state.log) {
                $text = ($entry.message -replace '\s+', ' ')
                Write-Output "$($entry.time)  $($entry.kind)  id=`"$($entry.id)`"  -> $($entry.outcome)"
                if ($text) { Write-Output "    $text" }
            }
        }
    }

    'start' { Start-Revit }

    'wait' { Wait-RevitReady ([Math]::Max($Timeout, 300)) }

    'stop' { Stop-Revit }

    'restart' {
        Stop-Revit
        Start-Sleep -Seconds 3
        Start-Revit
    }

    'ping' {
        Write-BridgeResponse (Invoke-Bridge (Select-BridgeInstance) 'GET' '/ping' $null)
    }

    'status' {
        Write-BridgeResponse (Invoke-Bridge (Select-BridgeInstance) 'GET' '/status' $null)
    }

    'run' {
        if ($Path) {
            if (-not (Test-Path $Path)) { Stop-WithMessage "Snippet not found: $Path" }
            $source = [IO.File]::ReadAllText((Resolve-Path $Path).Path)
            $sourceName = [IO.Path]::GetFileName($Path)
        }
        elseif ($Code) {
            $source = $Code
            $sourceName = 'snippet.cs'
        }
        else { Stop-WithMessage 'run needs a snippet file, or -Code "...".' }

        $references = @()
        if ($Reference) { $references = @($Reference -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

        $instance = Select-BridgeInstance
        $dll = Build-Snippet $instance $source $sourceName $references
        Write-BridgeResponse (Invoke-Bridge $instance 'POST' '/invoke' @{
                assemblyPath   = $dll
                typeName       = 'Snippet'
                methodName     = 'Run'
                args           = $ArgsJson
                rollback       = [bool]$Rollback
                timeoutSeconds = $Timeout
            })
    }

    'invoke' {
        if (-not $Path -or -not $Type) { Stop-WithMessage 'invoke needs a DLL path and -Type Namespace.ClassName.' }
        if (-not (Test-Path $Path)) { Stop-WithMessage "Assembly not found: $Path" }

        Write-BridgeResponse (Invoke-Bridge (Select-BridgeInstance) 'POST' '/invoke' @{
                assemblyPath   = (Resolve-Path $Path).Path
                typeName       = $Type
                methodName     = $Method
                args           = $ArgsJson
                rollback       = [bool]$Rollback
                timeoutSeconds = $Timeout
            })
    }
}

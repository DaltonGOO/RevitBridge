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
    [ValidateSet('status', 'ping', 'instances', 'run', 'invoke')]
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
    [switch]$Raw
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
    <TargetFramework>net8.0-windows</TargetFramework>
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

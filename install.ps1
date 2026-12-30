<#
.SYNOPSIS
    Builds RevitBridge and installs it for every Revit 2025+ on this machine, plus the
    Claude Code skill that teaches Claude how to use it.

.EXAMPLE
    .\install.ps1
    .\install.ps1 -RevitVersion 2026
    .\install.ps1 -NoSkill
#>
[CmdletBinding()]
param(
    # Revit versions to install for. Default: every installed version from 2025 up.
    [string[]]$RevitVersion,

    # Skip installing the Claude Code skill.
    [switch]$NoSkill
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$installed = @(Get-ChildItem 'C:\Program Files\Autodesk' -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^Revit (\d{4})$' -and [int]$Matches[1] -ge 2025 -and (Test-Path (Join-Path $_.FullName 'RevitAPI.dll')) } |
    ForEach-Object { $_.Name -replace '^Revit ', '' } | Sort-Object)

if ($installed.Count -eq 0) { throw 'No Revit 2025 or newer found in C:\Program Files\Autodesk.' }

$targets = $installed
if ($RevitVersion) {
    $missing = @($RevitVersion | Where-Object { $installed -notcontains $_ })
    if ($missing.Count -gt 0) { throw "Not installed (or older than 2025): $($missing -join ', ')" }
    $targets = $RevitVersion
}

# One build against the oldest installed Revit loads in the newer ones too.
$buildVersion = $installed[0]
Write-Host "Building against Revit $buildVersion..."
$project = Join-Path $root 'src\RevitBridge\RevitBridge.csproj'
& dotnet build $project -c Release -nologo -v q "-p:RevitVersion=$buildVersion"
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }
$built = Join-Path $root 'src\RevitBridge\bin\Release'

foreach ($version in $targets) {
    $addins = Join-Path $env:APPDATA "Autodesk\Revit\Addins\$version"
    $folder = Join-Path $addins 'RevitBridge'
    New-Item -ItemType Directory -Force $folder | Out-Null
    try {
        Copy-Item (Join-Path $built 'RevitBridge.dll') $folder -Force
        Copy-Item (Join-Path $built 'RevitBridge.pdb') $folder -Force
    }
    catch {
        throw "Could not update RevitBridge for Revit $version. Close Revit $version and run this again. ($($_.Exception.Message))"
    }
    Copy-Item (Join-Path $root 'src\RevitBridge\RevitBridge.addin') $addins -Force
    Write-Host "Installed for Revit $version -> $folder"
}

if (-not $NoSkill) {
    $skill = Join-Path $env:USERPROFILE '.claude\skills\revit-bridge'
    New-Item -ItemType Directory -Force $skill | Out-Null
    Copy-Item (Join-Path $root 'skill\revit-bridge\*') $skill -Force
    Write-Host "Installed Claude Code skill -> $skill"
}

Write-Host ''
Write-Host "Done. Start Revit and choose 'Always Load' when asked about RevitBridge."

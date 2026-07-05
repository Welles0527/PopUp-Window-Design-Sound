[CmdletBinding()]
param(
    [string]$CodexHome = "",
    [switch]$ForceSoundSettings
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($CodexHome)) {
    $CodexHome = if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
        $env:CODEX_HOME
    } else {
        Join-Path $HOME ".codex"
    }
}

$CodexHome = [IO.Path]::GetFullPath($CodexHome)
$sourceScript = Join-Path $PSScriptRoot "src\codex-alert.ps1"
$sourceSounds = Join-Path $PSScriptRoot "assets\sounds\aosp"
$instructionTemplate = Join-Path $PSScriptRoot "config\AGENTS.popup.md"
$targetScripts = Join-Path $CodexHome "scripts"
$targetScript = Join-Path $targetScripts "codex-alert.ps1"
$targetSettings = Join-Path $targetScripts "codex-alert-settings.json"
$targetSounds = Join-Path $targetScripts "sounds\aosp"
$targetAgents = Join-Path $CodexHome "AGENTS.md"
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"

foreach ($requiredFile in @($sourceScript, $instructionTemplate)) {
    if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
        throw "Required package file not found: $requiredFile"
    }
}

if (-not (Test-Path -LiteralPath $sourceSounds -PathType Container)) {
    throw "Bundled sound directory not found: $sourceSounds"
}

function Backup-File {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Copy-Item -LiteralPath $Path -Destination "$Path.bak-$timestamp" -Force
    }
}

New-Item -ItemType Directory -Path $targetScripts -Force | Out-Null
New-Item -ItemType Directory -Path $targetSounds -Force | Out-Null

Backup-File -Path $targetScript
Copy-Item -LiteralPath $sourceScript -Destination $targetScript -Force

Get-ChildItem -LiteralPath $sourceSounds -File | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $targetSounds -Force
}

if ($ForceSoundSettings -or (-not (Test-Path -LiteralPath $targetSettings -PathType Leaf))) {
    Backup-File -Path $targetSettings

    $completionSoundCandidates = @(
        (Join-Path $env:WINDIR "Media\Windows Proximity Notification.wav"),
        (Join-Path $env:WINDIR "Media\Windows Notify Messaging.wav"),
        (Join-Path $env:WINDIR "Media\notify.wav")
    )
    $completionSound = $completionSoundCandidates |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1

    $completeSettings = if ($null -ne $completionSound) {
        [ordered]@{
            id = "windows-completion"
            label = "Windows completion notification"
            kind = "file"
            path = $completionSound
            source = "Windows"
        }
    } else {
        [ordered]@{
            id = "fallback-completion-tone"
            label = "Fallback completion tone"
            kind = "tone"
            frequency = 880
            durationMs = 180
            volume = 0.18
        }
    }

    $settings = [ordered]@{
        version = 2
        attention = [ordered]@{
            id = "aosp-cricket"
            label = "Cricket"
            kind = "file"
            path = (Join-Path $targetSounds "Cricket.wav")
            source = "Android Open Source Project"
        }
        complete = $completeSettings
    }

    $settings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $targetSettings -Encoding UTF8
}

$instructionBlock = (Get-Content -Raw -LiteralPath $instructionTemplate).Replace("{{CODEX_ALERT_PATH}}", $targetScript)
$existingInstructions = if (Test-Path -LiteralPath $targetAgents -PathType Leaf) {
    Get-Content -Raw -LiteralPath $targetAgents
} else {
    ""
}

$startMarker = "<!-- CODEX_POPUP_DESIGN_START -->"
$endMarker = "<!-- CODEX_POPUP_DESIGN_END -->"
$markerPattern = "(?s)" + [regex]::Escape($startMarker) + ".*?" + [regex]::Escape($endMarker)
$updatedInstructions = if ($existingInstructions -match $markerPattern) {
    [regex]::Replace($existingInstructions, $markerPattern, $instructionBlock)
} elseif ([string]::IsNullOrWhiteSpace($existingInstructions)) {
    $instructionBlock + [Environment]::NewLine
} else {
    $existingInstructions.TrimEnd() + [Environment]::NewLine + [Environment]::NewLine + $instructionBlock + [Environment]::NewLine
}

if ($updatedInstructions -ne $existingInstructions) {
    Backup-File -Path $targetAgents
    $updatedInstructions | Set-Content -LiteralPath $targetAgents -Encoding UTF8
}

$parseErrors = $null
[Management.Automation.Language.Parser]::ParseFile($targetScript, [ref]$null, [ref]$parseErrors) | Out-Null
if ($parseErrors.Count -gt 0) {
    throw "Installed popup script failed PowerShell syntax validation."
}

Write-Host "Installed Codex popup design to: $targetScript"
Write-Host "Installed global popup rules to: $targetAgents"
Write-Host "Existing sound settings were preserved unless -ForceSoundSettings was supplied."
Write-Host "Run '.\src\codex-alert.ps1 -Mode SoundPicker' to preview and select a popup sound."

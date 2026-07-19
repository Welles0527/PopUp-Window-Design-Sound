[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Attention", "Prompt", "Checklist", "Complete", "SoundPicker")]
    [string]$Mode,

    [string]$Title = "Codex needs your input",
    [string]$Message = "Please provide the information Codex needs to continue.",
    [string[]]$Options = @(),
    [string]$OptionsText = "",
    [string]$OptionsJson = "",
    [switch]$AllowText,
    [string]$DefaultText = "",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArguments = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$script:SoundSettingsPath = Join-Path $PSScriptRoot "codex-alert-settings.json"
$script:PreviewSoundPlayer = $null
$script:CodexPopupHostHandle = [IntPtr]::Zero

function Get-CodexClampedVolume {
    param(
        [double]$Volume = 1.0
    )

    if ([double]::IsNaN($Volume) -or [double]::IsInfinity($Volume)) {
        return 1.0
    }

    return [Math]::Min(1.0, [Math]::Max(0.01, $Volume))
}

function Get-CodexSoundSettings {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("Attention", "Complete")]
        [string]$Kind
    )

    if (-not (Test-Path -LiteralPath $script:SoundSettingsPath -PathType Leaf)) {
        return $null
    }

    try {
        $settingsDocument = Get-Content -Raw -LiteralPath $script:SoundSettingsPath | ConvertFrom-Json
        $documentNames = @($settingsDocument.PSObject.Properties.Name)
        $settings = $settingsDocument

        if (($documentNames -contains "attention") -or ($documentNames -contains "complete")) {
            $propertyName = $Kind.ToLowerInvariant()
            if ($documentNames -notcontains $propertyName) {
                return $null
            }

            $settings = $settingsDocument.PSObject.Properties[$propertyName].Value
            if ($null -eq $settings) {
                return $null
            }
        }

        $settingNames = @($settings.PSObject.Properties.Name)
        $settingKind = if ($settingNames -contains "kind") {
            [string]$settings.kind
        } else {
            "tone"
        }

        if ($settingKind -eq "file") {
            if (
                ($settingNames -notcontains "path") -or
                (-not (Test-Path -LiteralPath ([string]$settings.path) -PathType Leaf))
            ) {
                return $null
            }

            if ($settingNames -contains "volume") {
                $volume = [double]$settings.volume
                if (($volume -lt 0.01) -or ($volume -gt 1)) {
                    return $null
                }
            }

            return $settings
        }

        if ($settingKind -ne "tone") {
            return $null
        }

        if (
            ($settingNames -notcontains "frequency") -or
            ($settingNames -notcontains "durationMs") -or
            ($settingNames -notcontains "volume") -or
            ($settings.frequency -lt 200) -or
            ($settings.frequency -gt 3000) -or
            ($settings.durationMs -lt 40) -or
            ($settings.durationMs -gt 1000) -or
            ($settings.volume -lt 0.01) -or
            ($settings.volume -gt 1)
        ) {
            return $null
        }

        return $settings
    } catch {
        return $null
    }
}

function Get-VolumeAdjustedWavPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [double]$Volume = 1.0
    )

    $effectiveVolume = Get-CodexClampedVolume -Volume $Volume
    if ($effectiveVolume -ge 0.999) {
        return $Path
    }

    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        if (
            ($bytes.Length -lt 44) -or
            ([Text.Encoding]::ASCII.GetString($bytes, 0, 4) -ne "RIFF") -or
            ([Text.Encoding]::ASCII.GetString($bytes, 8, 4) -ne "WAVE")
        ) {
            return $Path
        }

        $fmtOffset = -1
        $fmtSize = 0
        $dataOffset = -1
        $dataSize = 0
        $offset = 12

        while (($offset + 8) -le $bytes.Length) {
            $chunkId = [Text.Encoding]::ASCII.GetString($bytes, $offset, 4)
            $chunkSize = [BitConverter]::ToInt32($bytes, $offset + 4)
            $chunkDataOffset = $offset + 8
            if (($chunkSize -lt 0) -or (($chunkDataOffset + $chunkSize) -gt $bytes.Length)) {
                return $Path
            }

            if ($chunkId -eq "fmt ") {
                $fmtOffset = $chunkDataOffset
                $fmtSize = $chunkSize
            } elseif ($chunkId -eq "data") {
                $dataOffset = $chunkDataOffset
                $dataSize = $chunkSize
            }

            $offset = $chunkDataOffset + $chunkSize
            if (($chunkSize % 2) -eq 1) {
                $offset++
            }
        }

        if (($fmtOffset -lt 0) -or ($fmtSize -lt 16) -or ($dataOffset -lt 0) -or ($dataSize -lt 2)) {
            return $Path
        }

        $audioFormat = [BitConverter]::ToUInt16($bytes, $fmtOffset)
        $bitsPerSample = [BitConverter]::ToUInt16($bytes, $fmtOffset + 14)
        if (($audioFormat -ne 1) -or ($bitsPerSample -ne 16)) {
            return $Path
        }

        $sourceInfo = Get-Item -LiteralPath $Path
        $volumeToken = $effectiveVolume.ToString("0.###", [Globalization.CultureInfo]::InvariantCulture)
        $hashInput = "{0}|{1}|{2}" -f $sourceInfo.FullName, $sourceInfo.LastWriteTimeUtc.Ticks, $volumeToken
        $sha256 = [Security.Cryptography.SHA256]::Create()
        try {
            $hashBytes = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($hashInput))
        } finally {
            $sha256.Dispose()
        }
        $hash = -join ($hashBytes | ForEach-Object { $_.ToString("x2") })
        $volumePath = Join-Path ([IO.Path]::GetTempPath()) "codex-alert-sound-$hash.wav"
        if (Test-Path -LiteralPath $volumePath -PathType Leaf) {
            return $volumePath
        }

        $scaledBytes = [byte[]]$bytes.Clone()
        $dataEnd = $dataOffset + $dataSize
        for ($sampleOffset = $dataOffset; ($sampleOffset + 1) -lt $dataEnd; $sampleOffset += 2) {
            $sample = [BitConverter]::ToInt16($scaledBytes, $sampleOffset)
            $scaledSample = [int][Math]::Round($sample * $effectiveVolume)
            $scaledSample = [Math]::Max([int][int16]::MinValue, [Math]::Min([int][int16]::MaxValue, $scaledSample))
            $sampleBytes = [BitConverter]::GetBytes([int16]$scaledSample)
            $scaledBytes[$sampleOffset] = $sampleBytes[0]
            $scaledBytes[$sampleOffset + 1] = $sampleBytes[1]
        }

        [IO.File]::WriteAllBytes($volumePath, $scaledBytes)
        return $volumePath
    } catch {
        return $Path
    }
}

function Play-WavFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [switch]$Asynchronous,

        [double]$Volume = 1.0
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Sound file not found: $Path"
    }

    Add-Type -AssemblyName System.Windows.Forms
    $playbackPath = Get-VolumeAdjustedWavPath -Path $Path -Volume $Volume

    if ($Asynchronous) {
        if ($null -ne $script:PreviewSoundPlayer) {
            $script:PreviewSoundPlayer.Stop()
            $script:PreviewSoundPlayer.Dispose()
        }

        $script:PreviewSoundPlayer = [System.Media.SoundPlayer]::new($playbackPath)
        $script:PreviewSoundPlayer.Load()
        $script:PreviewSoundPlayer.Play()
        return
    }

    $player = [System.Media.SoundPlayer]::new($playbackPath)
    try {
        $player.Load()
        $player.PlaySync()
    } finally {
        $player.Dispose()
    }
}

function Play-BeepTone {
    param(
        [Parameter(Mandatory = $true)]
        [double]$Frequency,

        [Parameter(Mandatory = $true)]
        [int]$DurationMs,

        [Parameter(Mandatory = $true)]
        [double]$Volume
    )

    Add-Type -AssemblyName System.Windows.Forms

    $sampleRate = 44100
    $sampleCount = [Math]::Max(1, [int]($sampleRate * $DurationMs / 1000))
    $fadeSamples = [Math]::Min([int]($sampleRate * 0.012), [int]($sampleCount / 2))
    $dataLength = $sampleCount * 2
    $stream = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($stream)

    try {
        $writer.Write([Text.Encoding]::ASCII.GetBytes("RIFF"))
        $writer.Write(36 + $dataLength)
        $writer.Write([Text.Encoding]::ASCII.GetBytes("WAVE"))
        $writer.Write([Text.Encoding]::ASCII.GetBytes("fmt "))
        $writer.Write(16)
        $writer.Write([int16]1)
        $writer.Write([int16]1)
        $writer.Write($sampleRate)
        $writer.Write($sampleRate * 2)
        $writer.Write([int16]2)
        $writer.Write([int16]16)
        $writer.Write([Text.Encoding]::ASCII.GetBytes("data"))
        $writer.Write($dataLength)

        for ($index = 0; $index -lt $sampleCount; $index++) {
            $envelope = 1.0
            if (($fadeSamples -gt 0) -and ($index -lt $fadeSamples)) {
                $envelope = $index / $fadeSamples
            } elseif (($fadeSamples -gt 0) -and ($index -ge ($sampleCount - $fadeSamples))) {
                $envelope = ($sampleCount - 1 - $index) / $fadeSamples
            }

            $angle = 2 * [Math]::PI * $Frequency * $index / $sampleRate
            $sample = [int16]([Math]::Sin($angle) * 32767 * $Volume * $envelope)
            $writer.Write($sample)
        }

        $writer.Flush()
        $stream.Position = 0
        $player = [System.Media.SoundPlayer]::new($stream)
        try {
            $player.Load()
            $player.PlaySync()
        } finally {
            $player.Dispose()
        }
    } finally {
        $writer.Dispose()
        $stream.Dispose()
    }
}

function Play-CodexSound {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("Attention", "Complete")]
        [string]$Kind
    )

    $settings = Get-CodexSoundSettings -Kind $Kind
    if ($null -ne $settings) {
        $settingKind = if (@($settings.PSObject.Properties.Name) -contains "kind") {
            [string]$settings.kind
        } else {
            "tone"
        }

        if ($settingKind -eq "file") {
            $volume = if (@($settings.PSObject.Properties.Name) -contains "volume") {
                [double]$settings.volume
            } else {
                1.0
            }
            Play-WavFile -Path ([string]$settings.path) -Volume $volume
            return
        }

        Play-BeepTone `
            -Frequency ([double]$settings.frequency) `
            -DurationMs ([int]$settings.durationMs) `
            -Volume ([double]$settings.volume)
        return
    }

    Add-Type -AssemblyName System.Windows.Forms
    if ($Kind -eq "Attention") {
        [System.Media.SystemSounds]::Exclamation.Play()
        return
    }

    [System.Media.SystemSounds]::Asterisk.Play()
}

function Initialize-CodexWindowApi {
    if ("CodexNativeWindow" -as [type]) {
        return
    }

    Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class CodexNativeWindow {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr hWnd);
}
"@
}

function Get-CodexMainWindowHandle {
    Add-Type -AssemblyName System.Windows.Forms
    Initialize-CodexWindowApi

    $processWindow = Get-Process -ErrorAction SilentlyContinue |
        Where-Object {
            (
                ($_.ProcessName -match '^(ChatGPT|Codex|OpenAI)$') -or
                ($_.MainWindowTitle -match '^(ChatGPT|Codex)$') -or
                ($_.MainWindowTitle -match '\bCodex\b')
            ) -and
            ($_.MainWindowHandle -ne 0) -and
            [CodexNativeWindow]::IsWindowVisible($_.MainWindowHandle)
        } |
        Sort-Object @{ Expression = { $_.MainWindowTitle -eq "ChatGPT" }; Descending = $true },
                    @{ Expression = { $_.MainWindowTitle -match '\bCodex\b' }; Descending = $true } |
        Select-Object -First 1

    if ($null -eq $processWindow) {
        return [IntPtr]::Zero
    }

    return $processWindow.MainWindowHandle
}

function Get-CodexMainWindowRect {
    $handle = Get-CodexMainWindowHandle
    if ($handle -eq [IntPtr]::Zero) {
        return $null
    }

    $rect = New-Object CodexNativeWindow+RECT
    if (-not [CodexNativeWindow]::GetWindowRect($handle, [ref]$rect)) {
        return $null
    }

    if ((($rect.Right - $rect.Left) -lt 360) -or (($rect.Bottom - $rect.Top) -lt 320)) {
        return $null
    }

    return $rect
}

function Convert-CodexWindowHandleToTargetArea {
    param(
        [Parameter(Mandatory = $true)]
        [IntPtr]$Handle,

        [Parameter(Mandatory = $true)]
        [string]$Source
    )

    $screenArea = [System.Windows.Forms.Screen]::FromHandle($Handle).WorkingArea
    if (($screenArea.Width -lt 360) -or ($screenArea.Height -lt 320)) {
        return $null
    }

    return [pscustomobject]@{
        Left = [double]$screenArea.Left
        Top = [double]$screenArea.Top
        Width = [double]$screenArea.Width
        Height = [double]$screenArea.Height
        Source = $Source
    }
}

function Get-CodexPopupTargetArea {
    Add-Type -AssemblyName System.Windows.Forms
    Initialize-CodexWindowApi

    $foregroundWindow = [CodexNativeWindow]::GetForegroundWindow()
    if ($foregroundWindow -ne [IntPtr]::Zero) {
        $foregroundProcessId = [uint32]0
        [void][CodexNativeWindow]::GetWindowThreadProcessId($foregroundWindow, [ref]$foregroundProcessId)
        $foregroundProcess = Get-Process -Id ([int]$foregroundProcessId) -ErrorAction SilentlyContinue
        if (($null -ne $foregroundProcess) -and
            (($foregroundProcess.ProcessName -match '^(ChatGPT|Codex|OpenAI)$') -or
             ($foregroundProcess.MainWindowTitle -match '\bCodex\b')) -and
            [CodexNativeWindow]::IsWindowVisible($foregroundWindow)) {
            $script:CodexPopupHostHandle = $foregroundWindow
            $foregroundArea = Convert-CodexWindowHandleToTargetArea -Handle $foregroundWindow -Source "Codex foreground window"
            if ($null -ne $foregroundArea) {
                return $foregroundArea
            }
        }
    }

    $mainWindowHandle = Get-CodexMainWindowHandle
    if ($mainWindowHandle -ne [IntPtr]::Zero) {
        $targetArea = Convert-CodexWindowHandleToTargetArea `
            -Handle $mainWindowHandle `
            -Source "Codex main window"
        if ($null -ne $targetArea) {
            return $targetArea
        }
    }

    $foregroundWindow = [CodexNativeWindow]::GetForegroundWindow()
    $candidates = [System.Collections.Generic.List[object]]::new()
    $callback = [CodexNativeWindow+EnumWindowsProc]{
        param([IntPtr]$handle, [IntPtr]$lParam)

        if (-not [CodexNativeWindow]::IsWindowVisible($handle)) {
            return $true
        }

        $titleLength = [CodexNativeWindow]::GetWindowTextLength($handle)
        if ($titleLength -le 0) {
            return $true
        }

        $titleBuilder = [Text.StringBuilder]::new($titleLength + 1)
        [void][CodexNativeWindow]::GetWindowText($handle, $titleBuilder, $titleBuilder.Capacity)
        $title = $titleBuilder.ToString()

        $processId = [uint32]0
        [void][CodexNativeWindow]::GetWindowThreadProcessId($handle, [ref]$processId)
        $process = Get-Process -Id ([int]$processId) -ErrorAction SilentlyContinue
        if ($null -eq $process) {
            return $true
        }

        $isCodexWindow = (
            ($process.ProcessName -match '^(ChatGPT|Codex|OpenAI)$') -or
            ($title -match '^(ChatGPT|Codex)$') -or
            ($title -match '\bCodex\b')
        )
        if (-not $isCodexWindow) {
            return $true
        }

        $rect = New-Object CodexNativeWindow+RECT
        if (-not [CodexNativeWindow]::GetWindowRect($handle, [ref]$rect)) {
            return $true
        }

        $width = $rect.Right - $rect.Left
        $height = $rect.Bottom - $rect.Top
        if (($width -lt 360) -or ($height -lt 320)) {
            return $true
        }

        $candidates.Add([pscustomobject]@{
            Handle = $handle
            ProcessName = $process.ProcessName
            Title = $title
            Rect = $rect
            Area = $width * $height
            IsForeground = ($handle -eq $foregroundWindow)
        }) | Out-Null
        return $true
    }

    [void][CodexNativeWindow]::EnumWindows($callback, [IntPtr]::Zero)
    $candidate = @($candidates | Sort-Object `
        @{ Expression = { $_.IsForeground }; Descending = $true },
        @{ Expression = { $_.Area }; Descending = $true } |
        Select-Object -First 1)

    if ($candidate.Count -gt 0) {
        $target = $candidate[0]
        $targetArea = Convert-CodexWindowHandleToTargetArea `
            -Handle $target.Handle `
            -Source "$($target.ProcessName): $($target.Title)"
        if ($null -ne $targetArea) {
            return $targetArea
        }
    }

    $workArea = [Windows.SystemParameters]::WorkArea
    return [pscustomobject]@{
        Left = [double]$workArea.Left
        Top = [double]$workArea.Top
        Width = [double]$workArea.Width
        Height = [double]$workArea.Height
        Source = "PrimaryWorkArea"
    }
}

function Get-CodexPopupBottomReserve {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TargetArea
    )

    if ($TargetArea.Height -lt 620) {
        return 28.0
    }

    return [Math]::Min(150.0, [Math]::Max(104.0, $TargetArea.Height * 0.13))
}

function Get-CodexPopupContentArea {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TargetArea
    )

    if ($TargetArea.Width -lt 1200) {
        return $TargetArea
    }

    $rightPanelReserve = [Math]::Min(480.0, [Math]::Max(360.0, $TargetArea.Width * 0.24))
    return [pscustomobject]@{
        Left = [double]$TargetArea.Left
        Top = [double]$TargetArea.Top
        Width = [double][Math]::Max(720.0, $TargetArea.Width - $rightPanelReserve)
        Height = [double]$TargetArea.Height
        Source = "$($TargetArea.Source); content-area"
    }
}

function Set-CodexPopupWindowBounds {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Window,

        [Parameter(Mandatory = $true)]
        [object]$TargetArea,

        [Parameter(Mandatory = $true)]
        [double]$FrameWidth,

        [Parameter(Mandatory = $true)]
        [double]$FrameHeight
    )

    $bottomReserve = Get-CodexPopupBottomReserve -TargetArea $TargetArea
    $windowPadding = 56.0
    $availableHeight = if ($TargetArea.Height -lt 620) {
        [Math]::Max(300.0, $TargetArea.Height - 24.0)
    } else {
        [Math]::Max(300.0, $TargetArea.Height - $bottomReserve - 24.0)
    }

    $windowWidth = [Math]::Min($TargetArea.Width - 24.0, $FrameWidth + $windowPadding)
    $windowHeight = [Math]::Min($availableHeight, $FrameHeight + $windowPadding)
    $Window.Width = [Math]::Max(340.0, $windowWidth)
    $Window.Height = [Math]::Max(300.0, $windowHeight)
    $Window.Left = $TargetArea.Left + (($TargetArea.Width - $Window.Width) / 2.0)

    if ($TargetArea.Height -lt 620) {
        $Window.Top = $TargetArea.Top + (($TargetArea.Height - $Window.Height) / 2.0)
    } else {
        $Window.Top = $TargetArea.Top + [Math]::Max(12.0, $TargetArea.Height - $bottomReserve - $Window.Height)
    }
}

function Set-CodexPopupFramePlacement {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Frame,

        [Parameter(Mandatory = $true)]
        [object]$TargetArea
    )

    $Frame.VerticalAlignment = [Windows.VerticalAlignment]::Center
    $Frame.Margin = [Windows.Thickness]::new(18)
}

function Set-CodexPopupNativePosition {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Window
    )

    try {
        $hostHandle = if ($script:CodexPopupHostHandle -ne [IntPtr]::Zero) {
            $script:CodexPopupHostHandle
        } else {
            Get-CodexMainWindowHandle
        }
        if ($hostHandle -eq [IntPtr]::Zero) {
            return
        }
        $hostRect = New-Object CodexNativeWindow+RECT
        if (-not [CodexNativeWindow]::GetWindowRect($hostHandle, [ref]$hostRect)) {
            return
        }
        if ($null -eq $hostRect) {
            return
        }

        $windowHandle = [Windows.Interop.WindowInteropHelper]::new($Window).Handle
        if ($windowHandle -eq [IntPtr]::Zero) {
            return
        }

        $hostWidth = [double]($hostRect.Right - $hostRect.Left)
        $hostHeight = [double]($hostRect.Bottom - $hostRect.Top)
        $displayWidth = [int][Math]::Round([double]$Window.Width)
        $displayHeight = [int][Math]::Round([double]$Window.Height)
        $dpi = try {
            [double][CodexNativeWindow]::GetDpiForWindow($windowHandle)
        } catch {
            96.0
        }
        $scale = if ($dpi -gt 0) { $dpi / 96.0 } else { 1.0 }
        $windowWidth = [int][Math]::Round($displayWidth * $scale)
        $windowHeight = [int][Math]::Round($displayHeight * $scale)

        if (($displayWidth -lt 320) -or ($displayHeight -lt 260)) {
            return
        }

        $leftPanelReserve = [Math]::Min(720.0, [Math]::Max(260.0, $hostWidth * 0.14))
        $rightPanelReserve = [Math]::Min(980.0, [Math]::Max(380.0, $hostWidth * 0.20))
        $contentLeft = [double]$hostRect.Left + $leftPanelReserve
        $contentRight = [double]$hostRect.Right - $rightPanelReserve
        $contentWidth = $contentRight - $contentLeft

        if ($contentWidth -lt ($windowWidth + 48)) {
            $contentLeft = [double]$hostRect.Left + 24.0
            $contentRight = [double]$hostRect.Right - 24.0
            $contentWidth = $contentRight - $contentLeft
        }

        $composerBias = [Math]::Min(420.0, [Math]::Max(100.0, $hostWidth * 0.10))
        $bottomReserve = [Math]::Min(360.0, [Math]::Max(160.0, $hostHeight * 0.16))
        $x = [int][Math]::Round($contentLeft + (($contentWidth - $windowWidth) / 2.0) + $composerBias)
        $x = [int][Math]::Max($contentLeft + 12.0, [Math]::Min($x, $contentRight - $windowWidth - 12.0))
        $y = [int][Math]::Round([double]$hostRect.Bottom - $bottomReserve - $windowHeight - 12.0)
        $y = [int][Math]::Max([double]$hostRect.Top + 24.0, [Math]::Min($y, [double]$hostRect.Bottom - $windowHeight - 24.0))

        $Window.Topmost = $true
        [void][CodexNativeWindow]::SetWindowPos($windowHandle, [IntPtr]::new(-1), $x, $y, $windowWidth, $windowHeight, 0x0040)
    } catch {
        return
    }
}

function Show-CodexSoundPicker {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase

    if ([Threading.Thread]::CurrentThread.ApartmentState -ne [Threading.ApartmentState]::STA) {
        throw "SoundPicker mode requires an STA PowerShell process. Start powershell.exe with -STA."
    }

    $aospSoundRoot = Join-Path $PSScriptRoot "sounds\aosp"
    $windowsSoundRoot = Join-Path $env:WINDIR "Media"
    $presets = @(
        [pscustomobject]@{ id = "aosp-pixiedust"; label = "星尘"; detail = "轻盈闪亮，经典 Android 通知音"; path = (Join-Path $aospSoundRoot "pixiedust.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-moonbeam"; label = "月光"; detail = "柔和空灵，像手机消息提醒"; path = (Join-Path $aospSoundRoot "moonbeam.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-pizzicato"; label = "拨弦"; detail = "清脆有旋律，不刺耳"; path = (Join-Path $aospSoundRoot "pizzicato.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-spaceseed"; label = "太空种子"; detail = "未来感、层次柔和"; path = (Join-Path $aospSoundRoot "SpaceSeed.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-cetialpha"; label = "电子水滴"; detail = "短旋律、典型手机通知风格"; path = (Join-Path $aospSoundRoot "CetiAlpha.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-drip"; label = "水滴"; detail = "自然、圆润、短促"; path = (Join-Path $aospSoundRoot "Drip.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-tweeters"; label = "轻快啾声"; detail = "轻快活泼，不拖沓"; path = (Join-Path $aospSoundRoot "tweeters.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-cricket"; label = "清脆虫鸣"; detail = "细腻、自然、不到一秒"; path = (Join-Path $aospSoundRoot "Cricket.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-doink"; label = "弹跳"; detail = "短促俏皮，反馈明确"; path = (Join-Path $aospSoundRoot "Doink.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "aosp-plastic-pipe"; label = "空心木管"; detail = "低调、柔和、仅约半秒"; path = (Join-Path $aospSoundRoot "Plastic_Pipe.wav"); source = "Android Open Source Project" },
        [pscustomobject]@{ id = "windows-messaging"; label = "Windows 消息"; detail = "现代消息通知音"; path = (Join-Path $windowsSoundRoot "Windows Notify Messaging.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-proximity"; label = "Windows 邻近通知"; detail = "轻柔的手机连接提示"; path = (Join-Path $windowsSoundRoot "Windows Proximity Notification.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-message-nudge"; label = "Windows 消息轻推"; detail = "稍明显的消息提醒"; path = (Join-Path $windowsSoundRoot "Windows Message Nudge.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-chimes"; label = "Windows 风铃"; detail = "简短旋律提示"; path = (Join-Path $windowsSoundRoot "chimes.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-ring02"; label = "手机铃声 02"; detail = "约 3.6 秒，接近手机来电铃声"; path = (Join-Path $windowsSoundRoot "Ring02.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-ring06"; label = "手机铃声 06"; detail = "约 3.5 秒，较短的手机铃声"; path = (Join-Path $windowsSoundRoot "Ring06.wav"); source = "Windows" },
        [pscustomobject]@{ id = "windows-notify"; label = "Windows 通知"; detail = "简洁、常规、约 1.3 秒"; path = (Join-Path $windowsSoundRoot "notify.wav"); source = "Windows" }
    ) | Where-Object { Test-Path -LiteralPath $_.path -PathType Leaf }

    $currentSettings = Get-CodexSoundSettings -Kind Attention
    $script:AttentionSoundVolume = 1.0
    if (($null -ne $currentSettings) -and (@($currentSettings.PSObject.Properties.Name) -contains "volume")) {
        $script:AttentionSoundVolume = Get-CodexClampedVolume -Volume ([double]$currentSettings.volume)
    }
    $script:SelectedSoundIndex = 0
    if ($null -ne $currentSettings) {
        for ($index = 0; $index -lt $presets.Count; $index++) {
            if ($presets[$index].id -eq $currentSettings.id) {
                $script:SelectedSoundIndex = $index
                break
            }
        }
    }

    $xaml = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    WindowStyle="None"
    AllowsTransparency="False"
    Background="#050507"
    ResizeMode="NoResize"
    ShowInTaskbar="False"
    Topmost="True"
    SnapsToDevicePixels="True">
    <Window.Resources>
        <LinearGradientBrush x:Key="Spectrum" StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#B45CFF" Offset="0" />
            <GradientStop Color="#4BA3FF" Offset="0.22" />
            <GradientStop Color="#32E6D1" Offset="0.43" />
            <GradientStop Color="#9BFF6A" Offset="0.62" />
            <GradientStop Color="#FFD76A" Offset="0.81" />
            <GradientStop Color="#FF9B6A" Offset="1" />
        </LinearGradientBrush>

        <Style x:Key="SoundCardStyle" TargetType="{x:Type Button}">
            <Setter Property="Background" Value="#0E111822" />
            <Setter Property="BorderBrush" Value="#2EFFFFFF" />
            <Setter Property="BorderThickness" Value="1" />
            <Setter Property="Foreground" Value="#FFF8FA" />
            <Setter Property="HorizontalContentAlignment" Value="Stretch" />
            <Setter Property="VerticalContentAlignment" Value="Center" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="Card"
                            Background="{TemplateBinding Background}"
                            BorderBrush="{TemplateBinding BorderBrush}"
                            BorderThickness="{TemplateBinding BorderThickness}"
                            CornerRadius="17"
                            SnapsToDevicePixels="True">
                            <ContentPresenter
                                Margin="18,12"
                                HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                VerticalAlignment="{TemplateBinding VerticalContentAlignment}" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Card" Property="Background" Value="#1A182132" />
                                <Setter TargetName="Card" Property="BorderBrush" Value="#667E8EA8" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Card" Property="Opacity" Value="0.84" />
                            </Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="Card" Property="BorderBrush" Value="#B24BA3FF" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ActionButtonStyle" TargetType="{x:Type Button}">
            <Setter Property="Foreground" Value="#FFF9FB" />
            <Setter Property="FontFamily" Value="Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI" />
            <Setter Property="FontSize" Value="15" />
            <Setter Property="FontWeight" Value="SemiBold" />
            <Setter Property="MinWidth" Value="132" />
            <Setter Property="Height" Value="50" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="RenderTransformOrigin" Value="0.5,0.5" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border x:Name="GlowFrame" Background="{StaticResource Spectrum}" CornerRadius="15" Padding="1.5">
                            <Border x:Name="Inner" Background="#F20A0D14" CornerRadius="13.5">
                                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                            </Border>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Inner" Property="Background" Value="#FF151B29" />
                                <Setter Property="RenderTransform">
                                    <Setter.Value><TranslateTransform Y="-1" /></Setter.Value>
                                </Setter>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="GlowFrame" Property="Opacity" Value="0.8" />
                                <Setter Property="RenderTransform">
                                    <Setter.Value><TranslateTransform Y="0" /></Setter.Value>
                                </Setter>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CloseButtonStyle" TargetType="{x:Type Button}">
            <Setter Property="Foreground" Value="#CCD6E2" />
            <Setter Property="Background" Value="#091018" />
            <Setter Property="BorderBrush" Value="#40536A" />
            <Setter Property="BorderThickness" Value="1.5" />
            <Setter Property="Width" Value="44" />
            <Setter Property="Height" Value="44" />
            <Setter Property="FontFamily" Value="Segoe UI Symbol" />
            <Setter Property="FontSize" Value="27" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="CloseShell"
                            Background="{TemplateBinding Background}"
                            BorderBrush="{TemplateBinding BorderBrush}"
                            BorderThickness="{TemplateBinding BorderThickness}"
                            CornerRadius="22">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="CloseShell" Property="Background" Value="#182334" />
                                <Setter TargetName="CloseShell" Property="BorderBrush" Value="#A04BA3FF" />
                                <Setter Property="Foreground" Value="#FFFFFF" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="CloseShell" Property="Opacity" Value="0.75" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="{x:Type ScrollBar}">
            <Setter Property="Width" Value="8" />
            <Setter Property="Background" Value="Transparent" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type ScrollBar}">
                        <Grid Background="Transparent">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.DecreaseRepeatButton>
                                    <RepeatButton Command="ScrollBar.PageUpCommand" Opacity="0" />
                                </Track.DecreaseRepeatButton>
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="{x:Type Thumb}">
                                                <Border Background="#5D718C" CornerRadius="4" />
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                                <Track.IncreaseRepeatButton>
                                    <RepeatButton Command="ScrollBar.PageDownCommand" Opacity="0" />
                                </Track.IncreaseRepeatButton>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <Grid Background="Transparent">
        <Ellipse Width="760" Height="420" Margin="-520,-360,0,0" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False">
            <Ellipse.Fill>
                <RadialGradientBrush>
                    <GradientStop Color="#274BA3FF" Offset="0" />
                    <GradientStop Color="#004BA3FF" Offset="1" />
                </RadialGradientBrush>
            </Ellipse.Fill>
        </Ellipse>
        <Ellipse Width="620" Height="360" Margin="520,380,0,0" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False">
            <Ellipse.Fill>
                <RadialGradientBrush>
                    <GradientStop Color="#1B32E6D1" Offset="0" />
                    <GradientStop Color="#0032E6D1" Offset="1" />
                </RadialGradientBrush>
            </Ellipse.Fill>
        </Ellipse>

        <Border
            x:Name="Frame"
            HorizontalAlignment="Center"
            VerticalAlignment="Center"
            Background="{StaticResource Spectrum}"
            CornerRadius="30"
            Padding="2"
            SnapsToDevicePixels="True">
            <Border.Effect>
                <DropShadowEffect BlurRadius="45" Color="#785AFF" Direction="0" Opacity="0.28" ShadowDepth="0" />
            </Border.Effect>
            <Border x:Name="ModalBody" Background="#FD07080C" CornerRadius="28" Padding="34,30,34,28">
                <Grid>
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto" />
                        <RowDefinition Height="Auto" />
                        <RowDefinition Height="Auto" />
                        <RowDefinition Height="*" />
                        <RowDefinition Height="Auto" />
                    </Grid.RowDefinitions>

                    <Grid Margin="0,0,0,20">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="72" />
                            <ColumnDefinition Width="*" />
                            <ColumnDefinition Width="48" />
                        </Grid.ColumnDefinitions>
                        <Border Width="62" Height="62" HorizontalAlignment="Left" Background="{StaticResource Spectrum}" CornerRadius="31" Padding="1.5">
                            <Border Background="#FF0A0C13" CornerRadius="29.5">
                                <TextBlock Text="&#x266B;" HorizontalAlignment="Center" VerticalAlignment="Center" Foreground="#A9C7FF" FontFamily="Segoe UI Symbol" FontSize="29" />
                            </Border>
                        </Border>
                        <TextBlock
                            x:Name="TitleBlock"
                            Grid.Column="1"
                            VerticalAlignment="Center"
                            Foreground="#FFF9FC"
                            FontFamily="Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI"
                            FontSize="32"
                            FontWeight="Bold"
                            Text="选择弹窗提示音"
                            TextTrimming="CharacterEllipsis" />
                        <Button x:Name="CloseButton" Grid.Column="2" HorizontalAlignment="Right" VerticalAlignment="Top" Style="{StaticResource CloseButtonStyle}" Content="&#x00D7;" ToolTip="关闭" />
                    </Grid>

                    <TextBlock
                        x:Name="DescriptionBlock"
                        Grid.Row="1"
                        Margin="0,0,0,15"
                        Foreground="#D7D7DF"
                        FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                        FontSize="15"
                        LineHeight="23"
                        Text="点击卡片即可试听并选中。应用后只修改确认弹窗提示音，任务完成音效保持不变。"
                        TextWrapping="Wrap" />

                    <Border Grid.Row="2" Margin="0,0,0,14" Background="#111724" BorderBrush="#33465F" BorderThickness="1" CornerRadius="13" Padding="14,10">
                        <StackPanel Orientation="Horizontal">
                            <Ellipse Width="9" Height="9" Margin="0,0,9,0" VerticalAlignment="Center" Fill="{StaticResource Spectrum}" />
                            <TextBlock x:Name="SelectedLabel" VerticalAlignment="Center" Foreground="#DCE7F8" FontFamily="Microsoft YaHei UI, Segoe UI" FontSize="14" FontWeight="SemiBold" />
                        </StackPanel>
                    </Border>

                    <ScrollViewer x:Name="SoundScrollViewer" Grid.Row="3" Margin="0,0,0,18" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" CanContentScroll="False">
                        <StackPanel x:Name="SoundPanel" Margin="0,0,10,0" />
                    </ScrollViewer>

                    <StackPanel Grid.Row="4" HorizontalAlignment="Right" Orientation="Horizontal">
                        <Button x:Name="CancelButton" Margin="0,0,12,0" Style="{StaticResource ActionButtonStyle}" Content="取消" IsCancel="True" />
                        <Button x:Name="ApplyButton" MinWidth="160" Style="{StaticResource ActionButtonStyle}" Content="应用所选声音" />
                    </StackPanel>
                </Grid>
            </Border>
        </Border>
    </Grid>
</Window>
'@

    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $window.Title = "选择弹窗提示音"
    $targetArea = Get-CodexPopupTargetArea
    $contentArea = Get-CodexPopupContentArea -TargetArea $targetArea

    $frame = $window.FindName("Frame")
    Set-CodexPopupFramePlacement -Frame $frame -TargetArea $contentArea
    $bottomReserve = Get-CodexPopupBottomReserve -TargetArea $contentArea
    $availableFrameHeight = [Math]::Max(280, $contentArea.Height - $bottomReserve - 24)
    $compactLayout = $contentArea.Width -lt 600
    $frame.Width = if ($compactLayout) {
        [Math]::Max(320, $contentArea.Width - 28)
    } else {
        [Math]::Min(840, $contentArea.Width - 48)
    }
    $frame.Height = [Math]::Min(760, $availableFrameHeight)
    Set-CodexPopupWindowBounds `
        -Window $window `
        -TargetArea $contentArea `
        -FrameWidth ([double]$frame.Width) `
        -FrameHeight ([double]$frame.Height)
    if ($compactLayout) {
        $window.FindName("ModalBody").Padding = [Windows.Thickness]::new(20, 22, 20, 20)
        $window.FindName("TitleBlock").FontSize = 26
        $window.FindName("DescriptionBlock").FontSize = 14
    }

    $spectrumBrush = $window.Resources["Spectrum"]
    $soundPanel = $window.FindName("SoundPanel")
    $soundScrollViewer = $window.FindName("SoundScrollViewer")
    $selectedLabel = $window.FindName("SelectedLabel")
    $soundViews = [System.Collections.Generic.List[object]]::new()

    function Update-SoundSelection {
        param([int]$SelectedIndex)

        $script:SelectedSoundIndex = $SelectedIndex
        for ($viewIndex = 0; $viewIndex -lt $soundViews.Count; $viewIndex++) {
            $view = $soundViews[$viewIndex]
            if ($viewIndex -eq $SelectedIndex) {
                $view.Button.BorderBrush = $spectrumBrush
                $view.Button.BorderThickness = [Windows.Thickness]::new(2)
                $view.Button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#18141B28")
                $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#806BFF")
                $view.RadioDot.Visibility = [Windows.Visibility]::Visible
                $view.PlayRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#67D9FF")
            } else {
                $view.Button.ClearValue([Windows.Controls.Control]::BorderBrushProperty)
                $view.Button.ClearValue([Windows.Controls.Control]::BorderThicknessProperty)
                $view.Button.ClearValue([Windows.Controls.Control]::BackgroundProperty)
                $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#526079")
                $view.RadioDot.Visibility = [Windows.Visibility]::Collapsed
                $view.PlayRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#3D4C62")
            }
        }

        $selectedLabel.Text = "当前选择：$($presets[$SelectedIndex].label)"
    }

    for ($index = 0; $index -lt $presets.Count; $index++) {
        $preset = $presets[$index]
        $button = [Windows.Controls.Button]::new()
        $button.Tag = $index
        $button.MinHeight = if ($compactLayout) { 72 } else { 78 }
        $button.Margin = [Windows.Thickness]::new(0, 0, 0, 9)
        $button.Style = $window.Resources["SoundCardStyle"]

        $cardGrid = [Windows.Controls.Grid]::new()
        $radioColumn = [Windows.Controls.ColumnDefinition]::new()
        $radioColumn.Width = [Windows.GridLength]::new(38)
        $textColumn = [Windows.Controls.ColumnDefinition]::new()
        $textColumn.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
        $playColumn = [Windows.Controls.ColumnDefinition]::new()
        $playColumn.Width = [Windows.GridLength]::new(42)
        $cardGrid.ColumnDefinitions.Add($radioColumn)
        $cardGrid.ColumnDefinitions.Add($textColumn)
        $cardGrid.ColumnDefinitions.Add($playColumn)

        $radioRing = [Windows.Controls.Border]::new()
        $radioRing.Width = 26
        $radioRing.Height = 26
        $radioRing.CornerRadius = [Windows.CornerRadius]::new(13)
        $radioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#526079")
        $radioRing.BorderThickness = [Windows.Thickness]::new(2)
        $radioRing.HorizontalAlignment = [Windows.HorizontalAlignment]::Left
        $radioRing.VerticalAlignment = [Windows.VerticalAlignment]::Center
        $radioDot = [Windows.Shapes.Ellipse]::new()
        $radioDot.Width = 11
        $radioDot.Height = 11
        $radioDot.Fill = $spectrumBrush
        $radioDot.Visibility = [Windows.Visibility]::Collapsed
        $radioRing.Child = $radioDot
        [Windows.Controls.Grid]::SetColumn($radioRing, 0)
        $cardGrid.Children.Add($radioRing) | Out-Null

        $textPanel = [Windows.Controls.StackPanel]::new()
        $textPanel.VerticalAlignment = [Windows.VerticalAlignment]::Center
        [Windows.Controls.Grid]::SetColumn($textPanel, 1)
        $soundTitle = [Windows.Controls.TextBlock]::new()
        $soundTitle.Text = $preset.label
        $soundTitle.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#FFF9FC")
        $soundTitle.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI")
        $soundTitle.FontSize = if ($compactLayout) { 15 } else { 17 }
        $soundTitle.FontWeight = [Windows.FontWeights]::SemiBold
        $textPanel.Children.Add($soundTitle) | Out-Null
        $soundDetail = [Windows.Controls.TextBlock]::new()
        $soundDetail.Text = "$($preset.detail) · $($preset.source)"
        $soundDetail.Margin = [Windows.Thickness]::new(0, 4, 8, 0)
        $soundDetail.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#A9ABB8")
        $soundDetail.FontFamily = [Windows.Media.FontFamily]::new("Microsoft YaHei UI, Segoe UI")
        $soundDetail.FontSize = if ($compactLayout) { 11.5 } else { 12.5 }
        $soundDetail.TextWrapping = [Windows.TextWrapping]::Wrap
        $textPanel.Children.Add($soundDetail) | Out-Null
        $cardGrid.Children.Add($textPanel) | Out-Null

        $playRing = [Windows.Controls.Border]::new()
        $playRing.Width = 34
        $playRing.Height = 34
        $playRing.CornerRadius = [Windows.CornerRadius]::new(17)
        $playRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#3D4C62")
        $playRing.BorderThickness = [Windows.Thickness]::new(1.5)
        $playRing.HorizontalAlignment = [Windows.HorizontalAlignment]::Right
        $playRing.VerticalAlignment = [Windows.VerticalAlignment]::Center
        $playGlyph = [Windows.Controls.TextBlock]::new()
        $playGlyph.Text = [char]0x25B6
        $playGlyph.Margin = [Windows.Thickness]::new(2, 0, 0, 0)
        $playGlyph.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
        $playGlyph.VerticalAlignment = [Windows.VerticalAlignment]::Center
        $playGlyph.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#C7D7F5")
        $playGlyph.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Symbol")
        $playGlyph.FontSize = 14
        $playRing.Child = $playGlyph
        [Windows.Controls.Grid]::SetColumn($playRing, 2)
        $cardGrid.Children.Add($playRing) | Out-Null

        $button.Content = $cardGrid
        $soundViews.Add([pscustomobject]@{
            Button = $button
            RadioRing = $radioRing
            RadioDot = $radioDot
            PlayRing = $playRing
        })
        $button.Add_Click({
            $selectedIndex = [int]$this.Tag
            Update-SoundSelection -SelectedIndex $selectedIndex
            Play-WavFile -Path $presets[$selectedIndex].path -Asynchronous -Volume $script:AttentionSoundVolume
        })
        $soundPanel.Children.Add($button) | Out-Null
    }

    Update-SoundSelection -SelectedIndex $script:SelectedSoundIndex

    $applyButton = $window.FindName("ApplyButton")
    $cancelButton = $window.FindName("CancelButton")
    $closeButton = $window.FindName("CloseButton")

    $applyButton.Add_Click({
        $selectedPreset = $presets[$script:SelectedSoundIndex]
        $completeSettings = Get-CodexSoundSettings -Kind Complete
        $settings = [ordered]@{
            id = $selectedPreset.id
            label = $selectedPreset.label
            kind = "file"
            path = $selectedPreset.path
            source = $selectedPreset.source
            volume = $script:AttentionSoundVolume
        }
        $settingsDocument = [ordered]@{
            version = 2
            attention = $settings
            complete = $completeSettings
        }
        $settingsDocument | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:SoundSettingsPath -Encoding UTF8
        Play-WavFile -Path $selectedPreset.path -Asynchronous -Volume $script:AttentionSoundVolume
        $script:CodexSoundPickerResult = [ordered]@{
            status = "applied"
            sound = $settings
        }
        $window.DialogResult = $true
    })

    $cancelButton.Add_Click({
        $script:CodexSoundPickerResult = [ordered]@{
            status = "cancelled"
        }
        $window.DialogResult = $false
    })

    $closeButton.Add_Click({
        $script:CodexSoundPickerResult = [ordered]@{
            status = "cancelled"
        }
        $window.DialogResult = $false
    })

    $script:CodexSoundPickerResult = $null
    $window.Add_ContentRendered({
        Set-CodexPopupNativePosition -Window $window
        $window.Activate() | Out-Null
        if ($soundViews.Count -gt 0) {
            $firstVisibleIndex = [Math]::Max(0, $script:SelectedSoundIndex - 4)
            $firstVisibleButton = $soundViews[$firstVisibleIndex].Button
            $window.UpdateLayout()
            $offset = $firstVisibleButton.TranslatePoint([Windows.Point]::new(0, 0), $soundPanel).Y
            $soundScrollViewer.ScrollToVerticalOffset($offset)
        }
    })
    $window.Add_Closed({
        if ($null -ne $script:PreviewSoundPlayer) {
            $script:PreviewSoundPlayer.Stop()
            $script:PreviewSoundPlayer.Dispose()
            $script:PreviewSoundPlayer = $null
        }
    })
    $window.ShowDialog() | Out-Null

    if ($null -eq $script:CodexSoundPickerResult) {
        $script:CodexSoundPickerResult = [ordered]@{
            status = "cancelled"
        }
    }

    $script:CodexSoundPickerResult | ConvertTo-Json -Depth 4 -Compress
    if ($script:CodexSoundPickerResult.status -eq "cancelled") {
        exit 2
    }
}

function Invoke-CompleteAlert {
    Play-CodexSound -Kind Complete
}

function ConvertTo-PromptOptions {
    $resolvedOptions = [System.Collections.Generic.List[string]]::new()

    foreach ($option in $Options) {
        if (-not [string]::IsNullOrWhiteSpace($option)) {
            $resolvedOptions.Add($option)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($OptionsText)) {
        foreach ($option in ($OptionsText -split "\|\|")) {
            if (-not [string]::IsNullOrWhiteSpace($option)) {
                $resolvedOptions.Add($option.Trim())
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($OptionsJson)) {
        $jsonOptions = ConvertFrom-Json -InputObject $OptionsJson
        foreach ($option in @($jsonOptions)) {
            $text = [string]$option
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                $resolvedOptions.Add($text)
            }
        }
    }

    return $resolvedOptions.ToArray()
}

function Show-CodexPrompt {
    param(
        [switch]$MultiSelect
    )

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase

    if ([Threading.Thread]::CurrentThread.ApartmentState -ne [Threading.ApartmentState]::STA) {
        throw "Prompt mode requires an STA PowerShell process. Start powershell.exe with -STA."
    }

    $promptOptions = @(ConvertTo-PromptOptions)
    if (($promptOptions.Count -eq 0) -and (-not $AllowText)) {
        throw "Prompt mode requires at least one option or -AllowText."
    }

    Play-CodexSound -Kind Attention

    $xaml = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    WindowStyle="None"
    AllowsTransparency="True"
    Background="Transparent"
    ResizeMode="NoResize"
    ShowInTaskbar="False"
    Topmost="True"
    SnapsToDevicePixels="True">
    <Window.Resources>
        <LinearGradientBrush x:Key="Spectrum" StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#2BC456" Offset="0" />
            <GradientStop Color="#2BC456" Offset="1" />
        </LinearGradientBrush>

        <Style x:Key="OptionButtonStyle" TargetType="{x:Type Button}">
            <Setter Property="Background" Value="#293235" />
            <Setter Property="BorderBrush" Value="#293235" />
            <Setter Property="BorderThickness" Value="1" />
            <Setter Property="Padding" Value="16,10" />
            <Setter Property="Foreground" Value="#E5E7E8" />
            <Setter Property="HorizontalContentAlignment" Value="Stretch" />
            <Setter Property="VerticalContentAlignment" Value="Center" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="Card"
                            Background="{TemplateBinding Background}"
                            BorderBrush="{TemplateBinding BorderBrush}"
                            BorderThickness="{TemplateBinding BorderThickness}"
                            CornerRadius="18"
                            SnapsToDevicePixels="True">
                            <ContentPresenter
                                Margin="{TemplateBinding Padding}"
                                HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                VerticalAlignment="{TemplateBinding VerticalContentAlignment}" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Card" Property="Background" Value="#333D40" />
                                <Setter TargetName="Card" Property="BorderBrush" Value="#333D40" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Card" Property="Opacity" Value="0.86" />
                            </Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="Card" Property="BorderBrush" Value="#2BC456" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ActionButtonStyle" TargetType="{x:Type Button}">
            <Setter Property="Foreground" Value="#E5E7E8" />
            <Setter Property="FontFamily" Value="Microsoft YaHei UI, Segoe UI" />
            <Setter Property="FontSize" Value="15" />
            <Setter Property="FontWeight" Value="SemiBold" />
            <Setter Property="MinWidth" Value="96" />
            <Setter Property="Height" Value="36" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="RenderTransformOrigin" Value="0.5,0.5" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="GlowFrame"
                            Background="#2BC456"
                            CornerRadius="12"
                            Padding="0">
                            <Border x:Name="Inner" Background="#2D3934" CornerRadius="12">
                                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                            </Border>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Inner" Property="Background" Value="#3B4A43" />
                                <Setter Property="RenderTransform">
                                    <Setter.Value>
                                        <TranslateTransform Y="-1" />
                                    </Setter.Value>
                                </Setter>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="GlowFrame" Property="Opacity" Value="0.82" />
                                <Setter Property="RenderTransform">
                                    <Setter.Value>
                                        <TranslateTransform Y="0" />
                                    </Setter.Value>
                                </Setter>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="CloseButtonStyle" TargetType="{x:Type Button}">
            <Setter Property="Foreground" Value="#C8CED0" />
            <Setter Property="Background" Value="#30393C" />
            <Setter Property="BorderBrush" Value="#30393C" />
            <Setter Property="BorderThickness" Value="1.5" />
            <Setter Property="Width" Value="32" />
            <Setter Property="Height" Value="32" />
            <Setter Property="FontFamily" Value="Segoe UI Symbol" />
            <Setter Property="FontSize" Value="20" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="CloseShell"
                            Background="{TemplateBinding Background}"
                            BorderBrush="{TemplateBinding BorderBrush}"
                            BorderThickness="{TemplateBinding BorderThickness}"
                            CornerRadius="16">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="CloseShell" Property="Background" Value="#3A4649" />
                                <Setter TargetName="CloseShell" Property="BorderBrush" Value="#3A4649" />
                                <Setter Property="Foreground" Value="#FFFFFF" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="CloseShell" Property="Opacity" Value="0.75" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="InputStyle" TargetType="{x:Type TextBox}">
            <Setter Property="Background" Value="#202728" />
            <Setter Property="Foreground" Value="#E5E7E8" />
            <Setter Property="CaretBrush" Value="#2BC456" />
            <Setter Property="BorderBrush" Value="#3C494B" />
            <Setter Property="BorderThickness" Value="1.5" />
            <Setter Property="FontFamily" Value="Segoe UI Variable Text, Segoe UI" />
            <Setter Property="FontSize" Value="15" />
            <Setter Property="Padding" Value="12,10" />
            <Setter Property="SelectionBrush" Value="#662BC456" />
        </Style>
    </Window.Resources>

    <Grid x:Name="Overlay" Background="Transparent">
        <Border
            x:Name="Frame"
            HorizontalAlignment="Center"
            VerticalAlignment="Center"
            Background="#252525"
            CornerRadius="22"
            Padding="0"
            SnapsToDevicePixels="True">
            <Border x:Name="ModalBody" Background="#252525" CornerRadius="22" Padding="20,18,20,18">
                <StackPanel x:Name="ContentPanel">
                        <Grid x:Name="HeaderPanel" Margin="0,0,0,12">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="46" />
                                <ColumnDefinition Width="*" />
                                <ColumnDefinition Width="34" />
                            </Grid.ColumnDefinitions>

                            <Border
                                x:Name="HeaderIcon"
                                Width="40"
                                Height="40"
                                HorizontalAlignment="Left"
                                VerticalAlignment="Center"
                                Background="#2BC456"
                                CornerRadius="20"
                                Padding="1">
                                <Border Background="#252525" CornerRadius="19">
                                    <TextBlock
                                        Text="&#x2713;"
                                        HorizontalAlignment="Center"
                                        VerticalAlignment="Center"
                                        Foreground="#2BC456"
                                        FontFamily="Segoe UI Symbol"
                                        FontSize="16" />
                                </Border>
                            </Border>

                            <TextBlock
                                x:Name="TitleBlock"
                                Grid.Column="1"
                                VerticalAlignment="Center"
                                Foreground="#FFF9FC"
                                FontFamily="Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI"
                                FontSize="23"
                                FontWeight="SemiBold"
                                TextWrapping="Wrap" />

                            <Button
                                x:Name="CloseButton"
                                Grid.Column="2"
                                HorizontalAlignment="Right"
                                VerticalAlignment="Top"
                                Style="{StaticResource CloseButtonStyle}"
                                Content="&#x00D7;"
                                ToolTip="关闭" />
                        </Grid>

                        <TextBlock
                            x:Name="MessageBlock"
                            Margin="0,0,0,12"
                            Foreground="#D7D7DF"
                            FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                            FontSize="14"
                            LineHeight="20"
                            TextWrapping="Wrap" />

                        <StackPanel x:Name="OptionsPanel" Margin="0,0,0,10" />

                        <StackPanel x:Name="TextEntryPanel" Margin="0,0,0,12" Visibility="Collapsed">
                            <TextBlock
                                x:Name="TextEntryLabel"
                                Text="自定义回复"
                                Margin="2,0,0,8"
                                Foreground="#D7D7DF"
                                FontFamily="Microsoft YaHei UI, Segoe UI"
                                FontSize="14"
                                FontWeight="SemiBold" />
                            <TextBox
                                x:Name="ResponseTextBox"
                                MinHeight="70"
                                MaxHeight="130"
                                AcceptsReturn="True"
                                TextWrapping="Wrap"
                                VerticalScrollBarVisibility="Hidden"
                                Style="{StaticResource InputStyle}" />
                        </StackPanel>

                        <StackPanel x:Name="FooterPanel" HorizontalAlignment="Right" Orientation="Horizontal">
                            <Button
                                x:Name="SubmitButton"
                                Margin="0,0,12,0"
                                Style="{StaticResource ActionButtonStyle}"
                                Content="提交"
                                Visibility="Collapsed" />
                            <Button
                                x:Name="CancelButton"
                                Style="{StaticResource ActionButtonStyle}"
                                Content="取消"
                                IsCancel="True" />
                        </StackPanel>
                </StackPanel>
            </Border>
        </Border>
    </Grid>
</Window>
'@

    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $window.Title = $Title

    $targetArea = Get-CodexPopupTargetArea
    $contentArea = Get-CodexPopupContentArea -TargetArea $targetArea

    $frame = $window.FindName("Frame")
    Set-CodexPopupFramePlacement -Frame $frame -TargetArea $contentArea
    $contentPanel = $window.FindName("ContentPanel")
    $bottomReserve = Get-CodexPopupBottomReserve -TargetArea $contentArea
    $availableFrameHeight = [Math]::Max(280, $contentArea.Height - $bottomReserve - 24)
    $compactLayout = $contentArea.Width -lt 600
    $frame.Width = if ($compactLayout) {
        [Math]::Max(320, $contentArea.Width - 28)
    } else {
        [Math]::Min(440, $contentArea.Width - 48)
    }
    $promptFrameHeight = [Math]::Min(420.0, $availableFrameHeight)
    $frame.MaxHeight = $promptFrameHeight
    $contentPanel.Width = [Math]::Max(280, $frame.Width - 39)
    Set-CodexPopupWindowBounds `
        -Window $window `
        -TargetArea $contentArea `
        -FrameWidth ([double]$frame.Width) `
        -FrameHeight ([double]$promptFrameHeight)

    $titleBlock = $window.FindName("TitleBlock")
    $titleBlock.Text = $Title
    $headerPanel = $window.FindName("HeaderPanel")
    $headerPanel.Cursor = [Windows.Input.Cursors]::SizeAll
    $headerPanel.Add_MouseLeftButtonDown({
        param($sender, $eventArgs)

        if ($eventArgs.ChangedButton -ne [Windows.Input.MouseButton]::Left) {
            return
        }

        $pointer = $eventArgs.GetPosition($headerPanel)
        if ($pointer.X -gt ($headerPanel.ActualWidth - 42)) {
            return
        }

        try {
            $window.DragMove()
            $eventArgs.Handled = $true
        } catch {
            return
        }
    })
    $messageBlock = $window.FindName("MessageBlock")
    $messageBlock.Text = $Message
    if ($compactLayout) {
        $window.FindName("ModalBody").Padding = [Windows.Thickness]::new(18, 18, 18, 16)
        $titleBlock.FontSize = 22
        $messageBlock.FontSize = 14
        $messageBlock.LineHeight = 20
    }

    $script:CodexPromptResult = $null
    $spectrumBrush = $window.Resources["Spectrum"]
    $optionViews = [System.Collections.Generic.List[object]]::new()
    $selectedIndexes = [System.Collections.Generic.HashSet[int]]::new()
    $optionsPanel = $window.FindName("OptionsPanel")

    if ($promptOptions.Count -gt 0) {
        for ($index = 0; $index -lt $promptOptions.Count; $index++) {
            $button = [Windows.Controls.Button]::new()
            $button.Tag = $index
            $button.MinHeight = if ($compactLayout) { 56 } else { 60 }
            $button.Margin = [Windows.Thickness]::new(0, 0, 0, 8)
            $button.Style = $window.Resources["OptionButtonStyle"]

            $optionGrid = [Windows.Controls.Grid]::new()
            $radioColumn = [Windows.Controls.ColumnDefinition]::new()
            $radioColumn.Width = [Windows.GridLength]::new(34)
            $textColumn = [Windows.Controls.ColumnDefinition]::new()
            $textColumn.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
            $checkColumn = [Windows.Controls.ColumnDefinition]::new()
            $checkColumn.Width = [Windows.GridLength]::new(0)
            $optionGrid.ColumnDefinitions.Add($radioColumn)
            $optionGrid.ColumnDefinitions.Add($textColumn)
            $optionGrid.ColumnDefinitions.Add($checkColumn)

            $radioRing = [Windows.Controls.Border]::new()
            $radioRing.Width = 24
            $radioRing.Height = 24
            $radioRing.CornerRadius = [Windows.CornerRadius]::new(12)
            $radioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#566164")
            $radioRing.BorderThickness = [Windows.Thickness]::new(2)
            $radioRing.HorizontalAlignment = [Windows.HorizontalAlignment]::Left
            $radioRing.VerticalAlignment = [Windows.VerticalAlignment]::Center

            $radioDot = [Windows.Controls.TextBlock]::new()
            $radioDot.Text = [char]0x2713
            $radioDot.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#2BC456")
            $radioDot.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Symbol")
            $radioDot.FontWeight = [Windows.FontWeights]::Bold
            $radioDot.FontSize = 14
            $radioDot.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
            $radioDot.VerticalAlignment = [Windows.VerticalAlignment]::Center
            $radioRing.Child = $radioDot
            [Windows.Controls.Grid]::SetColumn($radioRing, 0)
            $optionGrid.Children.Add($radioRing) | Out-Null

            $textPanel = [Windows.Controls.StackPanel]::new()
            $textPanel.VerticalAlignment = [Windows.VerticalAlignment]::Center
            [Windows.Controls.Grid]::SetColumn($textPanel, 1)

            $optionTitle = [Windows.Controls.TextBlock]::new()
            $optionTitle.Text = $promptOptions[$index]
            $optionTitle.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#E5E7E8")
            $optionTitle.FontFamily = [Windows.Media.FontFamily]::new("Microsoft YaHei UI, Segoe UI")
            $optionTitle.FontSize = if ($compactLayout) { 15 } else { 16 }
            $optionTitle.FontWeight = [Windows.FontWeights]::Normal
            $optionTitle.TextWrapping = [Windows.TextWrapping]::Wrap
            $textPanel.Children.Add($optionTitle) | Out-Null

            $optionDetail = [Windows.Controls.TextBlock]::new()
            $optionDetail.Text = if ($MultiSelect) {
                "点击勾选/取消，选完后点提交"
            } elseif ($index -eq 0) {
                "推荐选项 · 点击后继续"
            } else {
                "点击选择此项并继续"
            }
            $optionDetail.Margin = [Windows.Thickness]::new(0, 4, 0, 0)
            $optionDetail.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#B3BABC")
            $optionDetail.FontFamily = [Windows.Media.FontFamily]::new("Microsoft YaHei UI, Segoe UI")
            $optionDetail.FontSize = if ($compactLayout) { 11.5 } else { 12 }
            $optionDetail.TextWrapping = [Windows.TextWrapping]::Wrap
            $textPanel.Children.Add($optionDetail) | Out-Null
            $optionGrid.Children.Add($textPanel) | Out-Null

            $checkFrame = [Windows.Controls.Border]::new()
            $checkFrame.Width = 28
            $checkFrame.Height = 28
            $checkFrame.CornerRadius = [Windows.CornerRadius]::new(14)
            $checkFrame.Padding = [Windows.Thickness]::new(1)
            $checkFrame.Background = $spectrumBrush
            $checkFrame.HorizontalAlignment = [Windows.HorizontalAlignment]::Right
            $checkFrame.VerticalAlignment = [Windows.VerticalAlignment]::Center
            [Windows.Controls.Grid]::SetColumn($checkFrame, 2)

            $checkInner = [Windows.Controls.Border]::new()
            $checkInner.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#252525")
            $checkInner.CornerRadius = [Windows.CornerRadius]::new(13)
            $checkMark = [Windows.Controls.TextBlock]::new()
            $checkMark.Text = [char]0x2713
            $checkMark.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
            $checkMark.VerticalAlignment = [Windows.VerticalAlignment]::Center
            $checkMark.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#2BC456")
            $checkMark.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Symbol")
            $checkMark.FontSize = 16
            $checkMark.FontWeight = [Windows.FontWeights]::Bold
            $checkInner.Child = $checkMark
            $checkFrame.Child = $checkInner

            $button.Content = $optionGrid
            $optionView = [pscustomobject]@{
                Button = $button
                Grid = $optionGrid
                Title = $optionTitle
                Detail = $optionDetail
                RadioRing = $radioRing
                RadioDot = $radioDot
                CheckFrame = $checkFrame
                CheckInner = $checkInner
                CheckMark = $checkMark
            }
            $optionViews.Add($optionView)

            if ((-not $MultiSelect) -and ($index -eq 0)) {
                $button.BorderBrush = $spectrumBrush
                $button.BorderThickness = [Windows.Thickness]::new(2)
                $button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#2D383A")
                $radioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#2BC456")
            } else {
                $radioDot.Visibility = [Windows.Visibility]::Collapsed
                $checkFrame.Visibility = [Windows.Visibility]::Hidden
            }

            $button.Add_PreviewMouseLeftButtonDown({
                $selectedIndex = [int]$this.Tag
                if ($MultiSelect) {
                    $view = $optionViews[$selectedIndex]
                    if ($selectedIndexes.Contains($selectedIndex)) {
                        [void]$selectedIndexes.Remove($selectedIndex)
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderBrushProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderThicknessProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BackgroundProperty)
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#566164")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Collapsed
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Hidden
                    } else {
                        [void]$selectedIndexes.Add($selectedIndex)
                        $view.Button.BorderBrush = $spectrumBrush
                        $view.Button.BorderThickness = [Windows.Thickness]::new(2)
                        $view.Button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#2D383A")
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#2BC456")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Visible
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Visible
                    }
                    return
                }

                for ($viewIndex = 0; $viewIndex -lt $optionViews.Count; $viewIndex++) {
                    $view = $optionViews[$viewIndex]
                    if ($viewIndex -eq $selectedIndex) {
                        $view.Button.BorderBrush = $spectrumBrush
                        $view.Button.BorderThickness = [Windows.Thickness]::new(2)
                        $view.Button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#2D383A")
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#2BC456")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Visible
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Visible
                    } else {
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderBrushProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderThicknessProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BackgroundProperty)
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#566164")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Collapsed
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Hidden
                    }
                }
            })
            $button.Add_Click({
                if ($MultiSelect) {
                    return
                }

                $selectedIndex = [int]$this.Tag
                $script:CodexPromptResult = [ordered]@{
                    status = "selected"
                    value = $promptOptions[$selectedIndex]
                    index = $selectedIndex
                }
                $window.DialogResult = $true
            })
            $optionsPanel.Children.Add($button) | Out-Null
        }
    }

    $textBox = $window.FindName("ResponseTextBox")
    $textEntryPanel = $window.FindName("TextEntryPanel")
    $submitButton = $window.FindName("SubmitButton")
    if ($AllowText) {
        $textEntryPanel.Visibility = [Windows.Visibility]::Visible
        $textBox.Text = $DefaultText
    }

    if ($AllowText -or $MultiSelect) {
        $submitButton.Visibility = [Windows.Visibility]::Visible
        $submitButton.IsDefault = $true
        $submitButton.Add_Click({
            if ($MultiSelect) {
                $indexes = @($selectedIndexes | Sort-Object)
                $values = @($indexes | ForEach-Object { $promptOptions[$_] })
                $script:CodexPromptResult = [ordered]@{
                    status = "submitted"
                    values = $values
                    indexes = $indexes
                    value = ($values -join "`n")
                }
            } else {
                $script:CodexPromptResult = [ordered]@{
                    status = "submitted"
                    value = $textBox.Text
                }
            }
            $window.DialogResult = $true
        })
    }

    $closeButton = $window.FindName("CloseButton")
    $contentPanel.Measure([System.Windows.Size]::new($contentPanel.Width, [double]::PositiveInfinity))
    $availableContentHeight = [Math]::Max(180.0, $promptFrameHeight - 35.0)
    $naturalContentHeight = [double]$contentPanel.DesiredSize.Height
    $adaptiveScale = if ($naturalContentHeight -gt $availableContentHeight) {
        [Math]::Max(0.55, [Math]::Min(1.0, $availableContentHeight / $naturalContentHeight))
    } else {
        1.0
    }

    if ($adaptiveScale -lt 0.995) {
        $headerPanel = $window.FindName("HeaderPanel")
        $headerIcon = $window.FindName("HeaderIcon")
        $textEntryLabel = $window.FindName("TextEntryLabel")

        $headerPanel.Margin = [Windows.Thickness]::new(0, 0, 0, [Math]::Max(8, 12 * $adaptiveScale))
        $titleBlock.FontSize = 23 * $adaptiveScale
        $closeButton.Width = [Math]::Max(28, 32 * $adaptiveScale)
        $closeButton.Height = [Math]::Max(28, 32 * $adaptiveScale)
        $closeButton.FontSize = [Math]::Max(16, 20 * $adaptiveScale)

        $messageBlock.FontSize = 14 * $adaptiveScale
        $messageBlock.LineHeight = [Math]::Max(16, 20 * $adaptiveScale)
        $messageBlock.Margin = [Windows.Thickness]::new(0, 0, 0, [Math]::Max(8, 12 * $adaptiveScale))
        $optionsPanel.Margin = [Windows.Thickness]::new(0, 0, 0, [Math]::Max(8, 10 * $adaptiveScale))

        $optionTitleFontSize = if ($compactLayout) { 15 } else { 16 }
        $optionDetailFontSize = if ($compactLayout) { 11.5 } else { 12 }

        foreach ($view in $optionViews) {
            $view.Button.MinHeight = [Math]::Max(52, $view.Button.MinHeight * $adaptiveScale)
            $view.Button.Margin = [Windows.Thickness]::new(0, 0, 0, [Math]::Max(6, 8 * $adaptiveScale))
            $view.Grid.ColumnDefinitions[0].Width = [Windows.GridLength]::new(34)
            $view.Grid.ColumnDefinitions[2].Width = [Windows.GridLength]::new(34)

            $view.RadioRing.Width = 24
            $view.RadioRing.Height = 24
            $view.RadioRing.CornerRadius = [Windows.CornerRadius]::new(12)
            $view.RadioRing.BorderThickness = [Windows.Thickness]::new(1.5)
            $view.RadioDot.Width = 10
            $view.RadioDot.Height = 10
            if ($null -ne $view.RadioDot.Effect) {
                $view.RadioDot.Effect.BlurRadius = 10
            }

            $view.Title.FontSize = $optionTitleFontSize * $adaptiveScale
            $view.Detail.FontSize = $optionDetailFontSize * $adaptiveScale
            $view.Detail.Margin = [Windows.Thickness]::new(0, [Math]::Max(2, 4 * $adaptiveScale), 0, 0)

            $view.CheckFrame.Width = 28
            $view.CheckFrame.Height = 28
            $view.CheckFrame.CornerRadius = [Windows.CornerRadius]::new(14)
            $view.CheckFrame.Padding = [Windows.Thickness]::new(1)
            $view.CheckInner.CornerRadius = [Windows.CornerRadius]::new(13)
            $view.CheckMark.FontSize = [Math]::Max(12, 16 * $adaptiveScale)
        }

        $textEntryPanel.Margin = [Windows.Thickness]::new(0, 0, 0, [Math]::Max(8, 12 * $adaptiveScale))
        $textEntryLabel.FontSize = [Math]::Max(11, 14 * $adaptiveScale)
        $textEntryLabel.Margin = [Windows.Thickness]::new(2, 0, 0, [Math]::Max(4, 8 * $adaptiveScale))
        $textBox.FontSize = [Math]::Max(12, 15 * $adaptiveScale)
        $textBox.MinHeight = 58
        $textBox.MaxHeight = 100
        $textBox.Padding = [Windows.Thickness]::new(10, 8, 10, 8)

        foreach ($actionButton in @($submitButton, $window.FindName("CancelButton"))) {
            $actionButton.FontSize = [Math]::Max(12, 15 * $adaptiveScale)
            $actionButton.MinWidth = 88
            $actionButton.Height = 32
        }
        $submitButton.Margin = [Windows.Thickness]::new(0, 0, 10, 0)
    }

    $cancelButton = $window.FindName("CancelButton")
    $cancelButton.Add_Click({
        $script:CodexPromptResult = [ordered]@{
            status = "cancelled"
        }
        $window.DialogResult = $false
    })

    $closeButton = $window.FindName("CloseButton")
    $closeButton.Add_Click({
        $script:CodexPromptResult = [ordered]@{
            status = "cancelled"
        }
        $window.DialogResult = $false
    })

    $window.Add_ContentRendered({
        Set-CodexPopupNativePosition -Window $window
        $window.Activate() | Out-Null
        if ($AllowText) {
            $textBox.Focus() | Out-Null
            $textBox.SelectAll()
        } elseif ($optionViews.Count -gt 0) {
            $optionViews[0].Button.Focus() | Out-Null
        }
    })

    $window.ShowDialog() | Out-Null

    if ($null -eq $script:CodexPromptResult) {
        $script:CodexPromptResult = [ordered]@{
            status = "cancelled"
        }
    }

    $script:CodexPromptResult | ConvertTo-Json -Compress

    if ($script:CodexPromptResult.status -eq "cancelled") {
        exit 2
    }
}

switch ($Mode) {
    "Attention" {
        Play-CodexSound -Kind Attention
    }
    "Prompt" {
        Show-CodexPrompt
    }
    "Checklist" {
        Show-CodexPrompt -MultiSelect
    }
    "Complete" {
        Invoke-CompleteAlert
    }
    "SoundPicker" {
        Show-CodexSoundPicker
    }
}

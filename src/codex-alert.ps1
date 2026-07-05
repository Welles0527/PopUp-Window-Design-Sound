[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Attention", "Prompt", "Complete", "SoundPicker")]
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

function Play-WavFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [switch]$Asynchronous
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Sound file not found: $Path"
    }

    Add-Type -AssemblyName System.Windows.Forms

    if ($Asynchronous) {
        if ($null -ne $script:PreviewSoundPlayer) {
            $script:PreviewSoundPlayer.Stop()
            $script:PreviewSoundPlayer.Dispose()
        }

        $script:PreviewSoundPlayer = [System.Media.SoundPlayer]::new($Path)
        $script:PreviewSoundPlayer.Load()
        $script:PreviewSoundPlayer.Play()
        return
    }

    $player = [System.Media.SoundPlayer]::new($Path)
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
            Play-WavFile -Path ([string]$settings.path)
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
    AllowsTransparency="True"
    Background="Transparent"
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

    <Grid Background="#D9080A0F">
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
    $workArea = [Windows.SystemParameters]::WorkArea
    $window.Left = $workArea.Left
    $window.Top = $workArea.Top
    $window.Width = $workArea.Width
    $window.Height = $workArea.Height

    $frame = $window.FindName("Frame")
    $compactLayout = $workArea.Width -lt 600
    $frame.Width = if ($compactLayout) {
        [Math]::Max(320, $workArea.Width - 28)
    } else {
        [Math]::Min(840, $workArea.Width - 48)
    }
    $frame.Height = [Math]::Max(360, [Math]::Min(760, $workArea.Height - 48))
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
            Play-WavFile -Path $presets[$selectedIndex].path -Asynchronous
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
        }
        $settingsDocument = [ordered]@{
            version = 2
            attention = $settings
            complete = $completeSettings
        }
        $settingsDocument | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:SoundSettingsPath -Encoding UTF8
        Play-WavFile -Path $selectedPreset.path -Asynchronous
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

function Get-ComputerUseNotifier {
    $runtimeRoot = Join-Path $env:LOCALAPPDATA "OpenAI\Codex\runtimes\cua_node"
    if (-not (Test-Path -LiteralPath $runtimeRoot -PathType Container)) {
        return $null
    }

    $relativePath = "bin\node_modules\@oai\sky\bin\windows\codex-computer-use.exe"
    $runtimeDirectories = Get-ChildItem -LiteralPath $runtimeRoot -Directory -ErrorAction SilentlyContinue |
        Sort-Object -Property LastWriteTimeUtc -Descending

    foreach ($runtimeDirectory in $runtimeDirectories) {
        $candidate = Join-Path $runtimeDirectory.FullName $relativePath
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    return $null
}

function Invoke-CompleteAlert {
    Play-CodexSound -Kind Complete

    $notifier = Get-ComputerUseNotifier
    if ($null -eq $notifier) {
        return
    }

    $payload = if ($RemainingArguments.Count -gt 0) {
        $RemainingArguments -join " "
    } else {
        ""
    }

    if ([string]::IsNullOrWhiteSpace($payload)) {
        return
    }

    try {
        & $notifier "turn-ended" $payload 2>&1 | Out-Null

        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Codex completion sound played, but the existing desktop notifier returned exit code $LASTEXITCODE."
        }
    } catch {
        Write-Warning "Codex completion sound played, but the existing desktop notifier could not be forwarded: $($_.Exception.Message)"
    }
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
            <GradientStop Color="#B45CFF" Offset="0" />
            <GradientStop Color="#4BA3FF" Offset="0.22" />
            <GradientStop Color="#32E6D1" Offset="0.43" />
            <GradientStop Color="#9BFF6A" Offset="0.62" />
            <GradientStop Color="#FFD76A" Offset="0.81" />
            <GradientStop Color="#FF9B6A" Offset="1" />
        </LinearGradientBrush>

        <Style x:Key="OptionButtonStyle" TargetType="{x:Type Button}">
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
                            CornerRadius="18"
                            SnapsToDevicePixels="True">
                            <ContentPresenter
                                Margin="22,15"
                                HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                VerticalAlignment="{TemplateBinding VerticalContentAlignment}" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Card" Property="Background" Value="#1A182132" />
                                <Setter TargetName="Card" Property="BorderBrush" Value="#667E8EA8" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Card" Property="Opacity" Value="0.86" />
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
            <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI" />
            <Setter Property="FontSize" Value="16" />
            <Setter Property="FontWeight" Value="SemiBold" />
            <Setter Property="MinWidth" Value="132" />
            <Setter Property="Height" Value="52" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="FocusVisualStyle" Value="{x:Null}" />
            <Setter Property="RenderTransformOrigin" Value="0.5,0.5" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="{x:Type Button}">
                        <Border
                            x:Name="GlowFrame"
                            Background="{StaticResource Spectrum}"
                            CornerRadius="16"
                            Padding="1.5">
                            <Border x:Name="Inner" Background="#F20A0D14" CornerRadius="14.5">
                                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                            </Border>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Inner" Property="Background" Value="#FF151B29" />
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

        <Style x:Key="InputStyle" TargetType="{x:Type TextBox}">
            <Setter Property="Background" Value="#D90B0F18" />
            <Setter Property="Foreground" Value="#F4F6FC" />
            <Setter Property="CaretBrush" Value="#6BCBFF" />
            <Setter Property="BorderBrush" Value="#40506A" />
            <Setter Property="BorderThickness" Value="1.5" />
            <Setter Property="FontFamily" Value="Segoe UI Variable Text, Segoe UI" />
            <Setter Property="FontSize" Value="15" />
            <Setter Property="Padding" Value="14,12" />
            <Setter Property="SelectionBrush" Value="#754BA3FF" />
        </Style>
    </Window.Resources>

    <Grid x:Name="Overlay" Background="#D9080A0F">
        <Ellipse
            Width="760"
            Height="420"
            Margin="-520,-360,0,0"
            HorizontalAlignment="Center"
            VerticalAlignment="Center"
            IsHitTestVisible="False">
            <Ellipse.Fill>
                <RadialGradientBrush>
                    <GradientStop Color="#274BA3FF" Offset="0" />
                    <GradientStop Color="#004BA3FF" Offset="1" />
                </RadialGradientBrush>
            </Ellipse.Fill>
        </Ellipse>
        <Ellipse
            Width="620"
            Height="360"
            Margin="520,380,0,0"
            HorizontalAlignment="Center"
            VerticalAlignment="Center"
            IsHitTestVisible="False">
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
            <Border x:Name="ModalBody" Background="#FD07080C" CornerRadius="28" Padding="36,32,36,30">
                <ScrollViewer
                    x:Name="ContentScroller"
                    HorizontalScrollBarVisibility="Disabled"
                    VerticalScrollBarVisibility="Auto"
                    CanContentScroll="False">
                    <StackPanel>
                        <Grid Margin="0,0,0,26">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="72" />
                                <ColumnDefinition Width="*" />
                                <ColumnDefinition Width="48" />
                            </Grid.ColumnDefinitions>

                            <Border
                                Width="62"
                                Height="62"
                                HorizontalAlignment="Left"
                                VerticalAlignment="Center"
                                Background="{StaticResource Spectrum}"
                                CornerRadius="31"
                                Padding="1.5">
                                <Border Background="#FF0A0C13" CornerRadius="29.5">
                                    <TextBlock
                                        Text="&#x25B6;"
                                        Margin="3,0,0,0"
                                        HorizontalAlignment="Center"
                                        VerticalAlignment="Center"
                                        Foreground="#A9C7FF"
                                        FontFamily="Segoe UI Symbol"
                                        FontSize="25" />
                                </Border>
                            </Border>

                            <TextBlock
                                x:Name="TitleBlock"
                                Grid.Column="1"
                                VerticalAlignment="Center"
                                Foreground="#FFF9FC"
                                FontFamily="Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI"
                                FontSize="34"
                                FontWeight="Bold"
                                TextTrimming="CharacterEllipsis" />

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
                            Margin="0,0,0,24"
                            Foreground="#D7D7DF"
                            FontFamily="Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI"
                            FontSize="18"
                            LineHeight="28"
                            TextWrapping="Wrap" />

                        <StackPanel x:Name="OptionsPanel" Margin="0,0,0,16" />

                        <StackPanel x:Name="TextEntryPanel" Margin="0,0,0,18" Visibility="Collapsed">
                            <TextBlock
                                Text="自定义回复"
                                Margin="2,0,0,8"
                                Foreground="#D7D7DF"
                                FontFamily="Microsoft YaHei UI, Segoe UI"
                                FontSize="14"
                                FontWeight="SemiBold" />
                            <TextBox
                                x:Name="ResponseTextBox"
                                MinHeight="92"
                                MaxHeight="190"
                                AcceptsReturn="True"
                                TextWrapping="Wrap"
                                VerticalScrollBarVisibility="Auto"
                                Style="{StaticResource InputStyle}" />
                        </StackPanel>

                        <StackPanel HorizontalAlignment="Right" Orientation="Horizontal">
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
                </ScrollViewer>
            </Border>
        </Border>
    </Grid>
</Window>
'@

    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $window.Title = $Title

    $workArea = [Windows.SystemParameters]::WorkArea
    $window.Left = $workArea.Left
    $window.Top = $workArea.Top
    $window.Width = $workArea.Width
    $window.Height = $workArea.Height

    $frame = $window.FindName("Frame")
    $contentScroller = $window.FindName("ContentScroller")
    $compactLayout = $workArea.Width -lt 600
    $frame.Width = if ($compactLayout) {
        [Math]::Max(320, $workArea.Width - 28)
    } else {
        [Math]::Min(780, $workArea.Width - 48)
    }
    $frame.MaxHeight = [Math]::Max(300, $workArea.Height - 48)
    $contentScroller.MaxHeight = [Math]::Max(250, $workArea.Height - 112)

    $titleBlock = $window.FindName("TitleBlock")
    $titleBlock.Text = $Title
    $messageBlock = $window.FindName("MessageBlock")
    $messageBlock.Text = $Message
    if ($compactLayout) {
        $window.FindName("ModalBody").Padding = [Windows.Thickness]::new(22, 24, 22, 22)
        $titleBlock.FontSize = 27
        $messageBlock.FontSize = 16
        $messageBlock.LineHeight = 24
    }

    $script:CodexPromptResult = $null
    $spectrumBrush = $window.Resources["Spectrum"]
    $optionViews = [System.Collections.Generic.List[object]]::new()
    $optionsPanel = $window.FindName("OptionsPanel")

    if ($promptOptions.Count -gt 0) {
        for ($index = 0; $index -lt $promptOptions.Count; $index++) {
            $button = [Windows.Controls.Button]::new()
            $button.Tag = $index
            $button.MinHeight = if ($compactLayout) { 82 } else { 94 }
            $button.Margin = [Windows.Thickness]::new(0, 0, 0, 10)
            $button.Style = $window.Resources["OptionButtonStyle"]

            $optionGrid = [Windows.Controls.Grid]::new()
            $radioColumn = [Windows.Controls.ColumnDefinition]::new()
            $radioColumn.Width = [Windows.GridLength]::new(40)
            $textColumn = [Windows.Controls.ColumnDefinition]::new()
            $textColumn.Width = [Windows.GridLength]::new(1, [Windows.GridUnitType]::Star)
            $checkColumn = [Windows.Controls.ColumnDefinition]::new()
            $checkColumn.Width = [Windows.GridLength]::new(42)
            $optionGrid.ColumnDefinitions.Add($radioColumn)
            $optionGrid.ColumnDefinitions.Add($textColumn)
            $optionGrid.ColumnDefinitions.Add($checkColumn)

            $radioRing = [Windows.Controls.Border]::new()
            $radioRing.Width = 28
            $radioRing.Height = 28
            $radioRing.CornerRadius = [Windows.CornerRadius]::new(14)
            $radioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#526079")
            $radioRing.BorderThickness = [Windows.Thickness]::new(2)
            $radioRing.HorizontalAlignment = [Windows.HorizontalAlignment]::Left
            $radioRing.VerticalAlignment = [Windows.VerticalAlignment]::Center

            $radioDot = [Windows.Shapes.Ellipse]::new()
            $radioDot.Width = 12
            $radioDot.Height = 12
            $radioDot.Fill = $spectrumBrush
            $radioDot.Effect = [Windows.Media.Effects.DropShadowEffect]::new()
            $radioDot.Effect.Color = [Windows.Media.ColorConverter]::ConvertFromString("#6B6DFF")
            $radioDot.Effect.BlurRadius = 12
            $radioDot.Effect.ShadowDepth = 0
            $radioDot.Effect.Opacity = 0.72
            $radioRing.Child = $radioDot
            [Windows.Controls.Grid]::SetColumn($radioRing, 0)
            $optionGrid.Children.Add($radioRing) | Out-Null

            $textPanel = [Windows.Controls.StackPanel]::new()
            $textPanel.VerticalAlignment = [Windows.VerticalAlignment]::Center
            [Windows.Controls.Grid]::SetColumn($textPanel, 1)

            $optionTitle = [Windows.Controls.TextBlock]::new()
            $optionTitle.Text = $promptOptions[$index]
            $optionTitle.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#FFF9FC")
            $optionTitle.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Variable Display, Microsoft YaHei UI, Segoe UI")
            $optionTitle.FontSize = if ($compactLayout) { 16 } else { 19 }
            $optionTitle.FontWeight = [Windows.FontWeights]::SemiBold
            $optionTitle.TextWrapping = [Windows.TextWrapping]::Wrap
            $textPanel.Children.Add($optionTitle) | Out-Null

            $optionDetail = [Windows.Controls.TextBlock]::new()
            $optionDetail.Text = if ($index -eq 0) { "推荐选项 · 点击后继续" } else { "点击选择此项并继续" }
            $optionDetail.Margin = [Windows.Thickness]::new(0, 4, 0, 0)
            $optionDetail.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#A9ABB8")
            $optionDetail.FontFamily = [Windows.Media.FontFamily]::new("Microsoft YaHei UI, Segoe UI")
            $optionDetail.FontSize = if ($compactLayout) { 12 } else { 13.5 }
            $optionDetail.TextWrapping = [Windows.TextWrapping]::Wrap
            $textPanel.Children.Add($optionDetail) | Out-Null
            $optionGrid.Children.Add($textPanel) | Out-Null

            $checkFrame = [Windows.Controls.Border]::new()
            $checkFrame.Width = 34
            $checkFrame.Height = 34
            $checkFrame.CornerRadius = [Windows.CornerRadius]::new(17)
            $checkFrame.Padding = [Windows.Thickness]::new(1.5)
            $checkFrame.Background = $spectrumBrush
            $checkFrame.HorizontalAlignment = [Windows.HorizontalAlignment]::Right
            $checkFrame.VerticalAlignment = [Windows.VerticalAlignment]::Center
            [Windows.Controls.Grid]::SetColumn($checkFrame, 2)

            $checkInner = [Windows.Controls.Border]::new()
            $checkInner.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#FF0A0D15")
            $checkInner.CornerRadius = [Windows.CornerRadius]::new(15.5)
            $checkMark = [Windows.Controls.TextBlock]::new()
            $checkMark.Text = [char]0x2713
            $checkMark.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
            $checkMark.VerticalAlignment = [Windows.VerticalAlignment]::Center
            $checkMark.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString("#F3EAFF")
            $checkMark.FontFamily = [Windows.Media.FontFamily]::new("Segoe UI Symbol")
            $checkMark.FontSize = 20
            $checkMark.FontWeight = [Windows.FontWeights]::Bold
            $checkInner.Child = $checkMark
            $checkFrame.Child = $checkInner
            $optionGrid.Children.Add($checkFrame) | Out-Null

            $button.Content = $optionGrid
            $optionView = [pscustomobject]@{
                Button = $button
                RadioRing = $radioRing
                RadioDot = $radioDot
                CheckFrame = $checkFrame
            }
            $optionViews.Add($optionView)

            if ($index -eq 0) {
                $button.BorderBrush = $spectrumBrush
                $button.BorderThickness = [Windows.Thickness]::new(2)
                $button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#18141B28")
                $radioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#806BFF")
            } else {
                $radioDot.Visibility = [Windows.Visibility]::Collapsed
                $checkFrame.Visibility = [Windows.Visibility]::Hidden
            }

            $button.Add_PreviewMouseLeftButtonDown({
                $selectedIndex = [int]$this.Tag
                for ($viewIndex = 0; $viewIndex -lt $optionViews.Count; $viewIndex++) {
                    $view = $optionViews[$viewIndex]
                    if ($viewIndex -eq $selectedIndex) {
                        $view.Button.BorderBrush = $spectrumBrush
                        $view.Button.BorderThickness = [Windows.Thickness]::new(2)
                        $view.Button.Background = [Windows.Media.BrushConverter]::new().ConvertFromString("#18141B28")
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#806BFF")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Visible
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Visible
                    } else {
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderBrushProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BorderThicknessProperty)
                        $view.Button.ClearValue([Windows.Controls.Control]::BackgroundProperty)
                        $view.RadioRing.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString("#526079")
                        $view.RadioDot.Visibility = [Windows.Visibility]::Collapsed
                        $view.CheckFrame.Visibility = [Windows.Visibility]::Hidden
                    }
                }
            })
            $button.Add_Click({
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
        $submitButton.Visibility = [Windows.Visibility]::Visible
        $textBox.Text = $DefaultText
        $submitButton.IsDefault = $true
        $submitButton.Add_Click({
            $script:CodexPromptResult = [ordered]@{
                status = "submitted"
                value = $textBox.Text
            }
            $window.DialogResult = $true
        })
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
    "Complete" {
        Invoke-CompleteAlert
    }
    "SoundPicker" {
        Show-CodexSoundPicker
    }
}

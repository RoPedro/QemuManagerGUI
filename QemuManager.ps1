# QemuManager.ps1 - WPF front-end for qvm (QEMU + WHPX) with a hand-made Windows 11 (Fluent) look.
# Run with: powershell -STA -File QemuManager.ps1
# Only .NET Framework / Windows components: WPF, a few DWM/shell calls compiled at first run (cached), no external DLLs.
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Drawing
. (Join-Path $PSScriptRoot 'qvm-core.ps1')

$AppTitle    = 'QEMU VM Manager'
$Sep         = '  ' + [char]0xB7 + '  '   # middle dot separator (kept out of the source: PowerShell 5.1 reads BOM-less files as ANSI)
$TotalMemMB  = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$LogicalCpus = [Environment]::ProcessorCount

# ---------------------------------------------------------------- native helpers (Mica, dark title bar, folder picker)
# Compiled once with the .NET Framework's own C# compiler and cached per user; the file name carries a hash of the source.
$NativeSource = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
namespace Qvm {
public static class Dwm {
    [StructLayout(LayoutKind.Sequential)] struct MARGINS { public int l, r, t, b; }
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
    [DllImport("dwmapi.dll")] static extern int DwmExtendFrameIntoClientArea(IntPtr h, ref MARGINS m);
    public static void SetDark(IntPtr h, bool dark) { int v = dark ? 1 : 0; DwmSetWindowAttribute(h, 20, ref v, 4); }
    // Mica backdrop (Windows 11 22H2+). Returns false when unsupported, so the caller keeps a solid background.
    public static bool TryMica(IntPtr h, bool dark) {
        SetDark(h, dark);
        if (Environment.OSVersion.Version.Build < 22621) return false;
        int type = 2;   // DWMSBT_MAINWINDOW
        if (DwmSetWindowAttribute(h, 38, ref type, 4) != 0) return false;
        MARGINS m = new MARGINS { l = -1, r = -1, t = -1, b = -1 };
        DwmExtendFrameIntoClientArea(h, ref m);
        return true;
    }
}
[ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IShellItem {
    void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
    void GetParent(out IShellItem ppsi);
    void GetDisplayName(uint sigdn, [MarshalAs(UnmanagedType.LPWStr)] out string name);
    void GetAttributes(uint mask, out uint attrs);
    void Compare(IShellItem psi, uint hint, out int order);
}
[ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IFileDialog {
    [PreserveSig] int Show(IntPtr parent);
    void SetFileTypes(uint c, IntPtr specs);
    void SetFileTypeIndex(uint i);
    void GetFileTypeIndex(out uint i);
    void Advise(IntPtr sink, out uint cookie);
    void Unadvise(uint cookie);
    void SetOptions(uint fos);
    void GetOptions(out uint fos);
    void SetDefaultFolder(IShellItem psi);
    void SetFolder(IShellItem psi);
    void GetFolder(out IShellItem psi);
    void GetCurrentSelection(out IShellItem psi);
    void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string name);
    void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string title);
    void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string text);
    void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string label);
    void GetResult(out IShellItem psi);
}
[ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")] class FileOpenDialogCoClass { }
// The modern (Explorer-style) folder picker; WPF on .NET Framework has none.
public static class FolderPicker {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, out IShellItem item);
    public static string Pick(IntPtr owner, string title, string start) {
        IFileDialog dlg = (IFileDialog)new FileOpenDialogCoClass();
        uint o; dlg.GetOptions(out o);
        dlg.SetOptions(o | 0x20 | 0x40);   // FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM
        if (!string.IsNullOrEmpty(title)) dlg.SetTitle(title);
        if (!string.IsNullOrEmpty(start) && Directory.Exists(start)) {
            try { IShellItem si; SHCreateItemFromParsingName(start, IntPtr.Zero, typeof(IShellItem).GUID, out si); dlg.SetFolder(si); } catch { }
        }
        if (dlg.Show(owner) != 0) return null;
        IShellItem r; dlg.GetResult(out r);
        string path; r.GetDisplayName(0x80058000, out path);   // SIGDN_FILESYSPATH
        return path;
    }
}
}
'@
function Import-QvmNative {
    if ('Qvm.Dwm' -as [type]) { return }
    $sha = [Security.Cryptography.SHA1]::Create()
    $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($NativeSource))) -replace '-', '').Substring(0, 12)
    $dll = Join-Path $script:QvmDataDir "qvm-native-$hash.dll"
    try {
        if (-not (Test-Path $dll)) {
            if (-not (Test-Path $script:QvmDataDir)) { New-Item -ItemType Directory $script:QvmDataDir | Out-Null }
            Get-ChildItem $script:QvmDataDir -Filter 'qvm-native-*.dll' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            Add-Type -TypeDefinition $NativeSource -OutputAssembly $dll -OutputType Library
        }
        if (-not ('Qvm.Dwm' -as [type])) { Add-Type -Path $dll }
    } catch {
        if (-not ('Qvm.Dwm' -as [type])) { Add-Type -TypeDefinition $NativeSource }   # in memory if the cache folder isn't writable
    }
}
Import-QvmNative

# ---------------------------------------------------------------- theme: system light/dark mode + accent color
$IsDark = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction SilentlyContinue).AppsUseLightTheme -eq 0
$palette = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Accent' -Name AccentPalette -ErrorAction SilentlyContinue).AccentPalette
function Get-PaletteColor([int]$i, [string]$fallback) {
    if ($palette -and $palette.Length -ge 32) { '#{0:X2}{1:X2}{2:X2}' -f $palette[$i * 4], $palette[$i * 4 + 1], $palette[$i * 4 + 2] } else { $fallback }
}
# Windows 11 uses the lighter accent shades on dark backgrounds and the darker ones on light backgrounds
$Accent     = if ($IsDark) { Get-PaletteColor 1 '#4CC2FF' } else { Get-PaletteColor 4 '#005FB8' }
$AccentText = if ($IsDark) { Get-PaletteColor 0 '#99EBFF' } else { Get-PaletteColor 5 '#003E92' }

# Type ramp. 1.0 = the size the old WinForms UI used (Segoe UI 9 pt = 12 px body text); the default is 125% (15 px).
# Override with "fontScale" in settings.json (e.g. 1.0 or 1.5). Window and dialog sizes follow it.
$FontScale = 1.25
try { $fs = [double](Get-QvmSettings).fontScale; if ($fs -ge 0.75 -and $fs -le 2.5) { $FontScale = $fs } } catch { }
$FontBody  = [math]::Round(12 * $FontScale, 1)
$Sizes = @{
    FontCaption = [math]::Round($FontBody * 12 / 14, 1); FontBody = $FontBody; FontBodyLarge = [math]::Round($FontBody * 18 / 14, 1)
    FontSubtitle = [math]::Round($FontBody * 20 / 14, 1); FontTitle = [math]::Round($FontBody * 28 / 14, 1)
    FontIcon = [math]::Round($FontBody * 16 / 14, 1); FontIconLarge = [math]::Round($FontBody * 48 / 14, 1)
    ControlHeight = [math]::Round($FontBody * 32 / 14)
}

# Fluent (WinUI 3) color tokens, dark / light
$C = @{
    TextPrimary = @('#FFFFFFFF', '#E4000000'); TextSecondary = @('#C5FFFFFF', '#9E000000'); TextTertiary = @('#87FFFFFF', '#72000000')
    TextDisabled = @('#5DFFFFFF', '#5C000000')
    ControlFill = @('#0FFFFFFF', '#B3FFFFFF'); ControlFillHover = @('#15FFFFFF', '#80F9F9F9'); ControlFillPressed = @('#08FFFFFF', '#4DF9F9F9')
    ControlFillDisabled = @('#0BFFFFFF', '#4DF9F9F9'); InputFillFocused = @('#B31E1E1E', '#FFFFFFFF')
    ControlStroke = @('#12FFFFFF', '#0F000000'); ControlStrokeSecondary = @('#18FFFFFF', '#29000000'); ControlStrongStroke = @('#8BFFFFFF', '#72000000')
    ControlAltFill = @('#19000000', '#06000000'); ControlAltFillHover = @('#0BFFFFFF', '#0F000000')
    SubtleFillHover = @('#0FFFFFFF', '#09000000'); SubtleFillPressed = @('#0AFFFFFF', '#06000000')
    CardBg = @('#0DFFFFFF', '#B3FFFFFF'); CardStroke = @('#19000000', '#0F000000')
    LayerBg = @('#4C3A3A3A', '#80FFFFFF'); LayerStroke = @('#19000000', '#0F000000')
    SolidBg = @('#FF202020', '#FFF3F3F3'); FooterBg = @('#33000000', '#0A000000'); Divider = @('#15FFFFFF', '#0F000000')
    FlyoutBg = @('#FF2C2C2C', '#FFF9F9F9'); FlyoutStroke = @('#33000000', '#0F000000')
    FocusStroke = @('#FFFFFFFF', '#E4000000')
    AccentDisabled = @('#28FFFFFF', '#37000000'); AccentStrokeSecondary = @('#23000000', '#66000000'); AccentStroke = @('#14FFFFFF', '#14FFFFFF')
    TextOnAccent = @('#FF000000', '#FFFFFFFF'); TextOnAccentSecondary = @('#80000000', '#B3FFFFFF'); TextOnAccentDisabled = @('#87FFFFFF', '#FFFFFFFF')
    Success = @('#FF6CCB5F', '#FF0F7B0F'); SuccessBg = @('#FF393D1B', '#FFDFF6DD')
    Caution = @('#FFFCE100', '#FF9D5D00'); CautionBg = @('#FF433519', '#FFFFF4CE')
    Critical = @('#FFFF99A4', '#FFC42B1C'); CriticalBg = @('#FF442726', '#FFFDE7E9')
    Neutral = @('#87FFFFFF', '#72000000'); NeutralBg = @('#0FFFFFFF', '#09000000')
}

$ThemeXaml = @'
<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                    xmlns:sys="clr-namespace:System;assembly=mscorlib">
  <FontFamily x:Key="TextFont">Segoe UI Variable Text, Segoe UI</FontFamily>
  <FontFamily x:Key="DisplayFont">Segoe UI Variable Display, Segoe UI</FontFamily>
  <FontFamily x:Key="IconFont">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
  {{SIZES}}
  {{BRUSHES}}
  <SolidColorBrush x:Key="AccentFill" Color="{{Accent}}"/>
  <SolidColorBrush x:Key="AccentFillHover" Color="{{Accent}}" Opacity="0.9"/>
  <SolidColorBrush x:Key="AccentFillPressed" Color="{{Accent}}" Opacity="0.8"/>
  <SolidColorBrush x:Key="AccentTextFill" Color="{{AccentText}}"/>

  <!-- borders that are slightly darker at the bottom, as on WinUI 3 controls -->
  <LinearGradientBrush x:Key="ControlElevationBorder" MappingMode="Absolute" StartPoint="0,0" EndPoint="0,3">
    <LinearGradientBrush.RelativeTransform><ScaleTransform ScaleY="-1" CenterY="0.5"/></LinearGradientBrush.RelativeTransform>
    <GradientStop Offset="0.33" Color="{{ControlStrokeSecondary}}"/>
    <GradientStop Offset="1.0" Color="{{ControlStroke}}"/>
  </LinearGradientBrush>
  <LinearGradientBrush x:Key="AccentElevationBorder" MappingMode="Absolute" StartPoint="0,0" EndPoint="0,3">
    <LinearGradientBrush.RelativeTransform><ScaleTransform ScaleY="-1" CenterY="0.5"/></LinearGradientBrush.RelativeTransform>
    <GradientStop Offset="0.33" Color="{{AccentStrokeSecondary}}"/>
    <GradientStop Offset="1.0" Color="{{AccentStroke}}"/>
  </LinearGradientBrush>
  <LinearGradientBrush x:Key="TextControlElevationBorder" MappingMode="Absolute" StartPoint="0,0" EndPoint="0,2">
    <LinearGradientBrush.RelativeTransform><ScaleTransform ScaleY="-1" CenterY="0.5"/></LinearGradientBrush.RelativeTransform>
    <GradientStop Offset="0.5" Color="{{ControlStrongStroke}}"/>
    <GradientStop Offset="1.0" Color="{{ControlStroke}}"/>
  </LinearGradientBrush>

  <Style x:Key="FocusVisual">
    <Setter Property="Control.Template">
      <Setter.Value>
        <ControlTemplate>
          <Rectangle Margin="-3" RadiusX="7" RadiusY="7" Stroke="{DynamicResource FocusStroke}" StrokeThickness="2" SnapsToDevicePixels="True"/>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- text styles -->
  <Style x:Key="Caption" TargetType="TextBlock">
    <Setter Property="FontSize" Value="{DynamicResource FontCaption}"/>
    <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
    <Setter Property="TextWrapping" Value="Wrap"/>
  </Style>
  <Style x:Key="BodyStrong" TargetType="TextBlock">
    <Setter Property="FontWeight" Value="SemiBold"/>
  </Style>
  <Style x:Key="Subtitle" TargetType="TextBlock">
    <Setter Property="FontFamily" Value="{DynamicResource DisplayFont}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontSubtitle}"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
  </Style>
  <Style x:Key="Title" TargetType="TextBlock">
    <Setter Property="FontFamily" Value="{DynamicResource DisplayFont}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontTitle}"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
  </Style>
  <Style x:Key="SectionHeader" TargetType="TextBlock">
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Margin" Value="2,24,0,8"/>
  </Style>
  <Style x:Key="Icon" TargetType="TextBlock">
    <Setter Property="FontFamily" Value="{DynamicResource IconFont}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontIcon}"/>
    <Setter Property="VerticalAlignment" Value="Center"/>
  </Style>

  <Style x:Key="Card" TargetType="Border">
    <Setter Property="Background" Value="{DynamicResource CardBg}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource CardStroke}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="CornerRadius" Value="8"/>
    <Setter Property="SnapsToDevicePixels" Value="True"/>
  </Style>

  <!-- buttons: standard, accent, subtle -->
  <Style TargetType="Button">
    <Setter Property="FocusVisualStyle" Value="{StaticResource FocusVisual}"/>
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="Background" Value="{DynamicResource ControlFill}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource ControlElevationBorder}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="Padding" Value="12,4,12,5"/>
    <Setter Property="MinHeight" Value="{DynamicResource ControlHeight}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="HorizontalContentAlignment" Value="Center"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="SnapsToDevicePixels" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                  BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="4">
            <ContentPresenter Margin="{TemplateBinding Padding}" RecognizesAccessKey="True"
                              HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillHover}"/></Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillPressed}"/>
              <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource ControlStroke}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillDisabled}"/>
              <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource ControlStroke}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextDisabled}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="AccentButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="Foreground" Value="{DynamicResource TextOnAccent}"/>
    <Setter Property="Background" Value="{DynamicResource AccentFill}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource AccentElevationBorder}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                  BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="4">
            <ContentPresenter Margin="{TemplateBinding Padding}" RecognizesAccessKey="True"
                              HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource AccentFillHover}"/></Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource AccentFillPressed}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextOnAccentSecondary}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource AccentDisabled}"/>
              <Setter TargetName="Bd" Property="BorderBrush" Value="Transparent"/>
              <Setter Property="Foreground" Value="{DynamicResource TextOnAccentDisabled}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="SubtleButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderBrush" Value="Transparent"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="4">
            <ContentPresenter Margin="{TemplateBinding Padding}" RecognizesAccessKey="True"
                              HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/></Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillPressed}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="{DynamicResource TextDisabled}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- text box with the accent underline when focused -->
  <Style TargetType="TextBox">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="Background" Value="{DynamicResource ControlFill}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource TextControlElevationBorder}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="CaretBrush" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="SelectionBrush" Value="{DynamicResource AccentFill}"/>
    <Setter Property="Padding" Value="10,4,6,5"/>
    <Setter Property="MinHeight" Value="{DynamicResource ControlHeight}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="SnapsToDevicePixels" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="TextBox">
          <Grid>
            <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="4">
              <ScrollViewer x:Name="PART_ContentHost" Margin="0" Focusable="False"
                            VerticalAlignment="{TemplateBinding VerticalContentAlignment}"
                            HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/>
            </Border>
            <Border x:Name="FocusLine" Height="2" VerticalAlignment="Bottom" CornerRadius="0,0,4,4"
                    Background="{DynamicResource AccentFill}" Visibility="Collapsed"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillHover}"/></Trigger>
            <Trigger Property="IsKeyboardFocused" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource InputFillFocused}"/>
              <Setter TargetName="FocusLine" Property="Visibility" Value="Visible"/>
            </Trigger>
            <Trigger Property="IsReadOnly" Value="True"><Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/></Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillDisabled}"/>
              <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource ControlStroke}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextDisabled}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- combo box with a rounded flyout -->
  <Style TargetType="ComboBoxItem">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ComboBoxItem">
          <Grid Margin="4,1" Background="Transparent">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="4" Padding="12,6,12,7"><ContentPresenter/></Border>
            <Border x:Name="Pill" Width="3" Height="16" CornerRadius="1.5" Background="{DynamicResource AccentFill}"
                    HorizontalAlignment="Left" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/></Trigger>
            <Trigger Property="IsSelected" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/>
              <Setter TargetName="Pill" Property="Visibility" Value="Visible"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="ComboBox">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="Background" Value="{DynamicResource ControlFill}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource ControlElevationBorder}"/>
    <Setter Property="MinHeight" Value="{DynamicResource ControlHeight}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="FocusVisualStyle" Value="{StaticResource FocusVisual}"/>
    <Setter Property="MaxDropDownHeight" Value="420"/>
    <Setter Property="SnapsToDevicePixels" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ComboBox">
          <Grid>
            <ToggleButton x:Name="Toggle" Focusable="False" ClickMode="Press"
                          Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
              <ToggleButton.Template>
                <ControlTemplate TargetType="ToggleButton">
                  <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="4">
                    <TextBlock Text="&#xE70D;" FontFamily="{DynamicResource IconFont}" FontSize="{DynamicResource FontCaption}"
                               HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0" Foreground="{DynamicResource TextSecondary}"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillHover}"/></Trigger>
                    <Trigger Property="IsChecked" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource ControlFillPressed}"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </ToggleButton.Template>
            </ToggleButton>
            <ContentPresenter x:Name="Content" IsHitTestVisible="False" Margin="12,0,36,0" VerticalAlignment="Center" HorizontalAlignment="Left"
                              Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"/>
            <Popup x:Name="PART_Popup" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade"
                   HorizontalOffset="-8" VerticalOffset="-2" IsOpen="{TemplateBinding IsDropDownOpen}">
              <Border Margin="8,4,8,16" Background="{DynamicResource FlyoutBg}" BorderBrush="{DynamicResource FlyoutStroke}" BorderThickness="1" CornerRadius="8"
                      MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}" MaxHeight="{TemplateBinding MaxDropDownHeight}">
                <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="4" Direction="270" Opacity="0.28"/></Border.Effect>
                <ScrollViewer Margin="0,4"><ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/></ScrollViewer>
              </Border>
            </Popup>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsEnabled" Value="False">
              <Setter Property="Foreground" Value="{DynamicResource TextDisabled}"/>
              <Setter TargetName="Toggle" Property="Background" Value="{DynamicResource ControlFillDisabled}"/>
              <Setter TargetName="Toggle" Property="BorderBrush" Value="{DynamicResource ControlStroke}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- check box, and the same control drawn as a toggle switch -->
  <Style TargetType="CheckBox">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="FocusVisualStyle" Value="{StaticResource FocusVisual}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="CheckBox">
          <Grid Background="Transparent">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <Border x:Name="Box" Width="20" Height="20" CornerRadius="4" BorderThickness="1" VerticalAlignment="Center"
                    BorderBrush="{DynamicResource ControlStrongStroke}" Background="{DynamicResource ControlAltFill}">
              <TextBlock x:Name="Check" Text="&#xE73E;" FontFamily="{DynamicResource IconFont}" FontSize="12" Visibility="Collapsed"
                         Foreground="{DynamicResource TextOnAccent}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ContentPresenter Grid.Column="1" Margin="10,0,0,0" VerticalAlignment="Center"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="Background" Value="{DynamicResource ControlAltFillHover}"/></Trigger>
            <Trigger Property="IsChecked" Value="True">
              <Setter TargetName="Box" Property="Background" Value="{DynamicResource AccentFill}"/>
              <Setter TargetName="Box" Property="BorderBrush" Value="{DynamicResource AccentFill}"/>
              <Setter TargetName="Check" Property="Visibility" Value="Visible"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="ToggleSwitch" TargetType="CheckBox" BasedOn="{StaticResource {x:Type CheckBox}}">
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="CheckBox">
          <Grid Background="Transparent">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <Border x:Name="Track" Width="40" Height="20" CornerRadius="10" BorderThickness="1" VerticalAlignment="Center"
                    BorderBrush="{DynamicResource ControlStrongStroke}" Background="{DynamicResource ControlAltFill}">
              <Ellipse x:Name="Knob" Width="12" Height="12" Margin="4,0,0,0" HorizontalAlignment="Left" Fill="{DynamicResource TextSecondary}"/>
            </Border>
            <ContentPresenter Grid.Column="1" Margin="12,0,0,0" VerticalAlignment="Center"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Track" Property="Background" Value="{DynamicResource ControlAltFillHover}"/></Trigger>
            <Trigger Property="IsChecked" Value="True">
              <Setter TargetName="Track" Property="Background" Value="{DynamicResource AccentFill}"/>
              <Setter TargetName="Track" Property="BorderBrush" Value="{DynamicResource AccentFill}"/>
              <Setter TargetName="Knob" Property="Fill" Value="{DynamicResource TextOnAccent}"/>
              <Setter TargetName="Knob" Property="HorizontalAlignment" Value="Right"/>
              <Setter TargetName="Knob" Property="Margin" Value="0,0,4,0"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- list: rounded rows with the accent "pill" on the selected one (navigation-view look) -->
  <Style TargetType="ListBox">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderThickness" Value="0"/>
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ListBox">
          <ScrollViewer Focusable="False" Padding="{TemplateBinding Padding}"><ItemsPresenter/></ScrollViewer>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="ListBoxItem">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="FocusVisualStyle" Value="{StaticResource FocusVisual}"/>
    <Setter Property="Padding" Value="12,7,12,8"/>
    <Setter Property="Margin" Value="4,1"/>
    <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ListBoxItem">
          <Grid Background="Transparent">
            <Border x:Name="Bd" Background="Transparent" CornerRadius="4" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"/>
            </Border>
            <Border x:Name="Pill" Width="3" Height="16" CornerRadius="1.5" Background="{DynamicResource AccentFill}"
                    HorizontalAlignment="Left" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/></Trigger>
            <Trigger Property="IsSelected" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/>
              <Setter TargetName="Pill" Property="Visibility" Value="Visible"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- thin rounded scroll bars without arrows -->
  <Style x:Key="ScrollThumb" TargetType="Thumb">
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Thumb"><Border CornerRadius="3" Background="{DynamicResource TextTertiary}"/></ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="ScrollBar">
    <Setter Property="Width" Value="6"/>
    <Setter Property="MinWidth" Value="6"/>
    <Setter Property="Margin" Value="0,2,2,2"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ScrollBar">
          <Track x:Name="PART_Track" IsDirectionReversed="True"><Track.Thumb><Thumb Style="{StaticResource ScrollThumb}"/></Track.Thumb></Track>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
    <Style.Triggers>
      <Trigger Property="Orientation" Value="Horizontal">
        <Setter Property="Width" Value="Auto"/>
        <Setter Property="MinWidth" Value="0"/>
        <Setter Property="Height" Value="6"/>
        <Setter Property="Margin" Value="2,0,2,2"/>
        <Setter Property="Template">
          <Setter.Value>
            <ControlTemplate TargetType="ScrollBar">
              <Track x:Name="PART_Track"><Track.Thumb><Thumb Style="{StaticResource ScrollThumb}"/></Track.Thumb></Track>
            </ControlTemplate>
          </Setter.Value>
        </Setter>
      </Trigger>
    </Style.Triggers>
  </Style>

  <!-- tabs drawn as a Windows 11 selector bar (text + accent underline) -->
  <Style TargetType="TabControl">
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="TabControl">
          <Grid>
            <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
            <TabPanel IsItemsHost="True" Margin="20,0,20,0"/>
            <ContentPresenter Grid.Row="1" ContentSource="SelectedContent"/>
          </Grid>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="TabItem">
    <Setter Property="Foreground" Value="{DynamicResource TextSecondary}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontBody}"/>
    <Setter Property="FocusVisualStyle" Value="{StaticResource FocusVisual}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="TabItem">
          <Grid Margin="0,0,4,0" Background="Transparent">
            <Border x:Name="Bd" CornerRadius="4" Padding="12,6,12,10" Background="Transparent">
              <ContentPresenter ContentSource="Header" HorizontalAlignment="Center"/>
            </Border>
            <Border x:Name="Pill" Height="3" Width="16" CornerRadius="1.5" Background="{DynamicResource AccentFill}"
                    VerticalAlignment="Bottom" Margin="0,0,0,3" Visibility="Hidden"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{DynamicResource SubtleFillHover}"/>
              <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
            </Trigger>
            <Trigger Property="IsSelected" Value="True">
              <Setter TargetName="Pill" Property="Visibility" Value="Visible"/>
              <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
              <Setter Property="FontWeight" Value="SemiBold"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType="ToolTip">
    <Setter Property="Foreground" Value="{DynamicResource TextPrimary}"/>
    <Setter Property="FontSize" Value="{DynamicResource FontCaption}"/>
    <Setter Property="HasDropShadow" Value="False"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border Background="{DynamicResource FlyoutBg}" BorderBrush="{DynamicResource FlyoutStroke}" BorderThickness="1"
                  CornerRadius="4" Padding="9,6,9,8" MaxWidth="420">
            <ContentPresenter><ContentPresenter.Resources><Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style></ContentPresenter.Resources></ContentPresenter>
          </Border>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
</ResourceDictionary>
'@

function New-QvmTheme {
    $i = if ($IsDark) { 0 } else { 1 }
    $brushes = ($C.Keys | Sort-Object | ForEach-Object { "<SolidColorBrush x:Key=`"$_`" Color=`"$($C[$_][$i])`"/>" }) -join "`n  "
    $sizes = ($Sizes.Keys | Sort-Object | ForEach-Object { "<sys:Double x:Key=`"$_`">$($Sizes[$_])</sys:Double>" }) -join "`n  "
    $x = $ThemeXaml.Replace('{{BRUSHES}}', $brushes).Replace('{{SIZES}}', $sizes).Replace('{{Accent}}', $Accent).Replace('{{AccentText}}', $AccentText)
    foreach ($k in $C.Keys) { $x = $x.Replace("{{$k}}", $C[$k][$i]) }
    [Windows.Markup.XamlReader]::Parse($x)
}

if (-not [Windows.Application]::Current) { $null = New-Object Windows.Application }
$App = [Windows.Application]::Current
$App.ShutdownMode = 'OnExplicitShutdown'
$App.Resources = New-QvmTheme
function Res([string]$key) { $App.Resources[$key] }

$AppImage = $null
try {
    $icoFile = Join-Path $PSScriptRoot 'qemu.ico'
    if (Test-Path $icoFile) { $AppImage = [Windows.Media.Imaging.BitmapFrame]::Create([Uri]$icoFile) }
    else {
        $ico = [Drawing.Icon]::ExtractAssociatedIcon($QemuExeW)
        $AppImage = [Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon($ico.Handle, [Windows.Int32Rect]::Empty, [Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
    }
} catch { }

# ---------------------------------------------------------------- window and control helpers
function Get-Hwnd($w) { (New-Object Windows.Interop.WindowInteropHelper($w)).Handle }

# Fonts, colors and the Mica backdrop for any window (main window and dialogs)
function Initialize-FluentWindow([Windows.Window]$w) {
    $w.FontFamily = Res 'TextFont'; $w.FontSize = $FontBody; $w.Foreground = Res 'TextPrimary'
    $w.Background = Res 'SolidBg'
    [Windows.Media.TextOptions]::SetTextFormattingMode($w, 'Ideal')
    if ($AppImage) { $w.Icon = $AppImage }
    $w.Add_SourceInitialized({
        param($s, $e)
        $h = Get-Hwnd $s
        if ($env:QVM_NO_MICA -ne '1' -and [Qvm.Dwm]::TryMica($h, $IsDark)) {
            $s.Background = [Windows.Media.Brushes]::Transparent
            [Windows.Interop.HwndSource]::FromHwnd($h).CompositionTarget.BackgroundColor = [Windows.Media.Colors]::Transparent
        } else { [Qvm.Dwm]::SetDark($h, $IsDark) }
    })
}

function New-Text([string]$text, [string]$style = '', [switch]$Wrap) {
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text
    if ($style) { $t.Style = Res $style }
    if ($Wrap) { $t.TextWrapping = 'Wrap' }
    $t
}

function New-IconContent([string]$glyph, [string]$text) {
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
    if ($glyph) {
        $g = New-Text ([string][char][Convert]::ToInt32($glyph, 16)) 'Icon'
        if ($text) { $g.Margin = '0,0,8,0' }
        [void]$sp.Children.Add($g)
    }
    if ($text) { $t = New-Text $text; $t.VerticalAlignment = 'Center'; [void]$sp.Children.Add($t) }
    $sp
}

function New-Button([string]$text, [string]$glyph = '', [string]$style = '', [string]$tip = '') {
    $b = New-Object Windows.Controls.Button
    $b.Content = if ($glyph) { New-IconContent $glyph $text } else { $text }
    if ($style) { $b.Style = Res $style }
    if ($tip) { $b.ToolTip = $tip }
    $b
}

# XAML for a button with a Segoe Fluent Icons glyph (used in the main window markup)
function Get-ButtonXaml([string]$name, [string]$glyph, [string]$text, [string]$style = '', [string]$tip = '') {
    $st = if ($style) { " Style=`"{DynamicResource $style}`"" } else { '' }
    $tt = if ($tip) { " ToolTip=`"$([Security.SecurityElement]::Escape($tip))`"" } else { '' }
    "<Button x:Name=`"$name`"$st$tt Margin=`"0,0,8,8`"><StackPanel Orientation=`"Horizontal`">" +
    "<TextBlock Text=`"&#x$glyph;`" Style=`"{DynamicResource Icon}`" Margin=`"0,0,8,0`"/>" +
    "<TextBlock Text=`"$([Security.SecurityElement]::Escape($text))`" VerticalAlignment=`"Center`"/></StackPanel></Button>"
}

# Dialog window: content area on Mica, then a footer band with right-aligned buttons (ContentDialog layout)
function New-Dialog([string]$Title, [double]$Width, [double]$Height = 0, [switch]$Resizable) {
    $w = New-Object Windows.Window
    $wa = [Windows.SystemParameters]::WorkArea
    $w.Title = $Title; $w.Width = [math]::Min($Width, $wa.Width * 0.95); $w.ShowInTaskbar = $false
    if ($Height) { $w.Height = [math]::Min($Height, $wa.Height * 0.92) } else { $w.SizeToContent = 'Height'; $w.MaxHeight = $wa.Height * 0.92 }
    $w.ResizeMode = if ($Resizable) { 'CanResize' } else { 'NoResize' }
    $owner = $script:MainWindow
    if ($owner -and $owner.IsVisible) { $w.Owner = $owner; $w.WindowStartupLocation = 'CenterOwner' } else { $w.WindowStartupLocation = 'CenterScreen' }
    Initialize-FluentWindow $w
    $root = New-Object Windows.Controls.Grid
    [void]$root.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::new(1, 'Star') }))
    [void]$root.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto }))
    $footer = New-Object Windows.Controls.Border
    $footer.Background = Res 'FooterBg'; $footer.BorderBrush = Res 'Divider'; $footer.BorderThickness = '0,1,0,0'; $footer.Padding = '24,20,24,20'
    [Windows.Controls.Grid]::SetRow($footer, 1)
    $buttons = New-Object Windows.Controls.StackPanel; $buttons.Orientation = 'Horizontal'; $buttons.HorizontalAlignment = 'Right'
    $footer.Child = $buttons
    [void]$root.Children.Add($footer)
    $w.Content = $root
    [pscustomobject]@{ Window = $w; Root = $root; Footer = $footer; Buttons = $buttons }
}
function Set-DialogBody($dlg, $element) { [Windows.Controls.Grid]::SetRow($element, 0); [void]$dlg.Root.Children.Insert(0, $element) }
function Add-DialogButton($dlg, [string]$text, [switch]$Accent, [switch]$IsDefault, [switch]$IsCancel) {
    $b = New-Button $text '' $(if ($Accent) { 'AccentButton' } else { '' })
    $b.MinWidth = [math]::Round($FontBody * 9); $b.Margin = '8,0,0,0'
    $b.IsDefault = [bool]$IsDefault; $b.IsCancel = [bool]$IsCancel
    [void]$dlg.Buttons.Children.Add($b)
    $b
}

# Message box in the ContentDialog style. Returns $true when the primary button is pressed.
function Show-Msg([string]$Text, [string]$Title = $AppTitle, [string]$Primary = 'OK', [string]$Secondary = '', [string]$Detail = '', [switch]$Danger, [switch]$Wide) {
    $dlg = New-Dialog $Title ([math]::Round($FontBody * $(if ($Wide) { 64 } else { 40 })))
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = '24,20,24,24'
    $h = New-Text $Title 'Subtitle' -Wrap; $h.Margin = '0,0,0,12'; [void]$sp.Children.Add($h)
    [void]$sp.Children.Add((New-Text $Text -Wrap))
    if ($Detail) {
        $tb = New-Object Windows.Controls.TextBox
        $tb.Text = $Detail; $tb.IsReadOnly = $true; $tb.TextWrapping = 'Wrap'; $tb.Margin = '0,12,0,0'
        $tb.MaxHeight = if ($Wide) { [math]::Round([Windows.SystemParameters]::WorkArea.Height * 0.55) } else { 260 }
        $tb.FontFamily = 'Cascadia Mono, Consolas'; $tb.FontSize = $Sizes.FontCaption
        $tb.VerticalScrollBarVisibility = 'Auto'
        [void]$sp.Children.Add($tb)
    }
    Set-DialogBody $dlg $sp
    $script:msgResult = $false
    $p = Add-DialogButton $dlg $Primary -Accent:(-not $Danger) -IsDefault
    $p.Add_Click({ $script:msgResult = $true; $dlg.Window.Close() })
    if ($Secondary) { $s = Add-DialogButton $dlg $Secondary -IsCancel; $s.Add_Click({ $dlg.Window.Close() }) } else { $p.IsCancel = $true }
    [void]$dlg.Window.ShowDialog()
    $script:msgResult
}
function Show-Err($e) { [void](Show-Msg "$e" "Couldn't complete that") }
function Ask([string]$title, [string]$msg, [string]$yes = 'Yes', [string]$no = 'Cancel') { Show-Msg $msg $title $yes $no }

function Show-Input([string]$Title, [string]$Prompt, [string]$Default = '') {
    $dlg = New-Dialog $Title ([math]::Round($FontBody * 36))
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = '24,20,24,24'
    $h = New-Text $Title 'Subtitle'; $h.Margin = '0,0,0,12'; [void]$sp.Children.Add($h)
    $l = New-Text $Prompt -Wrap; $l.Margin = '0,0,0,8'; [void]$sp.Children.Add($l)
    $tb = New-Object Windows.Controls.TextBox; $tb.Text = $Default; [void]$sp.Children.Add($tb)
    Set-DialogBody $dlg $sp
    $script:inputResult = $null
    $ok = Add-DialogButton $dlg 'OK' -Accent -IsDefault
    $ok.Add_Click({ $script:inputResult = $tb.Text.Trim(); $dlg.Window.Close() })
    $cancel = Add-DialogButton $dlg 'Cancel' -IsCancel
    $cancel.Add_Click({ $dlg.Window.Close() })
    $dlg.Window.Add_ContentRendered({ $tb.Focus(); $tb.SelectAll() })
    [void]$dlg.Window.ShowDialog()
    $script:inputResult
}

function Select-File([string]$Filter, [string]$Start = '') {
    $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Filter = $Filter
    if ($Start -and (Test-Path (Split-Path $Start -Parent) -ErrorAction SilentlyContinue)) { $d.InitialDirectory = Split-Path $Start -Parent }
    if ($d.ShowDialog()) { $d.FileName } else { $null }
}
function Select-Folder([string]$Description, [string]$Start = '', $Owner = $null) {
    $o = if ($Owner) { $Owner } else { $script:MainWindow }
    $h = if ($o) { Get-Hwnd $o } else { [IntPtr]::Zero }
    [Qvm.FolderPicker]::Pick($h, $Description, $Start)
}

function Invoke-Busy([scriptblock]$sb) {
    [Windows.Input.Mouse]::OverrideCursor = [Windows.Input.Cursors]::Wait
    try { & $sb } finally { [Windows.Input.Mouse]::OverrideCursor = $null }
}

# InfoBar (warning / error / success strip with optional action button)
function New-InfoBar([string]$Text, [string]$Kind = 'Caution', $Button = $null) {
    $b = New-Object Windows.Controls.Border
    $b.Background = Res "${Kind}Bg"; $b.BorderBrush = Res 'CardStroke'; $b.BorderThickness = '1'; $b.CornerRadius = '4'; $b.Padding = '14,10,10,10'; $b.Margin = '0,0,0,10'
    $g = New-Object Windows.Controls.DockPanel
    $glyph = @{ Caution = 'E7BA'; Critical = 'EA39'; Success = 'E930'; Neutral = 'E946' }[$Kind]
    $ic = New-Text ([string][char][Convert]::ToInt32($glyph, 16)) 'Icon'; $ic.Foreground = Res $Kind; $ic.Margin = '0,0,12,0'; $ic.VerticalAlignment = 'Top'; $ic.Padding = '0,2,0,0'
    [Windows.Controls.DockPanel]::SetDock($ic, 'Left'); [void]$g.Children.Add($ic)
    if ($Button) { $Button.Margin = '12,0,0,0'; $Button.VerticalAlignment = 'Center'; [Windows.Controls.DockPanel]::SetDock($Button, 'Right'); [void]$g.Children.Add($Button) }
    $t = New-Text $Text -Wrap; $t.VerticalAlignment = 'Center'; [void]$g.Children.Add($t)
    $b.Child = $g
    $b
}

function ConvertTo-PsLiteral($v) {
    if ($v -is [bool]) { if ($v) { '$true' } else { '$false' } }
    elseif ($v -is [int] -or $v -is [long] -or $v -is [decimal]) { "$v" }
    else { "'" + ("$v" -replace "'", "''") + "'" }
}

# Runs a script in a visible PowerShell window (used for long disk conversions so progress is visible).
function Start-ConsoleJob([string]$Body) {
    $core = Join-Path $script:QvmRoot 'qvm-core.ps1'
    $script = "`$Host.UI.RawUI.WindowTitle = 'QEMU VM Manager - preparing disk'; . '$core'; try { $Body; Write-Host 'Done.' -ForegroundColor Green } catch { Write-Host `$_ -ForegroundColor Red }; Read-Host 'Press Enter to close'"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"
}

# ---------------------------------------------------------------- VM folders dialog
function Show-Folders {
    $dlg = New-Dialog 'VM folders' ([math]::Round($FontBody * 52)) ([math]::Round($FontBody * 34)) -Resizable
    $dock = New-Object Windows.Controls.DockPanel; $dock.Margin = '24,20,24,16'
    $h = New-Text 'VM folders' 'Subtitle'; $h.Margin = '0,0,0,8'; [Windows.Controls.DockPanel]::SetDock($h, 'Top'); [void]$dock.Children.Add($h)
    $note = New-Text "VMs are listed from these folders (each VM is a subfolder). New VMs go to the default folder unless you pick another. Removing a folder only hides its VMs from the list; nothing is deleted." 'Caption'
    $note.Margin = '0,0,0,12'; [Windows.Controls.DockPanel]::SetDock($note, 'Top'); [void]$dock.Children.Add($note)
    $bar = New-Object Windows.Controls.WrapPanel; $bar.Margin = '0,12,0,0'; [Windows.Controls.DockPanel]::SetDock($bar, 'Bottom')
    $bAdd = New-Button 'Add folder...' 'E8F4'; $bDef = New-Button 'Set as default' 'E734'; $bRem = New-Button 'Remove from list' 'E738'
    foreach ($b in $bAdd, $bDef, $bRem) { $b.Margin = '0,0,8,0'; [void]$bar.Children.Add($b) }
    [void]$dock.Children.Add($bar)
    $card = New-Object Windows.Controls.Border; $card.Style = Res 'Card'; $card.Padding = '4'
    $lb = New-Object Windows.Controls.ListBox
    $lb.ItemTemplate = [Windows.Markup.XamlReader]::Parse(@'
<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <DockPanel>
    <TextBlock DockPanel.Dock="Left" Text="&#xE8B7;" FontFamily="{DynamicResource IconFont}" FontSize="{DynamicResource FontIcon}" VerticalAlignment="Center" Margin="0,0,12,0"/>
    <StackPanel>
      <TextBlock Text="{Binding Path}" TextTrimming="CharacterEllipsis"/>
      <TextBlock Text="{Binding Info}" Foreground="{DynamicResource TextSecondary}" FontSize="{DynamicResource FontCaption}"/>
    </StackPanel>
  </DockPanel>
</DataTemplate>
'@)
    $card.Child = $lb; [void]$dock.Children.Add($card)
    Set-DialogBody $dlg $dock
    $close = Add-DialogButton $dlg 'Close' -Accent -IsDefault -IsCancel
    $close.Add_Click({ $dlg.Window.Close() })
    $reload = {
        $s = Get-QvmSettings
        $lb.ItemsSource = @(foreach ($x in $s.vmFolders) {
            $free = try { "$(Get-QvmFreeGB $x) GB free" } catch { 'drive not available' }
            [pscustomobject]@{ Path = $x; Info = $(if ($x -eq $s.defaultVmFolder) { "Default$Sep$free" } else { $free }) }
        })
    }
    $bAdd.Add_Click({ try { $p = Select-Folder 'Add a folder that contains (or will contain) VMs' '' $dlg.Window; if ($p) { $null = Add-QvmFolder $p; & $reload } } catch { Show-Err $_.Exception.Message } })
    $bDef.Add_Click({ try { if ($lb.SelectedItem) { Set-QvmDefaultFolder $lb.SelectedItem.Path; & $reload } } catch { Show-Err $_.Exception.Message } })
    $bRem.Add_Click({ try { if ($lb.SelectedItem) { Remove-QvmFolder $lb.SelectedItem.Path; & $reload } } catch { Show-Err $_.Exception.Message } })
    & $reload
    [void]$dlg.Window.ShowDialog()
}

# ---------------------------------------------------------------- snapshots dialog
function Show-Snapshots([string]$Name) {
    $dlg = New-Dialog "Snapshots - $Name" ([math]::Round($FontBody * 46)) ([math]::Round($FontBody * 36)) -Resizable
    $dock = New-Object Windows.Controls.DockPanel; $dock.Margin = '24,20,24,16'
    $h = New-Text "Snapshots of $Name" 'Subtitle'; $h.Margin = '0,0,0,8'; [Windows.Controls.DockPanel]::SetDock($h, 'Top'); [void]$dock.Children.Add($h)
    $note = New-Text 'Disk snapshots (qcow2). The VM must be powered off. Reverting discards changes made since the snapshot.' 'Caption'
    $note.Margin = '0,0,0,12'; [Windows.Controls.DockPanel]::SetDock($note, 'Top'); [void]$dock.Children.Add($note)
    $bar = New-Object Windows.Controls.WrapPanel; $bar.Margin = '0,12,0,0'; [Windows.Controls.DockPanel]::SetDock($bar, 'Bottom')
    $bTake = New-Button 'Take snapshot...' 'E722' 'AccentButton'; $bRevert = New-Button 'Revert to' 'E7A7'; $bDel = New-Button 'Delete' 'E74D'
    foreach ($b in $bTake, $bRevert, $bDel) { $b.Margin = '0,0,8,0'; [void]$bar.Children.Add($b) }
    [void]$dock.Children.Add($bar)
    $card = New-Object Windows.Controls.Border; $card.Style = Res 'Card'; $card.Padding = '4'
    $lb = New-Object Windows.Controls.ListBox
    $lb.ItemTemplate = [Windows.Markup.XamlReader]::Parse(@'
<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
  <DockPanel>
    <TextBlock DockPanel.Dock="Left" Text="&#xE81C;" FontFamily="{DynamicResource IconFont}" FontSize="{DynamicResource FontIcon}" VerticalAlignment="Center" Margin="0,0,12,0"/>
    <StackPanel>
      <TextBlock Text="{Binding Name}"/>
      <TextBlock Text="{Binding Taken}" Foreground="{DynamicResource TextSecondary}" FontSize="{DynamicResource FontCaption}"/>
    </StackPanel>
  </DockPanel>
</DataTemplate>
'@)
    $empty = New-Text 'No snapshots yet.' 'Caption'; $empty.Margin = '12,10'
    $grid = New-Object Windows.Controls.Grid; [void]$grid.Children.Add($lb); [void]$grid.Children.Add($empty)
    $card.Child = $grid; [void]$dock.Children.Add($card)
    Set-DialogBody $dlg $dock
    $close = Add-DialogButton $dlg 'Close' -IsDefault -IsCancel
    $close.Add_Click({ $dlg.Window.Close() })
    $reload = {
        $items = @(try { @(Get-QvmSnapshots $Name) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Taken = $_.Date.ToString('yyyy-MM-dd HH:mm:ss') } } } catch { Show-Err $_ })
        $lb.ItemsSource = $items
        $empty.Visibility = if ($items.Count) { 'Collapsed' } else { 'Visible' }
    }
    $bTake.Add_Click({
        $tag = Show-Input 'Take snapshot' 'Snapshot name (letters, digits, . _ -):' (Get-Date -Format 'yyyyMMdd-HHmm')
        if ($tag) { try { Invoke-Busy { New-QvmSnapshot $Name $tag } } catch { Show-Err $_ }; & $reload }
    })
    $bRevert.Add_Click({
        $s = $lb.SelectedItem; if (-not $s) { return }
        if (Ask 'Revert to snapshot?' "Revert '$Name' to snapshot '$($s.Name)'? Disk changes made since then are lost." 'Revert') {
            try { Invoke-Busy { Restore-QvmSnapshot $Name $s.Name }; [void](Show-Msg "Reverted to '$($s.Name)'.") } catch { Show-Err $_ }
        }
    })
    $bDel.Add_Click({
        $s = $lb.SelectedItem; if (-not $s) { return }
        if (Ask 'Delete snapshot?' "Delete snapshot '$($s.Name)'?" 'Delete') { try { Remove-QvmSnapshot $Name $s.Name } catch { Show-Err $_ }; & $reload }
    })
    & $reload
    [void]$dlg.Window.ShowDialog()
}

# ---------------------------------------------------------------- VM editor dialog (General + Devices)
function Show-VmEditor($Cfg) {
    $isNew = -not $Cfg
    $c = if ($isNew) { [pscustomobject](New-QvmDefaultConfig 'new-vm' 'linux') } else { $Cfg }
    $running = (-not $isNew) -and (Get-QvmState $c.name).Running
    $dlg = New-Dialog $(if ($isNew) { 'New virtual machine' } else { "Settings - $($c.name)" }) ([math]::Round($FontBody * 62)) ([math]::Round($FontBody * 64)) -Resizable
    $w = $dlg.Window

    # --- General page: sections of setting rows inside cards
    $gen = New-Object Windows.Controls.StackPanel; $gen.Margin = '24,4,24,24'
    $script:curCard = $null
    function Add-Section([string]$title) {
        $h = New-Text $title 'SectionHeader'; [void]$gen.Children.Add($h)
        $card = New-Object Windows.Controls.Border; $card.Style = Res 'Card'
        $script:curCard = New-Object Windows.Controls.StackPanel; $card.Child = $script:curCard
        [void]$gen.Children.Add($card)
    }
    function Add-Row([string]$label, $ctrl, $extra = $null, [string]$hint = '') {
        if ($script:curCard.Children.Count) {
            $div = New-Object Windows.Controls.Border; $div.Height = 1; $div.Background = Res 'Divider'; [void]$script:curCard.Children.Add($div)
        }
        $g = New-Object Windows.Controls.Grid; $g.Margin = '16,10,16,10'
        foreach ($wd in @([Windows.GridLength]::new($FontBody * 15), [Windows.GridLength]::new(1, 'Star'), [Windows.GridLength]::Auto)) {
            [void]$g.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = $wd }))
        }
        $lp = New-Object Windows.Controls.StackPanel; $lp.VerticalAlignment = 'Center'; $lp.Margin = '0,0,16,0'
        [void]$lp.Children.Add((New-Text $label -Wrap))
        if ($hint) { [void]$lp.Children.Add((New-Text $hint 'Caption')) }
        [void]$g.Children.Add($lp)
        $ctrl.VerticalAlignment = 'Center'
        [Windows.Controls.Grid]::SetColumn($ctrl, 1); [void]$g.Children.Add($ctrl)
        if ($extra) { $extra.Margin = '8,0,0,0'; $extra.VerticalAlignment = 'Center'; [Windows.Controls.Grid]::SetColumn($extra, 2); [void]$g.Children.Add($extra) }
        [void]$script:curCard.Children.Add($g)
    }
    function New-Combo($items, $sel) {
        $x = New-Object Windows.Controls.ComboBox
        foreach ($i in $items) { [void]$x.Items.Add($i) }
        $x.SelectedItem = "$sel"; $x
    }
    function New-Field($v) { $x = New-Object Windows.Controls.TextBox; $x.Text = "$v"; $x }
    function New-Toggle([string]$text, [bool]$on) { $x = New-Object Windows.Controls.CheckBox; $x.Style = Res 'ToggleSwitch'; $x.Content = $text; $x.IsChecked = $on; $x }
    function New-Browse($tb, [string]$filter) {
        $b = New-Button 'Browse' 'ED25'; $b.Tag = @{ Box = $tb; Filter = $filter }
        $b.Add_Click({ param($s, $e) $p = Select-File $s.Tag.Filter $s.Tag.Box.Text; if ($p) { $s.Tag.Box.Text = $p } })
        $b
    }
    $isoFilter  = 'Disc images (*.iso;*.img)|*.iso;*.img|All files (*.*)|*.*'
    $diskFilter = 'Virtual disks (*.vmdk;*.vhdx;*.vhd;*.vdi;*.qcow2;*.img;*.raw)|*.vmdk;*.vhdx;*.vhd;*.vdi;*.qcow2;*.img;*.raw|All files (*.*)|*.*'

    Add-Section 'Basics'
    $tbName = New-Field $(if ($isNew) { '' } else { $c.name }); $tbName.IsReadOnly = -not $isNew
    Add-Row 'Name' $tbName -hint $(if ($isNew) { 'Letters, digits, . _ - (no spaces)' } else { '' })
    if ($isNew) {
        $tbLoc = New-Field (Get-QvmSettings).defaultVmFolder
        $bLoc = New-Button 'Browse' 'ED25'
        $bLoc.Add_Click({ $p = Select-Folder 'Folder where the VM (its disk and settings) will be stored' $tbLoc.Text $w; if ($p) { $tbLoc.Text = $p } })
        Add-Row 'Store VM in folder' $tbLoc $bLoc
    } else {
        $tbLoc = New-Field (Split-Path (Get-QvmDir $c.name) -Parent); $tbLoc.IsReadOnly = $true
        Add-Row 'Stored in' $tbLoc -hint 'Use Move to change'
    }
    $cbOs = New-Combo @('linux', 'windows', 'other') $c.os
    Add-Row 'Guest type' $cbOs -hint 'Picks devices that work without extra drivers'

    Add-Section 'Install media'
    $tbIso = New-Field $c.iso;   Add-Row 'Install ISO' $tbIso (New-Browse $tbIso $isoFilter)
    $tbIso2 = New-Field $c.iso2; Add-Row 'Second CD' $tbIso2 (New-Browse $tbIso2 $isoFilter) 'e.g. virtio-win.iso for Windows drivers'
    if ($isNew) { $tbImport = New-Field ''; Add-Row 'Use existing disk' $tbImport (New-Browse $tbImport $diskFilter) 'Optional. VMDK, VHDX, VDI or raw, converted to qcow2' }

    Add-Section 'System'
    $tbMem = New-Field $c.memoryMB;  Add-Row 'Memory (MB)' $tbMem -hint "This PC has $TotalMemMB MB"
    $tbCpu = New-Field $c.cpus;      Add-Row 'Virtual CPUs' $tbCpu -hint "This PC has $LogicalCpus logical processors"
    $cbFw = New-Combo @('uefi', 'bios') $c.firmware; Add-Row 'Firmware' $cbFw
    $tbCpuModel = New-Field $c.cpuModel; Add-Row 'CPU model' $tbCpuModel -hint "'host' passes the real CPU through"

    Add-Section 'Storage'
    $tbDisk = New-Field $c.diskGB
    Add-Row 'Disk size (GB)' $tbDisk -hint $(if ($isNew) { '' } else { 'Can grow, not shrink' })
    $allocItems = @('Dynamic - grows as the guest uses space', 'Pre-allocated - reserve the full size now')
    $cbAlloc = New-Combo $allocItems $allocItems[[int][bool]$c.preallocate]; $cbAlloc.IsEnabled = $isNew
    Add-Row 'Disk allocation' $cbAlloc -hint $(if ($isNew) { '' } else { 'Fixed when the VM was created' })
    $cbBus = New-Combo @('virtio', 'nvme', 'sata') $c.diskBus; Add-Row 'Disk controller' $cbBus

    Add-Section 'Network'
    $cbNet = New-Combo @('virtio', 'e1000e', 'e1000', 'none') $c.net; Add-Row 'Adapter (NAT)' $cbNet -hint 'The host is 10.0.2.2 inside the guest'
    $tbFwd = New-Field $c.portForwards; Add-Row 'Port forwards' $tbFwd -hint 'e.g. tcp::2222-:22,tcp::8080-:80'

    Add-Section 'Display and sound'
    $cbGpu = New-Combo @('virtio', 'std', 'qxl', 'virtio-gl') $c.gpu; Add-Row 'Graphics' $cbGpu -hint "virtio-gl: experimental 3D for Linux guests"
    $cbDisp = New-Combo @('sdl', 'gtk', 'spice') $c.display; Add-Row 'Display window' $cbDisp -hint 'spice: clipboard, auto-resize and USB passthrough. gtk can freeze the VM when clicked during boot'
    $chkAudio = New-Toggle 'Sound card (Intel HDA)' ([bool]$c.audio); Add-Row 'Audio' $chkAudio

    Add-Section 'Advanced'
    $chkReboot = New-Toggle 'Relaunch QEMU when the guest reboots' ([bool]$c.rebootWorkaround); Add-Row 'Reboot workaround' $chkReboot -hint 'Avoids a WHPX hang on guest reboot'
    $tbExtra = New-Field $c.extraArgs; Add-Row 'Extra QEMU arguments' $tbExtra

    $genScroll = New-Object Windows.Controls.ScrollViewer; $genScroll.VerticalScrollBarVisibility = 'Auto'; $genScroll.Content = $gen
    if ($running) { $gen.IsEnabled = $false }

    $script:usbDirty = $false
    $body = New-Object Windows.Controls.DockPanel
    $head = New-Text $w.Title 'Subtitle'; $head.Margin = '24,20,24,8'; [Windows.Controls.DockPanel]::SetDock($head, 'Top'); [void]$body.Children.Add($head)
    if ($isNew) {
        [void]$body.Children.Add($genScroll)
    } else {
        # --- Devices page: USB passthrough (checked = the VM gets the device)
        $dev = New-Object Windows.Controls.DockPanel; $dev.Margin = '24,12,24,24'
        $intro = New-Text "USB devices plugged into this PC. Checked devices are passed through to this VM: the guest gets the device and Windows can't use it until the VM releases it. If the VM is running, Apply reopens its viewer window with the new list. Don't pass through the keyboard or mouse you're using." 'Caption'
        $intro.Margin = '0,0,0,12'; [Windows.Controls.DockPanel]::SetDock($intro, 'Top'); [void]$dev.Children.Add($intro)
        if ($c.display -ne 'spice') {
            $bs = New-Button 'Use SPICE display'
            $msg = "USB passthrough needs the 'spice' display window (this VM uses '$($c.display)')."
            if (-not $script:RemoteViewer) { $msg += ' Also install virt-viewer: winget install RedHat.VirtViewer' }
            $ibSpice = New-InfoBar $msg 'Caution' $bs
            $bs.Add_Click({
                if ($running) { Show-Err 'Shut the VM down first to change the display.'; return }
                $cbDisp.SelectedItem = 'spice'; $bs.IsEnabled = $false; $bs.Content = 'Set - press Save'
            })
            [Windows.Controls.DockPanel]::SetDock($ibSpice, 'Top'); [void]$dev.Children.Add($ibSpice)
        }
        if (-not (Test-QvmUsbDk)) {
            $bu = New-Button 'Install UsbDk...'
            $bu.Add_Click({ Start-Process powershell.exe -ArgumentList '-NoProfile -Command "winget install --id daynix.UsbDk -e --accept-package-agreements --accept-source-agreements; Write-Host; Read-Host ''Done. Press Enter to close''"' })
            $ibDk = New-InfoBar 'USB passthrough needs the UsbDk driver, which is not installed.' 'Caution' $bu
            [Windows.Controls.DockPanel]::SetDock($ibDk, 'Top'); [void]$dev.Children.Add($ibDk)
        }
        $devBar = New-Object Windows.Controls.DockPanel; $devBar.Margin = '0,12,0,0'; [Windows.Controls.DockPanel]::SetDock($devBar, 'Bottom')
        $bApply = New-Button 'Apply' 'E73E' 'AccentButton'; $bApply.IsEnabled = $false; $bApply.Margin = '0,0,8,0'
        $bRefresh = New-Button 'Refresh' 'E72C'; $bRefresh.Margin = '0,0,12,0'
        foreach ($b in $bApply, $bRefresh) { [Windows.Controls.DockPanel]::SetDock($b, 'Left'); [void]$devBar.Children.Add($b) }
        $devStatus = New-Text '' 'Caption'; $devStatus.VerticalAlignment = 'Center'; [void]$devBar.Children.Add($devStatus)
        [void]$dev.Children.Add($devBar)
        $devCard = New-Object Windows.Controls.Border; $devCard.Style = Res 'Card'
        $devScroll = New-Object Windows.Controls.ScrollViewer; $devScroll.VerticalScrollBarVisibility = 'Auto'
        $devList = New-Object Windows.Controls.StackPanel; $devList.Margin = '8,6'
        $devScroll.Content = $devList; $devCard.Child = $devScroll; [void]$dev.Children.Add($devCard)

        $script:usbBoxes = New-Object Collections.ArrayList
        function Update-UsbList {
            $devList.Children.Clear(); $script:usbBoxes.Clear()
            $saved = @(@((Get-QvmConfig $c.name).usbDevices) | Where-Object { $_ })
            $savedIds = @($saved | ForEach-Object { "$($_.id)".ToLower() })
            $hostDevs = @(Get-QvmHostUsbDevices)
            $rows = @(foreach ($d in $hostDevs) { [pscustomobject]@{ id = $d.Id; name = $d.Name; note = $d.Id; on = ($savedIds -contains $d.Id) } })
            foreach ($s in $saved) {
                $sid = "$($s.id)".ToLower()
                if (@($hostDevs | Where-Object { $_.Id -eq $sid }).Count) { continue }
                $rows += [pscustomobject]@{ id = $sid; name = "$($s.name)"; note = "$sid${Sep}not seen: unplugged or held by the VM"; on = $true }
            }
            foreach ($r in $rows) {
                $cb = New-Object Windows.Controls.CheckBox; $cb.Margin = '8,8'; $cb.IsChecked = $r.on; $cb.Tag = $r
                $sp = New-Object Windows.Controls.StackPanel
                [void]$sp.Children.Add((New-Text $r.name)); [void]$sp.Children.Add((New-Text $r.note 'Caption'))
                $cb.Content = $sp
                $cb.Add_Click({ $script:usbDirty = $true; $bApply.IsEnabled = $true; $devStatus.Text = '' })
                [void]$devList.Children.Add($cb); [void]$script:usbBoxes.Add($cb)
            }
            if (-not $rows.Count) { [void]$devList.Children.Add((New-Text 'No USB devices found.' 'Caption')) }
            $script:usbDirty = $false; $bApply.IsEnabled = $false
        }
        function Save-UsbSelection {
            $sel = @($script:usbBoxes | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag })
            $devStatus.Text = Invoke-Busy { Set-QvmUsbDevices $c.name $sel }
            $script:usbDirty = $false; $bApply.IsEnabled = $false
        }
        $bApply.Add_Click({ try { Save-UsbSelection } catch { Show-Err $_.Exception.Message } })
        $bRefresh.Add_Click({ try { Invoke-Busy { Update-UsbList } } catch { Show-Err $_.Exception.Message } })
        Update-UsbList

        $tabs = New-Object Windows.Controls.TabControl
        $tGen = New-Object Windows.Controls.TabItem; $tGen.Header = $(if ($running) { 'General (shut down to edit)' } else { 'General' }); $tGen.Content = $genScroll
        $tDev = New-Object Windows.Controls.TabItem; $tDev.Header = 'Devices'; $tDev.Content = $dev
        [void]$tabs.Items.Add($tGen); [void]$tabs.Items.Add($tDev)
        if ($running) { $tabs.SelectedItem = $tDev }
        [void]$body.Children.Add($tabs)
    }
    Set-DialogBody $dlg $body

    $ok = Add-DialogButton $dlg $(if ($isNew) { 'Create' } else { 'Save' }) -Accent -IsDefault
    $cancel = Add-DialogButton $dlg 'Cancel' -IsCancel
    $cancel.Add_Click({ $w.Close() })

    if ($isNew) {
        $cbOs.Add_SelectionChanged({
            $d = New-QvmDefaultConfig 'x' $cbOs.SelectedItem
            $cbFw.SelectedItem = $d.firmware; $cbBus.SelectedItem = $d.diskBus; $cbNet.SelectedItem = $d.net; $cbGpu.SelectedItem = $d.gpu
            $tbMem.Text = [math]::Min($d.memoryMB, $TotalMemMB); $tbCpu.Text = [math]::Min($d.cpus, $LogicalCpus); $tbDisk.Text = $d.diskGB
        })
    }
    $script:editorResult = $null
    $ok.Add_Click({
        $num = { param($tb, [string]$what, [int]$min, [int]$max) $n = 0; if (-not [int]::TryParse($tb.Text.Trim(), [ref]$n) -or $n -lt $min -or $n -gt $max) { throw "$what must be a whole number from $min to $max." }; $n }
        try {
            if ($isNew -and -not (Test-QvmName $tbName.Text.Trim())) { throw 'Name: letters, digits, . _ - only (no spaces).' }
            if ($isNew -and @(Get-QvmList | Where-Object { $_.name -eq $tbName.Text.Trim() }).Count) { throw 'A VM with that name already exists.' }
            $mem = & $num $tbMem 'Memory (MB)' 256 $TotalMemMB
            $cpus = & $num $tbCpu 'Virtual CPUs' 1 $LogicalCpus
            $disk = & $num $tbDisk 'Disk size (GB)' $(if ($isNew) { 1 } else { [int]$c.diskGB }) 8192
            if ($isNew) {
                try { $loc = Resolve-QvmFolder $tbLoc.Text.Trim(); $free = Get-QvmFreeGB $loc } catch { throw "Folder: $($_.Exception.Message)" }
                if ($cbAlloc.SelectedIndex -eq 1 -and -not $tbImport.Text.Trim() -and $disk -ge $free) { throw "Not enough free space to pre-allocate $disk GB in $loc ($free GB free)." }
            }
            foreach ($p in $tbIso.Text, $tbIso2.Text) { if ($p.Trim() -and -not (Test-Path $p.Trim())) { throw "File not found: $p" } }
            if ($tbExtra.Text -match '[;&|`]') { throw 'Extra args may not contain ; & | or backticks.' }
            if ($script:usbDirty) { Save-UsbSelection }
        } catch { Show-Err $_.Exception.Message; return }
        $v = @{
            os = "$($cbOs.SelectedItem)"; iso = $tbIso.Text.Trim(); iso2 = $tbIso2.Text.Trim()
            memoryMB = $mem; cpus = $cpus; diskGB = $disk
            firmware = "$($cbFw.SelectedItem)"; diskBus = "$($cbBus.SelectedItem)"; net = "$($cbNet.SelectedItem)"
            portForwards = $tbFwd.Text.Trim(); gpu = "$($cbGpu.SelectedItem)"; display = "$($cbDisp.SelectedItem)"
            audio = [bool]$chkAudio.IsChecked; rebootWorkaround = [bool]$chkReboot.IsChecked
            cpuModel = $(if ($tbCpuModel.Text.Trim()) { $tbCpuModel.Text.Trim() } else { 'host' }); extraArgs = $tbExtra.Text.Trim()
        }
        if ($isNew) {
            $v.name = $tbName.Text.Trim(); $v.importDisk = $tbImport.Text.Trim(); $v.preallocate = ($cbAlloc.SelectedIndex -eq 1); $v.location = $loc
        } else {
            # existing VM: keep only what changed on the General tab (devices are saved separately, even while running)
            foreach ($k in @($v.Keys)) { if ("$($c.$k)" -eq "$($v[$k])") { $v.Remove($k) } }
            if (-not $v.Count) { $v = $null }
        }
        $script:editorResult = $v
        $w.Close()
    })
    if ($isNew) { $w.Add_ContentRendered({ $tbName.Focus() }) }
    [void]$w.ShowDialog()
    $script:editorResult
}

# ---------------------------------------------------------------- main window
$MainXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$AppTitle" Width="$([math]::Round($FontBody * 100))" Height="$([math]::Round($FontBody * 62))" MinWidth="760" MinHeight="520" WindowStartupLocation="CenterScreen">
  <Grid>
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
    <DockPanel Margin="12,8,12,2" LastChildFill="False">
      <StackPanel Orientation="Horizontal" DockPanel.Dock="Left">
        $(Get-ButtonXaml 'BtnNew' 'E710' 'New VM' 'AccentButton' 'Create a new virtual machine')
        $(Get-ButtonXaml 'BtnImport' 'E8B5' 'Import VMware...' '' 'Convert a VMware Workstation VM (.vmx + .vmdk) into a QEMU VM')
      </StackPanel>
      <StackPanel Orientation="Horizontal" DockPanel.Dock="Right">
        $(Get-ButtonXaml 'BtnFolders' 'E8B7' 'VM folders' 'SubtleButton' 'Default location for new VMs and extra folders to list VMs from')
        $(Get-ButtonXaml 'BtnRefresh' 'E72C' 'Refresh' 'SubtleButton' 'Reload the list (F5)')
      </StackPanel>
    </DockPanel>
    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions><ColumnDefinition Width="$([math]::Round($FontBody * 24))"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <DockPanel Margin="4,0,4,0">
        <TextBlock DockPanel.Dock="Top" Text="Virtual machines" Style="{DynamicResource Caption}" Margin="16,6,0,6"/>
        <ListBox x:Name="VmList">
          <ListBox.ItemTemplate>
            <DataTemplate>
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <Ellipse Width="8" Height="8" Fill="{Binding Dot}" Margin="4,0,12,0" VerticalAlignment="Center"/>
                <StackPanel Grid.Column="1">
                  <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                  <TextBlock Text="{Binding Sub}" Foreground="{DynamicResource TextSecondary}" FontSize="{DynamicResource FontCaption}" TextTrimming="CharacterEllipsis"/>
                </StackPanel>
              </Grid>
            </DataTemplate>
          </ListBox.ItemTemplate>
        </ListBox>
      </DockPanel>
      <Border Grid.Column="1" Background="{DynamicResource LayerBg}" BorderBrush="{DynamicResource LayerStroke}" BorderThickness="1,1,0,0" CornerRadius="8,0,0,0">
        <Grid>
          <ScrollViewer x:Name="DetailsView" VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="36,28,36,32">
              <StackPanel Orientation="Horizontal">
                <TextBlock x:Name="DName" Style="{DynamicResource Title}"/>
                <Border x:Name="DPill" CornerRadius="12" Padding="10,3,12,4" Margin="16,0,0,0" VerticalAlignment="Center">
                  <StackPanel Orientation="Horizontal">
                    <Ellipse x:Name="DDot" Width="8" Height="8" Margin="0,0,8,0" VerticalAlignment="Center"/>
                    <TextBlock x:Name="DStatus" FontSize="{DynamicResource FontCaption}" VerticalAlignment="Center"/>
                  </StackPanel>
                </Border>
              </StackPanel>
              <TextBlock x:Name="DSub" Foreground="{DynamicResource TextSecondary}" Margin="0,4,0,0" TextTrimming="CharacterEllipsis"/>
              <WrapPanel Margin="0,22,0,0">
                $(Get-ButtonXaml 'BtnStart' 'E768' 'Start' 'AccentButton')
                $(Get-ButtonXaml 'BtnConsole' 'E7F4' 'Console' '' 'Bring the VM window to the front / open the SPICE viewer')
                $(Get-ButtonXaml 'BtnStop' 'E7E8' 'Shut down' '' 'ACPI power button: the guest shuts down cleanly')
                $(Get-ButtonXaml 'BtnKill' 'E71A' 'Power off' '' 'Cut the power immediately')
                $(Get-ButtonXaml 'BtnReset' 'E777' 'Reset' '' 'Hard reset')
                $(Get-ButtonXaml 'BtnPause' 'E769' 'Pause / Resume')
              </WrapPanel>
              <WrapPanel>
                $(Get-ButtonXaml 'BtnSettings' 'E713' 'Settings' '' 'Hardware settings and USB devices')
                $(Get-ButtonXaml 'BtnSnapshots' 'E722' 'Snapshots')
                $(Get-ButtonXaml 'BtnIso' 'E958' 'Insert ISO...' '' 'Put an ISO in the first CD drive (works while running)')
                $(Get-ButtonXaml 'BtnEject' 'F847' 'Eject' '' 'Eject both CD drives')
                $(Get-ButtonXaml 'BtnMove' 'E8DE' 'Move...' '' 'Move the VM to another folder or drive')
                $(Get-ButtonXaml 'BtnOpenFolder' 'E838' 'Open folder')
                $(Get-ButtonXaml 'BtnArgs' 'E756' 'Command line' '' 'Show and copy the QEMU command line')
                $(Get-ButtonXaml 'BtnLogs' 'E9D9' 'Logs' '' 'Copy a diagnostics report: state, logs and Windows crash/hang reports')
                $(Get-ButtonXaml 'BtnDelete' 'E74D' 'Delete' '' 'Move the VM folder to the Recycle Bin')
              </WrapPanel>
              <TextBlock Text="Hardware" Style="{DynamicResource SectionHeader}"/>
              <Border Style="{DynamicResource Card}" Padding="20,14,20,14"><Grid x:Name="CardHw"/></Border>
              <TextBlock Text="Storage" Style="{DynamicResource SectionHeader}"/>
              <Border Style="{DynamicResource Card}" Padding="20,14,20,14"><Grid x:Name="CardStorage"/></Border>
              <TextBlock Text="Network and devices" Style="{DynamicResource SectionHeader}"/>
              <Border Style="{DynamicResource Card}" Padding="20,14,20,14"><Grid x:Name="CardDevices"/></Border>
            </StackPanel>
          </ScrollViewer>
          <StackPanel x:Name="EmptyView" VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed">
            <TextBlock Text="&#xE7F8;" FontFamily="{DynamicResource IconFont}" FontSize="{DynamicResource FontIconLarge}" HorizontalAlignment="Center" Foreground="{DynamicResource TextSecondary}"/>
            <TextBlock Text="No virtual machines yet" Style="{DynamicResource Subtitle}" HorizontalAlignment="Center" Margin="0,16,0,4"/>
            <TextBlock Text="Create one, or import a VMware Workstation VM." Foreground="{DynamicResource TextSecondary}" HorizontalAlignment="Center" Margin="0,0,0,16"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
              $(Get-ButtonXaml 'BtnNew2' 'E710' 'New VM' 'AccentButton')
              $(Get-ButtonXaml 'BtnImport2' 'E8B5' 'Import VMware...')
            </StackPanel>
          </StackPanel>
        </Grid>
      </Border>
    </Grid>
    <TextBlock Grid.Row="2" x:Name="StatusText" Margin="16,7,16,9" Style="{DynamicResource Caption}" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis"/>
  </Grid>
</Window>
"@

$MainWindow = [Windows.Markup.XamlReader]::Parse($MainXaml)
$script:MainWindow = $MainWindow
$wa = [Windows.SystemParameters]::WorkArea
$MainWindow.Width = [math]::Min($MainWindow.Width, $wa.Width * 0.92); $MainWindow.Height = [math]::Min($MainWindow.Height, $wa.Height * 0.9)
Initialize-FluentWindow $MainWindow
$MainWindow.Add_Closed({ $App.Shutdown() })
$UI = @{}
foreach ($n in 'VmList', 'DetailsView', 'EmptyView', 'DName', 'DPill', 'DDot', 'DStatus', 'DSub', 'CardHw', 'CardStorage', 'CardDevices', 'StatusText',
               'BtnNew', 'BtnImport', 'BtnFolders', 'BtnRefresh', 'BtnNew2', 'BtnImport2', 'BtnStart', 'BtnConsole', 'BtnStop', 'BtnKill', 'BtnReset', 'BtnPause',
               'BtnSettings', 'BtnSnapshots', 'BtnIso', 'BtnEject', 'BtnMove', 'BtnOpenFolder', 'BtnArgs', 'BtnLogs', 'BtnDelete') {
    $UI[$n] = $MainWindow.FindName($n)
}

function Set-Status([string]$text) { $UI.StatusText.Text = $text }
function Reset-Status { Set-Status "New VMs go to $((Get-QvmSettings).defaultVmFolder)${Sep}closing this window doesn't stop running VMs" }
function SelName { $s = $UI.VmList.SelectedItem; if ($s) { $s.Name } }

# label/value pairs in two columns
function Set-InfoGrid($grid, $pairs) {
    $grid.Children.Clear(); $grid.RowDefinitions.Clear(); $grid.ColumnDefinitions.Clear()
    foreach ($wd in @([Windows.GridLength]::Auto, [Windows.GridLength]::new(1, 'Star'), [Windows.GridLength]::Auto, [Windows.GridLength]::new(1, 'Star'))) {
        [void]$grid.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = $wd }))
    }
    $rows = [math]::Ceiling($pairs.Count / 2)
    for ($r = 0; $r -lt $rows; $r++) { [void]$grid.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto })) }
    for ($i = 0; $i -lt $pairs.Count; $i++) {
        $row = [math]::Floor($i / 2); $col = ($i % 2) * 2
        $l = New-Text $pairs[$i][0]; $l.Foreground = Res 'TextSecondary'; $l.Margin = '0,6,20,6'
        $v = New-Text "$($pairs[$i][1])"; $v.TextWrapping = 'Wrap'; $v.Margin = '0,6,28,6'
        [Windows.Controls.Grid]::SetRow($l, $row); [Windows.Controls.Grid]::SetColumn($l, $col)
        [Windows.Controls.Grid]::SetRow($v, $row); [Windows.Controls.Grid]::SetColumn($v, $col + 1)
        [void]$grid.Children.Add($l); [void]$grid.Children.Add($v)
    }
}

function Get-StatusKind([string]$status) { switch ($status) { 'Running' { 'Success' } 'Starting' { 'Caution' } default { 'Neutral' } } }

function Update-Details {
    $row = $UI.VmList.SelectedItem
    $any = $UI.VmList.Items.Count -gt 0
    $UI.DetailsView.Visibility = if ($any) { 'Visible' } else { 'Collapsed' }
    $UI.EmptyView.Visibility = if ($any) { 'Collapsed' } else { 'Visible' }
    $running = $row -and $row.Status -ne 'Stopped'
    foreach ($k in 'BtnStart', 'BtnSnapshots', 'BtnDelete', 'BtnMove') { $UI[$k].IsEnabled = $row -and -not $running }
    foreach ($k in 'BtnConsole', 'BtnStop', 'BtnReset', 'BtnKill', 'BtnPause') { $UI[$k].IsEnabled = [bool]$running }
    foreach ($k in 'BtnIso', 'BtnEject', 'BtnOpenFolder', 'BtnArgs', 'BtnLogs', 'BtnSettings') { $UI[$k].IsEnabled = [bool]$row }
    if (-not $row) { return }
    $c = $row.Cfg
    $kind = Get-StatusKind $row.Status
    $UI.DName.Text = $c.name
    $UI.DStatus.Text = $row.Status
    $UI.DDot.Fill = Res $kind; $UI.DPill.Background = Res "${kind}Bg"
    $UI.DSub.Text = "$($c.os) guest$Sep$($c.location)"
    $cd = { param($p) if ($p) { Split-Path $p -Leaf } else { 'Empty' } }
    Set-InfoGrid $UI.CardHw @(
        @('Virtual CPUs', $c.cpus), @('Memory', "$($c.memoryMB) MB"),
        @('Firmware', $c.firmware.ToUpper()), @('CPU model', $c.cpuModel),
        @('Graphics', $c.gpu), @('Display window', $c.display),
        @('Sound', $(if ($c.audio) { 'Intel HDA' } else { 'Off' })), @('Reboot workaround', $(if ($c.rebootWorkaround) { 'On' } else { 'Off' }))
    )
    Set-InfoGrid $UI.CardStorage @(
        @('Disk', $row.DiskText), @('Disk controller', $c.diskBus),
        @('CD 1', (& $cd $c.iso)), @('CD 2', (& $cd $c.iso2)),
        @('Folder', (Get-QvmDir $c.name)), @('Allocation', $(if ($c.preallocate) { 'Pre-allocated' } else { 'Dynamic' }))
    )
    $usb = @(@($c.usbDevices) | Where-Object { $_ } | ForEach-Object { $_.name })
    Set-InfoGrid $UI.CardDevices @(
        @('Network adapter', "$($c.net) (NAT)"), @('Port forwards', $(if ($c.portForwards) { $c.portForwards } else { 'None' })),
        @('USB passthrough', $(if ($usb.Count) { $usb -join ', ' } else { 'None' })), @('Extra QEMU arguments', $(if ($c.extraArgs) { $c.extraArgs } else { 'None' }))
    )
}

$script:LastSignature = ''
function Update-List([switch]$Force) {
    $rows = @(foreach ($c in @(Get-QvmList)) {
        $st = Get-QvmState $c.name
        $diskFile = Join-Path (Get-QvmDir $c.name) $c.disk
        $used = [math]::Round(((Get-Item $diskFile -ErrorAction SilentlyContinue).Length / 1GB), 1)
        [pscustomobject]@{
            Name = $c.name; Status = $st.Status; Cfg = $c
            Sub = "$($st.Status)$Sep$($c.os)$Sep$($c.cpus) vCPU$Sep$([math]::Round($c.memoryMB / 1024, 1)) GB"
            Dot = Res (Get-StatusKind $st.Status)
            DiskText = "$used GB used of $($c.diskGB) GB"
            Sig = "$($c.name)|$($st.Status)|$($c | ConvertTo-Json -Compress -Depth 4)|$used"
        }
    })
    $sig = ($rows | ForEach-Object { $_.Sig }) -join "`n"
    if ($Force -or $sig -ne $script:LastSignature) {
        $script:LastSignature = $sig
        $sel = SelName
        $UI.VmList.ItemsSource = $rows
        $pick = $rows | Where-Object { $_.Name -eq $sel } | Select-Object -First 1
        if (-not $pick -and $rows.Count) { $pick = $rows[0] }
        $UI.VmList.SelectedItem = $pick
    }
    Update-Details
}

# Runs a toolbar action: errors become a message, then the list refreshes
function Invoke-UiAction([scriptblock]$Action) {
    try { & $Action } catch { Show-Err $_.Exception.Message }
    try { Update-List } catch { }
}
function Register-Action([string]$button, [scriptblock]$action) {
    $UI[$button].Tag = $action
    $UI[$button].Add_Click({ param($s, $e) Invoke-UiAction $s.Tag })
}

$newVm = {
    $v = Show-VmEditor $null
    if (-not $v) { return }
    $name = $v.name; $imp = $v.importDisk
    $ov = @{}; foreach ($k in $v.Keys) { if ($k -notin 'name', 'importDisk', 'os', 'iso', 'iso2', 'memoryMB', 'cpus', 'diskGB', 'location') { $ov[$k] = $v[$k] } }
    if ($imp -or $v.preallocate) {
        # disk conversion / space reservation can take minutes: run it in a visible console
        $ovLit = '@{' + (($ov.GetEnumerator() | ForEach-Object { "'$($_.Key)'=" + (ConvertTo-PsLiteral $_.Value) }) -join ';') + '}'
        Start-ConsoleJob "New-QvmVm -Name $(ConvertTo-PsLiteral $name) -Os $(ConvertTo-PsLiteral $v.os) -Iso $(ConvertTo-PsLiteral $v.iso) -Iso2 $(ConvertTo-PsLiteral $v.iso2) -MemoryMB $($v.memoryMB) -Cpus $($v.cpus) -DiskGB $($v.diskGB) -ImportDisk $(ConvertTo-PsLiteral $imp) -Location $(ConvertTo-PsLiteral $v.location) -Overrides $ovLit | Out-Null"
        Set-Status "Preparing the disk for '$name' in a console window; the VM appears here when done."
    } else {
        Invoke-Busy { New-QvmVm -Name $name -Os $v.os -Iso $v.iso -Iso2 $v.iso2 -MemoryMB $v.memoryMB -Cpus $v.cpus -DiskGB $v.diskGB -Location $v.location -Overrides $ov | Out-Null }
        Update-List -Force
        $UI.VmList.SelectedItem = $UI.VmList.Items | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if ($v.iso -and (Ask 'Start the VM?' "VM '$name' created. Start it now to install the OS?" 'Start')) { Start-QvmVm $name }
    }
}
$importVmx = {
    $f = Select-File 'VMware VM (*.vmx)|*.vmx'
    if (-not $f) { return }
    $loc = Select-Folder 'Where should the converted VM be stored?' (Get-QvmSettings).defaultVmFolder
    if (-not $loc) { return }
    $loc = Resolve-QvmFolder $loc
    Start-ConsoleJob "Import-QvmVmx -VmxPath $(ConvertTo-PsLiteral $f) -Location $(ConvertTo-PsLiteral $loc) | Out-Null"
    Set-Status 'Importing the VMware VM in a console window; it appears here when done.'
}
Register-Action 'BtnNew' $newVm
Register-Action 'BtnNew2' $newVm
Register-Action 'BtnImport' $importVmx
Register-Action 'BtnImport2' $importVmx
Register-Action 'BtnFolders' { Show-Folders; Reset-Status; Update-List -Force }
Register-Action 'BtnRefresh' { Update-List -Force }
Register-Action 'BtnStart' { $n = SelName; Start-QvmVm $n; Set-Status "Starting '$n'..." }
Register-Action 'BtnConsole' { $null = Start-QvmViewer (SelName) }
Register-Action 'BtnStop' { $n = SelName; Stop-QvmVm $n; Set-Status "Shutdown signal sent to '$n'." }
Register-Action 'BtnReset' { $n = SelName; if (Ask 'Reset the VM?' "Hard reset '$n'? Unsaved guest data is lost." 'Reset') { Invoke-QvmQmp $n 'system_reset' | Out-Null } }
Register-Action 'BtnKill' { $n = SelName; if (Ask 'Power off the VM?' "Power off '$n' immediately? Unsaved guest data is lost." 'Power off') { Stop-QvmVm $n -Force } }
Register-Action 'BtnPause' {
    $n = SelName; $s = Invoke-QvmQmp $n 'query-status'
    if ($s.status -eq 'paused') { Invoke-QvmQmp $n 'cont' | Out-Null; Set-Status "'$n' resumed." } else { Invoke-QvmQmp $n 'stop' | Out-Null; Set-Status "'$n' paused." }
}
Register-Action 'BtnIso' {
    $n = SelName
    $f = Select-File 'Disc images (*.iso;*.img)|*.iso;*.img|All files (*.*)|*.*'
    if (-not $f) { return }
    if ((Get-QvmState $n).Running) { Set-QvmMedia -Name $n -Drive 0 -Iso $f } else { Set-QvmConfig $n @{ iso = $f } }
}
Register-Action 'BtnEject' {
    $n = SelName
    if ((Get-QvmState $n).Running) { Set-QvmMedia -Name $n -Drive 0 -Iso ''; Set-QvmMedia -Name $n -Drive 1 -Iso '' } else { Set-QvmConfig $n @{ iso = ''; iso2 = '' } }
}
Register-Action 'BtnSettings' {
    $n = SelName; $v = Show-VmEditor (Get-QvmConfig $n)
    if ($v -and (Get-QvmState $n).Running) { throw "General settings can only be changed while '$n' is shut down (device changes were applied)." }
    if ($v) { Invoke-Busy { Set-QvmConfig $n $v } }
}
Register-Action 'BtnSnapshots' { Show-Snapshots (SelName) }
Register-Action 'BtnMove' {
    $n = SelName
    $dest = Select-Folder "Move '$n' (disk, settings, snapshots) into this folder" (Split-Path (Get-QvmDir $n) -Parent)
    if (-not $dest) { return }
    $dest = Resolve-QvmFolder $dest
    Assert-QvmStopped $n
    Start-ConsoleJob "Move-QvmVm $(ConvertTo-PsLiteral $n) $(ConvertTo-PsLiteral $dest)"
    Set-Status "Moving '$n' to $dest in a console window..."
}
Register-Action 'BtnOpenFolder' { Start-Process explorer.exe (Get-QvmDir (SelName)) }
Register-Action 'BtnArgs' {
    $n = SelName; $line = "`"$QemuExe`" " + (Get-QvmQemuArgs (Get-QvmConfig $n))
    [Windows.Clipboard]::SetText($line)
    [void](Show-Msg 'The QEMU command line was copied to the clipboard.' 'Command line' -Detail $line)
}
Register-Action 'BtnLogs' {
    $n = SelName; $report = Invoke-Busy { Get-QvmDiagnostics $n }
    [Windows.Clipboard]::SetText($report)
    [void](Show-Msg "Diagnostics for '$n' were copied to the clipboard: VM state, settings, QEMU's logs and Windows crash or hang reports. Paste them wherever you're asking for help. Full logs are in the VM's logs folder." 'Logs' -Detail $report -Wide)
}
Register-Action 'BtnDelete' {
    $n = SelName
    if (Ask 'Delete the VM?' "Delete VM '$n'? Its folder (disk, settings, snapshots) goes to the Recycle Bin." 'Delete') { Remove-QvmVm $n }
}

$UI.VmList.Add_SelectionChanged({ try { Update-Details } catch { } })
$UI.VmList.Add_MouseDoubleClick({
    $n = SelName; if (-not $n) { return }
    Invoke-UiAction { if ((Get-QvmState $n).Running) { $null = Start-QvmViewer $n } else { Start-QvmVm $n } }
})
$MainWindow.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'F5') { Invoke-UiAction { Update-List -Force } } })

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(2500)
$timer.Add_Tick({ try { Update-List } catch { } })
$MainWindow.Add_ContentRendered({ Reset-Status; Update-List -Force; $timer.Start() })
$MainWindow.Add_Closed({ $timer.Stop() })

if ($env:QVM_GUI_NO_RUN -ne '1') {
    $MainWindow.Show()
    [void]$App.Run()
}

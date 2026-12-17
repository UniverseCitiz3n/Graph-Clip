#requires -Version 7.0
<#
.SYNOPSIS
    Tray watcher: converts DevTools "Copy as PowerShell" Graph requests on the clipboard automatically.
.DESCRIPTION
    Listens for clipboard changes (WM_CLIPBOARDUPDATE, no polling). When the new text is a Microsoft Graph
    DevTools request it is replaced with a clean Invoke-RestMethod snippet. Depending on the token storage
    setting the bearer token is stored in a machine or user environment variable, or written
    into the snippet. Anything else is left alone.
    Tray menu: enable/disable, convert now, restore the original clipboard text, token storage, open the log, exit.
    Run with: pwsh -NoProfile -STA -WindowStyle Hidden -File GraphClip-Watcher.ps1
.PARAMETER Cmdlet
    Cmdlet used in the generated snippet.
.PARAMETER StartDisabled
    Start with automatic conversion turned off.
#>
[CmdletBinding()]
param(
    [ValidateSet('Invoke-RestMethod', 'Invoke-RecurenceRestMethod')]
    [string]$Cmdlet = 'Invoke-RestMethod',
    [switch]$StartDisabled
)

$ErrorActionPreference = 'Stop'

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'GraphClip-Watcher must run in an STA thread (pwsh -STA).'
}

$createdNew = $false
$mutex = [System.Threading.Mutex]::new($true, 'Local\GraphClip-Watcher', [ref]$createdNew)
if (-not $createdNew) {
    $mutex.Dispose()
    return
}

Import-Module (Join-Path $PSScriptRoot 'GraphClip.psm1') -Force
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$listenerSource = @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
namespace GraphClip {
  public sealed class ClipboardListener : NativeWindow, IDisposable {
    const int WM_CLIPBOARDUPDATE = 0x031D;
    static readonly IntPtr HWND_MESSAGE = new IntPtr(-3);
    [DllImport("user32.dll", SetLastError = true)] static extern bool AddClipboardFormatListener(IntPtr hwnd);
    [DllImport("user32.dll", SetLastError = true)] static extern bool RemoveClipboardFormatListener(IntPtr hwnd);
    public event EventHandler ClipboardUpdate;
    public ClipboardListener() {
      CreateHandle(new CreateParams { Parent = HWND_MESSAGE });
      if (!AddClipboardFormatListener(Handle))
        throw new InvalidOperationException("AddClipboardFormatListener failed: " + Marshal.GetLastWin32Error());
    }
    protected override void WndProc(ref Message m) {
      if (m.Msg == WM_CLIPBOARDUPDATE) { var h = ClipboardUpdate; if (h != null) h(this, EventArgs.Empty); }
      base.WndProc(ref m);
    }
    public void Dispose() {
      if (Handle != IntPtr.Zero) { RemoveClipboardFormatListener(Handle); DestroyHandle(); }
    }
  }
}
'@
if (-not ('GraphClip.ClipboardListener' -as [type])) {
    $frameworkDir = [System.IO.Path]::GetDirectoryName([System.Windows.Forms.Form].Assembly.Location)
    $references = 'System.Windows.Forms.dll', 'System.Windows.Forms.Primitives.dll', 'System.ComponentModel.Primitives.dll',
    'System.Drawing.Primitives.dll', 'System.Runtime.dll', 'System.Runtime.InteropServices.dll', 'System.Collections.dll' |
        ForEach-Object { Join-Path $frameworkDir $_ } | Where-Object { Test-Path -LiteralPath $_ }
    Add-Type -TypeDefinition $listenerSource -ReferencedAssemblies $references
}

$script:State = @{
    Enabled     = -not $StartDisabled
    Original    = $null
    LastHandled = $null
    Cmdlet      = $Cmdlet
}
$maxClipboardChars = 200000

function New-TrayIcon {
    param([System.Drawing.Color]$Color)
    $bitmap = [System.Drawing.Bitmap]::new(32, 32)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.SmoothingMode = 'AntiAlias'
        $graphics.TextRenderingHint = 'AntiAliasGridFit'
        $brush = [System.Drawing.SolidBrush]::new($Color)
        $graphics.FillEllipse($brush, 1, 1, 30, 30)
        $font = [System.Drawing.Font]::new('Segoe UI', 17, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $format = [System.Drawing.StringFormat]::new()
        $format.Alignment = 'Center'
        $format.LineAlignment = 'Center'
        $graphics.DrawString('G', $font, [System.Drawing.Brushes]::White, [System.Drawing.RectangleF]::new(0, 1, 32, 32), $format)
        [System.Drawing.Icon]::FromHandle($bitmap.GetHicon())
    } finally {
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

function Get-ClipboardTextSafe {
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        try {
            if ([System.Windows.Forms.Clipboard]::ContainsText()) {
                return [System.Windows.Forms.Clipboard]::GetText()
            }
            return $null
        } catch {
            Start-Sleep -Milliseconds 60
        }
    }
    $null
}

function Set-ClipboardTextSafe {
    param([string]$Text)
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        try {
            [System.Windows.Forms.Clipboard]::SetText($Text)
            return $true
        } catch {
            Start-Sleep -Milliseconds 60
        }
    }
    $false
}

function Update-GraphClipScopesMenu {
    param([System.Windows.Forms.ToolStripMenuItem]$MenuItem, [AllowNull()][string]$Scopes)

    $scopeList = @($Scopes -split '\s+' | Where-Object { $_ })
    $scopeText = $scopeList -join ' '
    if ($MenuItem.Tag -ceq $scopeText) {
        return
    }
    while ($MenuItem.DropDownItems.Count -gt 0) {
        $oldItem = $MenuItem.DropDownItems[0]
        $MenuItem.DropDownItems.RemoveAt(0)
        $oldItem.Dispose()
    }
    if ($scopeList.Count -eq 0) {
        $scopeList = @('Unavailable')
    }
    foreach ($scope in $scopeList) {
        $scopeItem = [System.Windows.Forms.ToolStripMenuItem]::new($scope.Replace('&', '&&'))
        $scopeItem.Enabled = $false
        [void]$MenuItem.DropDownItems.Add($scopeItem)
    }
    $MenuItem.Tag = $scopeText
}

function Update-TrayState {
    $enabled = $script:State.Enabled
    $icon = if ($enabled) {
        $iconOn
    } else {
        $iconOff
    }
    if ($notifyIcon.Icon -ne $icon) {
        $notifyIcon.Icon = $icon
    }
    $storage = Get-GraphClipTokenStorage
    $token = switch ($storage) {
        'Machine' { Get-MsGraphMachineToken }
        'User' { Get-MsGraphUserToken }
        'Inline' { $null }
    }
    $status = Get-GraphClipTokenStatus -Token $token
    $tooltip = if ($status) {
        $status.ToolTip
    } elseif ($enabled) {
        'GraphClip: watching clipboard'
    } else {
        'GraphClip: paused'
    }
    if ($notifyIcon.Text -cne $tooltip) {
        $notifyIcon.Text = $tooltip
    }
    foreach ($item in @($tenantItem, $upnItem, $expiryItem, $scopesMenu, $statusSeparator)) {
        $item.Visible = $null -ne $status
    }
    if ($status) {
        $tenantItem.Text = "Tenant Name: $($status.Tenant.Replace('&', '&&'))"
        $upnItem.Text = "UPN: $($status.Upn.Replace('&', '&&'))"
        $expiryItem.Text = "Token expiration: $($status.Countdown)"
        Update-GraphClipScopesMenu -MenuItem $scopesMenu -Scopes $status.Scopes
    }
    $cachedTokensMenu.Visible = $storage -ne 'Inline'
    if ($storage -ne 'Inline') {
        $cachedTokensMenu.Text = "Cached tokens ($storage)"
        $slots = @(Get-GraphClipCachedTokens -Scope $storage)
        for ($i = 0; $i -lt $cachedTokenItems.Count; $i++) {
            $item = $cachedTokenItems[$i]
            $slot = $slots[$i]
            $slotStatus = Get-GraphClipTokenStatus -Token $slot.Token
            $item.Enabled = $null -ne $slotStatus
            $cachedTokenScopesItems[$i].Enabled = $null -ne $slotStatus
            if ($slotStatus) {
                $item.Text = "Slot $($i + 1): UPN: $($slotStatus.Upn.Replace('&', '&&')) | Tenant: $($slotStatus.Tenant.Replace('&', '&&')) | Expires: $($slotStatus.Countdown)"
                $item.Tag = [pscustomobject]@{ Scope = $storage; VariableName = $slot.VariableName; Token = $slot.Token }
                Update-GraphClipScopesMenu -MenuItem $cachedTokenScopesItems[$i] -Scopes $slotStatus.Scopes
            } else {
                $item.Text = "Slot $($i + 1): Empty"
                $item.Tag = $null
            }
        }
    } else {
        foreach ($item in $cachedTokenItems) { $item.Tag = $null }
    }
    $toggleItem.Checked = $enabled
    $restoreItem.Enabled = $null -ne $script:State.Original
    foreach ($mode in $storageItems.Keys) {
        $storageItems[$mode].Checked = $mode -eq $storage
    }
}

function Copy-GraphClipCachedToken {
    param([Parameter(Mandatory)][pscustomobject]$Slot)

    $current = @(Get-GraphClipCachedTokens -Scope $Slot.Scope | Where-Object { $_.VariableName -ceq $Slot.VariableName })
    if ((Get-GraphClipTokenStorage) -ne $Slot.Scope -or $current.Count -ne 1 -or
        [string]::IsNullOrWhiteSpace($current[0].Token) -or $current[0].Token -cne $Slot.Token) {
        Show-GraphClipBalloon -Text 'The cached token changed. Select it again from the tray menu.' -Level Warning -NotifyIcon $notifyIcon
        Update-TrayState
        return
    }
    if (-not (Set-ClipboardTextSafe -Text $current[0].Token)) {
        Show-GraphClipBalloon -Text 'Could not write to the clipboard (locked by another app).' -Level Error -NotifyIcon $notifyIcon
        return
    }
    Show-GraphClipBalloon -Text 'Cached token copied to the clipboard.' -NotifyIcon $notifyIcon
}

function Invoke-ClipboardConversion {
    param([string]$Text, [switch]$Manual)

    $script:State.LastHandled = $Text
    $conversion = Invoke-GraphClipConversion -Text $Text -Cmdlet $script:State.Cmdlet
    Write-GraphClipLog "Watcher: manual=$([bool]$Manual) status=$($conversion.Status) success=$($conversion.Success)"
    if ($conversion.Success) {
        $script:State.LastHandled = $conversion.Snippet
        if (Set-ClipboardTextSafe -Text $conversion.Snippet) {
            $script:State.Original = $Text
        } else {
            $conversion.Level = 'Error'
            $conversion.Message = 'Could not write to the clipboard (locked by another app).'
        }
    }
    if ($conversion.Success -or $Manual -or $conversion.Status -in 'Expired', 'InvalidToken', 'NoAuthorization') {
        Show-GraphClipBalloon -Text $conversion.Message -Level $conversion.Level -NotifyIcon $notifyIcon
    }
    Update-TrayState
}

function Invoke-ClipboardCheck {
    if (-not $script:State.Enabled) {
        return
    }
    $text = Get-ClipboardTextSafe
    if ([string]::IsNullOrEmpty($text) -or $text.Length -gt $maxClipboardChars -or $text -ceq $script:State.LastHandled) {
        return
    }
    if (Test-DevToolsRequestText -Text $text) {
        Invoke-ClipboardConversion -Text $text
    }
}

$iconOn = New-TrayIcon -Color ([System.Drawing.Color]::FromArgb(0, 120, 212))
$iconOff = New-TrayIcon -Color ([System.Drawing.Color]::FromArgb(128, 128, 128))

$menu = [System.Windows.Forms.ContextMenuStrip]::new()
$tenantItem = [System.Windows.Forms.ToolStripMenuItem]::new()
$upnItem = [System.Windows.Forms.ToolStripMenuItem]::new()
$expiryItem = [System.Windows.Forms.ToolStripMenuItem]::new()
$scopesMenu = [System.Windows.Forms.ToolStripMenuItem]::new('Scopes')
foreach ($item in @($tenantItem, $upnItem, $expiryItem)) {
    $item.Enabled = $false
}
$statusSeparator = [System.Windows.Forms.ToolStripSeparator]::new()
$toggleItem = [System.Windows.Forms.ToolStripMenuItem]::new('Convert automatically')
$toggleItem.CheckOnClick = $true
$convertNowItem = [System.Windows.Forms.ToolStripMenuItem]::new('Convert clipboard now')
$restoreItem = [System.Windows.Forms.ToolStripMenuItem]::new('Restore original clipboard text')
$cachedTokensMenu = [System.Windows.Forms.ToolStripMenuItem]::new('Cached tokens')
$cachedTokenScopesItems = @()
$cachedTokenItems = @(1..3 | ForEach-Object {
        $item = [System.Windows.Forms.ToolStripMenuItem]::new("Slot $_`: Empty")
        $item.Enabled = $false
        [void]$cachedTokensMenu.DropDownItems.Add($item)
        $scopesItem = [System.Windows.Forms.ToolStripMenuItem]::new("Slot $_ scopes")
        $scopesItem.Enabled = $false
        [void]$cachedTokensMenu.DropDownItems.Add($scopesItem)
        $cachedTokenScopesItems += $scopesItem
        $item
    })
$storageMenu = [System.Windows.Forms.ToolStripMenuItem]::new('Token storage')
$storageItems = [ordered]@{
    Machine = [System.Windows.Forms.ToolStripMenuItem]::new('Machine environment variable')
    User    = [System.Windows.Forms.ToolStripMenuItem]::new('User environment variable')
    Inline  = [System.Windows.Forms.ToolStripMenuItem]::new('Inline in snippet headers')
}
foreach ($mode in $storageItems.Keys) {
    $storageItems[$mode].Tag = $mode
    [void]$storageMenu.DropDownItems.Add($storageItems[$mode])
}
$logItem = [System.Windows.Forms.ToolStripMenuItem]::new('Open log')
$exitItem = [System.Windows.Forms.ToolStripMenuItem]::new('Exit')
$menu.Items.AddRange(@($tenantItem, $upnItem, $expiryItem, $scopesMenu, $statusSeparator, $toggleItem, $convertNowItem, $restoreItem, $cachedTokensMenu, $storageMenu, [System.Windows.Forms.ToolStripSeparator]::new(), $logItem, $exitItem))

$notifyIcon = [System.Windows.Forms.NotifyIcon]::new()
$notifyIcon.ContextMenuStrip = $menu

$debounce = [System.Windows.Forms.Timer]::new()
$debounce.Interval = 150
$statusTimer = [System.Windows.Forms.Timer]::new()
$statusTimer.Interval = 1000

$listener = [GraphClip.ClipboardListener]::new()

$guard = {
    param([scriptblock]$Action)
    try {
        & $Action
    } catch {
        Write-GraphClipLog "Watcher error: $($_.Exception.Message)"
        Show-GraphClipBalloon -Text $_.Exception.Message -Level Error -NotifyIcon $notifyIcon
    }
}

$listener.add_ClipboardUpdate({
        $debounce.Stop()
        $debounce.Start()
    })
$debounce.add_Tick({
        $debounce.Stop()
        & $guard { Invoke-ClipboardCheck }
    })
$statusTimer.add_Tick({
        & $guard { Update-TrayState }
    })
$menu.add_Opening({
        & $guard { Update-TrayState }
    })
$toggleItem.add_Click({
        $script:State.Enabled = $toggleItem.Checked
        Write-GraphClipLog "Watcher: enabled=$($script:State.Enabled)"
        Update-TrayState
    })
$convertNowItem.add_Click({
        & $guard {
            $text = Get-ClipboardTextSafe
            if ([string]::IsNullOrEmpty($text) -or -not (Test-DevToolsRequestText -Text $text)) {
                Show-GraphClipBalloon -Text 'Clipboard does not contain a Microsoft Graph DevTools request.' -Level Warning -NotifyIcon $notifyIcon
                return
            }
            Invoke-ClipboardConversion -Text $text -Manual
        }
    })
$restoreItem.add_Click({
        & $guard {
            if ($null -ne $script:State.Original -and (Set-ClipboardTextSafe -Text $script:State.Original)) {
                $script:State.LastHandled = $script:State.Original
                $script:State.Original = $null
                Show-GraphClipBalloon -Text 'Original clipboard text restored.' -NotifyIcon $notifyIcon
            }
            Update-TrayState
        }
    })
$cachedTokensMenu.add_DropDownItemClicked({
        param($menuSource, $clickArgs)
        if ($cachedTokenItems -contains $clickArgs.ClickedItem) {
            & $guard { Copy-GraphClipCachedToken -Slot $clickArgs.ClickedItem.Tag }
        }
    })
$storageMenu.add_DropDownItemClicked({
        param($menuSource, $clickArgs)
        & $guard {
            $mode = [string]$clickArgs.ClickedItem.Tag
            Set-GraphClipTokenStorage -Mode $mode
            Write-GraphClipLog "Watcher: token storage=$mode"
            Update-TrayState
        }
    })
$logItem.add_Click({
        & $guard {
            $logPath = Join-Path $env:LOCALAPPDATA 'GraphClip\GraphClip.log'
            if (Test-Path -LiteralPath $logPath) {
                Start-Process -FilePath notepad.exe -ArgumentList ('"{0}"' -f $logPath)
            }
        }
    })
$exitItem.add_Click({
        [System.Windows.Forms.Application]::ExitThread()
    })

Update-TrayState
$statusTimer.Start()
$notifyIcon.Visible = $true
Write-GraphClipLog "Watcher started (pid $PID, enabled=$($script:State.Enabled))"

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    Write-GraphClipLog 'Watcher stopped'
    $debounce.Stop()
    $debounce.Dispose()
    $statusTimer.Stop()
    $statusTimer.Dispose()
    $listener.Dispose()
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    $menu.Dispose()
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}

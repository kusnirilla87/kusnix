#requires -RunAsAdministrator
# =====================================================================
#  NetAdapterPreset.ps1
#  Auto-detects Ethernet/Wi-Fi + Intel/Realtek and applies presets of
#  Advanced Properties. Also: DNS benchmark and a network-components cleaner.
#
#  MAIN MENU
#    1) Presets     - one page: target (Auto / Manual / Both) + preset
#    2) DNS         - benchmark the built-in server list and apply the fastest
#    3) Components  - switch LLDP / LLTD / QoS / IPv6 ... on/off (with a guide)
#
#  PRESETS  (before EVERY preset everything is reset to driver defaults)
#    1) Home             power saving OFF, offloads/RSS ON, flow control + moderation ON
#    2) Work laptop      Home + SOME power saving (EEE, Green Ethernet, SIPS)
#    3) Gaming           offloads/RSS/LSO/VLAN ON, flow control + moderation OFF
#    4) Optimal gaming   Gaming preset, but Interrupt Moderation ON
#    5) Max battery      Work laptop + no wake-ups, lowest TX power
#    6) Max speed        power saving OFF, widest channels, max buffers
#    Special values in the tables: @LOW / @HIGH (by driver display name),
#    @MAXNUM (largest value the driver allows), @WIDEST (widest channel width)
#
#  The script changes ONLY the adapters' own settings - no global network
#  tweaks (RSC, packet coalescing filter, NDIS\Parameters, .reg).
# =====================================================================

$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Set-StrictMode -Off
$origEAP = $ErrorActionPreference

function Write-BannerRow {
    param([string]$Text, [string]$Color)
    $padded = $Text.PadRight(76)
    Write-Host "║" -ForegroundColor DarkCyan -NoNewline
    Write-Host $padded -ForegroundColor $Color -NoNewline
    Write-Host "║" -ForegroundColor DarkCyan
}

function Write-Banner {
    Write-Host ""
    Write-Host ("╔" + ("═" * 76) + "╗") -ForegroundColor DarkCyan
    Write-BannerRow "   N E T   A D A P T E R   P R E S E T   M A N A G E R" "Cyan"
    Write-BannerRow "   Intel / Realtek  •  Ethernet / Wi-Fi  •  Presets  •  DNS  •  Components" "DarkGray"
    Write-Host ("╚" + ("═" * 76) + "╝") -ForegroundColor DarkCyan
}

function Show-Screen {
    Clear-Host
    Write-Banner
}

function Write-Head($t) {
    Write-Host ""
    Write-Host ("  ┌─ {0} " -f $t) -ForegroundColor Cyan -NoNewline
    Write-Host ("─" * [Math]::Max(1, 71 - $t.Length)) -ForegroundColor DarkCyan
}

function Write-Section {
    param([string]$Text)
    Write-Host ""
    Write-Host ("   ── {0} " -f $Text) -ForegroundColor DarkCyan -NoNewline
    Write-Host ("─" * [Math]::Max(1, 60 - $Text.Length)) -ForegroundColor DarkGray
}

function Write-MenuItem {
    param([string]$Key, [string]$Text, [string]$Note = "", [string]$Color = "White")
    Write-Host "    [" -ForegroundColor DarkGray -NoNewline
    Write-Host $Key -ForegroundColor Yellow -NoNewline
    Write-Host "] " -ForegroundColor DarkGray -NoNewline
    Write-Host ("{0,-22}" -f $Text) -ForegroundColor $Color -NoNewline
    if ($Note) { Write-Host $Note -ForegroundColor DarkGray } else { Write-Host "" }
}

function Read-Choice {
    Write-Host ""
    return ([string](Read-Host "  Your choice")).Trim()
}

function Wait-AnyKey {
    Write-Host ""
    Write-Host "  Press any key to continue..." -ForegroundColor Cyan
    $null = [System.Console]::ReadKey($true)
}

function Write-Wrapped {
    param([string]$Text, [int]$Indent = 6, [int]$Width = 76, [string]$Color = "Gray")
    $line = ""
    foreach ($w in ($Text -split '\s+')) {
        if ($line -and (($line.Length + $w.Length + 1) -gt $Width)) {
            Write-Host ((" " * $Indent) + $line) -ForegroundColor $Color
            $line = $w
        } else {
            $line = if ($line) { "$line $w" } else { $w }
        }
    }
    if ($line) { Write-Host ((" " * $Indent) + $line) -ForegroundColor $Color }
}

function Write-Sub($t, $color = "Gray") {
    Write-Host ("   │ " + $t) -ForegroundColor $color
}

# ---------------------------------------------------------------------
# Helper function for applying a property
# ---------------------------------------------------------------------
function Write-Status {
    param([string]$Tag, [string]$Color, [string]$Text, [string]$Comment = "")
    Write-Host "   [" -ForegroundColor DarkGray -NoNewline
    Write-Host $Tag -ForegroundColor $Color -NoNewline
    Write-Host "] " -ForegroundColor DarkGray -NoNewline
    Write-Host $Text -ForegroundColor White -NoNewline
    if ($Comment) { Write-Host ("  " + $Comment) -ForegroundColor DarkGray } else { Write-Host "" }
}

function Resolve-SpecialValue {
    # @LOW / @HIGH : pick by the driver's display name   @MAXNUM : largest allowed number   @WIDEST : widest MHz
    param($Prop, [string]$Token)
    $regs = @($Prop.ValidRegistryValues)
    $disp = @($Prop.ValidDisplayValues)

    if ($Token -eq "@MAXNUM") {
        $nums = @($regs | ForEach-Object { $n = 0L; if ([long]::TryParse($_, [ref]$n)) { $n } })
        if ($nums.Count -gt 0) { return [string](($nums | Measure-Object -Maximum).Maximum) }
        if ($null -ne $Prop.NumericParameterMaxValue) { return [string]$Prop.NumericParameterMaxValue }
        return $null
    }
    if ($regs.Count -eq 0 -or $regs.Count -ne $disp.Count) { return $null }

    if ($Token -eq "@WIDEST") {
        $best = -1; $val = $null
        for ($k = 0; $k -lt $disp.Count; $k++) {
            if ($disp[$k] -match '(\d+)\s*MHz') {
                $w = [int]$Matches[1]
                if ($w -gt $best) { $best = $w; $val = $regs[$k] }
            }
        }
        return $val
    }

    $patterns = if ($Token -eq "@LOW") { @('(?i)lowest|minimum|\bmin\b', '(?i)^low$') }
                elseif ($Token -eq "@HIGH") { @('(?i)highest|maximum|\bmax\b', '(?i)^high$') }
                else { @() }
    foreach ($rx in $patterns) {
        for ($k = 0; $k -lt $disp.Count; $k++) { if ($disp[$k] -match $rx) { return $regs[$k] } }
    }
    return $null
}

function Set-Prop {
    param(
        [string]$Adapter,
        [string]$Keyword,
        [string]$Value,
        [string]$Comment = ""
    )
    $prop = Get-NetAdapterAdvancedProperty -Name $Adapter -RegistryKeyword $Keyword -ErrorAction SilentlyContinue
    if (-not $prop) {
        Write-Status "SKIP" "Yellow" ("{0,-28} (not present on this adapter)" -f $Keyword)
        return
    }
    if ($Value.StartsWith("@")) {
        $token = $Value
        $resolved = Resolve-SpecialValue $prop $token
        if ($null -eq $resolved) {
            Write-Status "SKIP" "Yellow" ("{0,-28} driver has no value for {1}" -f $Keyword, $token)
            return
        }
        $regs = @($prop.ValidRegistryValues); $disp = @($prop.ValidDisplayValues)
        $idx  = [array]::IndexOf($regs, [string]$resolved)
        $dn   = if ($idx -ge 0 -and $disp.Count -eq $regs.Count) { $disp[$idx] } else { "" }
        $Comment = ("{0} [{1} -> {2}]" -f $Comment, $token, $dn).Trim()
        $Value = [string]$resolved
    }
    $valid = @($prop.ValidRegistryValues)
    if ($valid.Count -gt 0 -and ($valid -notcontains $Value)) {
        Write-Status "SKIP" "Yellow" ("{0,-28} value {1} not accepted by driver" -f $Keyword, $Value) ("(valid: " + ($valid -join ",") + ")")
        return
    }
    try {
        Set-NetAdapterAdvancedProperty -Name $Adapter -RegistryKeyword $Keyword -RegistryValue $Value -NoRestart -ErrorAction Stop
        Write-Status "OK  " "Green" ("{0,-28} -> {1,-6}" -f $Keyword, $Value) $Comment
    } catch {
        Write-Status "FAIL" "Red" ("{0,-28} {1}" -f $Keyword, $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------
# Detect type (Ethernet/Wi-Fi) and vendor (Intel/Realtek)
# ---------------------------------------------------------------------
function Get-AdapterKind {
    param($Adapter)
    $isWifi = ($Adapter.PhysicalMediaType -match 'Native 802.11|Wireless') -or ($Adapter.MediaType -match '802.11')
    return $(if ($isWifi) { "WiFi" } else { "Ethernet" })
}

function Get-AdapterVendor {
    param($Adapter)
    $desc = $Adapter.InterfaceDescription
    if ($desc -match 'Intel') { return "Intel" }
    if ($desc -match 'Realtek') { return "Realtek" }
    return "Unknown"
}

# ---------------------------------------------------------------------
# Adapter registry path (network adapter class)
# ---------------------------------------------------------------------
$script:ClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'

function Get-AdapterRegistryPath {
    # Returns e.g. HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Class\{4d36...}\0007
    param($Adapter)
    foreach ($k in (Get-ChildItem $script:ClassRoot -ErrorAction SilentlyContinue)) {
        $id = (Get-ItemProperty -LiteralPath $k.PSPath -Name 'NetCfgInstanceId' -ErrorAction SilentlyContinue).NetCfgInstanceId
        if ($id -and $id -eq $Adapter.InterfaceGuid) { return $k.Name }
    }
    return $null
}

# ---------------------------------------------------------------------
# Detect driver type: NDIS (legacy) or NetAdapterCx (modern)
# Logic from CHECK-NIC-DRIVER-TYPE.ps1
# ---------------------------------------------------------------------
function Resolve-DriverImagePath {
    param([string]$ImagePath)
    if ([string]::IsNullOrWhiteSpace($ImagePath)) { return $null }
    $p = $ImagePath.Trim()
    if ($p -like '\SystemRoot*') {
        $p = $p -replace '^\\SystemRoot', $env:SystemRoot
    } elseif ($p -like 'System32*') {
        $p = Join-Path $env:SystemRoot $p
    } elseif ($p -match '^\\\?\?\\') {
        $p = $p -replace '^\\\?\?\\', ''
    }
    $p = $p -replace '%SystemRoot%', $env:SystemRoot

    $candidate = $null
    if ($p -match '(".*?\.sys")') { $candidate = $Matches[1].Trim('"') }
    elseif ($p -match '([A-Za-z]:\\.*?\.sys)') { $candidate = $Matches[1] }
    elseif ($p -match '(\\.*?\.sys)') { $candidate = $Matches[1] }
    else { $candidate = $p.Trim('"') }

    if (Test-Path $candidate -ErrorAction SilentlyContinue) { return $candidate }
    try {
        $alt = Join-Path $env:SystemRoot ($candidate.TrimStart('\'))
        if (Test-Path $alt -ErrorAction SilentlyContinue) { return $alt }
    } catch {}
    return $null
}

function Get-DriverTypeFromBinary {
    param([string]$SysPath)
    if (-not $SysPath -or -not (Test-Path $SysPath -ErrorAction SilentlyContinue)) { return "NDIS" }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($SysPath)
        $txt   = [System.Text.Encoding]::ASCII.GetString($bytes)
        if ($txt -match 'NetAdapter') { return "NetAdapterCx" }
        if ($txt -match 'NDIS\.SYS')  { return "NDIS" }
        return "Unknown"
    } catch {
        return "NDIS"
    }
}

function Get-AdapterDriverType {
    param($Adapter)
    $ErrorActionPreference = "SilentlyContinue"
    try {
        $pnp = $Adapter.PnPDeviceID
        if (-not $pnp) { return "Unknown" }
        $enumKey   = "HKLM:\SYSTEM\CurrentControlSet\Enum\$pnp"
        $driverKey = (Get-ItemProperty -Path $enumKey -Name "Driver" -ErrorAction SilentlyContinue).Driver
        if (-not $driverKey) { return "Unknown" }

        $ndiKey  = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$driverKey\Ndi"
        $service = (Get-ItemProperty -Path $ndiKey -Name "Service" -ErrorAction SilentlyContinue).Service
        if (-not $service) { return "Unknown" }
        $service = $service.TrimEnd('.')

        $svcKey    = "HKLM:\SYSTEM\CurrentControlSet\Services\$service"
        $imagePath = (Get-ItemProperty -Path $svcKey -Name "ImagePath" -ErrorAction SilentlyContinue).ImagePath
        $resolved  = Resolve-DriverImagePath $imagePath
        return Get-DriverTypeFromBinary $resolved
    } catch {
        return "Unknown"
    } finally {
        $ErrorActionPreference = $origEAP
    }
}

# ---------------------------------------------------------------------
# Nice info card for the found/selected adapter
# ---------------------------------------------------------------------
function Write-CardRow {
    param([string]$Label, [string]$Value, [string]$Color = "White", [string]$Note = "")
    $lab = "{0,-12}" -f $Label
    $max = 57
    if ($Value.Length -gt $max) { $Value = $Value.Substring(0, $max - 1) + "…" }
    if (($Value.Length + $Note.Length) -gt $max) { $Note = "" }
    $pad = " " * [Math]::Max(0, $max - $Value.Length - $Note.Length)
    Write-Host "  ┃ " -ForegroundColor DarkGray -NoNewline
    Write-Host $lab -ForegroundColor Gray -NoNewline
    Write-Host $Value -ForegroundColor $Color -NoNewline
    Write-Host $Note -ForegroundColor DarkGray -NoNewline
    Write-Host ($pad + " ┃") -ForegroundColor DarkGray
}

function Show-AdapterCard {
    param($Adapter)

    $kind       = Get-AdapterKind   $Adapter
    $vendor     = Get-AdapterVendor $Adapter
    $regPath    = Get-AdapterRegistryPath $Adapter
    $driverType = Get-AdapterDriverType   $Adapter

    $kindColor   = if ($kind -eq "WiFi") { "Magenta" } else { "Blue" }
    $vendorColor = if ($vendor -eq "Intel") { "Cyan" } elseif ($vendor -eq "Realtek") { "Yellow" } else { "Red" }
    $statusColor = if ($Adapter.Status -eq "Up") { "Green" } else { "DarkYellow" }
    $drvColor    = if ($driverType -eq "NetAdapterCx") { "Green" } elseif ($driverType -eq "NDIS") { "DarkCyan" } else { "DarkGray" }
    $drvNote     = if ($driverType -eq "NetAdapterCx") { "  (modern, full property support)" } elseif ($driverType -eq "NDIS") { "  (classic NDIS)" } else { "" }
    $kindTxt     = if ($kind -eq "WiFi") { "Wi-Fi" } else { "Ethernet" }
    $regTxt      = if ($regPath) { "…\" + (($regPath -split '\\')[-1]) } else { "could not be determined" }

    Write-Host ""
    Write-Host ("  ┏" + ("━" * 71) + "┓") -ForegroundColor DarkGray
    Write-Host "  ┃ " -ForegroundColor DarkGray -NoNewline
    Write-Host ("ADAPTER".PadRight(70)) -ForegroundColor White -NoNewline
    Write-Host "┃" -ForegroundColor DarkGray
    Write-Host ("  ┣" + ("━" * 71) + "┫") -ForegroundColor DarkGray
    Write-CardRow "Name"       $Adapter.Name White
    Write-CardRow "Description" $Adapter.InterfaceDescription DarkCyan
    Write-CardRow "Status"      ([string]$Adapter.Status) $statusColor
    Write-CardRow "Type"        $kindTxt $kindColor
    Write-CardRow "Vendor"      $vendor $vendorColor
    Write-CardRow "Driver"      $driverType $drvColor $drvNote
    Write-CardRow "Link speed"  ([string]$Adapter.LinkSpeed) White
    Write-CardRow "Registry"    $regTxt DarkYellow
    Write-Host ("  ┗" + ("━" * 71) + "┛") -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------
# PRESETS. Structure: $Presets[Vendor][Kind][Profile] = @{ Keyword=Value }
# Profiles: Home, WorkLaptop, GamePC, MaxBattery, MaxSpeed
# Comments correspond to the collected tables (intel/realtek eth/wifi).
# ---------------------------------------------------------------------

$Presets = @{}

# ===================== INTEL ETHERNET =====================
$Presets.Intel = @{}
$Presets.Intel.Ethernet = @{
    Home = @{
        # plugged in: every power-saving option OFF. Everything else stays at driver default
        # (the script resets all advanced properties first).
        "ReduceSpeedOnPowerDown"  = @("0","Disabled")
        "SIPS"                    = @("0","Disabled")
        "SmartPowerDownEnable"    = @("0","Disabled")
        "*EEE"                    = @("0","Disabled")
        "EEELinkAdvertisement"    = @("0","Disabled")
        "EnableGreenEthernet"     = @("0","Disabled")
        "GigaLite"                = @("0","Disabled")
        "ULPMode"                 = @("0","Disabled")
        "AutoPowerSaveModeEnabled"= @("0","Disabled")
        "PME"                     = @("0","Disabled")
        "EnablePME"               = @("0","Disabled")
    }
    WorkLaptop = @{
        # ALL power-saving options enabled (unknown keywords are skipped automatically)
        "ReduceSpeedOnPowerDown"  = @("1","Enabled (power saving)")
        "SIPS"                    = @("1","System Idle Power Saver Enabled")
        "SmartPowerDownEnable"    = @("1","Link speed battery saver Enabled")
        "*EEE"                    = @("1","Energy Efficient Ethernet Enabled")
        "EEELinkAdvertisement"    = @("1","EEE link advertisement Enabled")
        "EnableGreenEthernet"     = @("1","Green Ethernet Enabled")
        "GigaLite"                = @("1","Gigabit Lite Enabled")
        "ULPMode"                 = @("1","Ultra Low Power mode Enabled")
        "AutoPowerSaveModeEnabled"= @("1","Auto power save Enabled")
        "PME"                     = @("1","Enable PME Enabled")
        "EnablePME"               = @("1","Enable PME Enabled")
        "*FlowControl"            = @("3","Enabled")
        "*InterruptModeration"    = @("1","Enabled")
        "*RssBaseProcNumber"      = @("0","RSS base processor 0")
        "*NumRssQueues"           = @("1","1 RSS queue (fewer cores woken)")
        "*PMARPOffload"           = @("1","ARP offload Enabled (CPU not woken)")
        "*PMNSOffload"            = @("1","NS offload Enabled (CPU not woken)")
    }
    MaxBattery = @{
        "ReduceSpeedOnPowerDown"  = @("1","Enabled")
        "SIPS"                    = @("1","System Idle Power Saver Enabled")
        "SmartPowerDownEnable"    = @("1","Enabled")
        "*EEE"                    = @("1","Energy Efficient Ethernet Enabled")
        "EEELinkAdvertisement"    = @("1","Enabled")
        "EnableGreenEthernet"     = @("1","Enabled")
        "GigaLite"                = @("1","Enabled")
        "ULPMode"                 = @("1","Enabled")
        "AutoPowerSaveModeEnabled"= @("1","Enabled")
        "PME"                     = @("1","Enabled")
        "EnablePME"               = @("1","Enabled")
        "*WakeOnMagicPacket"      = @("0","Wake-ups off (saves power)")
        "*WakeOnPattern"          = @("0","Wake-ups off (saves power)")
        "WakeOnLink"              = @("0","Wake-ups off (saves power)")
        "*InterruptModeration"    = @("1","Enabled (fewer CPU wake-ups)")
        "ITR"                     = @("65535","Adaptive")
        "*NumRssQueues"           = @("1","1 RSS queue (fewer cores woken)")
        "*PMARPOffload"           = @("1","ARP offload Enabled (CPU not woken)")
        "*PMNSOffload"            = @("1","NS offload Enabled (CPU not woken)")
    }
    MaxSpeed = @{
        "ReduceSpeedOnPowerDown"  = @("0","Disabled")
        "SIPS"                    = @("0","Disabled")
        "SmartPowerDownEnable"    = @("0","Disabled")
        "*EEE"                    = @("0","Disabled")
        "EnableGreenEthernet"     = @("0","Disabled")
        "GigaLite"                = @("0","Disabled")
        "ULPMode"                 = @("0","Disabled")
        "AutoPowerSaveModeEnabled"= @("0","Disabled")
        "PME"                     = @("0","Disabled")
        "*FlowControl"            = @("3","Rx & Tx (no drops on sustained transfers)")
        "*InterruptModeration"    = @("1","Enabled (best throughput / CPU)")
        "ITR"                     = @("65535","Adaptive")
        "*NumRssQueues"           = @("@MAXNUM","max RSS queues")
        "*ReceiveBuffers"         = @("@MAXNUM","max receive buffers")
        "*TransmitBuffers"        = @("@MAXNUM","max transmit buffers")
        "*IPChecksumOffloadIPv4"  = @("3","Rx & Tx")
        "*TCPChecksumOffloadIPv4" = @("3","Rx & Tx")
        "*TCPChecksumOffloadIPv6" = @("3","Rx & Tx")
        "*UDPChecksumOffloadIPv4" = @("3","Rx & Tx")
        "*UDPChecksumOffloadIPv6" = @("3","Rx & Tx")
        "*LsoV2IPv4"              = @("1","Enabled")
        "*LsoV2IPv6"              = @("1","Enabled")
        "*RscIPv4"                = @("1","Enabled")
        "*RscIPv6"                = @("1","Enabled")
        "*RSS"                    = @("1","RSS Enabled")
        "*UsoIPv4"                = @("1","Enabled")
        "*UsoIPv6"                = @("1","Enabled")
    }
    GamePC = @{
        "ReduceSpeedOnPowerDown"  = @("0","Disabled")
        "SIPS"                    = @("0","Disabled")
        "SmartPowerDownEnable"    = @("0","Disabled")
        "*EEE"                    = @("0","Disabled")
        "PME"                     = @("0","Disabled")
        "*FlowControl"            = @("0","Disabled (min. jitter)")
        "*InterruptModeration"    = @("0","Disabled (min. latency)")
        "ITR"                     = @("0","Interrupt moderation rate Disable")
        "*RssBaseProcNumber"      = @("0","Maximum RSS queues 2/4")
    }
}

# ===================== INTEL WI-FI =====================
$Presets.Intel.WiFi = @{
    Home = @{
        "UAPSDSupport"             = @("0","Disabled")
        "MimoPowerSaveMode"        = @("0","No SMPS")
        "IbssTxPower"              = @("@HIGH","Maximum TX power")
        "PacketCoalescing"         = @("0","Disabled")
        "SleepModeWoWLAN"          = @("0","Disabled")
        "*DeviceSleepOnDisconnect" = @("0","Disabled")
    }
    WorkLaptop = @{
        "UAPSDSupport"             = @("1","Enabled")
        "ThroughputBooster"        = @("0","Disable")
        "RoamingPreferredBandType" = @("0","None")
        "RoamAggressiveness"       = @("4","High")
        "MimoPowerSaveMode"        = @("1","Auto SMPS")
        "IbssTxPower"              = @("50","Medium")
        "FatChannelIntolerant"     = @("1","Enable")
        "ChannelWidth24"           = @("0","20MHz")
        "ChannelWidth52"           = @("2","80MHz")
        "CtsToItself"              = @("0","RTS/CTS")
        "PacketCoalescing"         = @("1","Enabled")
        "SleepModeWoWLAN"          = @("1","Enabled")
        # extra power-saving options
        "*DeviceSleepOnDisconnect" = @("1","Device sleep on disconnect Enabled")
        "*PMARPOffload"            = @("1","ARP offload Enabled")
        "*PMNSOffload"             = @("1","NS offload Enabled")
        "*PMWiFiRekeyOffload"      = @("1","Re-key offload Enabled")
    }
    MaxBattery = @{
        "UAPSDSupport"             = @("1","U-APSD Enabled")
        "ThroughputBooster"        = @("0","Disable")
        "RoamingPreferredBandType" = @("0","None")
        "RoamAggressiveness"       = @("1","Low (fewer scans)")
        "MimoPowerSaveMode"        = @("1","Auto SMPS")
        "IbssTxPower"              = @("@LOW","Lowest TX power")
        "FatChannelIntolerant"     = @("1","Enable")
        "ChannelWidth24"           = @("0","20MHz")
        "ChannelWidth52"           = @("2","80MHz (finish transfers fast, then idle)")
        "CtsToItself"              = @("1","CTS-to-Self (less overhead)")
        "PacketCoalescing"         = @("1","Enabled")
        "SleepModeWoWLAN"          = @("1","Enabled")
        "*DeviceSleepOnDisconnect" = @("1","Enabled")
        "*PMARPOffload"            = @("1","ARP offload Enabled")
        "*PMNSOffload"             = @("1","NS offload Enabled")
        "*PMWiFiRekeyOffload"      = @("1","Re-key offload Enabled")
        "*WakeOnMagicPacket"       = @("0","Wake-ups off")
        "*WakeOnPattern"           = @("0","Wake-ups off")
    }
    MaxSpeed = @{
        "UAPSDSupport"             = @("0","Disabled")
        "ThroughputBooster"        = @("1","Enable")
        "RoamingPreferredBandType" = @("2","5GHz")
        "RoamAggressiveness"       = @("2","Medium")
        "MimoPowerSaveMode"        = @("0","No SMPS")
        "IbssTxPower"              = @("@HIGH","Maximum TX power")
        "FatChannelIntolerant"     = @("0","Disable")
        "ChannelWidth24"           = @("1","40MHz")
        "ChannelWidth52"           = @("@WIDEST","widest channel (160MHz if supported)")
        "CtsToItself"              = @("1","CTS-to-Self")
        "PacketCoalescing"         = @("0","Disabled")
        "SleepModeWoWLAN"          = @("0","Disabled")
        "*DeviceSleepOnDisconnect" = @("0","Disabled")
    }
    GamePC = @{
        "UAPSDSupport"             = @("0","Disabled")
        "ThroughputBooster"        = @("1","Enable")
        "RoamingPreferredBandType" = @("2","5GHz")
        "RoamAggressiveness"       = @("0","Lowest")
        "MimoPowerSaveMode"        = @("0","No SMPS")
        "IbssTxPower"              = @("100","Maximum")
        "FatChannelIntolerant"     = @("0","Disable")
        "ChannelWidth24"           = @("1","40MHz")
        "ChannelWidth52"           = @("2","80MHz")
        "CtsToItself"              = @("1","CTS-to-Self")
        "PacketCoalescing"         = @("0","Disabled")
        "SleepModeWoWLAN"          = @("0","Disabled")
    }
}

# ===================== REALTEK ETHERNET =====================
# Keys and values verified against the real registry dump (Ndi\params) of the user's
# Realtek PCIe GbE Family Controller card - 100% match.
$Presets.Realtek = @{}
$Presets.Realtek.Ethernet = @{
    Home = @{
        # power-saving OFF only; everything else = driver default
        "*EEE"                = @("0","Disabled")
        "AdvancedEEE"         = @("0","Disabled")
        "EnableGreenEthernet" = @("0","Disabled")
        "GigaLite"            = @("0","Disabled")
        "PowerSavingMode"     = @("0","Disabled")
        "AutoDisableGigabit"  = @("0","Disabled")
    }
    WorkLaptop = @{
        "*FlowControl"              = @("3","Rx & Tx Enabled")
        "*InterruptModeration"      = @("1","Enabled")
        "*NumRssQueues"             = @("1","1 Queue")
    }
    MaxBattery = @{
        "*InterruptModeration"      = @("1","Enabled (fewer CPU wake-ups)")
        "*NumRssQueues"             = @("1","1 Queue")
    }
    MaxSpeed = @{
        "*FlowControl"              = @("3","Rx & Tx Enabled")
        "*InterruptModeration"      = @("1","Enabled (best throughput / CPU)")
        "*NumRssQueues"             = @("@MAXNUM","max RSS queues")
        "*ReceiveBuffers"           = @("@MAXNUM","max receive buffers")
        "*TransmitBuffers"          = @("@MAXNUM","max transmit buffers")
        "*RscIPv4"                  = @("1","Enabled")
        "*RscIPv6"                  = @("1","Enabled")
        "*UsoIPv4"                  = @("1","Enabled")
        "*UsoIPv6"                  = @("1","Enabled")
    }
    GamePC = @{
        "*FlowControl"              = @("0","Disabled (min. jitter)")
        "*InterruptModeration"      = @("0","Disabled (min. latency)")
        "*NumRssQueues"             = @("4","4 Queues")
    }
}
# Realtek Ethernet values shared by every profile except Home (Home = driver defaults)
# (taken 1:1 from your realtekETHERNEt.txt - those lines have no per-column split):
foreach ($p in @("WorkLaptop","GamePC","MaxBattery","MaxSpeed")) {
    $Presets.Realtek.Ethernet[$p]["*EEE"]                    = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["AutoDisableGigabit"]      = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["EnableGreenEthernet"]     = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["GigaLite"]                = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["PowerSavingMode"]         = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["AdvancedEEE"]             = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["S5WakeOnLan"]             = @("0","Shutdown WOL Disabled")
    $Presets.Realtek.Ethernet[$p]["WolShutdownLinkSpeed"]    = @("1","100 Mbps First")
    $Presets.Realtek.Ethernet[$p]["*WakeOnMagicPacket"]      = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["*WakeOnPattern"]          = @("0","Disabled")
    $Presets.Realtek.Ethernet[$p]["*TCPChecksumOffloadIPv4"] = @("3","Rx & Tx Enabled")
    $Presets.Realtek.Ethernet[$p]["*TCPChecksumOffloadIPv6"] = @("3","Rx & Tx Enabled")
    $Presets.Realtek.Ethernet[$p]["*UDPChecksumOffloadIPv4"] = @("3","Rx & Tx Enabled")
    $Presets.Realtek.Ethernet[$p]["*UDPChecksumOffloadIPv6"] = @("3","Rx & Tx Enabled")
    $Presets.Realtek.Ethernet[$p]["*SpeedDuplex"]            = @("0","Auto Negotiation")
    $Presets.Realtek.Ethernet[$p]["*RSS"]                    = @("1","Enabled")
    $Presets.Realtek.Ethernet[$p]["*PriorityVLANTag"]        = @("3","Priority & VLAN Enabled")
    $Presets.Realtek.Ethernet[$p]["*PMARPOffload"]           = @("1","Enabled")
    $Presets.Realtek.Ethernet[$p]["*PMNSOffload"]            = @("1","Enabled")
    $Presets.Realtek.Ethernet[$p]["*LsoV2IPv4"]              = @("1","Enabled")
    $Presets.Realtek.Ethernet[$p]["*LsoV2IPv6"]              = @("1","Enabled")
    $Presets.Realtek.Ethernet[$p]["*JumboPacket"]            = @("1514","Disabled (no jumbo frames)")
    $Presets.Realtek.Ethernet[$p]["*IPChecksumOffloadIPv4"]  = @("3","Rx & Tx Enabled")
}
# Work laptop + Max battery: ALL Realtek power-saving options enabled (override of the shared "0" values above)
foreach ($p in @("WorkLaptop","MaxBattery")) {
    $Presets.Realtek.Ethernet[$p]["*EEE"]                = @("1","Energy Efficient Ethernet Enabled")
    $Presets.Realtek.Ethernet[$p]["AdvancedEEE"]         = @("1","Advanced EEE Enabled")
    $Presets.Realtek.Ethernet[$p]["EnableGreenEthernet"] = @("1","Green Ethernet Enabled")
    $Presets.Realtek.Ethernet[$p]["GigaLite"]            = @("1","Giga Lite Enabled")
    $Presets.Realtek.Ethernet[$p]["PowerSavingMode"]     = @("1","Power Saving Mode Enabled")
    $Presets.Realtek.Ethernet[$p]["AutoDisableGigabit"]  = @("1","Auto Disable Gigabit Enabled")
}

# ===================== REALTEK WI-FI =====================
# Keys and values verified against the real registry dump (Ndi\params) of the user's
# Realtek RTL8822CE 802.11ac PCIe Adapter card - 100% match.
# Important: WakeOnDisconnect has an INVERTED enum (0=Enabled, 1=Disabled)!
$Presets.Realtek.WiFi = @{
    Home = @{
        "WakeOnDisconnect"     = @("1","Sleep on WoWLAN disconnect: Disabled")
        "TxPwrLevel"           = @("@HIGH","Highest TX power")
    }
    WorkLaptop = @{
        "WakeOnDisconnect"     = @("0","Sleep on WoWLAN disconnect: Enabled")
        "RegROAMSensitiveLevel"= @("70","Roaming Aggressiveness: Medium-High")
        "PreferBand"           = @("0","Preferred Band: No Preference")
        "ProtectionMode"       = @("0","RTS/CTS Enabled")
        "b40Intolerant"        = @("1","Fat Channel Intolerant: Enabled")
        "BW40MHzFor2G"         = @("0","2.4GHz: 20MHz Only")
    }
    MaxBattery = @{
        "WakeOnDisconnect"     = @("0","Sleep on WoWLAN disconnect: Enabled")
        "RegROAMSensitiveLevel"= @("85","Roaming Aggressiveness: Lowest (fewer scans)")
        "PreferBand"           = @("0","Preferred Band: No Preference")
        "ProtectionMode"       = @("1","CTS-to-self Enabled")
        "b40Intolerant"        = @("1","Fat Channel Intolerant: Enabled")
        "BW40MHzFor2G"         = @("0","2.4GHz: 20MHz Only")
    }
    MaxSpeed = @{
        "WakeOnDisconnect"     = @("1","Sleep on WoWLAN disconnect: Disabled")
        "RegROAMSensitiveLevel"= @("75","Roaming Aggressiveness: Medium")
        "PreferBand"           = @("2","Preferred Band: 5G first")
        "ProtectionMode"       = @("1","CTS-to-self Enabled")
        "b40Intolerant"        = @("0","Fat Channel Intolerant: Disabled")
        "BW40MHzFor2G"         = @("1","2.4GHz: Auto (40MHz)")
    }
    GamePC = @{
        "WakeOnDisconnect"     = @("1","Sleep on WoWLAN disconnect: Disabled")
        "RegROAMSensitiveLevel"= @("85","Roaming Aggressiveness: Lowest")
        "PreferBand"           = @("2","Preferred Band: 5G first")
        "ProtectionMode"       = @("1","CTS-to-self Enabled")
        "b40Intolerant"        = @("0","Fat Channel Intolerant: Disabled")
        "BW40MHzFor2G"         = @("1","2.4GHz: Auto (40MHz)")
    }
}
# Realtek Wi-Fi values shared by every profile except Home (Home = driver defaults)
# (taken 1:1 from your realtekWIFI.txt - lines with no per-column split):
foreach ($p in @("WorkLaptop","GamePC","MaxBattery","MaxSpeed")) {
    $Presets.Realtek.WiFi[$p]["WirelessMode"]         = @("7","Default (802.11a/b/g + n/ac)")
    $Presets.Realtek.WiFi[$p]["*WakeOnMagicPacket"]   = @("0","Disabled")
    $Presets.Realtek.WiFi[$p]["*WakeOnPattern"]       = @("0","Disabled")
    $Presets.Realtek.WiFi[$p]["TxPwrLevel"]           = @("0","Highest")
    $Presets.Realtek.WiFi[$p]["PreambleMode"]         = @("2","Short & long")
    $Presets.Realtek.WiFi[$p]["ARPOffloadEnable"]     = @("1","Enabled")
    $Presets.Realtek.WiFi[$p]["NSOffloadEnable"]      = @("1","Enabled")
    $Presets.Realtek.WiFi[$p]["MultiChannelFcsMode"]  = @("28","Enabled + Hotspot")
    $Presets.Realtek.WiFi[$p]["GTKOffloadEnable"]     = @("1","Enabled")
    $Presets.Realtek.WiFi[$p]["BW40MHzFor5G"]         = @("1","Auto (80MHz)")
}
# Max battery: lowest TX power (picked by display name; skipped if the driver has no such entry)
$Presets.Realtek.WiFi.MaxBattery["TxPwrLevel"] = @("@LOW","Lowest TX power")

# ===================== COMMON ETHERNET SETTINGS (per your spec) =====================
# Everything NOT listed in a preset table is reset to the driver default first, so the
# values you want ON/OFF are written explicitly here. Existing (tested) table values win:
# a key is only added when the preset does not define it already.
$EthOffloads = [ordered]@{
    "*IPChecksumOffloadIPv4"  = @("3","IPv4 checksum offload Rx & Tx")
    "*TCPChecksumOffloadIPv4" = @("3","TCP checksum offload IPv4 Rx & Tx")
    "*TCPChecksumOffloadIPv6" = @("3","TCP checksum offload IPv6 Rx & Tx")
    "*UDPChecksumOffloadIPv4" = @("3","UDP checksum offload IPv4 Rx & Tx")
    "*UDPChecksumOffloadIPv6" = @("3","UDP checksum offload IPv6 Rx & Tx")
    "*LsoV2IPv4"              = @("1","Large Send Offload v2 IPv4 Enabled")
    "*LsoV2IPv6"              = @("1","Large Send Offload v2 IPv6 Enabled")
    "*RSS"                    = @("1","Receive Side Scaling Enabled")
    "*PMARPOffload"           = @("1","ARP offload Enabled")
    "*PMNSOffload"            = @("1","NS offload Enabled")
}
foreach ($v in @("Intel","Realtek")) {
    foreach ($p in @("Home","WorkLaptop","MaxBattery","MaxSpeed","GamePC")) {
        $tbl = $Presets[$v].Ethernet[$p]
        foreach ($k in $EthOffloads.Keys) { if (-not $tbl.ContainsKey($k)) { $tbl[$k] = $EthOffloads[$k] } }
    }
    # Priority & VLAN: Gaming and Max speed
    foreach ($p in @("GamePC","MaxSpeed")) {
        if (-not $Presets[$v].Ethernet[$p].ContainsKey("*PriorityVLANTag")) {
            $Presets[$v].Ethernet[$p]["*PriorityVLANTag"] = @("3","Priority & VLAN Enabled")
        }
    }
    # Home: flow control ON, interrupt moderation ON
    $Presets[$v].Ethernet.Home["*FlowControl"]       = @("3","Flow control Rx & Tx Enabled")
    $Presets[$v].Ethernet.Home["*InterruptModeration"] = @("1","Interrupt Moderation Enabled")
    # Gaming: flow control OFF, interrupt moderation OFF (already in its table, forced here for safety)
    $Presets[$v].Ethernet.GamePC["*FlowControl"]       = @("0","Disabled (min. jitter)")
    $Presets[$v].Ethernet.GamePC["*InterruptModeration"] = @("0","Disabled (min. latency)")
}
$Presets.Intel.Ethernet.Home["ITR"] = @("65535","Adaptive")

# Work laptop = Home + SOME power saving (not all - link-speed downshifts, Gigabit Lite, ULP and
# wake-on-PME stay OFF because they cause drops / slow reconnects). No RSS queue limit.
$wl = $Presets.Intel.Ethernet.WorkLaptop
foreach ($k in @("ReduceSpeedOnPowerDown","SmartPowerDownEnable","GigaLite","ULPMode","PME","EnablePME")) { $wl[$k] = @("0","Disabled") }
$wl["*EEE"]                     = @("1","Energy Efficient Ethernet Enabled")
$wl["EEELinkAdvertisement"]     = @("1","EEE link advertisement Enabled")
$wl["EnableGreenEthernet"]      = @("1","Green Ethernet Enabled")
$wl["SIPS"]                     = @("1","System Idle Power Saver Enabled")
$wl["AutoPowerSaveModeEnabled"] = @("1","Auto power save Enabled")
$wl["*FlowControl"]             = @("3","Flow control Rx & Tx Enabled")
$wl["*InterruptModeration"]     = @("1","Interrupt Moderation Enabled")
$wl["ITR"]                      = @("65535","Adaptive")
foreach ($k in @("*RssBaseProcNumber","*NumRssQueues")) { if ($wl.ContainsKey($k)) { $wl.Remove($k) } }

$wr = $Presets.Realtek.Ethernet.WorkLaptop
foreach ($k in @("AdvancedEEE","GigaLite","AutoDisableGigabit")) { $wr[$k] = @("0","Disabled") }
$wr["*EEE"]                = @("1","Energy Efficient Ethernet Enabled")
$wr["EnableGreenEthernet"] = @("1","Green Ethernet Enabled")
$wr["PowerSavingMode"]     = @("1","Power Saving Mode Enabled")
$wr["*FlowControl"]        = @("3","Flow control Rx & Tx Enabled")
$wr["*InterruptModeration"] = @("1","Interrupt Moderation Enabled")
if ($wr.ContainsKey("*NumRssQueues")) { $wr.Remove("*NumRssQueues") }

# ===================== OPTIMAL GAMING =====================
# Ethernet : the Home table (every power-saving option OFF) + Interrupt Moderation ON.
#            Nothing exotic - no offload games, no disabled flow control, no registry hacks.
# Wi-Fi    : there is no interrupt moderation on Wi-Fi, so the Gaming Wi-Fi table is used.
# Like Home, this preset first resets the adapter's advanced properties to driver defaults,
# so leftovers of an earlier "Gaming" run (moderation off, flow control off...) are gone.
function Copy-PresetTable {
    param($Src)
    $c = @{}
    foreach ($k in $Src.Keys) { $c[$k] = $Src[$k] }
    return $c
}
foreach ($v in @("Intel","Realtek")) {
    $e = Copy-PresetTable $Presets[$v].Ethernet.GamePC
    $e["*InterruptModeration"] = @("1","Interrupt Moderation Enabled")
    if ($v -eq "Intel") { $e["ITR"] = @("65535","Adaptive") }
    $Presets[$v].Ethernet.OptGame = $e
    $Presets[$v].WiFi.OptGame     = Copy-PresetTable $Presets[$v].WiFi.GamePC
}

$ProfileNames = @{
    "1" = "Home"
    "2" = "WorkLaptop"
    "3" = "GamePC"
    "4" = "OptGame"
    "5" = "MaxBattery"
    "6" = "MaxSpeed"
}
$ProfileLabels = @{
    "Home"       = "Home (power saving OFF, offloads + RSS ON, flow control + moderation ON)"
    "WorkLaptop" = "Work laptop (Home + some power saving)"
    "GamePC"     = "Gaming (lowest ping)"
    "OptGame"    = "Optimal gaming (Gaming preset + Interrupt Moderation ON)"
    "MaxBattery" = "Maximum battery life"
    "MaxSpeed"   = "Maximum speed (throughput)"
}

# ---------------------------------------------------------------------
# Windows-level power management per profile
# (Device Manager -> adapter -> Power Management + power plan)
# ---------------------------------------------------------------------
$PmProfiles = @{
    WorkLaptop = @{
        Props = [ordered]@{
            ArpOffload              = "Enabled"
            NSOffload               = "Enabled"
            RsnRekeyOffload         = "Enabled"
            D0PacketCoalescing      = "Enabled"
            DeviceSleepOnDisconnect = "Enabled"
            SelectiveSuspend        = "Enabled"
        }
        AllowPowerOff = $true      # "Allow the computer to turn off this device to save power"
        WifiPlanMode  = 3          # power plan -> Wireless Adapter Settings -> Maximum Power Saving
    }
    Home = @{
        Props = [ordered]@{
            D0PacketCoalescing      = "Disabled"
            DeviceSleepOnDisconnect = "Disabled"
            SelectiveSuspend        = "Disabled"
        }
        AllowPowerOff = $false     # "Allow the computer to turn off this device" -> OFF
        WifiPlanMode  = 0          # power plan -> Wireless Adapter Settings -> Maximum Performance
    }
    MaxBattery = @{
        Props = [ordered]@{
            ArpOffload              = "Enabled"
            NSOffload               = "Enabled"
            RsnRekeyOffload         = "Enabled"
            D0PacketCoalescing      = "Enabled"
            DeviceSleepOnDisconnect = "Enabled"
            SelectiveSuspend        = "Enabled"
            WakeOnMagicPacket       = "Disabled"
            WakeOnPattern           = "Disabled"
        }
        AllowPowerOff = $true
        WifiPlanMode  = 3
    }
    MaxSpeed = @{
        Props = [ordered]@{
            D0PacketCoalescing      = "Disabled"
            DeviceSleepOnDisconnect = "Disabled"
            SelectiveSuspend        = "Disabled"
        }
        AllowPowerOff = $false
        WifiPlanMode  = 0
    }
}
$PmProfiles.OptGame = $PmProfiles.Home     # same Windows-level power management as Home


function Open-AdapterKey {
    param($Adapter)
    $path = Get-AdapterRegistryPath $Adapter
    if (-not $path) { return $null }
    $sub = $path -replace '^HKEY_LOCAL_MACHINE\\', ''
    return [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($sub, $true)
}

function Apply-PowerMgmt {
    param($Adapter, [string]$ProfileKey)
    if (-not $PmProfiles.ContainsKey($ProfileKey)) { return }
    $cfg  = $PmProfiles[$ProfileKey]
    $kind = Get-AdapterKind $Adapter
    Write-Sub "Step 3/3 - Windows power management" Cyan

    $pm = Get-NetAdapterPowerManagement -Name $Adapter.Name -ErrorAction SilentlyContinue
    foreach ($k in $cfg.Props.Keys) {
        $want = $cfg.Props[$k]
        $cur  = if ($pm) { [string]$pm.$k } else { "" }
        if (-not $cur -or $cur -eq "Unsupported") {
            Write-Status "SKIP" "Yellow" ("{0,-26} (unsupported by this adapter)" -f $k)
        } elseif ($cur -eq $want) {
            Write-Status "=   " "DarkGray" ("{0,-26} = {1}" -f $k, $want) "(already set)"
        } else {
            try {
                $splat = @{ Name = $Adapter.Name; NoRestart = $true }
                $splat[$k] = $want
                Set-NetAdapterPowerManagement @splat -ErrorAction Stop
                Write-Status "OK  " "Green" ("{0,-26} -> {1}" -f $k, $want)
            } catch {
                Write-Status "FAIL" "Red" ("{0,-26} {1}" -f $k, $_.Exception.Message)
            }
        }
    }

    if ($null -ne $cfg.AllowPowerOff) {
        $key = Open-AdapterKey $Adapter
        if ($key) {
            try {
                # PnPCapabilities: 0 = "allow the computer to turn off this device" ON, 24 = OFF
                $key.SetValue("PnPCapabilities", $(if ($cfg.AllowPowerOff) { 0 } else { 24 }), [Microsoft.Win32.RegistryValueKind]::DWord)
                Write-Status "OK  " "Green" ("PnPCapabilities              -> Windows {0} turn the device off" -f $(if ($cfg.AllowPowerOff) { "MAY" } else { "may NOT" }))
            } catch { Write-Status "FAIL" "Red" ("PnPCapabilities  " + $_.Exception.Message) }
            $key.Close()
        }
    }

    if ($kind -eq "WiFi" -and $null -ne $cfg.WifiPlanMode) {
        # SUB_WIRELESS = 19cbb8fa-..., POWERSAVING = 12bbebe6-... (0 max performance .. 3 max power saving)
        try {
            & powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $cfg.WifiPlanMode | Out-Null
            & powercfg /setdcvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $cfg.WifiPlanMode | Out-Null
            & powercfg /setactive SCHEME_CURRENT | Out-Null
            Write-Status "OK  " "Green" ("Power plan: Wireless Adapter power saving level {0} (AC + battery; 0 = max performance, 3 = max saving)" -f $cfg.WifiPlanMode)
        } catch { Write-Status "FAIL" "Red" ("powercfg  " + $_.Exception.Message) }
    }
}

# ---------------------------------------------------------------------
# Apply a preset to a specific adapter
# ---------------------------------------------------------------------
function Apply-Preset {
    param($Adapter, [string]$ProfileKey)

    $kind   = Get-AdapterKind   $Adapter
    $vendor = Get-AdapterVendor $Adapter

    Write-Head "$($Adapter.Name) [$vendor $kind] -> $($ProfileLabels[$ProfileKey])"

    if ($vendor -eq "Unknown") {
        Write-Host "  Vendor could not be determined (not Intel/Realtek). Skipped." -ForegroundColor Red
        return
    }
    if (-not $Presets.ContainsKey($vendor) -or -not $Presets[$vendor].ContainsKey($kind)) {
        Write-Host "  No preset for $vendor $kind." -ForegroundColor Red
        return
    }

    # ---- step 1: everything back to driver defaults, so the preset always starts from scratch
    Write-Sub "Step 1/3 - reset to defaults" Cyan
    try {
        Reset-NetAdapterAdvancedProperty -Name $Adapter.Name -DisplayName "*" -NoRestart -ErrorAction Stop
        Write-Status "OK  " "Green" "All adapter properties reset to driver defaults"
    } catch {
        Write-Status "FAIL" "Red" ("Reset to defaults: " + $_.Exception.Message)
    }
    $key = Open-AdapterKey $Adapter
    if ($key) {
        try {
            $key.DeleteValue("PnPCapabilities", $false)
            Write-Status "OK  " "Green" "PnPCapabilities reset (Windows may turn the device off - default)"
        } catch {}
        $key.Close()
    }

    # ---- step 2: the preset table
    Write-Sub "Step 2/3 - preset properties" Cyan
    $table = $Presets[$vendor][$kind][$ProfileKey]
    foreach ($kw in $table.Keys) {
        $val = $table[$kw][0]
        $cmt = $table[$kw][1]
        Set-Prop $Adapter.Name $kw $val $cmt
    }

    # ---- step 3: Windows power management
    Apply-PowerMgmt $Adapter $ProfileKey

    # values were written with -NoRestart: one restart at the end instead of one per property
    try {
        Write-Sub "Restarting the adapter so everything takes effect..." DarkGray
        Restart-NetAdapter -Name $Adapter.Name -ErrorAction Stop
    } catch {
        Write-Host "   Could not restart the adapter automatically - toggle it off/on or reboot the PC." -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------------
# Find the active adapter (for auto mode)
# ---------------------------------------------------------------------
function Get-ActiveAdapter {
    $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object -Property RouteMetric | Select-Object -First 1

    $adapter = $null
    if ($defaultRoute) {
        $adapter = Get-NetAdapter | Where-Object {
            $_.ifIndex -eq $defaultRoute.ifIndex -and $_.Status -eq 'Up'
        } | Select-Object -First 1
    }
    if (-not $adapter) {
        $adapter = Get-NetAdapter | Where-Object {
            $_.Status -eq 'Up' -and $_.Virtual -eq $false
        } | Sort-Object -Property @{Expression = { $_.InterfaceMetric } } | Select-Object -First 1
    }
    return $adapter
}

function Get-AllPhysicalAdapters {
    Get-NetAdapter | Where-Object { $_.Virtual -eq $false } | Sort-Object Name
}

# ---------------------------------------------------------------------
# Manual adapter selection (list)
# ---------------------------------------------------------------------
function Select-AdapterManual {
    $all = @(Get-AllPhysicalAdapters)
    if ($all.Count -eq 0) {
        Write-Host "  No adapters found." -ForegroundColor Red
        return $null
    }
    Write-Head "Available adapters"
    Write-Host ""
    for ($i = 0; $i -lt $all.Count; $i++) {
        $a = $all[$i]
        $k = Get-AdapterKind $a
        $v = Get-AdapterVendor $a
        $kTxt   = if ($k -eq "WiFi") { "Wi-Fi" } else { "Ethernet" }
        $kColor = if ($k -eq "WiFi") { "Magenta" } else { "Blue" }
        $vColor = if ($v -eq "Intel") { "Cyan" } elseif ($v -eq "Realtek") { "Yellow" } else { "Red" }
        $sColor = if ($a.Status -eq "Up") { "Green" } else { "DarkGray" }

        Write-Host "    [" -ForegroundColor DarkGray -NoNewline
        Write-Host ($i + 1) -ForegroundColor Yellow -NoNewline
        Write-Host "] " -ForegroundColor DarkGray -NoNewline
        Write-Host ("{0,-26}" -f $a.Name) -ForegroundColor White -NoNewline
        Write-Host ("{0,-9}" -f $v) -ForegroundColor $vColor -NoNewline
        Write-Host ("{0,-10}" -f $kTxt) -ForegroundColor $kColor -NoNewline
        Write-Host $a.Status -ForegroundColor $sColor
    }
    Write-MenuItem "0" "Back" "" "DarkGray"
    $sel = ([string](Read-Host "`n  Adapter number")).Trim()
    if ($sel -eq "0" -or -not $sel) { return $null }
    $idx = 0
    if (-not [int]::TryParse($sel, [ref]$idx)) { Write-Host "  Invalid number." -ForegroundColor Red; return $null }
    $idx--
    if ($idx -lt 0 -or $idx -ge $all.Count) {
        Write-Host "  Invalid number." -ForegroundColor Red
        return $null
    }
    return $all[$idx]
}

# =====================================================================
#  DNS: pick the fastest server (DNS Jumper style)
#  The server list is EMBEDDED in the script (no DnsJumper.ini needed).
#  DNS queries go out over UDP/53 to all servers in parallel, results are
#  ranked by response time, the chosen server is applied to the adapter.
#  Groups: Default = general purpose (some with ad blocking)
#          Family  = adult-content filtering
#          Secure  = malware / phishing blocking
# =====================================================================
$script:BuiltInDns = @(
    # ---------------- IPv4 / Default ----------------
    @("IPv4","Default","US - Google Public DNS","8.8.8.8","8.8.4.4"),
    @("IPv4","Default","US - OpenDNS","208.67.222.222","208.67.220.220"),
    @("IPv4","Default","US - OpenDNS - 2","208.67.222.220","208.67.220.222"),
    @("IPv4","Default","RU - Yandex","77.88.8.1","77.88.8.8"),
    @("IPv4","Default","AU - Cloudflare","1.1.1.1","1.0.0.1"),
    @("IPv4","Default","US - Norton ConnectSafe Basic","199.85.126.10","199.85.127.10"),
    @("IPv4","Default","US - Level 3 - A","209.244.0.3","209.244.0.4"),
    @("IPv4","Default","US - Level 3 - B","4.2.2.1","4.2.2.2"),
    @("IPv4","Default","US - Level 3 - C","4.2.2.3","4.2.2.4"),
    @("IPv4","Default","US - Level 3 - D","4.2.2.5","4.2.2.6"),
    @("IPv4","Default","US - Comodo Secure","8.26.56.26","8.20.247.20"),
    @("IPv4","Default","US - Dyn","216.146.35.35","216.146.36.36"),
    @("IPv4","Default","US - Norton DNS","198.153.192.1","198.153.194.1"),
    @("IPv4","Default","US - Comodo","156.154.70.22","156.154.71.22"),
    @("IPv4","Default","US - VeriSign Public DNS","64.6.64.6","64.6.65.6"),
    @("IPv4","Default","US - Qwest","205.171.3.65","205.171.2.65"),
    @("IPv4","Default","RU - Safe DNS","195.46.39.39","195.46.39.40"),
    @("IPv4","Default","US - UltraDNS","204.69.234.1","204.74.101.1"),
    @("IPv4","Default","GB - Zen Internet","212.23.8.1","212.23.3.1"),
    @("IPv4","Default","GB - Orange DNS","195.92.195.94","195.92.195.95"),
    @("IPv4","Default","US - Hurricane Electric","74.82.42.42",""),
    @("IPv4","Default","US - Neustar 1","156.154.70.1","156.154.71.1"),
    @("IPv4","Default","US - Neustar 2","156.154.70.5","156.154.71.5"),
    @("IPv4","Default","CY - AdGuard","94.140.14.14","94.140.15.15"),
    @("IPv4","Default","US - Quad9 Security","9.9.9.9","149.112.112.112"),
    @("IPv4","Default","US - Quad9 No Security","9.9.9.10","149.112.112.10"),
    @("IPv4","Default","US - NextDNS","45.90.28.230","45.90.30.230"),
    @("IPv4","Default","DE - DNS4EU","86.54.11.100","86.54.11.200"),
    @("IPv4","Default","SE - Mullvad DNS","194.242.2.2",""),
    @("IPv4","Default","SE - Mullvad DNS (ad blocking)","194.242.2.3",""),
    @("IPv4","Default","CA - Control D (unfiltered)","76.76.2.0","76.76.10.0"),
    @("IPv4","Default","CA - Control D (ads + trackers)","76.76.2.2","76.76.10.2"),
    @("IPv4","Default","CY - AdGuard Non-filtering","94.140.14.140","94.140.14.141"),
    @("IPv4","Default","DK - UncensoredDNS","91.239.100.100","89.233.43.71"),
    @("IPv4","Default","LU - Gcore DNS","95.85.95.85","2.56.220.2"),
    @("IPv4","Default","DE - DNS.WATCH","84.200.69.80","84.200.70.40"),
    @("IPv4","Default","DE - Digitale Gesellschaft","185.95.218.42","185.95.218.43"),
    @("IPv4","Default","CZ - CZ.NIC ODVR","193.17.47.1","185.43.135.1"),
    @("IPv4","Default","CH - Switch","130.59.31.248","130.59.31.251"),
    @("IPv4","Default","DE - DNS.SB","185.222.222.222","45.11.45.11"),
    @("IPv4","Default","US - Alternate DNS","76.76.19.19","76.223.122.150"),
    @("IPv4","Default","US - SmartViper","208.76.50.50","208.76.51.51"),
    @("IPv4","Default","DE - LibreDNS","116.202.176.26",""),
    @("IPv4","Default","CA - CIRA Canadian Shield Private","149.112.121.10","149.112.122.10"),
    @("IPv4","Default","EU - DNS4EU (unfiltered)","86.54.11.1","86.54.11.201"),
    @("IPv4","Default","TW - Quad101","101.101.101.101","101.102.103.104"),
    @("IPv4","Default","CN - AliDNS","223.5.5.5","223.6.6.6"),
    @("IPv4","Default","CN - 114DNS","114.114.114.114","114.114.115.115"),
    @("IPv4","Default","CN - DNSPod","119.29.29.29","182.254.116.116"),
    @("IPv4","Default","US - Freenom World","80.80.80.80","80.80.81.81"),
    # ---------------- IPv4 / Family ----------------
    @("IPv4","Family","US - OpenDNS Family","208.67.222.123","208.67.220.123"),
    @("IPv4","Family","US - Norton ConnectSafe Family","199.85.126.30","199.85.127.30"),
    @("IPv4","Family","RU - Yandex Family","77.88.8.7","77.88.8.3"),
    @("IPv4","Family","AU - Cloudflare Malware + Adult Blocking","1.1.1.3","1.0.0.3"),
    @("IPv4","Family","IE - CleanBrowsing Family","185.228.168.168","185.228.169.168"),
    @("IPv4","Family","IE - CleanBrowsing Adult Filter","185.228.168.10","185.228.169.11"),
    @("IPv4","Family","US - Neustar Family Secure","156.154.70.3","156.154.71.3"),
    @("IPv4","Family","US - Neustar Business Secure","156.154.70.4","156.154.71.4"),
    @("IPv4","Family","CY - AdGuard Family","94.140.14.15","94.140.15.16"),
    @("IPv4","Family","DE - DNS4EU","86.54.11.11","86.54.11.211"),
    @("IPv4","Family","CA - Control D Family","76.76.2.4","76.76.10.4"),
    @("IPv4","Family","CA - CIRA Canadian Shield Family","149.112.121.30","149.112.122.30"),
    # ---------------- IPv4 / Secure ----------------
    @("IPv4","Secure","US - Norton ConnectSafe Secure","199.85.126.20","199.85.127.20"),
    @("IPv4","Secure","RU - Yandex Safe","77.88.8.88","77.88.8.2"),
    @("IPv4","Secure","AU - Cloudflare Malware Blocking","1.1.1.2","1.0.0.2"),
    @("IPv4","Secure","US - Comodo Secure","8.26.56.26","8.20.247.20"),
    @("IPv4","Secure","IE - CleanBrowsing Secure","185.228.168.9","185.228.169.9"),
    @("IPv4","Secure","US - Neustar Threat Protection","156.154.70.2","156.154.71.2"),
    @("IPv4","Secure","DE - DNS4EU","86.54.11.13","86.54.11.213"),
    @("IPv4","Secure","CA - Control D Malware Blocking","76.76.2.1","76.76.10.1"),
    @("IPv4","Secure","CA - CIRA Canadian Shield Protected","149.112.121.20","149.112.122.20"),
    @("IPv4","Secure","US - Quad9 Security + ECS","9.9.9.11","149.112.112.11"),
    # ---------------- IPv6 / Default ----------------
    @("IPv6","Default","US - Google Public DNS","2001:4860:4860::8888","2001:4860:4860::8844"),
    @("IPv6","Default","US - OpenDNS Sandbox","2620:0:ccc::2","2620:0:ccd::2"),
    @("IPv6","Default","RU - Yandex DNS","2a02:6b8::feed:0ff","2a02:6b8:0:1::feed:0ff"),
    @("IPv6","Default","AU - Cloudflare","2606:4700:4700::1111","2606:4700:4700::1001"),
    @("IPv6","Default","DK - Censurfridns","2001:67c:28a4::","2a01:3a0:53:53::"),
    @("IPv6","Default","US - Cesidian Root","2001:470:6c:521::2","2001:470:6d:521::1"),
    @("IPv6","Default","US - DNS WATCH","2001:1608:10:25::1c04:b12f","2001:1608:10:25::9249:d69b"),
    @("IPv6","Default","US - FDN","2001:910:800::12","2001:910:800::40"),
    @("IPv6","Default","US - Neustar 1","2610:a1:1018::1","2610:a1:1019::1"),
    @("IPv6","Default","US - Neustar 2","2610:a1:1018::5","2610:a1:1019::5"),
    @("IPv6","Default","CY - AdGuard","2a10:50c0::ad1:ff","2a10:50c0::ad2:ff"),
    @("IPv6","Default","US - Quad9 Security","2620:fe::fe","2620:fe::9"),
    @("IPv6","Default","US - Quad9 No Security","2620:fe::10","2620:fe::fe:10"),
    @("IPv6","Default","US - NextDNS","2a07:a8c0::46:1af1","2a07:a8c1::46:1af1"),
    @("IPv6","Default","DE - DNS4EU","2a13:1001::86:54:11:100","2a13:1001::86:54:11:200"),
    @("IPv6","Default","SE - Mullvad DNS","2a07:e340::2",""),
    @("IPv6","Default","CA - Control D (unfiltered)","2606:1a40::","2606:1a40:1::"),
    @("IPv6","Default","CY - AdGuard Non-filtering","2a10:50c0::1:ff","2a10:50c0::2:ff"),
    @("IPv6","Default","US - OpenDNS","2620:119:35::35","2620:119:53::53"),
    @("IPv6","Default","US - VeriSign Public DNS","2620:74:1b::1:1","2620:74:1c::2:2"),
    @("IPv6","Default","DE - DNS.SB","2a09::","2a11::"),
    @("IPv6","Default","CA - CIRA Canadian Shield Private","2620:10a:80bb::10","2620:10a:80bc::10"),
    @("IPv6","Default","EU - DNS4EU (unfiltered)","2a13:1001::86:54:11:1","2a13:1001::86:54:11:201"),
    @("IPv6","Default","CZ - CZ.NIC ODVR","2001:148:f::1","2001:148:f::2"),
    @("IPv6","Default","CH - Switch","2001:620:0:ff::2","2001:620:0:ff::3"),
    # ---------------- IPv6 / Family ----------------
    @("IPv6","Family","RU - Yandex Family","2a02:6b8::feed:a11","2a02:6b8:0:1::feed:a11"),
    @("IPv6","Family","AU - Cloudflare Malware + Adult Blocking","2606:4700:4700::1113","2606:4700:4700::1003"),
    @("IPv6","Family","IE - CleanBrowsing Family","2a0d:2a00:1::","2a0d:2a00:2::"),
    @("IPv6","Family","IE - CleanBrowsing Adult Filter","2a0d:2a00:1::1","2a0d:2a00:2::1"),
    @("IPv6","Family","US - Neustar Family Secure","2610:a1:1018::3","2610:a1:1019::3"),
    @("IPv6","Family","US - Neustar Business Secure","2610:a1:1018::4","2610:a1:1019::4"),
    @("IPv6","Family","CY - AdGuard Family","2a10:50c0::bad1:ff","2a10:50c0::bad2:ff"),
    @("IPv6","Family","DE - DNS4EU","2a13:1001::86:54:11:11","2a13:1001::86:54:11:211"),
    @("IPv6","Family","CA - Control D Family","2606:1a40::4","2606:1a40:1::4"),
    @("IPv6","Family","CA - CIRA Canadian Shield Family","2620:10a:80bb::30","2620:10a:80bc::30"),
    # ---------------- IPv6 / Secure ----------------
    @("IPv6","Secure","RU - Yandex Safe","2a02:6b8::feed:bad","2a02:6b8:0:1::feed:bad"),
    @("IPv6","Secure","AU - Cloudflare Malware Blocking","2606:4700:4700::1112","2606:4700:4700::1002"),
    @("IPv6","Secure","IE - CleanBrowsing Secure","2a0d:2a00:1::2","2a0d:2a00:2::2"),
    @("IPv6","Secure","US - Neustar Threat Protection","2610:a1:1018::2","2610:a1:1019::2"),
    @("IPv6","Secure","DE - DNS4EU","2a13:1001::86:54:11:13","2a13:1001::86:54:11:213"),
    @("IPv6","Secure","CA - Control D Malware Blocking","2606:1a40::1","2606:1a40:1::1"),
    @("IPv6","Secure","CA - CIRA Canadian Shield Protected","2620:10a:80bb::20","2620:10a:80bc::20"),
    @("IPv6","Secure","US - Quad9 Security + ECS","2620:fe::11","2620:fe::fe:11")
)

function Get-DnsServerSet {
    $list = @(foreach ($e in $script:BuiltInDns) {
        [pscustomobject]@{ Family = $e[0]; Group = $e[1]; Name = $e[2]; Primary = $e[3]; Secondary = $e[4] }
    })
    return [pscustomobject]@{ Servers = $list; Domain = "www.google.com"; Timeout = 700 }
}

function Test-DnsAddresses {
    # Parallel UDP DNS probes. Returns hashtable: ip -> median RTT in ms ($null = no valid answer)
    param([string[]]$Ips, [string]$Domain, [int]$TimeoutMs, [int]$Tries = 3)

    $probe = {
        param($Ip, $Domain, $TimeoutMs, $Tries)
        $times = New-Object System.Collections.Generic.List[double]
        try {
            $addr = [System.Net.IPAddress]::Parse($Ip)
            $q = New-Object System.Collections.Generic.List[byte]
            $q.AddRange([byte[]](0x12,0x34, 0x01,0x00, 0x00,0x01, 0x00,0x00, 0x00,0x00, 0x00,0x00))   # header: RD=1, QDCOUNT=1
            foreach ($label in $Domain.Split(".")) {
                $b = [System.Text.Encoding]::ASCII.GetBytes($label)
                $q.Add([byte]$b.Length)
                $q.AddRange($b)
            }
            $q.AddRange([byte[]](0x00, 0x00,0x01, 0x00,0x01))                                          # root, QTYPE=A, QCLASS=IN
            $pkt = $q.ToArray()
            for ($i = 0; $i -lt $Tries; $i++) {
                $sock = New-Object System.Net.Sockets.Socket($addr.AddressFamily, [System.Net.Sockets.SocketType]::Dgram, [System.Net.Sockets.ProtocolType]::Udp)
                try {
                    $sock.ReceiveTimeout = $TimeoutMs
                    $sock.SendTimeout    = $TimeoutMs
                    $sock.Connect($addr, 53)
                    $pkt[0] = [byte](Get-Random -Maximum 256)
                    $pkt[1] = [byte](Get-Random -Maximum 256)
                    $buf = New-Object byte[] 4096
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    [void]$sock.Send($pkt)
                    $n = $sock.Receive($buf)
                    $sw.Stop()
                    $idOk    = ($buf[0] -eq $pkt[0]) -and ($buf[1] -eq $pkt[1])
                    $rcodeOk = (($buf[3] -band 0x0F) -eq 0)
                    $hasAns  = (($buf[6] -ne 0) -or ($buf[7] -ne 0))
                    if ($n -ge 12 -and $idOk -and $rcodeOk -and $hasAns) { $times.Add($sw.Elapsed.TotalMilliseconds) }
                } catch {} finally { $sock.Close() }
            }
        } catch {}
        $times.ToArray()
    }

    $pool = [runspacefactory]::CreateRunspacePool(1, 16)
    $pool.Open()
    $jobs = @{}
    foreach ($ip in $Ips) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($probe.ToString()).AddArgument($ip).AddArgument($Domain).AddArgument($TimeoutMs).AddArgument($Tries)
        $jobs[$ip] = @{ PS = $ps; Handle = $ps.BeginInvoke() }
    }

    $total = $jobs.Count
    do {
        $done = @($jobs.Values | Where-Object { $_.Handle.IsCompleted }).Count
        Write-Progress -Activity "Testing DNS servers ($Domain)" -Status "$done / $total" -PercentComplete ([int](100 * $done / [Math]::Max(1, $total)))
        Start-Sleep -Milliseconds 150
    } while ($done -lt $total)
    Write-Progress -Activity "Testing DNS servers" -Completed

    $result = @{}
    foreach ($ip in $jobs.Keys) {
        $vals = @()
        try { $vals = @($jobs[$ip].PS.EndInvoke($jobs[$ip].Handle) | ForEach-Object { [double]$_ }) } catch {}
        if ($vals.Count -gt 0) {
            $sorted = @($vals | Sort-Object)
            $result[$ip] = $sorted[[int][Math]::Floor(($sorted.Count - 1) / 2)]     # median
        } else {
            $result[$ip] = $null
        }
        $jobs[$ip].PS.Dispose()
    }
    $pool.Close(); $pool.Dispose()
    return $result
}

function Get-MsColor($ms) {
    if ($null -eq $ms) { return "Red" }
    if ($ms -lt 30)    { return "Green" }
    if ($ms -lt 80)    { return "Yellow" }
    return "DarkYellow"
}

function Show-DnsRanking {
    param($Rows)
    Write-Host ""
    Write-Host ("   {0,3}  {1,-40} {2,9} {3,9}   {4}" -f "#", "Server", "Primary", "Secondary", "Addresses") -ForegroundColor DarkGray
    $n = 0
    foreach ($r in $Rows) {
        $n++
        $p = if ($null -ne $r.PrimaryMs)   { "{0,6:N0} ms" -f $r.PrimaryMs }   else { "   timeout" }
        $s = if (-not $r.Secondary)        { "         -" }
                elseif ($null -ne $r.SecondaryMs) { "{0,6:N0} ms" -f $r.SecondaryMs } else { "   timeout" }
        Write-Host ("   {0,3}  " -f $n) -ForegroundColor White -NoNewline
        Write-Host ("{0,-40} " -f $r.Name) -ForegroundColor White -NoNewline
        Write-Host $p -ForegroundColor (Get-MsColor $r.PrimaryMs) -NoNewline
        Write-Host " " -NoNewline
        $sc = if ($r.Secondary) { Get-MsColor $r.SecondaryMs } else { "DarkGray" }
        Write-Host $s -ForegroundColor $sc -NoNewline
        $addr = $r.Primary; if ($r.Secondary) { $addr += ", " + $r.Secondary }
        Write-Host ("   " + $addr) -ForegroundColor DarkGray
    }
}

function Select-TargetAdapter {
    Write-Head "Adapter"
    Write-Host ""
    Write-MenuItem "1" "Active" "auto-detected"
    Write-MenuItem "2" "From list" "choose manually"
    Write-MenuItem "0" "Back" "" "DarkGray"
    $c = Read-Choice
    if ($c -eq "1") {
        $a = Get-ActiveAdapter
        if (-not $a) { Write-Host "  No active adapter found." -ForegroundColor Red; return $null }
        Write-Sub ("Adapter: {0}  [{1}]" -f $a.Name, $a.InterfaceDescription) White
        return $a
    }
    elseif ($c -eq "2") { return Select-AdapterManual }
    return $null
}

function Get-DnsProvider {
    # "US - Google Public DNS" -> "google", "AU - Cloudflare Malware Blocking" -> "cloudflare"
    param([string]$Name)
    $n = $Name
    $i = $n.IndexOf(" - ")
    if ($i -ge 0) { $n = $n.Substring($i + 3) }
    return ($n.Trim().Split(" ")[0]).ToLower()
}

function Resolve-DnsPick {
    # token = list number OR part of a server name (fastest answering match wins)
    param([string]$Token, $Rows)
    $i = 0
    if ([int]::TryParse($Token, [ref]$i)) {
        if ($i -ge 1 -and $i -le $Rows.Count) { return $Rows[$i - 1] }
        return $null
    }
    $m = @($Rows | Where-Object { $_.Name.IndexOf($Token, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($m.Count -eq 0) { return $null }
    $a = @($m | Where-Object { $null -ne $_.PrimaryMs })
    if ($a.Count -gt 0) { return $a[0] }
    return $m[0]
}

function Invoke-DnsBenchmark {
    param($Adapter)

    Write-Head "What to test"
    Write-Host "  IP version:  1) IPv4   2) IPv6   0) Back" -ForegroundColor Gray
    $v = Read-Host "`n  Your choice"
    if ($v -eq "1") { $family = "IPv4" } elseif ($v -eq "2") { $family = "IPv6" } else { return }

    Write-Host "  Group:  1) Default   2) Family (filtered)   3) Secure (malware blocking)   4) All" -ForegroundColor Gray
    $g = Read-Host "`n  Your choice"
    $groups = switch ($g) { "1" { @("Default") } "2" { @("Family") } "3" { @("Secure") } "4" { @("Default","Family","Secure") } default { return } }

    $set = Get-DnsServerSet
    $list = @($set.Servers | Where-Object { $_.Family -eq $family -and $groups -contains $_.Group })
    if ($list.Count -eq 0) { Write-Host "  No servers in this selection." -ForegroundColor Red; return }

    # same Name+Primary can appear in several groups (e.g. Comodo Secure) - test once
    $list = @($list | Group-Object Name, Primary | ForEach-Object { $_.Group[0] })

    $ips = @($list | ForEach-Object { $_.Primary; if ($_.Secondary) { $_.Secondary } } | Select-Object -Unique)
    Write-Head ("Testing {0} {1} servers ({2} addresses) via {3}" -f $list.Count, $family, $ips.Count, $set.Domain)
    Write-Sub ("3 queries per address, timeout {0} ms, median is used" -f $set.Timeout) DarkGray
    $res = Test-DnsAddresses -Ips $ips -Domain $set.Domain -TimeoutMs $set.Timeout -Tries 3

    $rows = foreach ($s in $list) {
        $pm = $res[$s.Primary]
        $sm = if ($s.Secondary) { $res[$s.Secondary] } else { $null }
        # Rank by the PRIMARY address (it is the one that is queried first and the one used in mixed pairs);
        # the secondary only breaks ties. A dead primary goes behind every healthy server.
        if ($null -ne $pm) {
            $score = $pm
            if ($s.Secondary) { if ($null -ne $sm) { $score += $sm / 1000 } else { $score += 0.5 } }
        } elseif ($null -ne $sm) { $score = 100000 + $sm }
        else { $score = [double]::MaxValue }
        [pscustomobject]@{
            Name = $s.Name; Primary = $s.Primary; Secondary = $s.Secondary
            PrimaryMs = $pm; SecondaryMs = $sm; Score = $score
        }
    }
    $rows = @($rows | Sort-Object Score)
    Show-DnsRanking $rows

    $alive = @($rows | Where-Object { $null -ne $_.PrimaryMs })
    if ($alive.Count -eq 0) {
        Write-Host "`n  No server answered." -ForegroundColor Red
        if ($family -eq "IPv6") { Write-Host "  (this network probably has no working IPv6)" -ForegroundColor DarkGray }
        return
    }

    Write-Host ""
    Write-Host ("  What to apply to '{0}':" -f $Adapter.Name) -ForegroundColor White
    Write-Host "    Enter   auto-mix: fastest server = PRIMARY, fastest server of ANOTHER provider = SECONDARY" -ForegroundColor Gray
    Write-Host "    s       auto-single: fastest server with its own secondary address" -ForegroundColor Gray
    Write-Host "    N       server N with its own secondary address" -ForegroundColor Gray
    Write-Host "    N,M     PRIMARY from server N + SECONDARY from server M   (e.g. 3,7  or  cloudflare,nextdns)" -ForegroundColor Gray
    Write-Host "    0       change nothing" -ForegroundColor DarkGray
    $pick = ([string](Read-Host "`n  Your choice")).Trim()
    if ($pick -eq "0") { return }

    $addrs = $null
    $label = $null
    $chosen = @()

    if (-not $pick) {
        # ---- auto-mix: two best DIFFERENT providers
        $p1 = $alive[0]
        $prov1 = Get-DnsProvider $p1.Name
        $p2 = @($alive | Where-Object { (Get-DnsProvider $_.Name) -ne $prov1 })[0]
        if ($p2) {
            $addrs = @($p1.Primary, $p2.Primary)
            $label = "{0}  +  {1}" -f $p1.Name, $p2.Name
            $chosen = @($p1, $p2)
        } else {
            Write-Host "  Only one provider answered - using its own primary + secondary." -ForegroundColor Yellow
            $addrs = @($p1.Primary); if ($p1.Secondary) { $addrs += $p1.Secondary }
            $label = $p1.Name
            $chosen = @($p1)
        }
    }
    elseif ($pick -eq "s" -or $pick -eq "S") {
        $p1 = $alive[0]
        $addrs = @($p1.Primary); if ($p1.Secondary) { $addrs += $p1.Secondary }
        $label = $p1.Name
        $chosen = @($p1)
    }
    else {
        $tokens = @($pick -split '\s*[,+;]\s*' | Where-Object { $_ })
        if ($tokens.Count -lt 1 -or $tokens.Count -gt 2) { Write-Host "  Invalid input." -ForegroundColor Red; return }
        $r1 = Resolve-DnsPick $tokens[0] $rows
        if (-not $r1) { Write-Host ("  '{0}' not found in the list." -f $tokens[0]) -ForegroundColor Red; return }
        if ($tokens.Count -eq 2) {
            $r2 = Resolve-DnsPick $tokens[1] $rows
            if (-not $r2) { Write-Host ("  '{0}' not found in the list." -f $tokens[1]) -ForegroundColor Red; return }
            if ($r1.Primary -eq $r2.Primary) { Write-Host "  Primary and secondary are the same server." -ForegroundColor Red; return }
            $addrs = @($r1.Primary, $r2.Primary)
            $label = "{0}  +  {1}" -f $r1.Name, $r2.Name
            $chosen = @($r1, $r2)
        } else {
            $addrs = @($r1.Primary); if ($r1.Secondary) { $addrs += $r1.Secondary }
            $label = $r1.Name
            $chosen = @($r1)
        }
    }

    if (@($chosen | Where-Object { $null -eq $_.PrimaryMs }).Count -gt 0) {
        $yn = Read-Host "  A chosen server did not answer the test. Apply anyway? (y/N)"
        if ($yn -notmatch '^[yY]') { return }
    }

    # preview + optional swap (Windows asks the primary first)
    while ($true) {
        Write-Host ""
        Write-Host "  Primary  : " -ForegroundColor Gray -NoNewline; Write-Host $addrs[0] -ForegroundColor White
        if ($addrs.Count -gt 1) { Write-Host "  Secondary: " -ForegroundColor Gray -NoNewline; Write-Host $addrs[1] -ForegroundColor White }
        if ($addrs.Count -lt 2) { break }
        $ok = ([string](Read-Host "  Enter = apply,  w = swap primary/secondary,  0 = cancel")).Trim()
        if ($ok -eq "0") { return }
        if ($ok -eq "w" -or $ok -eq "W") { $addrs = @($addrs[1], $addrs[0]); continue }
        break
    }
    try {
        Set-DnsClientServerAddress -InterfaceIndex $Adapter.ifIndex -ServerAddresses $addrs -ErrorAction Stop
        Clear-DnsClientCache -ErrorAction SilentlyContinue
        Write-Status "OK  " "Green" ("DNS on '{0}' -> {1}" -f $Adapter.Name, $label)
        Write-Sub "DNS cache flushed." DarkGray
    } catch {
        Write-Status "FAIL" "Red" $_.Exception.Message
    }
}

function Invoke-DnsMenu {
    $adapter = Select-TargetAdapter
    if (-not $adapter) { return }

    while ($true) {
        Write-Head ("DNS - {0}" -f $adapter.Name)
        $cur = Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ErrorAction SilentlyContinue
        foreach ($c in @($cur)) {
            $txt = if ($c.ServerAddresses.Count -gt 0) { $c.ServerAddresses -join ", " } else { "(automatic / none)" }
            Write-Sub ("Current {0}: {1}" -f $(if ($c.AddressFamily -eq 2) { "IPv4" } else { "IPv6" }), $txt) DarkGray
        }
        Write-Host ""
        Write-MenuItem "1" "Test servers" "find the fastest and apply it (or pick one yourself)"
        Write-MenuItem "2" "Reset DNS" "back to automatic (DHCP)"
        Write-MenuItem "0" "Back" "" "DarkGray"
        $c = Read-Choice
        if ($c -eq "1") { Invoke-DnsBenchmark $adapter }
        elseif ($c -eq "2") {
            try {
                Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ResetServerAddresses -ErrorAction Stop
                Clear-DnsClientCache -ErrorAction SilentlyContinue
                Write-Status "OK  " "Green" "DNS reset to automatic"
            } catch { Write-Status "FAIL" "Red" $_.Exception.Message }
        }
        elseif ($c -eq "0") { return }
        else { Write-Host "  Invalid choice." -ForegroundColor Red }
    }
}

# =====================================================================
#  PAGE 3: NETWORK COMPONENTS (adapter bindings)
#  Rec:  OFF  = recommended to disable    OPT  = optional / depends on your setup
#        KEEP = leave alone
# =====================================================================
$script:ComponentOrder = @(
    "ms_lltdio","ms_rspndr","ms_lldp","ms_rmcast","ms_implat",
    "ms_pacer","ms_server","ms_msclient","ms_tcpip6","MsBridge","vms_pp",
    "ms_tcpip","WfpLwf","ms_ndiscap","FI_Lwf","nt_ndextlag"
)

$script:ComponentInfo = @{
    "ms_lltdio"   = @{ Rec = "OFF"; Name = "LLTD Mapper I/O (network map)"
        Why = "Only needed for the visual 'Network Map' of older Windows. Does nothing for games, browsing or work. Safe to disable." }
    "ms_rspndr"   = @{ Rec = "OFF"; Name = "LLTD Responder"
        Why = "Answers LLTD requests from other PCs (so they can draw a network map). Zero benefit, but it is one more open 'service' on the adapter. Disable." }
    "ms_lldp"     = @{ Rec = "OFF"; Name = "LLDP protocol (Microsoft)"
        Why = "Broadcasts PC/port info for managed switches (corporate networks, VoIP VLANs). Pointless at home. Disable." }
    "ms_rmcast"   = @{ Rec = "OFF"; Name = "Reliable Multicast (PGM)"
        Why = "Reliable multicast - almost nobody uses it (games and browsers certainly don't). Safe to disable." }
    "ms_implat"   = @{ Rec = "OFF"; Name = "Network Adapter Multiplexor (NIC Teaming)"
        Why = "Needed ONLY for NIC Teaming (combining several cards into one). If you don't use teaming - disable." }
    "ms_pacer"    = @{ Rec = "OPT"; Name = "QoS Packet Scheduler"
        Why = "The '20% reserved for QoS' story is a myth - by default it cuts nothing. But it IS required for QoS policies and DSCP marking (Discord 'High Packet Priority', Teams, group policies) and some VPN/Hyper-V setups. Gain from disabling is ~0. Disable only if you are sure you don't use any of that." }
    "ms_server"   = @{ Rec = "OPT"; Name = "File and Printer Sharing (SMB server)"
        Why = "Lets other PCs see your folders and printer. If you share nothing - better disable it (smaller attack surface, especially on public networks). Needed if you share files/printer at home." }
    "ms_msclient" = @{ Rec = "OPT"; Name = "Client for Microsoft Networks (SMB client)"
        Why = "Access to network folders, NAS, other PCs. If you don't use them - can be disabled. If you have a NAS/network drives - KEEP it, otherwise they will disappear." }
    "ms_tcpip6"   = @{ Rec = "OPT"; Name = "Internet Protocol Version 6 (TCP/IPv6)"
        Why = "My verdict: KEEP it enabled. Microsoft does not recommend disabling it, some Windows services (Xbox, Teredo) and many CDNs/servers use IPv6. It does NOT improve ping. Disable only if your ISP gives broken IPv6 (slow page loads, DNS hangs) - and check DNS first." }
    "MsBridge"    = @{ Rec = "OPT"; Name = "Network Bridge"
        Why = "Only active if you created a bridge between adapters yourself. Don't use a bridge - disable it, you lose nothing." }
    "vms_pp"      = @{ Rec = "OPT"; Name = "Hyper-V Extensible Virtual Switch"
        Why = "Needed for Hyper-V, WSL2, Docker, bridged virtual machines. Don't use virtualization - can be disabled, but there is no gain. Better leave it." }
    "ms_tcpip"    = @{ Rec = "KEEP"; Name = "Internet Protocol Version 4 (TCP/IPv4)"
        Why = "The foundation of the internet. Disable it and you have no network at all. DO NOT TOUCH." }
    "WfpLwf"      = @{ Rec = "KEEP"; Name = "Windows Filtering Platform (WFP)"
        Why = "Windows Firewall, antivirus and VPNs run on it. Disable it and you break protection and VPN. DO NOT TOUCH." }
    "ms_ndiscap"  = @{ Rec = "KEEP"; Name = "NDIS Capture (Wireshark)"
        Why = "Only used while capturing traffic (Wireshark, netsh trace). Slows nothing down when you are not capturing. Leave it." }
    "FI_Lwf"      = @{ Rec = "KEEP"; Name = "Windows service filter (FI_Lwf)"
        Why = "Internal Windows LWF filter. No benefit from disabling, but there is a risk of breakage. DO NOT TOUCH." }
    "nt_ndextlag" = @{ Rec = "KEEP"; Name = "NIC Teaming extension"
        Why = "Internal Windows extension for teaming. Harmless. Leave it." }
}

# standard Windows components - re-enabled by the "Restore defaults" key
$script:CompDefaults = @("ms_lltdio","ms_rspndr","ms_implat","ms_pacer","ms_rmcast","ms_lldp","ms_tcpip6","ms_msclient","ms_server","ms_tcpip")

function Get-RecTag {
    param([string]$Rec)
    switch ($Rec) {
        "OFF"   { return @("DISABLE  ", "Magenta") }
        "OPT"   { return @("OPTIONAL ", "Yellow") }
        "KEEP"  { return @("KEEP     ", "Green") }
        default { return @("unknown  ", "DarkGray") }
    }
}

function Show-ComponentGuide {
    Show-Screen
    Write-Head "Guide: what to disable, what to keep, and why"
    $groups = @(
        @("OFF",  "DISABLE - safe, no benefit for games/work", "Magenta"),
        @("OPT",  "OPTIONAL - depends on what you use",   "Yellow"),
        @("KEEP", "KEEP - touching these breaks networking, protection or VPN",         "Green")
    )
    foreach ($g in $groups) {
        Write-Host ""
        Write-Host ("  " + $g[1]) -ForegroundColor $g[2]
        foreach ($id in $script:ComponentOrder) {
            $i = $script:ComponentInfo[$id]
            if ($i.Rec -ne $g[0]) { continue }
            Write-Host ("   - {0}" -f $i.Name) -ForegroundColor White -NoNewline
            Write-Host ("  ({0})" -f $id) -ForegroundColor DarkGray
            Write-Wrapped $i.Why 6 76 Gray
        }
    }
    Write-Host ""
    Write-Host "  Honest note on the effect:" -ForegroundColor Cyan
    Write-Wrapped "Disabling these components does NOT lower ping by milliseconds. The real benefit is different: less background network noise (LLDP/LLTD/multicast), fewer open services (security) and a cleaner protocol list. What really affects ping are the adapter presets (Interrupt Moderation, EEE, power saving) and DNS." 4 78 Gray
    Write-Host ""
    Write-Host "  My everyday set: disable everything marked DISABLE. If you have no network folders/printer - disable both SMB items too." -ForegroundColor Gray
    Write-Host "  Disable QoS and IPv6 deliberately, not 'just in case'." -ForegroundColor DarkYellow
    Wait-AnyKey
}

function Show-ComponentTable {
    param($Adapter, $Bindings)
    Write-Head ("Components - {0}" -f $Adapter.Name)
    Write-Sub $Adapter.InterfaceDescription DarkGray
    Write-Host ""
    Write-Host ("    {0,3}  {1,-5} {2,-46} {3}" -f "#", "State", "Component", "Recommendation") -ForegroundColor DarkGray
    $n = 0
    foreach ($b in $Bindings) {
        $n++
        $info = $script:ComponentInfo[$b.ComponentID]
        $name = if ($info) { $info.Name } else { [string]$b.DisplayName }
        if ($name.Length -gt 45) { $name = $name.Substring(0, 45) }
        $rec  = if ($info) { $info.Rec } else { "" }
        $tag  = Get-RecTag $rec
        $stTxt = if ($b.Enabled) { "ON" } else { "OFF" }
        $stCol = if ($b.Enabled) { "Green" } else { "DarkGray" }
        Write-Host ("    {0,3}  " -f $n) -ForegroundColor Yellow -NoNewline
        Write-Host ("{0,-5} " -f $stTxt) -ForegroundColor $stCol -NoNewline
        Write-Host ("{0,-46} " -f $name) -ForegroundColor White -NoNewline
        Write-Host $tag[0] -ForegroundColor $tag[1]
    }
}

function Set-Components {
    # Enable / disable the given component IDs on the given adapters
    param([string[]]$AdapterNames, [string[]]$Ids, [bool]$Enable)
    foreach ($an in $AdapterNames) {
        Write-Sub ("Adapter: {0}" -f $an) Cyan
        foreach ($id in $Ids) {
            $info = $script:ComponentInfo[$id]
            $nm = if ($info) { $info.Name } else { $id }
            $b = Get-NetAdapterBinding -Name $an -ComponentID $id -ErrorAction SilentlyContinue
            if (-not $b) {
                Write-Status "SKIP" "Yellow" ("{0,-12} not present on this adapter" -f $id) $nm
                continue
            }
            if ([bool]$b.Enabled -eq $Enable) {
                Write-Status "=   " "DarkGray" ("{0,-12} already {1}" -f $id, $(if ($Enable) { "enabled" } else { "disabled" })) $nm
                continue
            }
            try {
                if ($Enable) { Enable-NetAdapterBinding  -Name $an -ComponentID $id -Confirm:$false -ErrorAction Stop }
                else         { Disable-NetAdapterBinding -Name $an -ComponentID $id -Confirm:$false -ErrorAction Stop }
                Write-Status "OK  " "Green" ("{0,-12} -> {1}" -f $id, $(if ($Enable) { "ENABLED" } else { "DISABLED" })) $nm
            } catch {
                Write-Status "FAIL" "Red" ("{0,-12} {1}" -f $id, $_.Exception.Message)
            }
        }
    }
}

function Invoke-ComponentsMenu {
    $adapter = Get-ActiveAdapter
    if (-not $adapter) {
        Write-Host "  No active adapter found - pick one manually." -ForegroundColor Yellow
        $adapter = Select-AdapterManual
        if (-not $adapter) { return }
    }

    while ($true) {
        $adapter = Get-NetAdapter -Name $adapter.Name -ErrorAction SilentlyContinue
        if (-not $adapter) { Write-Host "  Adapter disappeared." -ForegroundColor Red; Wait-AnyKey; return }
        $bindings = @(Get-NetAdapterBinding -Name $adapter.Name -ErrorAction SilentlyContinue)

        Show-Screen
        Show-ComponentTable $adapter $bindings
        Write-Host ""
        Write-Host "    Enter number(s) separated by commas to toggle ON <-> OFF,  e.g.  1,2,5" -ForegroundColor Gray
        Write-Host ""
        Write-MenuItem "R" "Restore defaults" "enable all standard Windows components"
        Write-MenuItem "I" "Guide" "what to disable, what to keep, and why" "Cyan"
        Write-MenuItem "A" "Other adapter"
        Write-MenuItem "0" "Back" "" "DarkGray"
        $c = (Read-Choice).ToLower()

        if ($c -eq "0") { return }
        elseif ($c -eq "i") { Show-ComponentGuide; continue }
        elseif ($c -eq "a") { $n = Select-AdapterManual; if ($n) { $adapter = $n }; continue }
        elseif ($c -eq "r") {
            Write-Head "Restoring"
            Set-Components @($adapter.Name) $script:CompDefaults $true
            Wait-AnyKey
            continue
        }

        # numbers
        $picked = @()
        $bad = $false
        foreach ($tok in @($c -split '[,\s;]+' | Where-Object { $_ })) {
            $k = 0
            if (-not [int]::TryParse($tok, [ref]$k) -or $k -lt 1 -or $k -gt $bindings.Count) { $bad = $true; break }
            if ($picked -notcontains $k) { $picked += $k }
        }
        if ($bad -or $picked.Count -eq 0) { Write-Host "  Invalid choice." -ForegroundColor Red; Start-Sleep -Seconds 1; continue }

        Write-Head "Applying"
        foreach ($k in $picked) {
            $b = $bindings[$k - 1]
            $info = $script:ComponentInfo[$b.ComponentID]
            if ($info -and $info.Rec -eq "KEEP") {
                Write-Host ("  '{0}': {1}" -f $info.Name, $info.Why) -ForegroundColor Yellow
                if (([string](Read-Host "  Touching this is NOT recommended. Sure? Type YES")) -ne "YES") {
                    Write-Status "SKIP" "Yellow" ("{0,-12} skipped" -f $b.ComponentID)
                    continue
                }
            }
            Set-Components @($adapter.Name) @($b.ComponentID) (-not [bool]$b.Enabled)
        }
        Write-Host ""
        Write-Host "  Changes take effect immediately. If the network misbehaves - 'R' restores the defaults." -ForegroundColor DarkGray
        Wait-AnyKey
    }
}

# =====================================================================
#  PAGE 1: PRESETS  (target + preset on ONE page)
# =====================================================================
$script:Target        = "Auto"      # Auto | Manual | Both
$script:ManualAdapter = $null

function Get-TargetAdapters {
    if ($script:Target -eq "Auto") {
        $a = Get-ActiveAdapter
        if (-not $a) { Write-Host "  No active adapter found." -ForegroundColor Red; return @() }
        return @($a)
    }
    if ($script:Target -eq "Manual") {
        $a = $null
        if ($script:ManualAdapter) { $a = Get-NetAdapter -Name $script:ManualAdapter.Name -ErrorAction SilentlyContinue }
        if (-not $a) { Write-Host "  No adapter chosen - press T and pick one." -ForegroundColor Red; return @() }
        return @($a)
    }
    # Both
    $all  = @(Get-AllPhysicalAdapters)
    $eth  = @($all | Where-Object { (Get-AdapterKind $_) -eq "Ethernet" })
    $wifi = @($all | Where-Object { (Get-AdapterKind $_) -eq "WiFi" })
    if ($eth.Count -eq 0 -and $wifi.Count -eq 0) {
        Write-Host "  Neither Ethernet nor Wi-Fi adapters were found." -ForegroundColor Red
        return @()
    }
    return @($eth + $wifi)
}

function Select-Target {
    Write-Head "Target adapter"
    Write-Host ""
    Write-MenuItem "1" "Auto"   "the active adapter (default route)"
    Write-MenuItem "2" "Manual" "pick one adapter from the list"
    Write-MenuItem "3" "Both"   "every Ethernet + Wi-Fi adapter at once"
    Write-MenuItem "0" "Back"  "" "DarkGray"
    $c = Read-Choice
    if ($c -eq "1") { $script:Target = "Auto" }
    elseif ($c -eq "2") {
        $a = Select-AdapterManual
        if ($a) { $script:ManualAdapter = $a; $script:Target = "Manual" }
    }
    elseif ($c -eq "3") { $script:Target = "Both" }
}

function Show-TargetSummary {
    $names = @{ "Auto" = "Auto"; "Manual" = "Manual"; "Both" = "Both" }
    Write-Host "    Target:  " -ForegroundColor Gray -NoNewline
    foreach ($t in @("Auto","Manual","Both")) {
        if ($script:Target -eq $t) { Write-Host (" {0} " -f $names[$t]) -ForegroundColor Black -BackgroundColor Cyan -NoNewline; Write-Host "  " -NoNewline }
        else { Write-Host (" {0} " -f $names[$t]) -ForegroundColor DarkGray -NoNewline; Write-Host "  " -NoNewline }
    }
    Write-Host ""
    $line = ""; $col = "Gray"
    if ($script:Target -eq "Auto") {
        $a = Get-ActiveAdapter
        if ($a) { $line = "{0}  [{1} {2}]  {3}" -f $a.Name, (Get-AdapterVendor $a), (Get-AdapterKind $a), $a.LinkSpeed }
        else    { $line = "no active adapter found"; $col = "Red" }
    }
    elseif ($script:Target -eq "Manual") {
        if ($script:ManualAdapter) { $a = $script:ManualAdapter; $line = "{0}  [{1} {2}]" -f $a.Name, (Get-AdapterVendor $a), (Get-AdapterKind $a) }
        else { $line = "not chosen yet - press T"; $col = "Yellow" }
    }
    else { $line = "all physical Ethernet + Wi-Fi adapters" }
    Write-Host ("           └─ " + $line) -ForegroundColor $col
}

function Invoke-PresetRun {
    param([string]$ProfileKey)
    $targets = @(Get-TargetAdapters)
    if ($targets.Count -eq 0) { Wait-AnyKey; return }

    foreach ($a in $targets) { Show-AdapterCard $a }
    foreach ($a in $targets) { Apply-Preset $a $ProfileKey }

    Write-Head "Done"
    Write-Host "  You can verify the applied values with this command:" -ForegroundColor Gray
    Write-Host '  Get-NetAdapterAdvancedProperty -Name "<adapter name>" | Format-Table DisplayName,RegistryKeyword,RegistryValue -AutoSize' -ForegroundColor DarkYellow
    Wait-AnyKey
}

function Invoke-PresetsPage {
    while ($true) {
        Show-Screen
        Write-Head "Presets"
        Write-Host ""
        Show-TargetSummary
        Write-Section "EVERYDAY"
        Write-MenuItem "1" "Home"                 "power saving OFF, offloads/RSS ON, flow control + moderation ON"
        Write-MenuItem "2" "Work laptop"         "Home + SOME power saving (EEE, Green Ethernet, SIPS)"
        Write-Section "GAMING"
        Write-MenuItem "3" "Gaming"              "offloads/RSS/LSO ON, flow control + moderation OFF"
        Write-MenuItem "4" "Optimal gaming"      "Gaming preset, but Interrupt Moderation ON"
        Write-Section "POWER / SPEED"
        Write-MenuItem "5" "Max battery"         "longest battery life (low TX power, no wake-ups)"
        Write-MenuItem "6" "Max speed"           "highest throughput (widest channels, max buffers)"
        Write-Host ""
        Write-Host "    Before every preset all adapter properties are reset to defaults and" -ForegroundColor DarkGray
        Write-Host "    configured from scratch." -ForegroundColor DarkGray
        Write-Host ""
        Write-MenuItem "T" "Change target"       "Auto / Manual / Both" "Cyan"
        Write-MenuItem "0" "Back"                "" "DarkGray"
        $c = Read-Choice

        if ($c -eq "0") { return }
        elseif ($c -eq "t" -or $c -eq "T") { Select-Target }
        elseif ($ProfileNames.ContainsKey($c)) { Invoke-PresetRun $ProfileNames[$c] }
        else { Write-Host "  Invalid choice." -ForegroundColor Red; Start-Sleep -Seconds 1 }
    }
}

# ---------------------------------------------------------------------
# Main menu
# ---------------------------------------------------------------------
while ($true) {
    Show-Screen
    Write-Head "Main menu"
    Write-Host ""
    Write-MenuItem "1" "Presets"    "target adapter + preset: Home, Work, Gaming, ..."
    Write-MenuItem "2" "DNS"        "find the fastest server and apply it"
    Write-MenuItem "3" "Components" "LLDP / LLTD / QoS / IPv6 ... + guide on what to keep"
    Write-Host ""
    Write-MenuItem "0" "Exit"        "" "DarkGray"
    $mode = Read-Choice

    if ($mode -eq "0") { Clear-Host; exit }
    elseif ($mode -eq "1") { Invoke-PresetsPage }
    elseif ($mode -eq "2") { Show-Screen; Invoke-DnsMenu }
    elseif ($mode -eq "3") { Invoke-ComponentsMenu }
    else { Write-Host "  Invalid choice." -ForegroundColor Red; Start-Sleep -Seconds 1 }
}

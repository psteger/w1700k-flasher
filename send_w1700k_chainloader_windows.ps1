# SPDX-License-Identifier: GPL-2.0-only

<#
.SYNOPSIS
Windows version of send_w1700k_chainloader.sh: sends the W1700K chainloader
image, serves its TFTP recovery image, and optionally installs OpenWrt.

.DESCRIPTION
TURN WI-FI AND ANY VPN OFF WHEN THE SCRIPT ASKS. The router comes up at
192.168.1.1, an address many home networks also use. Downloads and image checks
run first, while you are still online. The script never switches Wi-Fi itself.

Until the script ends, the Ethernet adapter has the address 192.168.1.254 and
a firewall rule admits TFTP on it. Both are undone at the end.

Run it from PowerShell opened with "Run as administrator":

  powershell -ExecutionPolicy Bypass -File .\send_w1700k_chainloader_windows.ps1 -Install

Needs Windows 10 or 11 and its OpenSSH client. It does not need Python or the
MultiUpgrade sender. Unlike that sender, it broadcasts ordinary UDP packets
from 192.168.1.254, because Windows cannot send raw Ethernet frames without an
extra driver.

.PARAMETER Check
Validate the images only (downloading any that are missing). No packets, no
network changes, no administrator rights.
.PARAMETER Tftp
After the broadcast, serve the recovery image by TFTP.
.PARAMETER TftpOnly
Serve the recovery image without sending the chainloader.
.PARAMETER Install
After TFTP (implies -Tftp): wait for the recovery system, check the unit, back
up its vendor partition to backups\, and, after you type yes, install OpenWrt
and check it. To resume (chainloader already sent): -TftpOnly -Install
.PARAMETER Yes
Install without asking you to type yes.
.PARAMETER Finish
After a successful -Install, move the router to 192.168.2.1 and restore the
Ethernet settings. Only the root password is left for you to set.
.PARAMETER Verify
Only check an installed unit at 192.168.1.1. Read-only.
.PARAMETER Interface
Name of the Ethernet adapter (default: the only connected one).
.PARAMETER ImageSet
lv (your own build in images\lv\, or else the newest published set, downloaded to
images\lv-<date>\ unless already there) or release (smazurov's, W25N04KV only).
Default: lv, or release if there is no lv set at all.
.PARAMETER Sha256
Expected hash of the chainloader image. Give this, RecoverySha256 or
SysupgradeSha256 with your own file. An empty string skips the check.
.PARAMETER Time
Broadcast duration, such as 180s or 3m.
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Tftp,
    [switch]$TftpOnly,
    [switch]$Install,
    [switch]$Yes,
    [switch]$Finish,
    [switch]$Verify,
    [string]$Interface,
    [ValidateSet('lv', 'release')][string]$ImageSet,
    [string]$Image,
    [string]$Sha256,
    [string]$RecoveryImage,
    [string]$RecoverySha256,
    [string]$SysupgradeImage,
    [string]$SysupgradeSha256,
    [string]$ExpectedRevision,
    [ValidatePattern('^[0-9]+[smh]?$')][string]$Time = '3m',
    [ValidatePattern('^[0-9]+[smh]?$')][string]$WaitRecovery = '20m',
    [ValidatePattern('^[0-9]+[smh]?$')][string]$WaitReboot = '15m'
)

# Keep this file ASCII-only and free of PowerShell 7 syntax: Windows ships 5.1.
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'    # makes 5.1 downloads usable

$HostIp = '192.168.1.254'
$RouterIp = '192.168.1.1'
$TftpName = 'openwrt-airoha-an7581-gemtek_w1700k-ubi-initramfs-recovery.itb'
$LvRepo = 'psteger/w1700k-flasher'    # where the lv set is published
$FirewallRule = 'w1700k-flasher-tftp'
$RescueHostname = 'w1700k-rescue'
$VendorSize = 6291456
$PartitionSizes = [ordered]@{ vendor = $VendorSize; chainloader = 1048576; ubi = 460324864 }
$MoveCommand = 'uci set network.lan.ipaddr=192.168.2.1/24 && uci -q delete network.lan.netmask; uci commit network && (sleep 2; /etc/init.d/network restart) >/dev/null 2>&1 &'
$SshHint = "ssh -o UserKnownHostsFile=NUL -o StrictHostKeyChecking=no root@$RouterIp"

$Adapter = $null        # the chosen Ethernet adapter
$Undo = $null           # how to put its settings back
$RuleMade = $false
$TftpServer = $null
$WorkDir = $null
$Facts = @()
$ExitCode = 0

function Write-Step([string]$Text) { Write-Host "`n== $Text ==" }
function Write-Ok([string]$Text) { Write-Host "  ok    $Text" }
function Write-Warn([string]$Text) { Write-Host "  WARN  $Text" -ForegroundColor Yellow }
function Write-Fail([string]$Text) { Write-Host "  FAIL  $Text" -ForegroundColor Red }

function ConvertTo-Seconds([string]$Value) {
    $number = [int]($Value -replace '[smh]$', '')
    if ($Value -like '*h') { return $number * 3600 }
    if ($Value -like '*m') { return $number * 60 }
    return $number
}
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

# ------------------------------------------------------------------ images ---

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# Select the newest published lv set: release tags look like lv-2026.12.21, and
# each has its own folder, images\<tag>\. Its SHA256SUMS is fetched every time,
# so images are downloaded only when they are missing or have changed. Without an
# answer from GitHub, the newest set downloaded before is used. Returns the tag,
# '' when nothing is published, or $null when GitHub cannot be asked.
function Find-LvRelease {
    $root = Join-Path $PSScriptRoot 'images'
    $tag = $null
    try {
        $reply = Invoke-WebRequest -Uri "https://api.github.com/repos/$LvRepo/releases?per_page=100" -UseBasicParsing -TimeoutSec 30
        $tags = @([regex]::Matches($reply.Content, '"tag_name": *"(lv-[0-9][0-9.]*)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
        $tag = ''
        if ($tags.Count) { $tag = $tags[-1] }
    } catch {
        $response = $_.Exception.PSObject.Properties['Response']
        if ($response -and $response.Value -and [int]$response.Value.StatusCode -eq 404) { $tag = '' }
    }
    if ($tag) {
        try {
            $folder = Join-Path $root $tag
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $names = 'w1700k-boot.info', 'SHA256SUMS'
            foreach ($name in $names) {
                Invoke-WebRequest -Uri "https://github.com/$LvRepo/releases/download/$tag/$name" -OutFile (Join-Path $folder "$name.new") -UseBasicParsing -TimeoutSec 60
            }
            foreach ($name in $names) { Move-Item -Force -LiteralPath (Join-Path $folder "$name.new") -Destination (Join-Path $folder $name) }
            Write-Host "Newest published lv images: $tag"
            return $tag
        } catch { $tag = $null }
    }
    $cached = @(Get-ChildItem -Path (Join-Path $root 'lv-*') -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'SHA256SUMS') } | Sort-Object Name)
    if ($cached.Count) {
        Write-Host "Note: could not check for newer lv images; using $($cached[-1].Name), downloaded before."
        return $cached[-1].Name
    }
    return $tag
}

# Get a default file unless it is already there with the expected SHA-256. An
# outdated one is replaced only after the new one has been downloaded and checked.
# A set you built yourself (no URL) is never touched.
function Get-DefaultFile([string]$Url, [string]$Path, [string]$Expected) {
    if (Test-Path -LiteralPath $Path) {
        if (-not $Url -or -not $Expected -or (Get-Sha $Path) -eq $Expected) { return }
        Write-Host "$(Split-Path $Path -Leaf) is not the current version; getting the new one."
    }
    if (-not $Url) {
        throw "missing $Path
       Your own images\lv folder is incomplete. Copy the missing file into it, or
       rename the folder to use the published images."
    }
    Write-Host "Downloading $Url"
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    $partial = "$Path.partial"
    Invoke-WebRequest -Uri $Url -OutFile $partial -UseBasicParsing
    if ($Expected -and (Get-Sha $partial) -ne $Expected) {
        throw "the download does not match SHA-256 $Expected. It was left as $partial"
    }
    Move-Item -Force -LiteralPath $partial -Destination $Path
}

# Check a file's hash. Expected is $null when none is known, '' to skip.
function Confirm-File([string]$Label, [string]$Path, $Expected, [string]$Parameter) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Label not found: $Path" }
    if ((Get-Item -LiteralPath $Path).Length -eq 0) { throw "$Label is empty: $Path" }
    if ($null -eq $Expected) {
        throw "no known SHA-256 for the $Label.
       For the lv set, the SHA256SUMS beside it must list it. Otherwise give -$Parameter."
    }
    Write-Host "== $Label ==`n$Path"
    $actual = Get-Sha $Path
    if ($Expected -eq '') {
        Write-Host "Warning: -$Parameter is empty, so this file's identity is not checked."
    } elseif ($Expected -notmatch '^[0-9a-fA-F]{64}$') {
        throw "-$Parameter must be 64 hex digits"
    } elseif ($actual -ne $Expected) {
        throw "$Label SHA-256 mismatch`n       expected $Expected`n       found    $actual"
    } else {
        Write-Host "SHA-256 matches ($actual)"
    }
}

function Get-ManifestSha([string]$Manifest, [string]$Name) {
    if (-not (Test-Path -LiteralPath $Manifest)) { return $null }
    foreach ($line in Get-Content -LiteralPath $Manifest) {
        $parts = $line.Trim() -split '\s+\*?', 2
        if ($parts.Count -eq 2 -and $parts[1] -eq $Name) { return $parts[0].ToLowerInvariant() }
    }
    return $null
}

# ----------------------------------------------------------------- network ---

# NdisPhysicalMedium: 1 and 9 are Wi-Fi, 8 is mobile broadband, 10 Bluetooth.
function Get-WiredAdapters {
    Get-NetAdapter -Physical | Where-Object {
        (1, 8, 9, 10) -notcontains [int]$_.NdisPhysicalMedium -and $_.Status -ne 'Disabled' -and
        (Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    }
}
function Test-Link { (Get-NetAdapter -InterfaceIndex $Adapter.ifIndex -ErrorAction SilentlyContinue).Status -eq 'Up' }

# Index of the interface that carries traffic to the router, or $null.
function Get-RouterRoute {
    try {
        $found = @(Find-NetRoute -RemoteIPAddress $RouterIp -ErrorAction Stop)
        return [int]$found[0].InterfaceIndex
    } catch { return $null }
}
function Test-HostAddress {
    [bool](Get-NetIPAddress -InterfaceIndex $Adapter.ifIndex -IPAddress $HostIp -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -eq 'Preferred' })
}

# Choose the adapter and return what still has to change, one string each.
function Get-NetworkProblems([bool]$NeedLink) {
    $script:Adapter = $null
    foreach ($wifi in @(Get-NetAdapter -Physical | Where-Object { (1, 9) -contains [int]$_.NdisPhysicalMedium -and $_.Status -eq 'Up' })) {
        "Wi-Fi ($($wifi.Name)) is connected. Turn it off."
    }
    $wired = @(Get-WiredAdapters)
    if ($Interface) {
        $chosen = @($wired | Where-Object { $_.Name -eq $Interface })
        if ($chosen.Count -ne 1) { "'$Interface' is not an enabled Ethernet adapter. Found: $(@($wired | ForEach-Object { $_.Name }) -join ', ')"; return }
    } else {
        $chosen = @($wired | Where-Object { $_.Status -eq 'Up' })
        if ($chosen.Count -eq 0 -and -not $NeedLink -and $wired.Count -eq 1) { $chosen = $wired }
        if ($chosen.Count -eq 0) { 'No Ethernet link. Connect the cable to a yellow LAN port and power the W1700K on.'; return }
        if ($chosen.Count -gt 1) {
            "More than one Ethernet connection. Unplug the others, or rerun with -Interface <name>: $(@($chosen | ForEach-Object { $_.Name }) -join ', ')"
            return
        }
    }
    $script:Adapter = $chosen[0]
    if ($NeedLink -and $chosen[0].Status -ne 'Up') { "$($chosen[0].Name) has no link. Connect it to a yellow LAN port and power the W1700K on." }
    foreach ($address in @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
                $_.IPAddress -like '192.168.1.*' -and $_.InterfaceIndex -ne $chosen[0].ifIndex -and $_.AddressState -eq 'Preferred' })) {
        "$($address.InterfaceAlias) is also on a 192.168.1.x network. Disconnect it."
    }
}

function Wait-Isolation([bool]$NeedLink) {
    Write-Host "`n== Disconnect now =="
    Write-Host '  1. Turn Wi-Fi OFF.'
    Write-Host '  2. Disconnect any VPN.'
    Write-Host '  3. Connect Ethernet from this PC to a yellow LAN port of the W1700K.'
    if ($NeedLink) { Write-Host '  4. Power the W1700K on, so the connection can be checked.' }
    while ($true) {
        Read-Host 'Press Enter when that is done (Ctrl-C to cancel)' | Out-Null
        $problems = @(Get-NetworkProblems $NeedLink)
        if ($problems.Count -eq 0) { break }
        Write-Host 'Not ready yet:'
        $problems | ForEach-Object { Write-Host "  - $_" }
    }
    Write-Host "Using $($Adapter.Name) ($($Adapter.InterfaceDescription)). Wi-Fi is off."
}

function Enable-HostAddress {
    $index = $Adapter.ifIndex
    $ip = Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4
    $manual = @(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -eq 'Manual' })
    $present = @($manual | Where-Object { $_.IPAddress -eq $HostIp }).Count -gt 0
    $dhcp = "$($ip.Dhcp)" -eq 'Enabled'
    if ($present -and $manual.Count -eq 1) {
        Write-Host "Note: $($Adapter.Name) still has $HostIp from an earlier run. It goes to DHCP at the end."
        $dhcp = $true
    }
    $dad = [int]$ip.DadTransmits
    if ($dad -eq 0) { $dad = 3 }    # the Windows default; 0 is left by a killed run
    $script:Undo = @{ Index = $index; Dhcp = $dhcp; Dad = $dad }

    # Without duplicate-address detection the address works as soon as the link
    # is up. The bootloader listens only briefly, so those seconds matter.
    Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -DadTransmits 0
    if (-not $present) {
        if ($dhcp) {
            & netsh interface ipv4 set address "name=$index" source=static "address=$HostIp" mask=255.255.255.0 | Out-Host
        } else {
            # Static settings stay; this only adds a second address.
            & netsh interface ipv4 add address "name=$index" "address=$HostIp" mask=255.255.255.0 | Out-Host
        }
        if ($LASTEXITCODE -ne 0) { throw "could not set the address of $($Adapter.Name)" }
    }
    foreach ($try in 1..20) {
        if (Test-HostAddress) { break }
        Start-Sleep -Seconds 1
    }
    if (Test-HostAddress) {
        if ((Get-RouterRoute) -ne $index) { throw "traffic to $RouterIp does not go through $($Adapter.Name). Is a VPN still on?" }
        Write-Host "$($Adapter.Name) has the address $HostIp."
    } elseif (Test-Link) {
        throw "$($Adapter.Name) did not take the address $HostIp"
    } else {
        Write-Host "$($Adapter.Name) gets the address $HostIp once the W1700K is on."
    }
}

function Restore-Network {
    if ($RuleMade) {
        Remove-NetFirewallRule -Name $FirewallRule -ErrorAction SilentlyContinue
        $script:RuleMade = $false
    }
    if (-not $Undo) { return }
    $u = $Undo
    $script:Undo = $null
    try {
        Get-NetIPAddress -InterfaceIndex $u.Index -IPAddress $HostIp -ErrorAction SilentlyContinue |
            Remove-NetIPAddress -Confirm:$false
        Set-NetIPInterface -InterfaceIndex $u.Index -AddressFamily IPv4 -DadTransmits $u.Dad
        # netsh changes the saved settings even while the link is down. Its exit
        # code is not reliable here, so look at the result instead.
        if ($u.Dhcp) { & netsh interface ipv4 set address "name=$($u.Index)" source=dhcp | Out-Null }
        else { & netsh interface ipv4 delete address "name=$($u.Index)" "address=$HostIp" | Out-Null }
        Start-Sleep -Seconds 1
        if (Get-NetIPAddress -InterfaceIndex $u.Index -IPAddress $HostIp -ErrorAction SilentlyContinue) { throw "it still has $HostIp" }
        if ($u.Dhcp -and "$((Get-NetIPInterface -InterfaceIndex $u.Index -AddressFamily IPv4).Dhcp)" -ne 'Enabled') { throw 'DHCP is still off' }
        Write-Host "The settings of $($Adapter.Name) are restored."
    } catch {
        Write-Host "Error: could not restore $($Adapter.Name): $($_.Exception.Message)" -ForegroundColor Red
        Write-Host '       In Settings > Network & internet > Ethernet, set "IP assignment" back to'
        Write-Host '       Automatic (DHCP), or remove the address 192.168.1.254.'
    }
    Write-Host 'You can turn Wi-Fi back on now.'
}

# --------------------------------------------------------------- broadcast ---

function New-BroadcastSocket {
    $socket = New-Object Net.Sockets.Socket ([Net.Sockets.AddressFamily]::InterNetwork), ([Net.Sockets.SocketType]::Dgram), ([Net.Sockets.ProtocolType]::Udp)
    try {
        $socket.EnableBroadcast = $true
        $socket.Ttl = 1
        # Binding to the address also selects the adapter.
        $socket.Bind((New-Object Net.IPEndPoint ([Net.IPAddress]::Parse($HostIp)), 49153))
    } catch {
        $socket.Close()
        throw
    }
    return $socket
}

# MultiUpgrade: 1024-byte blocks, each behind a 24-byte header: two zero bytes,
# the block number from 1 (16 bits), "TCBulkFW", the image size (32 bits) and
# eight zero bytes, little-endian. Sent by UDP to 255.255.255.255:49153.
function Get-BroadcastPackets([byte[]]$Data) {
    $marker = [Text.Encoding]::ASCII.GetBytes('TCBulkFW')
    $list = New-Object 'Collections.Generic.List[byte[]]'
    for ($start = 0; $start -lt $Data.Length; $start += 1024) {
        $packet = New-Object byte[] 1048
        $number = $start / 1024 + 1
        $packet[2] = $number -band 0xff
        $packet[3] = ($number -shr 8) -band 0xff
        [Array]::Copy($marker, 0, $packet, 4, 8)
        foreach ($i in 0..3) { $packet[12 + $i] = ($Data.Length -shr (8 * $i)) -band 0xff }
        [Array]::Copy($Data, $start, $packet, 24, [Math]::Min(1024, $Data.Length - $start))
        $list.Add($packet)
    }
    return , $list
}

# Broadcast for $Seconds, finish the current pass, then send one more. The link
# is down while the router is unplugged: keep trying, and start the time again
# when the link returns, for at most five more minutes.
function Send-Broadcast([byte[]]$Data, [int]$Seconds) {
    $packets = Get-BroadcastPackets $Data
    $target = New-Object Net.IPEndPoint ([Net.IPAddress]::Broadcast), 49153
    $total = [Diagnostics.Stopwatch]::StartNew()
    $run = [Diagnostics.Stopwatch]::StartNew()
    $pace = [Diagnostics.Stopwatch]::StartNew()
    $limit = $Seconds + 300
    $socket = $null
    $pass = 0
    $final = $false
    $lastNote = -30
    $lastError = ''
    try {
        while ($true) {
            try {
                if ($null -eq $socket) {
                    $socket = New-BroadcastSocket
                    $run.Restart()
                    $final = $false
                    Write-Host "`nLink is up: sending."
                }
                foreach ($packet in $packets) {
                    $pace.Restart()
                    [void]$socket.SendTo($packet, $target)
                    while ($pace.Elapsed.TotalMilliseconds -lt 1) { [Threading.Thread]::SpinWait(50) }
                }
                $pass++
                if ($final) { break }
                if ($run.Elapsed.TotalSeconds -ge $Seconds -or $total.Elapsed.TotalSeconds -ge $limit) { $final = $true }
            } catch [Net.Sockets.SocketException] {
                $cause = $_.Exception.GetBaseException()    # PowerShell wraps it
                $code = $cause.ErrorCode
                $lastError = $cause.Message
                if ($socket) { $socket.Close(); $socket = $null }
                if ($code -eq 10048 -or $code -eq 10013) {
                    throw "UDP port 49153 is taken or reserved by Windows. Restart the PC and try again. ($lastError)"
                }
                if ($total.Elapsed.TotalSeconds -ge $limit) { throw "the broadcast could not be completed: $lastError" }
                Start-Sleep -Milliseconds 20
            }
            if ($total.Elapsed.TotalSeconds - $lastNote -ge 15) {
                $lastNote = $total.Elapsed.TotalSeconds
                $state = if ($socket) { "$pass passes sent. Keep power and Ethernet connected." } else { 'no link yet. Plug the W1700K in now.' }
                Write-Host ('[broadcast] {0:mm\:ss} elapsed, {1}' -f $total.Elapsed, $state)
            }
        }
    } finally {
        if ($socket) { $socket.Close() }
    }
    Write-Host "Broadcast complete ($pass passes)."
}

# -------------------------------------------------------------------- TFTP ---

# Runs in a second runspace beside the install stages. One client at a time;
# A request from a new port (the router restarted) replaces the old transfer.
$TftpServerCode = {
    param($State, [byte[]]$Data, [string]$Name)
    $ErrorActionPreference = 'Stop'
    function New-UdpSocket([int]$Port) {
        $s = New-Object Net.Sockets.Socket ([Net.Sockets.AddressFamily]::InterNetwork), ([Net.Sockets.SocketType]::Dgram), ([Net.Sockets.ProtocolType]::Udp)
        # SIO_UDP_CONNRESET off: an unreachable client must not break receiving.
        try { [void]$s.IOControl(-1744830452, [byte[]](0, 0, 0, 0), $null) } catch { }
        $s.Bind((New-Object Net.IPEndPoint ([Net.IPAddress]::Any), $Port))
        return $s
    }
    # Returns @{ From; Bytes }, or $null after $Milliseconds without a packet.
    function Receive-Packet($Socket, [int]$Milliseconds) {
        if (-not $Socket.Poll($Milliseconds * 1000, [Net.Sockets.SelectMode]::SelectRead)) { return $null }
        $buffer = New-Object byte[] 2048
        [Net.EndPoint]$from = New-Object Net.IPEndPoint ([Net.IPAddress]::Any), 0
        try { $count = $Socket.ReceiveFrom($buffer, [ref]$from) } catch { return $null }
        $bytes = New-Object byte[] $count
        [Array]::Copy($buffer, $bytes, $count)
        return @{ From = $from; Bytes = $bytes }
    }
    function Send-TftpError($Socket, $To, [int]$Code, [string]$Text) {
        $bytes = [byte[]](@(0, 5, 0, $Code) + [Text.Encoding]::ASCII.GetBytes($Text) + @(0))
        try { [void]$Socket.SendTo($bytes, $To) } catch { }
    }
    try {
        $main = New-UdpSocket 69
        $State.Ready = $true
        $next = $null
        while (-not $State.Stop) {
            $request = $next
            $next = $null
            if ($null -eq $request) { $request = Receive-Packet $main 500 }
            if ($null -eq $request -or $request.Bytes.Length -lt 4) { continue }
            $client = $request.From
            if ($request.Bytes[1] -eq 2) { Send-TftpError $main $client 2 'read-only server'; continue }
            if ($request.Bytes[1] -ne 1) { continue }
            $fields = [Text.Encoding]::ASCII.GetString($request.Bytes, 2, $request.Bytes.Length - 2).Split([char]0)
            if ($fields[0].TrimStart('/') -cne $Name) {
                [Console]::WriteLine("tftp: $($client.Address) asked for '$($fields[0])', which is not served")
                Send-TftpError $main $client 1 'file not found'
                continue
            }
            $size = 512
            $wait = 1
            $accepted = ''
            for ($i = 2; $i + 1 -lt $fields.Length; $i += 2) {
                $value = 0
                if (-not [int]::TryParse($fields[$i + 1], [ref]$value)) { continue }
                switch ($fields[$i].ToLowerInvariant()) {
                    'blksize' { if ($value -ge 8) { $size = [Math]::Min($value, 1468); $accepted += "blksize`0$size`0" } }
                    'timeout' { if ($value -ge 1 -and $value -le 255) { $wait = $value; $accepted += "timeout`0$value`0" } }
                    'tsize' { $accepted += "tsize`0$($Data.Length)`0" }
                }
            }
            [Console]::WriteLine("tftp: $($client.Address) is fetching $Name")
            $peer = New-UdpSocket 0
            try {
                # Block 0 is the option reply. The last data block is always
                # short, so an exact multiple of the size ends with an empty one.
                $last = [Math]::Floor($Data.Length / $size) + 1
                $block = if ($accepted) { 0 } else { 1 }
                $failed = $false
                while ($block -le $last -and -not $failed) {
                    if ($block -eq 0) {
                        $packet = [byte[]](@(0, 6) + [Text.Encoding]::ASCII.GetBytes($accepted))
                    } else {
                        $start = ($block - 1) * $size
                        $length = [Math]::Min($size, $Data.Length - $start)
                        $packet = New-Object byte[] (4 + $length)
                        $packet[1] = 3
                        $packet[2] = ($block -shr 8) -band 0xff
                        $packet[3] = $block -band 0xff
                        [Array]::Copy($Data, $start, $packet, 4, $length)
                    }
                    $acked = $false
                    for ($try = 0; $try -lt 10 -and -not $acked -and -not $failed; $try++) {
                        try { [void]$peer.SendTo($packet, $client) } catch { }
                        $clock = [Diagnostics.Stopwatch]::StartNew()
                        while (-not $acked -and -not $failed -and $clock.Elapsed.TotalSeconds -lt $wait) {
                            $reply = Receive-Packet $peer 100
                            if ($null -ne $reply -and $reply.From.Equals($client) -and $reply.Bytes.Length -ge 4) {
                                if ($reply.Bytes[1] -eq 5) { $failed = $true }
                                elseif ($reply.Bytes[1] -eq 4 -and
                                    ($reply.Bytes[2] * 256 + $reply.Bytes[3]) -eq ($block -band 0xffff)) { $acked = $true }
                            }
                            if (-not $acked -and $main.Available -gt 0) {
                                $other = Receive-Packet $main 0
                                if ($null -ne $other -and -not $other.From.Equals($client)) { $next = $other; $failed = $true }
                            }
                            if ($State.Stop) { $failed = $true }
                        }
                    }
                    if (-not $acked) { $failed = $true }
                    $block++
                }
                if ($failed) { [Console]::WriteLine("tftp: the transfer to $($client.Address) did not finish") }
                else { [Console]::WriteLine("tftp: sent $Name to $($client.Address)") }
            } finally { $peer.Close() }
        }
    } catch {
        $State.Error = $_.Exception.Message
        [Console]::WriteLine("tftp: server stopped: $($_.Exception.Message)")
    } finally {
        if (Get-Variable main -ErrorAction SilentlyContinue) { $main.Close() }
    }
}

function Start-Tftp([byte[]]$Data) {
    # A rule of this name can only be left from an earlier, killed run.
    Remove-NetFirewallRule -Name $FirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule -Name $FirewallRule -DisplayName 'W1700K flasher TFTP (temporary)' -Direction Inbound `
        -Action Allow -Protocol UDP -LocalPort 69 -InterfaceAlias $Adapter.Name -Profile Any | Out-Null
    $script:RuleMade = $true
    $state = [hashtable]::Synchronized(@{ Stop = $false; Ready = $false; Error = '' })
    $shell = [PowerShell]::Create()
    [void]$shell.AddScript($TftpServerCode.ToString()).AddArgument($state).AddArgument($Data).AddArgument($TftpName)
    $handle = $shell.BeginInvoke()
    $script:TftpServer = @{ State = $state; Shell = $shell; Handle = $handle }
    foreach ($try in 1..50) {
        if ($state.Ready -or $state.Error) { break }
        Start-Sleep -Milliseconds 200
    }
    if (-not $state.Ready) { throw "the TFTP server did not start. Is another TFTP server running? $($state.Error)" }
    Write-Host "TFTP server ready on $($Adapter.Name), serving $TftpName"
}

function Stop-Tftp {
    if (-not $TftpServer) { return }
    $TftpServer.State.Stop = $true
    [void]$TftpServer.Handle.AsyncWaitHandle.WaitOne(5000)
    $TftpServer.Shell.Dispose()
    $script:TftpServer = $null
}

# --------------------------------------------------------------------- SSH ---

# Run a command on the router. Command must not contain double quotes; pass
# anything longer as Script, which goes to sh on standard input. Streams are
# copied as bytes, because PowerShell pipes would corrupt binary data.
function Invoke-Router([string]$Command, [string]$Script, [string]$InFile, [string]$OutFile) {
    $via = Get-RouterRoute
    if ($null -ne $via -and $via -ne $Adapter.ifIndex) {
        Write-Warn "$RouterIp is no longer reached through $($Adapter.Name). Turn off Wi-Fi and VPN."
        return @{ Code = 255; Out = ''; Err = 'wrong network' }
    }
    if ($Script) { $Command = 'sh -s' }
    # Empty files of our own: the router's host key changes with every boot.
    $config = Join-Path $WorkDir 'ssh_config'
    $hosts = Join-Path $WorkDir 'known_hosts'
    [IO.File]::WriteAllText($config, '')
    [IO.File]::WriteAllText($hosts, '')
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $SshPath
    $info.Arguments = "-F `"$config`" -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 " +
        "-o ServerAliveCountMax=3 -o `"UserKnownHostsFile=\`"$hosts\`"`" -o StrictHostKeyChecking=no " +
        "-o LogLevel=ERROR root@$RouterIp `"$Command`""
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true

    if ($InFile) { $source = [IO.File]::OpenRead($InFile) }
    else { $source = New-Object IO.MemoryStream (, [Text.Encoding]::ASCII.GetBytes($Script.Replace("`r", ''))) }
    if ($OutFile) { $sink = [IO.File]::Create($OutFile) } else { $sink = New-Object IO.MemoryStream }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $info
    $started = $false
    try {
        $started = $process.Start()
        $stdout = $process.StandardOutput.BaseStream.CopyToAsync($sink)
        $stderr = $process.StandardError.ReadToEndAsync()
        $stdin = $source.CopyToAsync($process.StandardInput.BaseStream)
        # Short waits, so that Ctrl-C is noticed.
        while (-not $stdin.IsCompleted -and -not $process.HasExited) { Start-Sleep -Milliseconds 20 }
        try { $process.StandardInput.Close() } catch { }
        while (-not $process.WaitForExit(100)) { }
        while (-not ($stdout.IsCompleted -and $stderr.IsCompleted)) { Start-Sleep -Milliseconds 20 }
        $text = ''
        if (-not $OutFile) { $text = [Text.Encoding]::ASCII.GetString($sink.ToArray()) }
        return @{ Code = $process.ExitCode; Out = $text; Err = $stderr.Result }
    } finally {
        if ($started -and -not $process.HasExited) { try { $process.Kill() } catch { } }
        $source.Dispose()
        $sink.Dispose()
        $process.Dispose()
    }
}

# Same as FACTS_SH in w1700k_postflash.sh.
$FactsScript = @'
echo "hostname $(cat /proc/sys/kernel/hostname)"
DISTRIB_REVISION=; [ -f /etc/openwrt_release ] && . /etc/openwrt_release
echo "revision $DISTRIB_REVISION"
echo "boot_id $(cat /proc/sys/kernel/random/boot_id)"
echo "memavail $(sed -n "s/^MemAvailable: *\([0-9]*\).*/\1/p" /proc/meminfo)"
for m in /sys/class/mtd/mtd*; do
    case "${m##*/}" in *ro) continue ;; esac
    [ -f "$m/name" ] || continue
    echo "mtd ${m##*/} $(cat "$m/name") $(cat "$m/size") $(cat "$m/erasesize") $(cat "$m/writesize")"
done
for v in /sys/class/ubi/ubi*_*; do
    [ -f "$v/name" ] || continue
    echo "ubivol ${v##*/} $(cat "$v/name") $(( $(cat "$v/reserved_ebs") * $(cat "$v/usable_eb_size") )) $(cat "$v/type")"
done
for n in /sys/class/net/*; do echo "net ${n##*/} $(cat "$n/address")"; done
for p in /sys/class/ieee80211/*; do
    [ -e "$p" ] || continue
    echo "phy ${p##*/}"
    command -v iw >/dev/null &&
        iw phy "${p##*/}" info | sed -n "s/^[[:space:]]*Band \([0-9]*\):.*/band ${p##*/} \1/p"
done
true
'@

# Refresh $Facts. False when the router cannot be reached yet.
function Update-Facts {
    $result = Invoke-Router -Script $FactsScript
    if ($result.Code -eq 0) {
        $script:Facts = @($result.Out -split "`n" | Where-Object { $_ } | ForEach-Object { , ($_ -split ' ') })
        return $true
    }
    if ($result.Err -match 'Permission denied') {
        throw "$RouterIp asks for a password. This script logs in only to a router with no
        root password (the recovery system, or a fresh install)."
    }
    return $false
}
function Get-Fact([string]$Key) {
    foreach ($f in $Facts) { if ($f[0] -ceq $Key) { return (@($f | Select-Object -Skip 1) -join ' ') } }
    return ''
}
# Fields of an mtd partition or UBI volume by name, or $null.
function Get-Part([string]$Kind, [string]$Name) {
    foreach ($f in $Facts) { if ($f[0] -ceq $Kind -and $f[2] -ceq $Name) { return , $f } }
    return $null
}
function Get-Mac([string]$Name) {
    foreach ($f in $Facts) { if ($f[0] -ceq 'net' -and $f[1] -ceq $Name) { return $f[2].ToLowerInvariant() } }
    return ''
}
function Get-RemoteSha([string]$Path, [long]$Size) {
    $result = Invoke-Router -Command "head -c $Size $Path | sha256sum"
    if ($result.Code -ne 0) { return '' }
    return ($result.Out -split ' ')[0]
}
function Save-Remote([string]$Device, [string]$Path) {
    if ((Invoke-Router -Command "cat /dev/$Device" -OutFile $Path).Code -ne 0) { throw "could not read /dev/$Device" }
}
function Send-RemoteFile([string]$Path, [string]$Destination) {
    if ((Invoke-Router -Command "cat > $Destination" -InFile $Path).Code -ne 0) { throw "copying $Path to the router failed" }
    if ((Get-RemoteSha $Destination (Get-Item -LiteralPath $Path).Length) -ne (Get-Sha $Path)) {
        throw "$Destination on the router does not match $Path"
    }
    Write-Ok "copied $(Split-Path $Path -Leaf) to $Destination, SHA-256 matches"
}

# ----------------------------------------------- vendor and factory checks ---

# Same checks as w1700k_checks.py.
function Read-Vendor([string]$Path, [int]$EraseSize) {
    $data = [IO.File]::ReadAllBytes($Path)
    if ($data.Length -ne $VendorSize) { throw "vendor read is $($data.Length) bytes, expected $VendorSize" }
    $fields = New-Object 'Collections.Generic.Dictionary[string,string]'
    foreach ($line in ([Text.Encoding]::GetEncoding(28591).GetString($data, 0x400000, 0x1000) -csplit '[^ -~]')) {
        $at = $line.IndexOf('=')
        if ($at -ge 0 -and -not $fields.ContainsKey($line.Substring(0, $at))) {
            $fields.Add($line.Substring(0, $at), $line.Substring($at + 1))
        }
    }
    foreach ($key in 'serial_number', 'wan_mac', 'lan_mac', 'fan_id') { if (-not $fields.ContainsKey($key)) { $fields.Add($key, '') } }
    if ($fields['serial_number'] -cnotmatch '^W1700K') { throw "vendor partition: serial_number '$($fields['serial_number'])' does not start with W1700K" }
    foreach ($key in 'wan_mac', 'lan_mac') {
        $mac = $fields[$key]
        if ($mac -notmatch '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' -or $mac -eq '00:00:00:00:00:00' -or
            ([Convert]::ToInt32($mac.Substring(0, 2), 16) -band 1)) {
            throw "vendor partition: $key '$mac' is not a usable MAC address"
        }
    }
    $eeprom = -1
    foreach ($n in 0..3) {
        $offset = 0x405000 + $n * $EraseSize
        if ($data[$offset] -eq 0x90 -and $data[$offset + 1] -eq 0x79) { $eeprom = $offset; break }
    }
    if ($eeprom -lt 0) { throw 'vendor partition: no MT7996 EEPROM (90 79) in the first four blocks from 0x405000' }
    return @{ Data = $data; Serial = $fields['serial_number']; Wan = $fields['wan_mac'].ToLowerInvariant()
        Lan = $fields['lan_mac'].ToLowerInvariant(); FanId = $fields['fan_id']; Eeprom = $eeprom }
}

# Compare a factory volume dump with its vendor partition. True when it is good.
function Test-Factory([string]$Path, $Vendor) {
    $got = [IO.File]::ReadAllBytes($Path)
    if ($got.Length -lt 0x10000) { [Array]::Resize([ref]$got, 0x10000) }
    $eeprom = New-Object byte[] 7680
    [Array]::Copy($Vendor.Data, $Vendor.Eeprom, $eeprom, 0, 7680)
    $wan = [byte[]]@($Vendor.Wan -split ':' | ForEach-Object { [Convert]::ToByte($_, 16) })
    $lan = [byte[]]@($Vendor.Lan -split ':' | ForEach-Object { [Convert]::ToByte($_, 16) })
    $regions = @(
        @{ Name = 'EEPROM (Wi-Fi calibration)'; Offset = 0; Bytes = $eeprom; Required = $true },
        @{ Name = 'WAN MAC'; Offset = 0x5000; Bytes = $wan; Required = $true },
        @{ Name = 'LAN MAC'; Offset = 0x6000; Bytes = $lan; Required = $true },
        @{ Name = 'fan_id'; Offset = 0x7000; Bytes = [Text.Encoding]::ASCII.GetBytes($Vendor.FanId); Required = $false },
        @{ Name = 'serial'; Offset = 0x8000; Bytes = [Text.Encoding]::ASCII.GetBytes($Vendor.Serial); Required = $false })
    $good = $true
    foreach ($region in $regions) {
        $same = $true
        for ($i = 0; $i -lt $region.Bytes.Length; $i++) {
            if ($got[$region.Offset + $i] -ne $region.Bytes[$i]) { $same = $false; break }
        }
        if ($same) { continue }
        if ($region.Required) { Write-Fail "factory $($region.Name) differs from the vendor partition"; $good = $false }
        else { Write-Warn "factory $($region.Name) differs from the vendor partition" }
    }
    return $good
}

# ---------------------------------------------------------- install stages ---

function Get-EraseSize { return [int](Get-Part mtd vendor)[4] }

function Assert-Flash {
    foreach ($name in $PartitionSizes.Keys) {
        $part = Get-Part mtd $name
        if ($null -eq $part) { throw "no '$name' partition" }
        if ([long]$part[3] -ne $PartitionSizes[$name]) { throw "'$name' ($($part[1])) is $($part[3]) bytes, expected $($PartitionSizes[$name])" }
    }
    Write-Ok 'partitions vendor, chainloader and ubi have the expected sizes'
    $vendor = Get-Part mtd vendor
    switch ("$($vendor[4])/$($vendor[5])") {
        '262144/4096' { Write-Ok 'NAND is W25N04LV (256 KiB blocks, 4 KiB pages)' }
        '131072/2048' { Write-Ok 'NAND is W25N04KV (128 KiB blocks, 2 KiB pages)' }
        default { throw "unknown NAND geometry: erase size $($vendor[4]), page size $($vendor[5])" }
    }
}
function Assert-Volumes([string[]]$Names) {
    foreach ($name in $Names) { if ($null -eq (Get-Part ubivol $name)) { throw "UBI volume '$name' is missing" } }
    Write-Ok "UBI volumes present: $($Names -join ' ')"
}

# Stage 1. Returns 'rescue' or 'installed'.
function Wait-Router {
    Write-Step "Stage 1: waiting for the recovery system at $RouterIp (up to $WaitRecovery)"
    Write-Host '  The chainloader formats UBI, fetches the recovery image by TFTP and boots it.'
    Write-Host '  On the first boot this takes several minutes.'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $last = -60
    while (-not (Update-Facts)) {
        $now = $clock.Elapsed.TotalSeconds
        if ($now -ge (ConvertTo-Seconds $WaitRecovery)) {
            throw "no SSH answer from $RouterIp after $WaitRecovery.
        If the TFTP server above never logged `"sent ... to $RouterIp`", the chainloader did
        not ask for the recovery image: check the cable (yellow LAN port) and that
        the LED went through red to blue. If it did, the recovery system did not boot."
        }
        if ($now - $last -ge 60) {
            Write-Host ('  {0:mm\:ss} elapsed, no answer yet. Keep the W1700K powered on.' -f $clock.Elapsed)
            $last = $now
        }
        Start-Sleep -Seconds 10
    }
    $name = Get-Fact hostname
    $revision = Get-Fact revision
    if ($name -ceq $RescueHostname) {
        Write-Ok "recovery system up (hostname $name, revision $revision)"
        if ($ExpectedRevision) {
            if ($revision -cne $ExpectedRevision) { throw "recovery revision '$revision' is not this image set's '$ExpectedRevision'" }
            Write-Ok "recovery revision matches the image set ($revision)"
        }
        return 'rescue'
    }
    if ($ExpectedRevision -and $revision -ceq $ExpectedRevision) {
        Write-Ok "OpenWrt $revision is already installed (hostname $name); checking it only"
        return 'installed'
    }
    throw "$RouterIp is '$name', revision '$revision': not the recovery system and not the
        expected install. Nothing was written."
}

function Save-VendorBackup {
    $device = (Get-Part mtd vendor)[1]
    $first = Join-Path $WorkDir 'vendor.1'
    $second = Join-Path $WorkDir 'vendor.2'
    Save-Remote $device $first
    Save-Remote $device $second
    $sha = Get-Sha $first
    if ($sha -ne (Get-Sha $second)) { throw 'two reads of the vendor partition differ' }
    $vendor = Read-Vendor $first (Get-EraseSize)
    Write-Ok "vendor partition read twice, identical (SHA-256 $($sha.Substring(0, 16))...)"
    Write-Ok "serial $($vendor.Serial)"
    Write-Ok ('Wi-Fi calibration (EEPROM) at 0x{0:x}' -f $vendor.Eeprom)
    Write-Ok "MACs: WAN $($vendor.Wan), LAN $($vendor.Lan)"

    $folder = Join-Path $PSScriptRoot "backups\w1700k-$($vendor.Wan -replace ':', '')"
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $backup = Join-Path $folder 'vendor-mtd0.bin'
    if (Test-Path -LiteralPath $backup) {
        if ((Get-Sha $backup) -eq $sha) { Write-Ok "matches the earlier backup $backup"; return }
        $backup = Join-Path $folder "vendor-mtd0.$(Get-Date -Format yyyyMMdd-HHmmss).bin"
        Write-Warn 'differs from the earlier backup; keeping both'
    }
    Copy-Item -LiteralPath $first -Destination $backup
    if ((Get-Sha $backup) -ne $sha) { throw "could not save the vendor backup to $backup" }
    Set-ItemProperty -LiteralPath $backup -Name IsReadOnly -Value $true
    Write-Ok "backed up to $backup"
}

# Stage 2: nothing on the router's flash is written.
function Assert-Rescue {
    Write-Step 'Stage 2: read-only checks (nothing is written)'
    Assert-Flash
    Assert-Volumes ubootenv, ubootenv2, factory, recovery
    $size = [long](Get-Part ubivol recovery)[3]
    $need = (Get-Item -LiteralPath $RecoveryImage).Length
    if ($size -lt $need) { throw "recovery volume is $size bytes, the image needs $need" }
    Write-Ok "recovery volume ($size bytes) fits the recovery image ($need bytes)"
    $free = [long]('0' + (Get-Fact memavail))
    $need = [long](($need + (Get-Item -LiteralPath $SysupgradeImage).Length) / 1024 + 65536)
    if ($free -lt $need) { throw "router has $free KiB free RAM, needs $need KiB for the images" }
    Write-Ok "router has $free KiB free RAM"
    Save-VendorBackup
    Send-RemoteFile $RecoveryImage /tmp/recovery.itb
    Send-RemoteFile $SysupgradeImage /tmp/sysupgrade.itb
    $result = Invoke-Router -Command 'sysupgrade -T /tmp/sysupgrade.itb'
    if ($result.Code -ne 0) { throw "sysupgrade -T rejected the image: $($result.Out)$($result.Err)" }
    Write-Ok 'sysupgrade -T accepts the image for this board'
}

function Test-RecoveryVolume {
    $device = (Get-Part ubivol recovery)[1]
    return (Get-RemoteSha "/dev/$device" (Get-Item -LiteralPath $RecoveryImage).Length) -eq (Get-Sha $RecoveryImage)
}

# Stage 3: the only stage that writes flash.
function Install-Images {
    Write-Step 'Stage 3: installing'
    if (-not $Yes) {
        Write-Host "`nAll checks passed. Next, this writes flash on the W1700K:"
        Write-Host "  - the recovery image into the 'recovery' UBI volume"
        Write-Host '  - OpenWrt with sysupgrade -n (clean configuration), then a reboot'
        if ((Read-Host 'Type yes to install') -cne 'yes') { throw 'not confirmed; nothing was written' }
    }
    $device = (Get-Part ubivol recovery)[1]
    if (Test-RecoveryVolume) {
        Write-Ok "recovery volume ($device) already holds this image"
    } else {
        if ((Invoke-Router -Command "ubiupdatevol /dev/$device /tmp/recovery.itb").Code -ne 0) { throw 'ubiupdatevol failed' }
        if (-not (Test-RecoveryVolume)) { throw 'recovery volume read-back does not match the image' }
        Write-Ok "recovery image written to $device and read back"
    }
    $oldBoot = Get-Fact boot_id
    Write-Host '  Running sysupgrade -n. The W1700K then reboots. Do not remove power.'
    # sysupgrade closes every session, so its exit status says nothing.
    [void](Invoke-Router -Command 'sysupgrade -n /tmp/sysupgrade.itb')

    Write-Step "Waiting for the W1700K to reboot into OpenWrt (up to $WaitReboot)"
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $last = 0
    Start-Sleep -Seconds 30
    while (-not ((Update-Facts) -and (Get-Fact boot_id) -cne $oldBoot)) {
        $now = $clock.Elapsed.TotalSeconds
        if ($now -ge (ConvertTo-Seconds $WaitReboot)) { throw "no answer from a rebooted W1700K after $WaitReboot" }
        if ($now - $last -ge 60) {
            Write-Host ('  {0:mm\:ss} elapsed. Keep the W1700K powered on.' -f $clock.Elapsed)
            $last = $now
        }
        Start-Sleep -Seconds 10
    }
    if ((Get-Fact hostname) -ceq $RescueHostname) { throw 'the W1700K rebooted into the recovery system again: sysupgrade did not install' }
    Write-Ok "rebooted (hostname $(Get-Fact hostname))"
}

# Stage 4. Read-only. Reports every problem, then throws if there was one.
function Assert-Install {
    Write-Step 'Stage 4: checking the installed system'
    $bad = 0
    $revision = Get-Fact revision
    if (-not $ExpectedRevision) { Write-Warn "no revision pinned for this image set; installed: $revision" }
    elseif ($revision -ceq $ExpectedRevision) { Write-Ok "OpenWrt revision $revision, as built" }
    else { Write-Fail "revision is '$revision', expected '$ExpectedRevision'"; $bad++ }
    Assert-Flash
    try { Assert-Volumes fit, rootfs_data, factory, recovery, ubootenv, ubootenv2 } catch { Write-Fail $_.Exception.Message; $bad++ }

    $now = Join-Path $WorkDir 'vendor.now'
    $before = Join-Path $WorkDir 'vendor.1'
    Save-Remote (Get-Part mtd vendor)[1] $now
    $vendor = Read-Vendor $now (Get-EraseSize)
    if (Test-Path -LiteralPath $before) {
        if ((Get-Sha $before) -eq (Get-Sha $now)) { Write-Ok 'vendor partition unchanged by the install' }
        else { Write-Fail 'vendor partition changed during the install'; $bad++ }
    }
    if (Get-Part ubivol factory) {
        $dump = Join-Path $WorkDir 'factory.bin'
        Save-Remote (Get-Part ubivol factory)[1] $dump
        if (Test-Factory $dump $vendor) { Write-Ok 'factory volume holds the Wi-Fi calibration and MACs from the vendor partition' } else { $bad++ }
    }
    if (Get-Part ubivol recovery) {
        if (Test-RecoveryVolume) { Write-Ok 'recovery volume holds the recovery image (reset-button recovery works without a PC)' }
        else { Write-Fail "recovery volume does not hold this set's recovery image"; $bad++ }
    }
    foreach ($pair in @(@('wan', $vendor.Wan), @('br-lan', $vendor.Lan))) {
        $mac = Get-Mac $pair[0]
        if ($mac -eq $pair[1]) { Write-Ok "$($pair[0]) MAC $mac" }
        else { Write-Fail "$($pair[0]) MAC is '$mac', expected $($pair[1])"; $bad++ }
    }
    if (-not (Get-Fact phy)) {
        Write-Fail 'no Wi-Fi radio (/sys/class/ieee80211 is empty)'; $bad++
    } else {
        $bands = @($Facts | Where-Object { $_[0] -ceq 'band' } | ForEach-Object { $_[2] })
        $missing = @('1', '2', '4' | Where-Object { $bands -notcontains $_ })
        if ($missing.Count -eq 0) { Write-Ok 'Wi-Fi: 2.4 GHz, 5 GHz and 6 GHz' }
        else { Write-Fail "Wi-Fi band(s) $($missing -join ' ') missing (found: $($bands -join ' '))"; $bad++ }
    }
    if ($bad) { throw "$bad check(s) of the installed system failed" }
}

function Wait-ForUser {
    Write-Host "`nEach transfer is logged below (`"sent ... to $RouterIp`")."
    Read-Host "Press Enter to stop serving and restore the settings of $($Adapter.Name)" | Out-Null
}

function Complete-AfterTftp {
    if (-not $Install) { Wait-ForUser; return }
    try {
        if ((Wait-Router) -eq 'rescue') { Assert-Rescue; Install-Images }
        Assert-Install
    } catch {
        Write-Fail $_.Exception.Message
        $script:ExitCode = 1
        Write-Host "`n== Stopped: see FAIL above =="
        Write-Host 'Nothing after the failed step was written. You can look around from another'
        Write-Host 'PowerShell window, with Wi-Fi still off:'
        Write-Host "  $SshHint"
        Write-Host 'To resume without sending the chainloader again, press Enter below, then run'
        Write-Host 'this script with:  -TftpOnly -Install'
        Wait-ForUser
        return
    }
    Write-Host "`n== Done: OpenWrt is installed and checked =="
    if ($Finish) {
        if ((Invoke-Router -Script $MoveCommand).Code -eq 0) {
            Write-Host 'The router is moving to 192.168.2.1. Still to do: set a root password.'
            Write-Host 'Once this PC has a 192.168.2.x address, run:  ssh root@192.168.2.1   then: passwd'
            Write-Host 'Then open http://192.168.2.1'
            return
        }
        Write-Host 'Could not move the router off 192.168.1.x. Do it by hand:'
    }
    Write-Host 'Before you turn Wi-Fi back on, in another PowerShell window:'
    Write-Host '  1. Log in and set a root password with passwd:'
    Write-Host "       $SshHint"
    Write-Host '  2. In that login, move the router off 192.168.1.x:'
    Write-Host "       $MoveCommand"
    Write-Host 'Then press Enter here and open http://192.168.2.1'
    Wait-ForUser
}

# --------------------------------------------------------------------- run ---

$oldInputEncoding = $null
try {
    if ($env:OS -ne 'Windows_NT') { throw 'this version is for Windows. Use the .sh version for Linux or macOS.' }
    if ($Verify -and ($Check -or $Tftp -or $TftpOnly -or $Install -or $Image)) { throw '-Verify takes no other mode' }
    if (($Yes -or $Finish) -and -not $Install) { throw '-Yes and -Finish only go with -Install' }
    if ($TftpOnly -and $Image) { throw '-TftpOnly sends no image; drop -Image' }
    $send = -not ($TftpOnly -or $Verify)
    $serve = [bool]($Tftp -or $TftpOnly -or $Install)
    $admin = (New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $Check -and -not $admin) { throw 'open PowerShell with "Run as administrator" and run this again.' }
    if ($Install -or $Verify) {
        $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $ssh) { throw 'the OpenSSH client is missing. Add it in Settings > System > Optional features.' }
        $SshPath = $ssh.Path
    }

    Write-Host @"
== Before you start ==
This PC must be off every other network while it talks to the router. The
router uses $RouterIp, which may also be your home network's address.

  1. First, the images are checked. Stay online for that.
  2. Then the script stops and asks you to turn off Wi-Fi and any VPN, and to
     connect this PC by Ethernet to a yellow LAN port of the W1700K.

You have no internet until it finishes, so open any instructions you need now.
On a laptop, connect the charger and keep the lid open.

"@

    # Image set defaults; the release digests are those in the Linux script.
    $lvUrl = ''
    $setFolder = 'lv'
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'images\lv') -PathType Container) {
        if (-not $ImageSet) { $ImageSet = 'lv' }
    } elseif ($ImageSet -ne 'release') {
        $tag = Find-LvRelease
        if ($tag) {
            $ImageSet = 'lv'
            $setFolder = $tag
            $lvUrl = "https://github.com/$LvRepo/releases/download/$tag/"
        } elseif ($null -eq $tag) {
            throw "no images\lv folder, and GitHub could not be asked for the lv images.
       Check the internet connection, or choose smazurov's W25N04KV-only set with -ImageSet release."
        } elseif ($ImageSet) {
            throw 'no images\lv folder, and no lv images are published. Copy an images\lv folder here,
       or use -ImageSet release (W25N04KV units only).'
        } else {
            # Only a clear "not there" selects the other firmware, never a network error.
            $ImageSet = 'release'
            Write-Host 'Note: no images\lv folder, and the lv images are not published yet, so using'
            Write-Host "      smazurov's release. It supports only W25N04KV units."
        }
    }
    if ($ImageSet -eq 'release') { $setFolder = 'release' }
    $folder = Join-Path $PSScriptRoot "images\$setFolder"
    $url = ''; $recoveryUrl = ''; $sysupgradeUrl = ''; $defaultSysupgrade = ''; $sysupgradeSha = $null
    if ($ImageSet -eq 'lv') {
        $manifest = Join-Path $folder 'SHA256SUMS'
        $defaultImage = Join-Path $folder 'w1700k-lv-chainloader.multiupgrade.bin'
        $defaultSysupgrade = Join-Path $folder 'openwrt-airoha-an7581-gemtek_w1700k-ubi-squashfs-sysupgrade.itb'
        if ($lvUrl) {
            $url = $lvUrl + (Split-Path $defaultImage -Leaf)
            $recoveryUrl = $lvUrl + $TftpName
            $sysupgradeUrl = $lvUrl + (Split-Path $defaultSysupgrade -Leaf)
        }
        $imageSha = Get-ManifestSha $manifest (Split-Path $defaultImage -Leaf)
        $recoverySha = Get-ManifestSha $manifest $TftpName
        $sysupgradeSha = Get-ManifestSha $manifest (Split-Path $defaultSysupgrade -Leaf)
        $bootInfo = Join-Path $folder 'w1700k-boot.info'
        if (-not $PSBoundParameters.ContainsKey('ExpectedRevision') -and (Test-Path -LiteralPath $bootInfo)) {
            $ExpectedRevision = "$(Get-Content -LiteralPath $bootInfo | Where-Object { $_ -like 'revision=*' } | Select-Object -First 1)" -replace '^revision=', ''
        }
    } else {
        $defaultImage = Join-Path $folder 'smazurov-chainloader.multiupgrade.bin'
        $url = 'https://github.com/shortcake-fighter/multiupgrade/releases/download/smazurov-w1700k-boot-2026.11.12-069ef6f-multiupgrade-image/smazurov-chainloader.multiupgrade.bin'
        $imageSha = '85a4c3ca2322d32be75ec9f0d997d6460f497a7bdd490cc1ea2cb22aaa905faf'
        $recoveryUrl = "https://github.com/smazurov/w1700k-boot/releases/download/2026.11.12-069ef6f/$TftpName"
        $recoverySha = '881949b01f00d2ddfeb2e2633bbb19aba7be86d344edb831d3ec06b6e07df41a'
    }
    if ($PSBoundParameters.ContainsKey('Sha256')) { $imageSha = $Sha256 }
    if ($PSBoundParameters.ContainsKey('RecoverySha256')) { $recoverySha = $RecoverySha256 }
    if ($SysupgradeImage) { $sysupgradeSha = $null }
    if ($PSBoundParameters.ContainsKey('SysupgradeSha256')) { $sysupgradeSha = $SysupgradeSha256 }

    if ($send) {
        if (-not $Image) { $Image = $defaultImage; Get-DefaultFile $url $Image $imageSha }
        $Image = (Resolve-Path -LiteralPath $Image).ProviderPath
        Confirm-File 'Chainloader image' $Image $imageSha 'Sha256'
        $imageBytes = [IO.File]::ReadAllBytes($Image)
        if ($imageBytes.Length -gt 65535 * 1024) { throw 'the chainloader image is too large for MultiUpgrade' }
    }
    if ($serve -or $Verify) {
        if (-not $RecoveryImage) { $RecoveryImage = Join-Path $folder $TftpName; Get-DefaultFile $recoveryUrl $RecoveryImage $recoverySha }
        $RecoveryImage = (Resolve-Path -LiteralPath $RecoveryImage).ProviderPath
        Confirm-File 'Recovery image' $RecoveryImage $recoverySha 'RecoverySha256'
        $recoveryBytes = [IO.File]::ReadAllBytes($RecoveryImage)
    }
    if ($Install) {
        if (-not $SysupgradeImage -and $defaultSysupgrade) {
            $SysupgradeImage = $defaultSysupgrade
            Get-DefaultFile $sysupgradeUrl $SysupgradeImage $sysupgradeSha
        }
        if (-not $SysupgradeImage) { throw "the $ImageSet set has no sysupgrade image. Give -SysupgradeImage and -SysupgradeSha256." }
        if (-not (Test-Path -LiteralPath $SysupgradeImage)) { throw "Sysupgrade image not found: $SysupgradeImage" }
        $SysupgradeImage = (Resolve-Path -LiteralPath $SysupgradeImage).ProviderPath
        Confirm-File 'Sysupgrade image' $SysupgradeImage $sysupgradeSha 'SysupgradeSha256'
        Write-Host "Expected OpenWrt revision: $(if ($ExpectedRevision) { $ExpectedRevision } else { 'none pinned' })"
    }

    if ($Check) {
        Write-Host "`nCheck passed. No packets were sent and no network settings were changed."
    } else {
        $WorkDir = Join-Path ([IO.Path]::GetTempPath()) "w1700k-$([Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $WorkDir | Out-Null
        # With a UTF-8 console, PowerShell 5.1 would put a byte-order mark in
        # front of everything sent to ssh.
        if ([Console]::InputEncoding.GetPreamble().Length -gt 0) {
            $oldInputEncoding = [Console]::InputEncoding
            [Console]::InputEncoding = New-Object Text.UTF8Encoding $false
        }
        # Keep Windows awake through the long waits, until this process ends.
        try {
            Add-Type -Namespace W1700K -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);'
            [void][W1700K.Power]::SetThreadExecutionState([uint32]2147483649)
        } catch { Write-Host 'Note: could not keep Windows awake. Make sure it does not sleep.' }

        Wait-Isolation $send
        Enable-HostAddress
        if ($Verify) {
            if (-not (Update-Facts)) { throw "no SSH answer from $RouterIp" }
            if ((Get-Fact hostname) -ceq $RescueHostname) { throw "$RouterIp is the recovery system; nothing is installed to verify" }
            Assert-Install
            Write-Host "`n== All checks passed =="
        } elseif ($send) {
            Write-Host "`n== Live broadcast on $($Adapter.Name) for $Time ($ImageSet images) =="
            Write-Host 'Any compatible router on this cable may be erased. Connect only the W1700K.'
            Write-Host 'If Windows asks whether PowerShell may use the network, choose Allow.'
            Read-Host "Unplug the W1700K's power, then press Enter to start the broadcast (Ctrl-C to cancel)" | Out-Null
            Write-Host "`nPlug the W1700K back in now, so it boots into the broadcast."
            $finished = $false
            try { Send-Broadcast $imageBytes (ConvertTo-Seconds $Time); $finished = $true }
            finally {
                if (-not $finished) {
                    Write-Host "`nThe broadcast stopped early. The W1700K may still be writing flash:"
                    Write-Host 'do not remove its power until its LED shows it has finished.'
                }
            }
            if ($serve) { Start-Tftp $recoveryBytes }
            Write-Host "`nPower-cycle the W1700K now: unplug power, wait 2 seconds, plug it back in."
            Write-Host 'If this router already ran OpenWrt before this install: once the LED turns'
            Write-Host 'red, hold reset until it turns blue. Otherwise it starts the old OpenWrt.'
            Write-Host 'On a stock router, do not press anything.'
            if ($serve) {
                if ($Install) { Read-Host "Press Enter once the W1700K is powered back on (the $WaitRecovery wait starts then)" | Out-Null }
                Complete-AfterTftp
            } else {
                Write-Host 'The chainloader is ready when the LED is blue (about 10 minutes). It then asks'
                Write-Host "$HostIp for the recovery image. To serve it, run this script with: -TftpOnly"
            }
        } else {
            Start-Tftp $recoveryBytes
            Write-Host "`nPower on the W1700K if it is off. If it is already running the recovery"
            Write-Host 'system (LED blinking blue), leave it alone.'
            Complete-AfterTftp
        }
    }
} catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    $ExitCode = 1
} finally {
    # Also runs on Ctrl-C.
    Stop-Tftp
    Restore-Network
    if ($oldInputEncoding) { [Console]::InputEncoding = $oldInputEncoding }
    if ($WorkDir) { Write-Host "Working files (dumps of the router's vendor data) are in $WorkDir" }
}
exit $ExitCode

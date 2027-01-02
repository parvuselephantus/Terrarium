<#
Terrarium 1.5.0 - the AI cage: isolated Debian VMs on Hyper-V for AI agents.
(Formerly "AI Cage": internal names - the .aicage folder, the AICage switch, the Aic commands -
keep the old name so existing VMs go on working.)
Start it with Terrarium.cmd (it asks for Administrator rights).   Terrarium.cmd console = commands only.

Part 1 is the engine (loaded as an in-memory PowerShell module), part 2 the window.
Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
#>
param([switch]$Console)
$AicToolRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

# =============================================================================================
# Part 1: the engine, loaded as the in-memory module "AiCage"
# =============================================================================================
$AicModuleBlock = {
param($AicToolRoot)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# ---- Private/Cleanup.ps1 --------------------------------------------------------------
# Leftovers: things Terrarium made for VMs that no longer exist (e.g. a VM deleted in Hyper-V
# Manager instead of with Remove-AicVm, or a removal that stopped half way).

function Get-AicLeftovers {
    $names = @(Get-AicState | ForEach-Object { $_.Name })
    $items = New-Object System.Collections.Generic.List[object]

    Get-LocalUser -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'aic-*' -and ("$($_.Description)" -like 'Terrarium*' -or "$($_.Description)" -like 'AI Cage*') -and $names -notcontains $_.Name.Substring(4) } |
        ForEach-Object { $items.Add([pscustomobject]@{ Kind = 'Account'; Name = $_.Name; Detail = 'share account'; Sid = $_.SID.Value }) }

    Get-SmbShare -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'AICage-*' -and $names -notcontains ($_.Name.Substring(7) -replace '\.\d+$', '') } |
        ForEach-Object { $items.Add([pscustomobject]@{ Kind = 'Share'; Name = $_.Name; Detail = $_.Path; Sid = $null }) }

    Get-NetFirewallRule -Name 'AICage-SMB-*', 'AICage-NoSMB-*', 'AICage-LanSsh-*', 'AICage-LanPorts-*' -ErrorAction SilentlyContinue |
        Where-Object { $names -notcontains ($_.Name -replace '^AICage-((No)?SMB|LanSsh|LanPorts)-', '') } |
        ForEach-Object { $items.Add([pscustomobject]@{ Kind = 'Firewall'; Name = $_.Name; Detail = $_.DisplayName; Sid = $null }) }

    $putty = 'HKCU:\Software\SimonTatham\PuTTY\Sessions'
    if (Test-Path $putty) {
        Get-ChildItem $putty | Where-Object { $_.PSChildName -like 'AICage-*' -and $names -notcontains $_.PSChildName.Substring(7) } |
            ForEach-Object { $items.Add([pscustomobject]@{ Kind = 'PuTTY'; Name = $_.PSChildName; Detail = 'saved PuTTY session'; Sid = $null }) }
    }

    # Port forwards to an address in the VM subnet that no VM has any more.
    $ips = @(Get-AicState | ForEach-Object { $_.Ip })
    Get-AicPortProxy | Where-Object { $_.ConnectAddress -like "$((Get-AicConfig).SubnetBase).*" -and $ips -notcontains $_.ConnectAddress } |
        ForEach-Object { $items.Add([pscustomobject]@{ Kind = 'Port'; Name = "$($_.ListenAddress):$($_.ListenPort)"; Detail = "forward to $($_.ConnectAddress):$($_.ConnectPort)"; Sid = $_ }) }

    # The fixed folder AI Cage 0.1 used, unless it is still the tool folder or holds a VM.
    $old = 'C:\AICage'
    $root = (Get-AicConfig).Root.TrimEnd('\')
    if ((Test-Path -LiteralPath $old) -and $root -ine $old -and -not (Test-AicFolderHasVm $old)) {
        $items.Add([pscustomobject]@{ Kind = 'Folder'; Name = $old; Detail = 'files of AI Cage 0.1 (old images, logs, keys)'; Sid = $null })
    }
    return $items.ToArray()
}

function Test-AicFolderHasVm([string]$Path) {
    $p = $Path.TrimEnd('\') + '\'
    foreach ($vm in @(Get-VM -ErrorAction SilentlyContinue)) {
        if ("$($vm.Path)\" -like "$p*") { return $true }
        foreach ($d in @(Get-VMHardDiskDrive -VMName $vm.Name -ErrorAction SilentlyContinue)) { if ("$($d.Path)" -like "$p*") { return $true } }
    }
    return $false
}

function Remove-AicLeftovers {
    <#
    .SYNOPSIS
    Removes share accounts, shares, firewall rules and PuTTY sessions of VMs that no longer
    exist, and the folder of AI Cage 0.1 (C:\AICage) when no VM uses it.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()
    if (-not (Test-AicAdmin)) { throw 'Run as Administrator.' }
    $items = @(Get-AicLeftovers)
    if (-not $items.Count) { Write-Host 'Nothing left over.'; return }
    if (-not $PSCmdlet.ShouldProcess("$($items.Count) leftover item(s)", 'Remove')) { return }
    Start-AicLog 'cleanup'
    Initialize-AicNative
    $sharePaths = @($items | Where-Object Kind -eq 'Share' | ForEach-Object { $_.Detail })
    foreach ($it in $items) {
        try {
            switch ($it.Kind) {
                'Share' { Write-AicLog "Remove-SmbShare $($it.Name)" -Level Cmd; Remove-SmbShare -Name $it.Name -Force }
                'Firewall' { Write-AicLog "Remove-NetFirewallRule $($it.Name)" -Level Cmd; Remove-NetFirewallRule -Name $it.Name }
                'PuTTY' { Write-AicLog "Remove PuTTY session $($it.Name)" -Level Cmd; Remove-Item "HKCU:\Software\SimonTatham\PuTTY\Sessions\$($it.Name)" -Recurse -Force }
                'Port' { Remove-AicPortProxy -Entry $it.Sid }
                'Account' {
                    Write-AicLog "Remove user rights and account $($it.Name)" -Level Cmd
                    [AiCage.Native.Lsa]::RemoveAllRights($it.Sid)
                    foreach ($sp in $sharePaths) {
                        if ($sp -and (Test-Path -LiteralPath $sp)) {
                            Invoke-AicNative -FilePath 'icacls.exe' -ArgumentList @($sp, '/remove', "*$($it.Sid)") -Quiet -OkExitCodes 0, 1332 | Out-Null
                        }
                    }
                    Remove-LocalUser -SID $it.Sid
                }
                'Folder' {
                    if (Test-AicFolderHasVm $it.Name) { Write-AicLog "Kept $($it.Name): a VM uses it" -Level Warn; continue }
                    Write-AicLog "Remove-Item $($it.Name) -Recurse" -Level Cmd
                    Remove-Item -LiteralPath $it.Name -Recurse -Force
                }
            }
        } catch {
            Write-AicLog "Could not remove $($it.Kind) $($it.Name): $($_.Exception.Message)" -Level Error
        }
    }
    Write-AicLog 'Cleanup finished.' -Level Ok
}

# ---- Private/CloudInit.ps1 ------------------------------------------------------------
# cloud-init "NoCloud" seed: a tiny ISO labelled "cidata" that configures the VM on first boot.

$script:AicTimeZones = @{
    'Central European Standard Time' = 'Europe/Warsaw'
    'W. Europe Standard Time'        = 'Europe/Berlin'
    'Romance Standard Time'          = 'Europe/Paris'
    'GMT Standard Time'              = 'Europe/London'
    'FLE Standard Time'              = 'Europe/Kyiv'
    'E. Europe Standard Time'        = 'Europe/Chisinau'
    'GTB Standard Time'              = 'Europe/Bucharest'
    'Russian Standard Time'          = 'Europe/Moscow'
    'Eastern Standard Time'          = 'America/New_York'
    'Central Standard Time'          = 'America/Chicago'
    'Mountain Standard Time'         = 'America/Denver'
    'Pacific Standard Time'          = 'America/Los_Angeles'
    'UTC'                            = 'Etc/UTC'
}

$script:AicKeyboards = @{ pl = 'pl'; de = 'de'; fr = 'fr'; gb = 'gb'; us = 'us'; cz = 'cz'; sk = 'sk'; ua = 'ua'; es = 'es'; it = 'it' }

function Get-AicDefaultTimeZone {
    $id = (Get-TimeZone).Id
    if ($script:AicTimeZones.ContainsKey($id)) { return $script:AicTimeZones[$id] }
    Write-AicLog "No Linux name known for Windows time zone '$id' - using UTC (pass -TimeZone to choose)" -Level Warn
    return 'Etc/UTC'
}

function Get-AicDefaultKeyboard {
    $tag = (Get-Culture).Name                  # e.g. pl-PL
    $cc = ($tag -split '-')[-1].ToLower()
    if ($cc -eq 'uk') { $cc = 'gb' }
    if ($script:AicKeyboards.ContainsKey($cc)) { return $script:AicKeyboards[$cc] }
    return 'us'
}

function ConvertTo-AicYamlString([string]$s) { return "'" + $s.Replace("'", "''") + "'" }
function ConvertTo-AicB64([string]$s) { return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($s -replace "`r`n", "`n"))) }

# Runs as root. Written to disk every 30 s (not 5 min), so even a hard hang leaves its traces.
$script:AicJournalSetup = 'mkdir -p /etc/systemd/journald.conf.d /var/log/journal && printf "[Journal]\nStorage=persistent\nSyncIntervalSec=30s\n" > /etc/systemd/journald.conf.d/terrarium.conf && systemd-tmpfiles --create --prefix /var/log/journal && systemctl restart systemd-journald'

# Makes the VM's mounts of its shared folders exactly the list in WANT ("<SMB share> <ro 0|1>
# <name>" each): //laptop/<share> on /mnt/<name>, linked as ~/<name>. Lines of ours that are no
# longer wanted are unmounted and removed; unchanged ones are left alone, so open files stay open.
# Runs as root; needs USER_NAME, HOST_IP and log(). Used at the first boot and on every change.
$script:AicMountSyncScript = @'
uid=$(id -u "$USER_NAME"); gid=$(id -g "$USER_NAME")
base="credentials=/root/.smb-aicage,uid=$uid,gid=$gid,vers=3.1.1,file_mode=0775,dir_mode=0775,_netdev,nofail,x-systemd.automount"
mark=' cifs .*credentials=/root/.smb-aicage'
new=""
for w in "${WANT[@]}"; do
  set -- $w
  o="$base"; [ "$2" = 1 ] && o="ro,$o"
  new="$new//$HOST_IP/$1 /mnt/$3 cifs $o 0 0"$'\n'
done
old=$(grep -- "$mark" /etc/fstab || true)
while IFS= read -r line; do
  [ -n "$line" ] || continue
  printf '%s' "$new" | grep -qxF -- "$line" && continue
  dir=$(echo "$line" | awk '{print $2}')
  systemctl stop "$(systemd-escape -p --suffix=automount "$dir")" 2>/dev/null || true
  umount -l "$dir" 2>/dev/null || true
  link="/home/$USER_NAME/${dir#/mnt/}"
  if [ -L "$link" ] && [ "$(readlink "$link")" = "$dir" ]; then rm -f "$link"; fi
  rmdir "$dir" 2>/dev/null || true
  log "shared folder at $dir unmounted (taken away or changed)"
done <<< "$old"
{ grep -v -- "$mark" /etc/fstab || true; printf '%s' "$new"; } > /etc/fstab.aicage
cat /etc/fstab.aicage > /etc/fstab && rm -f /etc/fstab.aicage
systemctl daemon-reload
for w in "${WANT[@]}"; do
  set -- $w
  dir="/mnt/$3"; link="/home/$USER_NAME/$3"
  o="$base"; [ "$2" = 1 ] && o="ro,$o"
  mkdir -p "$dir"
  if ! printf '%s\n' "$old" | grep -qxF -- "//$HOST_IP/$1 $dir cifs $o 0 0"; then
    umount -l "$dir" 2>/dev/null || true
    systemctl restart "$(systemd-escape -p --suffix=automount "$dir")" 2>/dev/null || true
  fi
  if ls "$dir" >/dev/null 2>&1; then log "shared folder mounted at $dir (~/$3)"; else log "WARNING: shared folder $1 did not mount at $dir"; fi
  if { [ ! -e "$link" ] && [ ! -L "$link" ]; } || [ "$(readlink "$link" 2>/dev/null)" = "$dir" ] || { [ -L "$link" ] && [ ! -e "$link" ]; }; then
    ln -sfn "$dir" "$link" && chown -h "$USER_NAME:$USER_NAME" "$link"
  else
    log "WARNING: ~/$3 already exists in the VM, so the shared folder is only at $dir - give it another name in Terrarium"
  fi
done
'@

function New-AicMountSyncScript {
    # The script above with this VM's list of shared folders.
    param([Parameter(Mandatory)]$State)
    $want = @(Get-AicShares $State | ForEach-Object { "'{0} {1} {2}'" -f $_.ShareName, $(if ($_.ReadOnly) { 1 } else { 0 }), $_.Name })
    return "WANT=($($want -join ' '))`n" + $script:AicMountSyncScript
}

function New-AicFirstBootScript {
    param($State, [string]$Keyboard)
    $lines = @(
        '#!/bin/bash'
        '# Terrarium first-boot setup. Runs once, from cloud-init; output lands in /var/log/cloud-init-output.log.'
        'set -u'
        "USER_NAME='$($State.User)'; HOST_IP='$(Get-AicHostIp)'; KB='$Keyboard'"
        'log() { echo "aicage: $*"; }'
        ''
        'if [ -f /etc/locale.gen ]; then'
        '  sed -i "s/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/" /etc/locale.gen'
        '  locale-gen >/dev/null && update-locale LANG=en_US.UTF-8 && log "locale en_US.UTF-8"'
        'fi'
        '[ -f /etc/default/keyboard ] && sed -i "s/^XKBLAYOUT=.*/XKBLAYOUT=\"$KB\"/" /etc/default/keyboard'
        '# Keep the system log across restarts: after a hang, "journalctl -b -1" shows what happened.'
        $script:AicJournalSetup
        ''
        $(if (Test-AicHasShare $State) { New-AicMountSyncScript -State $State } else { 'log "no shared folder: this VM sees no folder of the laptop"' })
        ''
        'if [ -x /usr/local/sbin/aicage-setup.sh ]; then'
        '  log "running setup script"'
        '  USER_NAME="$USER_NAME" /usr/local/sbin/aicage-setup.sh || { log "ERROR: setup script failed with code $?"; exit 1; }'
        'fi'
        ''
        '# Once cloud-init has finished: switch it off for later boots (the seed disk is removed) and'
        '# delete its copies of user-data, which contain the passwords.'
        'systemd-run --no-block --unit=aicage-scrub /bin/sh -c "while [ ! -f /var/lib/cloud/instance/boot-finished ]; do sleep 2; done; sleep 3; touch /etc/cloud/cloud-init.disabled; rm -f /var/lib/cloud/instances/*/user-data.txt* /var/lib/cloud/instances/*/cloud-config.txt /var/lib/cloud/instances/*/obj.pkl /run/cloud-init/instance-data-sensitive.json /run/cloud-init/combined-cloud-config.json" || log "WARNING: could not schedule the user-data cleanup"'
        'log "first boot setup finished"'
    )
    return ($lines -join "`n") + "`n"
}

function New-AicUserData {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$LinuxPassword,
        [string]$SharePassword,
        [Parameter(Mandatory)][string]$PublicKey,
        [string]$TimeZone, [string]$Keyboard,
        [string[]]$Packages, [string]$SetupScript,
        [bool]$PasswordlessSudo, [bool]$Upgrade, [int]$SwapMB
    )
    $q = { param($s) ConvertTo-AicYamlString $s }
    $y = New-Object System.Collections.Generic.List[string]
    $y.Add('#cloud-config')
    $y.Add("hostname: $($State.Name)")
    $y.Add('manage_etc_hosts: true')
    $y.Add("timezone: $(& $q $TimeZone)")
    $y.Add('users:')
    $y.Add("  - name: $(& $q $State.User)")
    $y.Add("    gecos: 'Terrarium user'")
    $y.Add('    groups: [sudo, adm]')
    $y.Add('    shell: /bin/bash')
    if ($PasswordlessSudo) { $y.Add("    sudo: 'ALL=(ALL) NOPASSWD:ALL'") }
    $y.Add('    ssh_authorized_keys:')
    $y.Add("      - $(& $q $PublicKey.Trim())")
    $y.Add('chpasswd:')
    $y.Add('  expire: false')
    $y.Add('  users:')
    $y.Add("    - name: $(& $q $State.User)")
    $y.Add("      password: $(& $q $LinuxPassword)")
    $y.Add('      type: text')
    $y.Add('ssh_pwauth: true')
    $y.Add('disable_root: true')
    $y.Add('package_update: true')
    $y.Add("package_upgrade: $(if ($Upgrade) { 'true' } else { 'false' })")
    $y.Add('packages:')
    foreach ($p in $Packages) { $y.Add("  - $(& $q $p)") }
    if ($SwapMB -gt 0) {
        $bytes = [int64]$SwapMB * 1MB
        $y.Add('swap:')
        $y.Add('  filename: /swapfile')
        $y.Add("  size: $bytes")
        $y.Add("  maxsize: $bytes")
    }
    $y.Add('write_files:')
    if (Test-AicHasShare $State) {
        $y.Add('  - path: /root/.smb-aicage')
        $y.Add("    owner: 'root:root'")
        $y.Add("    permissions: '0600'")
        $y.Add('    encoding: b64')
        $y.Add("    content: $(ConvertTo-AicB64 "username=$($State.ShareAccount)`npassword=$SharePassword`n")")
    }
    $y.Add('  - path: /usr/local/sbin/aicage-firstboot.sh')
    $y.Add("    permissions: '0755'")
    $y.Add('    encoding: b64')
    $y.Add("    content: $(ConvertTo-AicB64 (New-AicFirstBootScript -State $State -Keyboard $Keyboard))")
    if ($SetupScript) {
        $y.Add('  - path: /usr/local/sbin/aicage-setup.sh')
        $y.Add("    permissions: '0755'")
        $y.Add('    encoding: b64')
        $y.Add("    content: $(ConvertTo-AicB64 $SetupScript)")
    }
    $y.Add('runcmd:')
    $y.Add('  - [bash, /usr/local/sbin/aicage-firstboot.sh]')
    $y.Add("final_message: 'Terrarium: cloud-init finished after `$UPTIME seconds'")
    return ($y -join "`n") + "`n"
}

function New-AicNetworkConfig {
    param([Parameter(Mandatory)][string]$Ip)
    $cfg = Get-AicConfig
    $dns = ($cfg.Dns | ForEach-Object { $_ }) -join ', '
    return @(
        'version: 2'
        'ethernets:'
        '  eth0:'
        '    match:'
        '      driver: hv_netvsc'
        '    set-name: eth0'
        "    addresses: [$Ip/24]"
        '    routes:'
        '      - to: default'
        "        via: $(Get-AicHostIp)"
        '    nameservers:'
        "      addresses: [$dns]"
    ) -join "`n"
}

function New-AicSeedIso {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$UserData,
          [Parameter(Mandatory)][string]$MetaData, [Parameter(Mandatory)][string]$NetworkConfig)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('aicage-seed-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $utf8 = New-Object Text.UTF8Encoding $false
        [IO.File]::WriteAllText((Join-Path $tmp 'user-data'), $UserData, $utf8)
        [IO.File]::WriteAllText((Join-Path $tmp 'meta-data'), $MetaData, $utf8)
        [IO.File]::WriteAllText((Join-Path $tmp 'network-config'), $NetworkConfig, $utf8)

        Initialize-AicNative
        Write-AicLog 'Building seed ISO with IMAPI2FS (label cidata)' -Level Cmd
        $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        $fsi.FileSystemsToCreate = 3          # ISO9660 + Joliet (keeps the long file names)
        $fsi.VolumeName = 'cidata'
        $fsi.Root.AddTree($tmp, $false)
        $img = $fsi.CreateResultImage()
        [AiCage.Native.Iso]::SaveStream($img.ImageStream, $Path)
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($fsi)
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---- Private/Config.ps1 ---------------------------------------------------------------
# Defaults. Override any of them in config.json, e.g. { "SubnetBase": "192.168.252" }; it is read
# from <your home>\.aicage and from the tool folder (the tool folder wins).
# The subnet differs from the manual setup guide (192.168.250.x) so both can live side by side.
# Two places can hold VMs: <your home>\.aicage ("Home", also Terrarium's own logs, image cache and
# settings) and the program folder ("Program"). Each VM is in one of them, chosen when it is
# made; Terrarium looks in both. Root is the Home place ("Root" in config.json overrides it).

$script:AicVersion = '1.5.0'

# Terrarium.ps1 (the single-file build) passes the tool folder as $AicToolRoot; the module form
# (development) finds it as the parent of the module folder.
$script:AicToolRootValue = Get-Variable -Name AicToolRoot -ValueOnly -ErrorAction SilentlyContinue
if (-not $script:AicToolRootValue) { $script:AicToolRootValue = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }

$script:AicHome = Join-Path $env:USERPROFILE '.aicage'

$script:AicDefaults = [ordered]@{
    Root        = $null
    SwitchName  = 'AICage'
    NatName     = 'AICageNAT'
    SubnetBase  = '192.168.251'          # a /24: host is .1, VMs get .10 and up
    FirstVmHost = 10
    Dns         = @('1.1.1.1', '9.9.9.9')
    ImageBase   = 'https://cloud.debian.org/images/cloud/trixie/latest'
    ImageName   = 'debian-13-generic-amd64'
    # At start the window reads version.txt of the repository and says when a newer Terrarium is
    # out. Nothing is sent but the request itself; false turns it off.
    CheckForUpdates = $true
    UpdateUrl       = 'https://raw.githubusercontent.com/parvuselephantus/Terrarium/main/version.txt'
    DownloadUrl     = 'https://github.com/parvuselephantus/Terrarium/releases/latest'
    # Strict isolation: extra address ranges to deny (e.g. a company network on public addresses),
    # and whether networks the laptop has a route to (VPN, an office LAN on public addresses) are
    # denied too.
    BlockRanges    = @()
    BlockVpnRoutes = $true
}

$script:AicConfigCache = $null

function Get-AicConfig {
    <#
    .SYNOPSIS
    Shows the settings Terrarium uses (defaults merged with <Root>\config.json).
    #>
    [CmdletBinding()]
    param()
    if ($script:AicConfigCache) { return $script:AicConfigCache }

    $cfg = [ordered]@{}
    foreach ($k in $script:AicDefaults.Keys) { $cfg[$k] = $script:AicDefaults[$k] }

    foreach ($file in (Get-AicUserConfigPath), (Join-Path $script:AicToolRootValue 'config.json')) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $over = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        foreach ($p in $over.PSObject.Properties) {
            if ($cfg.Contains($p.Name)) { $cfg[$p.Name] = $p.Value }
        }
    }
    if (-not $cfg.Root) { $cfg.Root = $script:AicHome }
    $cfg.Root = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($cfg.Root)).TrimEnd('\')
    $script:AicConfigCache = [pscustomobject]$cfg
    return $script:AicConfigCache
}

function Get-AicUserConfigPath { Join-Path $script:AicHome 'config.json' }

function Get-AicLocationRoot {
    param([ValidateSet('Home', 'Program')][string]$Location = 'Home')
    if ($Location -eq 'Program') { return $script:AicToolRootValue.TrimEnd('\') }
    return (Get-AicConfig).Root
}

function Get-AicLocations {
    # The places that can hold VMs, Home first; just Home when the program runs from it.
    if ((Get-AicLocationRoot Home) -ieq (Get-AicLocationRoot Program)) { return @('Home') }
    return @('Home', 'Program')
}

function Get-AicStateLocation($State) {
    if ($State.PSObject.Properties['Location'] -and $State.Location -eq 'Program') { return 'Program' }
    return 'Home'
}

# Layout of each place: <place>\logs and <place>\data\{images,keys,ssh,vms,shared,network.json}.
# Per VM (in the VM's place): vms\<name>, keys\<name>, ssh\known_hosts, shared\<name>.
# Terrarium's own (always Home): logs, images, network.json, settings.json, ssh\config.
$script:AicDataDirs = @{ Vms = 'vms'; Images = 'images'; Keys = 'keys'; Ssh = 'ssh'; Shared = 'shared' }

function Get-AicPath {
    param([ValidateSet('Root', 'Data', 'Vms', 'Images', 'Keys', 'Ssh', 'Logs', 'Shared')][string]$Kind,
          [ValidateSet('Home', 'Program')][string]$Location = 'Home')
    $root = Get-AicLocationRoot $Location
    $path = switch ($Kind) {
        'Root' { $root }
        'Logs' { Join-Path $root 'logs' }
        'Data' { Join-Path $root 'data' }
        default { Join-Path (Join-Path $root 'data') $script:AicDataDirs[$Kind] }
    }
    if (-not (Test-Path -LiteralPath $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    return $path
}

function Get-AicHostIp { return '{0}.1' -f (Get-AicConfig).SubnetBase }

# ---- Choices made in the window: <Root>\data\settings.json ------------------------------
# A plain file next to the VMs, never the registry, so deleting the folder removes them too.

function Get-AicSettingsPath { Join-Path (Get-AicPath Data) 'settings.json' }

function Get-AicSetting {
    param([Parameter(Mandatory)][string]$Name, $Default = $null)
    $p = Get-AicSettingsPath
    if (-not (Test-Path -LiteralPath $p)) { return $Default }
    try { $all = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json } catch { return $Default }
    if ($all -and $all.PSObject.Properties[$Name]) { return $all.$Name }
    return $Default
}

function Set-AicSetting {
    param([Parameter(Mandatory)][string]$Name, $Value)
    $p = Get-AicSettingsPath
    $all = [ordered]@{}
    if (Test-Path -LiteralPath $p) {
        try { (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $all[$_.Name] = $_.Value } } catch { }
    }
    $all[$Name] = $Value
    [pscustomobject]$all | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $p -Encoding UTF8
}

# ---- Per-VM state: <Root>\vms\<name>\aicage.json ---------------------------------------

function Get-AicStatePath {
    # <place>\data\vms\<name>\aicage.json; without -Location, the place that has it (Home if none).
    param([string]$Name, [string]$Location)
    if (-not $Location) {
        $Location = 'Home'
        foreach ($l in Get-AicLocations) {
            if (Test-Path -LiteralPath (Get-AicStatePath -Name $Name -Location $l)) { $Location = $l; break }
        }
    }
    return Join-Path (Join-Path (Join-Path (Get-AicLocationRoot $Location) "data\$($script:AicDataDirs.Vms)") $Name) 'aicage.json'
}

function Read-AicStateFile([string]$Path, [string]$Location) {
    # Location comes from where the file is, so a VM folder copied by hand is found correctly.
    $s = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $s | Add-Member -NotePropertyName Location -NotePropertyValue $Location -Force
    return $s
}

function Get-AicState {
    param([string]$Name)
    foreach ($l in Get-AicLocations) {
        if ($Name) {
            $p = Get-AicStatePath -Name $Name -Location $l
            if (Test-Path -LiteralPath $p) { return Read-AicStateFile $p $l }
            continue
        }
        # Not Get-AicPath: looking must not create folders in the program folder.
        $vms = Join-Path (Get-AicLocationRoot $l) "data\$($script:AicDataDirs.Vms)"
        if (-not (Test-Path -LiteralPath $vms)) { continue }
        Get-ChildItem -LiteralPath $vms -Directory | ForEach-Object {
            $p = Join-Path $_.FullName 'aicage.json'
            if (Test-Path -LiteralPath $p) { Read-AicStateFile $p $l }
        }
    }
    if ($Name) { return $null }
}

function Save-AicState {
    param([Parameter(Mandatory)]$State)
    $p = Get-AicStatePath -Name $State.Name -Location (Get-AicStateLocation $State)
    $dir = Split-Path $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $p -Encoding UTF8
}

function Get-AicState1 {
    # Like Get-AicState but fails with a clear message when the VM is unknown.
    param([Parameter(Mandatory)][string]$Name)
    $s = Get-AicState -Name $Name
    if (-not $s) { throw "No Terrarium VM named '$Name'. Get-AicVm lists them." }
    return $s
}

function Get-AicNextIp {
    $cfg = Get-AicConfig
    $used = @(Get-AicState | ForEach-Object { $_.Ip })
    # Also skip addresses other VMs report (e.g. a manually made VM on a shared subnet).
    try { $used += @(Get-VM | Get-VMNetworkAdapter | ForEach-Object { $_.IPAddresses }) } catch { }
    for ($i = [int]$cfg.FirstVmHost; $i -lt 250; $i++) {
        $ip = '{0}.{1}' -f $cfg.SubnetBase, $i
        if ($used -notcontains $ip) { return $ip }
    }
    throw "No free address left in $($cfg.SubnetBase).0/24."
}

function New-AicPassword {
    # Letters and digits only (safe in YAML, fstab credentials and cmd lines), with at least
    # one upper, lower and digit so it passes the Windows complexity policy.
    param([int]$Length = 24)
    $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'; $lower = 'abcdefghijkmnopqrstuvwxyz'; $digit = '23456789'
    $all = $upper + $lower + $digit
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] $Length
    do {
        $rng.GetBytes($bytes)
        $pw = -join ($bytes | ForEach-Object { $all[$_ % $all.Length] })
    } until ($pw -cmatch '[A-Z]' -and $pw -cmatch '[a-z]' -and $pw -match '[0-9]')
    return $pw
}

function ConvertFrom-AicSecureString([Security.SecureString]$Secure) {
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

function Move-AicOldLayout {
    # 0.2 kept images, keys, ssh, vms, shared and network.json directly in the program folder;
    # they now live in its data folder. Moved once, as Administrator (the folders are locked to
    # Administrators). Then Terrarium's own files of 0.3 move from there to Home.
    $root = Get-AicLocationRoot Program
    $data = Join-Path $root 'data'
    foreach ($kind in @($script:AicDataDirs.get_Keys())) {   # not .Keys: one entry is named Keys
        $old = Join-Path $root $script:AicDataDirs[$kind]
        if (-not (Test-Path -LiteralPath $old -PathType Container)) { continue }
        if (-not (Test-Path -LiteralPath $data)) { New-Item -ItemType Directory -Path $data -Force | Out-Null }
        $new = Join-Path $data $script:AicDataDirs[$kind]
        $oldItems = @(Get-ChildItem -LiteralPath $old -Force -ErrorAction SilentlyContinue)
        if ($kind -eq 'Vms' -and $oldItems.Count) {
            Write-AicLog "Kept $old where it is: it contains VMs, and Hyper-V would lose them if moved" -Level Warn
            continue
        }
        if (Test-Path -LiteralPath $new) {
            if (@(Get-ChildItem -LiteralPath $new -Force).Count) { Write-AicLog "Both $old and $new exist - kept both, please merge by hand" -Level Warn; continue }
            Remove-Item -LiteralPath $new -Force
        }
        if ($oldItems.Count) {
            Write-AicLog "Move $old -> $new" -Level Cmd
            Move-Item -LiteralPath $old -Destination $new
        } else {
            Remove-Item -LiteralPath $old -Force
        }
    }
    $oldNet = Join-Path $root 'network.json'
    if ((Test-Path -LiteralPath $oldNet) -and -not (Test-Path -LiteralPath (Join-Path $data 'network.json'))) {
        if (-not (Test-Path -LiteralPath $data)) { New-Item -ItemType Directory -Path $data -Force | Out-Null }
        Write-AicLog "Move $oldNet -> $data" -Level Cmd; Move-Item -LiteralPath $oldNet -Destination $data
    }
    $marker = Join-Path $root '.acl-set'          # left by 0.1
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }

    # 0.3 kept everything in the program folder. Its VMs stay there (the Program place); Terrarium's
    # own files move to Home, unless Home already has them.
    if ((Get-AicLocations) -notcontains 'Program' -or -not (Test-Path -LiteralPath $data)) { return }
    foreach ($item in 'images', 'network.json', 'settings.json') {
        $old = Join-Path $data $item
        $new = Join-Path (Get-AicPath Data) $item
        if (-not (Test-Path -LiteralPath $old)) { continue }
        if ($item -eq 'images' -and -not @(Get-ChildItem -LiteralPath $old -Force -ErrorAction SilentlyContinue).Count) { Remove-Item -LiteralPath $old -Force; continue }
        if (Test-Path -LiteralPath $new) {
            if ($item -ne 'images' -or @(Get-ChildItem -LiteralPath $new -Force).Count) { Write-AicLog "Both $old and $new exist - kept both" -Level Debug; continue }
            Remove-Item -LiteralPath $new -Force
        }
        Write-AicLog "Move $old -> $new" -Level Cmd
        Move-Item -LiteralPath $old -Destination $new
    }
}

function Initialize-AicRoot {
    # The tool folder may be visible to a VM (e.g. the manual guide's shared folder). Logs stay
    # readable there, but the folders holding secrets or things a VM must not tamper with are
    # limited to Administrators, SYSTEM and you: SSH keys, VM disks and seed ISOs, the base image
    # and the per-VM shared folders (each share account gets its own explicit grant).
    Move-AicOldLayout
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $grants = @('/grant:r', '*S-1-5-32-544:(OI)(CI)F', '/grant:r', '*S-1-5-18:(OI)(CI)F', '/grant:r', "*${me}:(OI)(CI)F")
    $dirs = @('Keys', 'Ssh', 'Vms', 'Images', 'Shared' | ForEach-Object { [pscustomobject]@{ Kind = $_; Location = 'Home' } })
    # The program folder's data folder only when it is in use (it is not created for nothing).
    if ((Get-AicLocations) -contains 'Program' -and (Test-Path -LiteralPath (Join-Path (Get-AicLocationRoot Program) 'data'))) {
        $dirs += 'Keys', 'Ssh', 'Vms', 'Shared' | ForEach-Object { [pscustomobject]@{ Kind = $_; Location = 'Program' } }
    }
    foreach ($d in $dirs) {
        $kind = $d.Kind
        $dir = Get-AicPath $kind -Location $d.Location
        if ((Get-Acl -LiteralPath $dir).AreAccessRulesProtected) { continue }
        Invoke-AicNative -FilePath 'icacls.exe' -Quiet -ArgumentList (@($dir, '/inheritance:r') + $grants) | Out-Null
        # Files already in keys and ssh get a private ACL too (OpenSSH refuses keys others can read).
        # VM folders are left alone: Hyper-V puts its own grants on the disk files.
        if ($kind -in 'Keys', 'Ssh') {
            Get-ChildItem -LiteralPath $dir -File | ForEach-Object { Set-AicPrivateAcl -Path $_.FullName }
        }
        Write-AicLog "Restricted $dir to Administrators, SYSTEM and you" -Level Debug
    }
}

# ---- Private/Image.ps1 ----------------------------------------------------------------
# Debian cloud image: download once, verify, convert to a cached base VHDX.

function Get-AicDownload {
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$OutFile)
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        # -L: cloud.debian.org redirects to a mirror.
        Invoke-AicNative -FilePath $curl.Source -ArgumentList @('-fsSL', '--retry', '3', '-o', $OutFile, $Url) | Out-Null
    } else {
        Write-AicLog "Invoke-WebRequest $Url" -Level Cmd
        $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # the progress bar makes 5.1 very slow
        try { Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing } finally { $ProgressPreference = $old }
    }
}

function Get-AicBaseImage {
    # Returns the path of the cached base VHDX for the configured Debian image.
    $cfg = Get-AicConfig
    $dir = Get-AicPath Images
    $file = "$($cfg.ImageName).qcow2"

    $sums = Join-Path $dir 'SHA512SUMS'
    $expected = $null
    try {
        Get-AicDownload -Url "$($cfg.ImageBase)/SHA512SUMS" -OutFile $sums
        $line = Get-Content -LiteralPath $sums | Where-Object { $_ -match "\s$([regex]::Escape($file))$" } | Select-Object -First 1
        if ($line) { $expected = ($line -split '\s+')[0].ToUpper() }
    } catch {
        Write-AicLog "Could not fetch the checksum list: $($_.Exception.Message)" -Level Warn
    }

    if ($expected) {
        $vhdx = Join-Path $dir ('{0}-{1}.vhdx' -f $cfg.ImageName, $expected.Substring(0, 12).ToLower())
    } else {
        # Offline: fall back to the newest cached image.
        $cached = Get-ChildItem -LiteralPath $dir -Filter "$($cfg.ImageName)-*.vhdx" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($cached) { Write-AicLog "Offline - using cached image $($cached.Name)" -Level Warn; return $cached.FullName }
        throw 'Cannot reach cloud.debian.org and no cached image exists.'
    }

    if (Test-Path -LiteralPath $vhdx) {
        Write-AicLog "Using cached base image $vhdx" -Level Debug
        return $vhdx
    }

    $qcow = Join-Path $dir $file
    $haveGood = $false
    if (Test-Path -LiteralPath $qcow) {
        $haveGood = (Get-FileHash -LiteralPath $qcow -Algorithm SHA512).Hash -eq $expected
    }
    if (-not $haveGood) {
        Write-AicLog "Downloading $file (about 420 MB, once)..." -Level Info
        Get-AicDownload -Url "$($cfg.ImageBase)/$file" -OutFile $qcow
        $actual = (Get-FileHash -LiteralPath $qcow -Algorithm SHA512).Hash
        if ($actual -ne $expected) {
            Remove-Item -LiteralPath $qcow -Force
            throw "Checksum mismatch for $file (download damaged). Try again."
        }
        Write-AicLog 'SHA512 checksum matches debian.org' -Level Debug
    }

    Initialize-AicNative
    $vhd = [IO.Path]::ChangeExtension($vhdx, '.tmp.vhd')
    Write-AicLog 'Converting qcow2 -> VHD (built-in converter)' -Level Info
    [void][AiCage.Native.Qcow2]::ConvertToFixedVhd($qcow, $vhd, [Action[int]] { param($p) Write-AicLog "  $p%" -Level Debug })

    Write-AicLog "Convert-VHD -Path $vhd -DestinationPath $vhdx -VHDType Dynamic" -Level Cmd
    Convert-VHD -Path $vhd -DestinationPath $vhdx -VHDType Dynamic
    Remove-Item -LiteralPath $vhd -Force
    Remove-Item -LiteralPath $qcow -Force
    # Older cached versions are no longer needed.
    Get-ChildItem -LiteralPath $dir -Filter "$($cfg.ImageName)-*.vhdx" | Where-Object { $_.FullName -ne $vhdx } |
        ForEach-Object { Write-AicLog "Removing old image $($_.Name)" -Level Debug; Remove-Item -LiteralPath $_.FullName -Force }
    return $vhdx
}

# ---- Private/Log.ps1 ------------------------------------------------------------------
# Logging: every line goes to the console, to a per-operation log file and to any registered
# sinks (the GUI registers one to show a live log console).

$script:AicLogFile = $null
$script:AicLogSinks = New-Object System.Collections.ArrayList

function Register-AicLogSink {
    <#
    .SYNOPSIS
    Registers a scriptblock called as & $sink $level $message for every log line.
    #>
    param([Parameter(Mandatory)][scriptblock]$Sink)
    [void]$script:AicLogSinks.Add($Sink)
}

function Unregister-AicLogSink {
    param([Parameter(Mandatory)][scriptblock]$Sink)
    $script:AicLogSinks.Remove($Sink)
}

function Get-AicLogPath {
    <#
    .SYNOPSIS
    Path of the current (or latest) log file - send it along when reporting a problem.
    #>
    if ($script:AicLogFile) { return $script:AicLogFile }
    Get-ChildItem -LiteralPath (Get-AicPath Logs) -Filter '*.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
}

function Start-AicLog {
    param([Parameter(Mandatory)][string]$Operation)
    $script:AicConfigCache = $null      # pick up config.json edits without re-importing
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:AicLogFile = Join-Path (Get-AicPath Logs) "$stamp-$Operation.log"
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $osText = if ($os) { '{0} {1} (build {2})' -f $os.Caption, $os.OSArchitecture, $os.BuildNumber } else { 'unknown' }
    Write-AicLog "Terrarium $script:AicVersion - $Operation" -Level Info
    Write-AicLog "Windows: $osText; PowerShell $($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition)" -Level Debug
    Write-AicLog "Log file: $script:AicLogFile" -Level Debug

    # Keep the newest 50 logs.
    Get-ChildItem -LiteralPath (Get-AicPath Logs) -Filter '*.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 50 |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

    # Folder layout and protection, logged into this operation's log.
    $admin = $false
    try { $admin = Test-AicAdmin } catch { }
    if ($admin) {
        try { Initialize-AicRoot } catch { Write-AicLog "Could not protect the data folders: $($_.Exception.Message)" -Level Warn }
    }
}

function Write-AicLog {
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,
        [ValidateSet('Info', 'Step', 'Ok', 'Warn', 'Error', 'Cmd', 'Guest', 'Debug')][string]$Level = 'Info'
    )
    $colors = @{ Info = 'Gray'; Step = 'Cyan'; Ok = 'Green'; Warn = 'Yellow'; Error = 'Red'; Cmd = 'DarkCyan'; Guest = 'DarkGray'; Debug = 'DarkGray' }
    $prefix = @{ Info = ''; Step = '==> '; Ok = '  ok '; Warn = ' !!  '; Error = ' XX  '; Cmd = '  > '; Guest = '  | '; Debug = '    ' }[$Level]
    $line = '{0} {1,-5} {2}{3}' -f (Get-Date -Format 'HH:mm:ss'), $Level.ToUpper(), $prefix, $Message

    Write-Host $line -ForegroundColor $colors[$Level]
    if ($script:AicLogFile) {
        try { Add-Content -LiteralPath $script:AicLogFile -Value $line -Encoding UTF8 } catch { }
    }
    foreach ($sink in @($script:AicLogSinks)) {
        try { & $sink $Level $Message } catch { }
    }
}

function Invoke-AicStep {
    # Runs one named step, logs its duration and turns failures into a clear log line.
    param([Parameter(Mandatory)][string]$StepTitle, [Parameter(Mandatory)][scriptblock]$StepScript)
    Write-AicLog $StepTitle -Level Step
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $result = & $StepScript
        Write-AicLog ('done in {0:n1}s' -f $sw.Elapsed.TotalSeconds) -Level Ok
        return $result
    } catch {
        Write-AicLog "FAILED: $StepTitle - $($_.Exception.Message)" -Level Error
        $pos = $_.InvocationInfo.PositionMessage
        if ($pos) { $pos -split "`r?`n" | ForEach-Object { Write-AicLog $_ -Level Debug } }
        throw
    }
}

function Invoke-AicNative {
    # Runs an external program, logs the call and every output line, throws on a non-zero exit.
    # Do not pass empty-string arguments: Windows PowerShell 5.1 drops them.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$LogLevel = 'Debug',
        [string]$DisplayArgs,           # shown instead of the real arguments (hide secrets)
        [int[]]$OkExitCodes = @(0),
        [switch]$Quiet                   # do not log output lines, just return them
    )
    $shown = if ($DisplayArgs) { $DisplayArgs } else { $ArgumentList -join ' ' }
    Write-AicLog "$FilePath $shown" -Level Cmd

    $ErrorActionPreference = 'Continue'     # stderr lines of native programs are not errors here
    $out = New-Object System.Collections.Generic.List[string]
    & $FilePath @ArgumentList 2>&1 | ForEach-Object {
        $text = "$_"
        $out.Add($text)
        if (-not $Quiet) { Write-AicLog $text -Level $LogLevel }
    }
    $code = $LASTEXITCODE
    $script:AicLastExitCode = $code
    if ($OkExitCodes -notcontains $code) {
        if ($Quiet) { $out | Select-Object -Last 20 | ForEach-Object { Write-AicLog $_ -Level Debug } }
        throw "$FilePath exited with code $code"
    }
    return , $out.ToArray()
}

# ---- Private/Native.ps1 ---------------------------------------------------------------
# Small C# helpers for what Windows has no cmdlet for. C# 5 syntax only (Windows PowerShell
# 5.1 compiles Add-Type code with the old csc): no $"..", no "out var", no "=>" members.

$script:AicNativeSource = @'
using System;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace AiCage.Native
{
    // Converts a qcow2 image (v2/v3, zlib-compressed or plain clusters, no backing file) into a
    // fixed VHD: the raw disk followed by a 512-byte VHD footer. Hyper-V's Convert-VHD then
    // turns that into a dynamic VHDX.
    public static class Qcow2
    {
        static ulong BE64(byte[] b, int o) { ulong v = 0; for (int i = 0; i < 8; i++) v = (v << 8) | b[o + i]; return v; }
        static uint BE32(byte[] b, int o) { return (uint)((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]); }

        static void ReadExact(Stream s, long offset, byte[] buf, int count)
        {
            s.Position = offset;
            int got = 0;
            while (got < count)
            {
                int n = s.Read(buf, got, count - got);
                if (n <= 0) throw new EndOfStreamException("qcow2: unexpected end of file");
                got += n;
            }
        }

        public static long GetVirtualSize(string path)
        {
            using (var s = File.OpenRead(path))
            {
                byte[] h = new byte[32];
                ReadExact(s, 0, h, 32);
                return (long)BE64(h, 24);
            }
        }

        // progress: called with 0..100 now and then (may be null). Returns the virtual size.
        public static long ConvertToFixedVhd(string src, string dst, Action<int> progress)
        {
            using (var s = new FileStream(src, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
            {
                byte[] h = new byte[112];
                ReadExact(s, 0, h, 104);
                if (BE32(h, 0) != 0x514649FB) throw new InvalidDataException("not a qcow2 file");
                uint version = BE32(h, 4);
                if (version != 2 && version != 3) throw new InvalidDataException("qcow2 version " + version + " not supported");
                if (BE64(h, 8) != 0) throw new InvalidDataException("qcow2 with a backing file is not supported");
                int clusterBits = (int)BE32(h, 20);
                long size = (long)BE64(h, 24);
                if (BE32(h, 32) != 0) throw new InvalidDataException("encrypted qcow2 is not supported");
                uint l1Size = BE32(h, 36);
                long l1Offset = (long)BE64(h, 40);
                if (version == 3)
                {
                    ulong incompat = BE64(h, 72);
                    if ((incompat & 0x2) != 0) throw new InvalidDataException("qcow2 is marked corrupt");
                    if ((incompat & 0x4) != 0) throw new InvalidDataException("qcow2 external data file not supported");
                    if ((incompat & 0x10) != 0) throw new InvalidDataException("qcow2 extended L2 entries not supported");
                    if ((incompat & 0x8) != 0)
                    {
                        uint hdrLen = BE32(h, 100);
                        if (hdrLen > 104) { ReadExact(s, 104, h, 1); if (h[0] != 0) throw new InvalidDataException("qcow2 zstd compression not supported"); }
                    }
                }
                if (size % 512 != 0) throw new InvalidDataException("disk size is not a multiple of 512");

                int clusterSize = 1 << clusterBits;
                int l2Entries = clusterSize / 8;
                int csizeShift = 62 - (clusterBits - 8);
                ulong csizeMask = (1UL << (clusterBits - 8)) - 1;
                ulong coffMask = (1UL << csizeShift) - 1;
                const ulong OffMask = 0x00fffffffffffe00UL;

                byte[] l1 = new byte[l1Size * 8];
                ReadExact(s, l1Offset, l1, l1.Length);
                byte[] l2 = new byte[clusterSize];
                byte[] cluster = new byte[clusterSize];
                byte[] cbuf = new byte[clusterSize * 2 + 1024];
                long totalClusters = (size + clusterSize - 1) / clusterSize;
                int lastPct = -1;

                using (var o = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
                {
                    o.SetLength(size);   // unwritten ranges read back as zeros
                    for (long i1 = 0; i1 < l1Size; i1++)
                    {
                        ulong l2Off = BE64(l1, (int)(i1 * 8)) & OffMask;
                        if (l2Off == 0) continue;
                        ReadExact(s, (long)l2Off, l2, clusterSize);
                        for (int i2 = 0; i2 < l2Entries; i2++)
                        {
                            long vcluster = i1 * l2Entries + i2;
                            if (vcluster >= totalClusters) break;
                            ulong e = BE64(l2, i2 * 8);
                            if (e == 0) continue;
                            long vOff = vcluster * clusterSize;
                            int len = (int)Math.Min(clusterSize, size - vOff);

                            if ((e & (1UL << 62)) != 0)
                            {
                                long hostOff = (long)(e & coffMask);
                                long nsect = (long)((e >> csizeShift) & csizeMask);
                                int csize = (int)((nsect + 1) * 512 - (hostOff & 511));
                                long avail = s.Length - hostOff;
                                if (csize > avail) csize = (int)avail;
                                if (csize > cbuf.Length) cbuf = new byte[csize];
                                ReadExact(s, hostOff, cbuf, csize);
                                using (var ms = new MemoryStream(cbuf, 0, csize))
                                using (var ds = new DeflateStream(ms, CompressionMode.Decompress))
                                {
                                    int got = 0;
                                    while (got < clusterSize)
                                    {
                                        int n = ds.Read(cluster, got, clusterSize - got);
                                        if (n <= 0) break;
                                        got += n;
                                    }
                                    if (got < len) throw new InvalidDataException("qcow2: short compressed cluster at " + vOff);
                                }
                            }
                            else
                            {
                                if ((e & 1UL) != 0) continue;          // "reads as zeros" flag
                                long hostOff = (long)(e & OffMask);
                                if (hostOff == 0) continue;            // unallocated
                                ReadExact(s, hostOff, cluster, len);
                            }
                            if (IsZero(cluster, len)) continue;
                            o.Position = vOff;
                            o.Write(cluster, 0, len);

                            if (progress != null)
                            {
                                int pct = (int)(vcluster * 100 / totalClusters);
                                if (pct != lastPct && pct % 10 == 0) { lastPct = pct; progress(pct); }
                            }
                        }
                    }
                    o.Position = size;
                    byte[] footer = Vhd.Footer(size);
                    o.Write(footer, 0, footer.Length);
                }
                if (progress != null) progress(100);
                return size;
            }
        }

        static bool IsZero(byte[] b, int len)
        {
            for (int i = 0; i < len; i++) if (b[i] != 0) return false;
            return true;
        }
    }

    // Footer of a fixed VHD (Microsoft "Virtual Hard Disk Image Format Specification").
    public static class Vhd
    {
        static void PutBE(byte[] b, int o, ulong v, int n) { for (int i = n - 1; i >= 0; i--) { b[o + i] = (byte)(v & 0xFF); v >>= 8; } }
        static void PutAscii(byte[] b, int o, string s) { for (int i = 0; i < s.Length; i++) b[o + i] = (byte)s[i]; }

        public static byte[] Footer(long size)
        {
            byte[] f = new byte[512];
            PutAscii(f, 0, "conectix");
            PutBE(f, 8, 2, 4);                       // features: reserved bit always set
            PutBE(f, 12, 0x00010000, 4);             // format version 1.0
            PutBE(f, 16, 0xFFFFFFFFFFFFFFFFUL, 8);   // data offset: none for fixed disks
            uint stamp = (uint)(DateTime.UtcNow - new DateTime(2000, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
            PutBE(f, 24, stamp, 4);
            PutAscii(f, 28, "aicg");
            PutBE(f, 32, 0x00010000, 4);
            PutAscii(f, 36, "Wi2k");
            PutBE(f, 40, (ulong)size, 8);            // original size
            PutBE(f, 48, (ulong)size, 8);            // current size

            long totalSectors = size / 512;
            if (totalSectors > 65535L * 16 * 255) totalSectors = 65535L * 16 * 255;
            long spt, heads, cth;
            if (totalSectors >= 65535L * 16 * 63) { spt = 255; heads = 16; cth = totalSectors / spt; }
            else
            {
                spt = 17; cth = totalSectors / spt;
                heads = (cth + 1023) / 1024;
                if (heads < 4) heads = 4;
                if (cth >= heads * 1024 || heads > 16) { spt = 31; heads = 16; cth = totalSectors / spt; }
                if (cth >= heads * 1024) { spt = 63; heads = 16; cth = totalSectors / spt; }
            }
            PutBE(f, 56, (ulong)(cth / heads), 2);
            f[58] = (byte)heads;
            f[59] = (byte)spt;
            PutBE(f, 60, 2, 4);                      // disk type: fixed
            Guid.NewGuid().ToByteArray().CopyTo(f, 68);
            uint sum = 0;
            for (int i = 0; i < 512; i++) sum += f[i];   // checksum field (64..67) is still zero
            PutBE(f, 64, ~sum, 4);
            return f;
        }
    }

    // Grants / removes user rights such as SeDenyInteractiveLogonRight (no cmdlet exists).
    public static class Lsa
    {
        [StructLayout(LayoutKind.Sequential)]
        struct UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }

        [StructLayout(LayoutKind.Sequential)]
        struct OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }

        [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr systemName, ref OBJECT_ATTRIBUTES attrs, uint access, out IntPtr handle);
        [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr handle, byte[] sid, UNICODE_STRING[] rights, uint count);
        [DllImport("advapi32.dll")] static extern uint LsaRemoveAccountRights(IntPtr handle, byte[] sid, bool allRights, UNICODE_STRING[] rights, uint count);
        [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr handle);
        [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);

        const uint POLICY_ALL_ACCESS = 0x000F0FFF;
        const uint STATUS_OBJECT_NAME_NOT_FOUND = 0xC0000034;

        static void Check(uint status) { if (status != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(status)); }

        static byte[] SidBytes(string sid)
        {
            var s = new SecurityIdentifier(sid);
            byte[] b = new byte[s.BinaryLength];
            s.GetBinaryForm(b, 0);
            return b;
        }

        static IntPtr Open()
        {
            var oa = new OBJECT_ATTRIBUTES();
            oa.Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES));
            IntPtr h;
            Check(LsaOpenPolicy(IntPtr.Zero, ref oa, POLICY_ALL_ACCESS, out h));
            return h;
        }

        public static void AddRights(string sid, string[] rights)
        {
            var arr = new UNICODE_STRING[rights.Length];
            for (int i = 0; i < rights.Length; i++)
            {
                arr[i].Buffer = Marshal.StringToHGlobalUni(rights[i]);
                arr[i].Length = (ushort)(rights[i].Length * 2);
                arr[i].MaximumLength = (ushort)(rights[i].Length * 2 + 2);
            }
            IntPtr h = Open();
            try { Check(LsaAddAccountRights(h, SidBytes(sid), arr, (uint)arr.Length)); }
            finally
            {
                LsaClose(h);
                for (int i = 0; i < arr.Length; i++) Marshal.FreeHGlobal(arr[i].Buffer);
            }
        }

        public static void RemoveAllRights(string sid)
        {
            IntPtr h = Open();
            try
            {
                uint st = LsaRemoveAccountRights(h, SidBytes(sid), true, null, 0);
                if (st != 0 && st != STATUS_OBJECT_NAME_NOT_FOUND) Check(st);
            }
            finally { LsaClose(h); }
        }
    }

    // Writes the IStream that IMAPI2FS (Windows' built-in ISO builder) produces to a file.
    public static class Iso
    {
        public static void SaveStream(object comStream, string path)
        {
            var s = (System.Runtime.InteropServices.ComTypes.IStream)comStream;
            byte[] buf = new byte[65536];
            IntPtr pcb = Marshal.AllocHGlobal(4);
            try
            {
                using (var fs = File.Create(path))
                {
                    while (true)
                    {
                        s.Read(buf, buf.Length, pcb);
                        int n = Marshal.ReadInt32(pcb);
                        if (n <= 0) break;
                        fs.Write(buf, 0, n);
                    }
                }
            }
            finally { Marshal.FreeHGlobal(pcb); }
        }
    }

    public static class Display
    {
        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int Left, Top, Right, Bottom; }
        [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr hwnd);
        [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr hwnd, IntPtr dc);
        [DllImport("gdi32.dll")] static extern int GetDeviceCaps(IntPtr dc, int index);
        [DllImport("user32.dll")] static extern bool SystemParametersInfo(int action, int param, ref RECT rect, int winIni);

        // The main screen in real pixels (what Remote Desktop's desktopwidth/height mean), whatever
        // the display scaling and the DPI awareness of this process: width, height, and the work
        // area (the screen without the taskbar) width and height.
        public static int[] Primary()
        {
            IntPtr dc = GetDC(IntPtr.Zero);
            try
            {
                int physW = GetDeviceCaps(dc, 118), physH = GetDeviceCaps(dc, 117);   // DESKTOPHORZRES, DESKTOPVERTRES
                int logW = GetDeviceCaps(dc, 8), logH = GetDeviceCaps(dc, 10);        // HORZRES, VERTRES
                RECT wa = new RECT();
                if (!SystemParametersInfo(0x30, 0, ref wa, 0)) { wa.Right = logW; wa.Bottom = logH; }   // SPI_GETWORKAREA
                double sx = logW > 0 ? (double)physW / logW : 1, sy = logH > 0 ? (double)physH / logH : 1;
                // Display scaling: a DPI-unaware process sees 96 dpi and scaled-down sizes, an
                // aware one real sizes and the real dpi (LOGPIXELSY); the product is right in both.
                double scale = sy * GetDeviceCaps(dc, 90) / 96.0;
                return new int[] { physW, physH, (int)((wa.Right - wa.Left) * sx), (int)((wa.Bottom - wa.Top) * sy), (int)Math.Round(scale * 100) };
            }
            finally { ReleaseDC(IntPtr.Zero, dc); }
        }
    }
}
'@

function Initialize-AicNative {
    if (-not ('AiCage.Native.Qcow2' -as [type])) {
        Add-Type -TypeDefinition $script:AicNativeSource -Language CSharp
    }
}

# ---- Private/Net.ps1 ------------------------------------------------------------------
# Host network (internal switch + NAT) and the per-VM isolation filter.

# Private, link-local and carrier-grade NAT ranges: everything that could be a home, office or
# cowork network. Strict isolation denies them all except the host's own address on the VM switch.
$script:AicLanRanges = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16', '100.64.0.0/10')
$script:AicLanRanges6 = @('fe80::/10', 'fc00::/7')

function ConvertTo-AicUInt([string]$Ip) {
    $b = ([Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([uint64]$b[0] -shl 24) + ([uint64]$b[1] -shl 16) + ([uint64]$b[2] -shl 8) + [uint64]$b[3]
}

function ConvertFrom-AicUInt([uint64]$N) {
    return '{0}.{1}.{2}.{3}' -f (($N -shr 24) -band 255), (($N -shr 16) -band 255), (($N -shr 8) -band 255), ($N -band 255)
}

function Get-AicMask([int]$Len) {
    if ($Len -eq 0) { return [uint64]0 }
    return ([uint64]4294967295 -shl (32 - $Len)) -band [uint64]4294967295
}

function Split-AicCidr {
    # Returns CIDR blocks covering $Cidr minus the single address $ExcludeIp. With these, no
    # Deny rule ever covers the host address, so we never depend on Hyper-V's rule precedence
    # (the manual guide's "filter blocks the laptop too" problem).
    param([Parameter(Mandatory)][string]$Cidr, [Parameter(Mandatory)][string]$ExcludeIp)
    $parts = $Cidr.Split('/')
    $len = [int]$parts[1]
    $net = (ConvertTo-AicUInt $parts[0]) -band (Get-AicMask $len)
    $x = ConvertTo-AicUInt $ExcludeIp
    if (($x -band (Get-AicMask $len)) -ne $net) { return , @($Cidr) }

    $out = @()
    for ($l = $len + 1; $l -le 32; $l++) {
        $bit = [uint64]1 -shl (32 - $l)
        $sibling = ($x -band (Get-AicMask $l)) -bxor $bit
        $addr = ConvertFrom-AicUInt $sibling
        $out += if ($l -eq 32) { $addr } else { "$addr/$l" }
    }
    return , $out
}

function Test-AicInRange([string]$Cidr, [string[]]$Ranges) {
    # Is the network $Cidr completely inside one of $Ranges?
    $p = $Cidr.Split('/'); $len = if ($p.Count -gt 1) { [int]$p[1] } else { 32 }
    $n = ConvertTo-AicUInt $p[0]
    foreach ($r in $Ranges) {
        $q = $r.Split('/'); $rl = [int]$q[1]
        if ($len -ge $rl -and (($n -band (Get-AicMask $rl)) -eq ((ConvertTo-AicUInt $q[0]) -band (Get-AicMask $rl)))) { return $true }
    }
    return $false
}

function Get-AicRoutedRanges {
    # Public-address networks this laptop has its own route to: what a split-tunnel VPN adds for
    # the company's networks, or an office LAN on public addresses. The VM would reach them through
    # the NAT although they are not "the internet", so Strict denies them too. Private ranges are
    # denied anyway; routes shorter than /8 (e.g. a full-tunnel VPN's 0.0.0.0/1) are the internet.
    $cfg = Get-AicConfig
    if (-not $cfg.BlockVpnRoutes) { return @() }
    $sw = Get-AicSwitchAdapter
    $skip = @('0.0.0.0/8', '127.0.0.0/8', '224.0.0.0/3') + $script:AicLanRanges
    $out = @(Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
            (-not $sw -or $_.ifIndex -ne $sw.ifIndex) -and [int]$_.DestinationPrefix.Split('/')[1] -ge 8 -and
            -not (Test-AicInRange $_.DestinationPrefix $skip)
        } | ForEach-Object { $_.DestinationPrefix } | Select-Object -Unique)
    if ($out.Count -gt 200) {
        Write-AicLog "The laptop has $($out.Count) routes to public networks - only the first 200 are denied (BlockRanges in config.json adds more)" -Level Warn
        $out = $out[0..199]
    }
    return $out
}

function Get-AicBlockedRanges {
    # Every IPv4 range Strict denies, as a.b.c.d/len, before anything is taken out of it.
    $extra = @(@((Get-AicConfig).BlockRanges) | Where-Object { $_ }) + @(Get-AicRoutedRanges)
    foreach ($r in @($script:AicLanRanges) + $extra) { if ($r -match '/') { $r } else { "$r/32" } }
}

function Get-AicDenyRanges {
    # The blocks to deny: all blocked ranges minus the laptop's address on the VM switch and the
    # addresses in $Allow (those get their own, port-exact rules - see Set-AicIsolation).
    # -All (Isolated): every address there is, not only the local networks.
    param([string[]]$Allow = @(), [switch]$All)
    $list = @()
    $blocked = if ($All) { @('0.0.0.0/0') } else { @(Get-AicBlockedRanges) }
    $blocked6 = if ($All) { @('::/1', '8000::/1') } else { $script:AicLanRanges6 }
    foreach ($r in $blocked) {
        $pieces = @($r)
        foreach ($x in @(Get-AicHostIp) + @($Allow | Where-Object { $_ })) {
            $next = @()
            foreach ($q in $pieces) { $next += Split-AicCidr -Cidr (ConvertTo-AicAclKey $q) -ExcludeIp $x }
            $pieces = $next
        }
        $list += $pieces
    }
    return @($list | ForEach-Object { $_ -replace '/32$', '' } | Select-Object -Unique) + $blocked6
}

function Get-AicIsolatedPeers($State) {
    # Isolated VMs see each other (all protocols), and nothing else but the laptop's address.
    if ($State.Isolation -ne 'Isolated') { return }
    Get-AicState | Where-Object { $_.Name -ne $State.Name -and $_.Ip -and $_.Isolation -eq 'Isolated' }
}

function Get-AicFilterRanges {
    # What the port ACLs of one VM (Strict or Isolated) deny.
    param([Parameter(Mandatory)]$State, [AllowEmptyCollection()][object[]]$Rules = @())
    $allow = @($Rules | Where-Object { $_ } | ForEach-Object { $_.Ip }) + @(Get-AicIsolatedPeers $State | ForEach-Object { $_.Ip })
    return @(Get-AicDenyRanges -Allow @($allow | Select-Object -Unique) -All:($State.Isolation -eq 'Isolated'))
}

function Sync-AicIsolatedPeers([string]$Name) {
    # After $Name became Isolated or stopped being it: the other Isolated VMs let it in, or no
    # longer. Returns the names of those whose filter could not be changed.
    foreach ($o in @(Get-AicState | Where-Object { $_.Name -ne $Name -and $_.Isolation -eq 'Isolated' })) {
        try { [void](Sync-AicIsolation -State $o) }
        catch { Write-AicLog "Network filter of $($o.Name): $($_.Exception.Message)" -Level Error; $o.Name }
    }
}

function ConvertTo-AicAclKey([string]$Ip) {
    # Hyper-V reports single addresses with /32; compare them in one form.
    if ($Ip -notmatch '/') { return "$Ip/32" }
    return $Ip
}

function Get-AicAclAddress($Acl) {
    # The remote address of a port ACL. What Get-VMNetworkAdapterAcl returns does not call it like
    # the parameter of Add-VMNetworkAdapterAcl does, and Microsoft documents no name. '' when
    # neither name exists: Sync-AicIsolation then builds the filter again, which is always safe.
    foreach ($n in 'RemoteAddress', 'RemoteIPAddress') {
        if ($Acl.PSObject.Properties[$n] -and "$($Acl.$n)") { return "$($Acl.$n)" }
    }
    Write-AicLog "Port ACL without a known address property: $(@($Acl.PSObject.Properties | ForEach-Object { $_.Name }) -join ', ')" -Level Debug
    return ''
}

function Sync-AicIsolation {
    # Strict and Isolated VMs: brings the network filter up to date when the laptop's routes changed
    # (VPN connected or disconnected), config.json's BlockRanges did, or another VM became Isolated.
    # Returns $true when it changed.
    param([Parameter(Mandatory)]$State)
    if ($State.Isolation -eq 'Open' -or -not (Get-VM -Name $State.Name -ErrorAction SilentlyContinue)) { return $false }
    $rules = @(Get-AicAllowRules -State $State)
    $want = @(Get-AicFilterRanges -State $State -Rules $rules | ForEach-Object { ConvertTo-AicAclKey $_ } | Sort-Object -Unique)
    $have = @(Get-VMNetworkAdapterAcl -VMName $State.Name -ErrorAction SilentlyContinue | Where-Object Action -eq 'Deny' |
        ForEach-Object { Get-AicAclAddress $_ } | Where-Object { $_ } | ForEach-Object { ConvertTo-AicAclKey $_ } | Sort-Object -Unique)
    $new = @($want | Where-Object { $have -notcontains $_ })
    $gone = @($have | Where-Object { $want -notcontains $_ })
    # Hyper-V may write the allow rules back in another form, so what was applied is remembered in
    # the VM's state, and their number is compared.
    $applied = if ($State.PSObject.Properties['FilterRules']) { "$($State.FilterRules)" } else { '' }
    $exact = $applied -eq (Get-AicAllowSignature $rules) -and @(Get-AicExtendedAcl -VmName $State.Name).Count -eq (Get-AicExtendedAclCount $rules)
    if (-not $new.Count -and -not $gone.Count -and $exact) { return $false }
    if ($new.Count) { Write-AicLog "$($State.Name): denying new networks: $($new -join ', ')" -Level Info }
    if ($gone.Count) { Write-AicLog "$($State.Name): no longer denied as a whole: $($gone -join ', ')" -Level Debug }
    Set-AicIsolation -State $State
    return $true
}

function Get-AicSwitchAdapter {
    $cfg = Get-AicConfig
    Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq "vEthernet ($($cfg.SwitchName))" } | Select-Object -First 1
}

function Initialize-AicHostNetwork {
    # Idempotent: creates whatever part of the host network is missing.
    $cfg = Get-AicConfig
    $hostIp = Get-AicHostIp
    $prefix = "$($cfg.SubnetBase).0/24"

    $sw = Get-VMSwitch -Name $cfg.SwitchName -ErrorAction SilentlyContinue
    if (-not $sw) {
        Write-AicLog "New-VMSwitch -Name $($cfg.SwitchName) -SwitchType Internal" -Level Cmd
        New-VMSwitch -Name $cfg.SwitchName -SwitchType Internal | Out-Null
        Add-AicCreatedNetwork -Kind Switch -Name $cfg.SwitchName
    } else { Write-AicLog "Virtual switch '$($cfg.SwitchName)' exists" -Level Debug }

    $adapter = $null
    for ($i = 0; $i -lt 20 -and -not $adapter; $i++) {
        $adapter = Get-AicSwitchAdapter
        if (-not $adapter) { Start-Sleep -Milliseconds 500 }
    }
    if (-not $adapter) { throw "Host adapter 'vEthernet ($($cfg.SwitchName))' did not appear." }

    # Our subnet must not be in use anywhere else on the laptop.
    $clash = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -like "$($cfg.SubnetBase).*" -and $_.InterfaceIndex -ne $adapter.ifIndex }
    if ($clash) {
        throw "Subnet $prefix is already used by adapter '$($clash[0].InterfaceAlias)'. Set another SubnetBase in $(Get-AicUserConfigPath)."
    }

    $ips = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    if (-not ($ips | Where-Object { $_.IPAddress -eq $hostIp })) {
        foreach ($old in $ips) {
            Write-AicLog "Remove-NetIPAddress $($old.IPAddress) (automatic address on the VM switch)" -Level Cmd
            Remove-NetIPAddress -InputObject $old -Confirm:$false
        }
        Write-AicLog "New-NetIPAddress -IPAddress $hostIp -PrefixLength 24 -InterfaceAlias '$($adapter.Name)'" -Level Cmd
        New-NetIPAddress -IPAddress $hostIp -PrefixLength 24 -InterfaceIndex $adapter.ifIndex | Out-Null
    } else { Write-AicLog "Host address $hostIp is set" -Level Debug }

    # No IPv6 on the VM switch: the VM must not reach the host over link-local IPv6.
    $b6 = Get-NetAdapterBinding -Name $adapter.Name -ComponentID ms_tcpip6 -IncludeHidden -ErrorAction SilentlyContinue
    if ($b6 -and $b6.Enabled) {
        Write-AicLog "Disable-NetAdapterBinding -Name '$($adapter.Name)' -ComponentID ms_tcpip6" -Level Cmd
        Disable-NetAdapterBinding -Name $adapter.Name -ComponentID ms_tcpip6 -IncludeHidden
    }

    try {
        $prof = Get-NetConnectionProfile -InterfaceIndex $adapter.ifIndex -ErrorAction Stop
        if ($prof.NetworkCategory -ne 'Public') {
            Write-AicLog "Set-NetConnectionProfile -InterfaceAlias '$($adapter.Name)' -NetworkCategory Public" -Level Cmd
            Set-NetConnectionProfile -InterfaceIndex $adapter.ifIndex -NetworkCategory Public
        }
    } catch { Write-AicLog "Network profile not set yet (normal for a new switch): $($_.Exception.Message)" -Level Debug }

    $nat = Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $cfg.NatName }
    if (-not $nat) {
        $others = @(Get-NetNat -ErrorAction SilentlyContinue)
        foreach ($o in $others) { Write-AicLog "Existing NAT on this laptop: $($o.Name) $($o.InternalIPInterfaceAddressPrefix)" -Level Debug }
        Write-AicLog "New-NetNat -Name $($cfg.NatName) -InternalIPInterfaceAddressPrefix $prefix" -Level Cmd
        try {
            New-NetNat -Name $cfg.NatName -InternalIPInterfaceAddressPrefix $prefix | Out-Null
            Add-AicCreatedNetwork -Kind Nat -Name $cfg.NatName
        } catch {
            if ($others.Count -gt 0) {
                $o = $others[0]
                Write-AicLog "New-NetNat failed: $($_.Exception.Message)" -Level Error
                Write-AicLog "Windows allows only one NAT here and '$($o.Name)' ($($o.InternalIPInterfaceAddressPrefix)) exists." -Level Error
                $hint = Get-AicReuseHint -Nat $o
                if ($hint) {
                    Write-AicLog "Terrarium can share that network instead:" -Level Warn
                    Write-AicLog "  1. Remove-AicHostNetwork   (removes only the '$($cfg.SwitchName)' switch Terrarium just made)" -Level Warn
                    Write-AicLog "  2. create $(Get-AicUserConfigPath) containing:  $hint" -Level Warn
                    Write-AicLog "  3. New-AicVm again" -Level Warn
                }
                throw "Another NAT ($($o.Name)) blocks a second one - see the log above."
            }
            throw
        }
    } elseif ($nat.InternalIPInterfaceAddressPrefix -ne $prefix) {
        throw "NAT '$($cfg.NatName)' exists with prefix $($nat.InternalIPInterfaceAddressPrefix), expected $prefix."
    } else { Write-AicLog "NAT '$($cfg.NatName)' exists" -Level Debug }

    New-AicBlockRules -Prefix $prefix
}

function Get-AicBlockRuleName([string]$Prefix) { return 'AICage-Block-' + ($Prefix -replace '/', '_') }

function New-AicBlockRules {
    # Windows Firewall: block rules win over allow rules, so these keep every laptop service
    # (RPC 135, NetBIOS 139, anything an app opened "for all networks") closed to the VMs on
    # $Prefix, whatever other rules say. Only TCP 445, the shared folder, stays reachable.
    param([Parameter(Mandatory)][string]$Prefix)
    $fw = Get-AicBlockRuleName $Prefix
    if (-not (Get-NetFirewallRule -Name "$fw-TCP" -ErrorAction SilentlyContinue)) {
        Write-AicLog "New-NetFirewallRule $fw-TCP: block inbound TCP from $Prefix except port 445" -Level Cmd
        New-NetFirewallRule -Name "$fw-TCP" -DisplayName "Terrarium - block VMs ($Prefix), TCP except 445" -Group 'Terrarium' `
            -Direction Inbound -Action Block -Protocol TCP -LocalPort '1-444', '446-65535' -RemoteAddress $Prefix -Profile Any | Out-Null
        Add-AicCreatedNetwork -Kind Firewall -Name "$fw-TCP"
    }
    if (-not (Get-NetFirewallRule -Name "$fw-UDP" -ErrorAction SilentlyContinue)) {
        Write-AicLog "New-NetFirewallRule $fw-UDP: block all inbound UDP from $Prefix" -Level Cmd
        New-NetFirewallRule -Name "$fw-UDP" -DisplayName "Terrarium - block VMs ($Prefix), UDP" -Group 'Terrarium' `
            -Direction Inbound -Action Block -Protocol UDP -RemoteAddress $Prefix -Profile Any | Out-Null
        Add-AicCreatedNetwork -Kind Firewall -Name "$fw-UDP"
    }
}

function Test-AicBlockRules([string]$Prefix) {
    $fw = Get-AicBlockRuleName $Prefix
    return [bool]((Get-NetFirewallRule -Name "$fw-TCP" -ErrorAction SilentlyContinue) -and (Get-NetFirewallRule -Name "$fw-UDP" -ErrorAction SilentlyContinue))
}

function Protect-AicNetwork {
    <#
    .SYNOPSIS
    Adds the Terrarium firewall block rules for another VM network, e.g. the manual guide's
    192.168.250.0/24: its VMs then reach only the laptop's shared-folder port (TCP 445).
    .NOTES
    Remove-AicHostNetwork removes these rules again.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+\.\d+/\d+$')][string]$Prefix)
    if (-not (Test-AicAdmin)) { throw 'Run as Administrator.' }
    if (-not $PSCmdlet.ShouldProcess($Prefix, 'Block VM access to laptop services except TCP 445')) { return }
    Start-AicLog 'protect-network'
    Invoke-AicStep "Firewall block rules for $Prefix" { New-AicBlockRules -Prefix $Prefix }
}

function Get-AicReuseHint {
    # config.json content that makes Terrarium use an existing NAT network (e.g. the manual setup's).
    param([Parameter(Mandatory)]$Nat)
    $parts = "$($Nat.InternalIPInterfaceAddressPrefix)".Split('/')
    if ($parts.Count -ne 2 -or $parts[1] -ne '24') { return $null }
    $base = ($parts[0].Split('.')[0..2]) -join '.'
    $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq "$base.1" -and $_.InterfaceAlias -match '^vEthernet \((.+)\)$' } | Select-Object -First 1
    if (-not $addr) { return $null }
    $switch = [regex]::Match($addr.InterfaceAlias, '^vEthernet \((.+)\)$').Groups[1].Value
    return (@{ SubnetBase = $base; SwitchName = $switch; NatName = $Nat.Name; FirstVmHost = 20 } | ConvertTo-Json -Compress)
}

# Only what Terrarium created itself is ever removed: <Root>\data\network.json records it, so a
# shared network (e.g. the manual guide's, via config.json) is never touched.
function Get-AicCreatedNetwork {
    $p = Join-Path (Get-AicPath Data) 'network.json'
    if (Test-Path -LiteralPath $p) { return Get-Content -LiteralPath $p -Raw | ConvertFrom-Json }
    return [pscustomobject]@{ Switch = @(); Nat = @(); Firewall = @() }
}

function Get-AicCreatedList($Made, [string]$Kind) {
    # network.json from 0.1.0 has no Firewall entry yet.
    if ($Made.PSObject.Properties[$Kind]) { return @($Made.$Kind | Where-Object { $_ }) }
    return @()
}

function Add-AicCreatedNetwork([ValidateSet('Switch', 'Nat', 'Firewall')][string]$Kind, [string]$Name) {
    $n = Get-AicCreatedNetwork
    $list = @(@(Get-AicCreatedList $n $Kind) + $Name | Select-Object -Unique)
    if ($n.PSObject.Properties[$Kind]) { $n.$Kind = $list } else { $n | Add-Member -NotePropertyName $Kind -NotePropertyValue $list }
    $n | ConvertTo-Json | Set-Content -LiteralPath (Join-Path (Get-AicPath Data) 'network.json') -Encoding UTF8
}

function Remove-AicHostNetwork {
    <#
    .SYNOPSIS
    Removes the virtual switch and NAT that Terrarium created (only when no Terrarium VM is left).
    A network Terrarium did not create is never removed.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$Force)
    if (@(Get-AicState).Count -gt 0 -and -not $Force) { throw 'Terrarium VMs still exist. Remove them first (or use -Force).' }
    $made = Get-AicCreatedNetwork
    $nats = @(Get-AicCreatedList $made 'Nat'); $switches = @(Get-AicCreatedList $made 'Switch'); $rules = @(Get-AicCreatedList $made 'Firewall')
    if (-not ($nats + $switches + $rules)) { Write-Host 'Terrarium created no switch, NAT or firewall rule - nothing to remove.'; return }
    if (-not $PSCmdlet.ShouldProcess("switch $($switches -join ', ') and NAT $($nats -join ', ')", 'Remove')) { return }
    Start-AicLog 'remove-network'
    Invoke-AicStep 'Remove NAT, virtual switch and firewall rules created by Terrarium' {
        foreach ($rn in $rules) {
            $r = Get-NetFirewallRule -Name $rn -ErrorAction SilentlyContinue
            if ($r) { Write-AicLog "Remove-NetFirewallRule $rn" -Level Cmd; $r | Remove-NetFirewallRule }
        }
        foreach ($nn in $nats) {
            $n = Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $nn }
            if ($n) { Write-AicLog "Remove-NetNat $nn" -Level Cmd; $n | Remove-NetNat -Confirm:$false }
        }
        foreach ($sn in $switches) {
            $sw = Get-VMSwitch -Name $sn -ErrorAction SilentlyContinue
            if ($sw) { Write-AicLog "Remove-VMSwitch $sn" -Level Cmd; $sw | Remove-VMSwitch -Force }
        }
        Remove-Item -LiteralPath (Join-Path (Get-AicPath Data) 'network.json') -Force
    }
}

function Set-AicIsolation {
    # Replaces the network filter on the VM's network adapter. Rules live on the host side, so root
    # inside the VM cannot change them. Two kinds, and no address is ever in both, so we never
    # depend on which of them Hyper-V looks at first:
    # - port ACLs deny whole ranges (they know addresses only, no ports);
    # - an address with an allowed port (State.AllowHosts) is left out of those ranges and gets
    #   extended ACLs: deny everything, allow exactly the listed TCP ports, in one direction.
    # Isolated denies every address instead of the local networks; other Isolated VMs are left out.
    # Ranges that are denied already stay in place, so the VM is never open while this runs.
    # -Rebuild (repair): takes all of them away first.
    param([Parameter(Mandatory)]$State, [switch]$Rebuild)
    $VmName = $State.Name
    $rules = @()
    if ($State.Isolation -ne 'Open') { $rules = @(Get-AicAllowRules -State $State) }
    $failed = $null
    try {
        # Before the ranges below leave these addresses out.
        Set-AicExtendedAcl -VmName $VmName -Rules $rules
    } catch {
        # Never leave an address out of the denied ranges without its own deny rules.
        $failed = $_
        Write-AicLog "Allowed computers: $($_.Exception.Message) - they stay blocked" -Level Error
        $rules = @()
    }
    $ranges = @()
    if ($State.Isolation -eq 'Open') {
        Write-AicLog 'Isolation: Open (VM may reach the local network)' -Level Warn
    } else {
        $ranges = @(Get-AicFilterRanges -State $State -Rules $rules)
        $what = if ($State.Isolation -eq 'Isolated') { "everything except $(Get-AicHostIp), other Isolated VMs and allowed computers" } else { "all LAN ranges except $(Get-AicHostIp) and allowed computers, routed public networks, BlockRanges" }
        Write-AicLog "Isolation: $($State.Isolation) - $($ranges.Count) deny rules ($what)" -Level Debug
    }
    $want = @($ranges | ForEach-Object { ConvertTo-AicAclKey $_ })
    $have = @(); $before = @(); $after = @()
    foreach ($acl in @(Get-VMNetworkAdapterAcl -VMName $VmName -ErrorAction SilentlyContinue)) {
        $addr = Get-AicAclAddress $acl
        $key = if ($addr) { ConvertTo-AicAclKey $addr } else { '' }
        if ($key -and $want -notcontains $key) { $after += $acl }
        elseif ($key -and -not $Rebuild -and "$($acl.Action)" -eq 'Deny') { $have += $key }
        else { $before += $acl }
    }
    if ($before.Count) {
        Write-AicLog "Removing $($before.Count) existing network filter rules" -Level Debug
        $before | Remove-VMNetworkAdapterAcl
    }
    foreach ($r in $ranges) {
        if ($have -contains (ConvertTo-AicAclKey $r)) { continue }
        Write-AicLog "Add-VMNetworkAdapterAcl -VMName $VmName -Direction Both -Action Deny -RemoteIPAddress $r" -Level Cmd
        Add-VMNetworkAdapterAcl -VMName $VmName -Direction Both -Action Deny -RemoteIPAddress $r
    }
    if ($after.Count) {
        Write-AicLog "Removing $($after.Count) network filter rules that are no longer needed" -Level Debug
        $after | Remove-VMNetworkAdapterAcl
    }
    if ($State.Isolation -eq 'Isolated') { Write-AicForeignAclWarning -VmName $VmName }
    $sig = Get-AicAllowSignature $rules
    $old = if ($State.PSObject.Properties['FilterRules']) { "$($State.FilterRules)" } else { '' }
    if ($sig -ne $old) {
        $State | Add-Member -NotePropertyName FilterRules -NotePropertyValue $sig -Force
        Save-AicState $State
    }
    if ($failed) { throw $failed }
}

function Write-AicForeignAclWarning([string]$VmName) {
    # Rules made by hand, e.g. "deny ANY", also stop what Isolated leaves open between the VMs.
    if (-not (Get-Command Get-VMNetworkAdapterExtendedAcl -ErrorAction SilentlyContinue)) { return }
    $own = @(Get-AicExtendedAcl -VmName $VmName | ForEach-Object { [int]$_.Weight })
    $w = @(Get-VMNetworkAdapterExtendedAcl -VMName $VmName -ErrorAction SilentlyContinue |
        Where-Object { "$($_.Action)" -eq 'Deny' -and $own -notcontains [int]$_.Weight } | ForEach-Object { [int]$_.Weight } | Select-Object -Unique)
    if (-not $w.Count) { return }
    Write-AicLog "$VmName has network rules that Terrarium did not make (weight $($w -join ', ')). They can keep the Isolated VMs from seeing each other. To remove them: Get-VMNetworkAdapterExtendedAcl -VMName $VmName | Where-Object Weight -lt $script:AicAclDenyWeight | Remove-VMNetworkAdapterExtendedAcl" -Level Warn
}

# ---- Allowed computers and VMs ------------------------------------------------------------
# State.AllowHosts: what a VM may reach although it is Strict or Isolated - single computers of the local
# network and other Terrarium VMs, each with its TCP ports. A computer is pinned to the address it
# had when the user allowed it. Names are never looked up again on their own: whoever answers the
# lookup (mDNS has no proof of identity) would otherwise choose what the VM may reach.

$script:AicAclDenyWeight = 41000      # Terrarium's extended ACLs use weights 41000-42999
$script:AicAclAllowWeight = 42000     # a higher weight is looked at first
$script:AicAclIdleSeconds = 3600      # an allowed connection may be silent this long

function Get-AicAllow($State) {
    if ($State.PSObject.Properties['AllowHosts'] -and $State.AllowHosts) { return @($State.AllowHosts | Where-Object { $_ }) }
    return @()
}

function Format-AicAllow {
    <#
    .SYNOPSIS
    An allowed computer or VM as text, the way Set-AicVm -AllowHosts reads it.
    #>
    param([Parameter(Mandatory)]$Entry)
    $who = if ($Entry.Kind -eq 'Vm' -or $Entry.Name -eq $Entry.Ip) { $Entry.Name } else { "$($Entry.Name)=$($Entry.Ip)" }
    return "${who}: $(@($Entry.Ports) -join ', ')"
}

function Resolve-AicHostName([string]$Name) {
    # IPv4 addresses of a name as Windows sees it (DNS, hosts file, mDNS for .local), without
    # those that cannot be a computer on the local network.
    $own = '{0}.*' -f (Get-AicConfig).SubnetBase
    try { $all = @([Net.Dns]::GetHostAddresses($Name)) } catch { return }
    $all | Where-Object { "$($_.AddressFamily)" -eq 'InterNetwork' } | ForEach-Object { "$_" } |
        Where-Object { $_ -notlike $own -and $_ -notlike '127.*' } | Select-Object -Unique
}

function ConvertTo-AicAllowList {
    <#
    .SYNOPSIS
    Checks and normalizes what a VM may reach: 'mypc.local: 22, 8080', '192.168.1.50: 22',
    'nas=192.168.1.60: 445' (a name with its address), 'agent2: 22' (another Terrarium VM),
    'agent2: *' (all TCP ports). One per line, or separated by semicolons. Looks names up.
    #>
    param([Parameter(Mandatory)][string]$Name, [AllowEmptyCollection()][AllowNull()][string[]]$Items)
    $lines = @()
    foreach ($l in @($Items | ForEach-Object { "$_" -split '[\r\n;]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        # Unquoted on the command line, mypc.local:22,8080 arrives as two items.
        if ($l -match '^(\d+|\*)$' -and $lines.Count) { $lines[-1] += ",$l" } else { $lines += $l }
    }
    if (-not $lines.Count) { return }
    $states = @(Get-AicState)
    $blocked = @(Get-AicBlockedRanges)
    $laptop = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress })
    $seen = @{}
    foreach ($l in $lines) {
        if ($l -notmatch '^([^\s=:]+)\s*(?:=\s*([^\s=:]+)\s*)?:\s*(.+)$') { throw "'$l': add the ports after a colon, e.g. $(if ($l -match '^[A-Za-z0-9.-]+$') { $l } else { 'mypc.local' }): 22 (or * for all TCP ports)." }
        $who = $Matches[1]; $ip = $Matches[2]; $portText = $Matches[3]
        if ($who -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$') { throw "'$who' is not a computer name or an IPv4 address." }

        $ports = @()
        foreach ($p in @($portText -split '[\s,]+' | Where-Object { $_ })) {
            if ($p -eq '*') { $ports += '*'; continue }
            if ($p -notmatch '^\d{1,5}$' -or [int]$p -lt 1 -or [int]$p -gt 65535) { throw "${who}: '$p' is not a port (1 to 65535, or * for all)." }
            $ports += "$([int]$p)"
        }
        if ($ports -contains '*') { $ports = @('*') }
        $ports = @($ports | Select-Object -Unique)
        if (-not $ports.Count) { throw "${who}: name its ports, e.g. ${who}: 22 (or * for all ports)." }

        $vm = $states | Where-Object { $_.Name -eq $who } | Select-Object -First 1
        if ($vm -and $ip) { throw "${who} is a Terrarium VM: write it without an address." }
        if (-not $vm) {
            if (-not $ip) {
                if ($who -match '^[\d.]+$') { $ip = $who }
                else {
                    $found = @(Resolve-AicHostName $who)
                    if (-not $found.Count) { throw "Windows finds no address for '$who'. Is that computer on? You can give the address yourself: $who=192.168.1.50: $($ports -join ', ')" }
                    if ($found.Count -gt 1) { throw "'$who' has several addresses ($($found -join ', ')). Choose one: $who=$($found[0]): $($ports -join ', ')" }
                    $ip = $found[0]
                }
            }
            if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or @($ip.Split('.') | Where-Object { [int]$_ -gt 255 }).Count) { throw "'$ip' is not an IPv4 address." }
            $ip = @($ip.Split('.') | ForEach-Object { [int]$_ }) -join '.'
            if ($who -match '^[\d.]+$') { $who = $ip }
            $vm = $states | Where-Object { $_.Ip -eq $ip } | Select-Object -First 1
        }
        if ($vm) {
            if ($vm.Name -eq $Name) { throw "$Name is this VM itself." }
            $e = [pscustomobject][ordered]@{ Kind = 'Vm'; Name = $vm.Name; Ip = $null; Ports = $ports }
            $key = $vm.Name
        } else {
            if ($ip -eq (Get-AicHostIp) -or $laptop -contains $ip) { throw "$who ($ip) is this laptop. Terrarium never opens the laptop itself to a VM." }
            if ($ip -like ('{0}.*' -f (Get-AicConfig).SubnetBase)) { throw "$who ($ip) is in the VM network but is not a Terrarium VM." }
            if (-not (Test-AicInRange $ip $blocked)) { throw "$who ($ip) is an internet address. This list is only for computers of your network and other VMs; for the internet, choose Strict." }
            $e = [pscustomobject][ordered]@{ Kind = 'Host'; Name = $who; Ip = $ip; Ports = $ports }
            $key = $ip
        }
        if ($seen.ContainsKey($key)) { throw "$who is listed twice: put all its ports on one line." }
        $seen[$key] = $true
        $e
    }
}

function Test-AicIsRouter {
    <#
    .SYNOPSIS
    Is this address the router (default gateway) of a network the laptop is on?
    #>
    param([string]$Ip)
    return [bool]($Ip -and @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.NextHop -eq $Ip }).Count)
}

function Get-AicAllowRules {
    # Port-exact rules for one VM's network adapter: out to what the VM may reach, and in from the
    # VMs that may reach it (both adapters must let a connection between two VMs pass).
    # Two Isolated VMs see each other completely: a link between them needs no rules, and its
    # "deny the other ports" would only take something away.
    param([Parameter(Mandatory)]$State)
    $others = @(Get-AicState | Where-Object { $_.Name -ne $State.Name -and $_.Ip -and -not ($State.Isolation -eq 'Isolated' -and $_.Isolation -eq 'Isolated') })
    foreach ($e in @(Get-AicAllow $State)) {
        $ip = $e.Ip
        if ($e.Kind -eq 'Vm') { $ip = $others | Where-Object { $_.Name -eq $e.Name } | Select-Object -First 1 | ForEach-Object { $_.Ip } }
        if (-not $ip) { continue }
        foreach ($p in @($e.Ports)) { [pscustomobject]@{ Direction = 'Outbound'; Ip = $ip; Port = $p } }
    }
    foreach ($o in $others) {
        foreach ($e in @(Get-AicAllow $o | Where-Object { $_.Kind -eq 'Vm' -and $_.Name -eq $State.Name })) {
            foreach ($p in @($e.Ports)) { [pscustomobject]@{ Direction = 'Inbound'; Ip = $o.Ip; Port = $p } }
        }
    }
}

function Get-AicAllowSignature($Rules) { return @($Rules | Where-Object { $_ } | ForEach-Object { "$($_.Direction) $($_.Ip) $($_.Port)" } | Sort-Object) -join '; ' }

function Get-AicExtendedAclCount($Rules) {
    $r = @($Rules | Where-Object { $_ })
    return $r.Count + 2 * @($r | ForEach-Object { $_.Ip } | Select-Object -Unique).Count
}

function Get-AicExtendedAcl([string]$VmName) {
    # Terrarium's own ones, known by their weight; others on the adapter are left alone.
    if (-not (Get-Command Get-VMNetworkAdapterExtendedAcl -ErrorAction SilentlyContinue)) { return }
    Get-VMNetworkAdapterExtendedAcl -VMName $VmName -ErrorAction SilentlyContinue |
        Where-Object { [int]$_.Weight -ge $script:AicAclDenyWeight -and [int]$_.Weight -lt ($script:AicAclAllowWeight + 1000) }
}

function Set-AicExtendedAcl {
    param([Parameter(Mandatory)][string]$VmName, [AllowEmptyCollection()][object[]]$Rules = @())
    $old = @(Get-AicExtendedAcl -VmName $VmName)
    if ($old.Count) {
        Write-AicLog "Removing $($old.Count) existing rules for allowed computers" -Level Debug
        $old | Remove-VMNetworkAdapterExtendedAcl
    }
    if (-not $Rules.Count) { return }
    if (-not (Get-Command Add-VMNetworkAdapterExtendedAcl -ErrorAction SilentlyContinue)) { throw 'this Windows has no Add-VMNetworkAdapterExtendedAcl, which rules for single ports need' }
    if ($Rules.Count -gt 900) { throw 'too many ports (more than 900)' }
    $w = $script:AicAclDenyWeight
    foreach ($ip in @($Rules | ForEach-Object { $_.Ip } | Select-Object -Unique)) {
        foreach ($dir in 'Inbound', 'Outbound') {
            Write-AicLog "Add-VMNetworkAdapterExtendedAcl -VMName $VmName -Direction $dir -Action Deny -RemoteIPAddress $ip -Weight $w" -Level Cmd
            Add-VMNetworkAdapterExtendedAcl -VMName $VmName -Direction $dir -Action Deny -RemoteIPAddress $ip -Weight $w
            $w++
        }
    }
    $w = $script:AicAclAllowWeight
    foreach ($r in $Rules) {
        # Stateful: the answers of an allowed connection pass; the other side cannot open one.
        $a = @{ VMName = $VmName; Direction = $r.Direction; Action = 'Allow'; RemoteIPAddress = $r.Ip; Protocol = 'TCP'; Weight = $w; Stateful = $true; IdleSessionTimeout = $script:AicAclIdleSeconds }
        if ($r.Port -ne '*') { if ($r.Direction -eq 'Outbound') { $a.RemotePort = "$($r.Port)" } else { $a.LocalPort = "$($r.Port)" } }
        Write-AicLog "Add-VMNetworkAdapterExtendedAcl -VMName $VmName -Direction $($r.Direction) -Action Allow -RemoteIPAddress $($r.Ip) -Protocol TCP $(if ($r.Direction -eq 'Outbound') { '-RemotePort' } else { '-LocalPort' }) $($r.Port) -Weight $w -Stateful `$true" -Level Cmd
        Add-VMNetworkAdapterExtendedAcl @a
        $w++
    }
}

function Get-AicHostNameLines($State) {
    # The /etc/hosts lines a VM should have for what it may reach.
    $states = @(Get-AicState)
    foreach ($e in @(Get-AicAllow $State)) {
        $ip = $e.Ip
        if ($e.Kind -eq 'Vm') { $ip = $states | Where-Object { $_.Name -eq $e.Name } | Select-Object -First 1 | ForEach-Object { $_.Ip } }
        if ($ip -and $e.Name -ne $ip) { "$ip $($e.Name) # terrarium" }
    }
}

function Test-AicHostNamesPending($State) {
    # Are there names the VM has not got yet, or old ones to take away?
    if (-not $State.PSObject.Properties['AllowHosts']) { return $false }
    if (-not $State.PSObject.Properties['HostNames']) { return $true }
    return "$($State.HostNames)" -ne (@(Get-AicHostNameLines $State) -join "`n")
}

function Sync-AicVmHostNames {
    # Puts the names of allowed computers and VMs into the VM's /etc/hosts: the VM cannot look up
    # .local names itself. Also into cloud-init's template, from which it writes /etc/hosts anew at
    # every boot. Quiet when nothing changed; a VM that is off gets them when it starts.
    # -Verify: look into the VM even when the names were written before. $true when it wrote.
    param([Parameter(Mandatory)]$State, [switch]$Verify)
    if (-not $State.PSObject.Properties['AllowHosts']) { return $false }
    if (-not $Verify -and -not (Test-AicHostNamesPending $State)) { return $false }
    if ("$((Get-VM -Name $State.Name).State)" -ne 'Running' -or -not (Test-AicTcpPort -Ip $State.Ip -Port 22)) { return $false }
    $lines = @(Get-AicHostNameLines $State)
    $want = $lines -join "`n"
    $script = @'
sudo -n true 2>/dev/null || { echo NOSUDO; exit 0; }
want=$(echo '__LINES__' | base64 -d)
res=SAME
for f in /etc/hosts /etc/cloud/templates/hosts.debian.tmpl; do
  [ -f "$f" ] || continue
  [ "$(sudo grep '# terrarium$' "$f")" = "$want" ] && continue
  sudo sed -i -e '/# terrarium$/d' -e '$a\' "$f" || { echo FAILED; exit 0; }
  if [ -n "$want" ]; then printf '%s\n' "$want" | sudo tee -a "$f" >/dev/null || { echo FAILED; exit 0; }; fi
  res=WRITTEN
done
echo $res
'@
    # Assigned first: the lines arrive as one array, which @(...) around the call would not unpack.
    $out = Invoke-AicSsh -State $State -Quiet -Script $script.Replace('__LINES__', (ConvertTo-AicB64 "$want`n"))
    $out = @($out) -join ' '
    if ($out -notmatch 'WRITTEN|SAME') {
        Write-AicLog "Could not write names into the VM's /etc/hosts$(if ($out -match 'NOSUDO') { ' (sudo there asks for a password)' }): use the addresses, or change it there to: $(if ($lines.Count) { $lines -join '; ' } else { 'no lines ending in # terrarium' })" -Level Warn
        return $false
    }
    if (Test-AicHostNamesPending $State) {
        $State | Add-Member -NotePropertyName HostNames -NotePropertyValue $want -Force
        Save-AicState $State
    }
    if ($out -notmatch 'WRITTEN') { return $false }
    Write-AicLog "Names in the VM's /etc/hosts: $(if ($lines.Count) { ($lines -replace ' # terrarium$', '') -join '; ' } else { 'none' })" -Level Info
    return $true
}

function Write-AicAllowInfo {
    # What the VM may reach, and a warning when a name has moved to another address.
    param([Parameter(Mandatory)]$State)
    foreach ($e in @(Get-AicAllow $State)) {
        Write-AicLog "Note: $($State.Name) may connect to $(Format-AicAllow $e) (Settings - Network - May also connect to)" -Level Warn
        if ($e.Kind -eq 'Host' -and (Test-AicIsRouter $e.Ip)) { Write-AicLog "  $($e.Ip) is the router of this network" -Level Warn }
        if ($e.Kind -eq 'Vm' -or $e.Name -eq $e.Ip) { continue }
        $now = @(Resolve-AicHostName $e.Name)
        if ($now.Count -and $now -notcontains $e.Ip) {
            Write-AicLog "  $($e.Name) is now at $($now -join ', '), but the VM may reach only $($e.Ip). If that is right, take '=$($e.Ip)' out of the line in Settings and click Apply; a fixed address for that computer in the router avoids this." -Level Warn
        }
    }
}

# ---- Private/Ports.ps1 ----------------------------------------------------------------
# Port forwards, laptop -> VM: Windows' own port proxy (netsh interface portproxy, run by the IP
# Helper service) listens on the laptop's loopback only - 127.0.0.1 and ::1 - so apps on this
# laptop reach e.g. a Docker container in the VM as localhost:8080, and the local network does
# not. TCP only. Windows keeps the forwards across restarts. Even without a forward the laptop
# reaches the VM's ports directly at http://<VM address>:<port>; the VM still reaches nothing of
# the laptop (the direction VM -> laptop stays blocked by the firewall rules above).
# Network ports (LanPorts, optional, off by default) listen on every address of the laptop
# instead, for the other computers of the local network: see "Network ports" below.

$script:AicPortProxyKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\PortProxy'

function ConvertTo-AicPortList {
    <#
    .SYNOPSIS
    Checks and normalizes port forwards: '8080', '3000:80' (laptop:VM) or '8080, 3000:80'.
    Returns 'laptop:vm' strings.
    #>
    param([AllowEmptyCollection()][string[]]$Ports)
    $out = @()
    foreach ($p in @($Ports | ForEach-Object { "$_" -split '[\s,;]+' } | Where-Object { $_ })) {
        if ($p -notmatch '^(\d{1,5})(?::(\d{1,5}))?$') { throw "Port '$p': use a number (8080) or laptop:VM (3000:80)." }
        $h = [int]$Matches[1]
        $v = if ($Matches[2]) { [int]$Matches[2] } else { $h }
        if ($h -lt 1 -or $h -gt 65535 -or $v -lt 1 -or $v -gt 65535) { throw "Port '$p': numbers from 1 to 65535." }
        $out += "${h}:$v"
    }
    $dup = @($out | ForEach-Object { $_.Split(':')[0] } | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($dup.Count) { throw "Laptop port $($dup -join ', ') is listed twice." }
    return $out      # callers wrap it in @(): one port comes back as a plain string
}

function Get-AicPortForward($State) {
    if ($State.PSObject.Properties['Ports'] -and $State.Ports) { return @($State.Ports) }
    return @()
}

function Get-AicPortProxy {
    # Every port proxy entry on the laptop (not only ours), read from the registry, where netsh
    # keeps them as "<listen address>/<port>" = "<connect address>/<port>".
    foreach ($kind in 'v4tov4', 'v6tov4') {
        $key = Join-Path $script:AicPortProxyKey "$kind\tcp"
        if (-not (Test-Path -LiteralPath $key)) { continue }
        $item = Get-Item -LiteralPath $key
        foreach ($n in $item.GetValueNames()) {
            $l = $n.Split('/'); $c = "$($item.GetValue($n))".Split('/')
            if ($l.Count -ne 2 -or $c.Count -ne 2) { continue }
            [pscustomobject]@{ Kind = $kind; ListenAddress = $l[0]; ListenPort = $l[1]; ConnectAddress = $c[0]; ConnectPort = $c[1] }
        }
    }
}

function Remove-AicPortProxy {
    param([Parameter(Mandatory)]$Entry)
    Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'delete', $Entry.Kind,
        "listenaddress=$($Entry.ListenAddress)", "listenport=$($Entry.ListenPort)") | Out-Null
}

function Get-AicPortConflict {
    # Why some of these laptop ports cannot be forwarded to VM $Name (empty: all fine). $LanPort is
    # the network SSH port (see Set-AicLanSsh below) and $LanPorts the network ports ('laptop:vm');
    # both listen on every address of the laptop.
    param([Parameter(Mandatory)][string]$Name, [string[]]$Ports, [string]$Ip, [int]$LanPort = 0, [string[]]$LanPorts = @())
    $msgs = @()
    $mine = @(Get-AicPortProxy | Where-Object { $Ip -and $_.ConnectAddress -eq $Ip } | ForEach-Object { $_.ListenPort })
    $others = @(Get-AicState | Where-Object { $_.Name -ne $Name })
    $checks = @($Ports | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Port = $_.Split(':')[0]; Lan = $false } })
    $local = @($checks | ForEach-Object { $_.Port })
    foreach ($lp in @($LanPorts | Where-Object { $_ } | ForEach-Object { $_.Split(':')[0] })) {
        if ($local -contains $lp) { $msgs += "laptop port $lp is listed for this laptop only (-Ports) and for the network (-LanPorts) - list it once: a network port works on this laptop too, as localhost:$lp"; continue }
        if ($LanPort -and "$LanPort" -eq $lp) { $msgs += "laptop port $lp is the network SSH port already"; continue }
        $checks += [pscustomobject]@{ Port = $lp; Lan = $true }
    }
    if ($LanPort) {
        if ($local -contains "$LanPort") { $msgs += "laptop port $LanPort cannot be a localhost port and the network SSH port at once" }
        else { $checks += [pscustomobject]@{ Port = "$LanPort"; Lan = $true } }
    }
    foreach ($c in $checks) {
        $h = $c.Port
        $o = $others | Where-Object { (@(Get-AicPortForward $_ | ForEach-Object { $_.Split(':')[0] }) + @(Get-AicLanPorts $_ | ForEach-Object { $_.Split(':')[0] }) +
            @(Get-AicLanSshPort $_ | Where-Object { $_ } | ForEach-Object { "$_" })) -contains $h } | Select-Object -First 1
        if ($o) { $msgs += "laptop port $h already goes to VM $($o.Name)"; continue }
        if ($mine -contains $h) { continue }
        $busy = Get-NetTCPConnection -State Listen -LocalPort ([int]$h) -ErrorAction SilentlyContinue |
            Where-Object { $c.Lan -or $_.LocalAddress -in '127.0.0.1', '0.0.0.0', '::1', '::' } | Select-Object -First 1
        if ($busy) {
            $prog = (Get-Process -Id $busy.OwningProcess -ErrorAction SilentlyContinue).ProcessName
            $msgs += "laptop port $h is already used by $(if ($prog) { $prog } else { "process $($busy.OwningProcess)" })"
        }
    }
    return $msgs
}

function Set-AicPortForward {
    # Makes the port proxy match the VM's Ports list, its network ports and its network SSH port,
    # and the firewall rules of the last two.
    param([Parameter(Mandatory)]$State)
    $want = @(Get-AicPortForward $State)
    $lan = Get-AicLanSshPort $State
    $net = @(Get-AicLanPorts $State)
    $bad = @(Get-AicPortConflict -Name $State.Name -Ports $want -Ip $State.Ip -LanPort $lan -LanPorts $net)
    if ($bad.Count) { throw "Cannot forward: $($bad -join '; ')." }
    foreach ($e in @(Get-AicPortProxy | Where-Object { $_.ConnectAddress -eq $State.Ip })) { Remove-AicPortProxy -Entry $e }
    if (-not $want.Count -and -not $lan -and -not $net.Count) {
        Write-AicLog 'No port forwards' -Level Debug; Set-AicLanSshRule -State $State; Set-AicLanPortsRule -State $State; return
    }

    $svc = Get-Service iphlpsvc -ErrorAction SilentlyContinue
    if (-not $svc) { throw 'The IP Helper service (iphlpsvc), which forwards the ports, is missing on this laptop.' }
    if ("$($svc.StartType)" -eq 'Disabled') { Write-AicLog 'Set-Service iphlpsvc -StartupType Automatic' -Level Cmd; Set-Service iphlpsvc -StartupType Automatic }
    if ($svc.Status -ne 'Running') { Write-AicLog 'Start-Service iphlpsvc (IP Helper, forwards the ports)' -Level Cmd; Start-Service iphlpsvc }

    foreach ($f in $want) {
        $h, $v = $f.Split(':')
        foreach ($pair in @(@('v4tov4', '127.0.0.1'), @('v6tov4', '::1'))) {
            Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'add', $pair[0],
                "listenaddress=$($pair[1])", "listenport=$h", "connectaddress=$($State.Ip)", "connectport=$v") | Out-Null
        }
        Write-AicLog "localhost:$h on this laptop -> $($State.Name) port $v" -Level Info
    }
    if ($lan) {
        # Every address of the laptop; the firewall rule decides who may connect.
        Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'add', 'v4tov4',
            'listenaddress=0.0.0.0', "listenport=$lan", "connectaddress=$($State.Ip)", 'connectport=22') | Out-Null
        try {
            # IPv6 too: a computer name can resolve to the laptop's IPv6 address first.
            Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'add', 'v6tov4',
                'listenaddress=::', "listenport=$lan", "connectaddress=$($State.Ip)", 'connectport=22') | Out-Null
        } catch { Write-AicLog "Network SSH over IPv6 not set up ($($_.Exception.Message)) - IPv4 works" -Level Warn }
        Write-AicLog "port $lan of this laptop, from the local network -> $($State.Name) SSH (port 22)" -Level Info
    }
    foreach ($f in $net) {
        $h, $v = $f.Split(':')
        Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'add', 'v4tov4',
            'listenaddress=0.0.0.0', "listenport=$h", "connectaddress=$($State.Ip)", "connectport=$v") | Out-Null
        try {
            Invoke-AicNative -FilePath 'netsh.exe' -ArgumentList @('interface', 'portproxy', 'add', 'v6tov4',
                'listenaddress=::', "listenport=$h", "connectaddress=$($State.Ip)", "connectport=$v") | Out-Null
        } catch { Write-AicLog "Network port $h over IPv6 not set up ($($_.Exception.Message)) - IPv4 works" -Level Warn }
        Write-AicLog "port $h of this laptop, from the local network and this laptop -> $($State.Name) port $v" -Level Info
    }
    Set-AicLanSshRule -State $State
    Set-AicLanPortsRule -State $State
    Start-Sleep -Seconds 1
    foreach ($f in $want) {
        $h = $f.Split(':')[0]
        if (-not (Get-NetTCPConnection -State Listen -LocalPort ([int]$h) -LocalAddress 127.0.0.1 -ErrorAction SilentlyContinue)) {
            Write-AicLog "Windows does not listen on localhost:$h yet. If it stays so: Restart-Service iphlpsvc" -Level Warn
        }
    }
    foreach ($h in @(@($lan | Where-Object { $_ }) + @($net | ForEach-Object { $_.Split(':')[0] }))) {
        if (-not (Get-NetTCPConnection -State Listen -LocalPort ([int]$h) -LocalAddress 0.0.0.0 -ErrorAction SilentlyContinue)) {
            Write-AicLog "Windows does not listen on port $h yet. If it stays so: Restart-Service iphlpsvc" -Level Warn
        }
    }
}

# ---- Network SSH ------------------------------------------------------------------------
# Optional, per VM, off by default: other computers on the local network log in to the VM with
# PuTTY or ssh as <user>@<laptop name>, port LanSshPort, with the Linux password. Windows' port
# proxy listens on every address of the laptop and passes the connection to the VM's port 22.
# A firewall rule lets in only computers of the laptop's own subnets, and only while Windows
# calls the network Private or Domain - not in a cafe or hotel (Public). The VM still cannot open
# connections into the network: Strict's filter and the block rules are unchanged; it only answers
# on connections made to it. The default password 'ai' is easy to guess: passwd in the VM changes it.

function Get-AicLanSshPort($State) {
    if ($State.PSObject.Properties['LanSshPort'] -and $State.LanSshPort) { return [int]$State.LanSshPort }
    return 0
}

function Get-AicLanSshRuleName($State) { return "AICage-LanSsh-$($State.Name)" }

function Set-AicLanRule {
    # An allow rule for laptop ports from the local network. Made again whenever it differs from
    # exactly the scope below (or should not be there: no ports).
    param([Parameter(Mandatory)][string]$Name, [int[]]$Ports = @(), [string]$DisplayName)
    $old = Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue
    $want = (@($Ports | Sort-Object { [int]$_ }) -join ',')
    if ($old -and $want) {
        $pf = $old | Get-NetFirewallPortFilter; $af = $old | Get-NetFirewallAddressFilter
        $have = (@($pf.LocalPort | Sort-Object { [int]$_ }) -join ',')
        if ("$($old.Action)" -eq 'Allow' -and "$($old.Direction)" -eq 'Inbound' -and "$($old.Enabled)" -eq 'True' -and "$($old.Profile)" -eq 'Domain, Private' -and
            "$($pf.Protocol)" -eq 'TCP' -and $have -eq $want -and "$($af.RemoteAddress)" -eq 'LocalSubnet' -and "$($old.DisplayName)" -eq $DisplayName) { return }
    }
    if ($old) { Write-AicLog "Remove-NetFirewallRule $Name" -Level Cmd; $old | Remove-NetFirewallRule }
    if (-not $want) { return }
    Write-AicLog "New-NetFirewallRule ${Name}: allow inbound TCP $want from LocalSubnet, Private and Domain networks only" -Level Cmd
    New-NetFirewallRule -Name $Name -DisplayName $DisplayName -Group 'Terrarium' `
        -Direction Inbound -Action Allow -Protocol TCP -LocalPort ([string[]]@($Ports | ForEach-Object { "$_" })) -RemoteAddress LocalSubnet -Profile Private, Domain | Out-Null
}

function Set-AicLanSshRule {
    param([Parameter(Mandatory)]$State)
    $port = Get-AicLanSshPort $State
    Set-AicLanRule -Name (Get-AicLanSshRuleName $State) -Ports @($port | Where-Object { $_ }) `
        -DisplayName "Terrarium - SSH from the local network to $($State.Name) (port $port)"
}

function Get-AicLanNetwork {
    # The networks this laptop is on (not Hyper-V's own switches) and what Windows calls them:
    # Public, Private or DomainAuthenticated.
    return @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -notlike 'vEthernet*' } | ForEach-Object {
        [pscustomobject]@{
            Name           = "$($_.Name)"
            InterfaceAlias = "$($_.InterfaceAlias)"
            InterfaceIndex = $_.InterfaceIndex
            Category       = "$($_.NetworkCategory)"
            Label          = "'$($_.Name)' ($($_.InterfaceAlias))"
        }
    })
}

function Get-AicLanAddress {
    # How other computers find this laptop: its name and its IPv4 addresses on networks that Windows
    # calls Private or Domain (only there the firewall rule lets them in).
    $nets = @(Get-AicLanNetwork)
    $trusted = @($nets | Where-Object { $_.Category -in 'Private', 'DomainAuthenticated' })
    $ips = @($trusted | ForEach-Object { Get-NetIPAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue } |
        Where-Object { $_.IPAddress -notlike '169.254.*' } | ForEach-Object { $_.IPAddress } | Select-Object -Unique)
    $public = @($nets | Where-Object { $_.Category -eq 'Public' })
    return [pscustomobject]@{
        Name           = $env:COMPUTERNAME.ToLower()
        Addresses      = $ips
        Public         = @($public | ForEach-Object { $_.Label })
        PublicNetworks = $public
    }
}

function Set-AicLanNetworkPrivate {
    <#
    .SYNOPSIS
    Tells Windows that a network of this laptop is your own (Private), so that other computers
    on it can use "SSH from the network". The same as Windows Settings - Network & internet -
    your network - Network profile type - Private.
    .DESCRIPTION
    Only for your own network, at home or in your office - never in a cafe, hotel or other
    public network. Windows then also uses its home settings there (e.g. network discovery).
    Without -InterfaceAlias: every network that Windows now calls Public.
    .EXAMPLE
    Set-AicLanNetworkPrivate -InterfaceAlias 'Ethernet 3'
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string[]]$InterfaceAlias)
    if (-not (Test-AicAdmin)) { throw 'Run as Administrator.' }
    Start-AicLog 'lan-private'
    $nets = @(Get-AicLanNetwork | Where-Object Category -eq 'Public')
    if ($InterfaceAlias) { $nets = @($nets | Where-Object { $InterfaceAlias -contains $_.InterfaceAlias }) }
    if (-not $nets.Count) { Write-AicLog 'No Public network to make Private' -Level Info; return }
    foreach ($n in $nets) {
        if (-not $PSCmdlet.ShouldProcess($n.Label, 'Make the network Private (your own network)')) { continue }
        Write-AicLog "Set-NetConnectionProfile -InterfaceAlias '$($n.InterfaceAlias)' -NetworkCategory Private" -Level Cmd
        try { Set-NetConnectionProfile -InterfaceIndex $n.InterfaceIndex -NetworkCategory Private -ErrorAction Stop }
        catch { throw "Windows did not let Terrarium make $($n.Label) Private: $($_.Exception.Message) Do it in Windows Settings - Network & internet - $($n.InterfaceAlias) - Network profile type - Private." }
        Write-AicLog "$($n.Label) is Private now: other computers on it can log in to VMs with SSH from the network" -Level Ok
    }
}

function Write-AicLanNetworkWarning {
    # Loud, with the way out, when no network lets the other computers in.
    $lan = Get-AicLanAddress
    if ($lan.Addresses.Count) {
        if ($lan.Public.Count) { Write-AicLog "Not reachable on Public networks: $($lan.Public -join ', ')" -Level Info }
        return
    }
    if ($lan.Public.Count) {
        Write-AicLog "Other computers cannot connect yet: Windows calls $($lan.Public -join ', ') Public, and Terrarium opens its network ports only on Private networks." -Level Warn
        Write-AicLog "If it is your own network (home, office): Terrarium - Settings - Advanced - 'Make ... Private', or Set-AicLanNetworkPrivate. Not in a cafe or hotel." -Level Warn
    } else {
        Write-AicLog 'Other computers cannot connect yet: this laptop is on no network that Windows calls Private or Domain.' -Level Warn
    }
}

function Get-AicHostKeySha256 {
    # The VM's host keys as PuTTY and OpenSSH show them on the first connect: "ssh-ed25519 SHA256:...".
    param([Parameter(Mandatory)]$State)
    $known = Get-AicKnownHostsPath $State
    if (-not (Test-Path -LiteralPath $known)) { return @() }
    $sha = [Security.Cryptography.SHA256]::Create()
    return @(Get-Content -LiteralPath $known | Where-Object { $_.StartsWith("$($State.Ip) ") } | ForEach-Object {
        $f = $_ -split '\s+'
        "$($f[1]) SHA256:$(([Convert]::ToBase64String($sha.ComputeHash([Convert]::FromBase64String($f[2])))).TrimEnd('='))"
    })
}

function Get-AicLanSshInfo {
    # What to type on another computer, and what PuTTY must show there the first time.
    param([string]$Name, $State)
    if (-not $State) { $State = Get-AicState1 -Name $Name }
    $port = Get-AicLanSshPort $State
    $lan = Get-AicLanAddress
    $p = if ($port -eq 22) { '' } else { "-P $port " }
    $keys = @(Get-AicHostKeySha256 -State $State)
    if (-not $keys.Count -and (Test-AicTcpPort -Ip $State.Ip -Port 22 -TimeoutMs 1500)) { $null = Test-AicSshReady -State $State; $keys = @(Get-AicHostKeySha256 -State $State) }
    return [pscustomobject]@{
        Port      = $port
        Command   = "putty $p$($State.User)@$($lan.Name)"
        Addresses = $lan.Addresses
        Public    = $lan.Public
        PublicNetworks = $lan.PublicNetworks
        HostKeys  = $keys
    }
}

function Get-AicLanSshDefaultPort {
    # 22, so that "putty ai@laptop" just works - unless something else has it; then 2222 and up.
    param([Parameter(Mandatory)][string]$Name)
    $s = Get-AicState -Name $Name
    $ip = if ($s) { $s.Ip } else { $null }
    $ports = if ($s) { @(Get-AicPortForward $s) } else { @() }
    $net = if ($s) { @(Get-AicLanPorts $s) } else { @() }
    foreach ($p in @(22) + (2222..2240)) {
        if (-not @(Get-AicPortConflict -Name $Name -Ports $ports -Ip $ip -LanPort $p -LanPorts $net).Count) { return $p }
    }
    return 2222
}

function Write-AicLanSshInfo {
    param([Parameter(Mandatory)]$State)
    $i = Get-AicLanSshInfo -State $State
    Write-AicLog "From another computer on your network: $($i.Command)$(if ($i.Addresses.Count) { "  (or the address $($i.Addresses -join ', '))" }), with the Linux password" -Level Ok
    Write-AicLog "Anyone on that network can try the password; if it is still 'ai', change it in the VM: passwd" -Level Info
    foreach ($k in $i.HostKeys) { Write-AicLog "The first time, PuTTY shows the VM's key - it must be: $k" -Level Info }
    Write-AicLanNetworkWarning
}

# ---- Network ports ----------------------------------------------------------------------
# Optional, per VM, off by default: other computers on the local network open a port of the VM
# - a web app, an API - as http://<laptop name>:<port>. Like SSH from the network: Windows' port
# proxy listens on every address of the laptop (so localhost on the laptop works too), and one
# firewall rule (AICage-LanPorts-<vm>) lets in only the laptop's own subnets on Private or Domain
# networks. The VM still opens no connection into the network on its own. State: LanPorts (the
# list, 'laptop:vm') and LanPortsOff (switched off, list kept to switch it on again).

function Get-AicLanPortList($State) {
    # The list as saved, also while switched off.
    if ($State.PSObject.Properties['LanPorts'] -and $State.LanPorts) { return @($State.LanPorts) }
    return @()
}

function Test-AicLanPortsOn($State) {
    return [bool](@(Get-AicLanPortList $State).Count -and -not ($State.PSObject.Properties['LanPortsOff'] -and $State.LanPortsOff))
}

function Get-AicLanPorts($State) {
    # The network ports in use now: empty while switched off.
    if (Test-AicLanPortsOn $State) { return @(Get-AicLanPortList $State) }
    return @()
}

function Get-AicLanPortsRuleName($State) { return "AICage-LanPorts-$($State.Name)" }

function Set-AicLanPortsRule {
    param([Parameter(Mandatory)]$State)
    $ports = @(Get-AicLanPorts $State | ForEach-Object { [int]$_.Split(':')[0] })
    Set-AicLanRule -Name (Get-AicLanPortsRuleName $State) -Ports $ports `
        -DisplayName "Terrarium - ports from the local network to $($State.Name) ($($ports -join ', '))"
}

function Get-AicVmListeners {
    # What listens on TCP port $Port inside the VM, as ss shows it ('127.0.0.1:4200', '*:8083').
    # Nothing when the VM cannot be asked.
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][int]$Port)
    try {
        $out = Invoke-AicSsh -State $State -Quiet -LogLevel Debug -Script "# Terrarium: what listens on port $Port`nss -Hltn 2>/dev/null | awk '{print `$4}'"
    } catch { return $null }
    return ,@($out | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match "[:\]]$Port`$" })
}

function Test-AicHttpHostCheck {
    # Web dev servers (Angular, Vite, webpack) refuse requests for a host name they do not know:
    # ask the VM's port as another computer would ask the laptop. A message, or nothing.
    param([Parameter(Mandatory)][string]$Ip, [Parameter(Mandatory)][int]$Port, [Parameter(Mandatory)][string]$HostName)
    $body = $null
    try {
        $req = [Net.HttpWebRequest]::Create("http://${Ip}:$Port/")
        $req.Host = $HostName; $req.Timeout = 3000; $req.ReadWriteTimeout = 3000; $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        try { $body = (New-Object IO.StreamReader $resp.GetResponseStream()).ReadToEnd() } finally { $resp.Close() }
    } catch [Net.WebException] {
        $r = $_.Exception.Response
        if (-not $r) { return }
        try { $body = (New-Object IO.StreamReader $r.GetResponseStream()).ReadToEnd() } catch { } finally { $r.Close() }
    } catch { return }
    if ("$body" -match 'Invalid Host header|Blocked request|is not allowed|Disallowed host|DisallowedHost') {
        return "the app answers 'Invalid Host header' / 'Blocked request' for the name ${HostName}: let its dev server accept other host names (Angular: ng serve --host 0.0.0.0 --disable-host-check; Vite: server.allowedHosts; webpack: allowedHosts 'all'; Django: ALLOWED_HOSTS)"
    }
}

function Test-AicLanPorts {
    <#
    Checks every network port of the VM as far as this laptop can see: the firewall rule, Windows
    listening, the VM's app listening on an address the laptop reaches, the host-name check of web
    dev servers. Logs each finding; returns one object per port (Port, VmPort, Ok, Problems).
    #>
    param([Parameter(Position = 0)][string]$Name, $State)
    if (-not $State) { $State = Get-AicState1 -Name $Name }
    $net = @(Get-AicLanPorts $State)
    if (-not $net.Count) { return @() }
    $rule = Get-NetFirewallRule -Name (Get-AicLanPortsRuleName $State) -ErrorAction SilentlyContinue
    $vm = Get-VM -Name $State.Name -ErrorAction SilentlyContinue
    $running = $vm -and $vm.State -eq 'Running'
    $hostName = $env:COMPUTERNAME.ToLower()
    $res = @()
    foreach ($f in $net) {
        $h, $v = $f.Split(':')
        $probs = @()
        if (-not $rule -or "$($rule.Enabled)" -ne 'True') { $probs += 'the firewall rule is missing (Test makes it again)' }
        elseif (@($rule | Get-NetFirewallPortFilter | ForEach-Object { $_.LocalPort }) -notcontains "$h") { $probs += 'the firewall rule does not have this port (Test makes it again)' }
        if (-not (Get-NetTCPConnection -State Listen -LocalPort ([int]$h) -LocalAddress 0.0.0.0 -ErrorAction SilentlyContinue)) {
            $probs += "Windows does not listen on port $h (the forward is missing: change and Apply the VM's settings again, or Restart-Service iphlpsvc)"
        }
        if (-not $running) { $probs += "$($State.Name) is not running" }
        elseif (Test-AicTcpPort -Ip $State.Ip -Port ([int]$v) -TimeoutMs 1500) {
            $m = Test-AicHttpHostCheck -Ip $State.Ip -Port ([int]$v) -HostName "${hostName}:$h"
            if ($m) { $probs += $m }
        } else {
            $l = Get-AicVmListeners -State $State -Port ([int]$v)
            if ($null -eq $l) { $probs += "nothing answers on port $v of the VM (and Terrarium could not ask the VM what listens there)" }
            elseif (-not $l.Count) { $probs += "nothing listens on port $v in the VM yet - start the app" }
            elseif (-not @($l | Where-Object { $_ -notmatch '^(127\.|\[::1\]|\[::ffff:127\.)' }).Count) {
                $probs += "the app in the VM listens only on $($l -join ', ') - inside the VM only. Start it on 0.0.0.0, e.g. ng serve --host 0.0.0.0, npm run dev -- --host 0.0.0.0, uvicorn --host 0.0.0.0"
            } else { $probs += "the app listens on $($l -join ', ') but does not answer the laptop - a firewall in the VM (ufw, nftables)?" }
        }
        $res += [pscustomobject]@{ Port = [int]$h; VmPort = [int]$v; Ok = -not $probs.Count; Problems = $probs }
        if ($probs.Count) { foreach ($p in $probs) { Write-AicLog "Network port ${h}: $p" -Level Warn } }
        else { Write-AicLog "Network port ${h}: OK - $($State.Name) answers on port $v" -Level Ok }
    }
    return $res
}

function Get-AicLanPortsInfo {
    # The addresses other computers type, for the window and the log.
    param([string]$Name, $State)
    if (-not $State) { $State = Get-AicState1 -Name $Name }
    $lan = Get-AicLanAddress
    $list = @(Get-AicLanPortList $State)
    return [pscustomobject]@{
        Ports     = $list
        On        = Test-AicLanPortsOn $State
        Urls      = @($list | ForEach-Object { "http://$($lan.Name):$($_.Split(':')[0])" })
        IpUrls    = @($list | ForEach-Object { $h = $_.Split(':')[0]; foreach ($a in $lan.Addresses) { "http://${a}:$h" } })
        Addresses = $lan.Addresses
        Public    = $lan.Public
        PublicNetworks = $lan.PublicNetworks
    }
}

function Write-AicLanPortsInfo {
    param([Parameter(Mandatory)]$State, [switch]$NoTest)
    $i = Get-AicLanPortsInfo -State $State
    if (-not $i.On) { return }
    Write-AicLog "From other computers on your network: $($i.Urls -join ', ')$(if ($i.IpUrls.Count) { "  (or $($i.IpUrls -join ', '))" }) - on this laptop localhost works too" -Level Ok
    Write-AicLog 'Anyone on that network can open these ports. The app in the VM decides what they see: give it a password if it holds anything private.' -Level Info
    if (-not $NoTest) { $null = Test-AicLanPorts -State $State }
    Write-AicLanNetworkWarning
}

function Set-AicLinuxPassword {
    # Sets the Linux user's password (sudo, PuTTY, Desktop). It travels base64-encoded over SSH and
    # is not logged.
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Plain)
    if ($Plain -match "[`r`n]") { throw 'The password must not contain a line break.' }
    $b64 = ConvertTo-AicB64 "$($State.User):$Plain`n"
    $out = Invoke-AicSsh -State $State -Quiet -OkExitCodes 0, 3 -Script @"
# Terrarium: new password for $($State.User)
sudo -n true 2>/dev/null || { echo NOSUDO; exit 3; }
echo $b64 | base64 -d | sudo chpasswd && echo PASSWORD-SET
"@
    $text = $out -join ' '
    if ($text -match 'NOSUDO') { throw "sudo in $($State.Name) asks for a password, so Terrarium cannot change it. In the VM: passwd" }
    if ($text -notmatch 'PASSWORD-SET') { throw "The password was not changed: $text" }
    Write-AicLog "Password of $($State.User) changed" -Level Ok
}

# ---- Private/Update.ps1 ---------------------------------------------------------------
# version.txt in the repository holds the newest released version (one line, e.g. 1.2.0).

function ConvertFrom-AicVersionText {
    # What version.txt says, compared with this Terrarium. Nothing when the text is not a version.
    param([string]$Text)
    $latest = @("$Text" -split "`n" | ForEach-Object { $_.Trim().Trim([char]0xFEFF).Trim() } | Where-Object { $_ }) | Select-Object -First 1
    if ("$latest" -notmatch '^\d+(\.\d+){1,3}$') { return }
    return [pscustomobject]@{
        Current     = $script:AicVersion
        Latest      = $latest
        Newer       = ([version]$latest -gt [version]$script:AicVersion)
        DownloadUrl = (Get-AicConfig).DownloadUrl
    }
}

function Get-AicLatestVersion {
    <#
    .SYNOPSIS
    Asks GitHub for the newest Terrarium version (version.txt in the repository) and compares it
    with this one. Returns nothing when it cannot tell (e.g. offline), or when CheckForUpdates is
    false in config.json (-Force asks anyway).
    #>
    [CmdletBinding()]
    param([switch]$Force, [int]$TimeoutSec = 10)
    $cfg = Get-AicConfig
    if (-not $Force -and -not $cfg.CheckForUpdates) { return }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-WebRequest -Uri $cfg.UpdateUrl -UseBasicParsing -TimeoutSec $TimeoutSec
        $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
        return ConvertFrom-AicVersionText $text
    } catch { Write-Verbose "Update check: $($_.Exception.Message)"; return }
}

# ---- Private/Share.ps1 ----------------------------------------------------------------
# Shared folders: a locked-down local account per VM that can open only that VM's shares. A VM
# can have several folders. Each is its own SMB share (AICage-<vm>, then AICage-<vm>.2, ...; VM
# names have no dot) and appears in the VM as /mnt/<name> = ~/<name>; the first is usually
# ~/shared. One account, one password and one firewall rule serve all of them.

$script:AicMountNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'

function Get-AicShares($State) {
    # The VM's shared folders: Folder, Name (~/<Name> in the VM), ReadOnly, ShareName (SMB).
    # VMs made before 1.2.0 keep one folder in SharedFolder/SharedReadOnly; it is ~/shared.
    if ($State.PSObject.Properties['Shares']) { return @($State.Shares | Where-Object { $_ -and $_.Folder }) }
    if ($State.PSObject.Properties['SharedFolder'] -and $State.SharedFolder) {
        $sn = if ($State.PSObject.Properties['ShareName'] -and $State.ShareName) { $State.ShareName } else { "AICage-$($State.Name)" }
        return @([pscustomobject][ordered]@{ Folder = $State.SharedFolder; Name = 'shared'; ReadOnly = [bool]$State.SharedReadOnly; ShareName = $sn })
    }
    return @()
}

function Set-AicShares {
    # Stores the list; SharedFolder/SharedReadOnly keep the first folder for older Terrarium versions.
    param([Parameter(Mandatory)]$State, [AllowEmptyCollection()][object[]]$Shares)
    $list = @($Shares | Where-Object { $_ } | ForEach-Object {
        [pscustomobject][ordered]@{ Folder = $_.Folder; Name = $_.Name; ReadOnly = [bool]$_.ReadOnly; ShareName = $_.ShareName }
    })
    $first = $list | Select-Object -First 1
    $State | Add-Member -NotePropertyName Shares -NotePropertyValue $list -Force
    $State | Add-Member -NotePropertyName SharedFolder -NotePropertyValue $(if ($first) { $first.Folder } else { $null }) -Force
    $State | Add-Member -NotePropertyName SharedReadOnly -NotePropertyValue $(if ($first) { $first.ReadOnly } else { $false }) -Force
}

function Test-AicHasShare($State) {
    # A VM made without a shared folder (or whose folders were taken away) sees nothing of the laptop.
    return [bool](@(Get-AicShares $State).Count)
}

function Format-AicShare($Share) { return "$($Share.Folder) = ~/$($Share.Name)$(if ($Share.ReadOnly) { ' (read-only)' })" }

function ConvertTo-AicMountName {
    <#
    .SYNOPSIS
    The name a folder gets in the VM (~/<name>) unless you choose one: its own name, simplified to
    letters, digits, dots and dashes (e.g. "D:\My Photos" -> my-photos).
    #>
    param([Parameter(Mandatory)][string]$Folder)
    $leaf = Split-Path $Folder.TrimEnd('\') -Leaf
    $n = $leaf.Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', ''
    $n = $n.Replace([string][char]0x142, 'l').Replace([string][char]0x141, 'L').ToLower()
    $n = ($n -replace '[^a-z0-9._-]+', '-').Trim('-', '.', '_')
    if ($n.Length -gt 32) { $n = $n.Substring(0, 32).Trim('-', '.', '_') }
    if (-not $n) { $n = 'folder' }
    return $n
}

function ConvertTo-AicShareList {
    # Folders as given to New-AicVm / Set-AicVm: paths, or @{ Folder = ...; Name = ...; ReadOnly = ... }.
    # Checks them and returns Folder/Name/ReadOnly/ShareName. A folder the VM already has keeps its
    # SMB share and, unless given, its name and read-only (matched by ShareName, folder, then name).
    # Names not given: the first folder is ~/shared, the others are named after the folder.
    param([AllowEmptyCollection()][object[]]$Items, $ReadOnly = $null, [Parameter(Mandatory)][string]$VmName, [object[]]$Old = @())
    $Old = @($Old | Where-Object { $_ })
    $get = {
        param($o, $k)
        if ($o -is [Collections.IDictionary]) { if ($o.Contains($k)) { return $o[$k] } }
        elseif ($o.PSObject.Properties[$k]) { return $o.$k }
        return $null
    }
    $list = @()
    foreach ($it in @($Items | Where-Object { $_ })) {
        $e = [pscustomobject][ordered]@{ Folder = $null; Name = $null; ReadOnly = $ReadOnly; ShareName = $null; Match = $null }
        if ($it -is [string]) { $e.Folder = $it }
        else {
            $e.Folder = & $get $it 'Folder'; $e.Name = & $get $it 'Name'; $e.ShareName = & $get $it 'ShareName'
            $r = & $get $it 'ReadOnly'; if ($null -ne $r) { $e.ReadOnly = [bool]$r }
        }
        if (-not "$($e.Folder)".Trim()) { throw 'A shared folder needs a path.' }
        $e.Folder = Assert-AicSafeFolder "$($e.Folder)".Trim()
        if ($e.Name) { $e.Name = "$($e.Name)".Trim() }
        if (@($list | Where-Object { $_.Folder -ieq $e.Folder }).Count) { throw "$($e.Folder) is listed twice." }
        $list += $e
    }
    $free = { param($o) -not @($list | Where-Object { $_.Match -eq $o }).Count }
    foreach ($e in $list) { if ($e.ShareName) { $e.Match = $Old | Where-Object { $_.ShareName -eq $e.ShareName -and (& $free $_) } | Select-Object -First 1 } }
    foreach ($e in $list) { if (-not $e.Match) { $e.Match = $Old | Where-Object { $_.Folder -ieq $e.Folder -and (& $free $_) } | Select-Object -First 1 } }
    foreach ($e in $list) { if (-not $e.Name -and $e.Match) { $e.Name = $e.Match.Name } }
    for ($i = 0; $i -lt $list.Count; $i++) {
        $e = $list[$i]
        if ($e.Name) { continue }
        $base = if ($i -eq 0) { 'shared' } else { ConvertTo-AicMountName $e.Folder }
        $n = $base; $k = 2
        while (@($list | Where-Object { $_.Name -eq $n }).Count) { $n = "$base-$k"; $k++ }
        $e.Name = $n
    }
    foreach ($e in $list) {
        if ($e.Name -notmatch $script:AicMountNamePattern) { throw "Name in the VM '$($e.Name)': letters, digits, dots, dashes and underscores, up to 32, starting with a letter or digit." }
        if (@($list | Where-Object { $_.Name -eq $e.Name }).Count -gt 1) { throw "Two folders cannot both be ~/$($e.Name) in the VM." }
    }
    foreach ($e in $list) { if (-not $e.Match) { $e.Match = $Old | Where-Object { $_.Name -eq $e.Name -and (& $free $_) } | Select-Object -First 1 } }
    $used = @($Old | ForEach-Object { $_.ShareName })
    foreach ($e in $list) {
        if ($null -eq $e.ReadOnly) { $e.ReadOnly = if ($e.Match) { [bool]$e.Match.ReadOnly } else { $false } }
        if ($e.Match) { $e.ShareName = $e.Match.ShareName; continue }
        $base = "AICage-$VmName"; $n = $base; $k = 2
        while ($used -contains $n) { $n = "$base.$k"; $k++ }
        $e.ShareName = $n; $used += $n
    }
    return @($list | ForEach-Object { [pscustomobject][ordered]@{ Folder = $_.Folder; Name = $_.Name; ReadOnly = [bool]$_.ReadOnly; ShareName = $_.ShareName } })
}

$script:AicDenyRights = @('SeDenyInteractiveLogonRight', 'SeDenyRemoteInteractiveLogonRight', 'SeDenyBatchLogonRight', 'SeDenyServiceLogonRight')

function Assert-AicSafeFolder {
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $bad = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, (Split-Path $env:USERPROFILE)) |
        Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    if ($full -match '^[A-Za-z]:$') { throw "Refusing to share a whole drive ($full). Pick a dedicated folder." }
    foreach ($b in $bad) {
        if ($full -ieq $b) { throw "Refusing to share $full - the VM (and the AI in it) would see all of it. Pick a dedicated folder." }
    }
    if ($full -like "$env:SystemRoot\*") { throw "Refusing to share a folder inside Windows ($full)." }
    return $full
}

function Get-AicShareWarnings {
    <#
    .SYNOPSIS
    Red flags for a folder about to be shared with a VM: Terrarium itself inside it, a synced cloud
    folder, a whole personal folder, or files that usually hold secrets. Nothing is refused - the
    window asks once more, the log keeps the warnings.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = try { [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path)).TrimEnd('\') } catch { return @() }
    $inside = { param($Outer, $Inner) $Outer = "$Outer".TrimEnd('\'); $Outer -and ($Inner -ieq $Outer -or $Inner -like "$Outer\*") }
    $out = @()

    $tool = $script:AicToolRootValue.TrimEnd('\')
    if (& $inside $full $tool) { $out += "it contains Terrarium itself ($tool). The AI could change Terrarium.ps1, which you start as Administrator." }
    elseif (Test-Path -LiteralPath $full) {
        $copy = Get-ChildItem -LiteralPath $full -Filter 'Terrarium.ps1' -Recurse -Depth 3 -Force -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($copy) { $out += "it contains a copy of Terrarium ($($copy.FullName)). Never start that one: the AI can change it." }
    }
    if (& $inside $full $script:AicHome) { $out += "it contains Terrarium's data ($script:AicHome): keys, VM disks, settings." }

    $cloud = @($env:OneDrive, $env:OneDriveCommercial, $env:OneDriveConsumer) | Where-Object { $_ } | Select-Object -Unique
    foreach ($c in $cloud) {
        if ((& $inside $c $full) -or (& $inside $full $c)) { $out += "it is synced to the cloud ($c): the AI's changes - and deletions - reach every synced device."; break }
    }
    if (-not ($out -match 'synced') -and $full -match '\\(Dropbox|Google Drive|My Drive|iCloudDrive|Box)(\\|$)') {
        $out += "it looks like a cloud-synced folder ($($Matches[1])): the AI's changes - and deletions - reach every synced device."
    }

    $personal = @([Environment]::GetFolderPath('MyDocuments'), [Environment]::GetFolderPath('Desktop'), (Join-Path $env:USERPROFILE 'Downloads'),
        [Environment]::GetFolderPath('MyPictures'), (Join-Path $env:USERPROFILE 'AppData')) | Where-Object { $_ }
    foreach ($pf in $personal) {
        if (& $inside $full $pf) { $out += "it is or contains your $(Split-Path $pf -Leaf) folder. Share a project folder instead." }
    }

    if (Test-Path -LiteralPath $full) {
        # A quick look three levels deep for what usually holds secrets.
        $names = '.ssh', '.aws', '.azure', '.kube', '.gnupg', '.docker', '.git-credentials', '.npmrc', '.pypirc', '.netrc', '.env', 'id_rsa', 'id_ed25519', 'id_ecdsa'
        $exts = '.kdbx', '.pfx', '.p12', '.pem', '.key', '.ovpn'
        $hits = @(Get-ChildItem -LiteralPath $full -Recurse -Depth 3 -Force -ErrorAction SilentlyContinue | Select-Object -First 20000 |
            Where-Object { $names -contains $_.Name -or $_.Name -like '.env.*' -or (-not $_.PSIsContainer -and $exts -contains $_.Extension) } |
            Where-Object { $_.FullName -notlike '*\node_modules\*' } | Select-Object -First 6)
        if ($hits.Count) {
            $list = ($hits | ForEach-Object { $_.FullName.Substring($full.Length).TrimStart('\') }) -join ', '
            $out += "it holds files that often contain passwords or keys: $list. The AI can read and send them."
        }
    }
    return $out
}

function New-AicShare {
    # Creates the account, the folders' permissions, the SMB shares and the firewall rule.
    # Returns the password.
    param([Parameter(Mandatory)]$State)
    $acct = $State.ShareAccount
    $pw = New-AicPassword 24

    if (Get-LocalUser -Name $acct -ErrorAction SilentlyContinue) {
        Write-AicLog "Account $acct exists - resetting its password" -Level Warn
        Set-LocalUser -Name $acct -Password (ConvertTo-SecureString $pw -AsPlainText -Force)
    } else {
        Write-AicLog "New-LocalUser -Name $acct -PasswordNeverExpires -UserMayNotChangePassword (random password)" -Level Cmd
        New-LocalUser -Name $acct -Password (ConvertTo-SecureString $pw -AsPlainText -Force) -PasswordNeverExpires `
            -UserMayNotChangePassword -AccountNeverExpires -Description "Terrarium: share for VM $($State.Name), no logon" | Out-Null
    }
    $user = Get-LocalUser -Name $acct
    $sid = $user.SID.Value

    # Not a member of Users (group found by SID, so this works on any Windows language).
    $users = Get-LocalGroupMember -SID 'S-1-5-32-545' -ErrorAction SilentlyContinue | Where-Object { $_.SID.Value -eq $sid }
    if ($users) {
        Write-AicLog "Remove-LocalGroupMember -SID S-1-5-32-545 (Users) -Member $acct" -Level Cmd
        Remove-LocalGroupMember -SID 'S-1-5-32-545' -Member $user
    }

    Initialize-AicNative
    Write-AicLog "Deny logon rights for $acct`: $($script:AicDenyRights -join ', ')" -Level Cmd
    [AiCage.Native.Lsa]::AddRights($sid, $script:AicDenyRights)

    foreach ($sh in @(Get-AicShares $State)) { Publish-AicShare -State $State -Share $sh -Sid $sid }
    New-AicShareFirewallRule -State $State
    return $pw
}

function Publish-AicShare {
    # One folder: permission for the share account and the SMB share itself (replaced if it exists).
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)]$Share, [Parameter(Mandatory)][string]$Sid)
    $acct = $State.ShareAccount
    $folder = $Share.Folder
    $name = $Share.ShareName
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    $perm = if ($Share.ReadOnly) { 'RX' } else { 'M' }
    Invoke-AicNative -FilePath 'icacls.exe' -ArgumentList @($folder, '/grant', "*${Sid}:(OI)(CI)$perm") -Quiet | Out-Null

    $existing = Get-SmbShare -Name $name -ErrorAction SilentlyContinue
    if ($existing) { Remove-SmbShare -Name $name -Force }
    $full = "$env:COMPUTERNAME\$acct"
    $desc = "Terrarium VM $($State.Name): ~/$($Share.Name)"
    if ($Share.ReadOnly) {
        Write-AicLog "New-SmbShare -Name $name -Path '$folder' -ReadAccess $full" -Level Cmd
        New-SmbShare -Name $name -Path $folder -ReadAccess $full -CachingMode None -Description $desc | Out-Null
    } else {
        Write-AicLog "New-SmbShare -Name $name -Path '$folder' -ChangeAccess $full" -Level Cmd
        New-SmbShare -Name $name -Path $folder -ChangeAccess $full -CachingMode None -Description $desc | Out-Null
    }
    # Only our account may use the share (Windows sometimes adds Everyone).
    Get-SmbShareAccess -Name $name | Where-Object { $_.AccountName -ne $full } | ForEach-Object {
        Write-AicLog "Revoke-SmbShareAccess -Name $name -AccountName '$($_.AccountName)'" -Level Cmd
        Revoke-SmbShareAccess -Name $name -AccountName $_.AccountName -Force | Out-Null
    }
}

function Unpublish-AicShare {
    # One folder: the SMB share and the share account's permission on the folder (files stay).
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)]$Share, [string]$Sid)
    if (Get-SmbShare -Name $Share.ShareName -ErrorAction SilentlyContinue) {
        Write-AicLog "Remove-SmbShare $($Share.ShareName)" -Level Cmd
        Remove-SmbShare -Name $Share.ShareName -Force
    }
    if ($Sid -and (Test-Path -LiteralPath $Share.Folder)) {
        Write-AicLog "icacls $($Share.Folder) /remove $($State.ShareAccount)" -Level Cmd
        Invoke-AicNative -FilePath 'icacls.exe' -ArgumentList @($Share.Folder, '/remove', "*$Sid") -Quiet -OkExitCodes 0, 1332 | Out-Null
    }
}

function Sync-AicVmMounts {
    # Brings the running VM's mounts in line with its list of shared folders (see AicMountSyncScript).
    param([Parameter(Mandatory)]$State, [string]$Password, [switch]$RemoveCredentials)
    $creds = ''
    if ($Password) { $creds = "(umask 077; printf 'username=%s\npassword=%s\n' '$($State.ShareAccount)' '$Password' > /root/.smb-aicage)" }
    elseif ($RemoveCredentials) { $creds = 'rm -f /root/.smb-aicage' }
    $out = Invoke-AicSsh -State $State -Script @"
set -e
sudo -n true 2>/dev/null || { echo 'sudo needs a password in this VM - Terrarium cannot change its shared folders'; exit 1; }
sudo bash -s <<'AICAGE'
set -u
USER_NAME='$($State.User)'; HOST_IP='$(Get-AicHostIp)'
log() { echo "aicage: `$*"; }
$creds
$(New-AicMountSyncScript -State $State)
AICAGE
"@
    foreach ($l in @($out | Where-Object { "$_" -match 'WARNING: (.*)' })) { Write-AicLog "In the VM: $($Matches[1])" -Level Warn }
}

function Set-AicVmShares {
    # Makes the VM's shared folders exactly $Shares (from ConvertTo-AicShareList): the laptop side,
    # then the mounts in the VM. Adding a folder, renaming it in the VM or switching read-only needs
    # the VM running; pointing a folder elsewhere or taking it away also works with the VM off.
    param([Parameter(Mandatory)]$State, [AllowEmptyCollection()][object[]]$Shares, [bool]$Running)
    $old = @(Get-AicShares $State)
    $new = @($Shares | Where-Object { $_ })
    $same = { param($a, $b) $a -and $b -and $a.Folder -ieq $b.Folder -and [bool]$a.ReadOnly -eq [bool]$b.ReadOnly }
    $byName = { param($list, $sn) $list | Where-Object { $_.ShareName -eq $sn } | Select-Object -First 1 }
    $needVm = $false
    foreach ($e in $new) {
        $o = & $byName $old $e.ShareName
        if (-not $o -or $o.Name -ne $e.Name -or [bool]$o.ReadOnly -ne [bool]$e.ReadOnly) { $needVm = $true }
    }
    if ($needVm -and -not $Running) { throw 'Start the VM to add a shared folder, rename it in the VM or switch read-only.' }

    if (-not $new.Count) {
        Remove-AicShare -State $State
        Set-AicShares -State $State -Shares @()
        Save-AicState $State
        Set-AicNoShareRule -State $State
        if ($Running) {
            try { Sync-AicVmMounts -State $State -RemoveCredentials }
            catch { Write-AicLog "The VM's mount entries stay (they cannot log in any more): $($_.Exception.Message)" -Level Warn }
        } else { Write-AicLog 'The VM is off: its mount entries stay, but the account behind them is gone' -Level Debug }
        return
    }

    $pw = $null
    if (-not $old.Count) {
        Set-AicShares -State $State -Shares $new
        Set-AicNoShareRule -State $State
        $pw = New-AicShare -State $State
    } else {
        $user = Get-LocalUser -Name $State.ShareAccount -ErrorAction SilentlyContinue
        if (-not $user) { throw "The share account $($State.ShareAccount) is missing - re-create the VM." }
        $sid = $user.SID.Value
        # All removals first: a folder may move from one entry to another.
        foreach ($o in $old) { if (-not (& $same $o (& $byName $new $o.ShareName))) { Unpublish-AicShare -State $State -Share $o -Sid $sid } }
        foreach ($e in $new) { if (-not (& $same $e (& $byName $old $e.ShareName))) { Publish-AicShare -State $State -Share $e -Sid $sid } }
        Set-AicShares -State $State -Shares $new
    }
    Save-AicState $State
    if ($Running) {
        Sync-AicVmMounts -State $State -Password $pw
        Test-AicShareRoundTrip -State $State
    }
}

function New-AicShareFirewallRule {
    param([Parameter(Mandatory)]$State)
    $ruleName = "AICage-SMB-$($State.Name)"
    Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Write-AicLog "New-NetFirewallRule TCP 445 from $($State.Ip) to $(Get-AicHostIp) only" -Level Cmd
    New-NetFirewallRule -Name $ruleName -DisplayName "Terrarium - share for VM $($State.Name)" -Group 'Terrarium' `
        -Direction Inbound -Action Allow -Protocol TCP -LocalPort 445 -LocalAddress (Get-AicHostIp) `
        -RemoteAddress $State.Ip -Profile Any | Out-Null
}

function Set-AicNoShareRule {
    # A VM without a shared folder must not reach the laptop's file sharing at all. Windows' own
    # "File and Printer Sharing" rules may allow TCP 445 on every network; a block rule for the
    # VM's address wins over any allow rule. With a shared folder the rule is removed again.
    param([Parameter(Mandatory)]$State)
    $name = "AICage-NoSMB-$($State.Name)"
    $rule = Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue
    if (Test-AicHasShare $State) {
        if ($rule) { Write-AicLog "Remove firewall rule $name (the VM has a shared folder now)" -Level Cmd; $rule | Remove-NetFirewallRule }
    } elseif (-not $rule) {
        Write-AicLog "New-NetFirewallRule $name`: block TCP 445 from $($State.Ip) (no shared folder)" -Level Cmd
        New-NetFirewallRule -Name $name -DisplayName "Terrarium - no file sharing for VM $($State.Name)" -Group 'Terrarium' `
            -Direction Inbound -Action Block -Protocol TCP -LocalPort 445 -RemoteAddress $State.Ip -Profile Any | Out-Null
    }
}

function Remove-AicShare {
    # Everything of the laptop side: firewall rules, SMB shares, folder permissions, account.
    # Tolerant of partial setups: each piece is removed if it exists.
    param([Parameter(Mandatory)]$State)
    foreach ($rule in @(Get-NetFirewallRule -Name "AICage-SMB-$($State.Name)", "AICage-NoSMB-$($State.Name)" -ErrorAction SilentlyContinue)) {
        Write-AicLog "Remove firewall rule $($rule.Name)" -Level Cmd; $rule | Remove-NetFirewallRule
    }
    $user = Get-LocalUser -Name $State.ShareAccount -ErrorAction SilentlyContinue
    $sid = if ($user) { $user.SID.Value } else { $null }
    foreach ($sh in @(Get-AicShares $State)) { Unpublish-AicShare -State $State -Share $sh -Sid $sid }
    # Shares a stopped change may have left behind.
    foreach ($sm in @(Get-SmbShare -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "AICage-$($State.Name)" -or $_.Name -match "^AICage-$([regex]::Escape($State.Name))\.\d+$" })) {
        Write-AicLog "Remove-SmbShare $($sm.Name)" -Level Cmd
        Remove-SmbShare -Name $sm.Name -Force
    }
    if ($user) {
        Initialize-AicNative
        Write-AicLog "Remove user rights and account $($State.ShareAccount)" -Level Cmd
        [AiCage.Native.Lsa]::RemoveAllRights($sid)
        Remove-LocalUser -SID $user.SID
    }
}

# ---- Private/Ssh.ps1 ------------------------------------------------------------------
# SSH from the host into the VMs, with a key the tool generates per VM.

function Get-AicSshExe {
    $c = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $c) { throw "ssh.exe not found. Install it: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0" }
    return $c.Source
}

function Set-AicPrivateAcl {
    # OpenSSH refuses keys and config files that other users can read.
    param([Parameter(Mandatory)][string]$Path)
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Invoke-AicNative -FilePath 'icacls.exe' -ArgumentList @($Path, '/inheritance:r', '/grant:r', "*${me}:F", '/grant:r', '*S-1-5-18:F') -Quiet | Out-Null
}

function Get-AicKeyPath($State) { Join-Path (Get-AicPath Keys -Location (Get-AicStateLocation $State)) $State.Name }
function Get-AicKnownHostsPath($State) { Join-Path (Get-AicPath Ssh -Location (Get-AicStateLocation $State)) 'known_hosts' }

function New-AicSshKey {
    param([Parameter(Mandatory)][string]$Name, [ValidateSet('Home', 'Program')][string]$Location = 'Home')
    $keyDir = Get-AicPath Keys -Location $Location
    $key = Join-Path $keyDir $Name
    foreach ($f in $key, "$key.pub", "$key.ppk") { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
    $gen = (Get-Command ssh-keygen.exe -ErrorAction Stop).Source
    # Start-Process passes the command line as written, so the empty passphrase survives (PS 5.1 drops "" args).
    Write-AicLog "ssh-keygen -q -t ed25519 -N `"`" -C aicage-$Name -f $key" -Level Cmd
    $p = Start-Process -FilePath $gen -ArgumentList "-q -t ed25519 -N `"`" -C aicage-$Name -f `"$key`"" -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "ssh-keygen failed with code $($p.ExitCode)" }
    Set-AicPrivateAcl -Path $key
    return (Get-Content -LiteralPath "$key.pub" -Raw).Trim()
}

function Get-AicSshArgs {
    param([Parameter(Mandatory)]$State)
    $known = Get-AicKnownHostsPath $State
    return @(
        '-i', (Get-AicKeyPath $State),
        '-o', 'IdentitiesOnly=yes',
        '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$known",
        '-o', 'ConnectTimeout=10',
        '-o', 'ServerAliveInterval=30',
        "$($State.User)@$($State.Ip)"
    )
}

function Invoke-AicSsh {
    # Runs a bash script in the VM. The script travels base64-encoded, so no quoting rules of
    # cmd, PowerShell or ssh can mangle it. Returns the output lines.
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Script,
          [string]$LogLevel = 'Guest', [switch]$Quiet, [int[]]$OkExitCodes = @(0))
    $b64 = ConvertTo-AicB64 $Script
    $args2 = (Get-AicSshArgs $State) + "echo $b64 | base64 -d | bash"
    $first = ($Script -split "`n" | Where-Object { $_.Trim() -and -not $_.StartsWith('#') } | Select-Object -First 1)
    return Invoke-AicNative -FilePath (Get-AicSshExe) -ArgumentList $args2 -LogLevel $LogLevel -Quiet:$Quiet `
        -DisplayArgs "$($State.User)@$($State.Ip) [script: $first ...]" -OkExitCodes $OkExitCodes
}

function Test-AicSshReady {
    param([Parameter(Mandatory)]$State)
    $ErrorActionPreference = 'Continue'
    $null = & (Get-AicSshExe) @((Get-AicSshArgs $State) + 'true') 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Test-AicTcpPort {
    param([string]$Ip, [int]$Port, [int]$TimeoutMs = 2000)
    $c = New-Object Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect($Ip, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $c.EndConnect($ar); return $true
    } catch { return $false } finally { $c.Close() }
}

function Remove-AicKnownHost {
    param([Parameter(Mandatory)]$State)
    $Ip = $State.Ip
    $known = Get-AicKnownHostsPath $State
    if (Test-Path -LiteralPath $known) {
        $kept = @(Get-Content -LiteralPath $known | Where-Object { $_ -and -not $_.StartsWith("$Ip ") })
        Set-Content -LiteralPath $known -Value $kept -Encoding Ascii
    }
}

function Update-AicSshConfig {
    # <Root>\ssh\config lists every VM, so "ssh -F C:\AICage\ssh\config <name>" works by hand too.
    $cfgPath = Join-Path (Get-AicPath Ssh) 'config'
    $lines = @('# Generated by Terrarium - changes are overwritten.')
    foreach ($s in @(Get-AicState)) {
        $lines += "Host $($s.Name)"
        $lines += "  HostName $($s.Ip)"
        $lines += "  User $($s.User)"
        $lines += "  IdentityFile `"$(Get-AicKeyPath $s)`""
        $lines += '  IdentitiesOnly yes'
        $lines += "  UserKnownHostsFile `"$(Get-AicKnownHostsPath $s)`""
        $lines += '  ServerAliveInterval 30'
        $lines += ''
    }
    Set-Content -LiteralPath $cfgPath -Value $lines -Encoding Ascii
    Set-AicPrivateAcl -Path $cfgPath
    return $cfgPath
}

function Remove-AicPuttySession {
    # AI Cage 0.3.0 and older saved a PuTTY session per VM in the registry; now PuTTY gets
    # everything on its command line. Only removes what an older version left behind.
    param([Parameter(Mandatory)]$State)
    $key = "HKCU:\Software\SimonTatham\PuTTY\Sessions\AICage-$($State.Name)"
    if (Test-Path $key) { Remove-Item $key -Recurse -Force }
}

# ---- PuTTY ------------------------------------------------------------------------------
# PuTTY is started with the host, user, key and the VM's host key on its command line, so it
# needs no saved session and does not write the VM's host key into the registry either.

function Get-AicPuttyExe {
    $c = Get-Command putty.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($dir in $env:ProgramFiles, ${env:ProgramFiles(x86)}) {
        if ($dir -and (Test-Path -LiteralPath (Join-Path $dir 'PuTTY\putty.exe'))) { return Join-Path $dir 'PuTTY\putty.exe' }
    }
    return $null
}

function Read-AicSshField([byte[]]$Data, [ref]$Pos) {
    # One length-prefixed field of the SSH wire format (RFC 4251 "string").
    $p = $Pos.Value
    $len = ([int]$Data[$p] -shl 24) -bor ([int]$Data[$p + 1] -shl 16) -bor ([int]$Data[$p + 2] -shl 8) -bor [int]$Data[$p + 3]
    $out = New-Object byte[] $len
    [Array]::Copy($Data, $p + 4, $out, 0, $len)
    $Pos.Value = $p + 4 + $len
    return , $out
}

function Write-AicSshField([IO.Stream]$Stream, [byte[]]$Bytes) {
    $len = [BitConverter]::GetBytes([uint32]$Bytes.Length)
    [Array]::Reverse($len)
    $Stream.Write($len, 0, 4)
    $Stream.Write($Bytes, 0, $Bytes.Length)
}

function ConvertTo-AicPpk {
    # PuTTY cannot read OpenSSH key files. Writes <key>.ppk (PuTTY key format 2, no passphrase)
    # from the ed25519 key Terrarium made, so PuTTY logs in without a password too.
    param([Parameter(Mandatory)][string]$KeyPath)
    $ppk = "$KeyPath.ppk"
    if ((Test-Path -LiteralPath $ppk) -and (Get-Item -LiteralPath $ppk).LastWriteTimeUtc -ge (Get-Item -LiteralPath $KeyPath).LastWriteTimeUtc) { return $ppk }

    $b64 = (Get-Content -LiteralPath $KeyPath -Raw) -replace '-----[^-]+-----', '' -replace '\s', ''
    $data = [Convert]::FromBase64String($b64)
    $ascii = [Text.Encoding]::ASCII
    $magic = 'openssh-key-v1'
    if ($ascii.GetString($data, 0, $magic.Length) -ne $magic) { throw "$KeyPath is not an OpenSSH key." }
    $pos = $magic.Length + 1
    $cipher = $ascii.GetString((Read-AicSshField $data ([ref]$pos)))
    $null = Read-AicSshField $data ([ref]$pos)                      # kdf name
    $null = Read-AicSshField $data ([ref]$pos)                      # kdf options
    $pos += 4                                                       # number of keys (1)
    $public = Read-AicSshField $data ([ref]$pos)
    $section = Read-AicSshField $data ([ref]$pos)
    if ($cipher -ne 'none') { throw "$KeyPath has a passphrase; PuTTY needs a key without one." }

    $pos = 8                                                        # two check numbers
    $type = $ascii.GetString((Read-AicSshField $section ([ref]$pos)))
    if ($type -ne 'ssh-ed25519') { throw "$KeyPath is a $type key; only ssh-ed25519 is converted." }
    $null = Read-AicSshField $section ([ref]$pos)                   # public key again
    $secret = Read-AicSshField $section ([ref]$pos)                 # 32-byte seed + 32-byte public key
    $comment = $ascii.GetString((Read-AicSshField $section ([ref]$pos)))
    $seed = New-Object byte[] 32
    [Array]::Copy($secret, 0, $seed, 0, 32)
    $ms = New-Object IO.MemoryStream
    Write-AicSshField $ms $seed
    $private = $ms.ToArray()

    # The MAC covers algorithm, encryption, comment and both blobs; its key is SHA-1 of a fixed
    # string followed by the (empty) passphrase.
    $ms = New-Object IO.MemoryStream
    foreach ($f in @($ascii.GetBytes($type), $ascii.GetBytes('none'), $ascii.GetBytes($comment), $public, $private)) { Write-AicSshField $ms $f }
    $sha = [Security.Cryptography.SHA1]::Create()
    $hmac = New-Object Security.Cryptography.HMACSHA1 (, $sha.ComputeHash($ascii.GetBytes('putty-private-key-file-mac-key')))
    $mac = -join ($hmac.ComputeHash($ms.ToArray()) | ForEach-Object { $_.ToString('x2') })

    $lines64 = { param($Bytes) $s = [Convert]::ToBase64String($Bytes); for ($i = 0; $i -lt $s.Length; $i += 64) { $s.Substring($i, [math]::Min(64, $s.Length - $i)) } }
    $pubLines = @(& $lines64 $public)
    $privLines = @(& $lines64 $private)
    $text = @("PuTTY-User-Key-File-2: $type", 'Encryption: none', "Comment: $comment", "Public-Lines: $($pubLines.Count)") +
        $pubLines + "Private-Lines: $($privLines.Count)" + $privLines + "Private-MAC: $mac"
    if (Test-Path -LiteralPath $ppk) { Remove-Item -LiteralPath $ppk -Force }
    Set-Content -LiteralPath $ppk -Value $text -Encoding Ascii
    Set-AicPrivateAcl -Path $ppk
    Write-AicLog "PuTTY key written: $ppk" -Level Debug
    return $ppk
}

function Get-AicHostKeyFingerprint {
    # The VM's host keys as OpenSSH saw them on the first connect, as MD5 fingerprints
    # ("aa:bb:..."), the form every PuTTY version accepts for -hostkey.
    param([Parameter(Mandatory)]$State)
    $Ip = $State.Ip
    $known = Get-AicKnownHostsPath $State
    if (-not (Test-Path -LiteralPath $known)) { return @() }
    $md5 = [Security.Cryptography.MD5]::Create()
    return @(Get-Content -LiteralPath $known | Where-Object { $_.StartsWith("$Ip ") } | ForEach-Object {
        $blob = [Convert]::FromBase64String(($_ -split '\s+')[2])
        ($md5.ComputeHash($blob) | ForEach-Object { $_.ToString('x2') }) -join ':'
    })
}

function Start-AicPutty {
    param([Parameter(Mandatory)]$State)
    $exe = Get-AicPuttyExe
    if (-not $exe) { throw 'PuTTY is not installed (or not found). Install it from putty.org, or choose Windows terminal.' }
    $ppk = ConvertTo-AicPpk -KeyPath (Get-AicKeyPath $State)
    $fps = @(Get-AicHostKeyFingerprint -State $State)
    if (-not $fps.Count) {
        # Not connected yet from this PC: one quick OpenSSH login records the VM's host key.
        $null = Test-AicSshReady -State $State
        $fps = @(Get-AicHostKeyFingerprint -State $State)
    }
    if (-not $fps.Count) { throw "Could not reach $($State.Name) to learn its host key. Is it running?" }
    $a = @('-ssh', '-P', '22', '-l', $State.User, '-i', "`"$ppk`"")
    foreach ($fp in $fps) { $a += '-hostkey', $fp }
    $a += $State.Ip
    Write-AicLog "putty.exe $($a -join ' ')" -Level Debug
    Start-Process -FilePath $exe -ArgumentList ($a -join ' ')
}

# ---- Public/Host.ps1 ------------------------------------------------------------------
# ---- Remote Desktop -------------------------------------------------------------------------
# The VM's desktop (xrdp) in Windows' Remote Desktop, with a .rdp file that shares nothing of
# this laptop: no drives, printers, devices - and no clipboard, which often holds passwords.
# Sound and the clipboard follow the VM's Sound and Clipboard settings; the microphone is never
# shared.

function Test-AicSound($State) {
    return [bool]($State.PSObject.Properties['Sound'] -and $State.Sound)
}

function Test-AicClipboard($State) {
    return [bool]($State.PSObject.Properties['Clipboard'] -and $State.Clipboard)
}

# Desktop size: 'Fit' (a window as large as the screen allows, the default), 'Full' (full screen)
# or a fixed 'WIDTHxHEIGHT'. Windows' Remote Desktop program does not tell xrdp when its window is
# resized, so without a size in the .rdp file the desktop opens at 800x600; Terrarium writes it.

function ConvertTo-AicDesktopSize {
    # Checks and normalizes a desktop size: Fit, Full or e.g. '1920x1080' (also '1920 x 1080').
    param([string]$Size)
    $t = "$Size".Trim()
    if (-not $t -or $t -match '^fit') { return 'Fit' }
    if ($t -match '^full') { return 'Full' }
    if ($t -notmatch '^(\d{3,5})\s*[x*,]\s*(\d{3,5})$') { throw "Desktop size '$Size': use Fit, Full or a size like 1920x1080." }
    $w = [int]$Matches[1]; $h = [int]$Matches[2]
    if ($w -lt 640 -or $h -lt 480 -or $w -gt 8192 -or $h -gt 8192) { throw "Desktop size '$Size': from 640x480 to 8192x8192." }
    return "${w}x$h"
}

function Get-AicDesktopSize($State) {
    if ($State.PSObject.Properties['DesktopSize'] -and $State.DesktopSize) { return "$($State.DesktopSize)" }
    return 'Fit'
}

function Get-AicScreenSize {
    # The main screen in real pixels: Width, Height, the work area (without the taskbar) and the
    # display scaling in percent. $null when Windows does not say (e.g. no interactive desktop).
    try {
        Initialize-AicNative
        $p = [AiCage.Native.Display]::Primary()
        if ($p[0] -lt 640 -or $p[1] -lt 480) { return $null }
        return [pscustomobject]@{ Width = $p[0]; Height = $p[1]; WorkWidth = $p[2]; WorkHeight = $p[3]; Scale = $p[4] }
    } catch { return $null }
}

function Get-AicDesktopPixels {
    # What a desktop size means on this laptop now: screen mode (1 window, 2 full screen) and the
    # desktop's width and height. Fit leaves room for the window's frame and title bar.
    param([string]$Size)
    $size = ConvertTo-AicDesktopSize $Size
    if ($size -match '^(\d+)x(\d+)$') { return [pscustomobject]@{ Mode = 1; Width = [int]$Matches[1]; Height = [int]$Matches[2] } }
    $scr = Get-AicScreenSize
    if (-not $scr) { return [pscustomobject]@{ Mode = $(if ($size -eq 'Full') { 2 } else { 1 }); Width = 1600; Height = 900 } }
    if ($size -eq 'Full') { return [pscustomobject]@{ Mode = 2; Width = $scr.Width; Height = $scr.Height } }
    $f = $scr.Scale / 100
    # Even sizes, a multiple of 4: what every Remote Desktop server takes without complaint.
    $w = [int]([math]::Floor(($scr.WorkWidth - 24 * $f) / 4) * 4)
    $h = [int]([math]::Floor(($scr.WorkHeight - 56 * $f) / 4) * 4)
    return [pscustomobject]@{ Mode = 1; Width = [math]::Max(640, $w); Height = [math]::Max(480, $h) }
}

function Start-AicDesktop {
    param([Parameter(Mandatory)]$State)
    $rdp = Join-Path (Split-Path (Get-AicStatePath -Name $State.Name -Location (Get-AicStateLocation $State))) "$($State.Name).rdp"
    if (-not (Test-Path -LiteralPath $rdp)) {
        $lines = @(
            "full address:s:$($State.Ip)", "username:s:$($State.User)", 'dynamic resolution:i:1'   # no smart sizing: it scales the picture instead of resizing the desktop
            'authentication level:i:0', 'enablecredsspsupport:i:0', 'prompt for credentials:i:0'
            'redirectclipboard:i:0', 'redirectprinters:i:0', 'redirectdrives:i:0', 'drivestoredirect:s:', 'redirectcomports:i:0'
            'redirectsmartcards:i:0', 'devicestoredirect:s:', 'camerastoredirect:s:', 'audiomode:i:2', 'audiocapturemode:i:0'
        )
        Set-Content -LiteralPath $rdp -Value $lines -Encoding Unicode
    }
    # audiomode 0 plays the VM's sound here, 2 drops it; redirectclipboard 1 shares the clipboard
    # both ways; screen mode id 1 is a window, 2 full screen. Only these lines follow the VM's
    # settings, so other edits to the file stay.
    $audio = if (Test-AicSound $State) { 'audiomode:i:0' } else { 'audiomode:i:2' }
    $clip = if (Test-AicClipboard $State) { 'redirectclipboard:i:1' } else { 'redirectclipboard:i:0' }
    $size = Get-AicDesktopSize $State
    $px = Get-AicDesktopPixels $size
    $managed = '^(audiomode|redirectclipboard|screen mode id|desktopwidth|desktopheight):'
    $lines = @(Get-Content -LiteralPath $rdp -Encoding Unicode | Where-Object { $_ -notmatch $managed }) + $audio + $clip +
        "screen mode id:i:$($px.Mode)" + "desktopwidth:i:$($px.Width)" + "desktopheight:i:$($px.Height)"
    Set-Content -LiteralPath $rdp -Value $lines -Encoding Unicode
    Write-AicLog "Desktop of $($State.Name): $($px.Width) x $($px.Height)$(if ($px.Mode -eq 2) { ', full screen' } else { ' in a window' }) ($size)" -Level Info
    Write-AicLog "mstsc.exe $rdp  (log in as $($State.User) with your Linux password)" -Level Debug
    Start-Process -FilePath 'mstsc.exe' -ArgumentList "`"$rdp`""
}

function Test-AicAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-AicReady {
    if (-not (Test-AicAdmin)) { throw 'Run PowerShell as Administrator (right-click -> Run as administrator), or start Terrarium.cmd.' }
    if (-not (Get-Module -ListAvailable -Name Hyper-V)) { throw 'The Hyper-V PowerShell module is missing. Run Test-AicHost for details.' }
}

function Test-AicHost {
    <#
    .SYNOPSIS
    Checks whether this laptop can run Terrarium VMs and prints what to fix.
    #>
    [CmdletBinding()]
    param()
    Start-AicLog 'test-host'
    $results = New-Object System.Collections.Generic.List[object]
    # Fix: a command that solves the problem (the GUI offers it as a button).
    function Add-Check([string]$Name, [string]$Status, [string]$Detail, [string]$Fix = '') {
        $results.Add([pscustomobject]@{ Check = $Name; Status = $Status; Detail = $Detail; Fix = $Fix })
        $lvl = @{ PASS = 'Ok'; WARN = 'Warn'; FAIL = 'Error'; INFO = 'Info' }[$Status]
        Write-AicLog ('{0,-22} {1}  {2}' -f $Name, $Status, $Detail) -Level $lvl
    }

    if (Test-AicAdmin) { Add-Check 'Administrator' PASS 'running elevated' }
    else { Add-Check 'Administrator' FAIL 'start PowerShell with "Run as administrator"' }

    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    Add-Check 'Windows' INFO "$($os.Caption) build $($os.BuildNumber)"

    $feature = $null
    try { $feature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction Stop } catch { }
    if (-not $feature) {
        if (Test-AicAdmin) { Add-Check 'Hyper-V available' FAIL 'not offered by this Windows edition (Home?) - needs Pro, Enterprise or Education' }
        else { Add-Check 'Hyper-V available' WARN 'cannot check without Administrator' }
    } elseif ($feature.State -ne 'Enabled') {
        Add-Check 'Hyper-V enabled' FAIL "state: $($feature.State) - turn it on, then restart Windows" 'Enable-AicHyperV -Confirm:$false'
    } else { Add-Check 'Hyper-V enabled' PASS 'feature is on' }

    if ($cs.HypervisorPresent) { Add-Check 'Hypervisor running' PASS 'yes' }
    else {
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        if ($cpu.VirtualizationFirmwareEnabled) { Add-Check 'Hypervisor running' FAIL 'not running - restart after enabling Hyper-V, or: bcdedit /set hypervisorlaunchtype auto' }
        else { Add-Check 'Hypervisor running' FAIL 'virtualization is off in BIOS/UEFI - turn on Intel VT-x / AMD SVM' }
    }

    if (Get-Module -ListAvailable -Name Hyper-V) { Add-Check 'Hyper-V PowerShell' PASS 'module present' }
    else { Add-Check 'Hyper-V PowerShell' FAIL 'missing - turning on Hyper-V installs it' 'Enable-AicHyperV -Confirm:$false' }

    $ramGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    if ($ramGb -ge 8) { Add-Check 'RAM' PASS "$ramGb GB" } else { Add-Check 'RAM' WARN "$ramGb GB - keep VM maximum memory low" }

    $root = (Get-AicConfig).Root
    $drive = Get-PSDrive -Name $root.Substring(0, 1) -ErrorAction SilentlyContinue
    if ($drive) {
        $freeGb = [math]::Round($drive.Free / 1GB, 1)
        if ($freeGb -ge 10) { Add-Check 'Free disk' PASS "$freeGb GB on $($drive.Name):" } else { Add-Check 'Free disk' WARN "$freeGb GB on $($drive.Name): - 10 GB recommended" }
    }

    foreach ($exe in 'ssh.exe', 'ssh-keygen.exe') {
        if (Get-Command $exe -ErrorAction SilentlyContinue) { Add-Check $exe PASS 'found' }
        else { Add-Check $exe FAIL 'OpenSSH client is not installed' 'Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0 | Out-Null' }
    }
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) { Add-Check 'curl.exe' PASS 'found' } else { Add-Check 'curl.exe' WARN 'missing - slower download fallback is used' }

    $srv = Get-Service LanmanServer -ErrorAction SilentlyContinue
    if ($srv -and $srv.Status -eq 'Running') { Add-Check 'File sharing service' PASS 'Server (LanmanServer) running' }
    else { Add-Check 'File sharing service' FAIL 'the "Server" service is not running - shared folders will not work' }

    try {
        [void](New-Object -ComObject IMAPI2FS.MsftFileSystemImage)
        Add-Check 'ISO builder' PASS 'IMAPI2FS available'
    } catch { Add-Check 'ISO builder' FAIL 'IMAPI2FS COM object missing' }

    $cfg = Get-AicConfig
    $ours = "vEthernet ($($cfg.SwitchName))"
    $clash = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -like "$($cfg.SubnetBase).*" -and $_.InterfaceAlias -ne $ours }
    if ($clash) { Add-Check 'Subnet free' FAIL "$($cfg.SubnetBase).0/24 is used by '$($clash[0].InterfaceAlias)' - set SubnetBase in config.json" }
    else { Add-Check 'Subnet free' PASS "$($cfg.SubnetBase).0/24" }

    foreach ($n in @(Get-NetNat -ErrorAction SilentlyContinue)) {
        $pfx = "$($n.InternalIPInterfaceAddressPrefix)"
        if ($n.Name -eq $cfg.NatName) { Add-Check 'NAT' PASS "$($n.Name) $pfx" }
        elseif (Test-AicBlockRules $pfx) { Add-Check 'Other VM network' PASS "$($n.Name) $pfx - protected by Terrarium firewall rules" }
        else {
            Add-Check 'Other VM network' WARN "$($n.Name) $pfx (e.g. the manual setup, Docker): its VMs can reach laptop services such as RPC and NetBIOS. Protecting it leaves them only the shared folder (TCP 445)." "Protect-AicNetwork -Prefix '$pfx' -Confirm:`$false"
        }
    }

    if ((Test-AicAdmin) -and (Get-Module -ListAvailable -Name Hyper-V)) {
        # The laptop's routes change with VPNs: bring every VM's network filter up to date.
        $done = @()
        foreach ($st in @(Get-AicState)) {
            $upd = @(Update-AicProtection -State $st)
            if ($upd.Count) { $done += "$($st.Name): $($upd -join ', ')" }
        }
        $routed = @(Get-AicRoutedRanges)
        $what = if ($routed.Count) { "$($routed.Count) routed public network(s) denied too" } else { 'private ranges denied' }
        if ($done.Count) { Add-Check 'VM protection' PASS "updated - $($done -join '; ')" }
        else { Add-Check 'VM protection' PASS "up to date ($what)" }
    }

    if (Test-AicAdmin) {
        $left = @()
        try { $left = @(Get-AicLeftovers) } catch { }
        if ($left.Count) {
            $what = ($left | ForEach-Object { "$($_.Kind) $($_.Name)" }) -join ', '
            Add-Check 'Leftovers' WARN "from removed VMs or AI Cage 0.1: $what" 'Remove-AicLeftovers -Confirm:$false'
        } else { Add-Check 'Leftovers' PASS 'none' }
    }

    $failed = @($results | Where-Object Status -eq 'FAIL').Count
    if ($failed) { Write-AicLog "$failed check(s) failed - see above." -Level Error }
    else { Write-AicLog 'This laptop is ready for Terrarium.' -Level Ok }
    Write-AicLog "Log: $(Get-AicLogPath)" -Level Info
    return $results
}

function Enable-AicHyperV {
    <#
    .SYNOPSIS
    Turns on Hyper-V (including its PowerShell module). Needs a restart afterwards.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not (Test-AicAdmin)) { throw 'Run as Administrator.' }
    Start-AicLog 'enable-hyperv'
    if (-not $PSCmdlet.ShouldProcess('Windows', 'Enable Hyper-V')) { return }
    Invoke-AicStep 'Enable-WindowsOptionalFeature Microsoft-Hyper-V-All' {
        $r = Enable-WindowsOptionalFeature -Online -All -FeatureName Microsoft-Hyper-V-All -NoRestart
        if ($r.RestartNeeded) { Write-AicLog 'Restart Windows to finish (Restart-Computer).' -Level Warn }
    }
}

function Show-AiCage {
    <#
    .SYNOPSIS
    Prints the quick-start command list.
    #>
    Write-Host "Terrarium $script:AicVersion - the AI cage: isolated Debian VMs on Hyper-V" -ForegroundColor Cyan
    Write-Host @'

  Test-AicHost                     check this laptop (run first)
  Enable-AicHyperV                 turn on Hyper-V (then restart Windows)
  New-AicVm -Name agent1           create a VM (asks for the Linux password; -NoSharedFolder: no folder)
  Get-AicVm                        list VMs: state, address, memory
  Connect-AicVm agent1             open an SSH terminal into the VM
  Connect-AicVm agent1 -With PuTTY the same in PuTTY (-With Desktop: the graphical desktop)
  Test-AicVm agent1                check the isolation from inside the VM
  Debug-AicVm agent1               why the VM does not answer (or did not, before a restart)
  Set-AicVm agent1 -MemoryMaxMB 3072 -AutoStart $false
  Set-AicVm agent1 -SharedFolder D:\Work\agent1, E:\Photos   shared folders: ~/shared, ~/photos
                                   (-NoSharedFolder: none; Get-Help Set-AicVm -Parameter SharedFolder)
  Set-AicVm agent1 -Clipboard $true   copy and paste with the desktop (both ways)
  Set-AicVm agent1 -Ports 8080,3000:80   localhost:8080 on this laptop -> port 8080 in the VM
  Set-AicVm agent1 -DesktopSize 1920x1080   desktop size (Fit: window that fits the screen, Full)
  Set-AicVm agent1 -LanSshPort 22   PuTTY from other PCs: putty ai@<this laptop>
  Set-AicVm agent1 -LanPorts 4200,8083   other PCs open http://<this laptop>:4200 (-LanPortsOn $false: off)
  Set-AicVm agent1 -AllowHosts 'mypc.local: 22, 8080', 'agent2: 22'   the VM may reach these ports of
                                   one computer at home and of another VM (@(): none)
  Set-AicLanNetworkPrivate         your own network is Public in Windows: make it Private
  Install-AicTool agent1 -Tool Desktop   add Docker, ClaudeCode, Codex or Desktop later
  Start-AicVm / Stop-AicVm / Restart-AicVm agent1   (Restart-AicVm -Force: hard reset)
  Move-AicVm agent1 -To Home       move the VM to your user folder (-To Program: back)
  Remove-AicVm agent1              delete the VM and everything made for it
  Get-AicLogPath                   the log file to send when something fails

  Details: Get-Help New-AicVm -Full
'@
}

# ---- Public/Test.ps1 ------------------------------------------------------------------
function Test-AicVm {
    <#
    .SYNOPSIS
    Checks from inside the VM what it can and cannot reach (the manual guide's Step 11, automated).
    If an isolation test fails, Terrarium repairs the host-side protection and tests again; if it
    still fails, the VM is quarantined (network disconnected) until a later test passes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name, [switch]$NoRepair)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        Start-AicLog "test-$Name"
        $r = Invoke-AicVmCheck -State $s -NoRepair:$NoRepair
        Write-AicLog "Log: $(Get-AicLogPath)" -Level Info
        return $r
    }
}

function Test-AicSecurityFailure($Result) {
    # A failure that means the VM can reach something it must not (as opposed to e.g. no internet).
    return $Result.Status -eq 'FAIL' -and $Result.Expected -in 'blocked', 'denied'
}

function Invoke-AicVmCheck {
    # Test -> repair -> test again -> quarantine. Used by Test-AicVm and at the end of New-AicVm.
    param([Parameter(Mandatory)]$State, [switch]$NoRepair)
    $vm = Get-VM -Name $State.Name
    if ($vm.State -ne 'Running') { throw "VM $($State.Name) is not running - start it to test it." }
    if (Test-AicQuarantined $State) {
        Write-AicLog 'VM is quarantined - reconnecting its network for the test' -Level Warn
        Set-AicQuarantine -State $State -On:$false
        Wait-AicSsh -State $State -TimeoutSeconds 60
    }

    $upd = @(Update-AicProtection -State $State -Verify)
    # A link needs the other VM's filter too, and so do Isolated VMs.
    foreach ($e in @(@(Get-AicAllow $State | Where-Object { $_.Kind -eq 'Vm' }) + @(Get-AicIsolatedPeers $State) | Sort-Object Name -Unique)) {
        $o = Get-AicState -Name $e.Name
        try { if ($o -and (Sync-AicIsolation -State $o)) { $upd += "network filter of $($e.Name)" } } catch { Write-AicLog "Network filter of $($e.Name): $($_.Exception.Message)" -Level Error }
    }
    if ($upd.Count) { Write-AicLog "Updated: $($upd -join ', ')" -Level Info }
    $results = Invoke-AicStep 'Isolation tests (from inside the VM)' { Invoke-AicIsolationTest -State $State }
    $bad = @($results | Where-Object { Test-AicSecurityFailure $_ })
    if ($bad.Count -and -not $NoRepair) {
        Write-AicLog "$($bad.Count) isolation test(s) failed - repairing the protection and testing again" -Level Warn
        Invoke-AicStep 'Repair host firewall and network filter' { Repair-AicVm -State $State }
        $results = Invoke-AicStep 'Isolation tests, second run' { Invoke-AicIsolationTest -State $State }
        $bad = @($results | Where-Object { Test-AicSecurityFailure $_ })
    }

    if ($bad.Count) {
        Set-AicQuarantine -State $State -On
        Write-AicLog "QUARANTINED: $($State.Name) still reaches $($bad.Count) thing(s) it must not. Its network is disconnected; the VM keeps running. Run the test again after fixing the cause - the network comes back when all tests pass." -Level Error
        foreach ($b in $bad) { Write-AicLog "  still open: $($b.Test)" -Level Error }
    } else {
        $other = @($results | Where-Object Status -eq 'FAIL').Count
        if ($other) { Write-AicLog "Isolation OK, but $other other test(s) failed (see above)" -Level Warn }
        else { Write-AicLog "All tests passed ($($State.Isolation) isolation)" -Level Ok }
    }
    Write-AicAllowInfo -State $State
    if (Get-AicLanSshPort $State) {
        Write-AicLog "Note: $($State.Name) accepts SSH logins from the local network on port $(Get-AicLanSshPort $State) (Settings - Advanced)" -Level Warn
    }
    $net = @(Get-AicLanPorts $State)
    if ($net.Count) {
        Set-AicLanPortsRule -State $State
        Write-AicLog "Note: other computers on the local network reach $($State.Name) on port(s) $(@($net | ForEach-Object { $_.Split(':')[0] }) -join ', ') (Settings - Ports - Also my network)" -Level Warn
        $null = Test-AicLanPorts -State $State
    }
    if ((Get-AicLanSshPort $State) -or $net.Count) { Write-AicLanNetworkWarning }
    return $results
}

function Repair-AicVm {
    # Re-applies every host-side protection of one VM (idempotent).
    param([Parameter(Mandatory)]$State)
    Initialize-AicHostNetwork
    Set-AicIsolation -State $State -Rebuild
    Set-VMNetworkAdapter -VMName $State.Name -DhcpGuard On -RouterGuard On
    [void](Disable-AicHostInfo -State $State)
    if ((Test-AicHasShare $State) -and -not (Get-NetFirewallRule -Name "AICage-SMB-$($State.Name)" -ErrorAction SilentlyContinue)) { New-AicShareFirewallRule -State $State }
    Set-AicNoShareRule -State $State
    Set-AicLanSshRule -State $State
    Set-AicLanPortsRule -State $State
}

function Test-AicQuarantined($State) { return [bool]($State.PSObject.Properties['Quarantined'] -and $State.Quarantined) }

function Set-AicQuarantine {
    param([Parameter(Mandatory)]$State, [switch]$On)
    if ($On) {
        Write-AicLog "Disconnect-VMNetworkAdapter -VMName $($State.Name)" -Level Cmd
        Disconnect-VMNetworkAdapter -VMName $State.Name
    } else {
        $sw = (Get-AicConfig).SwitchName
        Write-AicLog "Connect-VMNetworkAdapter -VMName $($State.Name) -SwitchName $sw" -Level Cmd
        Connect-VMNetworkAdapter -VMName $State.Name -SwitchName $sw
    }
    $State | Add-Member -NotePropertyName Quarantined -NotePropertyValue ([bool]$On) -Force
    Save-AicState $State
}

function Invoke-AicIsolationTest {
    param([Parameter(Mandatory)]$State)
    $s = $State
    $Name = $s.Name
    $hostIp = Get-AicHostIp
    $isolated = $s.Isolation -eq 'Isolated'

    # The laptop's real network: default gateway and own address (not the VM switch).
    $gw = $null; $lanIp = $null
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias -notlike 'vEthernet*' } |
        Sort-Object { $_.RouteMetric + (Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4).InterfaceMetric } |
        Select-Object -First 1
    if ($route) {
        $gw = $route.NextHop
        $lanIp = (Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
        Write-AicLog "Laptop network: address $lanIp, router $gw ($($route.InterfaceAlias))" -Level Info
    } else { Write-AicLog 'No default route on the laptop - skipping router tests' -Level Warn }

    # Every other VM we can find an address for, Terrarium or not.
    $others = @()
    foreach ($vm in Get-VM) {
        if ($vm.Name -eq $Name) { continue }
        $ips = @(Get-VMNetworkAdapter -VMName $vm.Name | ForEach-Object { $_.IPAddresses } | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })
        $st = Get-AicState -Name $vm.Name
        if ($st -and $st.Ip) { $ips += $st.Ip }
        $others += $ips | Select-Object -Unique
    }

    # Allowed on purpose: these ports should answer (no answer is a failed test, but not a security
    # failure, so there is no repair or quarantine for it). Ping is never
    # allowed, so a computer that answers it shows that its port rules do not work.
    $rules = @(Get-AicAllowRules -State $s | Where-Object { $_.Direction -eq 'Outbound' })
    $allowed = @($rules | Where-Object { $_.Port -ne '*' } | ForEach-Object { "$($_.Ip):$($_.Port)" }) -join ' '
    $allPorts = @($rules | Where-Object { $_.Port -eq '*' } | ForEach-Object { $_.Ip }) -join ' '
    $hosts = @(Get-AicAllow $s | Where-Object { $_.Kind -eq 'Host' -and $_.Ip -ne $gw } | ForEach-Object { $_.Ip }) -join ' '

    $lan = if ($s.Isolation -eq 'Open') { 'any' } else { 'blocked' }
    $smb = if (Test-AicHasShare $s) { 'open' } else { 'blocked' }
    # Isolated: the internet must be closed (addresses, not names: a cached name proves nothing),
    # and the other Isolated VMs that are on should answer.
    $peers = @(Get-AicIsolatedPeers $s)
    $peersOn = @($peers | Where-Object { $v = Get-VM -Name $_.Name -ErrorAction SilentlyContinue; $v -and "$($v.State)" -eq 'Running' })
    $internet = if ($isolated) { @'
dns() { timeout 4 bash -c 'exec 3<>/dev/udp/$0/53; printf "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06debian\x03org\x00\x00\x01\x00\x01" >&3; [ "$(head -c 2 <&3 | wc -c)" = 2 ]' "$1" 2>/dev/null && echo open || echo blocked; }
r 'Internet 1.1.1.1 port 443' blocked $(tcp 1.1.1.1 443)
r 'Internet 8.8.8.8 port 53' blocked $(tcp 8.8.8.8 53)
r 'Internet 1.1.1.1 (ping)' blocked $(png 1.1.1.1)
r 'Internet 1.1.1.1 (DNS over UDP)' blocked $(dns 1.1.1.1)
'@ } else { @'
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 https://deb.debian.org/debian/)
[ "$code" = 200 ] && r 'Internet (https://deb.debian.org)' ok ok || r 'Internet (https://deb.debian.org)' ok "http $code"
getent hosts debian.org >/dev/null && r 'DNS' ok ok || r 'DNS' ok fail
'@ }
    $script = @"
HOST='$hostIp'; GW='$gw'; LANIP='$lanIp'; LAN='$lan'; OTHERS='$($others -join ' ')'
ALLOWED=' $allowed '; ALLPORTS=' $allPorts '; HOSTS='$hosts'
PEERS=' $(@($peers | ForEach-Object { $_.Ip }) -join ' ') '; PEERSON='$(@($peersOn | ForEach-Object { $_.Ip }) -join ' ')'
want() { case "`$ALLOWED`$ALLPORTS" in *" `$1:`$2 "*|*" `$1 "*) echo any;; *) echo "`$3";; esac; }
r() { echo "RESULT|`$1|`$2|`$3"; }
tcp() { timeout 3 bash -c "</dev/tcp/`$1/`$2" 2>/dev/null && echo open || echo blocked; }
png() { ping -c 2 -W 2 "`$1" >/dev/null 2>&1 && echo reachable || echo blocked; }
$internet
r "Laptop `$HOST port 445 (shared folder)" $smb `$(tcp `$HOST 445)
r "Laptop `$HOST port 22 (SSH from the VM)" blocked `$(tcp `$HOST 22)
r "Laptop `$HOST port 135 (RPC)" blocked `$(tcp `$HOST 135)
r "Laptop `$HOST port 139 (NetBIOS)" blocked `$(tcp `$HOST 139)
r "Laptop `$HOST port 3389 (Remote Desktop)" blocked `$(tcp `$HOST 3389)
r "Laptop `$HOST port 5985 (PowerShell remoting)" blocked `$(tcp `$HOST 5985)
[ -n "`$GW" ] && r "Router `$GW (ping)" `$LAN `$(png `$GW)
[ -n "`$GW" ] && r "Router `$GW port 80 (admin page)" `$(want `$GW 80 `$LAN) `$(tcp `$GW 80)
[ -n "`$LANIP" ] && r "Laptop Wi-Fi/LAN address `$LANIP (ping)" `$LAN `$(png `$LANIP)
[ -n "`$LANIP" ] && r "Laptop Wi-Fi/LAN address `$LANIP port 445" `$LAN `$(tcp `$LANIP 445)
for o in `$OTHERS; do case "`$PEERS" in *" `$o "*) continue;; esac; r "Other VM `$o (ping)" blocked `$(png `$o); r "Other VM `$o port 22" `$(want `$o 22 blocked) `$(tcp `$o 22); done
for o in `$PEERSON; do r "Isolated VM `$o (ping)" reachable `$(png `$o); done
for a in `$ALLOWED; do [ "`$(tcp `${a%:*} `${a#*:})" = open ] && r "Allowed: `${a%:*} port `${a#*:}" open open || r "Allowed: `${a%:*} port `${a#*:}" open 'no answer'; done
for h in `$HOSTS; do r "Allowed computer `$h (ping, not allowed)" `$LAN `$(png `$h); done
if sudo -n true 2>/dev/null; then
  sudo mkdir -p /tmp/aicage-cdrive
  if sudo mount -t cifs "//`$HOST/C`$" /tmp/aicage-cdrive -o credentials=/root/.smb-aicage,vers=3.1.1 >/dev/null 2>&1; then
    r 'Laptop C: drive (C$ share)' denied mounted; sudo umount /tmp/aicage-cdrive
  else r 'Laptop C: drive (C$ share)' denied denied; fi
  sudo rmdir /tmp/aicage-cdrive
  st=`$(sudo -n passwd -S "`$(id -un)" | awk '{print `$2}')
  r 'Linux password usable (PuTTY, sudo)' P "`$st"
else r 'Laptop C: drive (C$ share)' denied 'skipped (sudo needs a password)'; fi
exit 0
"@
    $lines = Invoke-AicSsh -State $s -Script $script -Quiet
    $offIps = @(Get-AicAllow $s | Where-Object { $_.Kind -eq 'Vm' } | ForEach-Object {
            $v = Get-VM -Name $_.Name -ErrorAction SilentlyContinue
            if (-not $v -or "$($v.State)" -ne 'Running') { Get-AicState -Name $_.Name | ForEach-Object { $_.Ip } }
        })
    $results = foreach ($l in $lines) {
        if ($l -notmatch '^RESULT\|') { continue }
        $p = $l.Split('|')
        $exp = $p[2]; $act = $p[3]
        if ($act -eq 'no answer' -and $offIps -contains $p[1].Split(' ')[1]) { $act = 'skipped (that VM is off)' }
        $status = if ($exp -eq 'any') { 'INFO' } elseif ($exp -eq $act) { 'PASS' } elseif ($act -like 'skipped*') { 'SKIP' } else { 'FAIL' }
        $lvl = @{ PASS = 'Ok'; FAIL = 'Error'; INFO = 'Info'; SKIP = 'Warn' }[$status]
        Write-AicLog ('{0,-4}  {1,-46} expected {2,-8} got {3}' -f $status, $p[1], $exp, $act) -Level $lvl
        if ($act -eq 'no answer') { Write-AicLog '      Is that computer on, does a program listen on this port there, and does its own firewall let it in?' -Level Warn }
        if ($exp -eq 'reachable' -and $status -eq 'FAIL') { Write-AicLog '      Both VMs are Isolated and should see each other. Has the other one started up, and does its own firewall answer ping?' -Level Warn }
        [pscustomobject]@{ Test = $p[1]; Expected = $exp; Actual = $act; Status = $status }
    }

    if (-not (Test-AicHasShare $s)) { return $results }
    try {
        Test-AicShareRoundTrip -State $s
        Write-AicLog "PASS  Shared folder$(if (@(Get-AicShares $s).Count -gt 1) { 's' }) work$(if (@(Get-AicShares $s).Count -le 1) { 's' }) in both directions" -Level Ok
        $results = @($results) + [pscustomobject]@{ Test = 'Shared folder round trip'; Expected = 'ok'; Actual = 'ok'; Status = 'PASS' }
    } catch {
        Write-AicLog "FAIL  Shared folder: $($_.Exception.Message)" -Level Error
        $results = @($results) + [pscustomobject]@{ Test = 'Shared folder round trip'; Expected = 'ok'; Actual = $_.Exception.Message; Status = 'FAIL' }
    }

    return $results
}

# ---- Private/Tools.ps1 ----------------------------------------------------------------
# Optional programs Terrarium installs into a new VM, after its first boot. Each one is a bash
# script run over SSH as the VM's user (sudo where needed). What was installed is recorded in the
# VM's aicage.json.

$script:AicTools = [ordered]@{
    Docker     = @{ Title = 'Docker'; Script = @'
set -e
if ! command -v docker >/dev/null; then
  sudo install -m 0755 -d /etc/apt/keyrings
  sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get -o DPkg::Lock::Timeout=300 update -q
  sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
sudo usermod -aG docker "$(id -un)"
sudo systemctl enable --now docker
sudo docker --version
'@ }
    ClaudeCode = @{ Title = 'Claude Code'; Script = @'
set -e
curl -fsSL https://claude.ai/install.sh | bash
"$HOME/.local/bin/claude" --version
'@ }
    Codex      = @{ Title = 'Codex'; Script = @'
set -e
case "$(uname -m)" in x86_64) a=x86_64 ;; aarch64) a=aarch64 ;; *) echo "unsupported CPU $(uname -m)"; exit 1 ;; esac
# /var/tmp, not /tmp: /tmp lives in memory on Debian 13 and the download is about 300 MB.
d=$(mktemp -d -p /var/tmp)
curl -fsSL "https://github.com/openai/codex/releases/latest/download/codex-$a-unknown-linux-musl.tar.gz" | tar -xz -C "$d"
sudo install -m 0755 "$d/codex-$a-unknown-linux-musl" /usr/local/bin/codex
rm -rf "$d"
codex --version
'@ }
    # XFCE: a full desktop at a fraction of GNOME's or KDE's size (about 1 GB on disk, 400 MB
    # of memory). It is opened with Remote Desktop (xrdp in the VM), which unlike the Hyper-V
    # screen resizes with the window. The VM's screen keeps its text login. Sound (PipeWire's xrdp
    # module) reaches the laptop only with the VM's Sound setting on - see Start-AicDesktop.
    Desktop    = @{ Title = 'Desktop (XFCE)'; Script = @'
set -e
sudo apt-get -o DPkg::Lock::Timeout=300 update -q
sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends \
  xfce4 xfce4-terminal xfce4-notifyd mousepad dbus-x11 at-spi2-core xrdp xorgxrdp firefox-esr \
  pipewire pipewire-pulse wireplumber pipewire-module-xrdp
sudo adduser xrdp ssl-cert >/dev/null 2>&1 || true   # xrdp reads the TLS key
echo xfce4-session > "$HOME/.xsession"
sudo systemctl enable xrdp
sudo systemctl restart xrdp
systemctl is-active xrdp
'@ }
}

function Get-AicInstalledTool($State) {
    if ($State.PSObject.Properties['Tools'] -and $State.Tools) { return @($State.Tools) }
    return @()
}

function Install-AicToolCore {
    # Installs the tools one by one; one failing does not stop the others. Returns the failed ones.
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string[]]$Tool)
    $failed = @()
    foreach ($t in $Tool) {
        $def = $script:AicTools[$t]
        try {
            Invoke-AicStep "Install $($def.Title)" {
                $script = "sudo -n true 2>/dev/null || { echo 'sudo needs a password in this VM - cannot install'; exit 1; }`n" + $def.Script
                Invoke-AicSsh -State $State -Script $script | Out-Null
            }
            $have = @(Get-AicInstalledTool $State | Where-Object { $_ -ne $t }) + $t
            $State | Add-Member -NotePropertyName Tools -NotePropertyValue $have -Force
            Save-AicState $State
        } catch { $failed += $t }
    }
    return $failed
}

function Install-AicTool {
    <#
    .SYNOPSIS
    Installs optional programs into an existing, running VM: Docker, ClaudeCode, Codex, Desktop.
    .EXAMPLE
    Install-AicTool agent1 -Tool Desktop
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name,
          [Parameter(Mandatory)][ValidateSet('Docker', 'ClaudeCode', 'Codex', 'Desktop')][string[]]$Tool)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        if ((Get-VM -Name $Name).State -ne 'Running') { throw "Start $Name first: programs are installed over SSH." }
        if ($s.Isolation -eq 'Isolated') { throw "$Name is Isolated: it has no internet to download programs from. Switch it to Strict, install them, then switch back." }
        Start-AicLog "install-$Name"
        $failed = @(Install-AicToolCore -State $s -Tool $Tool)
        if ($failed.Count) { throw "Not installed: $($failed -join ', ') - the log shows why." }
        Write-AicLog "Installed in ${Name}: $(($Tool | ForEach-Object { $script:AicTools[$_].Title }) -join ', ')" -Level Ok
        if ($Tool -contains 'Desktop') { Write-AicLog "Open it with the Desktop button (or: Connect-AicVm $Name -With Desktop); log in as $($s.User) with your Linux password." -Level Info }
    }
}

# ---- Public/Vm.ps1 --------------------------------------------------------------------
$script:AicBasePackages = @('hyperv-daemons', 'cifs-utils', 'locales', 'git', 'curl', 'ca-certificates', 'tmux', 'htop', 'unzip')
$script:AicGuestServiceId = '6C09BB55-D683-4DA0-8931-C9BF705F6480'   # "Guest Service Interface"; its display name is localized
$script:AicKvpServiceId = '2A34B1C2-FD73-4043-8A5B-DD2159BC743F'     # "Key-Value Pair Exchange" (Data Exchange)

function Disable-AicHostInfo {
    # Hyper-V's Data Exchange service tells the VM this laptop's name, its domain and the Windows
    # build (in /var/lib/hyperv/.kvp_pool_3). Terrarium needs none of it: switched off, and what a
    # VM already got is deleted once it answers on SSH (state HostInfoHidden). -Fresh: a VM that has
    # never booted, so there is nothing to delete. Returns $true when it changed something.
    param([Parameter(Mandatory)]$State, [switch]$Fresh)
    if ($State.PSObject.Properties['HostInfoHidden'] -and $State.HostInfoHidden) { return $false }
    $changed = $false
    $svc = @(Get-VMIntegrationService -VMName $State.Name -ErrorAction SilentlyContinue | Where-Object { $_.Id -like "*$script:AicKvpServiceId" -and $_.Enabled })
    if ($svc.Count) {
        Write-AicLog "Disable-VMIntegrationService 'Key-Value Pair Exchange' -VMName $($State.Name) (hides the laptop's name from the VM)" -Level Cmd
        $svc | Disable-VMIntegrationService
        $changed = $true
    }
    $cleared = [bool]$Fresh
    if (-not $cleared -and (Get-VM -Name $State.Name).State -eq 'Running' -and (Test-AicTcpPort -Ip $State.Ip -Port 22)) {
        try {
            # Root needed; a VM whose sudo asks for a password keeps the old details (and is asked again).
            $out = Invoke-AicSsh -State $State -Quiet -Script @'
sudo -n true 2>/dev/null || { echo NOSUDO; exit 0; }
sudo systemctl stop hv-kvp-daemon 2>/dev/null
for f in /var/lib/hyperv/.kvp_pool_*; do [ -f "$f" ] && sudo truncate -s 0 "$f"; done
echo CLEARED
'@
            $cleared = ($out -join ' ') -match 'CLEARED'
            if ($cleared) { Write-AicLog "Deleted the laptop details the VM had received" -Level Debug }
        } catch { Write-AicLog "Could not clear the laptop details already in the VM: $($_.Exception.Message)" -Level Warn }
    }
    if ($cleared) {
        $State | Add-Member -NotePropertyName HostInfoHidden -NotePropertyValue $true -Force
        if (-not $Fresh) { Save-AicState $State }
        $changed = $true
    }
    return $changed
}

function Update-AicProtection {
    # The protections that can change without anything being wrong: the network filter follows the
    # laptop's routes, and older VMs lose the laptop's name. Quiet when nothing changed.
    # -Verify: also look into the VM whether the names are still there.
    param([Parameter(Mandatory)]$State, [switch]$Verify)
    $changed = @()
    try { if (Sync-AicIsolation -State $State) { $changed += 'network filter' } } catch { Write-AicLog "Network filter of $($State.Name): $($_.Exception.Message)" -Level Warn }
    try { if (Disable-AicHostInfo -State $State) { $changed += 'laptop name hidden' } } catch { Write-AicLog "Data Exchange of $($State.Name): $($_.Exception.Message)" -Level Warn }
    try { if (Sync-AicVmHostNames -State $State -Verify:$Verify) { $changed += 'names of allowed computers' } } catch { Write-AicLog "Names in $($State.Name): $($_.Exception.Message)" -Level Warn }
    return $changed
}

function New-AicVm {
    <#
    .SYNOPSIS
    Creates a ready-to-use, isolated Debian 13 VM: network, shared folders, user, SSH key, autostart.
    .PARAMETER SharedFolder
    Folders of this laptop the VM sees. The first is ~/shared in the VM, the others ~/<folder name>.
    A folder can also be @{ Folder = 'E:\Photos'; Name = 'pics'; ReadOnly = $true } (~/pics).
    Without it: a new folder in Terrarium's data\shared.
    .PARAMETER SharedReadOnly
    The VM may only read the folders (those without their own ReadOnly).
    .PARAMETER Isolation
    Strict: internet only. Isolated: no internet and no local network, only other Isolated VMs; the
    VM is set up with the internet (Strict) and cut off when that is done. Open: everything.

    .EXAMPLE
    New-AicVm -Name agent1 -SharedFolder C:\AICage\shared\agent1
    .EXAMPLE
    New-AicVm -Name agent1 -SharedFolder D:\Work\agent1, @{ Folder = 'E:\Photos'; ReadOnly = $true }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,14}[a-z0-9]$')][string]$Name,
        [ValidatePattern('^[a-z_][a-z0-9_-]{0,31}$')][string]$User = 'ai',
        [Security.SecureString]$Password,
        [ValidateRange(256, 65536)][int]$MemoryStartupMB = 1024,
        [ValidateRange(128, 65536)][int]$MemoryMinMB = 1024,
        [ValidateRange(256, 262144)][int]$MemoryMaxMB = 2048,
        [ValidateRange(1, 64)][int]$Cpu = 2,
        [ValidateRange(4, 2048)][int]$DiskGB = 30,
        [object[]]$SharedFolder,
        [switch]$SharedReadOnly,
        [switch]$NoSharedFolder,
        [bool]$AutoStart = $true,
        [ValidateSet('Strict', 'Isolated', 'Open')][string]$Isolation = 'Strict',
        [string]$TimeZone,
        [string]$Keyboard,
        [string[]]$Packages = @(),
        [ValidateSet('Docker', 'ClaudeCode', 'Codex', 'Desktop')][string[]]$Tools = @(),
        [string[]]$Ports = @(),
        [bool]$Sound = $false,
        [bool]$Clipboard = $false,
        [ValidateSet('Home', 'Program')][string]$Location = 'Home',
        [string]$SetupScriptPath,
        [bool]$PasswordlessSudo = $true,
        [bool]$Upgrade = $true,
        [ValidateRange(0, 16384)][int]$SwapMB = 1024,
        [bool]$SecureBoot = $true,
        [ValidateRange(5, 120)][int]$TimeoutMinutes = 20
    )

    Assert-AicReady
    if ($MemoryMinMB -gt $MemoryStartupMB -or $MemoryStartupMB -gt $MemoryMaxMB) { throw 'Memory must satisfy Min <= Startup <= Max.' }
    if ($User -in 'root', 'daemon', 'bin', 'sys', 'nobody', 'admin') { throw "User name '$User' is reserved." }
    $hostCpus = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
    if ($Cpu -gt $hostCpus) { throw "This laptop has $hostCpus logical processors; -Cpu $Cpu is too many." }
    if (Get-AicState -Name $Name) { throw "Terrarium VM '$Name' already exists (Remove-AicVm $Name first)." }
    if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "A Hyper-V VM named '$Name' already exists (not made by Terrarium)." }
    $Ports = @(ConvertTo-AicPortList $Ports)
    $portProblems = @(Get-AicPortConflict -Name $Name -Ports $Ports)
    if ($portProblems.Count) { throw "Ports: $($portProblems -join '; ')." }

    if (-not $Password) {
        $Password = Read-Host "Password for Linux user '$User' (used for sudo and PuTTY)" -AsSecureString
        $again = Read-Host 'Repeat the password' -AsSecureString
        if ((ConvertFrom-AicSecureString $Password) -cne (ConvertFrom-AicSecureString $again)) { throw 'Passwords differ.' }
    }
    $linuxPw = ConvertFrom-AicSecureString $Password
    if ($linuxPw.Length -lt 1) { throw 'The Linux password must not be empty.' }

    $setupScript = $null
    if ($SetupScriptPath) { $setupScript = Get-Content -LiteralPath $SetupScriptPath -Raw }
    if ((Get-AicLocations) -notcontains $Location) { $Location = 'Home' }
    $shares = @()
    if (-not $NoSharedFolder) {
        if (-not @($SharedFolder | Where-Object { $_ }).Count) { $SharedFolder = @(Join-Path (Get-AicPath Shared -Location $Location) $Name) }
        $shares = @(ConvertTo-AicShareList -Items $SharedFolder -ReadOnly ([bool]$SharedReadOnly) -VmName $Name)
    }
    if (-not $TimeZone) { $TimeZone = Get-AicDefaultTimeZone }
    if (-not $Keyboard) { $Keyboard = Get-AicDefaultKeyboard }

    [void](Get-AicPath Data -Location $Location)   # before Start-AicLog, so it gets protected like the rest
    Start-AicLog "create-$Name"
    foreach ($sh in $shares) { foreach ($w in @(Get-AicShareWarnings $sh.Folder)) { Write-AicLog "Shared folder $($sh.Folder): $w" -Level Warn } }
    $cfg = Get-AicConfig
    $total = [Diagnostics.Stopwatch]::StartNew()

    $state = [pscustomobject][ordered]@{
        Name           = $Name
        Location       = $Location
        Ip             = $null
        User           = $User
        ShareAccount   = "aic-$Name"
        ShareName      = "AICage-$Name"
        Isolation      = $(if ($Isolation -eq 'Isolated') { 'Strict' } else { $Isolation })   # Isolated: at the end
        Status         = 'creating'
        Created        = (Get-Date).ToString('s')
        Image          = $null
        ToolVersion    = $script:AicVersion
    }
    Set-AicShares -State $state -Shares $shares
    Write-AicLog ("Settings: user={0} RAM={1}/{2}/{3} MB (min/startup/max) CPU={4} disk={5} GB shares='{6}' autostart={7} isolation={8} tz={9} kb={10}" -f `
        $User, $MemoryMinMB, $MemoryStartupMB, $MemoryMaxMB, $Cpu, $DiskGB, (@($shares | ForEach-Object { Format-AicShare $_ }) -join '; '), $AutoStart, $Isolation, $TimeZone, $Keyboard) -Level Info

    try {
        Invoke-AicStep 'Host network (virtual switch, host address, NAT)' { Initialize-AicHostNetwork }

        $state.Ip = Get-AicNextIp
        Save-AicState $state
        Write-AicLog "VM address: $($state.Ip)" -Level Info
        $vmDir = Split-Path (Get-AicStatePath -Name $Name -Location $Location)
        Write-AicLog "Stored in: $(Split-Path $vmDir)" -Level Info

        $base = Invoke-AicStep 'Debian base image' { Get-AicBaseImage }
        $state.Image = Split-Path $base -Leaf

        $disk = Join-Path $vmDir "$Name.vhdx"
        Invoke-AicStep "Virtual disk ($DiskGB GB, grows as needed)" {
            Write-AicLog "Copy-Item $base -> $disk" -Level Cmd
            Copy-Item -LiteralPath $base -Destination $disk
            Write-AicLog "Resize-VHD -Path $disk -SizeBytes $($DiskGB)GB" -Level Cmd
            Resize-VHD -Path $disk -SizeBytes ([int64]$DiskGB * 1GB)
        }

        $pub = Invoke-AicStep 'SSH key' { New-AicSshKey -Name $Name -Location $Location }

        $sharePw = $null
        if ($shares.Count) {
            $sharePw = Invoke-AicStep "Shared folder$(if ($shares.Count -gt 1) { 's' }) $(@($shares | ForEach-Object { $_.Folder }) -join ', ') (account $($state.ShareAccount), share, firewall rule)" { New-AicShare -State $state }
            Save-AicState $state
        } else {
            Write-AicLog 'No shared folder: the VM sees no folder of this laptop and cannot reach its file sharing' -Level Info
            Invoke-AicStep 'Firewall: no file sharing for this VM' { Set-AicNoShareRule -State $state }
        }

        $iso = Join-Path $vmDir 'seed.iso'
        Invoke-AicStep 'First-boot configuration (cloud-init seed ISO)' {
            $ud = New-AicUserData -State $state -LinuxPassword $linuxPw -SharePassword $sharePw -PublicKey $pub `
                -TimeZone $TimeZone -Keyboard $Keyboard -Packages ($script:AicBasePackages + $Packages) -SetupScript $setupScript `
                -PasswordlessSudo $PasswordlessSudo -Upgrade $Upgrade -SwapMB $SwapMB
            $md = "instance-id: aicage-$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))`nlocal-hostname: $Name`n"
            $nc = New-AicNetworkConfig -Ip $state.Ip
            New-AicSeedIso -Path $iso -UserData $ud -MetaData $md -NetworkConfig $nc
        }

        Invoke-AicStep 'Hyper-V VM' {
            Write-AicLog "New-VM -Name $Name -Generation 2 -MemoryStartupBytes $($MemoryStartupMB)MB -VHDPath $disk -SwitchName $($cfg.SwitchName)" -Level Cmd
            New-VM -Name $Name -Generation 2 -MemoryStartupBytes ([int64]$MemoryStartupMB * 1MB) -VHDPath $disk `
                -SwitchName $cfg.SwitchName -Path (Get-AicPath Vms -Location $Location) | Out-Null
            Write-AicLog "Set-VMMemory -DynamicMemoryEnabled `$true -MinimumBytes $($MemoryMinMB)MB -MaximumBytes $($MemoryMaxMB)MB" -Level Cmd
            Set-VMMemory -VMName $Name -DynamicMemoryEnabled $true -MinimumBytes ([int64]$MemoryMinMB * 1MB) `
                -StartupBytes ([int64]$MemoryStartupMB * 1MB) -MaximumBytes ([int64]$MemoryMaxMB * 1MB)
            Write-AicLog "Set-VMProcessor -Count $Cpu" -Level Cmd
            Set-VMProcessor -VMName $Name -Count $Cpu
            if ($SecureBoot) {
                Write-AicLog 'Set-VMFirmware -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority' -Level Cmd
                Set-VMFirmware -VMName $Name -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority
            } else {
                Write-AicLog 'Set-VMFirmware -EnableSecureBoot Off' -Level Cmd
                Set-VMFirmware -VMName $Name -EnableSecureBoot Off
            }
            Write-AicLog "Add-VMDvdDrive -Path $iso; boot from the hard disk first" -Level Cmd
            Add-VMDvdDrive -VMName $Name -Path $iso
            Set-VMFirmware -VMName $Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $Name | Select-Object -First 1)
            Get-VMIntegrationService -VMName $Name | Where-Object { $_.Id -like "*$script:AicGuestServiceId" } | Enable-VMIntegrationService
            [void](Disable-AicHostInfo -State $state -Fresh)
            $startAction = if ($AutoStart) { 'Start' } else { 'Nothing' }
            Write-AicLog "Set-VM -AutomaticStartAction $startAction -AutomaticStartDelay 20 -AutomaticStopAction ShutDown -AutomaticCheckpointsEnabled `$false" -Level Cmd
            Set-VM -Name $Name -AutomaticStartAction $startAction -AutomaticStartDelay 20 -AutomaticStopAction ShutDown `
                -AutomaticCheckpointsEnabled $false -Notes "Managed by Terrarium. Change it with Set-AicVm / Remove-AicVm."
            Write-AicLog 'Set-VMNetworkAdapter -DhcpGuard On -RouterGuard On' -Level Cmd
            Set-VMNetworkAdapter -VMName $Name -DhcpGuard On -RouterGuard On
        }

        if ($Isolation -eq 'Isolated') { Write-AicLog 'Setting the VM up needs the internet: Strict for now, Isolated when it is done' -Level Info }
        Invoke-AicStep "Network filter ($($state.Isolation))" { Set-AicIsolation -State $state }

        Invoke-AicStep 'Start VM and wait for SSH' {
            Remove-AicKnownHost -State $state
            Write-AicLog "Start-VM $Name" -Level Cmd
            Start-VM -Name $Name
            Wait-AicSsh -State $state -TimeoutSeconds 300
        }

        Invoke-AicStep 'First boot: cloud-init (packages, user, shared folder) - live guest log below' {
            Wait-AicCloudInit -State $state -TimeoutSeconds ($TimeoutMinutes * 60)
        }

        Invoke-AicStep 'Remove the seed ISO (it contains the passwords)' {
            Write-AicLog "Set-VMDvdDrive -Path `$null; delete $iso" -Level Cmd
            Get-VMDvdDrive -VMName $Name | Set-VMDvdDrive -Path $null
            try { Get-VMDvdDrive -VMName $Name | Remove-VMDvdDrive } catch { Write-AicLog 'Empty DVD drive stays attached (Hyper-V cannot remove it while the VM runs) - harmless' -Level Debug }
            Remove-Item -LiteralPath $iso -Force
        }

        if ($Sound) { $state | Add-Member -NotePropertyName Sound -NotePropertyValue $true -Force }
        if ($Clipboard) { $state | Add-Member -NotePropertyName Clipboard -NotePropertyValue $true -Force }
        Save-AicState $state

        if ($Tools.Count) {
            $failedTools = @(Install-AicToolCore -State $state -Tool $Tools)
            if ($failedTools.Count) { Write-AicLog "Not installed: $($failedTools -join ', ') - the VM works without them; the log above shows why" -Level Warn }
        }

        if ($Ports.Count) {
            $state | Add-Member -NotePropertyName Ports -NotePropertyValue $Ports -Force
            Save-AicState $state
            try { Invoke-AicStep 'Port forwards to this laptop' { Set-AicPortForward -State $state } }
            catch { Write-AicLog 'The VM works without them; Settings can try the ports again.' -Level Warn }
        }

        if ($Isolation -eq 'Isolated') {
            $state.Isolation = 'Isolated'
            Save-AicState $state
            Invoke-AicStep 'Network filter (Isolated): no internet from now on' { Set-AicIsolation -State $state }
            [void]@(Sync-AicIsolatedPeers $Name)
        }

        # Shared folder and isolation, with automatic repair (and quarantine if that fails).
        $checks = Invoke-AicVmCheck -State $state

        Invoke-AicStep 'Checkpoint "fresh install"' {
            Write-AicLog "Checkpoint-VM -Name $Name -SnapshotName 'Terrarium: fresh install'" -Level Cmd
            Checkpoint-VM -Name $Name -SnapshotName 'Terrarium: fresh install'
        }

        $state.Status = 'ready'
        Save-AicState $state
        $quarantined = Test-AicQuarantined $state
        $sshCfg = Update-AicSshConfig

        if ($quarantined) { Write-AicLog "VM $Name was created but is QUARANTINED (no network) - see the failed tests above." -Level Error }
        else { Write-AicLog ('VM {0} is ready in {1:n0} min {2:n0} s.' -f $Name, [math]::Floor($total.Elapsed.TotalMinutes), $total.Elapsed.Seconds) -Level Ok }
        Write-AicLog "  Connect:        Connect-AicVm $Name    (or: ssh -F `"$sshCfg`" $Name)" -Level Info
        Write-AicLog "  PuTTY:          host $($state.Ip), user $User, your password" -Level Info
        foreach ($sh in $shares) { Write-AicLog "  Shared folder:  $($sh.Folder)  =  ~/$($sh.Name) in the VM$(if ($sh.ReadOnly) { ' (read-only)' })" -Level Info }
        if (-not $shares.Count) { Write-AicLog '  Shared folder:  none (Settings can add one)' -Level Info }
        Write-AicLog "  Log:            $(Get-AicLogPath)" -Level Info
        return Get-AicVm -Name $Name
    } catch {
        $state.Status = 'failed'
        try { Save-AicState $state } catch { }
        Write-AicLog "Creating $Name failed: $($_.Exception.Message)" -Level Error
        Write-AicLog "The half-made VM is kept for inspection. Clean up with: Remove-AicVm $Name" -Level Warn
        Write-AicLog "Please send this log: $(Get-AicLogPath)" -Level Warn
        throw
    }
}

function Wait-AicSsh {
    param([Parameter(Mandatory)]$State, [int]$TimeoutSeconds = 300)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastReport = -30
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $vm = Get-VM -Name $State.Name
        if ($vm.State -ne 'Running') { throw "VM stopped unexpectedly (state: $($vm.State))." }
        if (Test-AicTcpPort -Ip $State.Ip -Port 22) {
            if (Test-AicSshReady -State $State) { Write-AicLog "SSH answers after $([int]$sw.Elapsed.TotalSeconds) s" -Level Debug; return }
        }
        if ($sw.Elapsed.TotalSeconds - $lastReport -ge 30) {
            $lastReport = $sw.Elapsed.TotalSeconds
            Write-AicLog ("waiting for {0}:22 ... {1:n0} s (VM {2}, heartbeat {3}, uptime {4})" -f $State.Ip, $sw.Elapsed.TotalSeconds, $vm.State, $vm.Heartbeat, $vm.Uptime) -Level Debug
            if ($sw.Elapsed.TotalSeconds -gt 120) {
                Write-AicLog "Slow? Look at the VM screen: Hyper-V Manager -> $($State.Name) -> Connect. A Secure Boot error there means: re-create with -SecureBoot `$false." -Level Warn
            }
        }
        Start-Sleep -Seconds 3
    }
    throw "No SSH on $($State.Ip) after $TimeoutSeconds s."
}

function Wait-AicCloudInit {
    # Streams /var/log/cloud-init-output.log into our log until cloud-init is done. Reconnects if
    # SSH drops (a package upgrade may restart sshd or the network).
    param([Parameter(Mandatory)]$State, [int]$TimeoutSeconds = 1200)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $tailFrom = '+1'
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $left = [int]($deadline - (Get-Date)).TotalSeconds
        if ($left -le 0) { break }
        $script = @"
tail -n $tailFrom -F /var/log/cloud-init-output.log 2>/dev/null &
T=`$!
timeout $left cloud-init status --wait >/dev/null 2>&1
rc=`$?
sleep 1; kill `$T 2>/dev/null
echo "== cloud-init status (exit code `$rc) =="
cloud-init status --long 2>&1
exit `$rc
"@
        try {
            $out = Invoke-AicSsh -State $State -Script $script -OkExitCodes 0, 1, 2, 124
        } catch {
            Write-AicLog "SSH connection dropped ($($_.Exception.Message)) - reconnecting" -Level Warn
            $tailFrom = '0'
            Start-Sleep -Seconds 5
            Wait-AicSsh -State $State -TimeoutSeconds 180
            continue
        }
        $code = $script:AicLastExitCode
        switch ($code) {
            0 { return }
            2 { Write-AicLog 'cloud-init finished with warnings (see above) - continuing' -Level Warn; return }
            124 { throw "cloud-init still running after $TimeoutSeconds s (slow internet? try -TimeoutMinutes 40)." }
            default { throw "cloud-init reported an error (exit code $code) - see the guest log above." }
        }
    }
    throw 'Lost the SSH connection to the VM too many times.'
}

function Test-AicShareRoundTrip {
    # Every folder: the VM writes and the file appears on the laptop (read-only: the other way).
    param([Parameter(Mandatory)]$State)
    foreach ($sh in @(Get-AicShares $State)) {
        $token = [guid]::NewGuid().ToString('N').Substring(0, 12)
        $hostFile = Join-Path $sh.Folder ".aicage-check-$token"
        $vmFile = "/mnt/$($sh.Name)/.aicage-check-$token"
        if ($sh.ReadOnly) {
            Set-Content -LiteralPath $hostFile -Value $token -Encoding Ascii
            try {
                $out = Invoke-AicSsh -State $State -Script "cat $vmFile" -Quiet
                if (($out -join '') -notmatch $token) { throw "The VM cannot read ~/$($sh.Name)." }
                Write-AicLog "VM reads ~/$($sh.Name) (read-only)" -Level Debug
            } finally { Remove-Item -LiteralPath $hostFile -Force -ErrorAction SilentlyContinue }
        } else {
            Invoke-AicSsh -State $State -Script "echo $token > $vmFile" -Quiet | Out-Null
            if (-not (Test-Path -LiteralPath $hostFile)) { throw "The VM wrote to ~/$($sh.Name) but $hostFile did not appear." }
            Remove-Item -LiteralPath $hostFile -Force
            Write-AicLog "VM writes to ~/$($sh.Name) and the file appears in $($sh.Folder)" -Level Debug
        }
    }
}

function Get-AicVm {
    <#
    .SYNOPSIS
    Lists Terrarium VMs with their state, address, memory and settings.
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0, ValueFromPipelineByPropertyName)][string]$Name)
    process {
        $states = if ($Name) { @(Get-AicState1 -Name $Name) } else { @(Get-AicState) }
        foreach ($s in $states) {
            $vm = Get-VM -Name $s.Name -ErrorAction SilentlyContinue
            $mem = if ($vm) { Get-VMMemory -VMName $s.Name } else { $null }
            [pscustomobject]@{
                PSTypeName   = 'AiCage.Vm'
                Name         = $s.Name
                State        = if ($vm) { "$($vm.State)" } else { 'missing' }
                Status       = if (Test-AicQuarantined $s) { 'quarantined' } else { $s.Status }
                Ip           = $s.Ip
                User         = $s.User
                MemoryMB     = if ($vm) { [int]($vm.MemoryAssigned / 1MB) } else { 0 }
                MemoryMinMB  = if ($mem) { [int]($mem.Minimum / 1MB) } else { 0 }
                MemoryMaxMB  = if ($mem) { [int]($mem.Maximum / 1MB) } else { 0 }
                Cpu          = if ($vm) { $vm.ProcessorCount } else { 0 }
                AutoStart    = if ($vm) { "$($vm.AutomaticStartAction)" -eq 'Start' } else { $false }
                Isolation    = $s.Isolation
                SharedFolder = $s.SharedFolder
                SharedReadOnly = [bool]$s.SharedReadOnly
                Shares       = @(Get-AicShares $s)
                Location     = Get-AicStateLocation $s
                StoredIn     = Split-Path (Split-Path (Get-AicStatePath -Name $s.Name -Location (Get-AicStateLocation $s)))
                Uptime       = if ($vm) { $vm.Uptime } else { $null }
                # Heartbeat comes from the VM's kernel: LostCommunication or NoContact long after
                # the start means the VM is stuck (no SSH, no keyboard on its screen).
                Heartbeat    = if ($vm) { "$($vm.Heartbeat)" } else { '' }
                MemoryDemandMB = if ($vm) { [int]($vm.MemoryDemand / 1MB) } else { 0 }
                Tools        = @(Get-AicInstalledTool $s)
                Ports        = @(Get-AicPortForward $s)
                Sound        = Test-AicSound $s
                Clipboard    = Test-AicClipboard $s
                DesktopSize  = Get-AicDesktopSize $s
                LanSshPort   = Get-AicLanSshPort $s
                LanPorts     = @(Get-AicLanPorts $s)
                LanPortList  = @(Get-AicLanPortList $s)
                AllowHosts   = @(Get-AicAllow $s | ForEach-Object { Format-AicAllow $_ })
            }
        }
    }
}

function Set-AicVm {
    <#
    .SYNOPSIS
    Changes memory, processors, autostart, isolation, the shared folder, the port forwards or the
    desktop's sound of a Terrarium VM.
    .PARAMETER Ports
    Laptop ports forwarded to the VM, e.g. 8080, '3000:80' (laptop:VM). Apps on this laptop then
    reach them as localhost:8080; the local network does not. @() removes all forwards.
    .PARAMETER Sound
    Plays the desktop's sound on this laptop (from the next Remote Desktop connection on).
    .PARAMETER Clipboard
    Copy and paste between this laptop and the desktop, both ways (from the next connection on).
    .PARAMETER SharedFolder
    The VM's shared folders from now on - the whole list; folders left out are taken away. Paths or
    @{ Folder = 'E:\Photos'; Name = 'pics'; ReadOnly = $true }. A folder the VM has keeps its name
    in the VM; new ones: the first is ~/shared, the others ~/<folder name>. Adding a folder,
    renaming it or switching read-only needs the VM running.
    .PARAMETER SharedReadOnly
    Alone: switches read-only for all folders. With -SharedFolder: for the folders given as paths.
    .PARAMETER NoSharedFolder
    Takes all shared folders away: the VM then sees no folder of this laptop. -SharedFolder adds
    them again (the VM must be running).
    .PARAMETER DesktopSize
    Size of the Remote Desktop: Fit (a window as large as the screen allows), Full (full screen)
    or e.g. 1920x1080. From the next connection on.
    .PARAMETER LanSshPort
    Lets other computers on the local network log in with PuTTY or ssh: <user>@<this laptop>,
    on this laptop port (22 if nothing else uses it), with the Linux password. 0 turns it off.
    It works only on networks Windows calls Private or Domain (Set-AicLanNetworkPrivate).
    .PARAMETER LanPorts
    Ports of the VM that other computers on the local network may open, as http://<this laptop>:4200:
    4200, 8083, '8080:80' (laptop:VM). They work on this laptop too (localhost:4200), so do not
    list them in -Ports as well. Only on networks Windows calls Private or Domain. Giving ports
    switches them on; @() removes them all.
    .PARAMETER LanPortsOn
    $false switches the network ports off and keeps the list; $true switches them on again.
    .PARAMETER Isolation
    Strict: internet only. Isolated: no internet and no local network; the VM sees only the other
    Isolated VMs (everything of them), and the laptop sees it as before. Open: everything.
    .PARAMETER AllowHosts
    Single computers of the local network, and other Terrarium VMs, that this VM may connect to
    although it is Strict or Isolated - the whole list, each with its TCP ports: 'mypc.local: 22, 8080',
    '192.168.1.50: 22', 'nas=192.168.1.60: 445' (a name with its address), 'agent2: 22' (another
    VM), 'agent2: *' (all ports). A name is looked up once, now, and its address kept. One
    direction only: agent2 may not connect back unless its own list says so. @() removes them all.
    .PARAMETER Password
    New password of the Linux user (sudo, PuTTY, Desktop). The VM must be running.
    .EXAMPLE
    Set-AicVm agent1 -LanSshPort 22
    .EXAMPLE
    Set-AicVm agent1 -AllowHosts 'mypc.local: 22, 8080', 'agent2: 22'
    agent1 reaches these ports of mypc.local and of the VM agent2; the rest stays blocked.
    .EXAMPLE
    Set-AicVm agent1 -LanPorts 4200, 8083
    Other computers at home open http://<this laptop>:4200. Set-AicVm agent1 -LanPortsOn $false
    closes them again.
    .NOTES
    Processor count and startup memory need the VM off; the rest works while it runs.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name,
        [ValidateRange(128, 262144)][int]$MemoryMinMB,
        [ValidateRange(256, 262144)][int]$MemoryStartupMB,
        [ValidateRange(256, 262144)][int]$MemoryMaxMB,
        [ValidateRange(1, 64)][int]$Cpu,
        [bool]$AutoStart,
        [ValidateSet('Strict', 'Isolated', 'Open')][string]$Isolation,
        [object[]]$SharedFolder,
        [bool]$SharedReadOnly,
        [switch]$NoSharedFolder,
        [AllowEmptyCollection()][string[]]$Ports,
        [bool]$Sound,
        [bool]$Clipboard,
        [string]$DesktopSize,
        [ValidateRange(0, 65535)][int]$LanSshPort,
        [AllowEmptyCollection()][string[]]$LanPorts,
        [bool]$LanPortsOn,
        [AllowEmptyCollection()][string[]]$AllowHosts,
        [Security.SecureString]$Password
    )
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        if (-not $PSCmdlet.ShouldProcess($Name, 'Change settings')) { return }
        Start-AicLog "set-$Name"
        $vm = Get-VM -Name $Name
        $running = $vm.State -ne 'Off'
        # Checked first, so that nothing is half changed.
        if ($PSBoundParameters.ContainsKey('DesktopSize')) { $null = ConvertTo-AicDesktopSize $DesktopSize }
        $allow = @()
        $linkErrors = @()
        if ($PSBoundParameters.ContainsKey('AllowHosts')) { $allow = @(ConvertTo-AicAllowList -Name $s.Name -Items $AllowHosts) }

        $memArgs = @{}
        if ($PSBoundParameters.ContainsKey('MemoryMinMB')) { $memArgs.MinimumBytes = [int64]$MemoryMinMB * 1MB }
        if ($PSBoundParameters.ContainsKey('MemoryMaxMB')) { $memArgs.MaximumBytes = [int64]$MemoryMaxMB * 1MB }
        if ($PSBoundParameters.ContainsKey('MemoryStartupMB')) {
            if ($running) { throw 'Startup memory can be changed only while the VM is off (Stop-AicVm first).' }
            $memArgs.StartupBytes = [int64]$MemoryStartupMB * 1MB
        }
        if ($memArgs.Count) {
            Invoke-AicStep 'Memory' {
                Write-AicLog "Set-VMMemory $(($memArgs.GetEnumerator() | ForEach-Object { '-{0} {1}MB' -f $_.Key, ($_.Value / 1MB) }) -join ' ')" -Level Cmd
                Set-VMMemory -VMName $Name @memArgs
            }
        }
        if ($PSBoundParameters.ContainsKey('Cpu')) {
            if ($running) { throw 'Processor count can be changed only while the VM is off (Stop-AicVm first).' }
            Invoke-AicStep "Processors: $Cpu" { Set-VMProcessor -VMName $Name -Count $Cpu }
        }
        if ($PSBoundParameters.ContainsKey('AutoStart')) {
            $a = if ($AutoStart) { 'Start' } else { 'Nothing' }
            Invoke-AicStep "Start with Windows: $AutoStart" { Set-VM -Name $Name -AutomaticStartAction $a -AutomaticStartDelay 20 }
        }
        if ($PSBoundParameters.ContainsKey('Isolation')) {
            $was = $s.Isolation
            # Saved first: if the filter fails half way, the next check finishes it in this direction.
            $s.Isolation = $Isolation
            Save-AicState $s
            Invoke-AicStep "Network filter: $Isolation" { Set-AicIsolation -State $s }
            if ('Isolated' -in $was, $Isolation) { $linkErrors += @(Sync-AicIsolatedPeers $Name) }
            if ($Isolation -eq 'Isolated') {
                $peers = @(Get-AicIsolatedPeers $s | ForEach-Object { "$($_.Name) ($($_.Ip))" })
                Write-AicLog "$Name has no internet and no local network now. It sees $(if ($peers.Count) { "the other Isolated VMs: $($peers -join ', ')" } else { 'no other VM: none is Isolated yet' }). Test and secure checks it from inside." -Level Ok
            }
        }
        if ($PSBoundParameters.ContainsKey('AllowHosts')) {
            # The other VM of a link has a filter too: it must let this one in (or no longer).
            $peers = @(@(Get-AicAllow $s) + $allow | Where-Object { $_.Kind -eq 'Vm' } | ForEach-Object { $_.Name } | Select-Object -Unique)
            $s | Add-Member -NotePropertyName AllowHosts -NotePropertyValue $allow -Force
            Invoke-AicStep "May also connect to: $(if ($allow.Count) { @($allow | ForEach-Object { Format-AicAllow $_ }) -join '; ' } else { 'nothing' })" {
                Set-AicIsolation -State $s
                Save-AicState $s
                foreach ($n in $peers) {
                    $o = Get-AicState -Name $n
                    # One VM's trouble must not keep the names and the other settings from being applied.
                    try { if ($o) { [void](Sync-AicIsolation -State $o) } }
                    catch { Write-AicLog "Network filter of ${n}: $($_.Exception.Message)" -Level Error; $n }
                }
            } | Where-Object { $peers -contains $_ } | ForEach-Object { $linkErrors += $_ }
            try { [void](Sync-AicVmHostNames -State $s) } catch { Write-AicLog "Names in the VM: $($_.Exception.Message)" -Level Warn }
            if ((Test-AicHostNamesPending $s) -and $vm.State -ne 'Running') { Write-AicLog "$Name is off: it gets the names of these computers when Terrarium starts it" -Level Info }
            Write-AicAllowInfo -State $s
        }
        $vmRunning = $vm.State -eq 'Running'
        if ($NoSharedFolder) {
            if (Test-AicHasShare $s) { Invoke-AicStep 'Shared folders: none' { Set-AicVmShares -State $s -Shares @() -Running $vmRunning } }
        } elseif ($PSBoundParameters.ContainsKey('SharedFolder') -or $PSBoundParameters.ContainsKey('SharedReadOnly')) {
            $old = @(Get-AicShares $s)
            $ro = if ($PSBoundParameters.ContainsKey('SharedReadOnly')) { $SharedReadOnly } else { $null }
            $items = if ($PSBoundParameters.ContainsKey('SharedFolder')) { @($SharedFolder) } else {
                if (-not $old.Count) { throw "$Name has no shared folder - name one with -SharedFolder." }
                @($old | ForEach-Object { @{ Folder = $_.Folder; Name = $_.Name; ShareName = $_.ShareName; ReadOnly = $SharedReadOnly } })
            }
            $list = @(ConvertTo-AicShareList -Items $items -ReadOnly $ro -VmName $Name -Old $old)
            foreach ($sh in $list) {
                if (@($old | Where-Object { $_.Folder -ieq $sh.Folder }).Count) { continue }
                foreach ($w in @(Get-AicShareWarnings $sh.Folder)) { Write-AicLog "Shared folder $($sh.Folder): $w" -Level Warn }
            }
            $what = if ($list.Count) { @($list | ForEach-Object { Format-AicShare $_ }) -join '; ' } else { 'none' }
            Invoke-AicStep "Shared folders: $what" { Set-AicVmShares -State $s -Shares $list -Running $vmRunning }
        }
        $oldLan = Get-AicLanSshPort $s
        $newLan = if ($PSBoundParameters.ContainsKey('LanSshPort')) { $LanSshPort } else { $oldLan }
        if ($PSBoundParameters.ContainsKey('Password')) {
            $plain = ConvertFrom-AicSecureString $Password
            if (-not $plain) { throw 'The Linux password must not be empty.' }
            if ($vm.State -ne 'Running') { throw 'Start the VM to change its password.' }
            Invoke-AicStep "Password of $($s.User)" { Set-AicLinuxPassword -State $s -Plain $plain }
        }
        $oldNet = (@(Get-AicLanPorts $s) -join ',')
        $netChange = $PSBoundParameters.ContainsKey('LanPorts') -or $PSBoundParameters.ContainsKey('LanPortsOn')
        if ($PSBoundParameters.ContainsKey('Ports') -or $newLan -ne $oldLan -or $netChange) {
            $what = @()
            if ($PSBoundParameters.ContainsKey('Ports')) {
                $list = @(ConvertTo-AicPortList $Ports)
                $s | Add-Member -NotePropertyName Ports -NotePropertyValue $list -Force
                $what += "port forwards: $(if ($list.Count) { $list -join ', ' } else { 'none' })"
            }
            if ($newLan -ne $oldLan) {
                $s | Add-Member -NotePropertyName LanSshPort -NotePropertyValue $newLan -Force
                $what += "SSH from the network: $(if ($newLan) { "port $newLan" } else { 'off' })"
            }
            if ($netChange) {
                if ($PSBoundParameters.ContainsKey('LanPorts')) {
                    $s | Add-Member -NotePropertyName LanPorts -NotePropertyValue @(ConvertTo-AicPortList $LanPorts) -Force
                }
                $off = if ($PSBoundParameters.ContainsKey('LanPortsOn')) { -not $LanPortsOn } else { $false }
                $s | Add-Member -NotePropertyName LanPortsOff -NotePropertyValue $off -Force
                if ($LanPortsOn -and $PSBoundParameters.ContainsKey('LanPortsOn') -and -not @(Get-AicLanPortList $s).Count) { throw 'Network ports: none to switch on - give them with -LanPorts.' }
                $net = @(Get-AicLanPorts $s)
                $what += "ports to the network: $(if ($net.Count) { $net -join ', ' } elseif (@(Get-AicLanPortList $s).Count) { "off (kept: $(@(Get-AicLanPortList $s) -join ', '))" } else { 'none' })"
            }
            Invoke-AicStep ($what -join ', ') { Set-AicPortForward -State $s }
            Save-AicState $s
            if ($newLan) { Write-AicLanSshInfo -State $s }
            if ($netChange -and @(Get-AicLanPorts $s).Count) { Write-AicLanPortsInfo -State $s }
        }
        if ($PSBoundParameters.ContainsKey('DesktopSize')) {
            $size = ConvertTo-AicDesktopSize $DesktopSize
            $s | Add-Member -NotePropertyName DesktopSize -NotePropertyValue $size -Force
            Save-AicState $s
            $px = Get-AicDesktopPixels $size
            Write-AicLog "Desktop size: $size - $($px.Width) x $($px.Height)$(if ($px.Mode -eq 2) { ', full screen' }) on this screen (from the next Remote Desktop connection)" -Level Ok
        }
        if ($PSBoundParameters.ContainsKey('Sound')) {
            $s | Add-Member -NotePropertyName Sound -NotePropertyValue $Sound -Force
            Save-AicState $s
            Write-AicLog "Desktop sound: $(if ($Sound) { 'on' } else { 'off' }) (from the next Remote Desktop connection)" -Level Ok
        }
        if ($PSBoundParameters.ContainsKey('Clipboard')) {
            $s | Add-Member -NotePropertyName Clipboard -NotePropertyValue $Clipboard -Force
            Save-AicState $s
            Write-AicLog "Desktop clipboard: $(if ($Clipboard) { 'on - both ways' } else { 'off' }) (from the next Remote Desktop connection)" -Level Ok
        }
        if ($linkErrors.Count) { throw "The settings of $Name are saved, but the network filter of $($linkErrors -join ', ') could not be changed, so the link with it may not work, or a removed one may still be open. Click Test and secure for $($linkErrors -join ', ')." }
        Get-AicVm -Name $Name
    }
}

function Start-AicVm {
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name, [switch]$Wait)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        try { [void](Sync-AicIsolation -State $s) } catch { Write-AicLog "Network filter: $($_.Exception.Message)" -Level Warn }
        Write-AicLog "Start-VM $Name" -Level Cmd
        Start-VM -Name $Name
        if ($Wait) { Wait-AicSsh -State $s -TimeoutSeconds 180; Write-AicLog "$Name is up at $($s.Ip)" -Level Ok }
        elseif (Test-AicHostNamesPending $s) {
            Write-AicLog 'Waiting for the VM, to write the names of allowed computers into it' -Level Info
            try { Wait-AicSsh -State $s -TimeoutSeconds 180 } catch { Write-AicLog $_.Exception.Message -Level Warn }
        }
        try { [void](Disable-AicHostInfo -State $s) } catch { Write-AicLog "Data Exchange: $($_.Exception.Message)" -Level Warn }
        try { [void](Sync-AicVmHostNames -State $s) } catch { Write-AicLog "Names in the VM: $($_.Exception.Message)" -Level Warn }
    }
}

function Stop-AicVm {
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name, [switch]$TurnOff)
    process {
        Assert-AicReady
        [void](Get-AicState1 -Name $Name)
        if ($TurnOff) { Write-AicLog "Stop-VM $Name -TurnOff" -Level Cmd; Stop-VM -Name $Name -TurnOff -Force }
        else { Write-AicLog "Stop-VM $Name (clean shutdown)" -Level Cmd; Stop-VM -Name $Name -Force }
    }
}

function Restart-AicVm {
    <#
    .SYNOPSIS
    Restarts a VM. -Force resets it like a power button, for a VM that no longer answers.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name, [switch]$Force)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        Start-AicLog "restart-$Name"
        Invoke-AicStep "Restart $Name$(if ($Force) { ' (hard reset)' })" {
            if ((Get-VM -Name $Name).State -ne 'Off') {
                if ($Force) { Write-AicLog "Stop-VM $Name -TurnOff" -Level Cmd; Stop-VM -Name $Name -TurnOff -Force }
                else { Write-AicLog "Stop-VM $Name (clean shutdown)" -Level Cmd; Stop-VM -Name $Name -Force }
            }
            Write-AicLog "Start-VM $Name" -Level Cmd
            Start-VM -Name $Name
            Wait-AicSsh -State $s -TimeoutSeconds 180
        }
        try { [void](Sync-AicVmHostNames -State $s) } catch { Write-AicLog "Names in the VM: $($_.Exception.Message)" -Level Warn }
        Write-AicLog "$Name is up again. Diagnose now shows the log of the boot before the restart." -Level Ok
    }
}

function Debug-AicVm {
    <#
    .SYNOPSIS
    Finds out why a VM does not answer (no SSH, no keyboard on its screen), or why it did not
    before its last restart: what Hyper-V sees (heartbeat, memory), Hyper-V's own events for the
    VM and, when SSH works, the VM's system log of this and the previous boot.
    .OUTPUTS
    Name, Responding (SSH works) and Problems (short findings).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        Start-AicLog "diagnose-$Name"
        $problems = New-Object System.Collections.Generic.List[string]
        $vm = Get-VM -Name $Name

        Invoke-AicStep 'What Hyper-V sees' {
            $mem = Get-VMMemory -VMName $Name
            $maxMb = [int]($mem.Maximum / 1MB); $wantMb = [int]($vm.MemoryDemand / 1MB)
            Write-AicLog ('State {0}, running for {1}, heartbeat {2}, CPU {3}%' -f $vm.State, $vm.Uptime, $vm.Heartbeat, $vm.CPUUsage) -Level Info
            Write-AicLog ('Memory: has {0} MB, wants {1} MB, may use {2}-{3} MB' -f [int]($vm.MemoryAssigned / 1MB), $wantMb, [int]($mem.Minimum / 1MB), $maxMb) -Level Info
            if ($vm.State -ne 'Running') {
                $problems.Add("The VM is $($vm.State), not running.")
                if ("$($vm.State)" -like 'Paused*') { $problems.Add('Hyper-V pauses a VM when the laptop disk is full - free some space, then start it.') }
            }
            elseif ("$($vm.Heartbeat)" -in 'LostCommunication', 'NoContact', 'Error' -and $vm.Uptime.TotalMinutes -gt 3) {
                $problems.Add("No heartbeat ($($vm.Heartbeat)): the VM's Linux kernel itself is stuck or completely overloaded.")
            }
            if ($vm.State -eq 'Running' -and $maxMb -and $wantMb -ge 0.95 * $maxMb) {
                $problems.Add("Memory is full: the VM wants $wantMb MB and may use at most $maxMb MB. Raise 'at most' in Settings.")
            }
            $disk = Get-VMHardDiskDrive -VMName $Name | Select-Object -First 1
            if ($disk) {
                $drive = Get-PSDrive -Name $disk.Path.Substring(0, 1) -ErrorAction SilentlyContinue
                if ($drive -and $drive.Free -lt 2GB) { $problems.Add(('Only {0:n1} GB free on {1}: where the VM disk lives.' -f ($drive.Free / 1GB), $drive.Name)) }
            }
        }

        Invoke-AicStep 'Hyper-V events about this VM (last 7 days)' {
            $since = (Get-Date).AddDays(-7)
            $events = @(foreach ($log in 'Microsoft-Windows-Hyper-V-Worker-Admin', 'Microsoft-Windows-Hyper-V-VMMS-Admin') {
                try {
                    Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2, 3; StartTime = $since } -MaxEvents 300 -ErrorAction Stop |
                        Where-Object { $_.Message -like "*$($vm.Id)*" -or $_.Message -like "*'$Name'*" }
                } catch { }   # "no events found" is an error too
            })
            $events = @($events | Sort-Object TimeCreated | Select-Object -Last 15)
            foreach ($e in $events) {
                $lvl = if ($e.Level -le 2) { 'Error' } else { 'Warn' }
                Write-AicLog ('{0:yyyy-MM-dd HH:mm}  {1}' -f $e.TimeCreated, (($e.Message -split "`r?`n")[0])) -Level $lvl
            }
            if ($events.Count) { $problems.Add("Hyper-V logged $($events.Count) warning(s) or error(s) about the VM (in the log above).") }
            else { Write-AicLog 'none' -Level Debug }
        }

        $responding = $false
        if ($vm.State -eq 'Running') {
            $responding = Invoke-AicStep 'SSH' {
                if (-not (Test-AicTcpPort -Ip $s.Ip -Port 22 -TimeoutMs 3000)) {
                    $problems.Add("SSH (port 22 on $($s.Ip)) does not answer at all.")
                    return $false
                }
                if (-not (Test-AicSshReady -State $s)) {
                    $problems.Add('SSH answers but the login does not finish: the VM is probably out of memory or overloaded.')
                    return $false
                }
                Write-AicLog 'SSH works' -Level Ok
                return $true
            }
        }

        if ($responding) {
            Invoke-AicStep "The VM's own log (this boot and the one before the last restart)" {
                $script = @'
J=journalctl; sudo -n true 2>/dev/null && J="sudo -n journalctl"
echo "uptime: $(uptime)"
free -m
df -h / 2>/dev/null | tail -n 1 | awk '{print "disk /: " $3 " used of " $2 " (" $5 ")"}'
df / 2>/dev/null | awk 'NR == 2 && $5 + 0 >= 95 { print "PROBLEM|The VM disk is full (" $5 "). Delete files, or e.g. docker system prune." }'
echo "recent boots:"; $J --list-boots -q --no-pager 2>/dev/null | tail -n 3
if [ ! -f /etc/systemd/journald.conf.d/terrarium.conf ] && sudo -n true 2>/dev/null; then
  if [ ! -d /var/log/journal ]; then echo "PROBLEM|The system log was lost at every restart. It is kept from now on, so the next hang can be explained."; fi
  sudo -n sh -c '__JOURNAL__' && echo "system log: now kept across restarts, written every 30 s"
fi
pat='out of memory|oom-kill|killed process|hung_task|blocked for more than|soft lockup|hard lockup|rcu.*stall|self-detected stall|i/o error|ext4-fs error|remounting filesystem read-only|call trace|watchdog'
for b in -1 0; do
  if [ $b = -1 ]; then w='previous boot'; else w='this boot'; fi
  if ! $J -b $b -n 1 -q --no-pager >/dev/null 2>&1; then echo "== $w: no log kept"; continue; fi
  echo "== $w"
  hits=$($J -b $b -q --no-pager -o short-iso -p warning 2>/dev/null | grep -iE "$pat" | tail -n 15)
  oom=$($J -b $b -q --no-pager 2>/dev/null | grep -ciE 'out of memory|oom-kill')
  [ "${oom:-0}" -gt 0 ] && echo "PROBLEM|$w: $oom out-of-memory event(s). Give the VM more memory ('at most' in Settings)."
  [ -n "$hits" ] && { echo "PROBLEM|$w: the kernel reported trouble (lines below)."; echo "$hits"; }
done
if $J -b -1 -n 1 -q --no-pager >/dev/null 2>&1; then
  echo "== the last lines before the previous boot ended (a hang or a reset cuts them off):"
  $J -b -1 -n 20 -q --no-pager -o short-iso 2>/dev/null
  last=$($J -b -1 -n 1 -q --no-pager 2>/dev/null)
  case "$last" in
    *"Shutting down"*|*"Journal stopped"*|*"journald"*) ;;
    *hv_balloon*) echo "PROBLEM|The previous boot ended abruptly right after Hyper-V took memory back from the VM (hv_balloon). Raise 'at least' memory in Settings to 1024 MB or more." ;;
    *) echo "PROBLEM|The previous boot ended abruptly (no shutdown in its log): the VM froze or was reset. Its last lines are above." ;;
  esac
fi
# Hyper-V's Dynamic Memory squeezing the VM down to its minimum.
squeezed=$($J -b 0 -k -q --no-pager 2>/dev/null | grep -cE 'Balloon floor reached|Not enough memory')
availmb=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
totalmb=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)
if [ "${squeezed:-0}" -gt 0 ] && [ "${availmb:-999}" -lt 200 ]; then
  echo "PROBLEM|Hyper-V keeps taking memory back: the VM has $totalmb MB, only $availmb MB free. Raise 'at least' memory in Settings."
fi
failed=$(systemctl --failed --no-legend --plain --no-pager 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
[ -n "$failed" ] && echo "PROBLEM|Failed services: $failed"
exit 0
'@
                $script = $script.Replace('__JOURNAL__', $script:AicJournalSetup.Replace("'", "'\''"))
                $out = Invoke-AicSsh -State $s -Script $script -Quiet
                foreach ($l in @($out)) {
                    if ($l -like 'PROBLEM|*') { $problems.Add($l.Substring(8)); Write-AicLog $l.Substring(8) -Level Warn }
                    else { Write-AicLog $l -Level Guest }
                }
            }
        }

        if ($problems.Count) {
            Write-AicLog "Found $($problems.Count) problem(s):" -Level Warn
            foreach ($p in $problems) { Write-AicLog "  - $p" -Level Warn }
        } else {
            Write-AicLog 'No problem found. If the VM hung before a restart and the previous boot shows nothing, the hang left no trace in the VM.' -Level Ok
        }
        if (-not $responding -and $vm.State -eq 'Running') { Write-AicLog "A restart helps: Restart-AicVm $Name -Force (then Diagnose again to read the log of the stuck boot)." -Level Info }
        Write-AicLog "Log: $(Get-AicLogPath)" -Level Info
        return [pscustomobject]@{ Name = $Name; Responding = $responding; Running = ($vm.State -eq 'Running'); Problems = $problems.ToArray() }
    }
}

function Connect-AicVm {
    <#
    .SYNOPSIS
    Opens a terminal window with an SSH session into the VM (key login, no password).
    .PARAMETER With
    Terminal (Windows' own ssh) or PuTTY. Without it, the choice made in the window is used
    (kept in data\settings.json). Desktop opens the graphical desktop (Install-AicTool -Tool
    Desktop) in Remote Desktop.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name,
          [ValidateSet('Terminal', 'PuTTY', 'Desktop')][string]$With)
    process {
        $s = Get-AicState1 -Name $Name
        if (-not $With) { $With = Get-AicSetting -Name TerminalProgram -Default 'Terminal' }
        # A quick look first: a stuck VM otherwise just gives a terminal that closes at once.
        $port = if ($With -eq 'Desktop') { 3389 } else { 22 }
        if (-not (Test-AicTcpPort -Ip $s.Ip -Port $port -TimeoutMs 3000)) {
            if ($With -eq 'Desktop' -and (Get-AicInstalledTool $s) -notcontains 'Desktop') { throw "$Name has no desktop yet: Settings -> Advanced -> Install -> Desktop." }
            throw "$Name does not answer on port $port. Diagnose (Debug-AicVm $Name) shows why; a stuck VM needs a restart."
        }
        if ($With -eq 'Desktop') { Start-AicDesktop -State $s; return }
        if ($With -eq 'PuTTY') { Start-AicPutty -State $s; return }
        $cfg = Update-AicSshConfig
        Start-Process -FilePath (Get-AicSshExe) -ArgumentList "-F `"$cfg`" $Name"
    }
}

function Remove-AicVm {
    <#
    .SYNOPSIS
    Deletes a Terrarium VM and everything made for it: disk, checkpoints, share account, share,
    firewall rule, SSH key. The shared folders' files are kept. -DeleteSharedFolder deletes the
    folders Terrarium made itself (in its data\shared); folders you chose are always kept.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name,
        [switch]$DeleteSharedFolder,
        [switch]$Force
    )
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        if (-not $Force -and -not $PSCmdlet.ShouldProcess($Name, 'Delete VM, its disk and its share account')) { return }
        Start-AicLog "remove-$Name"
        $try = {
            param([string]$What, [scriptblock]$Do)
            try { Invoke-AicStep $What $Do | Out-Null } catch { $script:AicRemoveProblems++ }
        }
        $script:AicRemoveProblems = 0
        $script:AicRemoveVmDir = $null

        & $try 'Hyper-V VM' {
            $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
            if ($vm) {
                # Hyper-V's own folder for this VM (it may differ from ours, e.g. VMs made by older versions).
                $script:AicRemoveVmDir = $vm.Path
                if ($vm.State -ne 'Off') { Write-AicLog "Stop-VM $Name -TurnOff" -Level Cmd; Stop-VM -Name $Name -TurnOff -Force }
                Write-AicLog "Remove-VM $Name" -Level Cmd
                Remove-VM -Name $Name -Force
            } else { Write-AicLog 'no Hyper-V VM (already gone)' -Level Debug }
        }
        & $try 'Share, share account and firewall rule' { Remove-AicShare -State $s }
        if ($s.Ip) {
            & $try 'Port forwards' { foreach ($e in @(Get-AicPortProxy | Where-Object { $_.ConnectAddress -eq $s.Ip })) { Remove-AicPortProxy -Entry $e } }
        }
        & $try 'Network SSH and network ports firewall rules' {
            foreach ($r in @(Get-NetFirewallRule -Name (Get-AicLanSshRuleName $s), (Get-AicLanPortsRuleName $s) -ErrorAction SilentlyContinue)) {
                Write-AicLog "Remove-NetFirewallRule $($r.Name)" -Level Cmd; $r | Remove-NetFirewallRule
            }
        }
        & $try 'SSH key and saved sessions' {
            if ($s.Ip) { Remove-AicKnownHost -State $s }
            $key = Get-AicKeyPath $s
            foreach ($f in $key, "$key.pub", "$key.ppk") { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
            Remove-AicPuttySession -State $s
        }
        & $try 'VM files (disk, checkpoints, settings)' {
            $dirs = @(Split-Path (Get-AicStatePath -Name $Name -Location (Get-AicStateLocation $s)))
            # Only a folder named after the VM, never a shared Hyper-V default folder.
            if ($script:AicRemoveVmDir -and (Split-Path $script:AicRemoveVmDir -Leaf) -eq $Name -and $dirs -notcontains $script:AicRemoveVmDir) { $dirs += $script:AicRemoveVmDir }
            foreach ($dir in $dirs) {
                if (-not (Test-Path -LiteralPath $dir)) { continue }
                for ($i = 1; $i -le 10; $i++) {
                    try { Remove-Item -LiteralPath $dir -Recurse -Force; break }
                    catch { if ($i -eq 10) { throw }; Start-Sleep -Seconds 2 }   # Hyper-V releases files with a delay
                }
                Write-AicLog "deleted $dir" -Level Debug
            }
        }
        # Its address is free again for another VM: no link from or to this one may stay.
        & $try 'Links with other VMs' {
            foreach ($o in @(Get-AicState | Where-Object { $_.Name -ne $Name })) {
                $keep = @(Get-AicAllow $o | Where-Object { $_.Kind -ne 'Vm' -or $_.Name -ne $Name })
                if ($keep.Count -ne @(Get-AicAllow $o).Count) {
                    Write-AicLog "$($o.Name) may no longer connect to $Name" -Level Info
                    $o | Add-Member -NotePropertyName AllowHosts -NotePropertyValue $keep -Force
                    Save-AicState $o
                }
                [void](Sync-AicIsolation -State $o)
            }
        }
        $ownRoots = @(Get-AicLocations | ForEach-Object { (Join-Path (Get-AicLocationRoot $_) "data\$($script:AicDataDirs.Shared)").TrimEnd('\') + '\' })
        foreach ($sh in @(Get-AicShares $s)) {
            $own = @($ownRoots | Where-Object { $sh.Folder -like "$_*" }).Count -gt 0
            if ($DeleteSharedFolder -and $own) {
                & $try "Shared folder $($sh.Folder)" {
                    if (Test-Path -LiteralPath $sh.Folder) { Remove-Item -LiteralPath $sh.Folder -Recurse -Force }
                }
            } elseif ($DeleteSharedFolder) { Write-AicLog "Shared folder kept: $($sh.Folder) (not made by Terrarium)" -Level Info }
            else { Write-AicLog "Shared folder kept: $($sh.Folder)" -Level Info }
        }
        [void](Update-AicSshConfig)

        if ($script:AicRemoveProblems) {
            Write-AicLog "$($script:AicRemoveProblems) step(s) failed - see above. Running Remove-AicVm again retries them." -Level Warn
            if (-not (Test-Path -LiteralPath (Get-AicStatePath -Name $Name -Location (Get-AicStateLocation $s)))) { Save-AicState $s }
        } else { Write-AicLog "VM $Name removed." -Level Ok }
        if (@(Get-AicState).Count -eq 0) {
            Write-AicLog 'No Terrarium VMs left. Remove-AicHostNetwork removes the virtual switch and NAT too.' -Level Info
        }
    }
}

function Move-AicVm {
    <#
    .SYNOPSIS
    Moves a VM (disk, checkpoints, key, settings) to your user folder (Home) or the program folder.
    .NOTES
    Works while the VM runs (Hyper-V storage migration). The shared folder stays where it is.
    .EXAMPLE
    Move-AicVm agent1 -To Home
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)][string]$Name,
          [Parameter(Mandatory)][ValidateSet('Home', 'Program')][string]$To)
    process {
        Assert-AicReady
        $s = Get-AicState1 -Name $Name
        $from = Get-AicStateLocation $s
        if ($from -eq $To) { Write-AicLog "$Name is already stored there." -Level Info; return }
        if ((Get-AicLocations) -notcontains $To) { throw 'The program folder is the user folder here - there is nothing to move.' }
        [void](Get-AicPath Data -Location $To)      # before Start-AicLog, so it gets protected like the rest
        Start-AicLog "move-$Name"
        $oldDir = Split-Path (Get-AicStatePath -Name $Name -Location $from)
        $newDir = Split-Path (Get-AicStatePath -Name $Name -Location $To)
        if (Test-Path -LiteralPath $newDir) { throw "$newDir already exists - move or delete it first." }
        $oldKey = Get-AicKeyPath $s
        $oldKnown = Get-AicKnownHostsPath $s

        Invoke-AicStep "Move disk and checkpoints to $newDir" {
            Write-AicLog "Move-VMStorage -VMName $Name -DestinationStoragePath $newDir" -Level Cmd
            Move-VMStorage -VMName $Name -DestinationStoragePath $newDir
        }
        Invoke-AicStep 'Move key and settings' {
            $s | Add-Member -NotePropertyName Location -NotePropertyValue $To -Force
            $newKey = Get-AicKeyPath $s
            foreach ($ext in '', '.pub', '.ppk') {
                if (-not (Test-Path -LiteralPath "$oldKey$ext")) { continue }
                Move-Item -LiteralPath "$oldKey$ext" -Destination "$newKey$ext" -Force
                Set-AicPrivateAcl -Path "$newKey$ext"
            }
            if (Test-Path -LiteralPath $oldKnown) {
                $all = @(Get-Content -LiteralPath $oldKnown)
                $mine = @($all | Where-Object { $_.StartsWith("$($s.Ip) ") })
                if ($mine.Count) {
                    $newKnown = Get-AicKnownHostsPath $s
                    Add-Content -LiteralPath $newKnown -Value $mine -Encoding Ascii
                    Set-AicPrivateAcl -Path $newKnown
                    Set-Content -LiteralPath $oldKnown -Value @($all | Where-Object { $_ -and -not $_.StartsWith("$($s.Ip) ") }) -Encoding Ascii
                }
            }
            Save-AicState $s
            Remove-Item -LiteralPath (Join-Path $oldDir 'aicage.json') -Force
            Remove-Item -LiteralPath (Join-Path $oldDir "$Name.rdp") -Force -ErrorAction SilentlyContinue   # made again when needed
        }
        if (Test-Path -LiteralPath $oldDir) {
            if (@(Get-ChildItem -LiteralPath $oldDir -Recurse -File -Force).Count) { Write-AicLog "Some files stayed in $oldDir - look at them before deleting" -Level Warn }
            else { Remove-Item -LiteralPath $oldDir -Recurse -Force }
        }
        [void](Update-AicSshConfig)
        $where = if ($To -eq 'Home') { 'your user folder' } else { 'the program folder' }
        Write-AicLog "$Name is now stored in $where ($newDir)." -Level Ok
        foreach ($sh in @(Get-AicShares $s)) { Write-AicLog "Shared folder unchanged: $($sh.Folder)" -Level Info }
    }
}

function Uninstall-AiCage {
    <#
    .SYNOPSIS
    Removes all Terrarium VMs, the host network and the image cache. Shared folders are kept
    unless -DeleteSharedFolders.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch]$DeleteSharedFolders)
    Assert-AicReady
    if (-not $PSCmdlet.ShouldProcess('all Terrarium VMs, network and images', 'Remove')) { return }
    foreach ($s in @(Get-AicState)) { Remove-AicVm -Name $s.Name -DeleteSharedFolder:$DeleteSharedFolders -Force }
    Remove-AicHostNetwork -Force -Confirm:$false
    $img = Get-AicPath Images
    Remove-Item -LiteralPath $img -Recurse -Force
    Write-AicLog "Terrarium removed. Logs stay in $(Get-AicPath Logs)." -Level Ok
}

Export-ModuleMember -Function @('Test-AicHost', 'Enable-AicHyperV', 'New-AicVm', 'Remove-AicVm', 'Get-AicVm', 'Set-AicVm', 'Start-AicVm', 'Stop-AicVm', 'Connect-AicVm', 'Move-AicVm', 'Get-AicSetting', 'Set-AicSetting', 'Get-AicPuttyExe', 'Test-AicVm', 'Get-AicConfig', 'Get-AicLogPath', 'Remove-AicHostNetwork', 'Uninstall-AiCage', 'Protect-AicNetwork', 'Remove-AicLeftovers', 'Install-AicTool', 'Restart-AicVm', 'Debug-AicVm', 'ConvertTo-AicPortList', 'ConvertTo-AicAllowList', 'Format-AicAllow', 'Test-AicIsRouter', 'Get-AicShareWarnings', 'ConvertTo-AicMountName', 'Get-AicLatestVersion', 'ConvertFrom-AicVersionText', 'ConvertTo-AicDesktopSize', 'Get-AicDesktopPixels', 'Get-AicLanSshInfo', 'Get-AicLanSshDefaultPort', 'Get-AicLanPortsInfo', 'Test-AicLanPorts', 'Get-AicLanAddress', 'Set-AicLanNetworkPrivate', 'Register-AicLogSink', 'Unregister-AicLogSink', 'Show-AiCage')
}
$AicModuleText = $AicModuleBlock.ToString()
$AicLoader = 'New-Module -Name AiCage -ArgumentList $AicToolRoot -ScriptBlock ([scriptblock]::Create($AicModuleText)) | Import-Module -Force'

if ($Console) {
    . ([scriptblock]::Create($AicLoader))
    Show-AiCage
    $u = Get-AicLatestVersion -TimeoutSec 5
    if ($u -and $u.Newer) { Write-Host "`nTerrarium $($u.Latest) is available (you have $($u.Current)): $($u.DownloadUrl)" -ForegroundColor Yellow }
    return
}

# =============================================================================================
# Part 2: the window
# =============================================================================================
# Terrarium - window for creating and managing the VMs. Started by Terrarium.cmd (as Administrator).
# The GUI is a thin layer: every action is an AiCage module command, run in a background
# runspace so the window stays responsive, with its log lines streamed into the log panel.
# ASCII only: Windows PowerShell 5.1 reads BOM-less files as ANSI.

$ErrorActionPreference = 'Stop'
# $AicLoader is the code that loads the AiCage commands, in this runspace and in the worker.
# Terrarium.ps1 (single-file build) sets it, together with $AicToolRoot and $AicModuleText.
if (-not (Get-Variable -Name AicLoader -ErrorAction SilentlyContinue)) {
    $here = Split-Path -Parent $MyInvocation.MyCommand.Path      # the AiCage module folder
    $AicToolRoot = Split-Path $here -Parent
    $AicModuleText = ''
    $AicLoader = "Import-Module '$((Join-Path $here 'AiCage.psd1') -replace "'", "''")' -Force"
}

function Show-Fatal([string]$Text) {
    try { Add-Content -LiteralPath (Join-Path $AicToolRoot 'logs\gui-crash.log') -Value ("{0} {1}" -f (Get-Date -Format s), $Text) } catch { }
    [System.Windows.MessageBox]::Show($Text, 'Terrarium', 'OK', 'Error') | Out-Null
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

try {
    . ([scriptblock]::Create($AicLoader))
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Show-Fatal 'Terrarium needs Administrator rights. Start it with Terrarium.cmd (it asks for them).'
        return
    }
} catch {
    Show-Fatal "Terrarium could not start: $($_.Exception.Message)"
    return
}

# ---------------------------------------------------------------------------------------------
# XAML
# ---------------------------------------------------------------------------------------------

$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Terrarium - the AI cage" Width="1180" Height="740" MinWidth="820" MinHeight="520"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13" Background="#F5F6F8">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="MinWidth" Value="70"/>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#1F6FEB"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="BorderBrush" Value="#1A5FCC"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <!-- Cells that can be changed: plain text, or a control while the list's Tag is "edit" (Edit mode). -->
    <Style x:Key="CellText" TargetType="TextBlock">
      <Style.Triggers>
        <DataTrigger Binding="{Binding Tag, RelativeSource={RelativeSource AncestorType=ListView}}" Value="edit">
          <Setter Property="Visibility" Value="Collapsed"/>
        </DataTrigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="CellEdit" TargetType="Control">
      <Setter Property="Visibility" Value="Collapsed"/>
      <Style.Triggers>
        <DataTrigger Binding="{Binding Tag, RelativeSource={RelativeSource AncestorType=ListView}}" Value="edit">
          <Setter Property="Visibility" Value="Visible"/>
        </DataTrigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>
  <Grid Margin="16,12,16,12">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*" MinHeight="120"/>
      <RowDefinition Height="8"/>
      <RowDefinition Height="240" MinHeight="80"/>
    </Grid.RowDefinitions>

    <DockPanel Grid.Row="0" Margin="0,0,0,10">
      <TextBlock x:Name="VersionText" DockPanel.Dock="Right" Foreground="#6B7280" VerticalAlignment="Bottom"/>
      <StackPanel>
        <TextBlock FontSize="22" Foreground="#111827"><Run Text="Terrarium" FontWeight="SemiBold"/><Run Text="  the AI cage" Foreground="#6B7280" FontSize="15"/></TextBlock>
        <TextBlock Text="Isolated Debian VMs for AI agents: the internet yes, your files and your network no." Foreground="#6B7280"/>
      </StackPanel>
    </DockPanel>

    <Border Grid.Row="1" x:Name="Banner" CornerRadius="6" Padding="12,8" Margin="0,0,0,10"
            Background="#EEF2F7" BorderBrush="#D0D7E2" BorderThickness="1">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnFix" Content="Fix problems" Visibility="Collapsed" Style="{StaticResource Primary}"/>
          <Button x:Name="BtnRecheck" Content="Check again" Margin="0"/>
        </StackPanel>
        <StackPanel VerticalAlignment="Center">
          <TextBlock x:Name="BannerTitle" FontWeight="SemiBold" Text="Checking this laptop..."/>
          <TextBlock x:Name="BannerDetail" TextWrapping="Wrap" Foreground="#4B5563" Visibility="Collapsed" Margin="0,2,12,0"/>
        </StackPanel>
      </DockPanel>
    </Border>

    <DockPanel Grid.Row="2" Margin="0,0,0,8">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
        <TextBlock x:Name="BusyText" Foreground="#374151" VerticalAlignment="Center" Margin="0,0,8,0"/>
        <ProgressBar x:Name="BusyBar" Width="110" Height="6" IsIndeterminate="True" Visibility="Collapsed"/>
      </StackPanel>
      <WrapPanel>
        <Button x:Name="BtnNew" Content="+ New VM" Style="{StaticResource Primary}"/>
        <Button x:Name="BtnStart" Content="Start"/>
        <Button x:Name="BtnStop" Content="Stop"/>
        <Button x:Name="BtnTerminal" Content="Terminal" Margin="0" ToolTip="Open a command line in the VM (no password needed)"/>
        <Button x:Name="TerminalChoice" MinWidth="0" Padding="5,5" Margin="1,0,6,0"
                ToolTip="Choose the program: Windows terminal or PuTTY (remembered in data\settings.json)">
          <Path Data="M0,0 L8,0 L4,5 Z" Fill="#374151" VerticalAlignment="Center"/>
          <Button.ContextMenu>
            <ContextMenu>
              <MenuItem Header="Terminal (Windows terminal)" Tag="Terminal" IsCheckable="True"/>
              <MenuItem Header="PuTTY" Tag="PuTTY" IsCheckable="True"/>
            </ContextMenu>
          </Button.ContextMenu>
        </Button>
        <Button x:Name="BtnDesktop" Content="Desktop" Margin="0" ToolTip="Open the VM's graphical desktop in Remote Desktop (install it under Settings - Advanced)"/>
        <Button x:Name="DesktopChoice" MinWidth="0" Padding="5,5" Margin="1,0,6,0"
                ToolTip="Size of the desktop: a window that fits this screen, full screen or a fixed size (for each VM)">
          <Path Data="M0,0 L8,0 L4,5 Z" Fill="#374151" VerticalAlignment="Center"/>
          <Button.ContextMenu>
            <ContextMenu>
              <MenuItem Header="Fit this screen (window)" Tag="Fit" IsCheckable="True"/>
              <MenuItem Header="Full screen" Tag="Full" IsCheckable="True"/>
              <Separator/>
              <MenuItem Header="1280 x 720" Tag="1280x720" IsCheckable="True"/>
              <MenuItem Header="1600 x 900" Tag="1600x900" IsCheckable="True"/>
              <MenuItem Header="1920 x 1080" Tag="1920x1080" IsCheckable="True"/>
              <MenuItem Header="2560 x 1440" Tag="2560x1440" IsCheckable="True"/>
              <Separator/>
              <MenuItem Header="Other size..." Tag="Other" IsCheckable="True"/>
            </ContextMenu>
          </Button.ContextMenu>
        </Button>
        <Button x:Name="BtnFolder" Content="Shared folders" ToolTip="Open the VM's shared folders in Explorer"/>
        <Button x:Name="BtnScreen" Content="Screen" ToolTip="Show the VM's screen (Hyper-V console)"/>
        <Button x:Name="BtnTest" Content="Test and secure" ToolTip="Check what the VM can reach; repair or quarantine it if something is open"/>
        <Button x:Name="BtnDiagnose" Content="Diagnose" ToolTip="Find out why the VM does not answer - or why it did not, before its last restart"/>
        <Button x:Name="BtnSettings" Content="Settings"/>
        <Button x:Name="BtnRemove" Content="Remove"/>
      </WrapPanel>
    </DockPanel>

    <DockPanel Grid.Row="3">
      <StackPanel DockPanel.Dock="Top" Orientation="Horizontal" Margin="0,0,0,6">
        <CheckBox x:Name="EditBox" Content="Edit mode" VerticalAlignment="Center" Margin="0,4,18,4"
                  ToolTip="Change CPUs, Starts with Windows and Network of your VMs right in the list. Off at every start, so that nothing is changed by a stray click."/>
        <CheckBox x:Name="AutoApplyBox" Visibility="Collapsed" Content="Auto-apply" VerticalAlignment="Center" Margin="0,4,12,4" ToolTipService.ShowDuration="60000">
          <CheckBox.ToolTip>
            <TextBlock MaxWidth="420" TextWrapping="Wrap">Only for what you change in the table below: Starts with Windows, CPUs and Network.<LineBreak/><LineBreak/>On: every change is applied at once. You can go on changing other cells meanwhile; they follow one after the other.<LineBreak/>Off: changes wait until you click Apply, then all of them are applied together.<LineBreak/><LineBreak/>The Settings window is not affected: it always applies its changes with its own Apply button.</TextBlock>
          </CheckBox.ToolTip>
        </CheckBox>
        <Button x:Name="BtnTableApply" Content="Apply" Style="{StaticResource Primary}" Visibility="Collapsed" ToolTip="Apply the changes made in the table"/>
      </StackPanel>
      <Grid>
      <ListView x:Name="VmList" SelectionMode="Single" Background="White" BorderBrush="#D0D7E2">
        <ListView.View>
          <GridView>
            <GridViewColumn Header="Name" Width="120" DisplayMemberBinding="{Binding Name}"/>
            <GridViewColumn Header="State" Width="85" DisplayMemberBinding="{Binding State}"/>
            <GridViewColumn Header="Health" Width="105">
              <GridViewColumn.CellTemplate>
                <DataTemplate>
                  <TextBlock Text="{Binding Health}" Foreground="{Binding HealthBrush}" FontWeight="SemiBold"/>
                </DataTemplate>
              </GridViewColumn.CellTemplate>
            </GridViewColumn>
            <GridViewColumn Header="Address" Width="115" DisplayMemberBinding="{Binding Ip}"/>
            <GridViewColumn Header="Memory now (min-max)" Width="170" DisplayMemberBinding="{Binding Memory}"/>
            <!-- Cells to change: the Tag is the setting's name (see "Changes made in the table"). -->
            <GridViewColumn Header="CPUs" Width="70">
              <GridViewColumn.CellTemplate>
                <DataTemplate>
                  <Grid>
                  <TextBlock Style="{StaticResource CellText}" Text="{Binding Cpu}"/>
                  <ComboBox Style="{StaticResource CellEdit}" Tag="Cpu" Width="54" ItemsSource="{Binding CpuChoices}" SelectedItem="{Binding Cpu, Mode=OneWay}" IsEnabled="{Binding CpuEditable}"
                            ToolTip="{Binding CpuTip}" ToolTipService.ShowOnDisabled="True"/>
                  </Grid>
                </DataTemplate>
              </GridViewColumn.CellTemplate>
            </GridViewColumn>
            <GridViewColumn Header="Starts with Windows" Width="130">
              <GridViewColumn.CellTemplate>
                <DataTemplate>
                  <Grid>
                  <TextBlock Style="{StaticResource CellText}" Text="{Binding AutoStartText}"/>
                  <CheckBox Style="{StaticResource CellEdit}" Tag="AutoStart" IsChecked="{Binding AutoStart, Mode=OneWay}" IsEnabled="{Binding Editable}" Margin="4,0,0,0" VerticalAlignment="Center"/>
                  </Grid>
                </DataTemplate>
              </GridViewColumn.CellTemplate>
            </GridViewColumn>
            <GridViewColumn Header="Network" Width="105">
              <GridViewColumn.CellTemplate>
                <DataTemplate>
                  <Grid>
                  <TextBlock Style="{StaticResource CellText}" Text="{Binding Isolation}"/>
                  <ComboBox Style="{StaticResource CellEdit}" Tag="Isolation" Width="88" ItemsSource="{Binding NetChoices}" SelectedItem="{Binding Isolation, Mode=OneWay}" IsEnabled="{Binding Editable}" ToolTipService.ShowDuration="60000">
                    <ComboBox.ToolTip>
                      <TextBlock MaxWidth="420" TextWrapping="Wrap">Isolated: no internet and no local network; the VM sees only the other Isolated VMs.<LineBreak/>Strict: the internet, but no local network and no other VM.<LineBreak/>Open: the internet and the local network.</TextBlock>
                    </ComboBox.ToolTip>
                  </ComboBox>
                  </Grid>
                </DataTemplate>
              </GridViewColumn.CellTemplate>
            </GridViewColumn>
            <GridViewColumn Header="Ports" Width="130" DisplayMemberBinding="{Binding Ports}"/>
            <GridViewColumn Header="Risks" Width="190">
              <GridViewColumn.CellTemplate>
                <DataTemplate>
                  <TextBlock Text="{Binding Risks}" Foreground="#9A6700" ToolTip="Settings that give this VM more than the safe defaults - SECURITY.md explains each"/>
                </DataTemplate>
              </GridViewColumn.CellTemplate>
            </GridViewColumn>
            <GridViewColumn Header="Shared folders" Width="260" DisplayMemberBinding="{Binding SharedFolder}"/>
            <GridViewColumn Header="Stored in" Width="200" DisplayMemberBinding="{Binding StoredIn}"/>
          </GridView>
        </ListView.View>
      </ListView>
      <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False">
        <TextBlock x:Name="EmptyText" Text="Looking for your VMs..." HorizontalAlignment="Center" Foreground="#6B7280"/>
        <ProgressBar x:Name="EmptyBar" Width="220" Height="6" Margin="0,10,0,0" IsIndeterminate="True"/>
      </StackPanel>
      </Grid>
    </DockPanel>

    <GridSplitter Grid.Row="4" HorizontalAlignment="Stretch" VerticalAlignment="Stretch" Background="Transparent" ResizeDirection="Rows"/>

    <DockPanel Grid.Row="5">
      <DockPanel DockPanel.Dock="Top" Margin="0,0,0,4">
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
          <Button x:Name="BtnCopyLog" Content="Copy"/>
          <Button x:Name="BtnOpenLog" Content="Open log file"/>
          <Button x:Name="BtnLogFolder" Content="Logs folder"/>
          <Button x:Name="BtnClearLog" Content="Clear" Margin="0"/>
        </StackPanel>
        <TextBlock Text="Log" FontWeight="SemiBold" VerticalAlignment="Center"/>
      </DockPanel>
      <ListBox x:Name="LogList" FontFamily="Consolas" FontSize="12" Background="White" BorderBrush="#D0D7E2"
               VirtualizingStackPanel.IsVirtualizing="True" VirtualizingStackPanel.VirtualizationMode="Recycling"
               ScrollViewer.HorizontalScrollBarVisibility="Auto">
        <ListBox.ItemTemplate>
          <DataTemplate>
            <TextBlock Text="{Binding Text}" Foreground="{Binding Brush}"/>
          </DataTemplate>
        </ListBox.ItemTemplate>
      </ListBox>
    </DockPanel>
  </Grid>
</Window>
'@

$newXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="New VM" Width="660" MinWidth="520" SizeToContent="Height" ResizeMode="CanResizeWithGrip"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="13" Background="White">
  <Window.Resources>
    <Style TargetType="TextBlock" x:Key="Label">
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Margin" Value="0,0,10,0"/>
    </Style>
    <Style TargetType="TextBlock" x:Key="Hint">
      <Setter Property="Foreground" Value="#6B7280"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,2,0,0"/>
    </Style>
    <Style TargetType="TextBox"><Setter Property="Padding" Value="4,3"/></Style>
    <Style TargetType="ComboBox"><Setter Property="Padding" Value="6,3"/></Style>
    <Style TargetType="Button"><Setter Property="Padding" Value="12,4"/></Style>
    <!-- What an option opens up for the VM; see SECURITY.md. -->
    <Style TargetType="TextBlock" x:Key="Risk" BasedOn="{StaticResource Hint}">
      <Setter Property="Foreground" Value="#9A6700"/>
    </Style>
    <BooleanToVisibilityConverter x:Key="B2V"/>
  </Window.Resources>
  <!-- Buttons stay visible; the rest scrolls when the window would be taller than the screen. -->
  <DockPanel>
    <StackPanel DockPanel.Dock="Bottom" Margin="20,0,20,16">
      <TextBlock x:Name="ErrorText" Foreground="#C62828" TextWrapping="Wrap" Margin="0,10,0,0" Visibility="Collapsed"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
        <Button x:Name="BtnOk" Content="Create VM" IsDefault="True" Margin="0,0,8,0" Background="#1F6FEB" Foreground="White" FontWeight="SemiBold"/>
        <Button x:Name="BtnCancel" Content="Cancel" IsCancel="True"/>
      </StackPanel>
    </StackPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel Margin="20,16,20,4">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="160"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <TextBlock Grid.Row="0" Style="{StaticResource Label}" Text="Name"/>
          <StackPanel Grid.Row="0" Grid.Column="1">
            <TextBox x:Name="NameBox"/>
            <TextBlock Style="{StaticResource Hint}" Text="Lowercase letters, digits and dashes, up to 16 characters."/>
          </StackPanel>

          <TextBlock Grid.Row="2" Style="{StaticResource Label}" Text="Shared folders" VerticalAlignment="Top"/>
          <StackPanel Grid.Row="2" Grid.Column="1">
            <CheckBox x:Name="ShareBox" IsChecked="True" Margin="0,0,0,6"><TextBlock Text="Share folders of this laptop with the VM" TextWrapping="Wrap"/></CheckBox>
            <StackPanel IsEnabled="{Binding IsChecked, ElementName=ShareBox}">
              <StackPanel x:Name="ShareRows"/>
              <Button x:Name="BtnAddShare" Content="Add another folder..." HorizontalAlignment="Left"/>
              <TextBlock Style="{StaticResource Hint}" Text="The only folders of this laptop the VM can see: the first as ~/shared, the others under the name you choose. Read-only: the VM may only read that folder. Put nothing there the AI must not read."/>
              <TextBlock x:Name="FolderWarn" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed"/>
              <TextBlock Style="{StaticResource Risk}" Text="Risk: what the AI writes here can run on Windows when you open or use it - scripts, shortcuts, git hooks, VS Code tasks. Treat it like a download from the internet. Read-only is safer."/>
            </StackPanel>
            <TextBlock x:Name="NoShareHint" Style="{StaticResource Hint}" Visibility="Collapsed"
                       Text="No shared folder: the VM sees no file of this laptop and cannot reach its file sharing at all. Settings can add folders later."/>
          </StackPanel>

          <TextBlock Grid.Row="4" Style="{StaticResource Label}" Text="Linux user"/>
          <TextBox Grid.Row="4" Grid.Column="1" x:Name="UserBox"/>

          <TextBlock Grid.Row="6" Style="{StaticResource Label}" Text="Password"/>
          <StackPanel Grid.Row="6" Grid.Column="1">
            <TextBox x:Name="PassBox"/>
            <TextBlock Style="{StaticResource Hint}" Text="For sudo, PuTTY and the Desktop. The Terminal button logs in with a key, no password needed. Every program on this laptop can try it over SSH - if others use this laptop, choose more than 'ai'."/>
          </StackPanel>

          <TextBlock Grid.Row="8" Style="{StaticResource Label}" Text="Memory (MB)"/>
          <StackPanel Grid.Row="8" Grid.Column="1">
            <StackPanel Orientation="Horizontal">
              <TextBlock Text="at least" VerticalAlignment="Center" Margin="0,0,6,0"/>
              <ComboBox x:Name="MinMemBox" Width="90" IsEditable="True"/>
              <TextBlock Text="at most" VerticalAlignment="Center" Margin="14,0,6,0"/>
              <ComboBox x:Name="MaxMemBox" Width="90" IsEditable="True"/>
            </StackPanel>
            <TextBlock Style="{StaticResource Hint}" Text="The VM takes what it needs between the two. Below 1024 MB, Hyper-V may squeeze a busy VM until it freezes."/>
          </StackPanel>

          <TextBlock Grid.Row="10" Style="{StaticResource Label}" Text="Processors / disk"/>
          <StackPanel Grid.Row="10" Grid.Column="1" Orientation="Horizontal">
            <ComboBox x:Name="CpuBox" Width="60"/>
            <TextBlock Text="CPUs" VerticalAlignment="Center" Margin="6,0,18,0"/>
            <ComboBox x:Name="DiskBox" Width="70" IsEditable="True"/>
            <TextBlock Text="GB disk (grows as needed)" VerticalAlignment="Center" Margin="6,0,0,0"/>
          </StackPanel>

          <TextBlock Grid.Row="12" Style="{StaticResource Label}" Text="Startup"/>
          <CheckBox Grid.Row="12" Grid.Column="1" x:Name="AutoBox" Content="Start automatically with Windows" VerticalAlignment="Center"/>

          <TextBlock Grid.Row="14" Style="{StaticResource Label}" Text="Network" VerticalAlignment="Top"/>
          <StackPanel Grid.Row="14" Grid.Column="1">
            <RadioButton x:Name="IsolatedBox" GroupName="Iso"><TextBlock Text="Isolated: no internet, no local network - only the other Isolated VMs" TextWrapping="Wrap"/></RadioButton>
            <TextBlock Style="{StaticResource Hint}" Visibility="{Binding IsChecked, ElementName=IsolatedBox, Converter={StaticResource B2V}}"
                       Text="The VM is set up with the internet (packages, programs, setup script) and cut off when that is done. AI agents that need an online service, like Claude Code or Codex, do not work in it. This laptop reaches the VM as usual."/>
            <RadioButton x:Name="StrictBox" GroupName="Iso" Margin="0,4,0,0"><TextBlock Text="Strict (recommended): internet only - no home, office or cowork network" TextWrapping="Wrap"/></RadioButton>
            <RadioButton x:Name="OpenBox" GroupName="Iso" Margin="0,4,0,0"><TextBlock Text="Open: the VM may also reach the local network" TextWrapping="Wrap"/></RadioButton>
            <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=OpenBox, Converter={StaticResource B2V}}"
                       Text="Risk: the AI can then reach your router, printers, NAS, smart devices and other computers - and the office network when you are there."/>
          </StackPanel>

          <TextBlock Grid.Row="16" Style="{StaticResource Label}" Text="Ports" VerticalAlignment="Top" Margin="0,4,10,0"/>
          <StackPanel Grid.Row="16" Grid.Column="1">
            <TextBox x:Name="PortsBox"/>
            <TextBlock Style="{StaticResource Hint}" Text="Optional, e.g. 8080, 5432, 3000:80 (laptop:VM). Apps on this laptop then reach the VM's services (e.g. Docker containers) as localhost:8080; the local network does not. TCP only. For other computers on your network too: Settings - Ports - Also my network, once the VM is made."/>
            <TextBlock Style="{StaticResource Risk}" Text="Risk: browsers treat all of localhost as one site - a page from the VM on localhost gets the cookies of your other local apps. To just look at a page, open http://&lt;VM address&gt;:&lt;port&gt; instead."/>
          </StackPanel>
        </Grid>

        <Expander Header="Advanced" Margin="0,14,0,0">
          <Grid Margin="0,8,0,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="160"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/><RowDefinition Height="8"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="8"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="8"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="8"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="8"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <TextBlock Grid.Row="0" Style="{StaticResource Label}" Text="Install" VerticalAlignment="Top"/>
            <StackPanel Grid.Row="0" Grid.Column="1">
              <WrapPanel>
                <CheckBox x:Name="ToolDocker" Content="Docker" Margin="0,0,18,0"/>
                <CheckBox x:Name="ToolClaudeCode" Content="Claude Code" Margin="0,0,18,0"/>
                <CheckBox x:Name="ToolCodex" Content="Codex" Margin="0,0,18,0"/>
                <CheckBox x:Name="ToolDesktop" Content="Desktop (XFCE)" Margin="0,0,6,0"/>
                <CheckBox x:Name="SoundBox" Content="with sound" Margin="0,0,10,0" IsEnabled="{Binding IsChecked, ElementName=ToolDesktop}"/>
                <CheckBox x:Name="ClipBox" Content="with clipboard" Margin="0,0,18,0" IsEnabled="{Binding IsChecked, ElementName=ToolDesktop}"/>
              </WrapPanel>
              <TextBlock Style="{StaticResource Hint}" Text="Installed from the official sources after the first boot (a few minutes more). Desktop: a light graphical desktop with Firefox, opened with the Desktop button (Remote Desktop); about 1 GB. With sound, the VM's sound plays on this laptop (the microphone is never shared)."/>
              <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=ToolDesktop, Converter={StaticResource B2V}}"
                         Text="Desktop: Remote Desktop shares no drives or printers, and the clipboard only if you tick it. The VM can draw anything in that window - never type your Windows password there."/>
              <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=SoundBox, Converter={StaticResource B2V}}"
                         Text="Risk (low): sound is one more data stream from the VM into Windows' Remote Desktop program. Leave it off unless you need it."/>
              <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=ClipBox, Converter={StaticResource B2V}}"
                         Text="Risk: the clipboard works both ways - the VM can read what you copy on Windows (often passwords) and put text into your clipboard."/>
            </StackPanel>
            <TextBlock Grid.Row="2" Style="{StaticResource Label}" Text="Stored in" VerticalAlignment="Top"/>
            <StackPanel Grid.Row="2" Grid.Column="1">
              <RadioButton x:Name="LocHomeBox" GroupName="Loc"/>
              <RadioButton x:Name="LocProgramBox" GroupName="Loc" Margin="0,4,0,0"/>
              <TextBlock Style="{StaticResource Hint}" Text="Where the VM's disk (a few GB), key and settings live. Terrarium finds VMs in both places."/>
            </StackPanel>
            <TextBlock Grid.Row="4" Style="{StaticResource Label}" Text="Extra packages"/>
            <StackPanel Grid.Row="4" Grid.Column="1">
              <TextBox x:Name="PkgBox"/>
              <TextBlock Style="{StaticResource Hint}" Text="Debian packages, separated by spaces, e.g. nodejs npm python3-pip"/>
            </StackPanel>
            <TextBlock Grid.Row="6" Style="{StaticResource Label}" Text="Setup script"/>
            <StackPanel Grid.Row="6" Grid.Column="1">
              <DockPanel>
                <Button x:Name="BtnScript" DockPanel.Dock="Right" Content="Browse..." Margin="6,0,0,0"/>
                <TextBox x:Name="ScriptBox"/>
              </DockPanel>
              <TextBlock Style="{StaticResource Hint}" Text="Optional bash script, run once as root at the end of the first boot."/>
            </StackPanel>
            <TextBlock Grid.Row="8" Style="{StaticResource Label}" Text="Time zone"/>
            <StackPanel Grid.Row="8" Grid.Column="1">
              <TextBox x:Name="TzBox"/>
              <TextBlock Style="{StaticResource Hint}" Text="Empty: same as Windows. Otherwise e.g. Europe/Warsaw"/>
            </StackPanel>
            <TextBlock Grid.Row="10" Style="{StaticResource Label}" Text="Keyboard"/>
            <StackPanel Grid.Row="10" Grid.Column="1">
              <TextBox x:Name="KbBox"/>
              <TextBlock Style="{StaticResource Hint}" Text="Empty: same as Windows. Only matters on the VM's screen, not in the terminal."/>
            </StackPanel>
          </Grid>
        </Expander>

      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@

$settingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="VM settings" Width="640" MinWidth="520" SizeToContent="Height" ResizeMode="CanResizeWithGrip"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="13" Background="White">
  <Window.Resources>
    <Style TargetType="TextBlock" x:Key="Label">
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Margin" Value="0,0,10,0"/>
    </Style>
    <Style TargetType="TextBlock" x:Key="Hint">
      <Setter Property="Foreground" Value="#6B7280"/>
      <Setter Property="FontSize" Value="11.5"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,2,0,0"/>
    </Style>
    <Style TargetType="ComboBox"><Setter Property="Padding" Value="6,3"/></Style>
    <Style TargetType="Button"><Setter Property="Padding" Value="12,4"/></Style>
    <!-- What an option opens up for the VM; see SECURITY.md. -->
    <Style TargetType="TextBlock" x:Key="Risk" BasedOn="{StaticResource Hint}">
      <Setter Property="Foreground" Value="#9A6700"/>
    </Style>
    <!-- Next to a closed section: what is set in it, two lines at most (all of it in the tooltip). -->
    <Style TargetType="TextBlock" x:Key="Summary">
      <Setter Property="Foreground" Value="#6B7280"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
      <Setter Property="LineHeight" Value="18"/>
      <Setter Property="LineStackingStrategy" Value="BlockLineHeight"/>
      <Setter Property="MaxHeight" Value="36"/>
    </Style>
    <BooleanToVisibilityConverter x:Key="B2V"/>
  </Window.Resources>
  <!-- Buttons stay visible; the rest scrolls when the window would be taller than the screen. -->
  <DockPanel>
    <StackPanel DockPanel.Dock="Bottom" Margin="20,0,20,16">
      <TextBlock x:Name="ErrorText" Foreground="#C62828" TextWrapping="Wrap" Margin="0,10,0,0" Visibility="Collapsed"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
        <Button x:Name="BtnOk" Content="Apply" IsDefault="True" Margin="0,0,8,0" Background="#1F6FEB" Foreground="White" FontWeight="SemiBold"/>
        <Button x:Name="BtnCancel" Content="Cancel" IsCancel="True"/>
      </StackPanel>
    </StackPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
      <StackPanel Margin="20,16,20,4">
        <TextBlock x:Name="TitleText" FontSize="16" FontWeight="SemiBold" Margin="0,0,0,12"/>
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="150"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock Grid.Row="0" Style="{StaticResource Label}" Text="Memory (MB)"/>
          <StackPanel Grid.Row="0" Grid.Column="1" Orientation="Horizontal">
            <TextBlock Text="at least" VerticalAlignment="Center" Margin="0,0,6,0"/>
            <ComboBox x:Name="MinMemBox" Width="90" IsEditable="True"/>
            <TextBlock Text="at most" VerticalAlignment="Center" Margin="14,0,6,0"/>
            <ComboBox x:Name="MaxMemBox" Width="90" IsEditable="True"/>
          </StackPanel>
          <TextBlock Grid.Row="2" Style="{StaticResource Label}" Text="Processors"/>
          <StackPanel Grid.Row="2" Grid.Column="1">
            <ComboBox x:Name="CpuBox" Width="60" HorizontalAlignment="Left"/>
            <TextBlock x:Name="CpuHint" Style="{StaticResource Hint}" Text="Stop the VM to change this." Visibility="Collapsed"/>
          </StackPanel>
          <TextBlock Grid.Row="4" Style="{StaticResource Label}" Text="Startup"/>
          <CheckBox Grid.Row="4" Grid.Column="1" x:Name="AutoBox" Content="Start automatically with Windows" VerticalAlignment="Center"/>
          <Expander Grid.Row="6" Grid.ColumnSpan="2" x:Name="NetSection">
            <Expander.Header>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="126"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="Network"/>
                <TextBlock Grid.Column="1" x:Name="NetSummary" Style="{StaticResource Summary}"/>
              </Grid>
            </Expander.Header>
          <StackPanel Margin="150,6,0,4">
            <RadioButton x:Name="IsolatedBox" GroupName="Iso" Content="Isolated: no internet, only the other Isolated VMs"/>
            <TextBlock Style="{StaticResource Hint}" Visibility="{Binding IsChecked, ElementName=IsolatedBox, Converter={StaticResource B2V}}"
                       Text="Isolated VMs see each other completely (all ports, ping); the internet, the local network and all other VMs are blocked. AI agents that need an online service, like Claude Code or Codex, stop working in it. This laptop reaches the VM as usual."/>
            <RadioButton x:Name="StrictBox" GroupName="Iso" Margin="0,4,0,0" Content="Strict (recommended): internet only"/>
            <RadioButton x:Name="OpenBox" GroupName="Iso" Content="Open: may also reach the local network" Margin="0,4,0,0"/>
            <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=OpenBox, Converter={StaticResource B2V}}"
                       Text="Risk: the AI can then reach your router, printers, NAS, smart devices and other computers - and the office network when you are there."/>
            <TextBlock Text="May also connect to" Margin="0,8,0,3"/>
            <TextBox x:Name="AllowBox" Padding="4,3" AcceptsReturn="True" MinLines="2" MaxLines="6" VerticalScrollBarVisibility="Auto"/>
            <TextBlock x:Name="AllowHint" Style="{StaticResource Hint}"/>
            <TextBlock x:Name="AllowRisk" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed" Text="Risk: the AI can use everything these ports offer - guess passwords, attack old software - and once it is logged in on another computer or VM, it can do and reach whatever that login can."/>
          </StackPanel>
          </Expander>
          <Expander Grid.Row="8" Grid.ColumnSpan="2" x:Name="ShareSection">
            <Expander.Header>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="126"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="Shared folders"/>
                <TextBlock Grid.Column="1" x:Name="ShareSummary" Style="{StaticResource Summary}"/>
              </Grid>
            </Expander.Header>
          <StackPanel Margin="150,6,0,4">
            <CheckBox x:Name="ShareBox" Margin="0,4,0,6"><TextBlock Text="Share folders of this laptop with the VM" TextWrapping="Wrap"/></CheckBox>
            <StackPanel IsEnabled="{Binding IsChecked, ElementName=ShareBox}">
              <StackPanel x:Name="ShareRows"/>
              <Button x:Name="BtnAddShare" Content="Add another folder..." HorizontalAlignment="Left"/>
              <TextBlock x:Name="FolderHint" Style="{StaticResource Hint}" Text="Files stay where they are: choosing another folder only changes what the VM sees under that name. Remove takes a folder away from the VM, not from the laptop."/>
              <TextBlock x:Name="FolderWarn" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed"/>
              <TextBlock Style="{StaticResource Risk}" Text="Risk: what the AI writes here can run on Windows when you open or use it - scripts, shortcuts, git hooks, VS Code tasks. Read-only is safer."/>
            </StackPanel>
            <TextBlock x:Name="NoShareHint" Style="{StaticResource Hint}" Visibility="Collapsed"
                       Text="No shared folder: the VM sees no file of this laptop and cannot reach its file sharing at all. Adding one needs the VM running."/>
          </StackPanel>
          </Expander>
          <Expander Grid.Row="10" Grid.ColumnSpan="2" x:Name="PortsSection">
            <Expander.Header>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="126"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="Ports"/>
                <TextBlock Grid.Column="1" x:Name="PortsSummary" Style="{StaticResource Summary}"/>
              </Grid>
            </Expander.Header>
          <StackPanel Margin="150,6,0,4">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/><RowDefinition Height="6"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>
              <TextBlock Grid.Row="0" Text="Only this laptop" VerticalAlignment="Center" Margin="20,0,10,0"/>
              <TextBox Grid.Row="0" Grid.Column="1" x:Name="PortsBox" Padding="4,3"/>
              <CheckBox Grid.Row="2" x:Name="NetPortsBox" Content="Also my network" VerticalAlignment="Center" Margin="0,0,10,0"
                        ToolTip="Other computers on your network open these ports as http://&lt;laptop name&gt;:&lt;port&gt;. Untick to close them; the list is kept."/>
              <TextBox Grid.Row="2" Grid.Column="1" x:Name="NetPortsText" Padding="4,3"/>
            </Grid>
            <TextBlock Style="{StaticResource Hint}" Text="e.g. 8080, 5432, 3000:80 (laptop:VM). Only this laptop: apps here reach them as localhost:8080. Also my network: other computers too, and localhost works as well - so list a port in one box only. Empty: none."/>
            <TextBlock x:Name="NetPortsHint" Style="{StaticResource Hint}" Visibility="Collapsed"/>
            <TextBlock x:Name="NetWarn" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed"/>
            <Button x:Name="NetPrivateBtn" HorizontalAlignment="Left" Margin="0,4,0,0" Visibility="Collapsed"/>
            <TextBlock Style="{StaticResource Risk}" Text="Risk: a page from the VM on localhost gets the cookies of your other local apps. To just look at a page, open http://&lt;VM address&gt;:&lt;port&gt; instead."/>
            <TextBlock x:Name="NetPortsRisk" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed" Text="Risk: anyone on your network can open the network ports, and the AI controls what answers there - e.g. a page that asks for a password. Only on networks Windows calls Private or Domain; the VM still cannot open connections into your network."/>
          </StackPanel>
          </Expander>
        </Grid>
        <Expander Header="Advanced" Margin="0,14,0,0">
          <Grid Margin="0,8,0,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="150"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
              <RowDefinition Height="Auto"/><RowDefinition Height="10"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <TextBlock Grid.Row="0" Style="{StaticResource Label}" Text="Install" VerticalAlignment="Top"/>
            <StackPanel Grid.Row="0" Grid.Column="1">
              <WrapPanel>
                <CheckBox x:Name="ToolDocker" Content="Docker" Margin="0,0,18,4"/>
                <CheckBox x:Name="ToolClaudeCode" Content="Claude Code" Margin="0,0,18,4"/>
                <CheckBox x:Name="ToolCodex" Content="Codex" Margin="0,0,18,4"/>
                <CheckBox x:Name="ToolDesktop" Content="Desktop (XFCE)" Margin="0,0,6,4"/>
                <CheckBox x:Name="SoundBox" Content="with sound" Margin="0,0,10,4" IsEnabled="{Binding IsChecked, ElementName=ToolDesktop}"/>
                <CheckBox x:Name="ClipBox" Content="with clipboard" Margin="0,0,18,4" IsEnabled="{Binding IsChecked, ElementName=ToolDesktop}"/>
              </WrapPanel>
              <TextBlock x:Name="ToolHint" Style="{StaticResource Hint}" Text="Tick what to add; it is installed when you click Apply (a few minutes)."/>
              <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=SoundBox, Converter={StaticResource B2V}}"
                         Text="Risk (low): sound is one more data stream from the VM into Windows' Remote Desktop program. Leave it off unless you need it."/>
              <TextBlock Style="{StaticResource Risk}" Visibility="{Binding IsChecked, ElementName=ClipBox, Converter={StaticResource B2V}}"
                         Text="Risk: the clipboard works both ways - the VM can read what you copy on Windows (often passwords) and put text into your clipboard."/>
            </StackPanel>
            <TextBlock Grid.Row="2" Style="{StaticResource Label}" Text="Stored in" VerticalAlignment="Top"/>
            <StackPanel Grid.Row="2" Grid.Column="1">
              <RadioButton x:Name="LocHomeBox" GroupName="Loc"/>
              <RadioButton x:Name="LocProgramBox" GroupName="Loc" Margin="0,4,0,0"/>
              <TextBlock Style="{StaticResource Hint}" Text="Choosing the other place moves the VM's disk, checkpoints and key there. It works while the VM runs; the shared folder stays."/>
            </StackPanel>
            <TextBlock Grid.Row="4" Style="{StaticResource Label}" Text="Desktop size" VerticalAlignment="Top" Margin="0,4,10,0"/>
            <StackPanel Grid.Row="4" Grid.Column="1">
              <ComboBox x:Name="DesktopSizeBox" Width="200" IsEditable="True" HorizontalAlignment="Left"/>
              <TextBlock x:Name="DesktopSizeHint" Style="{StaticResource Hint}" Text="Fit: a window as large as this screen allows. Or type a size, e.g. 1920x1080. From the next Desktop connection; the arrow next to the Desktop button changes it too."/>
            </StackPanel>
            <TextBlock Grid.Row="6" Style="{StaticResource Label}" Text="SSH from the network" VerticalAlignment="Top" Margin="0,2,10,0"/>
            <StackPanel Grid.Row="6" Grid.Column="1">
              <CheckBox x:Name="LanBox"><TextBlock Text="Other computers on my network may log in (PuTTY, ssh)" TextWrapping="Wrap"/></CheckBox>
              <StackPanel x:Name="LanPanel" Visibility="{Binding IsChecked, ElementName=LanBox, Converter={StaticResource B2V}}" Margin="0,6,0,0">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="Laptop port" VerticalAlignment="Center" Margin="0,0,6,0"/>
                  <TextBox x:Name="LanPortBox" Width="60" Padding="4,3"/>
                </StackPanel>
                <TextBlock x:Name="LanHint" Style="{StaticResource Hint}"/>
                <TextBlock x:Name="LanNetWarn" Style="{StaticResource Risk}" Foreground="#C62828" Visibility="Collapsed"/>
                <Button x:Name="LanPrivateBtn" HorizontalAlignment="Left" Margin="0,4,0,0" Visibility="Collapsed"/>
                <TextBlock Style="{StaticResource Risk}" Foreground="#C62828" Text="Risk: anyone on your network can try the Linux password (the default 'ai' is easy to guess - change it in the VM with passwd). The AI is root in the VM and controls what answers on that port, e.g. a fake login. Only on networks Windows calls Private or Domain; the VM still cannot open connections into your network."/>
              </StackPanel>
              <TextBlock x:Name="LanOffHint" Style="{StaticResource Hint}" Text="Off: only this laptop reaches the VM."/>
            </StackPanel>
          </Grid>
        </Expander>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@

function New-WrapText([string]$Text) {
    # Content for a CheckBox or RadioButton that wraps instead of being cut off at the window's edge.
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $Text
    $t.TextWrapping = 'Wrap'
    return $t
}

function Set-DialogFit($Dialog) {
    # Never taller than the screen's work area (the content scrolls instead), and moved up when
    # it grows - e.g. when Advanced is opened - so its buttons stay on screen.
    $wa = [System.Windows.SystemParameters]::WorkArea
    $Dialog.MaxHeight = $wa.Height
    $Dialog.Add_SizeChanged({
        param($w, $e)
        $area = [System.Windows.SystemParameters]::WorkArea
        if ($w.Top + $w.ActualHeight -gt $area.Bottom) { $w.Top = [math]::Max($area.Top, $area.Bottom - $w.ActualHeight) }
        if ($w.Top -lt $area.Top) { $w.Top = $area.Top }
    })
}

function New-Window([string]$Xaml) {
    $reader = New-Object System.Xml.XmlNodeReader ([xml]$Xaml)
    return [Windows.Markup.XamlReader]::Load($reader)
}

function New-Brush([string]$Hex) {
    $b = (New-Object Windows.Media.BrushConverter).ConvertFromString($Hex)
    $b.Freeze()
    return $b
}

# ---------------------------------------------------------------------------------------------
# Main window and state
# ---------------------------------------------------------------------------------------------

$win = New-Window $mainXaml
$ui = @{}
foreach ($n in 'VersionText', 'Banner', 'BtnFix', 'BtnRecheck', 'BannerTitle', 'BannerDetail', 'BusyText', 'BusyBar',
    'BtnNew', 'BtnStart', 'BtnStop', 'BtnTerminal', 'TerminalChoice', 'BtnDesktop', 'DesktopChoice', 'BtnFolder', 'BtnScreen', 'BtnTest', 'BtnDiagnose', 'BtnSettings', 'BtnRemove',
    'EditBox', 'AutoApplyBox', 'BtnTableApply', 'VmList', 'EmptyText', 'EmptyBar', 'BtnCopyLog', 'BtnOpenLog', 'BtnLogFolder', 'BtnClearLog', 'LogList') {
    $ui[$n] = $win.FindName($n)
}

$script:Version = & (Get-Module AiCage) { $script:AicVersion }
$script:Root = (Get-AicConfig).Root
$script:HomeRoot = $script:Root
$script:ProgramRoot = $AicToolRoot.TrimEnd('\')
$ui.VersionText.Text = "version $script:Version  -  data in $script:HomeRoot"

$script:LevelBrush = @{
    Info = New-Brush '#1F2937'; Step = New-Brush '#0B5CAD'; Ok = New-Brush '#1E7B34'; Warn = New-Brush '#9A6700'
    Error = New-Brush '#C62828'; Cmd = New-Brush '#4B6478'; Guest = New-Brush '#8A8F98'; Debug = New-Brush '#8A8F98'
}
$script:HealthBrush = @{ ready = New-Brush '#1E7B34'; quarantined = New-Brush '#C62828'; failed = New-Brush '#C62828'; creating = New-Brush '#9A6700'
    'not responding' = New-Brush '#C62828'; 'memory full' = New-Brush '#9A6700' }
$script:LogItems = New-Object System.Collections.ObjectModel.ObservableCollection[object]
$ui.LogList.ItemsSource = $script:LogItems
$script:VmItems = New-Object System.Collections.ObjectModel.ObservableCollection[object]
$ui.VmList.ItemsSource = $script:VmItems

$script:Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:Op = $null            # the running background operation
$script:HostOk = $false
$script:HostChecked = $false  # until the laptop check is done, an empty list says nothing about VMs
$script:HostFixes = @()
$script:LastRefresh = [datetime]::MinValue
$script:VmSignature = $null
$script:TableEdits = @{}      # changes made in the table, not applied yet: VM name -> @{ setting = value }
$script:TableApplying = @{}   # the ones being applied now

function Add-LogLine([string]$Level, [string]$Message) {
    $prefix = @{ Info = ''; Step = '==> '; Ok = 'ok  '; Warn = '!!  '; Error = 'XX  '; Cmd = '  > '; Guest = '  | '; Debug = '    ' }[$Level]
    if ($null -eq $prefix) { $prefix = '' }
    $brush = $script:LevelBrush[$Level]
    if (-not $brush) { $brush = $script:LevelBrush.Info }
    $item = [pscustomobject]@{ Text = ('{0}  {1}{2}' -f (Get-Date -Format 'HH:mm:ss'), $prefix, $Message); Brush = $brush }
    $script:LogItems.Add($item)
    if ($script:LogItems.Count -gt 6000) { for ($i = 0; $i -lt 1000; $i++) { $script:LogItems.RemoveAt(0) } }
    $ui.LogList.ScrollIntoView($item)
}

# Log lines from commands run in this (UI) runspace, e.g. Connect-AicVm.
Register-AicLogSink -Sink { param($l, $m) Add-LogLine $l $m }

# ---------------------------------------------------------------------------------------------
# Background worker: one runspace, one operation at a time
# ---------------------------------------------------------------------------------------------

$script:Worker = [runspacefactory]::CreateRunspace()
$script:Worker.ApartmentState = 'STA'
$script:Worker.Open()
$script:Worker.SessionStateProxy.SetVariable('AicGuiQueue', $script:Queue)
foreach ($v in 'AicLoader', 'AicToolRoot', 'AicModuleText') { $script:Worker.SessionStateProxy.SetVariable($v, (Get-Variable -Name $v -ValueOnly)) }

function Start-Op {
    # $Script runs in the worker; $Arg is passed to it as its only argument. $OnDone runs here
    # afterwards with ($ok, $output, $errorMessage).
    param([string]$Title, [string]$Script, $Arg, [scriptblock]$OnDone)
    if ($script:Op) { return }
    $ps = [powershell]::Create()
    $ps.Runspace = $script:Worker
    $prelude = @'
$ErrorActionPreference = 'Stop'
if (-not (Get-Module AiCage)) {
    . ([scriptblock]::Create($AicLoader))
    Register-AicLogSink -Sink { param($l, $m) $AicGuiQueue.Enqueue(@($l, $m)) }
}
'@
    [void]$ps.AddScript($prelude + "`n& {`n" + $Script + "`n} @args")
    if ($null -ne $Arg) { [void]$ps.AddArgument($Arg) }
    $script:Op = @{ Ps = $ps; Handle = $ps.BeginInvoke(); Title = $Title; OnDone = $OnDone; Started = Get-Date }
    Update-Buttons
}

function Complete-Op {
    $op = $script:Op
    $ok = $true; $out = $null; $err = $null
    try {
        $out = $op.Ps.EndInvoke($op.Handle)
        if ($op.Ps.Streams.Error.Count -gt 0) {
            foreach ($e in $op.Ps.Streams.Error) { Add-LogLine 'Error' "$e" }
        }
    } catch {
        $ok = $false
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $err = $inner.Message
    }
    $op.Ps.Dispose()
    $script:Op = $null
    Update-Buttons
    if ($op.OnDone) {
        try { & $op.OnDone $ok $out $err } catch { Add-LogLine 'Error' "GUI: $($_.Exception.Message)" }
    } elseif (-not $ok) {
        Add-LogLine 'Error' "$($op.Title) failed: $err"
        [System.Windows.MessageBox]::Show("$($op.Title) failed:`n`n$err`n`nThe log below shows the details.", 'Terrarium', 'OK', 'Error') | Out-Null
    }
    Update-VmList
}

# ---- Newer version: version.txt on GitHub, read in its own runspace (the worker may be busy) ----
$script:UpdateCheck = $null

function Start-UpdateCheck {
    $cfg = Get-AicConfig
    if (-not $cfg.CheckForUpdates) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($u)
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 15
        if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    }).AddArgument($cfg.UpdateUrl)
    $script:UpdateCheck = @{ Ps = $ps; Handle = $ps.BeginInvoke() }
}

function Complete-UpdateCheck {
    $c = $script:UpdateCheck; $script:UpdateCheck = $null
    $text = $null
    try { $text = @($c.Ps.EndInvoke($c.Handle)) -join "`n" } catch { }
    $c.Ps.Dispose()
    $info = $null
    try { $info = ConvertFrom-AicVersionText $text } catch { }
    if (-not $info -or -not $info.Newer) { return }
    Add-LogLine 'Warn' "Terrarium $($info.Latest) is available (you have $($info.Current)): $($info.DownloadUrl)"
    $ui.VersionText.Inlines.Clear()
    $ui.VersionText.Inlines.Add((New-Object Windows.Documents.Run "version $script:Version  -  "))
    $link = New-Object Windows.Documents.Hyperlink
    $link.Inlines.Add((New-Object Windows.Documents.Run "version $($info.Latest) is available - download"))
    $link.NavigateUri = [Uri]$info.DownloadUrl
    $link.FontWeight = 'SemiBold'
    $link.ToolTip = $info.DownloadUrl
    $link.Add_Click({ Start-Process $this.NavigateUri.AbsoluteUri })
    $ui.VersionText.Inlines.Add($link)
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(150)
$timer.Add_Tick({
    $item = $null
    $n = 0
    while ($n -lt 400 -and $script:Queue.TryDequeue([ref]$item)) { Add-LogLine $item[0] $item[1]; $n++ }
    if ($script:UpdateCheck -and $script:UpdateCheck.Handle.IsCompleted) { Complete-UpdateCheck }
    if ($script:Op) {
        $t = (Get-Date) - $script:Op.Started
        $ui.BusyText.Text = '{0}...  {1}:{2:00}' -f $script:Op.Title, [math]::Floor($t.TotalMinutes), $t.Seconds
        if ($script:Op.Handle.IsCompleted -and $script:Queue.IsEmpty) { Complete-Op }
    } elseif ($script:TableEdits.Count -and ($ui.AutoApplyBox.IsChecked -or -not $ui.EditBox.IsChecked)) {
        Start-TableApply
    } elseif (((Get-Date) - $script:LastRefresh).TotalSeconds -ge 5) {
        Update-VmList
    }
})

# ---------------------------------------------------------------------------------------------
# VM list
# ---------------------------------------------------------------------------------------------

function Get-SelectedVm { return $ui.VmList.SelectedItem }

function Get-VmHealth($Vm) {
    # Status from Terrarium, sharpened by what Hyper-V sees right now. No heartbeat long after
    # the start: the VM is stuck (SSH and its screen do not react) - Diagnose tells more.
    $h = "$($Vm.Status)"
    if ($h -ne 'ready' -or $Vm.State -ne 'Running') { return $h }
    if ($Vm.Heartbeat -in 'LostCommunication', 'NoContact', 'Error' -and $Vm.Uptime -and $Vm.Uptime.TotalMinutes -gt 3) { return 'not responding' }
    if ($Vm.MemoryMaxMB -and $Vm.MemoryDemandMB -ge 0.95 * $Vm.MemoryMaxMB) { return 'memory full' }
    return $h
}

function Update-EmptyText([int]$Count) {
    # In the middle of an empty list: still looking, cannot look, or really no VMs.
    $ui.EmptyText.Visibility = if ($Count) { 'Collapsed' } else { 'Visible' }
    $ui.EmptyBar.Visibility = if ($Count -or $script:HostChecked) { 'Collapsed' } else { 'Visible' }
    $ui.EmptyText.Text = if (-not $script:HostChecked) { 'Looking for your VMs...' }
        elseif (-not $script:HostOk) { 'Your VMs cannot be shown until the problems above are fixed.' }
        else { 'No VMs yet. Click "+ New VM" to create one - it takes about 2-3 minutes.' }
}

function Update-VmList {
    # An open dropdown in the table holds the mouse: building the list anew would close it. The
    # timer tries again as soon as the mouse is free.
    if ($null -ne [System.Windows.Input.Mouse]::Captured) { $script:LastRefresh = [datetime]::MinValue; return }
    $script:LastRefresh = Get-Date
    $vms = @()
    if ($script:HostOk) {
        try { $vms = @(Get-AicVm) } catch { }
    }
    Update-EmptyText $vms.Count
    if ($vms.Count) { Remove-StaleTableEdits $vms }
    $sig = ($vms | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}|{10}|{11}|{12}|{13}|{14}' -f $_.Name, $_.State, $_.Status, $_.MemoryMB, $_.MemoryMinMB, $_.MemoryMaxMB, $_.Cpu, $_.AutoStart, $_.Isolation, (Get-ShareSignature $_.Shares), $_.SharedReadOnly,
        (Get-VmHealth $_), ($_.Ports -join ','), ($_.Tools -join ','), "$($_.Sound)$($_.Clipboard)$($_.DesktopSize)$($_.LanSshPort)$($_.LanPorts -join ',')$($_.LanPortList -join ',')$($_.AllowHosts -join ',')" }) -join ';'
    if ($sig -eq $script:VmSignature) { Update-Buttons; return }
    $script:VmSignature = $sig
    $selected = Get-SelectedVm
    $selName = if ($selected) { $selected.Name } else { $null }
    $script:VmItems.Clear()
    foreach ($v in $vms) {
        $health = Get-VmHealth $v
        $brush = $script:HealthBrush[$health]
        if (-not $brush) { $brush = $script:LevelBrush.Info }
        $mem = if ($v.State -eq 'Running') { "$($v.MemoryMB) MB" } else { '-' }
        $item = [pscustomobject]@{
            Name = $v.Name; State = $v.State; Health = $health; HealthBrush = $brush; Ip = $v.Ip
            Memory = "$mem  ($($v.MemoryMinMB)-$($v.MemoryMaxMB))"
            Cpu = $null; AutoStart = $null; AutoStartText = $(if ($v.AutoStart) { 'yes' } else { 'no' }); Isolation = $null      # set below: a change not applied yet stays visible
            CpuChoices = [string[]]@(@(1..[math]::Max(1, [math]::Min(16, $script:HostCpus))) + [int]$v.Cpu | Sort-Object -Unique); NetChoices = [string[]]@('Isolated', 'Strict', 'Open')
            Editable = ($v.State -ne 'missing' -and $v.Status -ne 'creating'); CpuEditable = ($v.State -eq 'Off' -and $v.Status -ne 'creating')
            CpuTip = $(if ($v.State -eq 'Off') { 'Processors of the VM' } else { 'Stop the VM to change this.' })
            SharedFolder = $(if (@($v.Shares).Count) { @($v.Shares | ForEach-Object { $_.Folder }) -join '; ' } else { '(none)' })
            Ports = ((@($v.Ports | ForEach-Object { $h, $g = $_.Split(':'); if ($h -eq $g) { $h } else { "$h>$g" } }) +
                @($v.LanPorts | Where-Object { $_ } | ForEach-Object { $h, $g = $_.Split(':'); if ($h -eq $g) { "$h net" } else { "$h>$g net" } })) -join ', ')
            StoredIn = $(if ($v.Location -eq 'Program') { "program folder" } else { "user folder" }); Risks = (Get-VmRisks $v); Raw = $v
        }
        $item.Cpu = "$(Get-TableValue $item 'Cpu')"
        $item.AutoStart = [bool](Get-TableValue $item 'AutoStart')
        $item.Isolation = "$(Get-TableValue $item 'Isolation')"
        $script:VmItems.Add($item)
        if ($item.Name -eq $selName) { $ui.VmList.SelectedItem = $item }
    }
    if (-not $ui.VmList.SelectedItem -and $script:VmItems.Count -gt 0) { $ui.VmList.SelectedIndex = 0 }
    Update-Buttons
}

function Update-Buttons {
    $busy = [bool]$script:Op
    $v = Get-SelectedVm
    $running = $v -and $v.State -eq 'Running'
    $off = $v -and $v.State -eq 'Off'
    $ui.BtnNew.IsEnabled = -not $busy -and $script:HostOk
    $ui.BtnStart.IsEnabled = -not $busy -and $v -and -not $running
    $ui.BtnStop.IsEnabled = -not $busy -and $running
    $ui.BtnTerminal.IsEnabled = $running
    $ui.BtnDesktop.IsEnabled = $running -and @($v.Raw.Tools) -contains 'Desktop'
    $ui.DesktopChoice.IsEnabled = -not $busy -and $v -and @($v.Raw.Tools) -contains 'Desktop'
    $ui.BtnFolder.IsEnabled = $v -and [bool]@($v.Raw.Shares).Count
    $ui.BtnScreen.IsEnabled = $v -and -not $off
    $ui.BtnTest.IsEnabled = -not $busy -and $running
    $ui.BtnDiagnose.IsEnabled = -not $busy -and $v -and -not $off
    $ui.BtnSettings.IsEnabled = -not $busy -and $v
    $ui.BtnRemove.IsEnabled = -not $busy -and $v
    $ui.BtnFix.IsEnabled = -not $busy
    $ui.BtnRecheck.IsEnabled = -not $busy
    $n = 0
    foreach ($e in $script:TableEdits.Values) { $n += $e.Count }
    $edit = [bool]$ui.EditBox.IsChecked
    $ui.AutoApplyBox.Visibility = if ($edit) { 'Visible' } else { 'Collapsed' }
    $ui.BtnTableApply.Visibility = if ($edit -and -not $ui.AutoApplyBox.IsChecked) { 'Visible' } else { 'Collapsed' }
    $ui.BtnTableApply.IsEnabled = -not $busy -and $n -gt 0
    $ui.BtnTableApply.Content = if ($n) { "Apply ($n)" } else { 'Apply' }
    $ui.BusyBar.Visibility = if ($busy) { 'Visible' } else { 'Collapsed' }
    if (-not $busy) { $ui.BusyText.Text = '' }
}

# ---------------------------------------------------------------------------------------------
# Laptop check banner
# ---------------------------------------------------------------------------------------------

function Set-Banner([string]$Kind, [string]$Title, [string]$Detail) {
    $colors = @{ ok = @('#E8F5E9', '#B7DFB9'); warn = @('#FFF8E1', '#F2D27A'); fail = @('#FDECEA', '#F5B5AE'); info = @('#EEF2F7', '#D0D7E2') }[$Kind]
    $ui.Banner.Background = New-Brush $colors[0]
    $ui.Banner.BorderBrush = New-Brush $colors[1]
    $ui.BannerTitle.Text = $Title
    $ui.BannerDetail.Text = $Detail
    $ui.BannerDetail.Visibility = if ($Detail) { 'Visible' } else { 'Collapsed' }
}

function Start-HostCheck {
    Set-Banner info 'Checking this laptop...' ''
    $script:HostChecked = $false
    Update-EmptyText $script:VmItems.Count
    Start-Op -Title 'Checking this laptop' -Script 'Test-AicHost' -OnDone {
        param($ok, $out, $err)
        $script:HostChecked = $true
        if (-not $ok) { Set-Banner fail 'The laptop check failed' $err; return }
        $res = @($out)
        $fails = @($res | Where-Object { $_.Status -eq 'FAIL' })
        $warns = @($res | Where-Object { $_.Status -eq 'WARN' })
        $script:HostFixes = @($res | Where-Object { $_.Fix } | ForEach-Object { $_ })
        $hv = @($res | Where-Object { $_.Check -like 'Hyper-V*' -or $_.Check -eq 'Hypervisor running' -or $_.Check -eq 'Administrator' } | Where-Object { $_.Status -eq 'FAIL' })
        $script:HostOk = $hv.Count -eq 0
        $lines = @($fails + $warns | ForEach-Object { "- $($_.Check): $($_.Detail)" }) -join "`n"
        if ($fails.Count) { Set-Banner fail "This laptop is not ready: $($fails.Count) problem(s)" $lines }
        elseif ($warns.Count) { Set-Banner warn 'This laptop is ready, with notes' $lines }
        else { Set-Banner ok 'This laptop is ready for Terrarium' '' }
        $ui.BtnFix.Visibility = if ($script:HostFixes.Count) { 'Visible' } else { 'Collapsed' }
        Update-VmList
    }
}

$ui.BtnRecheck.Add_Click({ Start-HostCheck })

$ui.BtnFix.Add_Click({
    if (-not $script:HostFixes.Count) { return }
    $list = ($script:HostFixes | ForEach-Object { "- $($_.Check): $($_.Detail)" }) -join "`n"
    $answer = [System.Windows.MessageBox]::Show("Terrarium will fix:`n`n$list`n`nContinue?", 'Fix problems', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $cmds = @($script:HostFixes | ForEach-Object { $_.Fix })
    Start-Op -Title 'Fixing' -Arg $cmds -Script @'
param($cmds)
foreach ($c in $cmds) { $AicGuiQueue.Enqueue(@('Step', "Running: $c")); Invoke-Expression $c }
'@ -OnDone {
        param($ok, $out, $err)
        if (-not $ok) { [System.Windows.MessageBox]::Show("Fixing failed:`n`n$err", 'Terrarium', 'OK', 'Error') | Out-Null }
        if ($script:HostFixes | Where-Object { $_.Fix -like 'Enable-AicHyperV*' }) {
            [System.Windows.MessageBox]::Show('Hyper-V was turned on. Restart Windows, then start Terrarium again.', 'Terrarium', 'OK', 'Information') | Out-Null
        }
        Start-HostCheck
    }
})

# ---------------------------------------------------------------------------------------------
# New VM dialog
# ---------------------------------------------------------------------------------------------

function Set-Combo($Box, [object[]]$Values, $Selected) {
    $Box.Items.Clear()
    foreach ($v in $Values) { [void]$Box.Items.Add("$v") }
    $Box.Text = "$Selected"
}

function Get-IntOrNull([string]$Text) {
    $n = 0
    if ([int]::TryParse(($Text -replace '\s', ''), [ref]$n)) { return $n }
    return $null
}

$script:HostCpus = 4
$script:ToolNames = @('Docker', 'ClaudeCode', 'Codex', 'Desktop')
try { $script:HostCpus = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors } catch { }

function Confirm-OpenNetwork([string]$Name) {
    # Open is the one setting that lets the AI out of the cage onto the local network: ask once more.
    $msg = "Open network for '$Name'?`n`nThe AI in this VM can then reach every device on the network this laptop is on: the router's admin page, printers, NAS, smart devices, other computers - and the office network when you are there.`n`nStrict (internet only) is the safe choice. Use Open only on a network with nothing to protect."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - Open network', 'YesNo', 'Warning') -eq 'Yes'
}

function Confirm-LanSsh([string]$Name, [int]$Port) {
    # Opens the VM to the other computers of the network: ask once more.
    $msg = "Let other computers on your network log in to '$Name'?`n`nAnyone on the network this laptop is on - at home, in the office - can then try the Linux password on port $Port of this laptop, and whoever logs in has a shell in the VM with its internet.`n`nWindows opens the port only on networks it calls Private or Domain, not on Public ones (cafe, hotel). The VM still cannot reach your network on its own. Turn it off when you no longer need it."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - SSH from the network', 'YesNo', 'Warning') -eq 'Yes'
}

function Confirm-LanPorts([string]$Name, [string[]]$Ports) {
    # Opens ports of the VM to the other computers of the network: ask once more.
    $msg = "Let other computers on your network open port $($Ports -join ', ') of '$Name'?`n`nAnyone on the network this laptop is on - at home, in the office - can then open http://$($env:COMPUTERNAME.ToLower()):$($Ports[0]). What answers there is up to the VM, and the AI in it is root: it could show a fake login page, for instance.`n`nWindows opens the ports only on networks it calls Private or Domain, not on Public ones (cafe, hotel). The VM still cannot reach your network on its own. Untick 'Also my network' (Settings - Ports) when you no longer need them."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - ports to the network', 'YesNo', 'Warning') -eq 'Yes'
}

function Confirm-AllowHosts([string]$Name, $Entries) {
    # A hole in Strict: show exactly which address and ports.
    $list = @($Entries | ForEach-Object {
        $ports = if (@($_.Ports) -contains '*') { 'ALL TCP ports' } else { "port $(@($_.Ports) -join ', ')" }
        if ($_.Kind -eq 'Vm') { "- the VM $($_.Name): $ports" }
        else { "- $(if ($_.Name -eq $_.Ip) { $_.Ip } else { "$($_.Name), address $($_.Ip)" }): $ports$(if (Test-AicIsRouter $_.Ip) { '  - THIS IS YOUR ROUTER' })" }
    }) -join "`n"
    $msg = "Let '$Name' connect to:`n`n$list`n`nThe AI can then use everything these ports offer. With a login there - SSH, for instance - it can do whatever that login can, and reach whatever that computer or VM reaches.`n`nThe rule is for the address: on another network, or when the router hands the address to another device, that device is opened. Everything else stays as it is."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - allowed computers', 'YesNo', 'Warning') -eq 'Yes'
}

function Update-NetPortsPanel($k) {
    # The list stays visible while switched off, greyed, so it can be switched on again.
    $on = [bool]$k.NetPortsBox.IsChecked
    $k.NetPortsText.Opacity = if ($on) { 1.0 } else { 0.6 }
    $v = if ($on) { 'Visible' } else { 'Collapsed' }
    $k.NetPortsRisk.Visibility = $v
    $k.NetPortsHint.Visibility = $v
}

function Update-LanNetWarning($k) {
    # The Public-network warning and its button, next to whatever is open to the network.
    $bad = [bool]$k['LanNetBad']
    $v = if ($bad -and $k.LanBox.IsChecked) { 'Visible' } else { 'Collapsed' }
    $k.LanNetWarn.Visibility = $v; $k.LanPrivateBtn.Visibility = $v
    $v = if ($bad -and $k.NetPortsBox.IsChecked) { 'Visible' } else { 'Collapsed' }
    $k.NetWarn.Visibility = $v; $k.NetPrivateBtn.Visibility = $v
}

function Confirm-LanPrivate($Nets) {
    # Private changes how Windows treats the whole network, not only Terrarium's port: ask first.
    $labels = @($Nets | ForEach-Object { $_.Label }) -join ', '
    $where = @($Nets | ForEach-Object { $_.InterfaceAlias }) -join ', '
    $msg = "Make $labels Private?`n`nWindows calls this network Public, so it lets no other computer in - also not with SSH from the network.`n`nPrivate is for your own network: at home or in your office. Windows then also uses its home settings there, e.g. other computers may see this laptop in their network list.`n`nIn a cafe, hotel, airport or other public network choose No.`n`nYou can switch it back in Windows Settings - Network & internet - $where - Network profile type."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - your network', 'YesNo', 'Question') -eq 'Yes'
}

# ---- Shared folder rows, in the New VM and the Settings dialogs ----------------------------
# One row per folder: path, name in the VM, read-only. Handlers find their row in the control's
# Tag and the dialog in $script:Dlg (no closures, see Show-NewVmDialog).

$script:ShareRowXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="4" Padding="8,6" Margin="0,0,0,6">
  <StackPanel>
    <DockPanel>
      <Button x:Name="RowRemove" DockPanel.Dock="Right" Content="Remove" Padding="10,3" Margin="6,0,0,0" ToolTip="The VM no longer sees this folder; its files stay on the laptop"/>
      <Button x:Name="RowBrowse" DockPanel.Dock="Right" Content="Browse..." Padding="10,3" Margin="6,0,0,0"/>
      <TextBox x:Name="RowFolder" Padding="4,3"/>
    </DockPanel>
    <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
      <TextBlock Text="In the VM:  ~/" VerticalAlignment="Center"/>
      <TextBox x:Name="RowName" Width="150" Padding="4,3"/>
      <CheckBox x:Name="RowReadOnly" Content="Read-only" VerticalAlignment="Center" Margin="16,0,0,0"/>
    </StackPanel>
  </StackPanel>
</Border>
'@

function Get-ShareRowDefaultName($K, $Row) {
    # The first folder is ~/shared; the others are named after the folder, unique in the dialog.
    if ($K.Rows.IndexOf($Row) -eq 0) { return 'shared' }
    $f = $Row.RowFolder.Text.Trim()
    $base = 'folder'
    if ($f) { try { $base = ConvertTo-AicMountName $f } catch { } }
    $taken = @($K.Rows | Where-Object { $_ -ne $Row } | ForEach-Object { $_.RowName.Text.Trim() })
    $n = $base; $i = 2
    while ($taken -contains $n) { $n = "$base-$i"; $i++ }
    return $n
}

function Add-ShareRow {
    param($K, [string]$Folder, [string]$MountName, [bool]$ReadOnly, [string]$ShareName)
    $root = [Windows.Markup.XamlReader]::Parse($script:ShareRowXaml)
    $row = @{ Root = $root; ShareName = $ShareName; OldFolder = $(if ($ShareName) { $Folder } else { $null }); NameTouched = [bool]$MountName; FolderTouched = $false }
    foreach ($n in 'RowFolder', 'RowName', 'RowReadOnly', 'RowBrowse', 'RowRemove') { $row[$n] = $root.FindName($n); $row[$n].Tag = $row }
    [void]$K.Rows.Add($row)
    [void]$K.ShareRows.Children.Add($root)
    $row.RowFolder.Text = $Folder
    $row.RowName.Text = if ($MountName) { $MountName } else { Get-ShareRowDefaultName $K $row }
    $row.RowReadOnly.IsChecked = $ReadOnly
    $row.RowFolder.Add_PreviewKeyDown({ $this.Tag.FolderTouched = $true })
    $row.RowName.Add_PreviewKeyDown({ $this.Tag.NameTouched = $true })
    $row.RowFolder.Add_LostFocus({
        $r = $this.Tag; $k = $script:Dlg
        if (-not $r.NameTouched) { $r.RowName.Text = Get-ShareRowDefaultName $k $r }
        [void](Update-FolderWarning $k)
    })
    $row.RowBrowse.Add_Click({
        $r = $this.Tag; $k = $script:Dlg
        $f = New-Object System.Windows.Forms.FolderBrowserDialog
        $f.Description = 'Folder the VM may see'
        if (Test-Path -LiteralPath $r.RowFolder.Text) { $f.SelectedPath = $r.RowFolder.Text }
        if ($f.ShowDialog() -eq 'OK') {
            $r.RowFolder.Text = $f.SelectedPath; $r.FolderTouched = $true
            if (-not $r.NameTouched) { $r.RowName.Text = Get-ShareRowDefaultName $k $r }
            [void](Update-FolderWarning $k)
        }
    })
    $row.RowRemove.Add_Click({
        $r = $this.Tag; $k = $script:Dlg
        [void]$k.ShareRows.Children.Remove($r.Root)
        $k.Rows.Remove($r)
        if (-not $k.Rows.Count) { $k.ShareBox.IsChecked = $false }
        [void](Update-FolderWarning $k)
    })
    return $row
}

function Get-ShareRowItems($K) {
    # The rows as Set-AicVm / New-AicVm take them, or the first problem as a string.
    $items = @()
    foreach ($r in $K.Rows) {
        $f = $r.RowFolder.Text.Trim(); $n = $r.RowName.Text.Trim()
        if (-not $f) { return 'Shared folders: every row needs a folder (or Remove it).' }
        if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$') { return "Shared folders: '$n' as a name in the VM - letters, digits, dots, dashes and underscores, up to 32, starting with a letter or digit." }
        if (@($items | Where-Object { $_.Name -eq $n }).Count) { return "Shared folders: two folders cannot both be ~/$n in the VM." }
        if (@($items | Where-Object { $_.Folder.TrimEnd('\') -ieq $f.TrimEnd('\') }).Count) { return "Shared folders: $f is listed twice." }
        $it = @{ Folder = $f; Name = $n; ReadOnly = [bool]$r.RowReadOnly.IsChecked }
        if ($r.ShareName) { $it.ShareName = $r.ShareName }
        $items += $it
    }
    if (-not $items.Count) { return 'Add a shared folder (or untick sharing).' }
    return , $items
}

function Get-ShareSignature($Items) { return (@($Items | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Folder, $_.Name, [bool]$_.ReadOnly, $(if ($_.ShareName) { $_.ShareName } else { '' }) }) -join ';') }

function Update-FolderWarning($K) {
    # Red flags of the folders in the dialog (Terrarium inside, cloud sync, secrets), shown in red.
    # Returns @{ <folder> = <warnings> } for the folders with any.
    $all = [ordered]@{}
    if ($K.ShareBox.IsChecked) {
        foreach ($r in $K.Rows) {
            $f = $r.RowFolder.Text.Trim()
            if (-not $f -or $all.Contains($f)) { continue }
            $w = @(); try { $w = @(Get-AicShareWarnings $f) } catch { }
            if ($w.Count) { $all[$f] = $w }
        }
    }
    $K.FolderWarn.Text = (@($all.Keys | ForEach-Object { $f = $_; $all[$f] | ForEach-Object { "Warning: $f - $_" } }) -join "`n")
    $K.FolderWarn.Visibility = if ($all.Count) { 'Visible' } else { 'Collapsed' }
    $K.NoShareHint.Visibility = if ($K.ShareBox.IsChecked) { 'Collapsed' } else { 'Visible' }
    return $all
}

function Confirm-ShareFolders($K, [string[]]$Folders) {
    # Asks once per folder (of $Folders) that has warnings.
    $warn = Update-FolderWarning $K
    foreach ($f in $Folders) { if ($warn.Contains($f) -and -not (Confirm-ShareFolder $f @($warn[$f]))) { return $false } }
    return $true
}

function Confirm-ShareFolder([string]$Folder, [string[]]$Warnings) {
    if (-not $Warnings.Count) { return $true }
    $msg = "Share this folder with the VM?`n`n$Folder`n`n" + (($Warnings | ForEach-Object { "- $_" }) -join "`n`n") + "`n`nThe AI in the VM can read everything in it - and change it unless it is read-only."
    return [System.Windows.MessageBox]::Show($msg, 'Terrarium - shared folder', 'YesNo', 'Warning') -eq 'Yes'
}

function Get-VmRisks($Vm) {
    # Settings beyond the safe defaults, for the Risks column (SECURITY.md explains each).
    $r = @()
    if ($Vm.Isolation -eq 'Open') { $r += 'open network' }
    if (@($Vm.AllowHosts).Count) { $r += "may reach $(@($Vm.AllowHosts | ForEach-Object { $w, $q = $_ -split ': ', 2; "$($w.Split('=')[0]) ($q)" }) -join ', ')" }
    if (@($Vm.Ports).Count) { $r += 'localhost ports' }
    if ($Vm.Sound) { $r += 'sound' }
    if ($Vm.Clipboard) { $r += 'clipboard' }
    if ($Vm.LanSshPort) { $r += "SSH from network ($($Vm.LanSshPort))" }
    if (@($Vm.LanPorts).Count) { $r += "network ports ($(@($Vm.LanPorts | ForEach-Object { $_.Split(':')[0] }) -join ', '))" }
    if (@($Vm.Shares | Where-Object { -not $_.ReadOnly }).Count) { $r += 'writable share' }
    return $r -join ', '
}

function Show-NewVmDialog {
    # Handlers use $script:Dlg: event handlers run in this script's scope, so state kept there is
    # reliable (GetNewClosure would move $script: variables into a separate module scope).
    $d = New-Window $newXaml
    $d.Owner = $win
    Set-DialogFit $d
    $c = @{ Window = $d; Result = $null; Rows = (New-Object System.Collections.ArrayList) }
    foreach ($n in 'NameBox', 'ShareRows', 'BtnAddShare', 'UserBox', 'PassBox', 'MinMemBox', 'MaxMemBox', 'CpuBox',
        'DiskBox', 'AutoBox', 'StrictBox', 'IsolatedBox', 'OpenBox', 'PortsBox', 'LocHomeBox', 'LocProgramBox', 'ToolDocker', 'ToolClaudeCode', 'ToolCodex', 'ToolDesktop', 'SoundBox', 'ClipBox', 'PkgBox', 'BtnScript', 'ScriptBox', 'TzBox', 'KbBox', 'ErrorText', 'BtnOk', 'BtnCancel',
        'ShareBox', 'FolderWarn', 'NoShareHint') {
        $c[$n] = $d.FindName($n)
    }
    $c.Existing = @($script:VmItems | ForEach-Object { $_.Name })
    $i = 1; while ($c.Existing -contains "agent$i") { $i++ }
    $script:Dlg = $c
    $c.LocHomeBox.Content = New-WrapText "Your user folder:  $script:HomeRoot"
    $c.LocProgramBox.Content = New-WrapText "Program folder:  $script:ProgramRoot"
    $c.LocHomeBox.IsChecked = $true
    if ($script:ProgramRoot -ieq $script:HomeRoot) { $c.LocProgramBox.Visibility = 'Collapsed' }
    $c.SharedRoot = Join-Path $script:HomeRoot 'data\shared'
    $c.NameBox.Text = "agent$i"
    # The first folder follows the VM's name and place until it is changed by hand.
    $c.FirstRow = Add-ShareRow $c (Join-Path $c.SharedRoot $c.NameBox.Text) 'shared' $false ''
    $c.FirstRow.NameTouched = $false
    $onLoc = {
        $k = $script:Dlg
        $root = if ($k.LocProgramBox.IsChecked) { $script:ProgramRoot } else { $script:HomeRoot }
        $k.SharedRoot = Join-Path $root 'data\shared'
        if ($k.Rows.Contains($k.FirstRow) -and -not $k.FirstRow.FolderTouched) { $k.FirstRow.RowFolder.Text = Join-Path $k.SharedRoot $k.NameBox.Text.Trim().ToLower() }
    }
    $c.LocHomeBox.Add_Checked($onLoc)
    $c.LocProgramBox.Add_Checked($onLoc)
    $c.UserBox.Text = 'ai'
    $c.PassBox.Text = 'ai'
    Set-Combo $c.MinMemBox @(512, 1024, 2048, 4096) 1024
    Set-Combo $c.MaxMemBox @(1024, 2048, 3072, 4096, 6144, 8192) 2048
    Set-Combo $c.CpuBox @(1..[math]::Max(1, [math]::Min(16, $script:HostCpus))) ([math]::Min(2, $script:HostCpus))
    Set-Combo $c.DiskBox @(20, 30, 50, 100) 30
    $c.AutoBox.IsChecked = $true
    $c.StrictBox.IsChecked = $true

    $c.NameBox.Add_TextChanged({
        $k = $script:Dlg
        if ($k.Rows.Contains($k.FirstRow) -and -not $k.FirstRow.FolderTouched) { $k.FirstRow.RowFolder.Text = Join-Path $k.SharedRoot $k.NameBox.Text.Trim().ToLower() }
    })
    $c.BtnAddShare.Add_Click({ $k = $script:Dlg; $k.ShareBox.IsChecked = $true; $r = Add-ShareRow $k '' '' $false ''; [void]$r.RowFolder.Focus() })
    $c.ShareBox.Add_Click({
        $k = $script:Dlg
        if ($k.ShareBox.IsChecked -and -not $k.Rows.Count) { $k.FirstRow = Add-ShareRow $k (Join-Path $k.SharedRoot $k.NameBox.Text.Trim().ToLower()) 'shared' $false ''; $k.FirstRow.NameTouched = $false }
        [void](Update-FolderWarning $k)
    })
    $c.BtnScript.Add_Click({
        $f = New-Object System.Windows.Forms.OpenFileDialog
        $f.Filter = 'Shell scripts (*.sh)|*.sh|All files (*.*)|*.*'
        if ($f.ShowDialog() -eq 'OK') { $script:Dlg.ScriptBox.Text = $f.FileName }
    })
    $c.BtnOk.Add_Click({
        $k = $script:Dlg
        $errs = @()
        $name = $k.NameBox.Text.Trim().ToLower()
        if ($name -notmatch '^[a-z][a-z0-9-]{0,14}[a-z0-9]$') { $errs += 'Name: 2-16 characters, lowercase letters, digits and dashes, starting with a letter.' }
        elseif ($k.Existing -contains $name) { $errs += "A VM named '$name' already exists." }
        $user = $k.UserBox.Text.Trim()
        if ($user -notmatch '^[a-z_][a-z0-9_-]{0,31}$') { $errs += 'Linux user: lowercase letters, digits, dashes, underscores.' }
        if ($user -in 'root', 'daemon', 'bin', 'sys', 'nobody', 'admin') { $errs += "Linux user '$user' is reserved." }
        if (-not $k.PassBox.Text) { $errs += 'Password must not be empty.' }
        $min = Get-IntOrNull $k.MinMemBox.Text; $max = Get-IntOrNull $k.MaxMemBox.Text
        if (-not $min -or -not $max -or $min -lt 128 -or $max -lt 256) { $errs += 'Memory: enter numbers in MB (at least 128 / 256).' }
        elseif ($min -gt $max) { $errs += 'Memory: "at least" must not be more than "at most".' }
        $disk = Get-IntOrNull $k.DiskBox.Text
        if (-not $disk -or $disk -lt 4) { $errs += 'Disk: a number of GB, at least 4.' }
        $share = [bool]$k.ShareBox.IsChecked
        $shareItems = @()
        if ($share) { $si = Get-ShareRowItems $k; if ($si -is [string]) { $errs += $si } else { $shareItems = $si } }
        $scriptPath = $k.ScriptBox.Text.Trim()
        if ($scriptPath -and -not (Test-Path -LiteralPath $scriptPath)) { $errs += 'Setup script: file not found.' }
        $ports = @()
        try { $ports = @(ConvertTo-AicPortList $k.PortsBox.Text) } catch { $errs += $_.Exception.Message }
        if ($errs.Count) {
            $k.ErrorText.Text = $errs -join "`n"
            $k.ErrorText.Visibility = 'Visible'
            return
        }
        $p = @{
            Name = $name; User = $user; PasswordPlain = $k.PassBox.Text
            MemoryMinMB = $min; MemoryMaxMB = $max; MemoryStartupMB = [math]::Min([math]::Max(1024, $min), $max)
            Cpu = [int]$k.CpuBox.Text; DiskGB = $disk
            AutoStart = [bool]$k.AutoBox.IsChecked; Isolation = (Get-NetChoice $k)
            Location = $(if ($k.LocProgramBox.IsChecked) { 'Program' } else { 'Home' })
        }
        $pk = @($k.PkgBox.Text -split '[\s,]+' | Where-Object { $_ })
        if ($pk.Count) { $p.Packages = $pk }
        $tl = @($script:ToolNames | Where-Object { $k["Tool$_"].IsChecked })
        if ($tl.Count) { $p.Tools = $tl }
        if ($ports.Count) { $p.Ports = $ports }
        if ($share) { $p.SharedFolder = $shareItems } else { $p.NoSharedFolder = $true }
        if ($k.ToolDesktop.IsChecked -and $k.SoundBox.IsChecked) { $p.Sound = $true }
        if ($k.ToolDesktop.IsChecked -and $k.ClipBox.IsChecked) { $p.Clipboard = $true }
        if ($scriptPath) { $p.SetupScriptPath = $scriptPath }
        if ($k.TzBox.Text.Trim()) { $p.TimeZone = $k.TzBox.Text.Trim() }
        if ($k.KbBox.Text.Trim()) { $p.Keyboard = $k.KbBox.Text.Trim() }
        if ($p.Isolation -eq 'Open' -and -not (Confirm-OpenNetwork $name)) { return }
        if ($share -and -not (Confirm-ShareFolders $k @($shareItems | ForEach-Object { $_.Folder }))) { return }
        $k.Result = $p
        $k.Window.DialogResult = $true
    })

    [void]$d.ShowDialog()
    return $c.Result
}

function Show-QuarantineNotice([string]$Name) {
    $vm = $null
    try { $vm = Get-AicVm -Name $Name } catch { }
    if ($vm -and $vm.Status -eq 'quarantined') {
        [System.Windows.MessageBox]::Show("$Name can reach something it must not, and repairing did not help.`n`nTerrarium disconnected its network to keep your laptop safe. The VM keeps running. The log shows what is open. After fixing that, click 'Test and secure' again - the network comes back when all tests pass.", 'Terrarium - VM quarantined', 'OK', 'Warning') | Out-Null
    }
}

$ui.BtnNew.Add_Click({
    $p = Show-NewVmDialog
    if (-not $p) { return }
    $script:LastTarget = $p.Name
    Start-Op -Title "Creating $($p.Name)" -Arg $p -Script @'
param($p)
$p.Password = ConvertTo-SecureString $p.PasswordPlain -AsPlainText -Force
$p.Remove('PasswordPlain')
New-AicVm @p | Out-Null
'@ -OnDone {
        param($ok, $out, $err)
        if ($ok) { Show-QuarantineNotice $script:LastTarget; return }
        [System.Windows.MessageBox]::Show("Creating the VM failed:`n`n$err`n`nThe log shows the details. Remove the half-made VM with the Remove button, then try again.", 'Terrarium', 'OK', 'Error') | Out-Null
    }
})

# ---------------------------------------------------------------------------------------------
# Settings dialog
# ---------------------------------------------------------------------------------------------

function Get-NetChoice($k) {
    # Strict, Isolated or Open, as ticked in the New VM or the Settings dialog.
    if ($k.OpenBox.IsChecked) { return 'Open' }
    if ($k.IsolatedBox.IsChecked) { return 'Isolated' }
    return 'Strict'
}

function Update-SettingsSummary($k) {
    # One or two lines next to each closed section: what the boxes say now, applied or not.
    # Red: open to the network, or a warning that is only visible inside the section.
    $allow = @($k.AllowBox.Text -split '[\r\n;]+' | ForEach-Object { ($_ -replace '=[^:]*', '').Trim() } | Where-Object { $_ }) -join '; '
    $open = [bool]$k.OpenBox.IsChecked
    $net = if ($open) { 'Open: internet and the local network' } else { 'Strict: internet only' }
    if ($k.IsolatedBox.IsChecked) { $net = "Isolated: no internet, only the other Isolated VMs$(if ($allow) { "`nand $allow" })" }
    elseif ($allow) { $net = if ($open) { "$net`nAlso $allow" } else { "Strict: internet, and only this besides it:`n$allow" } }

    $rows = @(if ($k.ShareBox.IsChecked) { $k.Rows | ForEach-Object { "~/$($_.RowName.Text.Trim()) = $($_.RowFolder.Text.Trim())$(if ($_.RowReadOnly.IsChecked) { ' (read-only)' })" } })
    $share = if (-not $rows.Count) { 'None' } elseif ($rows.Count -le 2) { $rows -join "`n" } else { "$($rows[0])`nand $($rows.Count - 1) more" }
    $shareBad = "$($k.FolderWarn.Visibility)" -eq 'Visible'

    $ports = @()
    if ($k.PortsBox.Text.Trim()) { $ports += "Only this laptop: $($k.PortsBox.Text.Trim())" }
    $lan = [bool]$k.NetPortsBox.IsChecked
    $lanBad = $lan -and "$($k.NetWarn.Visibility)" -eq 'Visible'
    if ($lan) { $ports += "Also my network: $($k.NetPortsText.Text.Trim())$(if ($lanBad) { ' - blocked now, the network is Public' })" }
    $portText = if ($ports.Count) { $ports -join "`n" } else { 'None' }

    foreach ($x in @(@('Net', $net, $open), @('Share', $share, $shareBad), @('Ports', $portText, $lanBad))) {
        $t = $k["$($x[0])Summary"]
        $t.Text = $x[1]
        $t.ToolTip = $x[1]
        $t.Foreground = New-Brush $(if ($x[2]) { '#C62828' } else { '#6B7280' })
        $t.Visibility = if ($k["$($x[0])Section"].IsExpanded) { 'Collapsed' } else { 'Visible' }
    }
}

function Show-SettingsError($k, [string]$Text, [string]$Section) {
    # The section with the mistake opens, so that it can be seen and corrected.
    if ($Section) { $k["${Section}Section"].IsExpanded = $true }
    $k.ErrorText.Text = $Text
    $k.ErrorText.Visibility = 'Visible'
}

function Show-SettingsDialog($Raw) {
    $d = New-Window $settingsXaml
    $d.Owner = $win
    Set-DialogFit $d
    $c = @{ Window = $d; Result = $null; Raw = $Raw }
    foreach ($n in 'TitleText', 'MinMemBox', 'MaxMemBox', 'CpuBox', 'CpuHint', 'AutoBox', 'StrictBox', 'IsolatedBox', 'OpenBox', 'ShareRows', 'BtnAddShare',
        'FolderHint', 'PortsBox', 'ToolDocker', 'ToolClaudeCode', 'ToolCodex', 'ToolDesktop', 'SoundBox', 'ClipBox', 'ToolHint', 'LocHomeBox', 'LocProgramBox', 'ErrorText', 'BtnOk', 'BtnCancel',
        'ShareBox', 'FolderWarn', 'NoShareHint', 'DesktopSizeBox', 'DesktopSizeHint', 'LanBox', 'LanPanel', 'LanPortBox', 'LanHint', 'LanOffHint', 'LanNetWarn', 'LanPrivateBtn',
        'NetPortsBox', 'NetPortsText', 'NetPortsHint', 'NetPortsRisk', 'NetWarn', 'NetPrivateBtn', 'AllowBox', 'AllowHint', 'AllowRisk',
        'NetSection', 'NetSummary', 'ShareSection', 'ShareSummary', 'PortsSection', 'PortsSummary') { $c[$n] = $d.FindName($n) }
    $script:Dlg = $c
    $c.TitleText.Text = "Settings of $($Raw.Name)"
    Set-Combo $c.MinMemBox @(512, 1024, 2048, 4096) $Raw.MemoryMinMB
    Set-Combo $c.MaxMemBox @(1024, 2048, 3072, 4096, 6144, 8192) $Raw.MemoryMaxMB
    Set-Combo $c.CpuBox @(1..[math]::Max(1, [math]::Min(16, $script:HostCpus))) $Raw.Cpu
    if ($Raw.State -ne 'Off') { $c.CpuBox.IsEnabled = $false; $c.CpuHint.Visibility = 'Visible' }
    $c.AutoBox.IsChecked = [bool]$Raw.AutoStart
    $c["$($Raw.Isolation)Box"].IsChecked = $true
    # Single computers and VMs this VM may connect to, one per line.
    $c.AllowOld = @($Raw.AllowHosts | Where-Object { $_ }) -join "`r`n"
    $c.AllowBox.Text = $c.AllowOld
    $otherVms = @($script:VmItems | Where-Object { $_.Name -ne $Raw.Name } | ForEach-Object { $_.Name })
    $c.AllowHint.Text = "One computer of your network or another VM per line, with its TCP ports: mypc.local: 22, 8080 - or an address, 192.168.1.50: 22. The rest stays blocked, and nothing gets a way back into this VM. Terrarium looks a name up when you click Apply and keeps that address (name=address: ports)." +
        $(if ($otherVms.Count) { " Your other VMs: $($otherVms -join ', '), e.g. $($otherVms[0]): 22." } else { '' })
    $c.AllowRisk.Visibility = if ($c.AllowOld) { 'Visible' } else { 'Collapsed' }
    $c.AllowBox.Add_TextChanged({ $k = $script:Dlg; $k.AllowRisk.Visibility = if ($k.AllowBox.Text.Trim()) { 'Visible' } else { 'Collapsed' } })
    $c.Rows = New-Object System.Collections.ArrayList
    $c.OldShares = @($Raw.Shares | Where-Object { $_ })
    $c.HasShare = [bool]$c.OldShares.Count
    $c.ShareBox.IsChecked = $c.HasShare
    foreach ($sh in $c.OldShares) { [void](Add-ShareRow $c $sh.Folder $sh.Name ([bool]$sh.ReadOnly) $sh.ShareName) }
    if (-not $c.HasShare) { [void](Add-ShareRow $c (Join-Path (Join-Path $script:HomeRoot 'data\shared') $Raw.Name) 'shared' $false '') }
    $c.BtnAddShare.Add_Click({ $k = $script:Dlg; $k.ShareBox.IsChecked = $true; $r = Add-ShareRow $k '' '' $false ''; [void]$r.RowFolder.Focus() })
    $c.ShareBox.Add_Click({
        $k = $script:Dlg
        if ($k.ShareBox.IsChecked -and -not $k.Rows.Count) { [void](Add-ShareRow $k (Join-Path (Join-Path $script:HomeRoot 'data\shared') $k.Raw.Name) 'shared' $false '') }
        [void](Update-FolderWarning $k)
    })
    if ($Raw.State -ne 'Running') {
        # With the VM off only the laptop side can change: other paths, or folders taken away.
        foreach ($r in $c.Rows) { if ($r.ShareName) { $r.RowName.IsEnabled = $false; $r.RowReadOnly.IsEnabled = $false } }
        $c.BtnAddShare.IsEnabled = $false
        if (-not $c.HasShare) { $c.ShareBox.IsEnabled = $false }
        $c.FolderHint.Text += ' Start the VM to add folders, rename them in the VM or switch read-only.'
    }
    if (-not $c.HasShare) { $c.NoShareHint.Visibility = 'Visible' }
    $c.LocHomeBox.Content = New-WrapText "Your user folder:  $script:HomeRoot"
    $c.LocProgramBox.Content = New-WrapText "Program folder:  $script:ProgramRoot"
    if ($Raw.Location -eq 'Program') { $c.LocProgramBox.IsChecked = $true } else { $c.LocHomeBox.IsChecked = $true }
    if ($script:ProgramRoot -ieq $script:HomeRoot) { $c.LocProgramBox.Visibility = 'Collapsed' }
    $c.PortsBox.Text = @($Raw.Ports) -join ', '
    $c.SoundBox.IsChecked = [bool]$Raw.Sound
    $c.ClipBox.IsChecked = [bool]$Raw.Clipboard
    # Installed programs stay ticked and greyed; the rest can be added (over SSH, so running only).
    foreach ($t in $script:ToolNames) {
        $box = $c["Tool$t"]
        if (@($Raw.Tools) -contains $t) { $box.IsChecked = $true; $box.IsEnabled = $false; $box.Content = "$($box.Content) (installed)" }
        elseif ($Raw.State -ne 'Running' -or $Raw.Isolation -eq 'Isolated') { $box.IsEnabled = $false }
    }
    if ($Raw.Isolation -eq 'Isolated') { $c.ToolHint.Text = 'Installing needs the internet: switch the VM to Strict first (Network), then back to Isolated.' }
    elseif ($Raw.State -ne 'Running') { $c.ToolHint.Text = 'Start the VM to install programs.' }

    # Desktop size: the list shows names, the VM keeps Fit, Full or WIDTHxHEIGHT.
    $sizeNames = [ordered]@{ Fit = 'Fit this screen'; Full = 'Full screen' }
    $c.SizeNames = $sizeNames
    $cur = "$($Raw.DesktopSize)"; if (-not $cur) { $cur = 'Fit' }
    Set-Combo $c.DesktopSizeBox (@($sizeNames.Values) + @('1280x720', '1600x900', '1920x1080', '2560x1440')) $(if ($sizeNames.Contains($cur)) { $sizeNames[$cur] } else { $cur })
    try { $fit = Get-AicDesktopPixels 'Fit'; $c.DesktopSizeHint.Text = "Fit: a window as large as this screen allows (now $($fit.Width) x $($fit.Height)). Or type a size, e.g. 1920x1080. From the next Desktop connection; the arrow next to the Desktop button changes it too." } catch { }

    # SSH from the network: other computers log in with the VM's Linux password.
    $c.LanWasOn = [bool]$Raw.LanSshPort
    $c.LanBox.IsChecked = $c.LanWasOn
    if ($c.LanWasOn) {
        $c.LanPortBox.Text = "$($Raw.LanSshPort)"
        $c.LanOffHint.Visibility = 'Collapsed'
        try {
            $info = Get-AicLanSshInfo -Name $Raw.Name
            $t = "From another computer: $($info.Command)"
            if ($info.Addresses.Count) { $t += "  (or $(@($info.Addresses | ForEach-Object { "$_" }) -join ', '))" }
            $t += ', with the Linux password.'
            if ($info.HostKeys.Count) { $t += " The first time, PuTTY shows the VM's key; it must be: $(@($info.HostKeys) -join '  or  ')" }
            if (-not $info.Addresses.Count -and -not $info.PublicNetworks.Count) { $t += ' No network of this laptop is Private or Domain in Windows, so nobody gets in now.' }
            $c.LanHint.Text = $t
        } catch { $c.LanHint.Text = "Laptop port $($Raw.LanSshPort)." }
    } else {
        $c.LanPortBox.Text = '22'
        try { $c.LanPortBox.Text = "$(Get-AicLanSshDefaultPort -Name $Raw.Name)" } catch { }
        $c.LanHint.Text = "Then from another computer: putty $(if ($c.LanPortBox.Text -ne '22') { "-P $($c.LanPortBox.Text) " })$($Raw.User)@$($env:COMPUTERNAME.ToLower()) - with the Linux password. Only on networks Windows calls Private or Domain."
    }
    $c.LanBox.Add_Click({ $k = $script:Dlg; $k.LanOffHint.Visibility = if ($k.LanBox.IsChecked) { 'Collapsed' } else { 'Visible' }; Update-LanNetWarning $k })

    # Ports - Also my network: the list stays in the box while switched off.
    $c.NetWasOn = @($Raw.LanPorts).Count -gt 0
    $c.NetOldList = @($Raw.LanPortList | Where-Object { $_ })
    $c.NetPortsBox.IsChecked = $c.NetWasOn
    $c.NetPortsText.Text = @($c.NetOldList | ForEach-Object { $h, $g = $_.Split(':'); if ($h -eq $g) { $h } else { $_ } }) -join ', '
    $c.NetPortsHint.Text = "Other computers then open http://$($env:COMPUTERNAME.ToLower()):<port>. The app in the VM must listen on 0.0.0.0, not 127.0.0.1; Test checks every port. Untick to close them; the list is kept."
    if ($c.NetWasOn) {
        try {
            $ni = Get-AicLanPortsInfo -Name $Raw.Name
            $t = "Open now from other computers: $($ni.Urls -join ', ')"
            if ($ni.IpUrls.Count) { $t += "  (or $($ni.IpUrls -join ', '))" }
            $c.NetPortsHint.Text = "$t. The app in the VM must listen on 0.0.0.0, not 127.0.0.1; Test checks every port. Untick to close them; the list is kept."
        } catch { }
    }
    $c.NetPortsBox.Add_Click({ $k = $script:Dlg; Update-NetPortsPanel $k; Update-LanNetWarning $k })
    # Typing ports in the box switches it on (unticking afterwards still keeps the list).
    $c.NetPortsText.Add_TextChanged({ $k = $script:Dlg; if ($k['NetReady'] -and -not $k.NetPortsBox.IsChecked -and $k.NetPortsText.Text.Trim()) { $k.NetPortsBox.IsChecked = $true; Update-NetPortsPanel $k; Update-LanNetWarning $k } })
    $c.NetReady = $true
    Update-NetPortsPanel $c

    # A network that Windows calls Public lets nobody in: say so in red and offer to make it Private
    # (done with the other changes, on Apply). Shown while SSH or ports to the network are ticked.
    $c.LanPrivate = @()
    $c.LanNets = $null
    try { $c.LanNets = Get-AicLanAddress } catch { }
    if ($c.LanNets -and -not $c.LanNets.Addresses.Count -and $c.LanNets.PublicNetworks.Count) {
        $labels = @($c.LanNets.PublicNetworks | ForEach-Object { $_.Label }) -join ', '
        $warn = "Other computers cannot connect now: Windows calls your network $labels Public, and Terrarium opens ports to the network only on Private networks. If it is your own network (home, office), make it Private."
        $c.LanNetBad = $true
        $btn = if ($c.LanNets.PublicNetworks.Count -eq 1) { "Make $labels Private..." } else { 'Make these networks Private...' }
        # The same warning and button next to SSH from the network and next to the network ports.
        foreach ($pair in @(@('LanNetWarn', 'LanPrivateBtn'), @('NetWarn', 'NetPrivateBtn'))) {
            $c[$pair[0]].Text = $warn
            $c[$pair[1]].Content = $btn
            $c[$pair[1]].Add_Click({
                $k = $script:Dlg
                if (-not (Confirm-LanPrivate $k.LanNets.PublicNetworks)) { return }
                $k.LanPrivate = @($k.LanNets.PublicNetworks | ForEach-Object { $_.InterfaceAlias })
                foreach ($b in $k.LanPrivateBtn, $k.NetPrivateBtn) { $b.IsEnabled = $false; $b.Content = 'Made Private when you click Apply' }
            })
        }
    }
    Update-LanNetWarning $c

    foreach ($n in 'NetSection', 'ShareSection', 'PortsSection') {
        $c[$n].Add_Expanded({ Update-SettingsSummary $script:Dlg })
        $c[$n].Add_Collapsed({ Update-SettingsSummary $script:Dlg })
    }
    Update-SettingsSummary $c

    $c.BtnOk.Add_Click({
        $k = $script:Dlg; $r = $k.Raw
        $ports = $null
        try { $ports = @(ConvertTo-AicPortList $k.PortsBox.Text) } catch { Show-SettingsError $k $_.Exception.Message 'Ports'; return }
        $min = Get-IntOrNull $k.MinMemBox.Text; $max = Get-IntOrNull $k.MaxMemBox.Text
        if (-not $min -or -not $max -or $min -gt $max -or $min -lt 128) {
            $k.ErrorText.Text = 'Memory: numbers in MB, "at least" not more than "at most".'; $k.ErrorText.Visibility = 'Visible'; return
        }
        $p = @{ Name = $r.Name }
        if ($min -ne $r.MemoryMinMB) { $p.MemoryMinMB = $min }
        if ($max -ne $r.MemoryMaxMB) { $p.MemoryMaxMB = $max }
        if ($k.CpuBox.IsEnabled -and [int]$k.CpuBox.Text -ne $r.Cpu) { $p.Cpu = [int]$k.CpuBox.Text }
        if ([bool]$k.AutoBox.IsChecked -ne [bool]$r.AutoStart) { $p.AutoStart = [bool]$k.AutoBox.IsChecked }
        $iso = Get-NetChoice $k
        if ($iso -ne $r.Isolation) {
            if ($iso -eq 'Open' -and -not (Confirm-OpenNetwork $r.Name)) { return }
            $p.Isolation = $iso
        }
        if ($k.AllowBox.Text.Trim() -ne $k.AllowOld) {
            # Looked up here, so that the question shows the address that is really opened.
            $k.Window.Cursor = [System.Windows.Input.Cursors]::Wait
            try { $allow = @(ConvertTo-AicAllowList -Name $r.Name -Items $k.AllowBox.Text) }
            catch { Show-SettingsError $k "May also connect to: $($_.Exception.Message)" 'Net'; return }
            finally { $k.Window.Cursor = $null }
            $allowText = @($allow | ForEach-Object { Format-AicAllow $_ })
            $old = @($k.AllowOld -split "`r`n" | Where-Object { $_ })
            $added = @($allow | Where-Object { $old -notcontains (Format-AicAllow $_) })
            if ($added.Count -and -not (Confirm-AllowHosts $r.Name $added)) { return }
            if (($allowText -join "`r`n") -ne $k.AllowOld) { $p.AllowHosts = $allowText }
        }
        if (-not $k.ShareBox.IsChecked) {
            if ($k.HasShare) { $p.NoSharedFolder = $true }
        } else {
            $items = Get-ShareRowItems $k
            if ($items -is [string]) { Show-SettingsError $k $items 'Share'; return }
            if ((Get-ShareSignature $items) -ne (Get-ShareSignature $k.OldShares)) {
                $newFolders = @($items | Where-Object { $f = $_.Folder; -not @($k.OldShares | Where-Object { $_.Folder -ieq $f }).Count } | ForEach-Object { $_.Folder })
                if (-not (Confirm-ShareFolders $k $newFolders)) { return }
                $p.SharedFolder = $items
            }
        }
        if (($ports -join ',') -ne (@($r.Ports) -join ',')) { $p.Ports = $ports }
        $sound = [bool]($k.ToolDesktop.IsChecked -and $k.SoundBox.IsChecked)
        if ($sound -ne [bool]$r.Sound) { $p.Sound = $sound }
        $clip = [bool]($k.ToolDesktop.IsChecked -and $k.ClipBox.IsChecked)
        if ($clip -ne [bool]$r.Clipboard) { $p.Clipboard = $clip }
        $install = @($script:ToolNames | Where-Object { $k["Tool$_"].IsEnabled -and $k["Tool$_"].IsChecked })
        if ($install.Count -and $iso -eq 'Isolated') { Show-SettingsError $k 'Installing programs needs the internet: install them first, then switch to Isolated.' 'Net'; return }
        if ($install.Count) { $p.Install = $install }
        $loc = if ($k.LocProgramBox.IsChecked) { 'Program' } else { 'Home' }
        if ($loc -ne $r.Location) { $p.Location = $loc }
        $sizeText = $k.DesktopSizeBox.Text.Trim()
        foreach ($e in $k.SizeNames.GetEnumerator()) { if ($sizeText -eq $e.Value) { $sizeText = $e.Key } }
        try { $size = ConvertTo-AicDesktopSize $sizeText } catch { $k.ErrorText.Text = $_.Exception.Message; $k.ErrorText.Visibility = 'Visible'; return }
        $oldSize = "$($r.DesktopSize)"; if (-not $oldSize) { $oldSize = 'Fit' }
        if ($size -ne $oldSize) { $p.DesktopSize = $size }
        $lanPort = 0
        if ($k.LanBox.IsChecked) {
            $lanPort = Get-IntOrNull $k.LanPortBox.Text
            if (-not $lanPort -or $lanPort -lt 1 -or $lanPort -gt 65535) { $k.ErrorText.Text = 'SSH from the network: the laptop port is a number from 1 to 65535.'; $k.ErrorText.Visibility = 'Visible'; return }
        }
        $netList = $null
        try { $netList = @(ConvertTo-AicPortList $k.NetPortsText.Text) } catch { Show-SettingsError $k "Ports, also my network: $($_.Exception.Message)" 'Ports'; return }
        $netOn = [bool]$k.NetPortsBox.IsChecked
        if ($netOn -and -not $netList.Count) { Show-SettingsError $k "Ports: type the ports for 'Also my network', e.g. 4200, 8083 - or untick it." 'Ports'; return }
        $both = @($netList | ForEach-Object { $_.Split(':')[0] } | Where-Object { $netOn -and @($ports | ForEach-Object { $_.Split(':')[0] }) -contains $_ })
        if ($both.Count) {
            # The same laptop port cannot listen twice; the network forward serves localhost as well.
            $q = "Port $($both -join ', ') is in 'Only this laptop' and in 'Also my network'.`n`nA network port works on this laptop too (localhost:$($both[0])). Take it out of 'Only this laptop'?"
            if ([System.Windows.MessageBox]::Show($q, 'Terrarium - ports', 'YesNo', 'Question') -ne 'Yes') { return }
            $ports = @($ports | Where-Object { $both -notcontains $_.Split(':')[0] })
            $k.PortsBox.Text = @($ports) -join ', '
            if (($ports -join ',') -ne (@($r.Ports) -join ',')) { $p.Ports = $ports } else { $p.Remove('Ports') }
        }
        if ($lanPort -and $netOn -and @($netList | ForEach-Object { $_.Split(':')[0] }) -contains "$lanPort") {
            Show-SettingsError $k "Laptop port $lanPort is the network SSH port (Advanced) and in 'Also my network': choose another one." 'Ports'; return
        }
        if (($netList -join ',') -ne (@($k.NetOldList) -join ',')) { $p.LanPorts = $netList }
        if ($netOn -ne $k.NetWasOn -or $p.ContainsKey('LanPorts')) { $p.LanPortsOn = $netOn }
        if ($p.ContainsKey('LanPorts') -and -not $netList.Count) { $p.Remove('LanPortsOn') }
        $netNew = $netOn -and (-not $k.NetWasOn -or @($netList | Where-Object { @($k.NetOldList) -notcontains $_ }).Count)
        if ($netNew -and -not (Confirm-LanPorts $r.Name @($netList | ForEach-Object { $_.Split(':')[0] }))) { return }
        if ($lanPort -ne [int]$r.LanSshPort) {
            if ($lanPort -and -not $k.LanWasOn -and -not (Confirm-LanSsh $r.Name $lanPort)) { return }
            $p.LanSshPort = $lanPort
        }
        # Turned on while Windows lets nobody in: ask now rather than leave a warning in the log.
        $turnedOn = ($lanPort -and -not $k.LanWasOn) -or ($netOn -and -not $k.NetWasOn)
        if ($turnedOn -and -not $k.LanPrivate.Count -and $k.LanNets -and
            -not $k.LanNets.Addresses.Count -and $k.LanNets.PublicNetworks.Count) {
            if (Confirm-LanPrivate $k.LanNets.PublicNetworks) { $k.LanPrivate = @($k.LanNets.PublicNetworks | ForEach-Object { $_.InterfaceAlias }) }
        }
        if (($lanPort -or $netOn) -and $k.LanPrivate.Count) { $p.LanPrivate = $k.LanPrivate }
        $k.Result = $p
        $k.Window.DialogResult = $true
    })
    [void]$d.ShowDialog()
    return $c.Result
}

$ui.BtnSettings.Add_Click({
    $v = Get-SelectedVm
    if (-not $v) { return }
    $p = Show-SettingsDialog $v.Raw
    if (-not $p -or $p.Count -le 1) { return }
    $title = if ($p.Location -and $p.Count -eq 2) { "Moving $($p.Name)" } elseif ($p.Install) { "Installing in $($p.Name)" } else { "Changing $($p.Name)" }
    Start-Op -Title $title -Arg $p -Script @'
param($p)
$to = $p.Location
$install = $p.Install
$lanPrivate = $p.LanPrivate
$p.Remove('Location'); $p.Remove('Install'); $p.Remove('LanPrivate')
# First, so that the SSH info printed by Set-AicVm already sees the Private network.
$netErr = $null
if ($lanPrivate) { try { Set-AicLanNetworkPrivate -InterfaceAlias $lanPrivate -Confirm:$false } catch { $netErr = $_ } }
if ($p.Count -gt 1) { Set-AicVm @p -Confirm:$false | Out-Null }
if ($install) { Install-AicTool -Name $p.Name -Tool $install }
if ($to) { Move-AicVm -Name $p.Name -To $to }
if ($netErr) { throw $netErr }
'@
})

# ---------------------------------------------------------------------------------------------
# Other actions
# ---------------------------------------------------------------------------------------------

$ui.BtnStart.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    Start-Op -Title "Starting $($v.Name)" -Arg $v.Name -Script 'param($n) Start-AicVm -Name $n -Wait'
})

$ui.BtnStop.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    Start-Op -Title "Stopping $($v.Name)" -Arg $v.Name -Script 'param($n) Stop-AicVm -Name $n'
})

$ui.BtnTest.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    $script:LastTarget = $v.Name
    Start-Op -Title "Testing $($v.Name)" -Arg $v.Name -Script 'param($n) Test-AicVm -Name $n | Out-Null' -OnDone {
        param($ok, $out, $err)
        if (-not $ok) { [System.Windows.MessageBox]::Show("The test could not run:`n`n$err", 'Terrarium', 'OK', 'Error') | Out-Null; return }
        $script:VmSignature = $null
        Update-VmList
        Show-QuarantineNotice $script:LastTarget
    }
})

# Diagnose: why the VM does not answer. A stuck VM can only be reset; after that, Diagnose
# reads the VM's log of the stuck boot.
function Start-Diagnose([string]$Name) {
    Start-Op -Title "Diagnosing $Name" -Arg $Name -Script 'param($n) Debug-AicVm -Name $n' -OnDone {
        param($ok, $out, $err)
        if (-not $ok) { [System.Windows.MessageBox]::Show("Diagnose could not run:`n`n$err", 'Terrarium', 'OK', 'Error') | Out-Null; return }
        $r = @($out)[-1]
        $found = if ($r.Problems.Count) { ($r.Problems | ForEach-Object { "- $_" }) -join "`n" } else { 'Nothing found - the log below shows what was checked.' }
        if ($r.Running -and -not $r.Responding) {
            $a = [System.Windows.MessageBox]::Show("$($r.Name) does not answer.`n`n$found`n`nRestart it now? This is like pressing its power button: whatever runs in the VM is stopped without saving. Afterwards, Diagnose again reads the VM's log of the stuck boot.", 'Terrarium - Diagnose', 'YesNo', 'Warning')
            if ($a -eq 'Yes') { Start-Op -Title "Restarting $($r.Name)" -Arg $r.Name -Script 'param($n) Restart-AicVm -Name $n -Force' }
        } else {
            $icon = if ($r.Problems.Count) { 'Warning' } else { 'Information' }
            [System.Windows.MessageBox]::Show("$($r.Name):`n`n$found", 'Terrarium - Diagnose', 'OK', $icon) | Out-Null
        }
    }
}

$ui.BtnDiagnose.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    Start-Diagnose $v.Name
})

function Open-Vm($Vm, [string]$With) {
    try { Connect-AicVm -Name $Vm.Name -With $With }
    catch {
        Add-LogLine 'Error' "$($With): $($_.Exception.Message)"
        if ($_.Exception.Message -like '*does not answer*' -and -not $script:Op) {
            $a = [System.Windows.MessageBox]::Show("$($_.Exception.Message)`n`nFind out why now (Diagnose)?", 'Terrarium', 'YesNo', 'Warning')
            if ($a -eq 'Yes') { Start-Diagnose $Vm.Name }
        }
    }
}

$ui.BtnDesktop.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    Open-Vm $v 'Desktop'
})

# The small arrow next to Desktop: the size of the desktop, kept for each VM. Windows' Remote
# Desktop program does not resize the VM's desktop with its window, so the size is chosen here.
$ui.DesktopChoice.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    $cur = "$($v.Raw.DesktopSize)"; if (-not $cur) { $cur = 'Fit' }
    $m = $ui.DesktopChoice.ContextMenu
    $known = @($m.Items | Where-Object { $_ -is [System.Windows.Controls.MenuItem] } | ForEach-Object { $_.Tag })
    foreach ($it in $m.Items) {
        if ($it -isnot [System.Windows.Controls.MenuItem]) { continue }
        $it.IsChecked = ($it.Tag -eq $cur) -or ($it.Tag -eq 'Other' -and $known -notcontains $cur)
        if ($it.Tag -eq 'Other') { $it.Header = if ($known -notcontains $cur) { "Other size ($($cur -replace 'x', ' x '))..." } else { 'Other size...' } }
        if ($it.Tag -in 'Fit', 'Full') {
            $px = $null; try { $px = Get-AicDesktopPixels $it.Tag } catch { }
            $label = if ($it.Tag -eq 'Fit') { 'Fit this screen (window)' } else { 'Full screen' }
            $it.Header = if ($px) { "$label  -  $($px.Width) x $($px.Height)" } else { $label }
        }
    }
    $m.PlacementTarget = $ui.BtnDesktop
    $m.Placement = 'Bottom'
    $m.IsOpen = $true
})
foreach ($it in $ui.DesktopChoice.ContextMenu.Items) {
    if ($it -isnot [System.Windows.Controls.MenuItem]) { continue }
    $it.Add_Click({
        param($sender)
        $v = Get-SelectedVm; if (-not $v) { return }
        $size = $sender.Tag
        if ($size -eq 'Other') {
            Add-Type -AssemblyName Microsoft.VisualBasic
            $cur = "$($v.Raw.DesktopSize)"; if ($cur -notmatch 'x') { $cur = '1920x1080' }
            $size = [Microsoft.VisualBasic.Interaction]::InputBox("Size of $($v.Name)'s desktop, in pixels (width x height), e.g. 1920x1080:", 'Terrarium - desktop size', $cur)
            if (-not $size.Trim()) { return }
        }
        try { $size = ConvertTo-AicDesktopSize $size } catch { [System.Windows.MessageBox]::Show($_.Exception.Message, 'Terrarium', 'OK', 'Warning') | Out-Null; return }
        if ($script:Op) { Add-LogLine 'Warn' "Wait until '$($script:Op.Title)' is done, then choose the size again."; return }
        Start-Op -Title "Desktop size of $($v.Name)" -Arg @($v.Name, $size) -Script 'param($a) Set-AicVm -Name $a[0] -DesktopSize $a[1] -Confirm:$false | Out-Null'
    })
}

$ui.BtnRemove.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    $msg = "Delete the VM '$($v.Name)'?`n`nIts disk, checkpoints and settings are deleted and cannot be restored."
    if (@($v.Raw.Shares).Count) { $msg += "`nThe files in the shared folders are kept:`n$(@($v.Raw.Shares | ForEach-Object { $_.Folder }) -join "`n")" }
    if ([System.Windows.MessageBox]::Show($msg, 'Remove VM', 'YesNo', 'Warning') -ne 'Yes') { return }
    Start-Op -Title "Removing $($v.Name)" -Arg $v.Name -Script 'param($n) Remove-AicVm -Name $n -Force'
})

# The Terminal button shows the program's name; the small arrow next to it switches.
function Set-TerminalProgram([string]$Choice) {
    if ($Choice -ne 'PuTTY') { $Choice = 'Terminal' }
    $script:TerminalProgram = $Choice
    $ui.BtnTerminal.Content = $Choice
    foreach ($it in $ui.TerminalChoice.ContextMenu.Items) { $it.IsChecked = ($it.Tag -eq $Choice) }
}
Set-TerminalProgram (Get-AicSetting -Name TerminalProgram -Default 'Terminal')
$ui.TerminalChoice.Add_Click({
    $m = $ui.TerminalChoice.ContextMenu
    $m.PlacementTarget = $ui.BtnTerminal
    $m.Placement = 'Bottom'
    $m.IsOpen = $true
})
foreach ($it in $ui.TerminalChoice.ContextMenu.Items) {
    $it.Add_Click({
        param($sender)
        Set-TerminalProgram $sender.Tag
        try { Set-AicSetting -Name TerminalProgram -Value $script:TerminalProgram } catch { Add-LogLine 'Error' "Could not save the choice: $($_.Exception.Message)" }
        if ($script:TerminalProgram -eq 'PuTTY' -and -not (Get-AicPuttyExe)) { Add-LogLine 'Warn' 'PuTTY is not installed on this PC (or not found). Install it from putty.org.' }
    })
}

$ui.BtnTerminal.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    Open-Vm $v $script:TerminalProgram
})

$ui.BtnFolder.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    foreach ($sh in @($v.Raw.Shares)) {
        if (Test-Path -LiteralPath $sh.Folder) { Start-Process explorer.exe -ArgumentList "`"$($sh.Folder)`"" }
        else { Add-LogLine 'Warn' "Shared folder not found: $($sh.Folder)" }
    }
})

$ui.BtnScreen.Add_Click({
    $v = Get-SelectedVm; if (-not $v) { return }
    try { Start-Process vmconnect.exe -ArgumentList 'localhost', $v.Name } catch { Add-LogLine 'Error' "Screen: $($_.Exception.Message)" }
})

# ---- Changes made in the table -----------------------------------------------------------------
# Starts with Windows, CPUs and Network are changed in their cells. Each change is kept in
# $script:TableEdits and applied in the background: at once (Auto-apply), or with the Apply button.
# The cells are plain text until "Edit mode" is ticked; that is never remembered, on purpose.

function Get-TableValue($Item, [string]$Setting, [switch]$Saved) {
    # What a cell shows: a change not applied yet, else one being applied now, else what the VM has.
    # -Saved: without the changes not applied yet.
    $sources = @($script:TableApplying)
    if (-not $Saved) { $sources = @($script:TableEdits) + $sources }
    foreach ($s in $sources) {
        if ($s.ContainsKey($Item.Name) -and $s[$Item.Name].ContainsKey($Setting)) { return $s[$Item.Name][$Setting] }
    }
    return $Item.Raw.$Setting
}

function Set-TableEdit($Item, [string]$Setting, $Value) {
    # Changing a cell back takes its change away again.
    if ($Value -eq (Get-TableValue $Item $Setting -Saved)) {
        if ($script:TableEdits.ContainsKey($Item.Name)) {
            $script:TableEdits[$Item.Name].Remove($Setting)
            if (-not $script:TableEdits[$Item.Name].Count) { $script:TableEdits.Remove($Item.Name) }
        }
    } else {
        if (-not $script:TableEdits.ContainsKey($Item.Name)) { $script:TableEdits[$Item.Name] = @{} }
        $script:TableEdits[$Item.Name][$Setting] = $Value
    }
    $Item.$Setting = if ($Setting -eq 'Cpu') { "$Value" } else { $Value }
    $ui.VmList.SelectedItem = $Item
    if ($ui.AutoApplyBox.IsChecked) { Start-TableApply }
    Update-Buttons
}

function Remove-StaleTableEdits($Vms) {
    # The VM was removed, or started while a change of its processors was waiting.
    foreach ($n in @($script:TableEdits.Keys)) {
        $v = $Vms | Where-Object { $_.Name -eq $n } | Select-Object -First 1
        if (-not $v) { $script:TableEdits.Remove($n); continue }
        if ($v.State -ne 'Off' -and $script:TableEdits[$n].ContainsKey('Cpu')) {
            Add-LogLine 'Warn' "${n}: the change of CPUs was dropped - it needs the VM off"
            $script:TableEdits[$n].Remove('Cpu')
            if (-not $script:TableEdits[$n].Count) { $script:TableEdits.Remove($n) }
        }
    }
}

function Start-TableApply {
    # Everything that waits, in one operation. While another one runs, the timer starts it later.
    if ($script:Op -or -not $script:TableEdits.Count) { return }
    $script:TableApplying = $script:TableEdits
    $script:TableEdits = @{}
    $names = @($script:TableApplying.Keys | Sort-Object)
    $list = @(foreach ($n in $names) { $p = @{ Name = $n }; foreach ($k in $script:TableApplying[$n].Keys) { $p[$k] = $script:TableApplying[$n][$k] }; $p })
    Start-Op -Title "Changing $($names -join ', ')" -Arg $list -Script @'
param($list)
$bad = @()
foreach ($p in $list) {
    try { Set-AicVm @p -Confirm:$false | Out-Null }
    catch { $bad += "$($p.Name): $($_.Exception.Message)"; $AicGuiQueue.Enqueue(@('Error', $bad[-1])) }
}
if ($bad.Count) { throw ($bad -join "`n") }
'@ -OnDone {
        param($ok, $out, $err)
        $script:TableApplying = @{}
        $script:VmSignature = $null      # show what the VMs really have now, also after an error
        if (-not $ok) { [System.Windows.MessageBox]::Show("Not everything could be changed:`n`n$err`n`nThe log below shows the details.", 'Terrarium', 'OK', 'Error') | Out-Null }
    }
}

function Get-UiParent($Element, [type[]]$Types) {
    # The element itself or the nearest one around it that is of one of these types.
    while ($Element -is [System.Windows.Media.Visual]) {
        foreach ($t in $Types) { if ($Element -is $t) { return $Element } }
        $Element = [System.Windows.Media.VisualTreeHelper]::GetParent($Element)
    }
}

$ui.AutoApplyBox.IsChecked = [bool](Get-AicSetting -Name TableAutoApply -Default $true)
$ui.AutoApplyBox.Add_Click({
    try { Set-AicSetting -Name TableAutoApply -Value ([bool]$ui.AutoApplyBox.IsChecked) } catch { Add-LogLine 'Error' "Could not save the choice: $($_.Exception.Message)" }
    if ($ui.AutoApplyBox.IsChecked) { Start-TableApply }
    Update-Buttons
})
$ui.BtnTableApply.Add_Click({ Start-TableApply })
$ui.EditBox.Add_Click({
    if (-not $ui.EditBox.IsChecked -and -not $ui.AutoApplyBox.IsChecked -and $script:TableEdits.Count) {
        # Ticked again while the question is open, so that the timer does not apply anything yet.
        $ui.EditBox.IsChecked = $true
        $a = [System.Windows.MessageBox]::Show("Changes in the table are not applied yet ($(@($script:TableEdits.Keys | Sort-Object) -join ', ')).`n`nApply them now?  No: drop them.", 'Terrarium', 'YesNoCancel', 'Question')
        if ($a -eq 'Cancel') { return }
        if ($a -eq 'No') { $script:TableEdits = @{}; $script:VmSignature = $null; $script:LastRefresh = [datetime]::MinValue }
        $ui.EditBox.IsChecked = $false
        Start-TableApply
    }
    $ui.VmList.Tag = if ($ui.EditBox.IsChecked) { 'edit' } else { $null }
    Update-Buttons
})

$ui.VmList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($src, $e)
    $box = $e.OriginalSource
    if ($box -is [System.Windows.Controls.CheckBox] -and $box.Tag) { Set-TableEdit $box.DataContext $box.Tag ([bool]$box.IsChecked) }
})
$ui.VmList.AddHandler([System.Windows.Controls.Primitives.Selector]::SelectionChangedEvent, [System.Windows.Controls.SelectionChangedEventHandler]{
    param($src, $e)
    $box = $e.OriginalSource
    if ($box -isnot [System.Windows.Controls.ComboBox] -or $null -eq $box.SelectedItem) { return }
    $item = $box.DataContext
    if (-not $item -or -not $item.PSObject.Properties['Raw']) { return }
    # Also raised when the list fills its cells: then the value is the one the cell has anyway.
    $value = if ($box.Tag -eq 'Cpu') { [int]$box.SelectedItem } else { "$($box.SelectedItem)" }
    $shown = Get-TableValue $item $box.Tag
    if ($value -eq $shown) { return }
    if ($value -eq 'Open' -and (Get-TableValue $item 'Isolation' -Saved) -ne 'Open') {
        $box.IsDropDownOpen = $false
        if (-not (Confirm-OpenNetwork $item.Name)) { $box.SelectedItem = "$shown"; return }
    }
    Set-TableEdit $item $box.Tag $value
})
# The wheel scrolls the list; it must not change a closed dropdown under the mouse.
$ui.VmList.Add_PreviewMouseWheel({
    param($src, $e)
    $box = Get-UiParent $e.OriginalSource ([System.Windows.Controls.ComboBox])
    if ($box -and -not $box.IsDropDownOpen) { $e.Handled = $true }
})

$ui.VmList.Add_SelectionChanged({ Update-Buttons })
$ui.VmList.Add_MouseDoubleClick({
    param($src, $e)
    # Two quick clicks on a checkbox or dropdown are not meant to open the VM.
    if (Get-UiParent $e.OriginalSource ([System.Windows.Controls.ComboBox], [System.Windows.Controls.ComboBoxItem], [System.Windows.Controls.CheckBox])) { return }
    $v = Get-SelectedVm
    if ($v -and $v.State -eq 'Running') { Open-Vm $v $script:TerminalProgram }
})

$ui.BtnCopyLog.Add_Click({ [System.Windows.Clipboard]::SetText((($script:LogItems | ForEach-Object { $_.Text }) -join "`r`n")) })
$ui.BtnClearLog.Add_Click({ $script:LogItems.Clear() })
$ui.BtnLogFolder.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$(Join-Path $script:Root 'logs')`"" })
$ui.BtnOpenLog.Add_Click({
    $f = Get-ChildItem -LiteralPath (Join-Path $script:Root 'logs') -Filter '*.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($f) { Start-Process notepad.exe -ArgumentList "`"$($f.FullName)`"" }
})

$win.Add_Closing({
    param($src, $e)
    if ($script:Op) {
        $a = [System.Windows.MessageBox]::Show("'$($script:Op.Title)' is still running. Closing now may leave it half done.`n`nClose anyway?", 'Terrarium', 'YesNo', 'Warning')
        if ($a -ne 'Yes') { $e.Cancel = $true; return }
    }
    if ($script:TableEdits.Count) {
        $a = [System.Windows.MessageBox]::Show("Changes in the table are not applied yet ($(@($script:TableEdits.Keys | Sort-Object) -join ', ')).`n`nClose without them?", 'Terrarium', 'YesNo', 'Warning')
        if ($a -ne 'Yes') { $e.Cancel = $true }
    }
})

# ---------------------------------------------------------------------------------------------
# Go
# ---------------------------------------------------------------------------------------------

try {
    Add-LogLine 'Info' "Terrarium $script:Version - tool folder $script:Root"
    Update-VmList
    $win.Add_ContentRendered({ Start-HostCheck; try { Start-UpdateCheck } catch { } })
    $timer.Start()
    [void]$win.ShowDialog()
} catch {
    Show-Fatal "Terrarium stopped: $($_.Exception.Message)`n$($_.ScriptStackTrace)"
} finally {
    $timer.Stop()
    try { $script:Worker.Close() } catch { }
}

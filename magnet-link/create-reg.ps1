[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$PreferredClient,
    [string]$ExportRegPath,
    [switch]$NoIcon,
    [switch]$DryRun
)

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts = (Get-Date).ToString('u')
    Write-Host "[$ts][$Level] $Message"
}

function Get-UninstallEntries {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $entries = foreach ($p in $paths) {
        try { Get-ItemProperty -Path $p -ErrorAction SilentlyContinue } catch { }
    }
    $entries | Where-Object { $_.DisplayName } | ForEach-Object {
        [PSCustomObject]@{
            DisplayName    = $_.DisplayName
            DisplayIcon    = $_.DisplayIcon
            InstallLocation= $_.InstallLocation
            UninstallString= $_.UninstallString
            Publisher      = $_.Publisher
            PSPath         = $_.PSPath
        }
    }
}

function Normalize-ExeFromDisplayIcon {
    param([string]$DisplayIcon)
    if (-not $DisplayIcon) { return $null }
    $icon = $DisplayIcon.Trim()
    # Remove trailing ,0 or ,1 index
    if ($icon -match ',\s*\d+$') { $icon = $icon -replace ',\s*\d+$','' }
    # Strip surrounding quotes
    if ($icon.StartsWith('"') -and $icon.EndsWith('"')) { $icon = $icon.Trim('"') }
    if (Test-Path -LiteralPath $icon) { return $icon }
    return $null
}

function Find-ExeInFolder {
    param(
        [string]$Folder,
        [string[]]$ExeNames
    )
    if (-not $Folder) { return $null }
    if (-not (Test-Path -LiteralPath $Folder)) { return $null }
    foreach ($exe in $ExeNames) {
        $p = Join-Path -Path $Folder -ChildPath $exe
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Search-ExeInRoots {
    param([string[]]$Roots, [string[]]$ExeNames, [int]$Depth = 3)
    foreach ($root in $Roots) {
        if (-not $root) { continue }
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($exe in $ExeNames) {
            try {
                # Compatible with Windows PowerShell 5.1 (no -Depth parameter)
                $hit = Get-ChildItem -LiteralPath $root -Recurse -Filter $exe -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($hit) { return $hit.FullName }
            } catch { }
        }
    }
    return $null
}

# Scoop support helpers (simplified to match working find.ps1)
function Get-ScoopRoot {
    $candidates = @()
    if ($env:SCOOP) { $candidates += $env:SCOOP }
    if ($env:USERPROFILE) { $candidates += (Join-Path $env:USERPROFILE 'scoop') }
    if ($env:SCOOP_GLOBAL) { $candidates += $env:SCOOP_GLOBAL }
    $programData = [Environment]::GetFolderPath('CommonApplicationData')
    if ($programData) { $candidates += (Join-Path $programData 'scoop') }
    foreach ($r in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $r) { return $r }
    }
    return $null
}

function Find-ScoopClient {
    param([string[]]$Apps, [string]$Exe)
    $root = Get-ScoopRoot
    if (-not $root) { return $null }

    Write-Verbose "Scoop root: $root"

    foreach ($app in $Apps) {
        # 1) apps/<app>/current/<exe>
        $base = Join-Path $root "apps\$app\current"
        $candidate = Join-Path $base $Exe
        Write-Verbose "Checking Scoop path: $candidate"
        if (Test-Path -LiteralPath $candidate) {
            $execPath = (Resolve-Path -LiteralPath $candidate).Path
            Write-Verbose "Found via Scoop apps/current: $execPath"
            return [pscustomobject]@{ Name = $app; Exec = $execPath; Source = "Scoop ($app)"; Score = 100 }
        }

        # 1.1) If 'current' missing, scan versioned folders and pick the latest
        $appDir = Join-Path $root "apps\$app"
        if (Test-Path -LiteralPath $appDir) {
            try {
                $vers = Get-ChildItem -LiteralPath $appDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'current' }
                foreach ($v in ($vers | Sort-Object Name -Descending)) {
                    $vc = Join-Path $v.FullName $Exe
                    Write-Verbose "Checking Scoop versioned path: $vc"
                    if (Test-Path -LiteralPath $vc) {
                        $execPath = (Resolve-Path -LiteralPath $vc).Path
                        return [pscustomobject]@{ Name = $app; Exec = $execPath; Source = "Scoop ($app)"; Score = 100 }
                    }
                }
            } catch { }
        }

        # 2) shims/<exe>
        $shim = Join-Path (Join-Path $root 'shims') $Exe
        Write-Verbose "Checking Scoop shim: $shim"
        if (Test-Path -LiteralPath $shim) {
            $execPath = (Resolve-Path -LiteralPath $shim).Path
            Write-Verbose "Found via Scoop shim: $execPath"
            return [pscustomobject]@{ Name = $app; Exec = $execPath; Source = "Scoop shim ($app)"; Score = 95 }
        }
    }
    return $null
}

# Client definitions (mirroring working find.ps1)
$KnownClients = @(
    @{ Key = 'qbittorrent';      Exe = 'qbittorrent.exe';       Scoop=@('qbittorrent','qbittorrent-enhanced'); Dirs=@('qBittorrent','qBittorrent Enhanced') },
    @{ Key = 'transmission';     Exe = 'transmission-qt.exe';   Scoop=@('transmission'); Dirs=@('Transmission') },
    @{ Key = 'deluge';           Exe = 'deluge.exe';            Scoop=@('deluge'); Dirs=@('Deluge') },
    @{ Key = 'utorrent';         Exe = 'utorrent.exe';          Scoop=@('utorrent'); Dirs=@('uTorrent') },
    @{ Key = 'picotorrent';      Exe = 'PicoTorrent.exe';       Scoop=@('picotorrent'); Dirs=@('PicoTorrent') },
    @{ Key = 'tixati';           Exe = 'tixati.exe';            Scoop=@('tixati'); Dirs=@('Tixati') },
    @{ Key = 'biglybt';          Exe = 'BiglyBT.exe';           Scoop=@('biglybt'); Dirs=@('BiglyBT') },
    @{ Key = 'bitcomet';         Exe = 'BitComet.exe';          Scoop=@('bitcomet'); Dirs=@('BitComet') }
)

# Non-Scoop detection helpers
function Find-ClientInCommonPaths([string[]]$dirs, [string]$exe) {
    $bases = @(
        ${env:ProgramFiles},
        ${env:ProgramFiles(x86)},
        (Join-Path $env:LOCALAPPDATA 'Programs'),
        $env:LOCALAPPDATA,
        $env:APPDATA
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique

    foreach ($base in $bases) {
        foreach ($d in $dirs) {
            $candidate = Join-Path (Join-Path $base $d) $exe
            if (Test-Path $candidate) {
                return [pscustomobject]@{
                    Name = $d
                    Exec = (Resolve-Path $candidate).Path
                    Source = "Path ($((Split-Path $candidate -Parent)))"
                    Score = 70
                }
            }
        }
    }
    return $null
}

function Find-ClientInPATH([string]$exe) {
    $cmd = Get-Command $exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Path) {
        return [pscustomobject]@{
            Name = [IO.Path]::GetFileNameWithoutExtension($exe)
            Exec = (Resolve-Path $cmd.Path).Path
            Source = "PATH"
            Score = 60
        }
    }
    return $null
}

# Main discovery function (matching working find.ps1)
function Get-BitTorrentClients {
    $candidates = @()
    foreach ($k in $KnownClients) {
        # Try Scoop first (highest priority)
        $fromScoop = Find-ScoopClient -apps $k.Scoop -exe $k.Exe
        if ($fromScoop) { $candidates += $fromScoop }

        # Try common paths
        $fromPaths = Find-ClientInCommonPaths -dirs $k.Dirs -exe $k.Exe
        if ($fromPaths) { $candidates += $fromPaths }

        # Try PATH
        $fromPATH = Find-ClientInPATH -exe $k.Exe
        if ($fromPATH) { $candidates += $fromPATH }
    }
    
    # Deduplicate by executable path and sort by score
    $deduped = $candidates | Sort-Object Exec -Unique | Sort-Object -Property @{Expression='Score';Descending=$true}
    
    # Convert to expected format for compatibility with rest of script
    $found = @()
    foreach ($c in $deduped) {
        $found += [PSCustomObject]@{ Name=$c.Name; ExePath=$c.Exec; Source=$c.Source }
    }

    if (-not $found -or $found.Count -eq 0) { Write-Verbose 'No clients detected.' }
    # Include currently registered handler as a candidate if it points to a known client
    try {
        $cmdKey = 'HKCU:\Software\Classes\magnet\shell\open\command'
        if (Test-Path $cmdKey) {
            $current = (Get-Item -LiteralPath $cmdKey).GetValue('')
            if ($current) {
                if ($current -match '"([^"]+)"') {
                    $currExe = $Matches[1]
                    if (Test-Path -LiteralPath $currExe) {
                        $name = ($known | Where-Object { ($currExe | Split-Path -Leaf) -in $_.ExeNames } | Select-Object -First 1).Name
                        if (-not $name) { $name = 'CurrentHandler' }
                        $found += [PSCustomObject]@{ Name=$name; ExePath=(Resolve-Path -LiteralPath $currExe).Path; Source='CurrentAssociation' }
                    }
                }
            }
        }
    } catch { }

    # Deduplicate by exe path
    $found | Sort-Object -Property ExePath -Unique
}

function Set-MagnetAssociation {
    param([string]$ExePath, [switch]$NoIcon)

    $exe = (Resolve-Path -LiteralPath $ExePath).Path
    $regBase = 'HKCU:\Software\Classes\magnet'

    if ($PSCmdlet.ShouldProcess("magnet URL protocol", "Associate with $exe")) {
        New-Item -Path $regBase -Force | Out-Null
        # Set default description
        Set-Item -Path $regBase -Value 'URL:magnet Protocol'
        # Mark as URL Protocol
        New-ItemProperty -Path $regBase -Name 'URL Protocol' -Value '' -PropertyType String -Force | Out-Null

        if (-not $NoIcon) {
            New-Item -Path (Join-Path $regBase 'DefaultIcon') -Force | Out-Null
            Set-Item -Path (Join-Path $regBase 'DefaultIcon') -Value ("$exe,0")
        }

        $cmdKey = Join-Path $regBase 'shell\open\command'
        New-Item -Path $cmdKey -Force | Out-Null
        $command = '"{0}" "%1"' -f $exe
        Set-Item -Path $cmdKey -Value $command

        Write-Log "magnet protocol now associated with: $exe" 'SUCCESS'
    }
}

function Export-MagnetAssociationRegFile {
    param([string]$ExePath, [string]$ExportRegPath, [switch]$NoIcon)

    $full = (Resolve-Path -LiteralPath $ExePath).Path
    $escaped = $full -replace '\\','\\'
    $command = '"{0}" "%1"' -f $escaped
    $iconVal = if ($NoIcon) { $null } else { "$escaped,0" }

    $lines = @()
    $lines += 'Windows Registry Editor Version 5.00'
    $lines += ''
    $lines += '[HKEY_CURRENT_USER\Software\Classes\magnet]'
    $lines += '@="URL:magnet Protocol"'
    $lines += '"URL Protocol"=""'
    if ($iconVal) {
        $lines += ''
        $lines += '[HKEY_CURRENT_USER\Software\Classes\magnet\DefaultIcon]'
        $lines += '@="' + $iconVal + '"'
    }
    $lines += ''
    $lines += '[HKEY_CURRENT_USER\Software\Classes\magnet\shell]'
    $lines += ''
    $lines += '[HKEY_CURRENT_USER\Software\Classes\magnet\shell\open]'
    $lines += ''
    $lines += '[HKEY_CURRENT_USER\Software\Classes\magnet\shell\open\command]'
    $lines += '@="' + $command + '"'

    $content = $lines -join [Environment]::NewLine

    $dir = Split-Path -Path $ExportRegPath -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    # .reg files are typically UTF-16 LE encoded
    Set-Content -LiteralPath $ExportRegPath -Value $content -Encoding Unicode
    Write-Log "Exported .reg file to: $ExportRegPath" 'SUCCESS'
}

try {
    Write-Log 'Scanning for installed BitTorrent clients...'
    $clients = Get-BitTorrentClients

    if (-not $clients -or $clients.Count -eq 0) {
        Write-Log 'No BitTorrent clients detected automatically.' 'WARN'
        Write-Log 'You can pass -PreferredClient to hint (e.g., qbittorrent, utorrent), or specify a path manually when prompted.' 'INFO'
    }

    $selected = $null

    if ($PreferredClient) {
        $pref = $PreferredClient.Trim()
        # try exact and partial matches by name, then by exe leaf
        $selected = $clients | Where-Object { $_.Name -ieq $pref } | Select-Object -First 1
        if (-not $selected) { $selected = $clients | Where-Object { $_.Name -like "*${pref}*" } | Select-Object -First 1 }
        if (-not $selected) { $selected = $clients | Where-Object { (Split-Path $_.ExePath -Leaf) -like "*${pref}*" } | Select-Object -First 1 }
    }

    if (-not $selected) {
        if ($clients.Count -eq 1) {
            $selected = $clients[0]
        } elseif ($clients.Count -gt 1) {
            Write-Host ''
            Write-Host 'Multiple clients detected. Choose one:' -ForegroundColor Cyan
            for ($i=0; $i -lt $clients.Count; $i++) {
                $c = $clients[$i]
                Write-Host ("[{0}] {1} -> {2}" -f ($i+1), $c.Name, $c.ExePath)
            }
            $choice = Read-Host 'Enter number (or press Enter to cancel)'
            if ([string]::IsNullOrWhiteSpace($choice)) { throw 'Operation cancelled by user.' }
            $parsed = 0
            if (-not [int]::TryParse($choice, [ref]$parsed)) { throw 'Invalid selection.' }
            $idx = $parsed - 1
            if ($idx -lt 0 -or $idx -ge $clients.Count) { throw 'Selection out of range.' }
            $selected = $clients[$idx]
        } else {
            # Prompt for manual path
            while ($true) {
                $manual = Read-Host 'Enter full path to the torrent client executable (e.g., C:\\Program Files\\qBittorrent\\qbittorrent.exe). Press Enter to cancel'
                if ([string]::IsNullOrWhiteSpace($manual)) { throw 'Operation cancelled by user.' }
                if (-not (Test-Path -LiteralPath $manual)) {
                    Write-Host "File not found: $manual" -ForegroundColor Yellow
                    continue
                }
                $selected = [PSCustomObject]@{ Name='Manual'; ExePath=(Resolve-Path -LiteralPath $manual).Path; Source='Manual' }
                break
            }
        }
    }

    Write-Log ("Selected client: {0} -> {1}" -f $selected.Name, $selected.ExePath)

    if ($ExportRegPath) {
        Export-MagnetAssociationRegFile -ExePath $selected.ExePath -ExportRegPath $ExportRegPath -NoIcon:$NoIcon
    }

    if ($DryRun) {
        Write-Log 'Dry run: not applying registry changes. Use without -DryRun to apply.' 'WARN'
    } else {
        Set-MagnetAssociation -ExePath $selected.ExePath -NoIcon:$NoIcon -Verbose:$VerbosePreference
        # Basic verification
        $cmdKey = 'HKCU:\Software\Classes\magnet\shell\open\command'
        $val = (Get-Item -LiteralPath $cmdKey -ErrorAction SilentlyContinue).GetValue('')
        if ($val -and ($val -match '"([^"]+)"') -and ((Resolve-Path $Matches[1]).Path -eq (Resolve-Path $selected.ExePath).Path)) {
            Write-Log 'Verification passed: registry points to the selected client.' 'SUCCESS'
        } else {
            Write-Log 'Warning: verification did not confirm the expected value. Please check Default Apps settings if Windows overrides protocol handlers.' 'WARN'
        }
    }

    Write-Log 'Done.'
}
catch {
    Write-Error $_
    exit 1
}
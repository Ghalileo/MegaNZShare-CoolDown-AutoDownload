<#
Downloads MEGA files one at a time with MEGAcmd. When a download is stopped by
the transfer quota, it waits and tries again. Safe to rerun: finished files are skipped.

Folder link:
  .\Get-MegaFiles.ps1 -FolderLink 'https://mega.nz/folder/XXXX#KEY' -Destination 'D:\Videos'
List of file links (one per line in a text file):
  .\Get-MegaFiles.ps1 -LinksFile .\links.txt -Destination 'D:\Videos'
#>
param(
    [string]$FolderLink,
    [string]$LinksFile,
    [string]$Destination = "$env:USERPROFILE\Downloads\Mega",
    [int]$WaitMinutes = 30,
    [int]$MaxAttempts = 48,      # per file; 48 x 30 min = 24 hours of waiting
    [string]$MegaDir = "$env:LOCALAPPDATA\MEGAcmd"
)

$candidates = @(
    "$MegaDir\MEGAclient.exe",
    "$([Environment]::GetFolderPath('LocalApplicationData'))\MEGAcmd\MEGAclient.exe",
    "$HOME\AppData\Local\MEGAcmd\MEGAclient.exe",
    "$env:LOCALAPPDATA\MEGAcmd\MEGAclient.exe",
    "$env:ProgramFiles\MEGAcmd\MEGAclient.exe",
    "${env:ProgramFiles(x86)}\MEGAcmd\MEGAclient.exe",
    "$env:APPDATA\MEGAcmd\MEGAclient.exe"
)
$client = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if (-not $client) {
    $onPath = Get-Command 'MEGAclient.exe' -ErrorAction SilentlyContinue
    if ($onPath) { $client = $onPath.Source }
}
if (-not $client) {
    $found = Get-ChildItem -Path $env:LOCALAPPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:APPDATA `
        -Filter 'MEGAclient.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $client = $found.FullName }
}
if (-not $client) {
    throw "MEGAclient.exe not found. Install MEGAcmd from https://mega.io/cmd (not the MEGA desktop app), or pass -MegaDir with the folder that contains MEGAclient.exe."
}
Write-Host "Using MEGAcmd client: $client"

# Some sessions have user environment variables that point at a different profile
# than the real one. MEGAcmd builds its server path and pipe name from them, so
# reset them from the operating system's own values.
$env:USERPROFILE  = [Environment]::GetFolderPath('UserProfile')
$env:HOME         = $env:USERPROFILE
$env:LOCALAPPDATA = [Environment]::GetFolderPath('LocalApplicationData')
$env:APPDATA      = [Environment]::GetFolderPath('ApplicationData')
$env:USERNAME     = [Environment]::UserName
Write-Host "Running as $env:USERNAME, profile $env:USERPROFILE"
if ([bool]$FolderLink -eq [bool]$LinksFile) {
    throw "Give exactly one of -FolderLink or -LinksFile."
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
New-Item -ItemType Directory -Force -Path $Destination | Out-Null
$logFile = Join-Path $Destination 'download-log.txt'
$doneFile = Join-Path $Destination 'completed-links.txt'

function Write-Log([string]$Message) {
    $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}

# Run one download until it succeeds or attempts run out.
function Get-WithRetry([string]$Source, [string]$Target, [string]$Label) {
    for ($try = 1; $try -le $MaxAttempts; $try++) {
        Write-Log "Downloading $Label (attempt $try)"
        # Out-Host keeps the progress output out of the function's return value
        & $client get --ignore-quota-warn $Source $Target | Out-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Log "Finished $Label"
            return $true
        }
        if ($try -lt $MaxAttempts) {
            $next = (Get-Date).AddMinutes($WaitMinutes).ToString('HH:mm')
            Write-Log "Stopped (exit code $LASTEXITCODE). Quota or network. Retrying at $next"
            Start-Sleep -Seconds ($WaitMinutes * 60)
        }
    }
    Write-Log "GAVE UP on $Label"
    return $false
}

$failed = 0

if ($FolderLink) {
    & $client login $FolderLink | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Could not open the folder link. Check the link. If MEGAcmd is already logged in, run: & '$client' logout"
    }
    try {
        $files = @(& $client find / --type=f | Where-Object { $_.Trim() })
        if ($LASTEXITCODE -ne 0 -or $files.Count -eq 0) { throw "No files found in the folder." }
        Write-Log "Found $($files.Count) files"

        # Same listing again as handles (H:xxxxxxxx). Downloading by handle avoids any
        # problem with names, brackets or the folder's root path.
        $handles = @(& $client find / --type=f --print-only-handles | Where-Object { $_.Trim() })
        if ($LASTEXITCODE -ne 0 -or $handles.Count -ne $files.Count) {
            throw "Could not match file handles to names ($($handles.Count) handles, $($files.Count) files)."
        }
        Write-Log "First entry: '$($files[0])' = '$($handles[0])'"

        # Load the list of finished files. First time only: record the files already in the
        # destination (from earlier runs) as finished. If one of those is a partial file from an
        # interrupted run, delete it before running again.
        $done = @()
        if (Test-Path -LiteralPath $doneFile) {
            $done = @(Get-Content -LiteralPath $doneFile)
        } else {
            $root = (Resolve-Path -LiteralPath $Destination).Path.TrimEnd('\')
            $done = @(Get-ChildItem -LiteralPath $root -Recurse -File |
                Where-Object { $_.Name -notin 'download-log.txt', 'completed-links.txt' } |
                ForEach-Object { $_.FullName.Substring($root.Length + 1) })
            if ($done.Count -gt 0) {
                Set-Content -LiteralPath $doneFile -Value $done
                Write-Log "Recorded $($done.Count) files already in the destination as finished"
            }
        }

        for ($n = 0; $n -lt $files.Count; $n++) {
            $remote = $files[$n]
            $handle = $handles[$n].Trim()
            if ($handle -notlike 'H:*') { $handle = "H:$handle" }
            $relative = $remote.TrimStart('/').Replace('/', '\')
            $local = Join-Path $Destination $relative
            if ($done -contains $relative) { Write-Log "Skipping $relative (already finished)"; continue }
            # A file on disk that is not recorded as finished is a leftover partial: remove it
            if (Test-Path -LiteralPath $local) { Remove-Item -LiteralPath $local -Force }

            $folder = Split-Path -Parent $local
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            if (Get-WithRetry $handle $folder $relative) {
                Add-Content -LiteralPath $doneFile -Value $relative
                $done += $relative
            } else { $failed++ }
        }
    }
    finally {
        & $client logout | Out-Host
    }
}
else {
    $links = @(Get-Content -LiteralPath $LinksFile -ErrorAction Stop |
        ForEach-Object { $_.Trim() } | Where-Object { $_ -like 'https://mega*' })
    if ($links.Count -eq 0) { throw "No MEGA links found in $LinksFile" }
    $done = @()
    if (Test-Path -LiteralPath $doneFile) { $done = @(Get-Content -LiteralPath $doneFile) }

    $i = 0
    foreach ($link in $links) {
        $i++
        $label = "link $i of $($links.Count)"
        if ($done -ccontains $link) { Write-Log "Skipping $label (already done)"; continue }
        if (Get-WithRetry $link $Destination $label) {
            Add-Content -LiteralPath $doneFile -Value $link
        } else { $failed++ }
    }
}

Write-Log "Run complete. Failed files: $failed"

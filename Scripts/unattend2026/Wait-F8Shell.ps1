# Wait until every F8 command prompt is closed (WinPE only; returns at once elsewhere).
# F8 prompts are the cmd.exe children of X:\Deploy\NDTF8.exe, the hotkey listener StartDeploy.cmd starts in the
# boot image. Called right before WinPE reboots or shuts down, so a prompt opened for troubleshooting is never
# cut off - the MDT / ConfigMgr F8 behaviour. Returns $true when it had to wait.
#   -Log    : script block called with (Message, Level); default is the console.
#   -OnWait : script block called once when waiting starts (e.g. to report it to the NDT Monitor).
param(
    [scriptblock]$Log,
    [scriptblock]$OnWait,
    [int]$PollSeconds = 2
)

$say = {
    param([string]$Message, [string]$Level = 'INFO')
    if ($Log) { $null = & $Log $Message $Level } else { Write-Host $Message -ForegroundColor Yellow }
}

function Get-F8Shell {
    $listeners = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='NDTF8.exe'" -ErrorAction SilentlyContinue)
    foreach ($l in $listeners) {
        Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId=$($l.ProcessId) AND Name='cmd.exe'" -ErrorAction SilentlyContinue
    }
}

if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT')) { return $false }

$waited = $false
while ($true) {
    $shells = @(Get-F8Shell)
    if ($shells.Count -eq 0) { break }
    if (-not $waited) {
        & $say "Waiting for $($shells.Count) F8 command prompt(s) to be closed before WinPE restarts (PID $(($shells | ForEach-Object { $_.ProcessId }) -join ', '))" 'WARN'
        if ($OnWait) { try { $null = & $OnWait } catch { } }
        $waited = $true
    }
    Start-Sleep -Seconds $PollSeconds
}
if ($waited) { & $say 'F8 command prompt(s) closed - continuing' 'INFO' }
return $waited

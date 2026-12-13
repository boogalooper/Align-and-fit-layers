param([Parameter(Mandatory=$true)][string]$Runtime)
$ErrorActionPreference = 'Stop'
$Runtime = [IO.Path]::GetFullPath($Runtime).TrimEnd('\')
$sharedPython = Join-Path (Split-Path -Parent $Runtime) 'SharedRuntime\python'
$serverPath = Join-Path $Runtime 'venv\align-fit-api.pyw'
$legacyPath = Join-Path $Runtime 'align-fit-api.pyw'
$serverArgument = '(?i)(?:^|\s)(?:"(?:' + [regex]::Escape($serverPath) + '|' + [regex]::Escape($legacyPath) + ')"|(?:' + [regex]::Escape($serverPath) + '|' + [regex]::Escape($legacyPath) + '))\s*$'

function Get-Ports {
    @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -in 6320,6321 })
}
function Is-AlignFit($process) {
    $process -and $process.Name -in 'python.exe','pythonw.exe' -and
    $process.ExecutablePath -and ($process.ExecutablePath.StartsWith($Runtime + '\', [StringComparison]::OrdinalIgnoreCase) -or
     $process.ExecutablePath.StartsWith($sharedPython + '\', [StringComparison]::OrdinalIgnoreCase)) -and
    $process.CommandLine -and $process.CommandLine -match $serverArgument
}
function Get-Owner {
    $listeners = @(Get-NetTCPConnection -State Listen | Where-Object { $_.LocalPort -eq 6320 })
    $owners = @($listeners | Select-Object -ExpandProperty OwningProcess -Unique)
    if ($owners.Count -ne 1 -or $listeners.Count -ne 1 -or $listeners[0].LocalAddress -ne '127.0.0.1') {
        throw 'Cannot identify the exclusive AlignFit listener on 127.0.0.1:6320.'
    }
    $process = Get-CimInstance Win32_Process -Filter ('ProcessId = ' + $owners[0])
    if (-not (Is-AlignFit $process)) { throw 'TCP port 6320 belongs to another or unverified process. It will not be stopped.' }
    return $process
}
function Confirm-Owner($original) {
    if (@(Get-Ports | Where-Object Port -eq 6321).Count) { throw 'TCP port 6321 is in use. Finish the Photoshop operation first.' }
    $current = Get-Owner
    if ($current.ProcessId -ne $original.ProcessId -or $current.CreationDate -ne $original.CreationDate) {
        throw 'The server process changed during the check. Run the installer again.'
    }
}
function Send-Command([string]$kind) {
    $client = New-Object Net.Sockets.TcpClient
    try {
        $client.Connect('127.0.0.1',6320)
        $client.ReceiveTimeout = 3000
        $client.SendTimeout = 3000
        $stream = $client.GetStream()
        $message = '{"type":"' + $kind + '","message":"AlignFitRuntime"}' + "`n"
        $bytes = [Text.Encoding]::UTF8.GetBytes($message)
        $stream.Write($bytes,0,$bytes.Length)
        if ($kind -eq 'exit') { return }
        $reader = [IO.StreamReader]::new($stream)
        try { return $reader.ReadLine() } finally { $reader.Dispose() }
    } finally { $client.Dispose() }
}
function Wait-Stopped($process) {
    $deadline = [DateTime]::UtcNow.AddSeconds(12)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($process.HasExited -and @(Get-Ports).Count -eq 0) {
            Start-Sleep -Milliseconds 250
            if (@(Get-Ports).Count -eq 0) { return }
        }
        Start-Sleep -Milliseconds 200
    }
    throw 'The server did not exit or a TCP port remains in use. No runtime files were updated.'
}
try {
    $ports = @(Get-Ports)
    if (@($ports | Where-Object Port -eq 6321).Count) { throw 'TCP port 6321 is in use. Finish the Photoshop operation first.' }
    if (-not @($ports | Where-Object Port -eq 6320).Count) {
        # Also catch a private server which is still loading before bind().
        $starting = @(Get-CimInstance Win32_Process -Filter "Name = 'pythonw.exe' OR Name = 'python.exe'" | Where-Object { Is-AlignFit $_ })
        if ($starting.Count) { throw 'AlignFit server is starting or exiting. Finish the Photoshop operation and run the installer again.' }
        if (@(Get-Ports).Count) { throw 'A TCP port became occupied. Run the installer again.' }
        Write-Host 'AlignFit server is not running.'
        exit 0
    }
    $owner = Get-Owner
    $process = [Diagnostics.Process]::GetProcessById([int]$owner.ProcessId)
    try {
        # Capture the handle so a recycled PID is not mistaken for this process.
        $null = $process.Handle
        Confirm-Owner $owner
        Write-Host 'Requesting AlignFit server shutdown...'
        $line = Send-Command 'installer_shutdown'
        if ([string]::IsNullOrEmpty($line)) {
            # Old servers answer through 6321 and cannot report busy state.
            # If 6321 is free and the verified owner on 6320 did not change,
            # stop the legacy server automatically without prompting.
            if ($process.HasExited) { Wait-Stopped $process; exit 0 }
            Confirm-Owner $owner
            Write-Host 'Stopping previous server (legacy protocol)...'
            Send-Command 'exit'
        } else {
            $reply = ConvertFrom-Json -InputObject $line
            if ($reply.service -ne 'AlignFitRuntime') { throw 'Unexpected server reply. No process will be terminated.' }
            if ($reply.status -eq 'busy') { throw 'AlignFit server is busy. Finish or cancel the operation and retry.' }
            if ($reply.status -ne 'stopping') { throw 'Server refused shutdown.' }
        }
        Wait-Stopped $process
        Write-Host 'Previous AlignFit server stopped.'
    } finally { $process.Dispose() }
    exit 0
} catch {
    Write-Host ('[ERROR] ' + $_.Exception.Message)
    exit 1
}

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$LaunchSpecPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedSpecPath = [System.IO.Path]::GetFullPath($LaunchSpecPath)
if (-not (Test-Path -LiteralPath $resolvedSpecPath -PathType Leaf)) {
    throw "Worker launch spec does not exist."
}
if ((Get-Item -LiteralPath $resolvedSpecPath).Length -gt 65536) {
    throw "Worker launch spec exceeds 64 KiB."
}

$spec = [System.IO.File]::ReadAllText($resolvedSpecPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$requiredKeys = @("schema_version", "project_root", "worker_dir", "executable", "arguments", "timeout_seconds", "heartbeat_seconds")
$actualKeys = @(Get-Member -InputObject $spec -MemberType NoteProperty | Select-Object -ExpandProperty Name)
if ($actualKeys.Count -ne $requiredKeys.Count -or @($requiredKeys | Where-Object { $actualKeys -notcontains $_ }).Count -gt 0) {
    throw "Worker launch spec fields are invalid."
}
if ([int]$spec.schema_version -ne 1) {
    throw "Worker launch spec schema_version must be 1."
}

$projectRoot = [System.IO.Path]::GetFullPath([string]$spec.project_root)
$workerDir = [System.IO.Path]::GetFullPath([string]$spec.worker_dir)
$rootPrefix = $projectRoot.TrimEnd('\') + '\'
if (-not (Test-Path -LiteralPath $projectRoot -PathType Container)) {
    throw "Project root does not exist."
}
if (-not $workerDir.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Worker directory must stay inside the project root."
}
if (-not (Test-Path -LiteralPath $workerDir -PathType Container)) {
    throw "Worker directory does not exist."
}

$executable = [string]$spec.executable
if (-not [System.IO.Path]::IsPathRooted($executable)) {
    $resolvedCommand = Get-Command $executable -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $executable = $resolvedCommand.Source
}
$executable = [System.IO.Path]::GetFullPath($executable)
if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
    throw "Worker executable does not exist."
}
if ($spec.arguments -isnot [Array]) {
    throw "Worker arguments must be an array."
}
$workerArguments = @($spec.arguments | ForEach-Object {
    if ($_ -isnot [string]) { throw "Every worker argument must be a string." }
    [string]$_
})
$timeoutSeconds = [double]$spec.timeout_seconds
$heartbeatSeconds = [int]$spec.heartbeat_seconds
if ($timeoutSeconds -le 0 -or $heartbeatSeconds -lt 1 -or $heartbeatSeconds -gt 300) {
    throw "Worker timeout or heartbeat interval is invalid."
}

$stdoutPath = Join-Path $workerDir "worker-stdout.log"
$stderrPath = Join-Path $workerDir "worker-stderr.log"
$heartbeatPath = Join-Path $workerDir "worker-heartbeat.json"
$signalPath = Join-Path $workerDir "worker-signal.json"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function ConvertTo-WindowsCommandLineArgument {
    param([AllowEmptyString()] [string]$Argument)

    if ($Argument.Length -gt 0 -and $Argument -notmatch '[\s"]') { return $Argument }
    $quoted = '"'
    $backslashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') { $backslashes++; continue }
        if ($character -eq '"') {
            $quoted += ('\' * ($backslashes * 2 + 1)) + '"'
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) { $quoted += '\' * $backslashes; $backslashes = 0 }
        $quoted += $character
    }
    if ($backslashes -gt 0) { $quoted += '\' * ($backslashes * 2) }
    return $quoted + '"'
}

function Write-WorkerState {
    param(
        [Parameter(Mandatory)] [string]$Status,
        [Parameter(Mandatory)] [int]$ProcessId,
        [AllowNull()] [object]$ExitCode
    )

    $now = [System.DateTimeOffset]::UtcNow
    $state = [ordered]@{
        schema_version = 1
        status = $Status
        alive = $Status -eq "running"
        process_id = $ProcessId
        elapsed_seconds = [int][Math]::Floor(($now - $script:startedAt).TotalSeconds)
        exit_code = $ExitCode
        completed_at_utc = if ($Status -eq "running") { $null } else { $now.ToString("o") }
    }
    $json = $state | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($heartbeatPath, $json, $utf8NoBom)
    if ($Status -ne "running") {
        [System.IO.File]::WriteAllText($signalPath, $json, $utf8NoBom)
    }
}

function Stop-WorkerTree {
    param([Parameter(Mandatory)] [int]$ProcessId)

    $taskKill = Get-Command "taskkill.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $taskKill) {
        & $taskKill.Source /PID $ProcessId /T /F 2>$null | Out-Null
    } else {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    }
}

foreach ($stalePath in @($stdoutPath, $stderrPath, $heartbeatPath, $signalPath)) {
    if (Test-Path -LiteralPath $stalePath -PathType Leaf) {
        [System.IO.File]::Delete($stalePath)
    }
}

$isPowerShellScript = $executable.EndsWith(".ps1", [System.StringComparison]::OrdinalIgnoreCase)
if ($isPowerShellScript) {
    $processFile = (Get-Command "powershell.exe" -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $processArguments = @("-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", $executable) + $workerArguments
} else {
    $processFile = $executable
    $processArguments = $workerArguments
}

$argumentLine = @($processArguments | ForEach-Object { ConvertTo-WindowsCommandLineArgument -Argument $_ }) -join " "
$script:startedAt = [System.DateTimeOffset]::UtcNow
$process = $null
try {
    $process = Start-Process -FilePath $processFile -ArgumentList $argumentLine -WorkingDirectory $projectRoot `
        -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -WindowStyle Hidden -PassThru
    Write-WorkerState -Status "running" -ProcessId $process.Id -ExitCode $null
    $deadline = $script:startedAt.AddSeconds($timeoutSeconds)
    while (-not $process.WaitForExit($heartbeatSeconds * 1000)) {
        if ([System.DateTimeOffset]::UtcNow -ge $deadline) {
            Stop-WorkerTree -ProcessId $process.Id
            $process.WaitForExit()
            Write-WorkerState -Status "timed-out" -ProcessId $process.Id -ExitCode 124
            exit 124
        }
        Write-WorkerState -Status "running" -ProcessId $process.Id -ExitCode $null
    }
    $process.WaitForExit()
    $process.Refresh()
    $exitCode = [int]$process.ExitCode
    $status = if ($exitCode -eq 0) { "completed" } else { "failed" }
    Write-WorkerState -Status $status -ProcessId $process.Id -ExitCode $exitCode
    exit $exitCode
} catch {
    if ($null -ne $process -and -not $process.HasExited) {
        Stop-WorkerTree -ProcessId $process.Id
    }
    $failedId = if ($null -eq $process) { 0 } else { $process.Id }
    Write-WorkerState -Status "launch-failed" -ProcessId $failedId -ExitCode 125
    exit 125
}

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [Parameter(Mandatory)]
    [ValidatePattern("^[a-z0-9][a-z0-9-]{0,62}$")]
    [string]$TaskSlug,

    [string]$PlanPath,

    [ValidateRange(1, 720)]
    [int]$TimeoutMinutes = 60,

    [ValidateRange(1, 300)]
    [int]$HeartbeatSeconds = 20,

    [string]$AntigravityCli = "agy",

    [switch]$AutoApproveWorkerTools,

    [string]$FakeAgyPath,

    [double]$TestTimeoutSeconds = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function ConvertTo-NativeQuotedArgument {
    param([Parameter(Mandatory)][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }
    return '"' + $Value.Replace('"', '\"') + '"'
}

function Test-RecordedProcessAlive {
    param($Record)

    try {
        $process = Get-Process -Id ([int]$Record.pid) -ErrorAction Stop
        $recordedStart = [DateTimeOffset]::Parse([string]$Record.started_at_utc).UtcDateTime
        $actualStart = $process.StartTime.ToUniversalTime()
        return [Math]::Abs(($actualStart - $recordedStart).TotalSeconds) -le 10
    } catch {
        return $false
    }
}

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Project root does not exist: $resolvedRoot"
}

$taskRelDir = ".codex/orchestration/$TaskSlug"
$taskDir = Join-Path $resolvedRoot $taskRelDir
$backgroundDir = Join-Path $taskDir "background"
$activeRunPath = Join-Path $taskDir "active-run.json"
$startLockPath = Join-Path $taskDir ".background-start.lock"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
New-Item -ItemType Directory -Path $backgroundDir -Force | Out-Null

$lockStream = $null
try {
    try {
        $lockStream = [System.IO.File]::Open($startLockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch {
        throw "Another background launch is already being prepared for task '$TaskSlug'."
    }

    if (Test-Path -LiteralPath $activeRunPath -PathType Leaf) {
        try {
            $activeRecord = Get-Content -LiteralPath $activeRunPath -Raw | ConvertFrom-Json -ErrorAction Stop
            $recordedRunId = [string]$activeRecord.run_id
            if ($recordedRunId -match '^[0-9]{8}T[0-9]{9}Z-[a-f0-9]{8}$') {
                $recordedSignalPath = Join-Path $resolvedRoot "$taskRelDir/runs/$recordedRunId/multi-signal.json"
                if (-not (Test-Path -LiteralPath $recordedSignalPath -PathType Leaf) -and (Test-RecordedProcessAlive -Record $activeRecord)) {
                    throw "Background run '$recordedRunId' is still active for task '$TaskSlug'."
                }
            }
        } catch {
            if ($_.Exception.Message -like "Background run * is still active*") {
                throw
            }
            # A malformed or stale record cannot prove an active run and may be superseded.
        }
    }

    $runId = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssfffZ") + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $runRelDir = "$taskRelDir/runs/$runId"
    $signalRelPath = "$runRelDir/multi-signal.json"
    $stdoutRelPath = "$taskRelDir/background/$runId.stdout.log"
    $stderrRelPath = "$taskRelDir/background/$runId.stderr.log"
    $stdoutPath = Join-Path $resolvedRoot $stdoutRelPath
    $stderrPath = Join-Path $resolvedRoot $stderrRelPath
    $runnerPath = Join-Path $PSScriptRoot "run_multi_antigravity.ps1"

    $powerShellPath = (Get-Command powershell.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $runnerArgs = @(
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy", "Bypass",
        "-File", $runnerPath,
        "-ProjectRoot", $resolvedRoot,
        "-TaskSlug", $TaskSlug,
        "-RunId", $runId,
        "-TimeoutMinutes", [string]$TimeoutMinutes,
        "-HeartbeatSeconds", [string]$HeartbeatSeconds,
        "-AntigravityCli", $AntigravityCli
    )
    if ($PlanPath) { $runnerArgs += @("-PlanPath", $PlanPath) }
    if ($AutoApproveWorkerTools) { $runnerArgs += "-AutoApproveWorkerTools" }
    if ($FakeAgyPath) { $runnerArgs += @("-FakeAgyPath", $FakeAgyPath) }
    if ($TestTimeoutSeconds -gt 0) { $runnerArgs += @("-TestTimeoutSeconds", [string]$TestTimeoutSeconds) }

    $argumentLine = (@($runnerArgs | ForEach-Object { ConvertTo-NativeQuotedArgument -Value ([string]$_) }) -join " ")
    $startedAt = [DateTimeOffset]::UtcNow
    $process = Start-Process -FilePath $powerShellPath -ArgumentList $argumentLine -WorkingDirectory $resolvedRoot -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -PassThru

    $activeRecord = [ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-run"
        status = "running"
        task_slug = $TaskSlug
        run_id = $runId
        pid = $process.Id
        started_at_utc = $startedAt.ToString("o")
        run_dir = $runRelDir
        signal_path = $signalRelPath
        stdout_log = $stdoutRelPath
        stderr_log = $stderrRelPath
    }
    $activeJson = $activeRecord | ConvertTo-Json -Compress
    $activeTempPath = "$activeRunPath.$runId.tmp"
    try {
        [System.IO.File]::WriteAllText($activeTempPath, $activeJson, $utf8NoBom)
        Move-Item -LiteralPath $activeTempPath -Destination $activeRunPath -Force
    } catch {
        try { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw
    }

    Write-Output $activeJson
} finally {
    if ($null -ne $lockStream) {
        $lockStream.Dispose()
    }
    Remove-Item -LiteralPath $startLockPath -Force -ErrorAction SilentlyContinue
}

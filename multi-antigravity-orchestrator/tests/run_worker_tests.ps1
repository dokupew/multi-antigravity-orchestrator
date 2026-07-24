[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$workerRunner = Join-Path (Split-Path $PSScriptRoot -Parent) "scripts/run_one_antigravity_worker.ps1"
$fakeAgy = Join-Path $PSScriptRoot "fake_agy.ps1"
$powershellExe = (Get-Command "powershell.exe" -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("multi-antigravity-worker-tests-" + [Guid]::NewGuid().ToString("N"))
$passed = 0
$failed = 0

function Report-Test {
    param([string]$Name, [bool]$Success, [string]$Details = "")
    if ($Success) { $script:passed++; Write-Output "PASS: $Name" }
    else { $script:failed++; Write-Output "FAIL: $Name $Details" }
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    $parent = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Invoke-WorkerProcess {
    param([string]$SpecPath)
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $workerRunner + '" -LaunchSpecPath "' + $SpecPath + '"'
    $process = Start-Process -FilePath $powershellExe -ArgumentList $arguments -WindowStyle Hidden -PassThru
    $process.WaitForExit()
    $process.Refresh()
    return [int]$process.ExitCode
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    $contract = ".codex/orchestration/test/workers/worker.md"
    Write-Utf8 -Path (Join-Path $testRoot $contract) -Content '<!-- FAKE_WORKER_CONFIG {"sleep_ms":250,"status":"success"} -->'
    $workerDir = Join-Path $testRoot ".codex/orchestration/test/runs/run-one/workers/worker"
    New-Item -ItemType Directory -Path $workerDir -Force | Out-Null
    $prompt = "Read and obey $contract as the complete task contract. Before exiting, write .codex/orchestration/test/runs/run-one/workers/worker/result.json with exactly these top-level fields: status, changed_files, checks, risks, constraint_candidates, constraint_updates, token_usage. Also write report.md with Constraint Updates."
    $spec = [ordered]@{ schema_version = 1; project_root = $testRoot; worker_dir = $workerDir; executable = $fakeAgy; arguments = @("--print", $prompt); timeout_seconds = 5; heartbeat_seconds = 1 }
    $specPath = Join-Path $workerDir "launch-spec.json"
    Write-Utf8 -Path $specPath -Content ($spec | ConvertTo-Json -Depth 6 -Compress)
    $exitCode = Invoke-WorkerProcess -SpecPath $specPath
    $signal = Get-Content -LiteralPath (Join-Path $workerDir "worker-signal.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    Report-Test "Blocking worker returns a terminal signal" ($exitCode -eq 0 -and $signal.status -eq "completed" -and -not $signal.alive)
    Report-Test "Worker stdout and stderr stay isolated" ((Test-Path -LiteralPath (Join-Path $workerDir "worker-stdout.log")) -and (Test-Path -LiteralPath (Join-Path $workerDir "worker-stderr.log")))
    Report-Test "Worker handoff stays in its own directory" ((Test-Path -LiteralPath (Join-Path $workerDir "result.json")) -and (Test-Path -LiteralPath (Join-Path $workerDir "report.md")))

    $timeoutContract = ".codex/orchestration/test/workers/timeout.md"
    Write-Utf8 -Path (Join-Path $testRoot $timeoutContract) -Content '<!-- FAKE_WORKER_CONFIG {"hang":true} -->'
    $timeoutDir = Join-Path $testRoot ".codex/orchestration/test/runs/run-timeout/workers/timeout"
    New-Item -ItemType Directory -Path $timeoutDir -Force | Out-Null
    $timeoutPrompt = "Read and obey $timeoutContract as the complete task contract. Before exiting, write .codex/orchestration/test/runs/run-timeout/workers/timeout/result.json with exactly these top-level fields: status, changed_files, checks, risks, constraint_candidates, constraint_updates, token_usage."
    $timeoutSpec = [ordered]@{ schema_version = 1; project_root = $testRoot; worker_dir = $timeoutDir; executable = $fakeAgy; arguments = @("--print", $timeoutPrompt); timeout_seconds = 1; heartbeat_seconds = 1 }
    $timeoutSpecPath = Join-Path $timeoutDir "launch-spec.json"
    Write-Utf8 -Path $timeoutSpecPath -Content ($timeoutSpec | ConvertTo-Json -Depth 6 -Compress)
    $timeoutExit = Invoke-WorkerProcess -SpecPath $timeoutSpecPath
    $timeoutSignal = Get-Content -LiteralPath (Join-Path $timeoutDir "worker-signal.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    Report-Test "Timeout terminates the worker process tree" ($timeoutExit -eq 124 -and $timeoutSignal.status -eq "timed-out" -and $timeoutSignal.exit_code -eq 124)
} finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $resolved = [System.IO.Path]::GetFullPath($testRoot)
        $tempPrefix = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
        if ($resolved.StartsWith($tempPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
    }
}

Write-Output "Worker tests: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0

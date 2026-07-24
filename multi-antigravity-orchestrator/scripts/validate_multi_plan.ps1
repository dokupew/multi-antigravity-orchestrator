[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ProjectRoot,
    [Parameter(Mandatory)] [string]$PlanPath,
    [Parameter(Mandatory)] [string]$TaskSlug
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
$rootPrefix = $resolvedRoot.TrimEnd('\') + '\'
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) { throw "Project root does not exist." }

function Get-ExactKeys {
    param([Parameter(Mandatory)] [object]$Value)
    return @(Get-Member -InputObject $Value -MemberType NoteProperty | Select-Object -ExpandProperty Name)
}

function Assert-ExactKeys {
    param(
        [Parameter(Mandatory)] [object]$Value,
        [Parameter(Mandatory)] [string[]]$Expected,
        [Parameter(Mandatory)] [string]$Label
    )
    $actual = @(Get-ExactKeys -Value $Value)
    if ($actual.Count -ne $Expected.Count -or @($Expected | Where-Object { $actual -notcontains $_ }).Count -gt 0) {
        throw "$Label fields are invalid."
    }
}

function Normalize-RelativePath {
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Label,
        [switch]$Directory
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or [System.IO.Path]::IsPathRooted($Path)) { throw "$Label must be project-relative." }
    $normalized = $Path.Replace('\', '/').Trim('/')
    if ([string]::IsNullOrWhiteSpace($normalized) -or $normalized -match '(^|/)\.\.(/|$)' -or $normalized -match '(^|/)\.(/|$)') {
        throw "$Label contains unsafe traversal."
    }
    if ($Directory) { $normalized += '/' }
    $absolute = [System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $normalized))
    if (-not $absolute.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw "$Label escapes the project root." }
    return $normalized
}

function Test-PathInsideRoots {
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string[]]$Roots)
    $candidate = $Path.Replace('\', '/').Trim('/')
    if ($Path.EndsWith('/')) { $candidate += '/' }
    foreach ($root in $Roots) {
        $prefix = ([string]$root).Replace('\', '/').Trim('/') + '/'
        if ($candidate.TrimEnd('/') -eq $prefix.TrimEnd('/') -or $candidate.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-RootsOverlap {
    param([Parameter(Mandatory)] [string]$Left, [Parameter(Mandatory)] [string]$Right)
    $a = $Left.Replace('\', '/').Trim('/') + '/'
    $b = $Right.Replace('\', '/').Trim('/') + '/'
    return $a.StartsWith($b, [System.StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a, [System.StringComparison]::OrdinalIgnoreCase)
}

function Read-JsonFile {
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [int64]$Limit, [Parameter(Mandatory)] [string]$Label)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Label does not exist." }
    if ((Get-Item -LiteralPath $Path).Length -gt $Limit) { throw "$Label exceeds its byte limit." }
    try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { throw "$Label is not valid UTF-8 JSON." }
}

function Get-VerificationCommands {
    param([Parameter(Mandatory)] [string]$Path, [Parameter(Mandatory)] [string]$WorkerId)
    $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
    $headings = @()
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].TrimEnd() -ceq "## Verification") { $headings += $i } }
    if ($headings.Count -ne 1) { throw "Worker '$WorkerId' contract must contain exactly one ## Verification heading." }
    $sectionStart = $headings[0] + 1
    $sectionEnd = $lines.Count
    for ($i = $sectionStart; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^##\s+') { $sectionEnd = $i; break } }
    $openings = @()
    for ($i = $sectionStart; $i -lt $sectionEnd; $i++) { if ($lines[$i].Trim() -ceq '```powershell') { $openings += $i } }
    if ($openings.Count -ne 1) { throw "Worker '$WorkerId' Verification must contain exactly one powershell fenced block." }
    $cursor = $openings[0] + 1
    $commands = @()
    while ($cursor -lt $sectionEnd -and $lines[$cursor].Trim() -cne '```') {
        $command = $lines[$cursor]
        if (-not [string]::IsNullOrWhiteSpace($command)) {
            if ($command -cne $command.Trim() -or $command -match '[;`]' -or $command -match '(?i)\$\{?env:|%[A-Z_][A-Z0-9_]*%') {
                throw "Worker '$WorkerId' Verification contains an unsafe or non-canonical command line."
            }
            if ($commands -ccontains $command) { throw "Worker '$WorkerId' Verification contains a duplicate command." }
            $commands += $command
        }
        $cursor++
    }
    if ($cursor -ge $sectionEnd -or $commands.Count -lt 1) { throw "Worker '$WorkerId' Verification block is empty or unterminated." }
    return @($commands)
}

if ($TaskSlug -notmatch '^[a-z0-9][a-z0-9-]{0,62}$') { throw "TaskSlug is invalid." }
$resolvedPlanPath = [System.IO.Path]::GetFullPath($PlanPath)
if (-not $resolvedPlanPath.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw "PLAN.json must stay inside the project root." }
$plan = Read-JsonFile -Path $resolvedPlanPath -Limit 24576 -Label "PLAN.json"
Assert-ExactKeys -Value $plan -Expected @("schema_version", "task_slug", "max_concurrency", "project_manifest", "workers") -Label "PLAN.json"
if ([int]$plan.schema_version -ne 3) { throw "PLAN.json schema_version must be 3." }
if ([string]$plan.task_slug -ne $TaskSlug) { throw "PLAN.json task_slug does not match." }
if ([int]$plan.max_concurrency -lt 1 -or [int]$plan.max_concurrency -gt 3) { throw "max_concurrency must be between 1 and 3." }
if ($plan.workers -isnot [Array] -or $plan.workers.Count -lt 1 -or $plan.workers.Count -gt 8) { throw "workers must contain 1 to 8 entries." }

$manifestRelative = Normalize-RelativePath -Path ([string]$plan.project_manifest) -Label "project_manifest"
if ($manifestRelative -ne ".codex/orchestration/PROJECT.json") { throw "project_manifest must be .codex/orchestration/PROJECT.json." }
$manifestPath = Join-Path $resolvedRoot $manifestRelative
$manifest = Read-JsonFile -Path $manifestPath -Limit 24576 -Label "PROJECT.json"
Assert-ExactKeys -Value $manifest -Expected @("schema_version", "allowed_roots", "project_constraints", "modules") -Label "PROJECT.json"
if ([int]$manifest.schema_version -ne 1) { throw "PROJECT.json schema_version must be 1." }
if ($manifest.allowed_roots -isnot [Array] -or $manifest.allowed_roots.Count -lt 1) { throw "PROJECT.json allowed_roots must be non-empty." }
if ($manifest.project_constraints -isnot [Array] -or $manifest.project_constraints.Count -lt 1) { throw "PROJECT.json project_constraints must be non-empty." }
if ($manifest.modules -isnot [Array] -or $manifest.modules.Count -lt 1) { throw "PROJECT.json modules must be non-empty." }

$allowedRoots = @()
foreach ($value in $manifest.allowed_roots) {
    $root = Normalize-RelativePath -Path ([string]$value) -Label "allowed_roots" -Directory
    if ($root -match '^(?i)(\.codex|specs|\.orchestrator)/' -or $allowedRoots -contains $root) { throw "allowed_roots contains a duplicate or reserved root." }
    $allowedRoots += $root
}

$projectConstraints = @()
foreach ($value in $manifest.project_constraints) {
    $path = Normalize-RelativePath -Path ([string]$value) -Label "project_constraints"
    if ($projectConstraints -contains $path -or -not (Test-Path -LiteralPath (Join-Path $resolvedRoot $path) -PathType Leaf)) { throw "project_constraints contains a duplicate or missing file." }
    $projectConstraints += $path
}

$moduleMap = @{}
$allModuleRoots = @()
foreach ($module in $manifest.modules) {
    Assert-ExactKeys -Value $module -Expected @("id", "write_roots", "constraints") -Label "module"
    $moduleId = [string]$module.id
    if ($moduleId -notmatch '^[a-z0-9][a-z0-9-]{0,62}$' -or $moduleMap.ContainsKey($moduleId)) { throw "Module id is invalid or duplicated." }
    if ($module.write_roots -isnot [Array] -or $module.write_roots.Count -lt 1) { throw "Module '$moduleId' write_roots must be non-empty." }
    if ($module.constraints -isnot [Array] -or $module.constraints.Count -lt 1) { throw "Module '$moduleId' constraints must be non-empty." }
    $moduleRoots = @()
    foreach ($value in $module.write_roots) {
        $moduleRoot = Normalize-RelativePath -Path ([string]$value) -Label "module write_root" -Directory
        if (-not (Test-PathInsideRoots -Path $moduleRoot -Roots $allowedRoots)) { throw "Module '$moduleId' write_root is outside allowed_roots." }
        foreach ($existing in $allModuleRoots) { if (Test-RootsOverlap -Left $moduleRoot -Right $existing) { throw "Module write_roots overlap." } }
        $moduleRoots += $moduleRoot
        $allModuleRoots += $moduleRoot
    }
    $moduleConstraints = @()
    foreach ($value in $module.constraints) {
        $constraint = Normalize-RelativePath -Path ([string]$value) -Label "module constraint"
        if ($moduleConstraints -contains $constraint -or -not (Test-PathInsideRoots -Path $constraint -Roots $moduleRoots)) { throw "Module '$moduleId' constraint is duplicated or outside its roots." }
        if (-not (Test-Path -LiteralPath (Join-Path $resolvedRoot $constraint) -PathType Leaf)) { throw "Module '$moduleId' constraint is missing." }
        $moduleConstraints += $constraint
    }
    $moduleMap[$moduleId] = [pscustomobject]@{ write_roots = $moduleRoots; constraints = $moduleConstraints }
}

$workerMap = @{}
$allWorkerScopes = @()
foreach ($worker in $plan.workers) {
    Assert-ExactKeys -Value $worker -Expected @("id", "cli", "role", "task_path", "model", "depends_on", "write_scope", "module_ids", "timeout_minutes") -Label "worker"
    $id = [string]$worker.id
    if ($id -notmatch '^[a-z0-9][a-z0-9-]{0,62}$' -or $workerMap.ContainsKey($id)) { throw "Worker id is invalid or duplicated." }
    if ([string]$worker.cli -ne "antigravity") { throw "Worker '$id' cli must be antigravity." }
    if ([string]$worker.role -notin @("implementer", "acceptor")) { throw "Worker '$id' role is invalid." }
    if ([string]::IsNullOrWhiteSpace([string]$worker.model)) { throw "Worker '$id' model is required." }
    if ([int]$worker.timeout_minutes -lt 1 -or [int]$worker.timeout_minutes -gt 720) { throw "Worker '$id' timeout_minutes is invalid." }
    if ($worker.depends_on -isnot [Array] -or $worker.write_scope -isnot [Array] -or $worker.module_ids -isnot [Array] -or $worker.module_ids.Count -lt 1) { throw "Worker '$id' arrays are invalid." }

    $taskPath = Normalize-RelativePath -Path ([string]$worker.task_path) -Label "worker task_path"
    $expectedTaskPrefix = ".codex/orchestration/$TaskSlug/workers/"
    if (-not $taskPath.StartsWith($expectedTaskPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or -not $taskPath.EndsWith(".md")) { throw "Worker '$id' task_path is outside the task worker directory." }
    $absoluteTaskPath = Join-Path $resolvedRoot $taskPath
    if (-not (Test-Path -LiteralPath $absoluteTaskPath -PathType Leaf) -or (Get-Item $absoluteTaskPath).Length -gt 12288) { throw "Worker '$id' task contract is missing or oversized." }
    $verificationCommands = @(Get-VerificationCommands -Path $absoluteTaskPath -WorkerId $id)

    $selectedModules = @()
    $ownedRoots = @()
    $resolvedConstraints = @($projectConstraints)
    foreach ($moduleValue in $worker.module_ids) {
        $moduleId = [string]$moduleValue
        if (-not $moduleMap.ContainsKey($moduleId) -or $selectedModules -contains $moduleId) { throw "Worker '$id' module_ids is invalid." }
        $selectedModules += $moduleId
        $ownedRoots += @($moduleMap[$moduleId].write_roots)
        foreach ($constraint in @($moduleMap[$moduleId].constraints)) { if ($resolvedConstraints -notcontains $constraint) { $resolvedConstraints += $constraint } }
    }

    $normalizedScopes = @()
    foreach ($scopeValue in $worker.write_scope) {
        $scope = Normalize-RelativePath -Path ([string]$scopeValue) -Label "worker write_scope" -Directory
        if (-not (Test-PathInsideRoots -Path $scope -Roots $ownedRoots)) { throw "Worker '$id' write_scope is outside its modules." }
        foreach ($existing in $allWorkerScopes) { if (Test-RootsOverlap -Left $scope -Right $existing) { throw "Worker write_scopes overlap." } }
        $normalizedScopes += $scope
        $allWorkerScopes += $scope
    }
    if ([string]$worker.role -eq "implementer" -and $normalizedScopes.Count -lt 1) { throw "Implementer '$id' needs a write_scope." }

    $worker.depends_on = @($worker.depends_on | ForEach-Object { [string]$_ })
    $worker.write_scope = $normalizedScopes
    $worker.module_ids = $selectedModules
    $worker | Add-Member -NotePropertyName resolved_constraint_paths -NotePropertyValue $resolvedConstraints -Force
    $worker | Add-Member -NotePropertyName resolved_verification_commands -NotePropertyValue $verificationCommands -Force
    $workerMap[$id] = $worker
}

foreach ($worker in $plan.workers) {
    $seenDeps = @()
    foreach ($dependency in @($worker.depends_on)) {
        if (-not $workerMap.ContainsKey($dependency) -or $dependency -eq [string]$worker.id -or $seenDeps -contains $dependency) { throw "Worker '$($worker.id)' dependencies are invalid." }
        $seenDeps += $dependency
    }
}

function Test-Reachable {
    param([Parameter(Mandatory)] [string]$From, [Parameter(Mandatory)] [string]$Target, [string[]]$Visited = @())
    if ($Visited -contains $From) { return $false }
    foreach ($dependency in @($workerMap[$From].depends_on)) {
        if ($dependency -eq $Target -or (Test-Reachable -From $dependency -Target $Target -Visited @($Visited + $From))) { return $true }
    }
    return $false
}

foreach ($id in $workerMap.Keys) { if (Test-Reachable -From $id -Target $id) { throw "Worker dependency graph contains a cycle." } }
$acceptors = @($plan.workers | Where-Object { [string]$_.role -eq "acceptor" })
if ($acceptors.Count -lt 1) { throw "At least one acceptor is required." }
foreach ($implementer in @($plan.workers | Where-Object { [string]$_.role -eq "implementer" })) {
    $covered = @($acceptors | Where-Object { Test-Reachable -From ([string]$_.id) -Target ([string]$implementer.id) }).Count -gt 0
    if (-not $covered) { throw "Implementer '$($implementer.id)' is not covered by an acceptor." }
}

$plan | Add-Member -NotePropertyName resolved_project_manifest_path -NotePropertyValue $manifestRelative -Force
$plan | Add-Member -NotePropertyName resolved_allowed_roots -NotePropertyValue $allowedRoots -Force
$plan | ConvertTo-Json -Depth 20 | ConvertFrom-Json

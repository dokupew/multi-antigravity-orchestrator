[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [string]$PlanPath,

    [string]$TaskSlug
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Project root does not exist: $resolvedRoot"
}

if (-not $PlanPath) {
    if (-not $TaskSlug) {
        throw "Either -PlanPath or -TaskSlug must be specified."
    }
    $canonicalPlanPath = Join-Path $resolvedRoot ".codex/orchestration/$TaskSlug/PLAN.json"
    $legacyPlanPath = Join-Path $resolvedRoot "specs/$TaskSlug/PLAN.json"
    $PlanPath = if (Test-Path -LiteralPath $canonicalPlanPath -PathType Leaf) { $canonicalPlanPath } else { $legacyPlanPath }
} elseif (-not [System.IO.Path]::IsPathRooted($PlanPath)) {
    $PlanPath = Join-Path $resolvedRoot $PlanPath
}

$resolvedPlanPath = [System.IO.Path]::GetFullPath($PlanPath)

if (-not (Test-Path -LiteralPath $resolvedPlanPath -PathType Leaf)) {
    throw "Plan file does not exist: $resolvedPlanPath"
}

$planItem = Get-Item -LiteralPath $resolvedPlanPath
if ($planItem.Length -gt 24576) {
    throw "Plan file exceeds 24 KiB size limit: $($planItem.Length) bytes"
}

$rawJson = [System.IO.File]::ReadAllText($resolvedPlanPath, [System.Text.Encoding]::UTF8)
try {
    $plan = $rawJson | ConvertFrom-Json
} catch {
    throw "Plan file is not valid JSON: $_"
}

# Top-level field validation
$schemaVersion = [int]$plan.schema_version
if ($schemaVersion -notin @(1, 2, 3)) {
    throw "Invalid schema_version: expected 1, 2, or 3, got '$($plan.schema_version)'"
}

$allowedTopLevelKeys = if ($schemaVersion -eq 3) {
    @("schema_version", "task_slug", "max_concurrency", "project_manifest", "workers")
} elseif ($schemaVersion -eq 2) {
    @("schema_version", "task_slug", "max_concurrency", "project_layout", "workers")
} else {
    @("schema_version", "task_slug", "max_concurrency", "workers")
}
$planProperties = Get-Member -InputObject $plan -MemberType NoteProperty | Select-Object -ExpandProperty Name
foreach ($prop in $planProperties) {
    if ($allowedTopLevelKeys -notcontains $prop) {
        throw "Unknown top-level field in PLAN.json: '$prop'"
    }
}
foreach ($reqKey in $allowedTopLevelKeys) {
    if ($planProperties -notcontains $reqKey) {
        throw "Missing required top-level field in PLAN.json: '$reqKey'"
    }
}

$slugPattern = "^[a-z0-9][a-z0-9-]{0,62}$"
if ([string]$plan.task_slug -notmatch $slugPattern) {
    throw "Invalid task_slug format: '$($plan.task_slug)'"
}

if ($TaskSlug -and [string]$plan.task_slug -ne $TaskSlug) {
    throw "Plan task_slug '$($plan.task_slug)' does not match requested TaskSlug '$TaskSlug'"
}

if ($plan.max_concurrency -lt 1 -or $plan.max_concurrency -gt 3) {
    throw "max_concurrency must be between 1 and 3, got '$($plan.max_concurrency)'"
}

if (-not ($plan.workers -is [Array]) -or $plan.workers.Count -lt 1 -or $plan.workers.Count -gt 8) {
    throw "workers must be an array of 1 to 8 workers, got count '$($plan.workers.Count)'"
}

$normalizedAllowedRoots = @()
$normalizedProjectConstraints = @()
$projectManifest = $null
$manifestModuleMap = @{}

function Test-SafeRelativePath {
    param([string]$PathValue)
    return -not (
        [string]::IsNullOrWhiteSpace($PathValue) -or
        [System.IO.Path]::IsPathRooted($PathValue) -or
        $PathValue -like "*..*"
    )
}

function Test-NormalizedPathInsideRoot {
    param([string]$PathValue, [string]$RootValue)
    $pathNorm = $PathValue.Replace("\", "/").Trim('/')
    $rootNorm = $RootValue.Replace("\", "/").Trim('/')
    return $pathNorm -eq $rootNorm -or $pathNorm.StartsWith($rootNorm + "/", [System.StringComparison]::OrdinalIgnoreCase)
}

if ($schemaVersion -eq 3) {
    $manifestPathStr = [string]$plan.project_manifest
    $normalizedManifestPath = $manifestPathStr.Replace("\", "/").Trim('/')
    if ($normalizedManifestPath -ne ".codex/orchestration/PROJECT.json") {
        throw "schema version 3 project_manifest must be '.codex/orchestration/PROJECT.json'."
    }
    $absoluteManifestPath = Join-Path $resolvedRoot $normalizedManifestPath
    if (-not (Test-Path -LiteralPath $absoluteManifestPath -PathType Leaf)) {
        throw "Project manifest does not exist: '$manifestPathStr'"
    }
    $manifestItem = Get-Item -LiteralPath $absoluteManifestPath
    if ($manifestItem.Length -gt 24576) {
        throw "Project manifest exceeds 24 KiB size limit: $($manifestItem.Length) bytes"
    }
    try {
        $projectManifest = [System.IO.File]::ReadAllText($absoluteManifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        throw "Project manifest is not valid JSON: $_"
    }
    $manifestKeys = @(Get-Member -InputObject $projectManifest -MemberType NoteProperty | Select-Object -ExpandProperty Name)
    $requiredManifestKeys = @("schema_version", "allowed_roots", "project_constraints", "modules")
    if ($manifestKeys.Count -ne $requiredManifestKeys.Count) {
        throw "PROJECT.json must contain exactly: $($requiredManifestKeys -join ', ')"
    }
    foreach ($manifestKey in $requiredManifestKeys) {
        if ($manifestKeys -notcontains $manifestKey) { throw "PROJECT.json is missing '$manifestKey'." }
    }
    if ([int]$projectManifest.schema_version -ne 1) {
        throw "Unsupported PROJECT.json schema_version '$($projectManifest.schema_version)'."
    }
    $plan | Add-Member -NotePropertyName resolved_project_manifest_path -NotePropertyValue $normalizedManifestPath
}

if ($schemaVersion -in @(2, 3)) {
    $layoutObject = if ($schemaVersion -eq 3) { $projectManifest } else { $plan.project_layout }
    $layoutProps = Get-Member -InputObject $layoutObject -MemberType NoteProperty | Select-Object -ExpandProperty Name
    $requiredLayoutKeys = @("allowed_roots", "project_constraints")
    if ($schemaVersion -eq 2) {
        foreach ($prop in $layoutProps) {
            if ($requiredLayoutKeys -notcontains $prop) {
                throw "Unknown project_layout field: '$prop'"
            }
        }
        foreach ($reqKey in $requiredLayoutKeys) {
            if ($layoutProps -notcontains $reqKey) {
                throw "Missing project_layout field: '$reqKey'"
            }
        }
    }
    if (-not ($layoutObject.allowed_roots -is [Array]) -or $layoutObject.allowed_roots.Count -lt 1) {
        throw "project_layout.allowed_roots must be a non-empty array."
    }
    foreach ($root in $layoutObject.allowed_roots) {
        $rootStr = [string]$root
        if (-not (Test-SafeRelativePath -PathValue $rootStr)) {
            throw "Invalid allowed root: '$rootStr'"
        }
        $normRoot = $rootStr.Replace("\", "/").Trim('/')
        if ($normRoot -eq "." -or $normRoot -in @(".codex", "specs", ".orchestrator") -or $normRoot.StartsWith(".codex/") -or $normRoot.StartsWith("specs/") -or $normRoot.StartsWith(".orchestrator/")) {
            throw "allowed_roots may not contain the project root or orchestration roots: '$rootStr'"
        }
        if ($normalizedAllowedRoots -contains $normRoot) {
            throw "Duplicate allowed root: '$rootStr'"
        }
        $normalizedAllowedRoots += $normRoot
    }
    if (-not ($layoutObject.project_constraints -is [Array]) -or $layoutObject.project_constraints.Count -lt 1) {
        throw "project_layout.project_constraints must be a non-empty array."
    }
    foreach ($constraintPath in $layoutObject.project_constraints) {
        $constraintStr = [string]$constraintPath
        if (-not (Test-SafeRelativePath -PathValue $constraintStr) -or -not $constraintStr.EndsWith(".md", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Project constraint must be a safe relative Markdown path: '$constraintStr'"
        }
        $normConstraint = $constraintStr.Replace("\", "/").Trim('/')
        $absConstraint = Join-Path $resolvedRoot $normConstraint
        if (-not (Test-Path -LiteralPath $absConstraint -PathType Leaf)) {
            throw "Project constraint does not exist: '$constraintStr'"
        }
        $normalizedProjectConstraints += $normConstraint
    }

    if ($schemaVersion -eq 3) {
        if (-not ($projectManifest.modules -is [Array]) -or $projectManifest.modules.Count -lt 1) {
            throw "PROJECT.json modules must be a non-empty array."
        }
        $allModuleRoots = @()
        foreach ($module in $projectManifest.modules) {
            $moduleKeys = @(Get-Member -InputObject $module -MemberType NoteProperty | Select-Object -ExpandProperty Name)
            $requiredModuleKeys = @("id", "write_roots", "constraints")
            if ($moduleKeys.Count -ne $requiredModuleKeys.Count) {
                throw "Each PROJECT.json module must contain exactly: $($requiredModuleKeys -join ', ')"
            }
            foreach ($moduleKey in $requiredModuleKeys) {
                if ($moduleKeys -notcontains $moduleKey) { throw "PROJECT.json module is missing '$moduleKey'." }
            }
            $moduleId = [string]$module.id
            if ($moduleId -notmatch $slugPattern -or $manifestModuleMap.ContainsKey($moduleId)) {
                throw "Invalid or duplicate PROJECT.json module id: '$moduleId'"
            }
            if (-not ($module.write_roots -is [Array]) -or $module.write_roots.Count -lt 1) {
                throw "Module '$moduleId' write_roots must be a non-empty array."
            }
            $normalizedModuleRoots = @()
            foreach ($moduleRoot in $module.write_roots) {
                $moduleRootNorm = ([string]$moduleRoot).Replace("\", "/").Trim('/')
                $insideAllowed = $false
                foreach ($allowedRoot in $normalizedAllowedRoots) {
                    if (Test-NormalizedPathInsideRoot -PathValue $moduleRootNorm -RootValue $allowedRoot) { $insideAllowed = $true; break }
                }
                if (-not $insideAllowed) { throw "Module '$moduleId' write root '$moduleRoot' is outside allowed_roots." }
                foreach ($existingRoot in $allModuleRoots) {
                    if ((Test-NormalizedPathInsideRoot -PathValue $moduleRootNorm -RootValue $existingRoot.path) -or (Test-NormalizedPathInsideRoot -PathValue $existingRoot.path -RootValue $moduleRootNorm)) {
                        throw "Overlapping PROJECT.json module roots: '$moduleRootNorm' and '$($existingRoot.path)'."
                    }
                }
                $normalizedModuleRoots += $moduleRootNorm
                $allModuleRoots += [pscustomobject]@{ module_id = $moduleId; path = $moduleRootNorm }
            }
            if (-not ($module.constraints -is [Array]) -or $module.constraints.Count -lt 1) {
                throw "Module '$moduleId' constraints must be a non-empty array."
            }
            $normalizedModuleConstraints = @()
            foreach ($moduleConstraint in $module.constraints) {
                $constraintNorm = ([string]$moduleConstraint).Replace("\", "/").Trim('/')
                if (-not (Test-Path -LiteralPath (Join-Path $resolvedRoot $constraintNorm) -PathType Leaf)) {
                    throw "Module '$moduleId' constraint does not exist: '$moduleConstraint'"
                }
                $insideModule = $false
                foreach ($moduleRootNorm in $normalizedModuleRoots) {
                    if (Test-NormalizedPathInsideRoot -PathValue $constraintNorm -RootValue $moduleRootNorm) { $insideModule = $true; break }
                }
                if (-not $insideModule) { throw "Module '$moduleId' constraint '$moduleConstraint' is outside its write_roots." }
                $normalizedModuleConstraints += $constraintNorm
            }
            $manifestModuleMap[$moduleId] = [pscustomobject]@{
                id = $moduleId
                write_roots = $normalizedModuleRoots
                constraints = $normalizedModuleConstraints
            }
        }
    }
}

# Validate workers
$allowedWorkerKeys = if ($schemaVersion -eq 3) {
    @("id", "cli", "role", "task_path", "model", "depends_on", "write_scope", "module_ids", "timeout_minutes")
} elseif ($schemaVersion -eq 2) {
    @("id", "cli", "role", "task_path", "model", "depends_on", "write_scope", "constraint_paths", "timeout_minutes")
} else {
    @("id", "cli", "role", "task_path", "model", "depends_on", "write_scope", "timeout_minutes")
}
$allowedRoles = @("implementer", "reviewer", "acceptor")
$workerIds = @()
$workerMap = @{}

foreach ($w in $plan.workers) {
    $wProps = Get-Member -InputObject $w -MemberType NoteProperty | Select-Object -ExpandProperty Name
    foreach ($prop in $wProps) {
        if ($allowedWorkerKeys -notcontains $prop) {
            throw "Unknown worker field in worker definition: '$prop'"
        }
    }
    foreach ($reqKey in $allowedWorkerKeys) {
        if ($wProps -notcontains $reqKey) {
            throw "Missing required worker field '$reqKey' in worker definition"
        }
    }

    $id = [string]$w.id
    if ($id -notmatch $slugPattern) {
        throw "Invalid worker id format: '$id'"
    }
    if ($workerIds -contains $id) {
        throw "Duplicate worker id found: '$id'"
    }
    $workerIds += $id
    $workerMap[$id] = $w

    if ([string]$w.cli -ne "antigravity") {
        throw "Unsupported CLI type '$($w.cli)' for worker '$id'. Only 'antigravity' is supported."
    }

    if ($allowedRoles -notcontains [string]$w.role) {
        throw "Invalid role '$($w.role)' for worker '$id'"
    }

    $taskPathStr = [string]$w.task_path
    if ([System.IO.Path]::IsPathRooted($taskPathStr) -or $taskPathStr -like "*..*") {
        throw "Worker '$id' task_path '$taskPathStr' must be a safe relative path without parent traversal or absolute path."
    }

    $expectedPrefix = if ($schemaVersion -in @(2, 3)) { ".codex/orchestration/$($plan.task_slug)/workers/" } else { "specs/$($plan.task_slug)/workers/" }
    $normalizedTaskPath = $taskPathStr.Replace("\", "/")
    if (-not $normalizedTaskPath.StartsWith($expectedPrefix)) {
        throw "Worker '$id' task_path '$taskPathStr' must stay inside '$expectedPrefix'"
    }

    $absTaskPath = Join-Path $resolvedRoot $taskPathStr
    if (Test-Path -LiteralPath $absTaskPath -PathType Leaf) {
        $taskItem = Get-Item -LiteralPath $absTaskPath
        if ($taskItem.Length -gt 12288) {
            throw "Worker contract '$taskPathStr' exceeds 12 KiB limit: $($taskItem.Length) bytes"
        }
    }

    if ([string]::IsNullOrWhiteSpace([string]$w.model)) {
        throw "Worker '$id' model cannot be empty."
    }

    if ($w.timeout_minutes -lt 1 -or $w.timeout_minutes -gt 720) {
        throw "Worker '$id' timeout_minutes must be between 1 and 720, got '$($w.timeout_minutes)'"
    }

    if (-not ($w.write_scope -is [Array])) {
        throw "Worker '$id' write_scope must be an array."
    }
    $normScopes = @()
    foreach ($ws in $w.write_scope) {
        $wsStr = [string]$ws
        if ([string]::IsNullOrWhiteSpace($wsStr)) {
            throw "Worker '$id' write_scope contains an empty entry."
        }
        if ([System.IO.Path]::IsPathRooted($wsStr) -or $wsStr -like "*..*") {
            throw "Worker '$id' write_scope '$wsStr' must not be absolute or contain parent traversal."
        }
        $norm = $wsStr.Replace("\", "/").Trim('/')
        if ($norm -eq "" -or $norm -eq ".") {
            throw "Worker '$id' write_scope cannot be project-root '.' or '/'."
        }
        if ($normScopes -contains $norm) {
            throw "Worker '$id' write_scope contains duplicate entry '$wsStr'."
        }
        if ($schemaVersion -in @(2, 3)) {
            $insideAllowedRoot = $false
            foreach ($allowedRoot in $normalizedAllowedRoots) {
                if (Test-NormalizedPathInsideRoot -PathValue $norm -RootValue $allowedRoot) {
                    $insideAllowedRoot = $true
                    break
                }
            }
            if (-not $insideAllowedRoot) {
                throw "Worker '$id' write_scope '$wsStr' is outside project_layout.allowed_roots."
            }
        }
        $normScopes += $norm
    }

    if ($schemaVersion -eq 2) {
        if (-not ($w.constraint_paths -is [Array]) -or $w.constraint_paths.Count -lt $normalizedProjectConstraints.Count) {
            throw "Worker '$id' constraint_paths must include the complete project constraint chain."
        }
        $normalizedWorkerConstraints = @()
        foreach ($constraintPath in $w.constraint_paths) {
            $constraintStr = [string]$constraintPath
            if (-not (Test-SafeRelativePath -PathValue $constraintStr) -or -not $constraintStr.EndsWith(".md", [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Worker '$id' constraint path must be a safe relative Markdown path: '$constraintStr'"
            }
            $normConstraint = $constraintStr.Replace("\", "/").Trim('/')
            if ($normalizedWorkerConstraints -contains $normConstraint) {
                throw "Worker '$id' constraint_paths contains duplicate '$constraintStr'."
            }
            $absConstraint = Join-Path $resolvedRoot $normConstraint
            if (-not (Test-Path -LiteralPath $absConstraint -PathType Leaf)) {
                throw "Worker '$id' constraint path does not exist: '$constraintStr'"
            }
            $normalizedWorkerConstraints += $normConstraint
        }
        for ($constraintIndex = 0; $constraintIndex -lt $normalizedProjectConstraints.Count; $constraintIndex++) {
            if ($normalizedWorkerConstraints[$constraintIndex] -ne $normalizedProjectConstraints[$constraintIndex]) {
                throw "Worker '$id' constraint_paths must begin with project_constraints in declared order."
            }
        }
    }
    elseif ($schemaVersion -eq 3) {
        if (-not ($w.module_ids -is [Array]) -or $w.module_ids.Count -lt 1) {
            throw "Worker '$id' module_ids must be a non-empty array."
        }
        $selectedModules = @()
        $resolvedConstraintPaths = @($normalizedProjectConstraints)
        foreach ($moduleIdValue in $w.module_ids) {
            $moduleId = [string]$moduleIdValue
            if (-not $manifestModuleMap.ContainsKey($moduleId) -or $selectedModules -contains $moduleId) {
                throw "Worker '$id' references an unknown or duplicate module id '$moduleId'."
            }
            $selectedModules += $moduleId
            $resolvedConstraintPaths += @($manifestModuleMap[$moduleId].constraints)
        }
        foreach ($scope in $normScopes) {
            $ownedBySelectedModule = $false
            foreach ($moduleId in $selectedModules) {
                foreach ($moduleRoot in $manifestModuleMap[$moduleId].write_roots) {
                    if (Test-NormalizedPathInsideRoot -PathValue $scope -RootValue $moduleRoot) { $ownedBySelectedModule = $true; break }
                }
                if ($ownedBySelectedModule) { break }
            }
            if (-not $ownedBySelectedModule) {
                throw "Worker '$id' write_scope '$scope' is not owned by its module_ids."
            }

            $scopeParts = $scope.Split('/')
            for ($partIndex = 1; $partIndex -le $scopeParts.Count; $partIndex++) {
                $ancestor = ($scopeParts[0..($partIndex - 1)] -join '/')
                $ancestorConstraint = "$ancestor/AGENTS.md"
                if ((Test-Path -LiteralPath (Join-Path $resolvedRoot $ancestorConstraint) -PathType Leaf) -and $resolvedConstraintPaths -notcontains $ancestorConstraint) {
                    throw "Worker '$id' constraint chain omits ancestor constraint '$ancestorConstraint'. Add it to PROJECT.json."
                }
            }
        }
        $w | Add-Member -NotePropertyName resolved_constraint_paths -NotePropertyValue @($resolvedConstraintPaths)
    }
}

# Validate depends_on references, self-dependencies, and DAG acyclicity
$transitiveDeps = @{}

foreach ($id in $workerIds) {
    $w = $workerMap[$id]
    if (-not ($w.depends_on -is [Array])) {
        throw "Worker '$id' depends_on must be an array."
    }
    foreach ($dep in $w.depends_on) {
        $depStr = [string]$dep
        if ($depStr -eq $id) {
            throw "Worker '$id' cannot depend on itself."
        }
        if (-not $workerMap.ContainsKey($depStr)) {
            throw "Worker '$id' depends on unknown worker '$depStr'."
        }
    }
}

function Get-TransitiveDeps {
    param([string]$wId, [string[]]$visited)

    if ($visited -contains $wId) {
        throw "Dependency cycle detected involving worker '$wId': ($($visited -join ' -> ') -> $wId)"
    }
    $newVisited = $visited + $wId
    $wObj = $script:workerMap[$wId]
    $deps = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($dep in $wObj.depends_on) {
        $depStr = [string]$dep
        [void]$deps.Add($depStr)
        $subDeps = Get-TransitiveDeps -wId $depStr -visited $newVisited
        foreach ($sd in $subDeps) {
            [void]$deps.Add($sd)
        }
    }
    return $deps
}

foreach ($id in $workerIds) {
    $transitiveDeps[$id] = Get-TransitiveDeps -wId $id -visited @()
}

function Test-PathOverlap {
    param([string]$path1, [string]$path2)

    $p1 = $path1.TrimEnd('/') + "/"
    $p2 = $path2.TrimEnd('/') + "/"

    if ($path1 -eq $path2 -or $p1.StartsWith($p2) -or $p2.StartsWith($p1)) {
        return $true
    }
    return $false
}

for ($i = 0; $i -lt $workerIds.Count; $i++) {
    for ($j = $i + 1; $j -lt $workerIds.Count; $j++) {
        $id1 = $workerIds[$i]
        $id2 = $workerIds[$j]

        $isParallel = (-not ($transitiveDeps[$id1] -contains $id2)) -and (-not ($transitiveDeps[$id2] -contains $id1))
        if ($isParallel) {
            $w1 = $workerMap[$id1]
            $w2 = $workerMap[$id2]

            foreach ($s1 in $w1.write_scope) {
                $norm1 = ([string]$s1).Replace("\", "/").Trim('/')
                foreach ($s2 in $w2.write_scope) {
                    $norm2 = ([string]$s2).Replace("\", "/").Trim('/')
                    if (Test-PathOverlap -path1 $norm1 -path2 $norm2) {
                        throw "Overlapping write scopes between parallel workers '$id1' ('$s1') and '$id2' ('$s2'). Parallel write scopes must be disjoint."
                    }
                }
            }
        }
    }
}

$implementerIds = @()
$acceptorIds = @()
foreach ($id in $workerIds) {
    $role = [string]$workerMap[$id].role
    if ($role -eq "implementer") { $implementerIds += $id }
    elseif ($role -eq "acceptor") { $acceptorIds += $id }
}

if ($implementerIds.Count -gt 0) {
    if ($acceptorIds.Count -eq 0) {
        throw "Plan contains implementer workers but no acceptor worker. At least one acceptor is required."
    }
    $validAcceptorFound = $false
    foreach ($accId in $acceptorIds) {
        $depsOfAcc = $transitiveDeps[$accId]
        $coversAllImplementers = $true
        foreach ($impId in $implementerIds) {
            if (-not ($depsOfAcc -contains $impId)) {
                $coversAllImplementers = $false
                break
            }
        }
        if ($coversAllImplementers) {
            $validAcceptorFound = $true
            break
        }
    }
    if (-not $validAcceptorFound) {
        throw "At least one acceptor worker must depend directly or transitively on every implementer worker."
    }
}

return $plan

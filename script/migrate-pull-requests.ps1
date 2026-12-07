#requires -Version 7.2
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')][string]$SourceOrganization,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')][string]$TargetOrganization,
    [string]$ProjectMapPath,
    [string]$ReportPath,
    [string]$StatePath,
    [string]$SourcePatEnvironmentVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken',
    [string]$TargetPatEnvironmentVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken',
    [switch]$Apply
)

. (Join-Path $PSScriptRoot 'verification\verify-workitem-links.ps1') -SourceOrganization $SourceOrganization -TargetOrganization $TargetOrganization `
    -ProjectMapPath $ProjectMapPath -ReportPath $ReportPath -SourcePatEnvironmentVariable $SourcePatEnvironmentVariable `
    -TargetPatEnvironmentVariable $TargetPatEnvironmentVariable

function Get-PrValues {
    param([string]$Side, [string]$Path)
    $result = Invoke-LinkApi $Side GET $Path
    if (-not $result.Data.PSObject.Properties['value']) { throw "Unexpected API response for $Side/$Path." }
    return @($result.Data.value)
}

function Get-PrList {
    param([string]$Side, [string]$Project, [string]$RepositoryId)
    $projectPath = [Uri]::EscapeDataString($Project)
    $seen = @{}
    $skip = 0
    do {
        $path = "$projectPath/_apis/git/repositories/$RepositoryId/pullrequests?searchCriteria.status=all&%24top=100&%24skip=$skip&api-version=7.1"
        $page = @(Get-PrValues $Side $path)
        foreach ($pr in $page) {
            $id = [int]$pr.pullRequestId
            if ($id -le 0 -or $seen.ContainsKey($id)) { throw "Invalid or repeated PR ID in $Side/$Project/$RepositoryId; inventory may be inconsistent." }
            $seen[$id] = $true
            $pr
        }
        $skip += $page.Count
    } while ($page.Count -eq 100)
}

function Get-PrRef {
    param([string]$Side, [string]$Project, [string]$RepositoryId, [string]$Ref)
    if (-not $Ref.StartsWith('refs/heads/', [StringComparison]::Ordinal)) { throw 'Only branch refs in the same repository are supported.' }
    $filter = [Uri]::EscapeDataString($Ref.Substring(5))
    $projectPath = [Uri]::EscapeDataString($Project)
    $path = "$projectPath/_apis/git/repositories/$RepositoryId/refs?filter=$filter&%24top=1000&api-version=7.1"
    $response = Invoke-LinkApi $Side GET $path
    if (-not $response.Data.PSObject.Properties['value']) { throw 'Unexpected Git refs response.' }
    if ($response.Headers['x-ms-continuationtoken']) { throw 'Git refs response was paginated; exact branch verification is inconclusive.' }
    $matches = @($response.Data.value | Where-Object { $_.name -ceq $Ref })
    if ($matches.Count -eq 0 -and @($response.Data.value).Count -ge 1000) { throw 'Git refs response may be truncated; exact branch verification is inconclusive.' }
    if ($matches.Count -ne 1) { return $null }
    return [string]$matches[0].objectId
}

function Get-PrMarker {
    param([string]$SourceOrganization, [string]$SourceRepositoryId, [int]$SourcePrId)
    return "<!-- ado-pr-migration:$($SourceOrganization.ToLowerInvariant())/$($SourceRepositoryId.ToLowerInvariant())/$SourcePrId -->"
}

function Save-PrState {
    param([string]$Path, [hashtable]$State)
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
    $temp = Join-Path $directory ('.pr-state-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $State -Depth 30), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, [IO.Path]::GetFullPath($Path), $true)
    }
    finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Get-PrState {
    param([string]$Path, [string]$SourceOrganization, [string]$TargetOrganization)
    if (-not [IO.File]::Exists($Path)) {
        return @{ Version = 1; SourceOrganization = $SourceOrganization; TargetOrganization = $TargetOrganization; Entries = @{} }
    }
    $state = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($state.Version -ne 1 -or $state.SourceOrganization -ine $SourceOrganization -or
        $state.TargetOrganization -ine $TargetOrganization -or $state.Entries -isnot [System.Collections.IDictionary]) {
        throw 'State file has an invalid format or belongs to different organizations.'
    }
    return $state
}

function Invoke-PrWrite {
    param([ValidateSet('POST', 'PATCH')][string]$Method, [string]$Path, [object]$Body)
    if ($Path -match '^[a-z]+:|^[/\\]') { throw 'Only relative API paths are allowed.' }
    $contentType = if ($Method -eq 'PATCH') { 'application/json-patch+json' } else { 'application/json; charset=utf-8' }
    try {
        return Invoke-RestMethod -Uri "https://dev.azure.com/$($script:LinkOrganizations.Target)/$Path" `
            -Method $Method -Headers $script:LinkHeaders.Target -ContentType $contentType `
            -Body (ConvertTo-Json -InputObject $Body -Depth 30 -Compress) -TimeoutSec 120 -ErrorAction Stop
    }
    catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        throw "Destination $Method request failed (HTTP $status); the outcome may be uncertain."
    }
}

function Get-PrWorkItemMap {
    param([object[]]$TargetProjects, [string]$SourceOrganization)
    $map = @{}
    $duplicates = @{}
    foreach ($project in $TargetProjects) {
        foreach ($item in @(Get-LinkWorkItems Target $project.name)) {
            $reflected = [string]$item.fields.'Custom.ReflectedWorkItemId'
            if ($reflected -match "^https?://dev\.azure\.com/$([regex]::Escape($SourceOrganization))/(?:.*/)?(?:_workitems/edit|_apis/wit/workItems)/(\d+)/?(?:\?.*)?$") {
                $id = [int]$Matches[1]
                if ($map.ContainsKey($id)) { $duplicates[$id] = $true }
                else { $map[$id] = [int]$item.id }
            }
        }
    }
    foreach ($id in $duplicates.Keys) { $map.Remove($id) }
    return ,$map
}

function Get-PrLinkedItems {
    param([string]$Side, [string]$Project, [string]$RepositoryId, [int]$PullRequestId)
    $p = [Uri]::EscapeDataString($Project)
    return @(Get-PrValues $Side "$p/_apis/git/repositories/$RepositoryId/pullRequests/$PullRequestId/workitems?api-version=7.1" |
        ForEach-Object { [int]$_.id })
}

function Test-PrBranches {
    param([string]$SourceProject, [string]$SourceRepo, [string]$TargetProject, [string]$TargetRepo, [object]$Pr)
    if ($null -ne $Pr.forkSource) { return 'Fork pull requests require manual migration.' }
    foreach ($ref in @([string]$Pr.sourceRefName, [string]$Pr.targetRefName)) {
        if (-not $ref.StartsWith('refs/heads/', [StringComparison]::Ordinal)) { return 'The pull request contains a non-branch or invalid ref.' }
        $sourceSha = Get-PrRef Source $SourceProject $SourceRepo $ref
        $targetSha = Get-PrRef Target $TargetProject $TargetRepo $ref
        if (-not $sourceSha -or -not $targetSha) { return "Branch missing or inaccessible: $ref" }
        if ($sourceSha -ine $targetSha) { return "Branch commits differ between organizations: $ref" }
    }
    return ''
}

function Repair-PrWorkItemLinks {
    param([string]$Project, [string]$RepositoryId, [int]$PullRequestId, [int[]]$TargetWorkItemIds, [string]$ArtifactId)
    if ($ArtifactId -notmatch '^vstfs:///Git/PullRequestId/') { throw 'Destination PR did not return a valid artifact ID.' }
    foreach ($id in $TargetWorkItemIds) {
        $item = (Invoke-LinkApi Target GET "_apis/wit/workitems/$($id)?%24expand=relations&api-version=7.1").Data
        if ([int]$item.id -ne $id -or [int]$item.rev -le 0) { throw "Invalid destination work item response for $id." }
        $present = @($item.relations | Where-Object {
            $_.rel -eq 'ArtifactLink' -and [Uri]::UnescapeDataString([string]$_.url) -ieq [Uri]::UnescapeDataString($ArtifactId)
        }).Count -gt 0
        if (-not $present) {
            $patch = @(
                @{ op = 'test'; path = '/rev'; value = [int]$item.rev },
                @{ op = 'add'; path = '/relations/-'; value = @{ rel = 'ArtifactLink'; url = $ArtifactId; attributes = @{ name = 'Pull Request' } } }
            )
            $null = Invoke-PrWrite PATCH "_apis/wit/workitems/$($id)?api-version=7.1" $patch
        }
    }
    $linked = @(Get-PrLinkedItems Target $Project $RepositoryId $PullRequestId)
    $missing = @($TargetWorkItemIds | Where-Object { $_ -notin $linked })
    if ($missing.Count -gt 0) { throw "Destination PR work item links could not be verified: $($missing -join ', ')." }
}

function Write-PrReport {
    param([string]$Path, [object]$Report)
    $full = [IO.Path]::GetFullPath($Path)
    $stream = [IO.File]::Open($full, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
        try { $writer.Write((ConvertTo-Json -InputObject $Report -Depth 30)) }
        finally { $writer.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Invoke-PrMigration {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([string]$SourceOrganization, [string]$TargetOrganization, [string]$ProjectMapPath, [string]$ReportPath,
        [string]$StatePath, [string]$SourcePatEnvironmentVariable, [string]$TargetPatEnvironmentVariable, [switch]$Apply)
    $ErrorActionPreference = 'Stop'
    if ($SourceOrganization -ieq $TargetOrganization) { throw 'Source and target organizations must differ.' }
    $sourcePat = [Environment]::GetEnvironmentVariable($SourcePatEnvironmentVariable, 'Process')
    $targetPat = [Environment]::GetEnvironmentVariable($TargetPatEnvironmentVariable, 'Process')
    if ([string]::IsNullOrWhiteSpace($sourcePat) -or [string]::IsNullOrWhiteSpace($targetPat)) { throw 'Both PAT environment variables must be set.' }
    $script:LinkOrganizations = @{ Source = $SourceOrganization; Target = $TargetOrganization }
    $script:LinkHeaders = @{
        Source = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$sourcePat")) }
        Target = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$targetPat")) }
    }
    if (-not $ReportPath) { $ReportPath = Join-Path (Split-Path $PSScriptRoot -Parent) ("pull-requests-{0}-{1}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [Guid]::NewGuid().ToString('N').Substring(0, 8)) }
    if (-not $StatePath) { $StatePath = Join-Path (Split-Path $PSScriptRoot -Parent) "pull-request-state-$SourceOrganization-$TargetOrganization.json" }
    if ([IO.Path]::GetFullPath($ReportPath) -ieq [IO.Path]::GetFullPath($StatePath)) { throw 'Report and state paths must differ.' }
    if ([IO.File]::Exists($ReportPath)) { throw 'Report already exists; choose a new report path.' }
    $execute = $false
    if ($Apply) { $execute = $PSCmdlet.ShouldProcess("$TargetOrganization", 'Create eligible pull requests and add work item links') }
    $lock = $null
    $results = [System.Collections.Generic.List[object]]::new()
    $state = $null
    try {
        if ($execute) {
            $lock = [IO.File]::Open(([IO.Path]::GetFullPath($StatePath) + '.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        $state = Get-PrState $StatePath $SourceOrganization $TargetOrganization
        $mapping = @{}
        if ($ProjectMapPath) {
            $rawMap = Get-Content -LiteralPath $ProjectMapPath -Raw | ConvertFrom-Json
            foreach ($property in $rawMap.PSObject.Properties) { $mapping[$property.Name] = [string]$property.Value }
        }
        $sourceProjects = @(Get-LinkProjects Source)
        $targetProjects = @(Get-LinkProjects Target)
        $workItemMap = Get-PrWorkItemMap $targetProjects $SourceOrganization
        $targetProjectIds = @{}
        foreach ($project in $sourceProjects) {
            $targetName = if ($mapping.ContainsKey($project.name)) { $mapping[$project.name] } else { $project.name }
            $projectMatches = @($targetProjects | Where-Object { $_.name -ieq $targetName })
            if ($projectMatches.Count -ne 1) {
                $results.Add([pscustomobject]@{ Status = 'Manual'; Project = $project.name; Reason = 'Target project not found uniquely.' })
                continue
            }
            $targetProject = $projectMatches[0]
            if ($targetProjectIds.ContainsKey([string]$targetProject.id)) { throw "Multiple source projects map to destination project $targetName." }
            $targetProjectIds[[string]$targetProject.id] = $true
            $sourcePath = [Uri]::EscapeDataString($project.name)
            $targetPath = [Uri]::EscapeDataString($targetProject.name)
            try {
                $sourceRepos = @(Get-PrValues Source "$sourcePath/_apis/git/repositories?api-version=7.1")
                $targetRepos = @(Get-PrValues Target "$targetPath/_apis/git/repositories?api-version=7.1")
            }
            catch {
                $results.Add([pscustomobject]@{ Status = 'Manual'; Project = $project.name; Reason = "Repository inventory failed: $($_.Exception.Message)" })
                continue
            }
            foreach ($repo in $sourceRepos) {
                $repoMatches = @($targetRepos | Where-Object { $_.name -ieq $repo.name })
                try { $sourcePrs = @(Get-PrList Source $project.name ([string]$repo.id)) }
                catch {
                    $results.Add([pscustomobject]@{ Status = 'Manual'; Project = $project.name; Repository = $repo.name; Reason = "PR inventory failed: $($_.Exception.Message)" })
                    continue
                }
                if ($sourcePrs.Count -eq 0) { continue }
                $targetPrs = @()
                if ($repoMatches.Count -eq 1) {
                    try { $targetPrs = @(Get-PrList Target $targetProject.name ([string]$repoMatches[0].id)) }
                    catch {
                        $results.Add([pscustomobject]@{ Status = 'Manual'; Project = $project.name; Repository = $repo.name; Reason = "Destination PR inventory failed: $($_.Exception.Message)" })
                        continue
                    }
                }
                foreach ($entry in $sourcePrs) {
                    $sourceId = [int]$entry.pullRequestId
                    $record = [ordered]@{
                        Status = 'Manual'; Project = [string]$project.name; Repository = [string]$repo.name
                        SourceId = $sourceId; SourceStatus = [string]$entry.status; SourceTitle = [string]$entry.title
                        TargetProject = [string]$targetProject.name; TargetId = $null; TargetWorkItems = @(); Reason = ''
                    }
                    try {
                        if ($entry.status -notin @('active', 'completed', 'abandoned')) {
                            $record.Reason = 'Unknown source PR status; manual review required.'
                            continue
                        }
                        if ($entry.status -ine 'active') {
                            $record.Status = 'Historical'
                            $record.Reason = 'Completed or abandoned PRs are inventoried only; history is not recreated.'
                            continue
                        }
                        if ($repoMatches.Count -ne 1) { $record.Reason = 'Destination repository not found uniquely.'; continue }
                        $targetRepo = $repoMatches[0]
                        $key = "$($repo.id):$sourceId"
                        $marker = Get-PrMarker $SourceOrganization ([string]$repo.id) $sourceId
                        $previous = $state.Entries[$key]
                        if ($previous -and $previous.Status -eq 'Pending') {
                            $record.Reason = 'A previous create operation has an uncertain outcome; inspect the destination before any retry.'
                            continue
                        }
                        $detail = (Invoke-LinkApi Source GET "$sourcePath/_apis/git/repositories/$($repo.id)/pullrequests/$($sourceId)?api-version=7.1").Data
                        if ([int]$detail.pullRequestId -ne $sourceId -or $detail.status -ine 'active') { throw 'Source PR changed or could not be retrieved uniquely.' }
                        $branchIssue = Test-PrBranches $project.name ([string]$repo.id) $targetProject.name ([string]$targetRepo.id) $detail
                        if ($branchIssue) { $record.Reason = $branchIssue; continue }
                        $sourceWorkItems = @(Get-PrLinkedItems Source $project.name ([string]$repo.id) $sourceId)
                        $unmapped = @($sourceWorkItems | Where-Object { -not $workItemMap.ContainsKey($_) })
                        if ($unmapped.Count -gt 0) { $record.Reason = "Unmapped or ambiguous source work items: $($unmapped -join ', ')." ; continue }
                        $targetWorkItems = @($sourceWorkItems | ForEach-Object { [int]$workItemMap[$_] } | Select-Object -Unique)
                        $record.TargetWorkItems = $targetWorkItems
                        $sourceDescription = [string]$detail.description
                        $description = "$marker`nSource PR: https://dev.azure.com/$SourceOrganization/$sourcePath/_git/$([Uri]::EscapeDataString($repo.name))/pullrequest/$sourceId`n`n$sourceDescription"
                        if ($description.Length -gt 4000) { $record.Reason = 'Source description plus migration marker exceeds 4000 characters; no truncation performed.'; continue }
                        $markerMatches = @($targetPrs | Where-Object { ([string]$_.description).Contains($marker) })
                        if ($markerMatches.Count -gt 1) { $record.Reason = 'Multiple destination PRs contain the migration marker.'; continue }
                        $existing = if ($markerMatches.Count -eq 1) { $markerMatches[0] } else { $null }
                        if ($previous -and $previous.Status -ne 'Created') { $record.Reason = 'State entry has an unknown status.'; continue }
                        if ($previous -and ($previous.TargetRepositoryId -ine [string]$targetRepo.id -or -not $existing -or [int]$existing.pullRequestId -ne [int]$previous.TargetPrId)) {
                            $record.Reason = 'Saved PR mapping does not match the destination marker; manual review required.'; continue
                        }
                        if ($existing -and ($existing.status -ine 'active' -or $existing.sourceRefName -cne $detail.sourceRefName -or $existing.targetRefName -cne $detail.targetRefName)) {
                            $record.Reason = 'Destination PR marker exists but status or branches differ.'; continue
                        }
                        if (-not $existing) {
                            $conflicts = @($targetPrs | Where-Object { $_.status -ieq 'active' -and $_.sourceRefName -ceq $detail.sourceRefName -and $_.targetRefName -ceq $detail.targetRefName })
                            if ($conflicts.Count -gt 0) { $record.Reason = 'An unmarked active destination PR uses the same branches; no duplicate was created.'; continue }
                        }
                        if (-not $execute) {
                            $record.Status = if ($existing) { 'Existing' } else { 'Planned' }
                            $record.TargetId = if ($existing) { [int]$existing.pullRequestId } else { $null }
                            $record.Reason = 'Read-only inventory; no cloud changes made.'
                            continue
                        }
                        if (-not $existing) {
                            $branchIssue = Test-PrBranches $project.name ([string]$repo.id) $targetProject.name ([string]$targetRepo.id) $detail
                            if ($branchIssue) { $record.Reason = $branchIssue; continue }
                            $latestTargetPrs = @(Get-PrList Target $targetProject.name ([string]$targetRepo.id))
                            $lateConflicts = @($latestTargetPrs | Where-Object {
                                ([string]$_.description).Contains($marker) -or
                                ($_.status -ieq 'active' -and $_.sourceRefName -ceq $detail.sourceRefName -and $_.targetRefName -ceq $detail.targetRefName)
                            })
                            if ($lateConflicts.Count -gt 0) { $record.Reason = 'Destination PR inventory changed before creation; inspect and retry.'; continue }
                            $state.Entries[$key] = @{ Status = 'Pending'; TargetRepositoryId = [string]$targetRepo.id; SourcePrId = $sourceId; Marker = $marker }
                            Save-PrState $StatePath $state
                            $body = @{
                                sourceRefName = [string]$detail.sourceRefName; targetRefName = [string]$detail.targetRefName
                                title = [string]$detail.title; description = $description; isDraft = [bool]$detail.isDraft
                                workItemRefs = @($targetWorkItems | ForEach-Object { @{ id = [string]$_ } })
                            }
                            $created = Invoke-PrWrite POST "$targetPath/_apis/git/repositories/$($targetRepo.id)/pullrequests?api-version=7.1" $body
                            if ([int]$created.pullRequestId -le 0) { throw 'Create response lacks a valid PR ID; outcome is uncertain.' }
                            $existing = $created
                            $targetPrs += $created
                        }
                        $targetId = [int]$existing.pullRequestId
                        $destination = (Invoke-LinkApi Target GET "$targetPath/_apis/git/repositories/$($targetRepo.id)/pullrequests/$($targetId)?api-version=7.1").Data
                        if ([int]$destination.pullRequestId -ne $targetId -or -not ([string]$destination.description).Contains($marker) -or
                            $destination.status -ine 'active' -or $destination.sourceRefName -cne $detail.sourceRefName -or $destination.targetRefName -cne $detail.targetRefName) {
                            throw 'Destination PR identity, marker, status or branches could not be verified.'
                        }
                        $state.Entries[$key] = @{ Status = 'Created'; TargetRepositoryId = [string]$targetRepo.id; TargetPrId = $targetId; SourcePrId = $sourceId; Marker = $marker }
                        Save-PrState $StatePath $state
                        $record.TargetId = $targetId
                        Repair-PrWorkItemLinks $targetProject.name ([string]$targetRepo.id) $targetId $targetWorkItems ([string]$destination.artifactId)
                        $record.Status = if ($previous -or $markerMatches.Count -eq 1) { 'Existing' } else { 'Migrated' }
                        $record.Reason = 'PR and mapped work item links verified. Comments, votes, dates and original authors are not preserved.'
                    }
                    catch {
                        $record.Status = 'Failed'
                        $record.Reason = $_.Exception.Message
                    }
                    finally { $results.Add([pscustomobject]$record) }
                }
            }
        }
    }
    finally {
        if ($lock) { $lock.Dispose() }
        $report = [ordered]@{
            GeneratedAt = (Get-Date).ToString('o'); SourceOrganization = $SourceOrganization; TargetOrganization = $TargetOrganization
            Mode = if ($execute) { 'Apply' } else { 'Inventory' }
            Limitations = @('Only visible projects and repositories are inventoried.', 'Completed, abandoned and fork PRs are not recreated.', 'Authors, dates, reviewers, votes, comments and historical iterations are not preserved.', 'No PR is merged and no branch is modified.')
            Results = @($results)
        }
        Write-PrReport $ReportPath $report
        Write-Host "Report: $ReportPath"
        if ($execute) { Write-Host "State: $StatePath" }
    }
    $counts = @($results | Group-Object Status | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join '; '
    Write-Host "PR migration: $counts"
    if (@($results | Where-Object Status -eq 'Failed').Count -gt 0) { return 1 }
    if (@($results | Where-Object Status -in @('Manual', 'Historical')).Count -gt 0) { return 2 }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $arguments = @{
            SourceOrganization = $SourceOrganization; TargetOrganization = $TargetOrganization; ProjectMapPath = $ProjectMapPath
            ReportPath = $ReportPath; StatePath = $StatePath; SourcePatEnvironmentVariable = $SourcePatEnvironmentVariable
            TargetPatEnvironmentVariable = $TargetPatEnvironmentVariable; Apply = $Apply
        }
        if ($PSBoundParameters.ContainsKey('Confirm')) { $arguments.Confirm = $PSBoundParameters['Confirm'] }
        if ($PSBoundParameters.ContainsKey('WhatIf')) { $arguments.WhatIf = $PSBoundParameters['WhatIf'] }
        exit (Invoke-PrMigration @arguments)
    }
    catch { Write-Error $_; exit 3 }
}

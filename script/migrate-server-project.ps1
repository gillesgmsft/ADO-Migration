#requires -Version 7.2
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$SourceCollectionUrl,
    [string]$SourceProject,
    [string]$TargetOrganization,
    [string]$TargetProject,
    [string]$ConfigurationPath,
    [string]$MigrationToolPath = 'devopsmigration.exe',
    [string]$LogDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs'),
    [string]$SourcePatEnvironmentVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken',
    [string]$TargetPatEnvironmentVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken',
    [switch]$PreflightOnly
)

$ErrorActionPreference = 'Stop'
$script:ServerProjectApiVersions = @{ Source = '5.0'; Target = '7.1' }

function Get-ServerProjectCollectionUrl {
    param([Parameter(Mandatory)][string]$Url)

    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or $uri.Query -or $uri.Fragment -or
        -not [string]::IsNullOrWhiteSpace($uri.UserInfo)) {
        throw 'SourceCollectionUrl must be an absolute HTTPS collection URL without credentials, query, or fragment.'
    }
    return $uri.AbsoluteUri.TrimEnd('/')
}

function Get-ServerProjectApiUri {
    param(
        [Parameter(Mandatory)][ValidateSet('Source', 'Target')][string]$Side,
        [Parameter(Mandatory)][string]$Path
    )

    if ($Path -match '^[a-z]+:|^[/\\]') { throw 'Only relative Azure DevOps API paths are allowed.' }
    return "$($script:ServerProjectBases[$Side])/$Path"
}

function Invoke-ServerProjectApi {
    param(
        [Parameter(Mandatory)][ValidateSet('Source', 'Target')][string]$Side,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body
    )

    $parameters = @{
        Uri = Get-ServerProjectApiUri -Side $Side -Path $Path
        Method = $Method
        Headers = $script:ServerProjectHeaders[$Side]
        TimeoutSec = 120
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.ContentType = 'application/json; charset=utf-8'
        $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 50 -Compress
    }
    try {
        $responseHeaders = $null
        $data = Invoke-RestMethod @parameters -ResponseHeadersVariable responseHeaders
        return @{ Data = $data; Headers = $responseHeaders }
    }
    catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        throw "Azure DevOps $Side request failed ($Method $Path, HTTP $status): $($_.Exception.Message)"
    }
}

function Get-ServerProjectItems {
    param(
        [Parameter(Mandatory)][ValidateSet('Source', 'Target')][string]$Side,
        [Parameter(Mandatory)][string]$Path
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $nextPath = $Path
    $seen = @{}
    do {
        $response = Invoke-ServerProjectApi -Side $Side -Method GET -Path $nextPath
        if (-not $response.Data.PSObject.Properties['value']) {
            throw "Unexpected list response from $Side for '$nextPath'."
        }
        foreach ($item in @($response.Data.value)) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $token = [string](@($response.Headers['x-ms-continuationtoken'])[0])
        if ($token) {
            if ($seen.ContainsKey($token)) { throw "Repeated pagination token from $Side for '$Path'." }
            $seen[$token] = $true
            $nextPath = $Path + '&continuationToken=' + [Uri]::EscapeDataString($token)
        }
        elseif (@($response.Data.value).Count -ge 1000) {
            throw "At least 1000 $Side items were returned without a continuation token for '$Path'; refusing a possibly incomplete inventory."
        }
    } while ($token)
    return $items.ToArray()
}

function Invoke-ServerProjectNative {
    param(
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$Capture
    )

    $output = @(& $File @Arguments 2>&1)
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $detail = ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        throw "Command '$([IO.Path]::GetFileName($File))' failed (exit $exitCode): $detail"
    }
    if ($Capture) { return @($output | ForEach-Object { [string]$_ }) }
}

function Get-ServerProjectGitRefs {
    param(
        [Parameter(Mandatory)][ValidateSet('Source', 'Target')][string]$Side,
        [Parameter(Mandatory)][string]$Url
    )
    $keys = @('GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_0', 'GIT_CONFIG_VALUE_0', 'GIT_TERMINAL_PROMPT')
    $saved = @{}
    foreach ($key in $keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
    try {
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', '1', 'Process')
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_KEY_0', "http.$($script:ServerProjectBases[$Side])/.extraheader", 'Process')
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_VALUE_0', "AUTHORIZATION: $($script:ServerProjectHeaders[$Side].Authorization)", 'Process')
        [Environment]::SetEnvironmentVariable('GIT_TERMINAL_PROMPT', '0', 'Process')
        return @(Invoke-ServerProjectNative -File 'git' -Arguments @('ls-remote', '--heads', '--tags', $Url) -Capture |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object)
    }
    finally {
        foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
}

function Test-ServerProjectTargetEmpty {
    param(
        [Parameter(Mandatory)][string]$ProjectId,
        [Parameter(Mandatory)][string]$ProjectName,
        [AllowEmptyCollection()]
        [Parameter(Mandatory)][object[]]$Repositories
    )

    $encodedProjectId = [Uri]::EscapeDataString($ProjectId)
    foreach ($repository in $Repositories) {
        if (@(Get-ServerProjectGitRefs -Side Target -Url ([string]$repository.remoteUrl)).Count -gt 0) {
            throw "Target repository '$($repository.name)' is not empty; refusing to overwrite it."
        }
    }
    $wiql = @{ query = 'SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = @project' }
    $response = (Invoke-ServerProjectApi Target POST "$encodedProjectId/_apis/wit/wiql?%24top=1&api-version=$($script:ServerProjectApiVersions.Target)" $wiql).Data
    if ($null -eq $response.workItems) { throw 'Could not verify target work item inventory; refusing to migrate.' }
    if (@($response.workItems).Count -gt 0) {
        throw "Target project '$ProjectName' already contains work items; refusing to duplicate or overwrite them."
    }
}

function Set-ServerProjectProperty {
    param(
        [Parameter(Mandatory)][object]$Target,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][object]$Value
    )

    if ($Target -is [System.Collections.IDictionary]) {
        $Target[$Name] = $Value
    }
    elseif ($Target.PSObject.Properties[$Name]) {
        $Target.$Name = $Value
    }
    else {
        $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Set-ServerProjectMigrationConfig {
    param(
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][string]$SourceCollection,
        [Parameter(Mandatory)][string]$SourceProjectName,
        [Parameter(Mandatory)][string]$TargetCollection,
        [Parameter(Mandatory)][string]$TargetProjectName
    )

    $endpoints = $Configuration.MigrationTools.Endpoints
    if (-not $endpoints.Source -or -not $endpoints.Target) {
        throw 'Migration configuration must define Source and Target endpoints.'
    }
    $processors = @($Configuration.MigrationTools.Processors | Where-Object Enabled)
    if ($processors.Count -ne 1 -or $processors[0].ProcessorType -ne 'TfsWorkItemMigrationProcessor') {
        throw 'Migration configuration must enable only TfsWorkItemMigrationProcessor.'
    }
    foreach ($endpoint in @($endpoints.Source, $endpoints.Target)) {
        $authentication = $endpoint.Authentication
        if ($authentication -and $authentication.AccessToken) {
            throw 'Remove stored AccessToken values from the configuration; supply PATs through environment variables.'
        }
        if (-not $authentication) { $authentication = [pscustomobject]@{} }
        Set-ServerProjectProperty $authentication AuthenticationMode 'AccessToken'
        Set-ServerProjectProperty $endpoint Authentication $authentication
    }
    Set-ServerProjectProperty $endpoints.Source Collection $SourceCollection
    Set-ServerProjectProperty $endpoints.Source Project $SourceProjectName
    Set-ServerProjectProperty $endpoints.Target Collection $TargetCollection
    Set-ServerProjectProperty $endpoints.Target Project $TargetProjectName
    Set-ServerProjectProperty $endpoints.Target ReflectedWorkItemIdField 'Custom.ReflectedWorkItemId'
    return $Configuration
}

function Invoke-ServerProjectMigration {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [string]$SourceCollectionUrl,
        [string]$SourceProject,
        [string]$TargetOrganization,
        [string]$TargetProject,
        [string]$ConfigurationPath,
        [string]$MigrationToolPath = 'devopsmigration.exe',
        [string]$LogDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs'),
        [string]$SourcePatEnvironmentVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken',
        [string]$TargetPatEnvironmentVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken',
        [switch]$PreflightOnly
    )

    foreach ($name in @('SourceCollectionUrl', 'SourceProject', 'TargetOrganization', 'TargetProject', 'ConfigurationPath')) {
        if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $name -ValueOnly))) {
            throw "Parameter '$name' is required."
        }
    }
    if ($TargetOrganization -notmatch '^[A-Za-z0-9][A-Za-z0-9-]*$') {
        throw 'TargetOrganization must be an Azure DevOps Services organization name, not a URL.'
    }
    $action = if ($PreflightOnly) { 'Check source access and target project readiness' } else { 'Migrate Git repositories and work items' }
    if (-not $PSCmdlet.ShouldProcess("$SourceProject -> $TargetOrganization/$TargetProject", $action)) {
        return 0
    }

    $sourceCollection = Get-ServerProjectCollectionUrl $SourceCollectionUrl
    $targetCollection = "https://dev.azure.com/$TargetOrganization"
    $script:ServerProjectBases = @{ Source = $sourceCollection; Target = $targetCollection }
    $script:ServerProjectHeaders = @{}
    $sourcePat = [Environment]::GetEnvironmentVariable($SourcePatEnvironmentVariable, 'Process')
    $targetPat = [Environment]::GetEnvironmentVariable($TargetPatEnvironmentVariable, 'Process')
    if ([string]::IsNullOrWhiteSpace($sourcePat) -or [string]::IsNullOrWhiteSpace($targetPat)) {
        throw 'Set source and target PAT environment variables before starting the migration.'
    }
    foreach ($side in @('Source', 'Target')) {
        $pat = if ($side -eq 'Source') { $sourcePat } else { $targetPat }
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$pat"))
        $script:ServerProjectHeaders[$side] = @{ Authorization = "Basic $basic" }
    }

    $savedGitVariables = @{}
    try {
    $configurationFullPath = [IO.Path]::GetFullPath($ConfigurationPath)
    if (-not (Test-Path -LiteralPath $configurationFullPath -PathType Leaf)) {
        throw "Configuration file not found: $configurationFullPath"
    }
    foreach ($tool in @('git', 'git-lfs', $MigrationToolPath)) {
        Get-Command $tool -ErrorAction Stop | Out-Null
    }
    $resolvedMigrationToolPath = (Get-Command $MigrationToolPath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

    $sourceProjectId = [Uri]::EscapeDataString($SourceProject)
    $targetProjectId = [Uri]::EscapeDataString($TargetProject)
    $sourceDetails = (Invoke-ServerProjectApi Source GET "_apis/projects/$sourceProjectId?includeCapabilities=true&api-version=$($script:ServerProjectApiVersions.Source)").Data
    if ($sourceDetails.capabilities.versioncontrol.sourceControlType -ne 'Git') {
        throw "Source project '$SourceProject' uses TFVC. This migration script supports Git repositories only."
    }
    $targetDetails = (Invoke-ServerProjectApi Target GET "_apis/projects/$targetProjectId?includeCapabilities=true&api-version=$($script:ServerProjectApiVersions.Target)").Data
    if (-not $targetDetails.id) { throw "Target project '$TargetProject' was not found." }

    $sourceProjectPath = [Uri]::EscapeDataString([string]$sourceDetails.id)
    $targetProjectPath = [Uri]::EscapeDataString([string]$targetDetails.id)
    $targetFields = @(Get-ServerProjectItems Target '_apis/wit/fields?api-version=7.1')
    if (@($targetFields | Where-Object referenceName -eq 'Custom.ReflectedWorkItemId').Count -eq 0) {
        throw "Target organization does not define 'Custom.ReflectedWorkItemId'. Configure the field on the target process before migrating work items."
    }
    $sourceRepos = @(Get-ServerProjectItems Source "$sourceProjectPath/_apis/git/repositories?api-version=$($script:ServerProjectApiVersions.Source)")
    $targetRepos = @(Get-ServerProjectItems Target "$targetProjectPath/_apis/git/repositories?api-version=$($script:ServerProjectApiVersions.Target)")
    $sourceRepoRefs = @{}
    foreach ($repo in $sourceRepos) {
        $sourceRepoRefs[[string]$repo.name] = @(Get-ServerProjectGitRefs -Side Source -Url ([string]$repo.remoteUrl))
    }
    Test-ServerProjectTargetEmpty -ProjectId ([string]$targetDetails.id) -ProjectName $TargetProject -Repositories $targetRepos

    $configuration = Get-Content -LiteralPath $configurationFullPath -Raw | ConvertFrom-Json -ErrorAction Stop
    $configuration = Set-ServerProjectMigrationConfig -Configuration $configuration `
        -SourceCollection $sourceCollection -SourceProjectName $SourceProject `
        -TargetCollection $targetCollection -TargetProjectName $TargetProject
    if ($PreflightOnly) {
        Write-Host "Preflight passed. Source project '$SourceProject' is reachable, the target project is empty, and migration configuration is valid."
        return 0
    }
    $runDirectory = Join-Path ([IO.Path]::GetFullPath($LogDirectory)) ("server-project-{0}-{1}" -f
        (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $runDirectory -Force -ErrorAction Stop | Out-Null
    $runConfig = Join-Path $runDirectory 'migration.configuration.json'
    $configuration | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $runConfig -Encoding utf8

    $gitVariables = @{
        GIT_CONFIG_COUNT = '2'
        GIT_CONFIG_KEY_0 = "http.$sourceCollection/.extraheader"
        GIT_CONFIG_VALUE_0 = "AUTHORIZATION: $($script:ServerProjectHeaders.Source.Authorization)"
        GIT_CONFIG_KEY_1 = "http.$targetCollection/.extraheader"
        GIT_CONFIG_VALUE_1 = "AUTHORIZATION: $($script:ServerProjectHeaders.Target.Authorization)"
        GIT_TERMINAL_PROMPT = '0'
    }
    foreach ($key in $gitVariables.Keys) {
        $savedGitVariables[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
        [Environment]::SetEnvironmentVariable($key, $gitVariables[$key], 'Process')
    }
    $summary = [ordered]@{
        SourceCollection = $sourceCollection
        SourceProject = $SourceProject
        TargetOrganization = $TargetOrganization
        TargetProject = $TargetProject
        StartedAt = (Get-Date).ToString('o')
        GitRepositories = @()
        WorkItems = 'NotStarted'
        ManualReview = @(
            'Area and iteration paths, teams and memberships, queries, pipelines, pull requests, test plans, permissions, service connections, and secrets are not migrated by this script.'
            'Confirm Custom.ReflectedWorkItemId is added to the relevant target work item types; verify custom fields, process rules, and field mappings in the supplied migration configuration.'
        )
    }
    try {
        foreach ($sourceRepo in $sourceRepos) {
            $matches = @($targetRepos | Where-Object { $_.name -ieq $sourceRepo.name })
            if ($matches.Count -gt 1) { throw "Target repository '$($sourceRepo.name)' is ambiguous." }
            $targetRepo = if ($matches.Count -eq 1) { $matches[0] } else {
                (Invoke-ServerProjectApi Target POST "$targetProjectPath/_apis/git/repositories?api-version=$($script:ServerProjectApiVersions.Target)" @{
                    name = $sourceRepo.name
                    project = @{ id = $targetDetails.id }
                }).Data
            }
            $sourceUrl = [string]$sourceRepo.remoteUrl
            $targetUrl = [string]$targetRepo.remoteUrl
            $sourceRefs = @($sourceRepoRefs[[string]$sourceRepo.name])
            if ($sourceRefs.Count -gt 0) {
                $mirror = Join-Path $runDirectory ("{0}.git" -f [guid]::NewGuid().ToString('N'))
                Invoke-ServerProjectNative git @('clone', '--mirror', '--progress', $sourceUrl, $mirror)
                Invoke-ServerProjectNative git @('-C', $mirror, 'lfs', 'fetch', '--all', 'origin')
                Invoke-ServerProjectNative git @('-C', $mirror, 'lfs', 'push', '--all', $targetUrl)
                Invoke-ServerProjectNative git @('-C', $mirror, 'push', '--progress', $targetUrl,
                    '+refs/heads/*:refs/heads/*', '+refs/tags/*:refs/tags/*')
            }
            $targetRefsAfter = @(Get-ServerProjectGitRefs -Side Target -Url $targetUrl)
            if (($sourceRefs -join "`n") -cne ($targetRefsAfter -join "`n")) {
                throw "Git branch/tag verification failed for '$($sourceRepo.name)'."
            }
            if ($sourceRepo.defaultBranch) {
                Invoke-ServerProjectApi Target PATCH "$targetProjectPath/_apis/git/repositories/$($targetRepo.id)?api-version=$($script:ServerProjectApiVersions.Target)" @{
                    defaultBranch = $sourceRepo.defaultBranch
                } | Out-Null
            }
            $summary.GitRepositories += [string]$sourceRepo.name
        }

        $toolOutputPath = Join-Path $runDirectory 'work-items.log'
        Push-Location $runDirectory
        try {
            $toolOutput = @(& $resolvedMigrationToolPath execute --config $runConfig 2>&1)
            $toolExitCode = $LASTEXITCODE
        }
        finally { Pop-Location }
        $safeOutput = ($toolOutput | ForEach-Object {
            ([string]$_).Replace($sourcePat, '[REDACTED]').Replace($targetPat, '[REDACTED]')
        }) -join [Environment]::NewLine
        Set-Content -LiteralPath $toolOutputPath -Value $safeOutput -Encoding utf8
        if ($toolExitCode -ne 0) { throw "Work item migration failed with exit code $toolExitCode. See '$toolOutputPath'." }
        $summary.WorkItems = 'Completed'
        $summary.FinishedAt = (Get-Date).ToString('o')
        $summaryPath = Join-Path $runDirectory 'summary.json'
        $summary | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $summaryPath -Encoding utf8
        Write-Host "Migration completed. Review manual checks and logs in: $runDirectory"
        return 0
    }
    catch {
        $summary.WorkItems = if ($summary.WorkItems -eq 'NotStarted') { 'NotCompleted' } else { $summary.WorkItems }
        $summary.Error = ([string]$_.Exception.Message).Replace($sourcePat, '[REDACTED]').Replace($targetPat, '[REDACTED]')
        $summary.FinishedAt = (Get-Date).ToString('o')
        $summaryPath = Join-Path $runDirectory 'summary.json'
        $summary | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $summaryPath -Encoding utf8
        throw
    }
    }
    finally {
        foreach ($key in $savedGitVariables.Keys) {
            [Environment]::SetEnvironmentVariable($key, $savedGitVariables[$key], 'Process')
        }
        $script:ServerProjectHeaders = $null
        $sourcePat = $null
        $targetPat = $null
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-ServerProjectMigration @PSBoundParameters)
}

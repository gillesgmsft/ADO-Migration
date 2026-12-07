[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceOrganization,
    [Parameter(Mandatory)][string]$TargetOrganization,
    [string]$ProjectMapPath,
    [string]$ProcessMapPath,
    [string]$ConfigurationPath,
    [string]$ReportPath,
    [string]$MarkdownReportPath,
    [switch]$UseAzureCliAuthentication,
    [string]$SourcePatEnvironmentVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken',
    [string]$TargetPatEnvironmentVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken'
)

$ErrorActionPreference = 'Stop'
$apiVersion = '7.1'
$reflectedField = 'Custom.ReflectedWorkItemId'
$pageSize = 20000
$checks = [System.Collections.Generic.List[object]]::new()
$originalSourcePat = [Environment]::GetEnvironmentVariable($SourcePatEnvironmentVariable, 'Process')
$originalTargetPat = [Environment]::GetEnvironmentVariable($TargetPatEnvironmentVariable, 'Process')

function Add-Check {
    param(
        [Parameter(Mandatory)][ValidateSet('Pass', 'Warning', 'Fail', 'Manual', 'Inconclusive')][string]$Status,
        [Parameter(Mandatory)][string]$Category,
        [string]$Project,
        [string]$Resource,
        [string]$Details
    )

    if ($Status -eq 'Fail' -and $Details -match 'Azure DevOps API request failed') {
        $Status = 'Inconclusive'
    }

    $script:checks.Add([pscustomobject]@{
        Status   = $Status
        Category = $Category
        Project  = $Project
        Resource = $Resource
        Details  = $Details
    }) | Out-Null
    Write-Host "[$Status] $Category$(if ($Project) { " / $Project" })$(if ($Resource) { " / $Resource" }): $Details"
}

function Get-CheckDisplay {
    param(
        [Parameter(Mandatory)][string]$Status,
        [string]$Category
    )

    switch ($Status) {
        'Pass' { return [pscustomobject]@{ Icon = '🟢'; Label = 'Pass'; Severity = 'No discrepancy detected' } }
        'Warning' { return [pscustomobject]@{ Icon = '🟠'; Label = 'Warning'; Severity = 'Moderate' } }
        'Fail' {
            if ($Category -in @('Fields', 'Migrated work items', 'Projects', 'Processes', 'Work item types', 'Git refs')) {
                return [pscustomobject]@{ Icon = '🔴'; Label = 'Fail'; Severity = 'Critical' }
            }
            return [pscustomobject]@{ Icon = '🔴'; Label = 'Fail'; Severity = 'High' }
        }
        'Manual' { return [pscustomobject]@{ Icon = '🟡'; Label = 'Manual'; Severity = 'Manual review required' } }
        'Inconclusive' { return [pscustomobject]@{ Icon = '🔵'; Label = 'Inconclusive'; Severity = 'Check must be rerun' } }
    }
}

function ConvertTo-MarkdownCell {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) {
        return ''
    }
    return ($Value -replace '\r?\n', '<br>' -replace '\|', '\|')
}

function Get-Pat {
    param(
        [Parameter(Mandatory)][string]$VariableName,
        [Parameter(Mandatory)][string]$Prompt
    )

    $existingPat = [Environment]::GetEnvironmentVariable($VariableName, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($existingPat)) {
        return $existingPat
    }

    $securePat = Read-Host $Prompt -AsSecureString
    if ($securePat.Length -eq 0) {
        throw 'A PAT is required to continue.'
    }

    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePat)
    try {
        $plainPat = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        [Environment]::SetEnvironmentVariable($VariableName, $plainPat, 'Process')
        return $plainPat
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        $securePat.Dispose()
    }
}

function Get-AzureDevOpsCliToken {
    $token = & az account get-access-token --resource '499b84ac-1321-427f-aa17-267ca6975798' --query accessToken --output tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw 'Azure CLI could not provide an Azure DevOps access token. Run az login and confirm access to both organizations.'
    }
    return $token.Trim()
}

function New-AdoHeaders {
    param(
        [Parameter(Mandatory)][string]$Pat,
        [switch]$UseBearer
    )

    if ($UseBearer) {
        return @{
            Authorization  = "Bearer $Pat"
            'Content-Type' = 'application/json'
        }
    }
    $encodedPat = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$Pat"))
    return @{
        Authorization  = "Basic $encodedPat"
        'Content-Type' = 'application/json'
    }
}

function Invoke-AdoApi {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][hashtable]$Headers,
        [object]$Body
    )

    $parameters = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $Headers
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.Body = $Body
    }

    for ($attempt = 0; ; $attempt++) {
        try {
            return Invoke-RestMethod @parameters
        }
        catch {
            $statusCode = 0
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            if ($statusCode -in @(429, 500, 502, 503, 504) -and $attempt -lt 4) {
                $delay = [Math]::Min(30, [Math]::Pow(2, $attempt + 1))
                Write-Warning "Azure DevOps returned HTTP $statusCode. Retrying in $delay seconds."
                Start-Sleep -Seconds $delay
                continue
            }

            $details = $_.ErrorDetails.Message
            if ([string]::IsNullOrWhiteSpace($details)) {
                $details = $_.Exception.Message
            }
            throw "Azure DevOps API request failed ($Method $Uri, HTTP $statusCode): $details"
        }
    }
}

function Get-ResponseItems {
    param([object]$Response)

    if ($null -eq $Response) {
        return @()
    }
    if ($Response.PSObject.Properties['value']) {
        return @($Response.value)
    }
    if ($Response.PSObject.Properties['workItems']) {
        return @($Response.workItems)
    }
    if ($Response -is [array]) {
        return @($Response)
    }
    return @()
}

function ConvertTo-StringMap {
    param([object]$InputObject)

    $map = @{}
    if ($null -eq $InputObject) {
        return $map
    }
    foreach ($property in $InputObject.PSObject.Properties) {
        $map[$property.Name] = [string]$property.Value
    }
    return $map
}

function Get-Projects {
    param([string]$Organization, [hashtable]$Headers)

    $uri = "https://dev.azure.com/$Organization/_apis/projects?stateFilter=wellFormed&%24top=1000&api-version=$apiVersion"
    $projects = Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
    if ($projects.Count -ge 1000) {
        throw "The project list for '$Organization' reached the 1000-project limit; the result may be incomplete."
    }
    return @($projects)
}

function Get-ProjectDetails {
    param([string]$Organization, [object]$Project, [hashtable]$Headers)

    $uri = "https://dev.azure.com/$Organization/_apis/projects/$($Project.id)?includeCapabilities=true&api-version=$apiVersion"
    return Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers
}

function Get-Processes {
    param([string]$Organization, [hashtable]$Headers)

    $uri = "https://dev.azure.com/$Organization/_apis/work/processes?api-version=$apiVersion"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-WorkItemTypes {
    param([string]$Organization, [string]$ProcessId, [hashtable]$Headers)

    $uri = "https://dev.azure.com/$Organization/_apis/work/processes/$ProcessId/workitemtypes?api-version=$apiVersion"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-WorkItemTypeFields {
    param([string]$Organization, [string]$ProcessId, [string]$ReferenceName, [hashtable]$Headers)

    $encodedType = [Uri]::EscapeDataString($ReferenceName)
    $uri = "https://dev.azure.com/$Organization/_apis/work/processes/$ProcessId/workitemtypes/$encodedType/fields?api-version=$apiVersion"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-MappedProjectName {
    param([string]$SourceName, [hashtable]$Map)

    if ($Map.ContainsKey($SourceName)) {
        return $Map[$SourceName]
    }
    return $SourceName
}

function Get-MappedProcessName {
    param([object]$SourceProcess, [hashtable]$Map, [object[]]$TargetProcesses)

    $sourceName = $SourceProcess.name
    if ($Map.ContainsKey($sourceName)) {
        return $Map[$sourceName]
    }

    $zeroId = '00000000-0000-0000-0000-000000000000'
    $isInherited = $SourceProcess.parentProcessTypeId -and $SourceProcess.parentProcessTypeId -ne $zeroId
    if ($isInherited) {
        return $sourceName
    }

    $migrationName = "Migration-$sourceName"
    if (@($TargetProcesses | Where-Object { $_.name -eq $migrationName }).Count -gt 0) {
        return $migrationName
    }
    if (@($TargetProcesses | Where-Object { $_.name -eq $sourceName }).Count -gt 0) {
        return $sourceName
    }
    return $sourceName
}

function Compare-NameSets {
    param([string[]]$Expected, [string[]]$Actual)

    $missing = @($Expected | Where-Object { $_ -notin $Actual } | Sort-Object -Unique)
    $extra = @($Actual | Where-Object { $_ -notin $Expected } | Sort-Object -Unique)
    return [pscustomobject]@{
        Missing = $missing
        Extra   = $extra
    }
}

function Get-SetDifferenceStatus {
    param([object]$Difference)

    if ($Difference.Missing.Count -gt 0) {
        return 'Fail'
    }
    if ($Difference.Extra.Count -gt 0) {
        return 'Warning'
    }
    return 'Pass'
}

function Format-SetDifference {
    param([string[]]$Missing, [string[]]$Extra)

    $parts = @()
    if ($Missing.Count -gt 0) {
        $parts += "missing: $(($Missing | Select-Object -First 20) -join ', ')"
    }
    if ($Extra.Count -gt 0) {
        $parts += "extra: $(($Extra | Select-Object -First 20) -join ', ')"
    }
    if ($parts.Count -eq 0) {
        return 'sets match'
    }
    return $parts -join '; '
}

function Get-ProjectTeams {
    param([string]$Organization, [object]$Project, [hashtable]$Headers)

    $uri = "https://dev.azure.com/$Organization/_apis/projects/$($Project.id)/teams?api-version=7.1"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-ClassificationInventory {
    param(
        [string]$Organization,
        [string]$ProjectName,
        [string]$Structure,
        [hashtable]$Headers
    )

    $encodedProject = [Uri]::EscapeDataString($ProjectName)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/wit/classificationnodes/$($Structure)?%24depth=10&api-version=$apiVersion"
    $root = Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers
    $items = [System.Collections.Generic.List[string]]::new()

    function Add-ClassificationNode {
        param([object]$Node, [string]$ParentPath, [string]$RootName, [string]$StructureName, [System.Collections.Generic.List[string]]$Output)

        if ($null -eq $Node) {
            return
        }
        $name = [string]$Node.name
        $isRoot = [string]::IsNullOrEmpty($ParentPath) -and ($name -eq $RootName -or [string]::IsNullOrEmpty($name))
        $path = if ($isRoot) { '' } elseif ([string]::IsNullOrEmpty($ParentPath)) { $name } else { "$ParentPath\$name" }
        if (-not $isRoot) {
            $attributes = $Node.attributes
            $start = if ($StructureName -eq 'iterations' -and $attributes.startDate) { ([datetime]$attributes.startDate).ToUniversalTime().ToString('o') } else { '' }
            $finish = if ($StructureName -eq 'iterations' -and $attributes.finishDate) { ([datetime]$attributes.finishDate).ToUniversalTime().ToString('o') } else { '' }
            $Output.Add("$path|$start|$finish") | Out-Null
        }
        foreach ($child in @($Node.children)) {
            Add-ClassificationNode -Node $child -ParentPath $path -RootName $RootName -StructureName $StructureName -Output $Output
        }
    }

    Add-ClassificationNode -Node $root -ParentPath '' -RootName $ProjectName -StructureName $Structure -Output $items
    return @($items | Sort-Object -Unique)
}

function Get-RepositoryList {
    param([string]$Organization, [object]$Project, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/git/repositories?api-version=7.1"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-RepositoryRefs {
    param([string]$Organization, [object]$Project, [object]$Repository, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/git/repositories/$($Repository.id)/refs?%24top=1000&api-version=7.1"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-ResourceNames {
    param([string]$Uri, [hashtable]$Headers, [string]$PropertyName = 'name')

    $items = Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $Uri -Headers $Headers)
    return @($items | ForEach-Object { [string]$_.$PropertyName } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
}

function Get-WiqlCount {
    param(
        [string]$Organization,
        [string]$ProjectName,
        [string]$WorkItemType,
        [hashtable]$Headers,
        [switch]$RequireReflectedId
    )

    $encodedProject = [Uri]::EscapeDataString($ProjectName)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/wit/wiql?%24top=$pageSize&api-version=$apiVersion"
    $escapedProject = $ProjectName.Replace("'", "''")
    $escapedType = $WorkItemType.Replace("'", "''")
    $lastId = 0
    $total = 0
    while ($true) {
        $reflectedClause = if ($RequireReflectedId) { " AND [$reflectedField] <> ''" } else { '' }
        $query = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$escapedProject' AND [System.WorkItemType] = '$escapedType'$reflectedClause AND [System.Id] > $lastId ORDER BY [System.Id]"
        $body = @{ query = $query } | ConvertTo-Json -Compress
        $response = Invoke-AdoApi -Method POST -Uri $uri -Headers $Headers -Body $body
        $ids = @(Get-ResponseItems $response | ForEach-Object { [int]$_.id })
        if ($ids.Count -eq 0) {
            break
        }
        $total += $ids.Count
        $newLastId = ($ids | Measure-Object -Maximum).Maximum
        if ($newLastId -le $lastId) {
            throw "WIQL paging did not advance for '$ProjectName/$WorkItemType'."
        }
        $lastId = $newLastId
        if ($ids.Count -lt $pageSize) {
            break
        }
    }
    return $total
}

function Get-QueryPaths {
    param([string]$Organization, [object]$Project, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/wit/queries?%24depth=2&%24expand=all&api-version=$apiVersion"
    $roots = Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
    $sharedRoot = @($roots | Where-Object { $_.name -eq 'Shared Queries' -or $_.path -eq 'Shared Queries' }) | Select-Object -First 1
    if (-not $sharedRoot) {
        return @()
    }

    $paths = [System.Collections.Generic.List[string]]::new()
    function Add-QueryNode {
        param([object]$Node, [string]$ParentPath, [System.Collections.Generic.List[string]]$Output)

        if ($null -eq $Node) {
            return
        }
        $path = if ([string]::IsNullOrEmpty($ParentPath)) { [string]$Node.name } else { "$ParentPath\$($Node.name)" }
        if ($Node.name -ne 'Shared Queries') {
            $Output.Add($path) | Out-Null
        }
        foreach ($child in @($Node.children)) {
            Add-QueryNode -Node $child -ParentPath $path -Output $Output
        }
    }

    foreach ($child in @($sharedRoot.children)) {
        Add-QueryNode -Node $child -ParentPath '' -Output $paths
    }
    return @($paths | Sort-Object -Unique)
}

function Get-DashboardNames {
    param([string]$Organization, [object]$Project, [object]$Team, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/$($Team.id)/_apis/dashboard/dashboards?api-version=7.1-preview.3"
    $response = Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers
    $items = if ($response.PSObject.Properties['dashboardEntries']) { @($response.dashboardEntries) } else { Get-ResponseItems $response }
    return @($items | ForEach-Object { [string]$_.name } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
}

function Get-TestPlans {
    param([string]$Organization, [object]$Project, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/testplan/plans?api-version=7.1"
    return Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
}

function Get-TestSuitePaths {
    param([string]$Organization, [object]$Project, [object]$Plan, [hashtable]$Headers)

    $encodedProject = [Uri]::EscapeDataString($Project.name)
    $uri = "https://dev.azure.com/$Organization/$encodedProject/_apis/testplan/Plans/$($Plan.id)/suites?asTreeView=true&api-version=7.1"
    $suites = Get-ResponseItems (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers)
    $paths = [System.Collections.Generic.List[string]]::new()

    function Add-TestSuite {
        param([object]$Suite, [string]$ParentPath, [System.Collections.Generic.List[string]]$Output)

        if ($null -eq $Suite) {
            return
        }
        $path = if ([string]::IsNullOrEmpty($ParentPath)) { [string]$Suite.name } else { "$ParentPath\$($Suite.name)" }
        $Output.Add($path) | Out-Null
        foreach ($child in @($Suite.children)) {
            Add-TestSuite -Suite $child -ParentPath $path -Output $Output
        }
    }

    foreach ($suite in $suites) {
        Add-TestSuite -Suite $suite -ParentPath '' -Output $paths
    }
    return @($paths | Sort-Object -Unique)
}

try {
    if ($SourceOrganization -eq $TargetOrganization) {
        throw 'Source and target organizations must be different.'
    }
    if ($ProjectMapPath -and -not (Test-Path -LiteralPath $ProjectMapPath -PathType Leaf)) {
        throw "Project map file not found: $ProjectMapPath"
    }
    if ($ProcessMapPath -and -not (Test-Path -LiteralPath $ProcessMapPath -PathType Leaf)) {
        throw "Process map file not found: $ProcessMapPath"
    }
    if ($ConfigurationPath -and -not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Configuration file not found: $ConfigurationPath"
    }

    if ($UseAzureCliAuthentication) {
        $sourcePat = Get-AzureDevOpsCliToken
        $targetPat = $sourcePat
        $sourceHeaders = New-AdoHeaders -Pat $sourcePat -UseBearer
        $targetHeaders = New-AdoHeaders -Pat $targetPat -UseBearer
    }
    else {
        $sourcePat = Get-Pat -VariableName $SourcePatEnvironmentVariable -Prompt "PAT SOURCE pour '$SourceOrganization' (lecture)"
        $targetPat = Get-Pat -VariableName $TargetPatEnvironmentVariable -Prompt "PAT DESTINATION pour '$TargetOrganization' (lecture)"
        $sourceHeaders = New-AdoHeaders -Pat $sourcePat
        $targetHeaders = New-AdoHeaders -Pat $targetPat
    }

    $projectMap = if ($ProjectMapPath) { ConvertTo-StringMap (Get-Content -LiteralPath $ProjectMapPath -Raw | ConvertFrom-Json -ErrorAction Stop) } else { @{} }
    $processMap = if ($ProcessMapPath) { ConvertTo-StringMap (Get-Content -LiteralPath $ProcessMapPath -Raw | ConvertFrom-Json -ErrorAction Stop) } else { @{} }
    $workItemTypeMap = @{}
    $fieldMaps = @()
    if ($ConfigurationPath) {
        $migrationConfig = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($migrationConfig.MigrationTools.CommonTools.WorkItemTypeMappingTool.Enabled -and $migrationConfig.MigrationTools.CommonTools.WorkItemTypeMappingTool.Mappings) {
            $workItemTypeMap = ConvertTo-StringMap $migrationConfig.MigrationTools.CommonTools.WorkItemTypeMappingTool.Mappings
        }
        if ($migrationConfig.MigrationTools.CommonTools.FieldMappingTool.Enabled) {
            $fieldMaps = @($migrationConfig.MigrationTools.CommonTools.FieldMappingTool.FieldMaps)
        }
    }

    $sourceProjects = Get-Projects -Organization $SourceOrganization -Headers $sourceHeaders
    $targetProjects = Get-Projects -Organization $TargetOrganization -Headers $targetHeaders
    $sourceProcesses = Get-Processes -Organization $SourceOrganization -Headers $sourceHeaders
    $targetProcesses = Get-Processes -Organization $TargetOrganization -Headers $targetHeaders

    if ($sourceProjects.Count -eq 0) {
        throw "No active projects were found in '$SourceOrganization'."
    }

    $projectNamePairs = @()
    foreach ($sourceProject in $sourceProjects) {
        $targetName = Get-MappedProjectName -SourceName $sourceProject.name -Map $projectMap
        $targetProject = @($targetProjects | Where-Object { $_.name -eq $targetName }) | Select-Object -First 1
        if (-not $targetProject) {
            Add-Check -Status Fail -Category 'Projects' -Project $sourceProject.name -Details "Destination project '$targetName' is missing."
            continue
        }
        $projectNamePairs += [pscustomobject]@{ Source = $sourceProject; Target = $targetProject }
    }

    $sourceNames = @($sourceProjects | ForEach-Object { $_.name })
    $mappedTargetNames = @($projectNamePairs | ForEach-Object { $_.Target.name })
    $extraTargetProjects = @($targetProjects | Where-Object { $_.name -notin $mappedTargetNames } | ForEach-Object { $_.name })
    Add-Check -Status $(if ($projectNamePairs.Count -eq $sourceProjects.Count) { 'Pass' } else { 'Fail' }) -Category 'Projects' -Details "$($projectNamePairs.Count) of $($sourceProjects.Count) source projects have a destination match."
    if ($extraTargetProjects.Count -gt 0) {
        Add-Check -Status Warning -Category 'Projects' -Details "Destination-only projects: $($extraTargetProjects -join ', ')."
    }

    foreach ($pair in $projectNamePairs) {
        $sourceProject = $pair.Source
        $targetProject = $pair.Target
        $projectName = $sourceProject.name
        $sourceProcess = $null
        $targetProcess = $null
        $sourceDetails = $null
        $targetDetails = $null
        try {
            $sourceDetails = Get-ProjectDetails -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetDetails = Get-ProjectDetails -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            $sourceProcessId = $sourceDetails.capabilities.processTemplate.templateTypeId
            $targetProcessId = $targetDetails.capabilities.processTemplate.templateTypeId
            $sourceProcess = @($sourceProcesses | Where-Object { $_.typeId -eq $sourceProcessId }) | Select-Object -First 1
            $targetProcess = @($targetProcesses | Where-Object { $_.typeId -eq $targetProcessId }) | Select-Object -First 1
            if (-not $sourceProcess -or -not $targetProcess) {
                throw 'Could not resolve the source or destination process assigned to this project.'
            }

            $expectedProcessName = Get-MappedProcessName -SourceProcess $sourceProcess -Map $processMap -TargetProcesses $targetProcesses
            $zeroId = '00000000-0000-0000-0000-000000000000'
            $isInheritedSourceProcess = $sourceProcess.parentProcessTypeId -and $sourceProcess.parentProcessTypeId -ne $zeroId
            $sameParentProcess = -not $isInheritedSourceProcess -or $targetProcess.parentProcessTypeId -eq $sourceProcess.parentProcessTypeId
            $processStatus = if ($targetProcess.name -eq $expectedProcessName -and $sameParentProcess) { 'Pass' } else { 'Fail' }
            $processDetails = "Source '$($sourceProcess.name)'; target '$($targetProcess.name)'; expected '$expectedProcessName'."
            if ($isInheritedSourceProcess -and -not $sameParentProcess) {
                $processDetails += " Source parent '$($sourceProcess.parentProcessTypeId)'; target parent '$($targetProcess.parentProcessTypeId)'."
            }
            Add-Check -Status $processStatus -Category 'Processes' -Project $projectName -Details $processDetails

            $sourceTypes = Get-WorkItemTypes -Organization $SourceOrganization -ProcessId $sourceProcess.typeId -Headers $sourceHeaders
            $targetTypes = Get-WorkItemTypes -Organization $TargetOrganization -ProcessId $targetProcess.typeId -Headers $targetHeaders
            $typeNameMap = @{}
            foreach ($sourceType in $sourceTypes) {
                $targetTypeName = if ($workItemTypeMap.ContainsKey($sourceType.name)) { $workItemTypeMap[$sourceType.name] } else { $sourceType.name }
                $typeNameMap[$sourceType.name] = $targetTypeName
            }
            $expectedTypes = @($typeNameMap.Values)
            $actualTypes = @($targetTypes | ForEach-Object { $_.name })
            $typeDiff = Compare-NameSets -Expected $expectedTypes -Actual $actualTypes
            $typeStatus = Get-SetDifferenceStatus -Difference $typeDiff
            Add-Check -Status $typeStatus -Category 'Work item types' -Project $projectName -Details (Format-SetDifference -Missing $typeDiff.Missing -Extra $typeDiff.Extra)

            foreach ($sourceType in $sourceTypes) {
                $targetTypeName = $typeNameMap[$sourceType.name]
                $targetType = @($targetTypes | Where-Object { $_.name -eq $targetTypeName }) | Select-Object -First 1
                if (-not $targetType) {
                    continue
                }

                try {
                    $sourceFields = Get-WorkItemTypeFields -Organization $SourceOrganization -ProcessId $sourceProcess.typeId -ReferenceName $sourceType.referenceName -Headers $sourceHeaders
                    $targetFields = Get-WorkItemTypeFields -Organization $TargetOrganization -ProcessId $targetProcess.typeId -ReferenceName $targetType.referenceName -Headers $targetHeaders
                    $targetRefs = @($targetFields | ForEach-Object { $_.referenceName })
                    $fieldMappings = @{}
                    foreach ($fieldMap in $fieldMaps) {
                        if ($fieldMap.FieldMapType -ne 'FieldToFieldMap' -or
                            ($fieldMap.PSObject.Properties['Enabled'] -and -not $fieldMap.Enabled)) { continue }
                        $appliesTo = @($fieldMap.ApplyTo)
                        if ($appliesTo.Count -eq 0 -or '*' -in $appliesTo -or $sourceType.name -in $appliesTo) {
                            $fieldMappings[[string]$fieldMap.sourceField] = [string]$fieldMap.targetField
                        }
                    }

                    $missingCustomFields = @()
                    foreach ($field in @($sourceFields | Where-Object { $_.referenceName -like 'Custom.*' })) {
                        $expectedField = if ($fieldMappings.ContainsKey($field.referenceName)) { $fieldMappings[$field.referenceName] } else { $field.referenceName }
                        if ($expectedField -notin $targetRefs) {
                            $missingCustomFields += $expectedField
                        }
                    }
                    $hasReflectedField = $reflectedField -in $targetRefs
                    if (-not $hasReflectedField) {
                        $missingCustomFields += $reflectedField
                    }
                    $fieldStatus = if ($missingCustomFields.Count -eq 0) { 'Pass' } else { 'Fail' }
                    $fieldDetails = if ($missingCustomFields.Count -eq 0) { 'Mapped custom fields and reflected-ID field are present.' } else { "Missing fields: $(($missingCustomFields | Sort-Object -Unique) -join ', ')" }
                    Add-Check -Status $fieldStatus -Category 'Fields' -Project $projectName -Resource $sourceType.name -Details $fieldDetails
                }
                catch {
                    Add-Check -Status Fail -Category 'Fields' -Project $projectName -Resource $sourceType.name -Details $_.Exception.Message
                }
            }
        }
        catch {
            Add-Check -Status Fail -Category 'Processes and work item types' -Project $projectName -Details $_.Exception.Message
        }

        try {
            $sourceTeams = Get-ProjectTeams -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetTeams = Get-ProjectTeams -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            $teamDiff = Compare-NameSets -Expected @($sourceTeams | ForEach-Object { $_.name }) -Actual @($targetTeams | ForEach-Object { $_.name })
            Add-Check -Status (Get-SetDifferenceStatus -Difference $teamDiff) -Category 'Teams' -Project $projectName -Details (Format-SetDifference -Missing $teamDiff.Missing -Extra $teamDiff.Extra)
        }
        catch {
            Add-Check -Status Fail -Category 'Teams' -Project $projectName -Details $_.Exception.Message
        }

        foreach ($structure in @('areas', 'iterations')) {
            try {
                $sourceNodes = Get-ClassificationInventory -Organization $SourceOrganization -ProjectName $sourceProject.name -Structure $structure -Headers $sourceHeaders
                $targetNodes = Get-ClassificationInventory -Organization $TargetOrganization -ProjectName $targetProject.name -Structure $structure -Headers $targetHeaders
                $nodeDiff = Compare-NameSets -Expected $sourceNodes -Actual $targetNodes
                Add-Check -Status (Get-SetDifferenceStatus -Difference $nodeDiff) -Category $structure -Project $projectName -Details (Format-SetDifference -Missing $nodeDiff.Missing -Extra $nodeDiff.Extra)
            }
            catch {
                Add-Check -Status Fail -Category $structure -Project $projectName -Details $_.Exception.Message
            }
        }

        try {
            $sourceRepos = Get-RepositoryList -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetRepos = Get-RepositoryList -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            $repoDiff = Compare-NameSets -Expected @($sourceRepos | ForEach-Object { $_.name }) -Actual @($targetRepos | ForEach-Object { $_.name })
            Add-Check -Status (Get-SetDifferenceStatus -Difference $repoDiff) -Category 'Git repositories' -Project $projectName -Details (Format-SetDifference -Missing $repoDiff.Missing -Extra $repoDiff.Extra)

            foreach ($sourceRepo in $sourceRepos) {
                $targetRepo = @($targetRepos | Where-Object { $_.name -eq $sourceRepo.name }) | Select-Object -First 1
                if (-not $targetRepo) {
                    continue
                }
                $sourceRefs = Get-RepositoryRefs -Organization $SourceOrganization -Project $sourceProject -Repository $sourceRepo -Headers $sourceHeaders
                $targetRefs = Get-RepositoryRefs -Organization $TargetOrganization -Project $targetProject -Repository $targetRepo -Headers $targetHeaders
                $sourceRefMap = @{}
                foreach ($ref in $sourceRefs) { $sourceRefMap[$ref.name] = [string]$ref.objectId }
                $targetRefMap = @{}
                foreach ($ref in $targetRefs) { $targetRefMap[$ref.name] = [string]$ref.objectId }
                $missingRefs = @($sourceRefMap.Keys | Where-Object { -not $targetRefMap.ContainsKey($_) })
                $changedRefs = @($sourceRefMap.Keys | Where-Object { $targetRefMap.ContainsKey($_) -and $sourceRefMap[$_] -ne $targetRefMap[$_] })
                $extraRefs = @($targetRefMap.Keys | Where-Object { -not $sourceRefMap.ContainsKey($_) })
                $status = if ($missingRefs.Count -gt 0 -or $changedRefs.Count -gt 0) { 'Fail' } elseif ($extraRefs.Count -gt 0) { 'Warning' } else { 'Pass' }
                $detail = "Source refs=$($sourceRefs.Count); target refs=$($targetRefs.Count); missing=$($missingRefs.Count); different=$($changedRefs.Count); target-only=$($extraRefs.Count)."
                if ($sourceRefs.Count -ge 1000 -or $targetRefs.Count -ge 1000) {
                    if ($status -eq 'Pass') {
                        $status = 'Warning'
                    }
                    $detail += ' API page limit reached; ref comparison may be incomplete.'
                }
                Add-Check -Status $status -Category 'Git refs' -Project $projectName -Resource $sourceRepo.name -Details $detail
            }
        }
        catch {
            Add-Check -Status Fail -Category 'Git repositories and refs' -Project $projectName -Details $_.Exception.Message
        }

        $encodedSourceProject = [Uri]::EscapeDataString($sourceProject.name)
        $encodedTargetProject = [Uri]::EscapeDataString($targetProject.name)
        $resourceChecks = @(
            @{
                Name = 'Build pipelines'
                SourceUri = "https://dev.azure.com/$SourceOrganization/$encodedSourceProject/_apis/build/definitions?api-version=7.1"
                TargetUri = "https://dev.azure.com/$TargetOrganization/$encodedTargetProject/_apis/build/definitions?api-version=7.1"
            },
            @{
                Name = 'Release pipelines'
                SourceUri = "https://vsrm.dev.azure.com/$SourceOrganization/$encodedSourceProject/_apis/release/definitions?api-version=7.1"
                TargetUri = "https://vsrm.dev.azure.com/$TargetOrganization/$encodedTargetProject/_apis/release/definitions?api-version=7.1"
            },
            @{
                Name = 'Task groups'
                SourceUri = "https://dev.azure.com/$SourceOrganization/$encodedSourceProject/_apis/distributedtask/taskgroups?api-version=7.1-preview.1"
                TargetUri = "https://dev.azure.com/$TargetOrganization/$encodedTargetProject/_apis/distributedtask/taskgroups?api-version=7.1-preview.1"
            },
            @{
                Name = 'Variable groups'
                SourceUri = "https://dev.azure.com/$SourceOrganization/$encodedSourceProject/_apis/distributedtask/variablegroups?api-version=7.1-preview.2"
                TargetUri = "https://dev.azure.com/$TargetOrganization/$encodedTargetProject/_apis/distributedtask/variablegroups?api-version=7.1-preview.2"
            },
            @{
                Name = 'Service connections'
                SourceUri = "https://dev.azure.com/$SourceOrganization/$encodedSourceProject/_apis/serviceendpoint/endpoints?api-version=7.1-preview.4"
                TargetUri = "https://dev.azure.com/$TargetOrganization/$encodedTargetProject/_apis/serviceendpoint/endpoints?api-version=7.1-preview.4"
            }
        )
        foreach ($resourceCheck in $resourceChecks) {
            try {
                $sourceResourceNames = Get-ResourceNames -Uri $resourceCheck.SourceUri -Headers $sourceHeaders
                $targetResourceNames = Get-ResourceNames -Uri $resourceCheck.TargetUri -Headers $targetHeaders
                $resourceDiff = Compare-NameSets -Expected $sourceResourceNames -Actual $targetResourceNames
                Add-Check -Status (Get-SetDifferenceStatus -Difference $resourceDiff) -Category $resourceCheck.Name -Project $projectName -Details (Format-SetDifference -Missing $resourceDiff.Missing -Extra $resourceDiff.Extra)
            }
            catch {
                Add-Check -Status Fail -Category $resourceCheck.Name -Project $projectName -Details $_.Exception.Message
            }
        }

        try {
            $sourcePlans = Get-TestPlans -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetPlans = Get-TestPlans -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            $planDiff = Compare-NameSets -Expected @($sourcePlans | ForEach-Object { $_.name }) -Actual @($targetPlans | ForEach-Object { $_.name })
            Add-Check -Status (Get-SetDifferenceStatus -Difference $planDiff) -Category 'Test plans' -Project $projectName -Details (Format-SetDifference -Missing $planDiff.Missing -Extra $planDiff.Extra)

            foreach ($sourcePlan in $sourcePlans) {
                $targetPlan = @($targetPlans | Where-Object { $_.name -eq $sourcePlan.name }) | Select-Object -First 1
                if (-not $targetPlan) {
                    continue
                }
                $sourceSuites = Get-TestSuitePaths -Organization $SourceOrganization -Project $sourceProject -Plan $sourcePlan -Headers $sourceHeaders
                $targetSuites = Get-TestSuitePaths -Organization $TargetOrganization -Project $targetProject -Plan $targetPlan -Headers $targetHeaders
                $suiteDiff = Compare-NameSets -Expected $sourceSuites -Actual $targetSuites
                Add-Check -Status (Get-SetDifferenceStatus -Difference $suiteDiff) -Category 'Test suites' -Project $projectName -Resource $sourcePlan.name -Details (Format-SetDifference -Missing $suiteDiff.Missing -Extra $suiteDiff.Extra)
            }
        }
        catch {
            Add-Check -Status Fail -Category 'Test plans and suites' -Project $projectName -Details $_.Exception.Message
        }

        try {
            $sourceQueryPaths = Get-QueryPaths -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetQueryPaths = Get-QueryPaths -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            $queryDiff = Compare-NameSets -Expected $sourceQueryPaths -Actual $targetQueryPaths
            Add-Check -Status (Get-SetDifferenceStatus -Difference $queryDiff) -Category 'Shared queries' -Project $projectName -Details (Format-SetDifference -Missing $queryDiff.Missing -Extra $queryDiff.Extra)
        }
        catch {
            Add-Check -Status Fail -Category 'Shared queries' -Project $projectName -Details $_.Exception.Message
        }

        try {
            $sourceTeams = Get-ProjectTeams -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
            $targetTeams = Get-ProjectTeams -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
            foreach ($sourceTeam in $sourceTeams) {
                $targetTeam = @($targetTeams | Where-Object { $_.name -eq $sourceTeam.name }) | Select-Object -First 1
                if (-not $targetTeam) { continue }
                $sourceDashboards = Get-DashboardNames -Organization $SourceOrganization -Project $sourceProject -Team $sourceTeam -Headers $sourceHeaders
                $targetDashboards = Get-DashboardNames -Organization $TargetOrganization -Project $targetProject -Team $targetTeam -Headers $targetHeaders
                $dashboardDiff = Compare-NameSets -Expected $sourceDashboards -Actual $targetDashboards
                Add-Check -Status (Get-SetDifferenceStatus -Difference $dashboardDiff) -Category 'Dashboards' -Project $projectName -Resource $sourceTeam.name -Details (Format-SetDifference -Missing $dashboardDiff.Missing -Extra $dashboardDiff.Extra)
            }
        }
        catch {
            Add-Check -Status Warning -Category 'Dashboards' -Project $projectName -Details "Dashboard inventory could not be fully compared: $($_.Exception.Message)"
        }

        Add-Check -Status Manual -Category 'Permissions and identities' -Project $projectName -Details 'Memberships, ACLs, security descriptors, and user identity mappings require manual review; organization identities differ.'
        Add-Check -Status Manual -Category 'Secrets and runtime history' -Project $projectName -Details 'Secret variable values, service connection credentials, pipeline run history, and test run/result history cannot be verified or fully copied by these inventory checks.'
        Add-Check -Status Manual -Category 'Uncovered resources' -Project $projectName -Details 'Pull requests, branch policies, dashboards widget settings, wikis, and artifact feeds require separate checks; they are not proven by name/count parity.'

        $workItemTypesForCounts = @()
        if ($sourceProcess) {
            try {
                $workItemTypesForCounts = Get-WorkItemTypes -Organization $SourceOrganization -ProcessId $sourceProcess.typeId -Headers $sourceHeaders
            }
            catch {
                Add-Check -Status Fail -Category 'Work item counts' -Project $projectName -Details $_.Exception.Message
            }
        }
        $excludedTypes = @('Test Plan', 'Test Suite', 'Shared Steps', 'Shared Parameter', 'Feedback Request', 'Feedback Response', 'Code Review Request', 'Code Review Response')
        foreach ($sourceType in @($workItemTypesForCounts | Where-Object { $_.name -notin $excludedTypes })) {
            $targetTypeName = if ($workItemTypeMap.ContainsKey($sourceType.name)) { $workItemTypeMap[$sourceType.name] } else { $sourceType.name }
            try {
                $sourceCount = Get-WiqlCount -Organization $SourceOrganization -ProjectName $sourceProject.name -WorkItemType $sourceType.name -Headers $sourceHeaders
                $targetCount = Get-WiqlCount -Organization $TargetOrganization -ProjectName $targetProject.name -WorkItemType $targetTypeName -Headers $targetHeaders -RequireReflectedId
                $countStatus = if ($sourceCount -eq $targetCount) { 'Pass' } else { 'Fail' }
                Add-Check -Status $countStatus -Category 'Migrated work items' -Project $projectName -Resource $sourceType.name -Details "Source=$sourceCount; target with reflected ID=$targetCount."
            }
            catch {
                Add-Check -Status Fail -Category 'Migrated work items' -Project $projectName -Resource $sourceType.name -Details $_.Exception.Message
            }
        }
    }

    if (-not $ReportPath) {
        $ReportPath = Join-Path $PSScriptRoot ("verification-report-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    }
    if (-not $MarkdownReportPath) {
        $MarkdownReportPath = [System.IO.Path]::ChangeExtension($ReportPath, '.md')
    }
    $summary = [pscustomobject]@{
        SourceOrganization = $SourceOrganization
        TargetOrganization = $TargetOrganization
        GeneratedAt        = (Get-Date).ToString('o')
        Passed             = @($checks | Where-Object Status -eq 'Pass').Count
        Warnings           = @($checks | Where-Object Status -eq 'Warning').Count
        Failed             = @($checks | Where-Object Status -eq 'Fail').Count
        ManualReview       = @($checks | Where-Object Status -eq 'Manual').Count
        Inconclusive       = @($checks | Where-Object Status -eq 'Inconclusive').Count
        Overall            = if (@($checks | Where-Object Status -eq 'Fail').Count -gt 0) { 'FAIL' } elseif (@($checks | Where-Object Status -eq 'Inconclusive').Count -gt 0) { 'INCONCLUSIVE' } elseif (@($checks | Where-Object Status -in @('Warning', 'Manual')).Count -gt 0) { 'REVIEW' } else { 'PASS' }
    }
    [pscustomobject]@{
        Summary = $summary
        Checks  = @($checks)
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $ReportPath -Encoding UTF8

    $overallStatus = switch ($summary.Overall) {
        'PASS' { 'Pass' }
        'FAIL' { 'Fail' }
        'INCONCLUSIVE' { 'Inconclusive' }
        default { 'Warning' }
    }
    $overallDisplay = Get-CheckDisplay -Status $overallStatus
    $markdown = [System.Collections.Generic.List[string]]::new()
    $markdown.Add("# Azure DevOps Migration Verification Report")
    $markdown.Add('')
    $markdown.Add("- **Source organization:** $(ConvertTo-MarkdownCell $SourceOrganization)")
    $markdown.Add("- **Target organization:** $(ConvertTo-MarkdownCell $TargetOrganization)")
    $markdown.Add("- **Generated at:** $($summary.GeneratedAt)")
    $markdown.Add("- **Overall result:** $($overallDisplay.Icon) **$($summary.Overall)**")
    $markdown.Add('')
    $markdown.Add('## Summary')
    $markdown.Add('')
    $markdown.Add('| Status | Count |')
    $markdown.Add('|---|---:|')
    $markdown.Add("| 🟢 Pass | $($summary.Passed) |")
    $markdown.Add("| 🟠 Warning | $($summary.Warnings) |")
    $markdown.Add("| 🔴 Fail | $($summary.Failed) |")
    $markdown.Add("| 🟡 Manual | $($summary.ManualReview) |")
    $markdown.Add("| 🔵 Inconclusive | $($summary.Inconclusive) |")
    $markdown.Add('')
    $markdown.Add('## How to Read the Results')
    $markdown.Add('')
    $markdown.Add('- 🟢 **PASS:** No discrepancies were detected by the automated checks.')
    $markdown.Add('- 🟠 **REVIEW:** No checks failed, but warnings or manual checks still require review.')
    $markdown.Add('- 🔴 **FAIL:** At least one check failed. Review the discrepancy before approving the migration; a failed check does not necessarily mean data was lost.')
    $markdown.Add('- 🟡 **Manual:** The script cannot verify this item. Manual review is required.')
    $markdown.Add('- 🔵 **INCONCLUSIVE:** At least one check could not be completed. Resolve the reported API, access, or query issue and rerun verification before drawing a conclusion.')
    $markdown.Add('')
    $markdown.Add('## Check Details')
    $markdown.Add('')
    $markdown.Add('| Status | Severity | Category | Project | Resource | Details |')
    $markdown.Add('|---|---|---|---|---|---|')
    foreach ($check in $checks) {
        $display = Get-CheckDisplay -Status $check.Status -Category $check.Category
        $markdown.Add("| $($display.Icon) $($display.Label) | $($display.Severity) | $(ConvertTo-MarkdownCell $check.Category) | $(ConvertTo-MarkdownCell $check.Project) | $(ConvertTo-MarkdownCell $check.Resource) | $(ConvertTo-MarkdownCell $check.Details) |")
    }
    $markdown.Add('')
    $markdown.Add('> **Limitation:** This report primarily compares inventories and counts. It does not prove that every field, revision, permission, secret, or configuration is identical.')
    $markdown | Set-Content -LiteralPath $MarkdownReportPath -Encoding UTF8

    Write-Host "`nOverall: $($summary.Overall) | Pass=$($summary.Passed) Warning=$($summary.Warnings) Fail=$($summary.Failed) Inconclusive=$($summary.Inconclusive) Manual=$($summary.ManualReview)"
    Write-Host "JSON report: $ReportPath"
    Write-Host "Markdown report: $MarkdownReportPath"
}
finally {
    [Environment]::SetEnvironmentVariable($SourcePatEnvironmentVariable, $originalSourcePat, 'Process')
    [Environment]::SetEnvironmentVariable($TargetPatEnvironmentVariable, $originalTargetPat, 'Process')
    $sourcePat = $null
    $targetPat = $null
    $sourceHeaders = $null
    $targetHeaders = $null
}

[CmdletBinding()]
param(
    [string]$SourceOrganization = 'gillesgazdemo',
    [string]$TargetOrganization = 'migrateSample',
    [string]$ConfigurationPath = (Join-Path $PSScriptRoot 'configuration.json'),
    [string]$MigrationToolPath,
    [switch]$UseAzureCliAuthentication,
    [switch]$PrepareProcesses,
    [switch]$Migrate
)

$ErrorActionPreference = 'Stop'
$apiVersion = '7.1'
$reflectedField = 'Custom.ReflectedWorkItemId'
$sourcePatVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken'
$targetPatVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken'
$originalSourcePat = [Environment]::GetEnvironmentVariable($sourcePatVariable, 'Process')
$originalTargetPat = [Environment]::GetEnvironmentVariable($targetPatVariable, 'Process')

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
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH')][string]$Method,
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

            if ($Method -eq 'GET' -and $statusCode -in @(429, 500, 502, 503, 504) -and $attempt -lt 4) {
                $delay = [Math]::Min(30, [Math]::Pow(2, $attempt + 1))
                Write-Warning "Azure DevOps GET returned HTTP $statusCode. Retrying in $delay seconds."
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

function Get-OrganizationProjects {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $uri = "https://dev.azure.com/$Organization/_apis/projects?stateFilter=wellFormed&%24top=1000&api-version=$apiVersion"
    $projects = (Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers).value
    if (@($projects).Count -ge 1000) {
        throw "The project list for '$Organization' reached the 1000-project limit. Add pagination before running an organization-wide migration."
    }
    return @($projects)
}

function Get-ProjectDetails {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][object]$Project,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $uri = "https://dev.azure.com/$Organization/_apis/projects/$($Project.id)?includeCapabilities=true&api-version=$apiVersion"
    return Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers
}

function Get-OrganizationProcesses {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $uri = "https://dev.azure.com/$Organization/_apis/work/processes?api-version=$apiVersion"
    return @((Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers).value)
}

function Get-ProcessWorkItemTypes {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][string]$ProcessId,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $uri = "https://dev.azure.com/$Organization/_apis/work/processes/$ProcessId/workitemtypes?api-version=$apiVersion"
    return @((Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers).value)
}

function Get-WorkItemTypeFields {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][string]$ProcessId,
        [Parameter(Mandatory)][string]$WorkItemTypeReferenceName,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $encodedType = [Uri]::EscapeDataString($WorkItemTypeReferenceName)
    $uri = "https://dev.azure.com/$Organization/_apis/work/processes/$ProcessId/workitemtypes/$encodedType/fields?api-version=$apiVersion"
    return @((Invoke-AdoApi -Method GET -Uri $uri -Headers $Headers).value)
}

function Get-DesiredTargetProcess {
    param(
        [Parameter(Mandatory)][object]$SourceProcess,
        [Parameter(Mandatory)][object[]]$TargetProcesses,
        [switch]$AllowSystemProcess
    )

    $zeroId = '00000000-0000-0000-0000-000000000000'
    $isInherited = $SourceProcess.parentProcessTypeId -and $SourceProcess.parentProcessTypeId -ne $zeroId

    if ($isInherited) {
        $candidate = @($TargetProcesses | Where-Object { $_.name -eq $SourceProcess.name }) | Select-Object -First 1
        if (-not $candidate) {
            throw "Target process '$($SourceProcess.name)' is missing. Recreate its source customizations before migrating."
        }
        if ($candidate.parentProcessTypeId -ne $SourceProcess.parentProcessTypeId) {
            throw "Target process '$($candidate.name)' does not inherit from the same base as the source process."
        }
        return $candidate
    }

    $migrationName = "Migration-$($SourceProcess.name)"
    $candidate = @($TargetProcesses | Where-Object { $_.name -eq $migrationName }) | Select-Object -First 1
    if ($candidate) {
        if ($candidate.parentProcessTypeId -ne $SourceProcess.typeId) {
            throw "Target process '$migrationName' exists but has the wrong parent process."
        }
        return $candidate
    }

    if ($AllowSystemProcess) {
        return [pscustomobject]@{
            name                = $migrationName
            typeId              = $null
            parentProcessTypeId = $SourceProcess.typeId
            planned             = $true
        }
    }

    return $null
}

function Ensure-ProcessField {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][object]$Process,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $types = Get-ProcessWorkItemTypes -Organization $Organization -ProcessId $Process.typeId -Headers $Headers
    foreach ($workItemType in $types) {
        $fields = Get-WorkItemTypeFields -Organization $Organization -ProcessId $Process.typeId -WorkItemTypeReferenceName $workItemType.referenceName -Headers $Headers
        if (@($fields | Where-Object { $_.referenceName -eq $reflectedField }).Count -gt 0) {
            continue
        }

        $referenceName = $workItemType.referenceName
        if ($referenceName.StartsWith('Microsoft.VSTS.WorkItemTypes.', [StringComparison]::OrdinalIgnoreCase)) {
            $workItemTypeName = $workItemType.name
            $encodedType = [Uri]::EscapeDataString($referenceName)
            $typeUri = "https://dev.azure.com/$Organization/_apis/work/processes/$($Process.typeId)/workitemtypes/${encodedType}?api-version=$apiVersion"
            $typeBody = @{
                description = $workItemType.description
                color       = $workItemType.color
                icon        = $workItemType.icon
                isDisabled  = $workItemType.isDisabled
            } | ConvertTo-Json -Depth 5

            Invoke-AdoApi -Method PATCH -Uri $typeUri -Headers $Headers -Body $typeBody | Out-Null
            $types = Get-ProcessWorkItemTypes -Organization $Organization -ProcessId $Process.typeId -Headers $Headers
            $workItemType = @($types | Where-Object { $_.name -eq $workItemTypeName }) | Select-Object -First 1
            if (-not $workItemType -or $workItemType.referenceName.StartsWith('Microsoft.VSTS.WorkItemTypes.', [StringComparison]::OrdinalIgnoreCase)) {
                throw "Could not create an inherited customization for '$($Process.name)' work item type '$workItemTypeName'."
            }
            $referenceName = $workItemType.referenceName
        }

        $encodedType = [Uri]::EscapeDataString($referenceName)
        $fieldUri = "https://dev.azure.com/$Organization/_apis/work/processes/$($Process.typeId)/workitemtypes/$encodedType/fields?api-version=$apiVersion"
        $fieldBody = @{
            referenceName = $reflectedField
            defaultValue  = ''
            required      = $false
            readOnly      = $false
        } | ConvertTo-Json -Depth 5
        Invoke-AdoApi -Method POST -Uri $fieldUri -Headers $Headers -Body $fieldBody | Out-Null

        $verifiedFields = Get-WorkItemTypeFields -Organization $Organization -ProcessId $Process.typeId -WorkItemTypeReferenceName $referenceName -Headers $Headers
        if (@($verifiedFields | Where-Object { $_.referenceName -eq $reflectedField }).Count -eq 0) {
            throw "Field '$reflectedField' could not be verified on '$($Process.name)/$($workItemType.name)'."
        }
        Write-Host "Added $reflectedField to $($Process.name) / $($workItemType.name)."
    }
}

function Test-ProcessField {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][object]$Process,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $missing = @()
    $types = Get-ProcessWorkItemTypes -Organization $Organization -ProcessId $Process.typeId -Headers $Headers
    foreach ($workItemType in $types) {
        $fields = Get-WorkItemTypeFields -Organization $Organization -ProcessId $Process.typeId -WorkItemTypeReferenceName $workItemType.referenceName -Headers $Headers
        if (@($fields | Where-Object { $_.referenceName -eq $reflectedField }).Count -eq 0) {
            $missing += $workItemType.name
        }
    }
    return $missing
}

function Set-ProjectProcess {
    param(
        [Parameter(Mandatory)][string]$Organization,
        [Parameter(Mandatory)][object]$Plan,
        [Parameter(Mandatory)][hashtable]$Headers
    )

    $projectPath = [Uri]::EscapeDataString($Plan.TargetProject.name)
    $switchUri = "https://dev.azure.com/$Organization/$projectPath/_apis/wit/projectprocessmigration?api-version=$apiVersion"
    $switchBody = @{ typeId = $Plan.TargetProcess.typeId } | ConvertTo-Json -Depth 5
    Invoke-AdoApi -Method POST -Uri $switchUri -Headers $Headers -Body $switchBody | Out-Null
    Write-Host "Switched destination project '$($Plan.TargetProject.name)' to '$($Plan.TargetProcess.name)'."
}

try {
    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Configuration file not found: $ConfigurationPath"
    }

    if ($UseAzureCliAuthentication -and $Migrate) {
        throw 'Azure CLI authentication is supported for inventory and process preparation only. Use source and target PATs with -Migrate.'
    }

    if ($UseAzureCliAuthentication) {
        $sourcePat = Get-AzureDevOpsCliToken
        $targetPat = $sourcePat
        $sourceHeaders = New-AdoHeaders -Pat $sourcePat -UseBearer
        $targetHeaders = New-AdoHeaders -Pat $targetPat -UseBearer
    }
    else {
        $sourcePat = Get-Pat -VariableName $sourcePatVariable -Prompt "PAT SOURCE pour '$SourceOrganization' (lecture des work items)"
        $targetPat = Get-Pat -VariableName $targetPatVariable -Prompt "PAT DESTINATION pour '$TargetOrganization' (lecture/ecriture work items et processus)"
        $sourceHeaders = New-AdoHeaders -Pat $sourcePat
        $targetHeaders = New-AdoHeaders -Pat $targetPat
    }

    $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
    $sourceEndpoint = $configuration.MigrationTools.Endpoints.Source
    $targetEndpoint = $configuration.MigrationTools.Endpoints.Target
    if (-not $sourceEndpoint -or -not $targetEndpoint) {
        throw 'The configuration must contain MigrationTools.Endpoints.Source and Target.'
    }

    $sourceProjects = Get-OrganizationProjects -Organization $SourceOrganization -Headers $sourceHeaders
    $targetProjects = Get-OrganizationProjects -Organization $TargetOrganization -Headers $targetHeaders
    if ($sourceProjects.Count -eq 0) {
        throw "No active projects were found in '$SourceOrganization'."
    }

    $sourceProcesses = Get-OrganizationProcesses -Organization $SourceOrganization -Headers $sourceHeaders
    $targetProcesses = Get-OrganizationProcesses -Organization $TargetOrganization -Headers $targetHeaders
    $plans = @()

    foreach ($sourceProject in $sourceProjects) {
        $targetProject = @($targetProjects | Where-Object { $_.name -eq $sourceProject.name }) | Select-Object -First 1
        if (-not $targetProject) {
            throw "Destination project '$($sourceProject.name)' is missing. No migration was started."
        }

        $sourceDetails = Get-ProjectDetails -Organization $SourceOrganization -Project $sourceProject -Headers $sourceHeaders
        $targetDetails = Get-ProjectDetails -Organization $TargetOrganization -Project $targetProject -Headers $targetHeaders
        $sourceProcessId = $sourceDetails.capabilities.processTemplate.templateTypeId
        $targetProcessId = $targetDetails.capabilities.processTemplate.templateTypeId
        $sourceProcess = @($sourceProcesses | Where-Object { $_.typeId -eq $sourceProcessId }) | Select-Object -First 1
        if (-not $sourceProcess) {
            throw "Could not resolve the source process for project '$($sourceProject.name)'."
        }

        $allowSystem = -not ($PrepareProcesses -or $Migrate)
        $targetProcess = Get-DesiredTargetProcess -SourceProcess $sourceProcess -TargetProcesses $targetProcesses -AllowSystemProcess:$allowSystem
        $plans += [pscustomobject]@{
            SourceProject      = $sourceProject
            TargetProject      = $targetProject
            SourceProcess      = $sourceProcess
            TargetProcess      = $targetProcess
            CurrentTargetId    = $targetProcessId
        }
    }

    if ($PrepareProcesses) {
        foreach ($plan in $plans) {
            $sourceProcess = $plan.SourceProcess
            $isSystemProcess = -not $sourceProcess.parentProcessTypeId -or $sourceProcess.parentProcessTypeId -eq '00000000-0000-0000-0000-000000000000'
            if (-not $isSystemProcess) {
                continue
            }

            $migrationName = "Migration-$($sourceProcess.name)"
            $migrationProcess = @($targetProcesses | Where-Object { $_.name -eq $migrationName }) | Select-Object -First 1
            if (-not $migrationProcess) {
                $createBody = @{
                    name                = $migrationName
                    parentProcessTypeId = $sourceProcess.typeId
                    description         = "Inherited $($sourceProcess.name) process for work item migration."
                } | ConvertTo-Json -Depth 5
                $createUri = "https://dev.azure.com/$TargetOrganization/_apis/work/processes?api-version=$apiVersion"
                $migrationProcess = Invoke-AdoApi -Method POST -Uri $createUri -Headers $targetHeaders -Body $createBody
                $targetProcesses += $migrationProcess
                Write-Host "Created destination process '$migrationName'."
            }
            elseif ($migrationProcess.parentProcessTypeId -ne $sourceProcess.typeId) {
                throw "Destination process '$migrationName' exists but has the wrong parent process."
            }

            $plan.TargetProcess = $migrationProcess
        }

        $field = Invoke-AdoApi -Method GET -Uri "https://dev.azure.com/$TargetOrganization/_apis/wit/fields?api-version=$apiVersion" -Headers $targetHeaders
        if (@($field.value | Where-Object { $_.referenceName -eq $reflectedField }).Count -eq 0) {
            throw "Destination organization '$TargetOrganization' does not contain '$reflectedField'. Create the global field before continuing."
        }

        $zeroId = '00000000-0000-0000-0000-000000000000'
        $seedPlans = @(
            $plans |
                Where-Object {
                    $isSystemProcess = -not $_.SourceProcess.parentProcessTypeId -or $_.SourceProcess.parentProcessTypeId -eq $zeroId
                    $isSystemProcess -and $_.CurrentTargetId -ne $_.TargetProcess.typeId
                } |
                Group-Object { $_.TargetProcess.typeId } |
                ForEach-Object { $_.Group | Select-Object -First 1 }
        )
        $seedProjectIds = @{}
        $switchedSeedPlans = @()
        try {
            foreach ($plan in $seedPlans) {
                Set-ProjectProcess -Organization $TargetOrganization -Plan $plan -Headers $targetHeaders
                $switchedSeedPlans += $plan
                $seedProjectIds[[string]$plan.TargetProject.id] = $true
            }

            $uniqueProcesses = @($plans | ForEach-Object { $_.TargetProcess } | Sort-Object -Property typeId -Unique)
            foreach ($process in $uniqueProcesses) {
                Ensure-ProcessField -Organization $TargetOrganization -Process $process -Headers $targetHeaders
            }
        }
        catch {
            $preparationError = $_
            $rollbackFailures = @()
            for ($index = $switchedSeedPlans.Count - 1; $index -ge 0; $index--) {
                $plan = $switchedSeedPlans[$index]
                $originalProcess = @($targetProcesses | Where-Object { $_.typeId -eq $plan.CurrentTargetId }) | Select-Object -First 1
                if (-not $originalProcess) {
                    $rollbackFailures += "Could not resolve the original process for '$($plan.TargetProject.name)'."
                    continue
                }

                $rollbackPlan = [pscustomobject]@{
                    TargetProject = $plan.TargetProject
                    TargetProcess = $originalProcess
                }
                try {
                    Set-ProjectProcess -Organization $TargetOrganization -Plan $rollbackPlan -Headers $targetHeaders
                }
                catch {
                    $rollbackFailures += "$($plan.TargetProject.name): $($_.Exception.Message)"
                }
            }

            if ($rollbackFailures.Count -gt 0) {
                throw "Process preparation failed: $($preparationError.Exception.Message) Rollback also failed: $($rollbackFailures -join '; ')"
            }

            throw $preparationError
        }

        foreach ($plan in $plans) {
            if ($seedProjectIds.ContainsKey([string]$plan.TargetProject.id) -or $plan.CurrentTargetId -eq $plan.TargetProcess.typeId) {
                continue
            }

            Set-ProjectProcess -Organization $TargetOrganization -Plan $plan -Headers $targetHeaders
        }
    }

    if ($Migrate) {
        if (-not $MigrationToolPath) {
            $migrationCommand = Get-Command devopsmigration.exe -ErrorAction SilentlyContinue
            if (-not $migrationCommand) {
                throw 'devopsmigration.exe was not found in PATH. Supply -MigrationToolPath.'
            }
            $MigrationToolPath = $migrationCommand.Source
        }
        elseif (-not (Test-Path -LiteralPath $MigrationToolPath -PathType Leaf)) {
            throw "Migration tool not found: $MigrationToolPath"
        }

        foreach ($plan in $plans) {
            if (-not $plan.TargetProcess) {
                throw "No prepared destination process was found for '$($plan.SourceProject.name)'. Run with -PrepareProcesses first."
            }

            $missingTypes = Test-ProcessField -Organization $TargetOrganization -Process $plan.TargetProcess -Headers $targetHeaders
            if ($missingTypes.Count -gt 0) {
                throw "Destination process '$($plan.TargetProcess.name)' is missing '$reflectedField' on: $($missingTypes -join ', '). Run with -PrepareProcesses first."
            }

            $targetDetails = Get-ProjectDetails -Organization $TargetOrganization -Project $plan.TargetProject -Headers $targetHeaders
            if ($targetDetails.capabilities.processTemplate.templateTypeId -ne $plan.TargetProcess.typeId) {
                throw "Destination project '$($plan.TargetProject.name)' is not using the prepared process '$($plan.TargetProcess.name)'. Run with -PrepareProcesses first."
            }
        }

        $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
        $runDirectory = Join-Path (Split-Path $PSScriptRoot -Parent) "migration-logs\organization-$runId"
        New-Item -ItemType Directory -Path $runDirectory -Force | Out-Null
        $failures = @()

        foreach ($plan in $plans) {
            $configuration.MigrationTools.Endpoints.Source.Collection = "https://dev.azure.com/$SourceOrganization/"
            $configuration.MigrationTools.Endpoints.Source.Project = $plan.SourceProject.name
            $configuration.MigrationTools.Endpoints.Target.Collection = "https://dev.azure.com/$TargetOrganization/"
            $configuration.MigrationTools.Endpoints.Target.Project = $plan.TargetProject.name
            $configuration.MigrationTools.Endpoints.Target.ReflectedWorkItemIdField = $reflectedField

            $projectSlug = $plan.SourceProject.name -replace '[^A-Za-z0-9._-]', '_'
            $projectConfig = Join-Path $runDirectory "$projectSlug.configuration.json"
            $projectLog = Join-Path $runDirectory "$projectSlug.console.log"
            $configuration | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $projectConfig -Encoding UTF8

            Write-Host "Migrating project '$($plan.SourceProject.name)' from '$SourceOrganization' to '$TargetOrganization'..."
            & $MigrationToolPath execute --config $projectConfig *>&1 | Tee-Object -FilePath $projectLog
            $exitCode = $LASTEXITCODE
            if ($exitCode -ne 0) {
                $failures += [pscustomobject]@{
                    Project  = $plan.SourceProject.name
                    ExitCode = $exitCode
                    Log      = $projectLog
                }
                Write-Warning "Migration failed for '$($plan.SourceProject.name)' (exit code $exitCode). Continuing with the next project."
            }
        }

        if ($failures.Count -gt 0) {
            $failureSummary = $failures | ForEach-Object { "$($_.Project) (exit $($_.ExitCode)): $($_.Log)" }
            throw "Migration finished with $($failures.Count) failed project(s): $($failureSummary -join '; ')"
        }

        Write-Host "All $($plans.Count) project migrations completed. Logs and per-project configurations: $runDirectory"
    }
    else {
        $plans | ForEach-Object {
            $targetProcessName = if ($_.TargetProcess) { $_.TargetProcess.name } else { 'not prepared' }
            [pscustomobject]@{
                Project         = $_.SourceProject.name
                SourceProcess   = $_.SourceProcess.name
                TargetProcess   = $targetProcessName
                ProcessSwitch   = ($_.TargetProcess -and $_.CurrentTargetId -ne $_.TargetProcess.typeId)
            }
        } | Format-Table -AutoSize

        if (-not $PrepareProcesses) {
            Write-Host 'Read-only plan only. Use -PrepareProcesses to prepare target processes; add -Migrate to run actual work item migrations.'
        }
        elseif (-not $Migrate) {
            Write-Host 'Process preparation complete. Use -Migrate after reviewing the destination process changes.'
        }
    }
}
finally {
    [Environment]::SetEnvironmentVariable($sourcePatVariable, $originalSourcePat, 'Process')
    [Environment]::SetEnvironmentVariable($targetPatVariable, $originalTargetPat, 'Process')
    $sourcePat = $null
    $targetPat = $null
    $sourceHeaders = $null
    $targetHeaders = $null
}

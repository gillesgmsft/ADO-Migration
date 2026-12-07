[CmdletBinding()]
param(
    [string]$Organization = 'migrateSample',
    [string]$Project = 'test',
    [string]$ProcessName = 'Basic-WorkItemMigration',
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$organizationUrl = "https://dev.azure.com/$Organization"
$apiVersion = '7.1'
$fieldReferenceName = 'Custom.ReflectedWorkItemId'
$requiredTypes = @('Epic', 'Issue', 'Task', 'Test Case', 'Test Plan', 'Test Suite')

$securePat = Read-Host "PAT DESTINATION pour l'organisation '$Organization' (Work Items read/write et droits de creation/modification de processus)" -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($securePat)
try {
    $plainPat = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
}
finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    $securePat.Dispose()
}

$basicAuth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$plainPat"))
$headers = @{
    Authorization  = "Basic $basicAuth"
    'Content-Type' = 'application/json'
}
$plainPat = $null
$basicAuth = $null

function Invoke-AdoApi {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [object]$Body
    )

    try {
        if ($PSBoundParameters.ContainsKey('Body')) {
            return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -Body $Body -ErrorAction Stop
        }

        return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ErrorAction Stop
    }
    catch {
        $statusCode = $null
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }

        $details = $_.ErrorDetails.Message
        if ([string]::IsNullOrWhiteSpace($details)) {
            $details = $_.Exception.Message
        }

        throw "Azure DevOps API request failed ($Method $Uri, HTTP $statusCode): $details"
    }
}

function Get-ProcessWorkItemTypes {
    param([Parameter(Mandatory)][string]$ProcessId)

    $uri = "$organizationUrl/_apis/work/processes/$ProcessId/workItemTypes?api-version=$apiVersion"
    return (Invoke-AdoApi -Method GET -Uri $uri).value
}

function Get-WorkItemTypeFields {
    param(
        [Parameter(Mandatory)][string]$ProcessId,
        [Parameter(Mandatory)][string]$WorkItemTypeReferenceName
    )

    $encodedType = [Uri]::EscapeDataString($WorkItemTypeReferenceName)
    $uri = "$organizationUrl/_apis/work/processes/$ProcessId/workItemTypes/$encodedType/fields?api-version=$apiVersion"
    return (Invoke-AdoApi -Method GET -Uri $uri).value
}

try {
    $processes = (Invoke-AdoApi -Method GET -Uri "$organizationUrl/_apis/work/processes?api-version=$apiVersion").value
    $basicProcess = @($processes | Where-Object { $_.name -eq 'Basic' }) | Select-Object -First 1
    if (-not $basicProcess) {
        throw "Could not find the Basic system process in organization '$Organization'."
    }

    $projectPath = [Uri]::EscapeDataString($Project)
    $projectUri = "$organizationUrl/_apis/projects/${projectPath}?includeCapabilities=true&api-version=$apiVersion"
    $projectInfo = Invoke-AdoApi -Method GET -Uri $projectUri
    $projectProcessId = $projectInfo.capabilities.processTemplate.templateTypeId
    if (-not $projectProcessId) {
        throw "Could not determine the current process for project '$Project'."
    }

    $inheritedProcess = @($processes | Where-Object { $_.name -eq $ProcessName }) | Select-Object -First 1
    if ($inheritedProcess -and $inheritedProcess.parentProcessTypeId -ne $basicProcess.typeId) {
        throw "A process named '$ProcessName' exists, but it is not inherited from Basic. Choose another -ProcessName."
    }

    $alreadyUsingTargetProcess = $inheritedProcess -and $projectProcessId -eq $inheritedProcess.typeId
    if (-not $alreadyUsingTargetProcess -and $projectProcessId -ne $basicProcess.typeId) {
        throw "Project '$Project' is not using Basic and is not already using '$ProcessName'. No changes made."
    }

    $inspectionProcessId = if ($inheritedProcess) { $inheritedProcess.typeId } else { $basicProcess.typeId }
    $workItemTypes = Get-ProcessWorkItemTypes -ProcessId $inspectionProcessId
    $availableNames = @($workItemTypes | ForEach-Object { $_.name })
    $missingTypes = @($requiredTypes | Where-Object { $_ -notin $availableNames })
    if ($missingTypes.Count -gt 0) {
        throw "The Basic process does not expose these migration work item types: $($missingTypes -join ', '). No changes made. Review the process/type mapping before continuing."
    }

    Write-Host "Organization: $organizationUrl"
    Write-Host "Project:      $Project"
    Write-Host "Process:      $(if ($inheritedProcess) { $ProcessName } else { 'Basic (system)' })"
    Write-Host "Field:        $fieldReferenceName (string, optional)"
    Write-Host "Types:        $($requiredTypes -join ', ')"

    if (-not $Apply) {
        Write-Host 'Read-only preflight complete. Re-run with -Apply to create/configure the inherited process and optionally switch the project.'
        return
    }

    $confirmation = Read-Host "This will create/configure '$ProcessName' and add the field. Type CREATE to continue"
    if ($confirmation -cne 'CREATE') {
        Write-Host 'Cancelled; no changes made.'
        return
    }

    if (-not $inheritedProcess) {
        $createBody = @{
            name                = $ProcessName
            parentProcessTypeId = $basicProcess.typeId
            description         = "Basic process for work item migration to $Project"
        } | ConvertTo-Json -Depth 5

        $inheritedProcess = Invoke-AdoApi -Method POST `
            -Uri "$organizationUrl/_apis/work/processes?api-version=$apiVersion" `
            -Body $createBody
        Write-Host "Created inherited process '$ProcessName' ($($inheritedProcess.typeId))."
    }

    $workItemTypes = Get-ProcessWorkItemTypes -ProcessId $inheritedProcess.typeId
    $missingTypes = @($requiredTypes | Where-Object { $_ -notin @($workItemTypes | ForEach-Object { $_.name }) })
    if ($missingTypes.Count -gt 0) {
        throw "The inherited process is missing required types: $($missingTypes -join ', '). The project was not switched."
    }

    foreach ($typeName in $requiredTypes) {
        $workItemType = @($workItemTypes | Where-Object { $_.name -eq $typeName }) | Select-Object -First 1
        $fields = Get-WorkItemTypeFields -ProcessId $inheritedProcess.typeId -WorkItemTypeReferenceName $workItemType.referenceName
        if (@($fields | Where-Object { $_.referenceName -eq $fieldReferenceName }).Count -gt 0) {
            Write-Host "Field already exists on '$typeName'."
            continue
        }

        $fieldBody = @{
            referenceName = $fieldReferenceName
            defaultValue  = ''
            required      = $false
            readOnly      = $false
        } | ConvertTo-Json -Depth 5
        $encodedType = [Uri]::EscapeDataString($workItemType.referenceName)
        $fieldUri = "$organizationUrl/_apis/work/processes/$($inheritedProcess.typeId)/workItemTypes/$encodedType/fields?api-version=$apiVersion"
        Invoke-AdoApi -Method POST -Uri $fieldUri -Body $fieldBody | Out-Null
        Write-Host "Added field to '$typeName'."
    }

    if ($alreadyUsingTargetProcess) {
        Write-Host "Project '$Project' already uses '$ProcessName'; configuration is complete."
        return
    }

    $switchConfirmation = Read-Host "Fields are configured. This will switch project '$Project' from Basic to '$ProcessName'. Type SWITCH to continue"
    if ($switchConfirmation -cne 'SWITCH') {
        Write-Host "Process and fields are ready, but project '$Project' remains on Basic."
        return
    }

    $switchBody = @{ typeId = $inheritedProcess.typeId } | ConvertTo-Json -Depth 5
    Invoke-AdoApi -Method POST `
        -Uri "$organizationUrl/$projectPath/_apis/wit/projectprocessmigration?api-version=$apiVersion" `
        -Body $switchBody | Out-Null
    Write-Host "Project '$Project' now uses '$ProcessName'. Verify the field in Azure DevOps, then rerun the migration pre-validation."
}
finally {
    $headers.Authorization = $null
}

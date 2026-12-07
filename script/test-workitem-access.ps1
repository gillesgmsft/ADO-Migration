#requires -Version 5.1
<#
.SYNOPSIS
Checks cloud work-item access through REST and the installed migration tool's object model.
.DESCRIPTION
Read-only. PowerShell 7 automatically uses a Windows PowerShell 5.1 subprocess
to load the tool's .NET Framework assemblies. Windows is required.
Reads PAT environment variables when available; otherwise prompts with masked input.
Never runs the migration executable or writes PATs to files.
Successful checks do not prove write permissions or validate the complete migration.
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')]
    [string]$SourceOrganization = 'gillesgazdemo',
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')]
    [string]$TargetOrganization = 'migratedemo12',
    [ValidateNotNullOrEmpty()]
    [string]$Project = 'PartsUnlimited',
    [string]$MigrationToolDirectory
)

function Get-WorkItemAccessFailure {
    param([Exception]$Exception)

    $codes = [System.Collections.Generic.HashSet[string]]::new()
    $current = $Exception
    while ($null -ne $current) {
        foreach ($match in [regex]::Matches($current.Message, '\bTF\d{5,6}\b|\b(?:401|403)\b')) {
            [void]$codes.Add($match.Value)
        }
        $current = $current.InnerException
    }
    if ($codes.Count -eq 0) { return 'Request failed. Check connectivity, PAT scope, and project permissions.' }
    return "Request failed ($(@($codes | Sort-Object) -join ', ')). Check PAT scope and project permissions."
}

function Test-WorkItemEndpointAccess {
    param(
        [ValidateSet('Source', 'Target')][string]$Side,
        [string]$Organization,
        [string]$ProjectName,
        [Security.SecureString]$Pat
    )

    $pointer = [IntPtr]::Zero
    $plain = $null
    $headers = $null
    $collection = $null
    $store = $null
    $credentials = $null
    $results = [System.Collections.Generic.List[object]]::new()
    $sampleId = $null
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Pat)
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $baseUri = "https://dev.azure.com/$Organization/"
        $projectUri = $baseUri + [Uri]::EscapeDataString($ProjectName)
        $headers = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$plain")) }
        try {
            $query = @{ query = 'SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = @project' } | ConvertTo-Json
            $response = Invoke-RestMethod -Uri "$projectUri/_apis/wit/wiql?`$top=1&api-version=7.1" `
                -Method Post -Headers $headers -ContentType 'application/json' -Body $query -TimeoutSec 60 -ErrorAction Stop
            if ($null -eq $response -or $null -eq $response.PSObject.Properties['workItems']) {
                throw 'Expected a work-item query response.'
            }
            $items = @($response.workItems)
            if ($items.Count -gt 0) { $sampleId = [int]$items[0].id }
            $results.Add([pscustomobject]@{ Endpoint = $Side; Check = 'REST work-item query'; Status = 'PASS'; Details = 'Read-only query succeeded.' })
        }
        catch {
            $results.Add([pscustomobject]@{ Endpoint = $Side; Check = 'REST work-item query'; Status = 'FAIL'; Details = (Get-WorkItemAccessFailure $_.Exception) })
        }
        try {
            $credentials = [Microsoft.VisualStudio.Services.Common.VssBasicCredential]::new('', $plain)
            $collection = [Microsoft.TeamFoundation.Client.TfsTeamProjectCollection]::new([Uri]$baseUri, $credentials)
            $collection.EnsureAuthenticated()
            $store = [Microsoft.TeamFoundation.WorkItemTracking.Client.WorkItemStore]::new(
                $collection, [Microsoft.TeamFoundation.WorkItemTracking.Client.WorkItemStoreFlags]::BypassRules)
            $projectInfo = $store.Projects[$ProjectName]
            if ($null -eq $projectInfo) { throw 'Project is not visible to the work-item client.' }
            $typeCount = $projectInfo.WorkItemTypes.Count
            if ($null -ne $sampleId) { $null = $store.GetWorkItem($sampleId) }
            $results.Add([pscustomobject]@{
                Endpoint = $Side; Check = 'Object model WorkItemStore'; Status = 'PASS'
                Details = "Project metadata readable ($typeCount work-item types). No write performed."
            })
        }
        catch {
            $results.Add([pscustomobject]@{ Endpoint = $Side; Check = 'Object model WorkItemStore'; Status = 'FAIL'; Details = (Get-WorkItemAccessFailure $_.Exception) })
        }
    }
    finally {
        if ($null -ne $collection) { $collection.Dispose() }
        if ($null -ne $headers) { $headers.Clear() }
        $store = $null
        $credentials = $null
        $plain = $null
        if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    }
    return $results.ToArray()
}

function Invoke-WorkItemAccessCompatibility {
    param([string]$ScriptPath, [hashtable]$DiagnosticParameters)

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'The migration tool object-model diagnostic requires Windows and Windows PowerShell 5.1.'
    }
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf)) {
        throw 'Windows PowerShell 5.1 was not found. It is required to load the migration tool object model.'
    }
    $quotedPath = $ScriptPath.Replace("'", "''")
    $json = (ConvertTo-Json -InputObject $DiagnosticParameters -Compress).Replace("'", "''")
    $command = "`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; `$global:LASTEXITCODE = 0; `$options = @{}; (ConvertFrom-Json '$json').PSObject.Properties | ForEach-Object { `$options[`$_.Name] = `$_.Value }; & '$quotedPath' @options; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    & $windowsPowerShell -NoProfile -ExecutionPolicy RemoteSigned -OutputFormat Text -EncodedCommand $encoded
    if ($LASTEXITCODE -ne 0) {
        throw "The Windows PowerShell work-item diagnostic failed (exit $LASTEXITCODE). Review the errors above; no migration was started."
    }
}

function Invoke-WorkItemAccessDiagnostic {
    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        Write-Host 'Using Windows PowerShell 5.1 for Migration Tools compatibility. PAT input remains masked; no migration will be started.'
        $options = @{
            SourceOrganization = $SourceOrganization
            TargetOrganization = $TargetOrganization
            Project = $Project
        }
        if ($MigrationToolDirectory) { $options.MigrationToolDirectory = $MigrationToolDirectory }
        Invoke-WorkItemAccessCompatibility -ScriptPath $PSCommandPath -DiagnosticParameters $options
        return
    }
    $toolDirectory = $MigrationToolDirectory
    if (-not $toolDirectory) {
        $tool = Get-Command devopsmigration.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($tool) { $toolDirectory = Split-Path $tool.Source -Parent }
        else {
            $toolDirectory = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\nkdAgility.AzureDevOpsMigrationTools_Microsoft.Winget.Source_8wekyb3d8bbwe'
        }
    }
    foreach ($assembly in @('Microsoft.VisualStudio.Services.Common.dll', 'Microsoft.TeamFoundation.Client.dll', 'Microsoft.TeamFoundation.WorkItemTracking.Client.dll')) {
        $path = Join-Path $toolDirectory $assembly
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing $assembly. Set -MigrationToolDirectory to the installed migration tool directory." }
        $null = [Reflection.Assembly]::LoadFrom($path)
    }
    $results = @(
        foreach ($side in @('Source', 'Target')) {
            $organization = if ($side -eq 'Source') { $SourceOrganization } else { $TargetOrganization }
            $variableName = "MigrationTools__Endpoints__${side}__Authentication__AccessToken"
            $value = [Environment]::GetEnvironmentVariable($variableName, 'Process')
            $pat = $null
            try {
                if ([string]::IsNullOrWhiteSpace($value)) { $pat = Read-Host "$side PAT ($organization) - input is masked" -AsSecureString }
                else { $pat = ConvertTo-SecureString $value -AsPlainText -Force }
                $value = $null
                if ($null -eq $pat -or $pat.Length -eq 0) { throw "$side PAT must not be empty." }
                Test-WorkItemEndpointAccess -Side $side -Organization $organization -ProjectName $Project -Pat $pat
            }
            finally {
                $value = $null
                if ($null -ne $pat) { $pat.Dispose() }
            }
        }
    )
    $results | Format-Table -AutoSize -Wrap
    if (@($results | Where-Object Status -eq 'FAIL').Count -gt 0) {
        throw 'Work-item access checks failed. Do not retry migration until both endpoints pass.'
    }
    Write-Host 'Read checks passed. Write permissions and the complete migration still require validation. No migration was started.'
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-WorkItemAccessDiagnostic }

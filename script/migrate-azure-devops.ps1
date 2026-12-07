#requires -Version 7.2
<#
.SYNOPSIS
Migrates supported Azure DevOps resources into an empty organization.
.DESCRIPTION
Reads PATs from MigrationTools__Endpoints__Source__Authentication__AccessToken
and MigrationTools__Endpoints__Target__Authentication__AccessToken.
Never deletes existing cloud resources. Pipelines are imported disabled.
Exit codes: 0 = verified, 1 = failure, 2 = manual review required.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$SourceOrganization = 'gillesgazdemo',
    [string]$TargetOrganization = 'migrateSample2',
    [string]$ConfigurationPath = (Join-Path $PSScriptRoot 'configuration.json'),
    [string]$MigrationToolPath = 'devopsmigration.exe',
    [string]$LogDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs'),
    [switch]$IgnoreMissingLfs,
    [switch]$UseAzureReposImport,
    [switch]$AutoGenerateFieldMappings,
    [string]$ResumeFromSummary
)

function Protect-MigrationText {
    param([AllowEmptyString()][string]$Text)
    foreach ($secret in $script:MigrationSecrets) {
        if (-not [string]::IsNullOrEmpty($secret)) {
            $Text = $Text.Replace($secret, '[REDACTED]')
        }
    }
    return $Text
}

function Write-MigrationLog {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('o'), $Level, (Protect-MigrationText $Message)
    Add-Content -LiteralPath $script:MigrationLog -Value $line -Encoding utf8 -ErrorAction Stop
    Write-Host $line
}

function Add-MigrationReview {
    param([string]$Message)
    $safeMessage = Protect-MigrationText $Message
    if (-not $script:MigrationSummary.ManualReview.Contains($safeMessage)) {
        $script:MigrationSummary.ManualReview.Add($safeMessage)
        Write-MigrationLog $safeMessage WARN
    }
}

function Invoke-MigrationApi {
    param(
        [ValidateSet('Source', 'Target')][string]$Side,
        [ValidateSet('GET', 'POST', 'PATCH')][string]$Method = 'GET',
        [string]$Path,
        [object]$Body
    )
    $organization = $script:MigrationOrganizations[$Side]
    $uri = "https://dev.azure.com/$organization/$Path"
    if ($Path -match '^[a-z]+:|^[/\\]') { throw 'Only relative Azure DevOps API paths are allowed.' }
    $parameters = @{
        Uri = $uri
        Method = $Method
        Headers = $script:MigrationHeaders[$Side]
        TimeoutSec = 120
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.ContentType = 'application/json; charset=utf-8'
        $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 100 -Compress
    }
    for ($attempt = 0; ; $attempt++) {
        try {
            $responseHeaders = $null
            $data = Invoke-RestMethod @parameters -ResponseHeadersVariable responseHeaders
            return @{ Data = $data; Headers = $responseHeaders }
        }
        catch {
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            if ($Method -eq 'GET' -and $status -in @(429, 500, 502, 503, 504) -and $attempt -lt 4) {
                $delay = [int][Math]::Pow(2, $attempt + 1)
                $retryAfter = $_.Exception.Response.Headers.RetryAfter
                if ($retryAfter -and $retryAfter.Delta) {
                    $delay = [Math]::Max($delay, [int][Math]::Ceiling($retryAfter.Delta.TotalSeconds))
                }
                Write-MigrationLog "HTTP $status on GET $Side/$Path; retry in $delay seconds." WARN
                Start-Sleep -Seconds $delay
                continue
            }
            $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            throw (Protect-MigrationText "HTTP $status ($Method $Side/$Path): $detail")
        }
    }
}

function Get-MigrationItems {
    param([string]$Side, [string]$Path)
    $items = [System.Collections.Generic.List[object]]::new()
    $nextPath = $Path
    $seen = @{}
    do {
        $response = Invoke-MigrationApi -Side $Side -Path $nextPath
        foreach ($item in @($response.Data.value)) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $continuation = $response.Headers['x-ms-continuationtoken']
        if ($continuation) {
            $token = [string](@($continuation)[0])
            if ($seen.ContainsKey($token)) { throw "Repeated pagination token for $Side/$Path." }
            $seen[$token] = $true
            $nextPath = $Path + '&continuationToken=' + [Uri]::EscapeDataString($token)
        }
        elseif (@($response.Data.value).Count -ge 1000) {
            throw "At least 1000 results without a continuation token for $Side/$Path; refusing a possibly incomplete copy."
        }
    } while ($continuation)
    return $items.ToArray()
}

function Invoke-MigrationNative {
    param([string]$File, [string[]]$Arguments, [switch]$Capture, [switch]$AllowMissingLfs, [int]$HeartbeatSeconds = 0, [scriptblock]$HeartbeatAction, [switch]$FailOnErrorOutput)
    $lines = [System.Collections.Generic.List[string]]::new()
    $reportedFailure = $false
    if ($HeartbeatSeconds -gt 0) {
        $start = [System.Diagnostics.ProcessStartInfo]::new()
        $executable = (Get-Command $File -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        if ($IsWindows -and [IO.Path]::GetExtension($executable) -in @('.cmd', '.bat')) {
            $start.FileName = (Get-Process -Id $PID -ErrorAction Stop).Path
            $jsonArguments = (ConvertTo-Json -InputObject @($Arguments) -Compress).Replace("'", "''")
            $quotedExecutable = $executable.Replace("'", "''")
            $childCommand = "`$nativeArguments = @(ConvertFrom-Json -InputObject '$jsonArguments'); & '$quotedExecutable' @nativeArguments; exit `$LASTEXITCODE"
            $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childCommand))
            foreach ($argument in @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encodedCommand)) {
                [void]$start.ArgumentList.Add($argument)
            }
        }
        else {
            $start.FileName = $executable
            foreach ($argument in $Arguments) { [void]$start.ArgumentList.Add($argument) }
        }
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $start
        $started = $false
        try {
            if (-not $process.Start()) { throw "Could not start '$File'." }
            $started = $true
            $stdout = $process.StandardOutput.ReadLineAsync()
            $stderr = $process.StandardError.ReadLineAsync()
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $lastMessage = 0
            while ($null -ne $stdout -or $null -ne $stderr) {
                if ($null -ne $stdout -and $stdout.IsCompleted) {
                    $line = $stdout.GetAwaiter().GetResult()
                    if ($null -eq $line) { $stdout = $null }
                    else {
                        $text = Protect-MigrationText $line
                        if ($FailOnErrorOutput -and $text -match '\[(?:\d{2}:\d{2}:\d{2}\s+)?(?:ERR|FTL)\]') { $reportedFailure = $true }
                        if ($Capture -or $AllowMissingLfs) { $lines.Add($text) }
                        if (-not $Capture) { Write-MigrationLog $text }
                        $stdout = $process.StandardOutput.ReadLineAsync()
                    }
                }
                if ($null -ne $stderr -and $stderr.IsCompleted) {
                    $line = $stderr.GetAwaiter().GetResult()
                    if ($null -eq $line) { $stderr = $null }
                    else {
                        $text = Protect-MigrationText $line
                        if ($FailOnErrorOutput -and $text -match '\[(?:\d{2}:\d{2}:\d{2}\s+)?(?:ERR|FTL)\]') { $reportedFailure = $true }
                        if ($Capture -or $AllowMissingLfs) { $lines.Add($text) }
                        if (-not $Capture) { Write-MigrationLog $text }
                        $stderr = $process.StandardError.ReadLineAsync()
                    }
                }
                if ($clock.Elapsed.TotalSeconds -ge ($lastMessage + $HeartbeatSeconds)) {
                    $lastMessage = [int]$clock.Elapsed.TotalSeconds
                    if ($HeartbeatAction) { & $HeartbeatAction $lastMessage }
                    else { Write-MigrationLog "Git command is still running ($lastMessage seconds elapsed). This does not confirm transfer progress." }
                }
                if (($null -ne $stdout -and -not $stdout.IsCompleted) -and
                    ($null -eq $stderr -or -not $stderr.IsCompleted) -or
                    ($null -eq $stdout -and $null -ne $stderr -and -not $stderr.IsCompleted)) {
                    Start-Sleep -Milliseconds 100
                }
            }
            $process.WaitForExit()
            $exitCode = $process.ExitCode
        }
        finally {
            if ($started -and -not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction Stop }
            $process.Dispose()
        }
    }
    else {
        & $File @Arguments 2>&1 | ForEach-Object {
            $text = Protect-MigrationText ([string]$_)
            if ($FailOnErrorOutput -and $text -match '\[(?:\d{2}:\d{2}:\d{2}\s+)?(?:ERR|FTL)\]') { $reportedFailure = $true }
            if ($Capture -or $AllowMissingLfs) { $lines.Add($text) }
            if (-not $Capture) { Write-MigrationLog $text }
        }
        $exitCode = $LASTEXITCODE
    }
    if ($exitCode -ne 0) {
        if ($AllowMissingLfs) {
            $missing = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $unexpected = $false
            foreach ($line in $lines) {
                if ($line -match '^\[([a-fA-F0-9]{64})\] LFS object not found: \[404\] LFS object not found$') {
                    [void]$missing.Add($Matches[1].ToLowerInvariant())
                }
                elseif ($line -notmatch '^(Fetching all references\.\.\.|\d+ objects? found, done\.|error: failed to fetch some objects from .+|\s*)$') {
                    $unexpected = $true
                }
            }
            if ($missing.Count -gt 0 -and -not $unexpected) { return @($missing) }
        }
        if ($Capture) { foreach ($line in $lines) { Write-MigrationLog $line ERROR } }
        throw "Native command '$([IO.Path]::GetFileName($File))' failed (exit $exitCode). See migration.log."
    }
    if ($reportedFailure) {
        if ($Capture) { foreach ($line in $lines) { Write-MigrationLog $line ERROR } }
        throw "Native command '$([IO.Path]::GetFileName($File))' reported an internal error despite exit code 0. See migration.log."
    }
    if ($Capture) { return $lines.ToArray() }
}

function Wait-MigrationProject {
    param([string]$OperationId, [string]$Name)
    for ($attempt = 0; $attempt -lt 120; $attempt++) {
        $operation = (Invoke-MigrationApi Target -Path "_apis/operations/${OperationId}?api-version=7.1").Data
        if ($operation.status -eq 'succeeded') { return }
        if ($operation.status -in @('failed', 'cancelled')) {
            throw "Project creation '$Name' $($operation.status): $($operation.resultMessage)"
        }
        Start-Sleep -Seconds 5
    }
    throw "Project creation '$Name' timed out after 10 minutes. Inspect the destination before retrying."
}

function New-MigrationProjects {
    param([object[]]$SourceProjects)
    $sourceProcesses = @(Get-MigrationItems Source '_apis/work/processes?api-version=7.1')
    $targetProcesses = @(Get-MigrationItems Target '_apis/work/processes?api-version=7.1')
    $processMap = @{}
    $plans = [System.Collections.Generic.List[object]]::new()
    foreach ($project in $SourceProjects) {
        $details = (Invoke-MigrationApi Source -Path "_apis/projects/$($project.id)?includeCapabilities=true&api-version=7.1").Data
        if ($details.capabilities.versioncontrol.sourceControlType -ne 'Git') {
            throw "Project '$($project.name)' uses TFVC, which this Git migration does not support."
        }
        $sourceProcess = $sourceProcesses | Where-Object typeId -eq $details.capabilities.processTemplate.templateTypeId | Select-Object -First 1
        if (-not $sourceProcess) { throw "Unresolved source process for '$($project.name)'." }
        if (-not $processMap.ContainsKey($sourceProcess.typeId)) {
            $inherited = $sourceProcess.parentProcessTypeId -and $sourceProcess.parentProcessTypeId -ne [guid]::Empty.ToString()
            $name = if ($inherited) { $sourceProcess.name } else { "Migration-$($sourceProcess.name)" }
            $parentId = if ($inherited) { $sourceProcess.parentProcessTypeId } else { $sourceProcess.typeId }
            if (@($targetProcesses | Where-Object name -eq $name).Count -gt 0) {
                throw "Destination process '$name' already exists. Refusing to modify an existing process."
            }
            Write-MigrationLog "Creating process '$name'."
            $processMap[$sourceProcess.typeId] = (Invoke-MigrationApi Target POST '_apis/work/processes?api-version=7.1' @{
                name = $name; parentProcessTypeId = $parentId
                description = "Migration from $($script:MigrationOrganizations.Source)."
            }).Data
        }
        $targetProcess = $processMap[$sourceProcess.typeId]
        Write-MigrationLog "Creating private project '$($project.name)'."
        $operation = (Invoke-MigrationApi Target POST '_apis/projects?api-version=7.1' @{
            name = $project.name
            description = $details.description
            visibility = 'private'
            capabilities = @{
                versioncontrol = @{ sourceControlType = 'Git' }
                processTemplate = @{ templateTypeId = $targetProcess.typeId }
            }
        }).Data
        Wait-MigrationProject -OperationId $operation.id -Name $project.name
        $targetProject = (Invoke-MigrationApi Target -Path "_apis/projects/$([Uri]::EscapeDataString($project.name))?api-version=7.1").Data
        $plans.Add([pscustomobject]@{
            Source = $project; Target = $targetProject
            SourceProcess = $sourceProcess; TargetProcess = $targetProcess
        })
    }
    return $plans.ToArray()
}

function Get-MigrationResumePlans {
    param([object[]]$SourceProjects, [object[]]$TargetProjects)
    if ($SourceProjects.Count -ne $TargetProjects.Count) {
        throw 'Resume requires the same project inventory as the interrupted run; review missing or extra projects.'
    }
    $sourceProcesses = @(Get-MigrationItems Source '_apis/work/processes?api-version=7.1')
    $targetProcesses = @(Get-MigrationItems Target '_apis/work/processes?api-version=7.1')
    $plans = [System.Collections.Generic.List[object]]::new()
    foreach ($project in $SourceProjects) {
        $matches = @($TargetProjects | Where-Object name -eq $project.name)
        if ($matches.Count -ne 1) { throw "Resume cannot uniquely match project '$($project.name)'." }
        $targetProject = $matches[0]
        $sourceDetails = (Invoke-MigrationApi Source -Path "_apis/projects/$($project.id)?includeCapabilities=true&api-version=7.1").Data
        $targetDetails = (Invoke-MigrationApi Target -Path "_apis/projects/$($targetProject.id)?includeCapabilities=true&api-version=7.1").Data
        if ($sourceDetails.capabilities.versioncontrol.sourceControlType -ne 'Git' -or
            $targetDetails.capabilities.versioncontrol.sourceControlType -ne 'Git') {
            throw "Resume requires Git projects: '$($project.name)'."
        }
        $sourceProcess = @($sourceProcesses | Where-Object typeId -eq $sourceDetails.capabilities.processTemplate.templateTypeId)
        if ($sourceProcess.Count -ne 1) { throw "Resume cannot resolve source process for '$($project.name)'." }
        $inherited = $sourceProcess[0].parentProcessTypeId -and $sourceProcess[0].parentProcessTypeId -ne [guid]::Empty.ToString()
        $expectedName = if ($inherited) { $sourceProcess[0].name } else { "Migration-$($sourceProcess[0].name)" }
        $expectedParent = if ($inherited) { $sourceProcess[0].parentProcessTypeId } else { $sourceProcess[0].typeId }
        $targetProcess = @($targetProcesses | Where-Object typeId -eq $targetDetails.capabilities.processTemplate.templateTypeId)
        if ($targetProcess.Count -ne 1 -or $targetProcess[0].name -ne $expectedName -or
            $targetProcess[0].parentProcessTypeId -ne $expectedParent) {
            throw "Resume found an unexpected process for '$($project.name)'; refusing to modify it."
        }
        $query = @{ query = 'SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = @project' }
        $result = (Invoke-MigrationApi Target POST "$($targetProject.id)/_apis/wit/wiql?%24top=1&api-version=7.1" $query).Data
        if ($null -eq $result.workItems) { throw "Cannot verify destination work items for '$($project.name)'." }
        if (@($result.workItems).Count -gt 0) {
            throw "Resume refuses project '$($project.name)' because destination work items already exist; inspect them before retrying."
        }
        $builds = @(Get-MigrationItems Target "$($targetProject.id)/_apis/build/definitions?%24top=1000&api-version=7.1")
        if ($builds.Count -gt 0) { throw "Resume refuses project '$($project.name)' because build definitions already exist." }
        $plans.Add([pscustomobject]@{
            Source = $project; Target = $targetProject
            SourceProcess = $sourceProcess[0]; TargetProcess = $targetProcess[0]
        })
    }
    Write-MigrationLog "Resume preflight: $($plans.Count) project mappings verified; destination work items and build definitions are empty."
    return $plans.ToArray()
}

function Get-MappedMigrationField {
    param([string]$ReferenceName, [string]$WorkItemType, [object[]]$FieldMaps)
    $matches = @($FieldMaps | Where-Object {
        $_.FieldMapType -eq 'FieldToFieldMap' -and
        (-not $_.PSObject.Properties['Enabled'] -or $_.Enabled) -and $_.sourceField -eq $ReferenceName -and
        (@($_.ApplyTo | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -eq 0 -or
            '*' -in @($_.ApplyTo) -or $WorkItemType -in @($_.ApplyTo))
    })
    $targets = @($matches | ForEach-Object { [string]$_.targetField } | Sort-Object -Unique)
    if ($targets.Count -gt 1 -or ($targets.Count -eq 1 -and [string]::IsNullOrWhiteSpace($targets[0]))) {
        throw "Conflicting or empty mapping for '$ReferenceName' on '$WorkItemType'."
    }
    if ($targets.Count -eq 1) { return $targets[0] }
    return $ReferenceName
}

function Add-GeneratedMigrationFieldMappings {
    param([object]$Template, [object[]]$SourceProjects, [object[]]$TargetFields)
    $tool = $Template.MigrationTools.CommonTools.FieldMappingTool
    if (-not $tool -or $null -eq $tool.FieldMaps) { throw 'FieldMappingTool and FieldMaps are required for automatic mapping.' }
    $existingMaps = @($tool.FieldMaps)
    if (-not $tool.Enabled -and $existingMaps.Count -gt 0) {
        throw 'FieldMappingTool is disabled but contains mappings; remove them or enable and review them before automatic mapping.'
    }
    $sourceFields = @(Get-MigrationItems Source '_apis/wit/fields?api-version=7.1')
    $reserved = @{}
    $sourceDefinitions = @{}
    foreach ($field in $sourceFields) {
        if ($field.referenceName) { $sourceDefinitions[[string]$field.referenceName] = $field }
    }
    $sourceDefinitions['Custom.ReflectedWorkItemId'] = [pscustomobject]@{ name = 'ReflectedWorkItemId' }
    foreach ($field in @($sourceFields) + @($TargetFields)) {
        if ($field.referenceName) { $reserved[[string]$field.referenceName] = $true }
    }
    foreach ($map in $existingMaps) {
        if ($map.targetField) { $reserved[[string]$map.targetField] = $true }
    }
    $reserved['Custom.ReflectedWorkItemId'] = $true
    $sourceProcesses = @(Get-MigrationItems Source '_apis/work/processes?api-version=7.1')
    $seenProcesses = @{}
    $generatedReferences = @{}
    $generated = [System.Collections.Generic.List[object]]::new()
    $typeFields = [System.Collections.Generic.List[object]]::new()
    foreach ($project in $SourceProjects) {
        $details = (Invoke-MigrationApi Source -Path "_apis/projects/$($project.id)?includeCapabilities=true&api-version=7.1").Data
        $processId = [string]$details.capabilities.processTemplate.templateTypeId
        if (-not $processId -or @($sourceProcesses | Where-Object typeId -eq $processId).Count -ne 1) {
            throw "Cannot uniquely resolve source process for '$($project.name)'."
        }
        if ($seenProcesses.ContainsKey($processId)) { continue }
        $seenProcesses[$processId] = $true
        $base = "_apis/work/processes/$processId/workitemtypes"
        foreach ($type in @(Get-MigrationItems Source "${base}?api-version=7.1")) {
            if ([string]::IsNullOrWhiteSpace([string]$type.name) -or [string]::IsNullOrWhiteSpace([string]$type.referenceName)) {
                throw "Invalid source work item type in process '$processId'."
            }
            $path = "$base/$([Uri]::EscapeDataString($type.referenceName))/fields?api-version=7.1"
            $typeReferences = [System.Collections.Generic.List[string]]::new()
            foreach ($field in @(Get-MigrationItems Source $path | Where-Object { $_.customization -eq 'custom' -or $_.referenceName -like 'Custom.*' })) {
                $reference = [string]$field.referenceName
                if ([string]::IsNullOrWhiteSpace($reference)) { throw "Custom field without a reference name in '$($type.name)'." }
                $typeReferences.Add($reference)
                if (-not $sourceDefinitions.ContainsKey($reference)) {
                    throw "Missing field definition '$reference' in the source."
                }
                $applicableMaps = @($existingMaps | Where-Object {
                    $_.FieldMapType -eq 'FieldToFieldMap' -and (-not $_.PSObject.Properties['Enabled'] -or $_.Enabled) -and
                    $_.sourceField -eq $reference -and (@($_.ApplyTo).Count -eq 0 -or '*' -in @($_.ApplyTo) -or $type.name -in @($_.ApplyTo))
                })
                $mapped = Get-MappedMigrationField $reference $type.name $existingMaps
                if ($applicableMaps.Count -gt 0) {
                    if (@($applicableMaps | Where-Object { $_.fieldMapMode -and $_.fieldMapMode -ne 'SourceToTarget' }).Count -gt 0) {
                        throw "Mapping for '$reference' on '$($type.name)' must use SourceToTarget mode."
                    }
                    if ($mapped -eq $reference -and $reference -notmatch '^Custom\.[A-Za-z][A-Za-z0-9]{0,249}$') {
                        throw "Explicit mapping for '$reference' on '$($type.name)' retains a non-portable reference."
                    }
                    continue
                }
                if ($reference -match '^Custom\.[A-Za-z][A-Za-z0-9]{0,249}$') { continue }
                if (@($existingMaps | Where-Object {
                    $_.FieldMapType -eq 'FieldToFieldMap' -and (-not $_.PSObject.Properties['Enabled'] -or $_.Enabled) -and $_.sourceField -eq $reference
                }).Count -gt 0) {
                    throw "Explicit mapping for '$reference' does not cover '$($type.name)'; resolve it before automatic mapping."
                }
                if (-not $generatedReferences.ContainsKey($reference)) {
                    $bytes = [Text.Encoding]::UTF8.GetBytes($reference.ToLowerInvariant())
                    $hash = -join ([Security.Cryptography.SHA256]::HashData($bytes) | ForEach-Object {
                        [char]([int][char]'A' + ($_ -shr 4)), [char]([int][char]'A' + ($_ -band 15))
                    })
                    $target = "Custom.Migrated$hash"
                    if ($reserved.ContainsKey($target)) { throw "Generated field reference '$target' conflicts with an existing field or mapping." }
                    $reserved[$target] = $true
                    $generatedReferences[$reference] = $target
                }
                if (@($generated | Where-Object { $_.sourceField -eq $reference -and $type.name -in $_.ApplyTo }).Count -eq 0) {
                    $generated.Add([pscustomobject]@{
                        FieldMapType = 'FieldToFieldMap'; ApplyTo = @([string]$type.name)
                        sourceField = $reference; targetField = $generatedReferences[$reference]
                    })
                }
            }
            $typeFields.Add([pscustomobject]@{ Type = [string]$type.name; References = @($typeReferences.ToArray()) })
        }
    }
    $allMaps = @($existingMaps) + @($generated.ToArray())
    $targetOwners = @{}
    $sourceTargets = @{}
    $displayNames = @{}
    $targetReferences = @{}
    foreach ($field in $TargetFields) {
        if ($field.referenceName) { $targetReferences[[string]$field.referenceName] = $true }
        if ($field.name -and $field.referenceName) { $displayNames[[string]$field.name] = [string]$field.referenceName }
    }
    foreach ($item in $typeFields) {
        $mappedTargets = @{}
        foreach ($reference in @(@($item.References) + @('Custom.ReflectedWorkItemId') | Sort-Object -Unique)) {
            $target = Get-MappedMigrationField $reference $item.Type $allMaps
            if ($mappedTargets.ContainsKey($target)) { throw "Multiple source fields map to '$target' on '$($item.Type)'." }
            $mappedTargets[$target] = $true
            if (-not $targetReferences.ContainsKey($target) -and $target -notmatch '^Custom\.[A-Za-z][A-Za-z0-9]{0,249}$') {
                throw "Destination field reference '$target' is not portable; correct the explicit mapping before migration."
            }
            if ($sourceTargets.ContainsKey($reference) -and $sourceTargets[$reference] -ne $target) {
                throw "Source field '$reference' maps to different destination references across types."
            }
            if ($targetOwners.ContainsKey($target) -and $targetOwners[$target] -ne $reference) {
                throw "Multiple source fields map to destination field '$target'."
            }
            $sourceTargets[$reference] = $target
            $targetOwners[$target] = $reference
            $name = [string]$sourceDefinitions[$reference].name
            if ($name) {
                if ($displayNames.ContainsKey($name) -and $displayNames[$name] -ne $target) {
                    throw "Field name '$name' conflicts with destination reference '$($displayNames[$name])'."
                }
                $displayNames[$name] = $target
            }
        }
    }
    if ($generated.Count -gt 0) {
        $tool.FieldMaps = $allMaps
        $tool.Enabled = $true
        foreach ($map in $generated) {
            Write-MigrationLog "Generated field mapping for '$($map.ApplyTo[0])': '$($map.sourceField)' -> '$($map.targetField)'."
        }
    }
}

function Initialize-MigrationProcesses {
    param([object[]]$Plans, [object[]]$FieldMaps = @(), [hashtable]$TypeMaps = @{})
    $globalFields = @{}
    foreach ($field in @(Get-MigrationItems Source '_apis/wit/fields?api-version=7.1')) { $globalFields[$field.referenceName] = $field }
    $targetFields = @{}
    foreach ($field in @(Get-MigrationItems Target '_apis/wit/fields?api-version=7.1')) { $targetFields[$field.referenceName] = $field }
    $reflected = 'Custom.ReflectedWorkItemId'
    $globalFields[$reflected] = [pscustomobject]@{ referenceName = $reflected; name = 'ReflectedWorkItemId'; type = 'string' }
    foreach ($plan in @($Plans | Sort-Object { $_.SourceProcess.typeId } -Unique)) {
        $sourceBase = "_apis/work/processes/$($plan.SourceProcess.typeId)/workitemtypes"
        $targetBase = "_apis/work/processes/$($plan.TargetProcess.typeId)/workitemtypes"
        $targetTypes = @(Get-MigrationItems Target "${targetBase}?api-version=7.1")
        $sourceTypes = @(Get-MigrationItems Source "${sourceBase}?api-version=7.1")
        $typeTargets = @{}
        foreach ($sourceType in $sourceTypes) {
            $targetName = if ($TypeMaps.ContainsKey([string]$sourceType.name)) { $TypeMaps[[string]$sourceType.name] } else { [string]$sourceType.name }
            if ([string]::IsNullOrWhiteSpace($targetName)) { throw "Empty target work item type for '$($sourceType.name)'." }
            if ($typeTargets.ContainsKey($targetName)) { throw "Multiple source work item types map to '$targetName'." }
            if ($targetName -ne $sourceType.name -and $sourceType.customization -ne 'custom') {
                throw "Renaming non-custom work item type '$($sourceType.name)' is not supported."
            }
            $typeTargets[$targetName] = $sourceType.name
        }
        foreach ($sourceType in $sourceTypes) {
            $targetName = if ($TypeMaps.ContainsKey([string]$sourceType.name)) { $TypeMaps[[string]$sourceType.name] } else { [string]$sourceType.name }
            $targetMatches = @($targetTypes | Where-Object name -eq $targetName)
            if ($targetMatches.Count -gt 1) { throw "Ambiguous destination work item type '$targetName'." }
            $targetType = $targetMatches | Select-Object -First 1
            if ($targetName -ne $sourceType.name -and $targetType -and $targetType.customization -ne 'custom') {
                throw "Renamed work item type '$targetName' conflicts with a non-custom destination type."
            }
            # System WITs are customized by creating an inherited WIT, not by PATCHing the system definition.
            if (-not $targetType -or $targetType.customization -eq 'system') {
                $inherits = if ($targetType) { $targetType.referenceName } elseif ($sourceType.inherits) { $sourceType.inherits } else { $null }
                $targetType = (Invoke-MigrationApi Target POST "${targetBase}?api-version=7.1" @{
                    name = $targetName; description = $sourceType.description
                    color = $sourceType.color; icon = $sourceType.icon
                    inheritsFrom = $inherits; isDisabled = $false
                }).Data
            }
            if ($sourceType.isDisabled) {
                Add-MigrationReview "$($plan.Source.name): work item type '$($sourceType.name)' must be disabled again after migration."
            }
            $sourceTypePath = "$sourceBase/$([Uri]::EscapeDataString($sourceType.referenceName))"
            $targetTypePath = "$targetBase/$([Uri]::EscapeDataString($targetType.referenceName))"
            $fields = @(Get-MigrationItems Source "$sourceTypePath/fields?api-version=7.1")
            $requiredRefs = @($fields | Where-Object { $_.customization -eq 'custom' -or $_.referenceName -like 'Custom.*' } | ForEach-Object referenceName)
            $requiredRefs = @($requiredRefs + $reflected | Sort-Object -Unique)
            $attached = @(Get-MigrationItems Target "$targetTypePath/fields?api-version=7.1" | ForEach-Object referenceName)
            $mappedRefs = @{}
            foreach ($reference in $requiredRefs) {
                $mappedReference = Get-MappedMigrationField -ReferenceName $reference -WorkItemType $sourceType.name -FieldMaps $FieldMaps
                if ($mappedRefs.ContainsKey($mappedReference)) { throw "Multiple source fields map to '$mappedReference' on '$($sourceType.name)'." }
                $mappedRefs[$mappedReference] = $reference
            }
            $requiredTargetRefs = @()
            foreach ($reference in $requiredRefs) {
                $definition = $globalFields[$reference]
                if (-not $definition) { throw "Missing field definition '$reference' in the source." }
                $targetReference = Get-MappedMigrationField -ReferenceName $reference -WorkItemType $sourceType.name -FieldMaps $FieldMaps
                $requiredTargetRefs += $targetReference
                if ($targetFields.ContainsKey($targetReference)) {
                    if ($targetFields[$targetReference].type -ne $definition.type -or
                        [bool]$targetFields[$targetReference].isIdentity -ne [bool]$definition.isIdentity) {
                        throw "Conflicting field type or identity setting for '$targetReference'."
                    }
                }
                else {
                    $body = @{
                        name = $definition.name; referenceName = $targetReference; type = $definition.type
                        description = $definition.description; isIdentity = [bool]$definition.isIdentity
                    }
                    if ($definition.isPicklist) {
                        $list = (Invoke-MigrationApi Source -Path "_apis/work/processes/lists/$($definition.picklistId)?api-version=7.1").Data
                        $newList = (Invoke-MigrationApi Target POST '_apis/work/processes/lists?api-version=7.1' @{
                            name = "Migration-$([guid]::NewGuid().ToString('N'))"
                            type = $list.type; items = @($list.items); isSuggested = [bool]$list.isSuggested
                        }).Data
                        $body.picklistId = $newList.id
                        $body.isPicklist = $true
                        $body.isPicklistSuggested = [bool]$definition.isPicklistSuggested
                    }
                    $createdField = (Invoke-MigrationApi Target POST '_apis/wit/fields?api-version=7.1' $body).Data
                    if ($createdField.referenceName -ne $targetReference -or $createdField.type -ne $definition.type) {
                        throw "Created field does not match '$targetReference' and its expected type."
                    }
                    $targetFields[$targetReference] = $createdField
                }
                if ($targetReference -notin $attached) {
                    Invoke-MigrationApi Target POST "$targetTypePath/fields?api-version=7.1" @{
                        referenceName = $targetReference; required = $false; readOnly = $false
                    } | Out-Null
                }
            }
            $verified = @(Get-MigrationItems Target "$targetTypePath/fields?api-version=7.1" | ForEach-Object referenceName)
            foreach ($reference in $requiredTargetRefs) {
                if ($reference -notin $verified) { throw "Field '$reference' was not attached to '$($sourceType.name)'." }
            }
            $targetStates = @(Get-MigrationItems Target "$targetTypePath/states?api-version=7.1")
            foreach ($state in @(Get-MigrationItems Source "$sourceTypePath/states?api-version=7.1")) {
                if ($state.name -notin $targetStates.name) {
                    Invoke-MigrationApi Target POST "$targetTypePath/states?api-version=7.1" @{
                        name = $state.name; color = $state.color; stateCategory = $state.stateCategory; order = $state.order
                    } | Out-Null
                }
            }
            Write-MigrationLog "Prepared $($plan.TargetProcess.name) / $($sourceType.name)."
        }
    }
    Add-MigrationReview 'Process layouts, rules, behaviors, disabled states and field constraints require manual validation; custom fields are created non-required to allow history replay.'
}

function Copy-MigrationNodes {
    param([object]$Plan, [ValidateSet('areas', 'iterations')][string]$Kind, [string]$Suffix = '')
    $path = "$($Plan.Source.id)/_apis/wit/classificationnodes/$Kind${Suffix}"
    $node = (Invoke-MigrationApi Source -Path "${path}?%24depth=1&api-version=7.1").Data
    $targetPath = "$($Plan.Target.id)/_apis/wit/classificationnodes/$Kind${Suffix}"
    $targetNode = (Invoke-MigrationApi Target -Path "${targetPath}?%24depth=1&api-version=7.1").Data
    foreach ($child in @($node.children)) {
        if (-not $child) { continue }
        $existing = @($targetNode.children | Where-Object name -eq $child.name)
        if ($existing.Count -gt 1) { throw "Ambiguous destination $Kind node '$Suffix/$($child.name)'." }
        if ($existing.Count -eq 0) {
            $body = @{ name = $child.name }
            if ($child.attributes) { $body.attributes = $child.attributes }
            Invoke-MigrationApi Target POST "${targetPath}?api-version=7.1" $body | Out-Null
        }
        elseif ($Kind -eq 'iterations') {
            foreach ($dateName in @('startDate', 'finishDate')) {
                $sourceDate = $child.attributes.$dateName
                $targetDate = $existing[0].attributes.$dateName
                if (([string]$sourceDate) -ne ([string]$targetDate)) {
                    Add-MigrationReview "$($Plan.Source.name): existing iteration '$Suffix/$($child.name)' has different $dateName; not overwritten."
                }
            }
        }
        if ($child.hasChildren) {
            Copy-MigrationNodes -Plan $Plan -Kind $Kind -Suffix "$Suffix/$([Uri]::EscapeDataString($child.name))"
        }
    }
}

function Copy-MigrationTeams {
    param([object]$Plan)
    $targetTeams = @(Get-MigrationItems Target "_apis/projects/$($Plan.Target.id)/teams?%24top=1000&api-version=7.1")
    foreach ($team in @(Get-MigrationItems Source "_apis/projects/$($Plan.Source.id)/teams?%24top=1000&api-version=7.1")) {
        if ($team.name -notin $targetTeams.name) {
            Invoke-MigrationApi Target POST "_apis/projects/$($Plan.Target.id)/teams?api-version=7.1" @{
                name = $team.name; description = $team.description
            } | Out-Null
        }
    }
    Add-MigrationReview "$($Plan.Source.name): team memberships, team area/iteration settings, boards, identities and ACLs require remapping."
}

function Get-MigrationGitRefs {
    param([string]$Url)
    return @(Invoke-MigrationNative git @('ls-remote', '--heads', '--tags', $Url) -Capture | Sort-Object)
}

function Write-MigrationImportProgress {
    param([string]$Path, [object]$Baseline, [int]$ElapsedSeconds)
    if ($null -eq $Baseline) {
        Write-MigrationLog "Azure CLI import is still running ($ElapsedSeconds seconds). Server status is unavailable; this does not confirm progress." WARN
        return
    }
    try {
        $requests = @(Get-MigrationItems Target $Path | Where-Object { [string]$_.importRequestId -notin $Baseline })
        if ($requests.Count -eq 1) {
            $request = $requests[0]
            Write-MigrationLog "New Azure Repos import request $($request.importRequestId) (candidate until CLI confirms ID): status=$($request.status), step=$($request.detailedStatus.currentStep), elapsed=${ElapsedSeconds}s. Step is not a percentage."
        }
        elseif ($requests.Count -eq 0) {
            Write-MigrationLog "Azure CLI import is still running ($ElapsedSeconds seconds); no new server request is visible yet."
        }
        else {
            Write-MigrationLog "Azure CLI import is still running ($ElapsedSeconds seconds); multiple new server requests prevent identifying this import." WARN
        }
    }
    catch {
        Write-MigrationLog "Unable to read Azure Repos import status ($ElapsedSeconds seconds): $($_.Exception.Message)" WARN
    }
}

function Invoke-MigrationAzureReposImport {
    param([string]$SourceUrl, [string]$TargetProject, [string]$TargetRepository)
    $keys = @('AZURE_DEVOPS_EXT_PAT', 'AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT', 'AZURE_EXTENSION_USE_DYNAMIC_INSTALL')
    $saved = @{}
    foreach ($key in $keys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
    try {
        [Environment]::SetEnvironmentVariable('AZURE_DEVOPS_EXT_PAT', [Environment]::GetEnvironmentVariable('MigrationTools__Endpoints__Target__Authentication__AccessToken', 'Process'), 'Process')
        [Environment]::SetEnvironmentVariable('AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT', [Environment]::GetEnvironmentVariable('MigrationTools__Endpoints__Source__Authentication__AccessToken', 'Process'), 'Process')
        [Environment]::SetEnvironmentVariable('AZURE_EXTENSION_USE_DYNAMIC_INSTALL', 'no', 'Process')
        $statusPath = '{0}/_apis/git/repositories/{1}/importRequests?includeAbandoned=true&api-version=7.1' -f [Uri]::EscapeDataString($TargetProject), [Uri]::EscapeDataString($TargetRepository)
        $baseline = $null
        try {
            $baseline = @((Get-MigrationItems Target $statusPath) | ForEach-Object { [string]$_.importRequestId })
        }
        catch {
            Write-MigrationLog "Unable to establish import status baseline; periodic server status will be unavailable: $($_.Exception.Message)" WARN
        }
        $heartbeat = { param($elapsed) Write-MigrationImportProgress -Path $statusPath -Baseline $baseline -ElapsedSeconds $elapsed }
        Write-MigrationLog "Starting Azure Repos server-side import for $TargetProject / $TargetRepository. Azure CLI waits for completion."
        $output = @(Invoke-MigrationNative az @(
            'repos', 'import', 'create', '--org', "https://dev.azure.com/$($script:MigrationOrganizations.Target)",
            '--project', $TargetProject, '--repository', $TargetRepository, '--git-source-url', $SourceUrl,
            '--requires-authorization', '--user-name', 'migration', '--detect', 'false', '--output', 'json',
            '--only-show-errors'
        ) -Capture -HeartbeatSeconds 30 -HeartbeatAction $heartbeat) -join "`n"
        $result = $output | ConvertFrom-Json -ErrorAction Stop
        if ($result.status -ne 'completed') {
            $detail = Protect-MigrationText ([string]$result.detailedStatus.errorMessage)
            throw "Azure Repos import for $TargetProject / $TargetRepository did not complete successfully (status: $($result.status); detail: $detail)."
        }
        Write-MigrationLog "Azure Repos import completed for $TargetProject / $TargetRepository (request $($result.importRequestId))."
    }
    finally {
        foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
}

function Copy-MigrationRepositories {
    param([object]$Plan, [switch]$IgnoreMissingLfs, [switch]$Resume, [switch]$UseAzureReposImport)
    $targetRepos = @(Get-MigrationItems Target "$($Plan.Target.id)/_apis/git/repositories?api-version=7.1")
    foreach ($repository in @(Get-MigrationItems Source "$($Plan.Source.id)/_apis/git/repositories?api-version=7.1")) {
        if ($repository.isDisabled) {
            Add-MigrationReview "$($Plan.Source.name): disabled repository '$($repository.name)' was not migrated."
            continue
        }
        $targetRepo = $targetRepos | Where-Object name -eq $repository.name | Select-Object -First 1
        if (-not $targetRepo) {
            $targetRepo = (Invoke-MigrationApi Target POST "$($Plan.Target.id)/_apis/git/repositories?api-version=7.1" @{
                name = $repository.name; project = @{ id = $Plan.Target.id }
            }).Data
        }
        $sourceUrl = "https://dev.azure.com/$($script:MigrationOrganizations.Source)/$($Plan.Source.id)/_git/$($repository.id)"
        $targetUrl = "https://dev.azure.com/$($script:MigrationOrganizations.Target)/$($Plan.Target.id)/_git/$($targetRepo.id)"
        $existingRefs = @(Get-MigrationGitRefs $targetUrl)
        $repositoryKey = "$($Plan.Source.name)/$($repository.name)"
        if ($Resume -and $repositoryKey -in $script:MigrationResumeVerifiedRepositories) {
            $currentSourceRefs = @(Get-MigrationGitRefs $sourceUrl)
            if (($existingRefs -join "`n") -cne ($currentSourceRefs -join "`n")) {
                throw "Previously verified repository '$repositoryKey' has changed; refusing to overwrite it."
            }
            Write-MigrationLog "Already verified: $repositoryKey ($($existingRefs.Count) ref entries); preserving it."
            $script:MigrationRepositoryMap[[string]$repository.id] = $targetRepo
            $script:MigrationSummary.GitVerified.Add($repositoryKey)
            continue
        }
        if ($existingRefs.Count -gt 0) {
            throw "Repository '$($repository.name)' is not empty. Refusing to push."
        }
        $mirror = Join-Path $script:MigrationRunDirectory "git\$($repository.id).git"
        Write-MigrationLog "Copying Git repository $($Plan.Source.name) / $($repository.name)."
        Invoke-MigrationNative git @('clone', '--mirror', '--progress', $sourceUrl, $mirror) -HeartbeatSeconds 30
        Write-MigrationLog "Fetching all LFS objects for $($repository.name)."
        $missingLfs = @(Invoke-MigrationNative git @('--git-dir', $mirror, 'lfs', 'fetch', '--all', 'origin') -AllowMissingLfs:$IgnoreMissingLfs -HeartbeatSeconds 30)
        $availableLfs = @()
        if ($missingLfs.Count -gt 0) {
            $name = "$($Plan.Source.name)/$($repository.name)"
            $script:MigrationSummary.LfsMissing.Add([ordered]@{ Repository = $name; ObjectIds = $missingLfs })
            $message = "LFS verification FAILED for ${name}: $($missingLfs.Count) source objects returned 404 and were not copied. See migration.log and summary.json."
            $script:MigrationSummary.Errors.Add($message)
            Write-MigrationLog $message ERROR
            Write-MigrationLog "Inventorying LFS objects across the history of $($repository.name); this may take several minutes."
            $inventoryText = @(Invoke-MigrationNative git @('--git-dir', $mirror, 'lfs', 'ls-files', '--all', '--json') -Capture -HeartbeatSeconds 30) -join "`n"
            $inventory = $inventoryText | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $inventory.files) { throw "Invalid LFS inventory for '$name'." }
            $missingSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($oid in $missingLfs) { [void]$missingSet.Add($oid) }
            $foundMissing = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $availableSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $inventory.files) {
                if ($item.oid_type -ne 'sha256' -or $item.oid -notmatch '^[a-fA-F0-9]{64}$' -or $item.downloaded -isnot [bool]) {
                    throw "Invalid LFS inventory entry for '$name'."
                }
                if ($item.downloaded) { [void]$availableSet.Add([string]$item.oid) }
                elseif ($missingSet.Contains([string]$item.oid)) { [void]$foundMissing.Add([string]$item.oid) }
                else { throw "LFS object $($item.oid) is unavailable without a matching source 404 in '$name'." }
            }
            if (-not $foundMissing.SetEquals($missingSet)) { throw "LFS 404 objects do not match the missing inventory for '$name'." }
            $availableLfs = @($availableSet)
            Write-MigrationLog "LFS inventory for $($repository.name): $($availableLfs.Count) available, $($missingLfs.Count) unavailable."
        }
        # Explicit heads/tags refspecs avoid deleting destination refs or pushing Azure DevOps PR refs.
        $sourceRefs = @(Get-MigrationGitRefs $sourceUrl)
        if ($sourceRefs.Count -gt 0) {
            if ($missingLfs.Count -gt 0) {
                for ($index = 0; $index -lt $availableLfs.Count; $index += 100) {
                    $last = [Math]::Min($index + 99, $availableLfs.Count - 1)
                    Invoke-MigrationNative git (@('--git-dir', $mirror, 'lfs', 'push', '--object-id', $targetUrl) + $availableLfs[$index..$last]) -HeartbeatSeconds 30
                }
            }
            else {
                Invoke-MigrationNative git @('--git-dir', $mirror, 'lfs', 'push', '--all', $targetUrl) -HeartbeatSeconds 30
            }
            if ($UseAzureReposImport) {
                Invoke-MigrationAzureReposImport -SourceUrl $sourceUrl -TargetProject $Plan.Target.id -TargetRepository $targetRepo.id
            }
            else {
                $refspecs = @()
                if (@($sourceRefs | Where-Object { $_ -match '\srefs/heads/' }).Count) { $refspecs += 'refs/heads/*:refs/heads/*' }
                if (@($sourceRefs | Where-Object { $_ -match '\srefs/tags/' }).Count) { $refspecs += 'refs/tags/*:refs/tags/*' }
                Write-MigrationLog "Pushing branches and tags for $($repository.name): $($sourceRefs.Count) source ref entries."
                if ($missingLfs.Count -gt 0) {
                    $savedSkipPush = [Environment]::GetEnvironmentVariable('GIT_LFS_SKIP_PUSH', 'Process')
                    try {
                        [Environment]::SetEnvironmentVariable('GIT_LFS_SKIP_PUSH', '1', 'Process')
                        Invoke-MigrationNative git (@('--git-dir', $mirror, 'push', '--progress', $targetUrl) + $refspecs) -HeartbeatSeconds 30
                    }
                    finally { [Environment]::SetEnvironmentVariable('GIT_LFS_SKIP_PUSH', $savedSkipPush, 'Process') }
                }
                else {
                    Invoke-MigrationNative git (@('--git-dir', $mirror, 'push', '--progress', $targetUrl) + $refspecs) -HeartbeatSeconds 30
                }
            }
        }
        Write-MigrationLog "Checking destination branches and tags for $($repository.name)."
        $targetRefs = @(Get-MigrationGitRefs $targetUrl)
        if (($sourceRefs -join "`n") -cne ($targetRefs -join "`n")) {
            throw "Git heads/tags differ after copying '$($repository.name)'. The source may have changed."
        }
        if ($repository.defaultBranch) {
            $updatedRepo = (Invoke-MigrationApi Target PATCH "$($Plan.Target.id)/_apis/git/repositories/$($targetRepo.id)?api-version=7.1" @{
                defaultBranch = $repository.defaultBranch
            }).Data
            if ($UseAzureReposImport -and $updatedRepo.defaultBranch -cne $repository.defaultBranch) {
                throw "Default branch differs after importing '$($repository.name)'."
            }
        }
        $script:MigrationRepositoryMap[[string]$repository.id] = $targetRepo
        $script:MigrationSummary.GitVerified.Add("$($Plan.Source.name)/$($repository.name)")
    }
}

function Copy-MigrationQueries {
    param([object]$Plan, [string]$Parent = 'Shared Queries')
    $encoded = ($Parent.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $sourceRoot = (Invoke-MigrationApi Source -Path "$($Plan.Source.id)/_apis/wit/queries/${encoded}?%24depth=1&%24expand=wiql&api-version=7.1").Data
    $targetRoot = (Invoke-MigrationApi Target -Path "$($Plan.Target.id)/_apis/wit/queries/${encoded}?%24depth=1&%24expand=wiql&api-version=7.1").Data
    foreach ($query in @($sourceRoot.children)) {
        if (-not $query) { continue }
        $existing = @($targetRoot.children | Where-Object name -eq $query.name) | Select-Object -First 1
        if (-not $query.isFolder -and $query.wiql -match '\[System\.(Id|Parent)\]\s*(=|<>|IN|NOT\s+IN|>|<)') {
            Add-MigrationReview "$($Plan.Source.name): query '$Parent/$($query.name)' requires numeric work item ID remapping; not imported."
            continue
        }
        if (-not $existing) {
            $body = @{ name = $query.name; isFolder = [bool]$query.isFolder }
            if (-not $query.isFolder) {
                if ([string]::IsNullOrWhiteSpace($query.wiql)) { throw "WIQL missing for '$Parent/$($query.name)'." }
                $body.wiql = $query.wiql
            }
            try {
                Invoke-MigrationApi Target POST "$($Plan.Target.id)/_apis/wit/queries/${encoded}?api-version=7.1" $body | Out-Null
            }
            catch {
                $message = Protect-MigrationText "$($Plan.Source.name): failed to create shared query or folder '$Parent/$($query.name)': $($_.Exception.Message)"
                $script:MigrationSummary.Errors.Add($message)
                Write-MigrationLog $message ERROR
                continue
            }
        }
        elseif (-not $query.isFolder -and $existing.wiql -ne $query.wiql) {
            Add-MigrationReview "$($Plan.Source.name): existing query '$Parent/$($query.name)' differs; not overwritten."
        }
        if ($query.isFolder) { Copy-MigrationQueries -Plan $Plan -Parent "$Parent/$($query.name)" }
    }
}

function Copy-MigrationPipelines {
    param([object]$Plan)
    $definitions = @(Get-MigrationItems Source "$($Plan.Source.id)/_apis/build/definitions?%24top=1000&api-version=7.1")
    foreach ($definition in $definitions) {
        $build = (Invoke-MigrationApi Source -Path "$($Plan.Source.id)/_apis/build/definitions/$($definition.id)?api-version=7.1").Data
        if ($build.process.type -ne 2 -or $build.repository.type -ne 'TfsGit') {
            Add-MigrationReview "$($Plan.Source.name): classic/external build '$($build.name)' needs dependency and credential remapping; not imported."
            continue
        }
        $repo = $script:MigrationRepositoryMap[[string]$build.repository.id]
        if (-not $repo) { throw "Missing target Git repository for YAML pipeline '$($build.name)'." }
        $variables = @{}
        foreach ($property in @($build.variables.PSObject.Properties)) {
            if ($property.Value.isSecret) {
                Add-MigrationReview "$($Plan.Source.name): secret variable '$($property.Name)' in pipeline '$($build.name)' must be recreated."
            }
            else { $variables[$property.Name] = $property.Value }
        }
        if (@($build.variableGroups).Count -gt 0) {
            Add-MigrationReview "$($Plan.Source.name): variable groups for '$($build.name)' must be rebound before enabling it."
        }
        $body = @{
            name = $build.name; path = $build.path; type = 'build'
            queueStatus = 'disabled'; triggers = @(); variables = $variables
            process = @{ type = 2; yamlFilename = $build.process.yamlFilename }
            repository = @{
                id = $repo.id; name = $repo.name; type = 'TfsGit'
                url = $repo.url; defaultBranch = $build.repository.defaultBranch
            }
        }
        $created = (Invoke-MigrationApi Target POST "$($Plan.Target.id)/_apis/build/definitions?api-version=7.1" $body).Data
        $verified = (Invoke-MigrationApi Target -Path "$($Plan.Target.id)/_apis/build/definitions/$($created.id)?api-version=7.1").Data
        if ($verified.queueStatus -ne 'disabled') { throw "Pipeline '$($build.name)' was not confirmed disabled." }
        Add-MigrationReview "$($Plan.Source.name): YAML pipeline '$($build.name)' imported DISABLED. Review YAML triggers/resources, pools, environments, service connections and permissions before enabling."
    }
    Add-MigrationReview "$($Plan.Source.name): classic Releases, task/variable groups, service connections, test plans/results, dashboards, branch policies, wikis, artifacts, extensions and run history are NOT copied by this script."
}

function Invoke-MigrationPullRequests {
    $reportPath = Join-Path $script:MigrationRunDirectory 'pull-requests.json'
    $statePath = Join-Path (Split-Path $script:MigrationScriptRoot -Parent) "pull-request-state-$($script:MigrationOrganizations.Source)-$($script:MigrationOrganizations.Target).json"
    $script:MigrationSummary.PullRequests = [ordered]@{
        ReportPath = $reportPath; StatePath = $statePath; ExitCode = $null; Counts = $null
    }
    Write-MigrationLog "Migrating eligible open pull requests. Report: $reportPath; state: $statePath"
    $global:LASTEXITCODE = $null
    & (Join-Path $script:MigrationScriptRoot 'migrate-pull-requests.ps1') `
        -SourceOrganization $script:MigrationOrganizations.Source -TargetOrganization $script:MigrationOrganizations.Target `
        -ReportPath $reportPath -StatePath $statePath -Apply -Confirm:$false *>&1 |
        ForEach-Object { Write-MigrationLog ([string]$_) }
    $exitCode = $LASTEXITCODE
    $script:MigrationSummary.PullRequests.ExitCode = $exitCode
    if ($exitCode -notin @(0, 1, 2)) { throw "Pull request migration failed (exit $exitCode). See pull-requests.json if available." }
    if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { throw 'Pull request migration did not produce its report.' }
    $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json -ErrorAction Stop
    if ($report.Mode -ne 'Apply' -or $report.SourceOrganization -ine $script:MigrationOrganizations.Source -or
        $report.TargetOrganization -ine $script:MigrationOrganizations.Target -or -not $report.PSObject.Properties['Results'] -or
        $null -eq $report.Results -or @($report.Results | Where-Object { $_.Status -notin @('Migrated', 'Existing', 'Manual', 'Historical', 'Failed') }).Count -gt 0) {
        throw 'Invalid pull request migration report.'
    }
    $counts = [ordered]@{}
    foreach ($status in @('Migrated', 'Existing', 'Manual', 'Historical', 'Failed')) {
        $counts[$status] = @($report.Results | Where-Object Status -eq $status).Count
    }
    $script:MigrationSummary.PullRequests.Counts = $counts
    $expectedCode = if ($counts.Failed -gt 0) { 1 } elseif ($counts.Manual -gt 0 -or $counts.Historical -gt 0) { 2 } else { 0 }
    if ($exitCode -ne $expectedCode) { throw 'Pull request migration exit code does not match its report.' }
    if ($exitCode -eq 1) { throw 'Pull request migration failed; see pull-requests.json and the persistent state before retrying.' }
    if ($exitCode -eq 2) { Add-MigrationReview 'Some pull requests require manual review; see pull-requests.json.' }
}

function Invoke-MigrationVerification {
    param([string]$ConfigurationPath)
    $jsonPath = Join-Path $script:MigrationRunDirectory 'verification.json'
    $markdownPath = Join-Path $script:MigrationRunDirectory 'verification.md'
    try {
        & (Join-Path $script:MigrationScriptRoot 'verification\verify-azure-devops-migration.ps1') `
            -SourceOrganization $script:MigrationOrganizations.Source `
            -TargetOrganization $script:MigrationOrganizations.Target `
            -ConfigurationPath $ConfigurationPath -ReportPath $jsonPath -MarkdownReportPath $markdownPath *>&1 |
            ForEach-Object { Write-MigrationLog ([string]$_) }
        if (-not (Test-Path -LiteralPath $jsonPath -PathType Leaf)) { throw 'The verifier did not produce its JSON report.' }
        $report = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($report.Summary.Overall -notin @('PASS', 'REVIEW', 'FAIL', 'INCONCLUSIVE')) { throw 'Invalid verifier result.' }
        $script:MigrationSummary.Verification = $report.Summary
        if ($report.Summary.Overall -in @('FAIL', 'INCONCLUSIVE')) {
            $script:MigrationSummary.Errors.Add("Final verification: $($report.Summary.Overall). See verification.json.")
        }
        elseif ($report.Summary.Overall -eq 'REVIEW') {
            Add-MigrationReview 'The final verifier requires manual review; see verification.json and verification.md.'
        }
    }
    catch {
        $message = Protect-MigrationText "Final verification could not complete: $($_.Exception.Message)"
        $script:MigrationSummary.Errors.Add($message)
        Write-MigrationLog $message ERROR
    }
    # The existing verifier also writes API error details to reports.
    foreach ($path in @($jsonPath, $markdownPath)) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $text = Get-Content -LiteralPath $path -Raw
            Set-Content -LiteralPath $path -Value (Protect-MigrationText $text) -Encoding utf8
        }
    }
}

function Get-MigrationExitCode {
    if ($script:MigrationSummary.Errors.Count -gt 0) { return 1 }
    if (-not $script:MigrationSummary.Verification) { return 1 }
    if ($script:MigrationSummary.ManualReview.Count -gt 0) { return 2 }
    return 0
}

function Test-MigrationResumeSummary {
    param([object]$Summary, [string]$SourceOrganization, [string]$TargetOrganization)
    return ($Summary.Source -eq $SourceOrganization -and $Summary.Target -eq $TargetOrganization -and
        $Summary.Status -eq 'FAIL' -and $Summary.Phase -like 'Structures and Git:*' -and
        $Summary.FinishedAt -and @($Summary.CompletedProjects).Count -eq 0 -and
        $null -ne $Summary.GitVerified)
}

function Find-MigrationResumeSummary {
    param([string]$LogDirectory, [string]$SourceOrganization, [string]$TargetOrganization)
    foreach ($directory in @(Get-ChildItem -LiteralPath $LogDirectory -Directory -Filter 'full-*' | Sort-Object Name -Descending)) {
        $path = Join-Path $directory.FullName 'summary.json'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try { $summary = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "Cannot read previous migration summary '$path': $($_.Exception.Message)" }
        if ($summary.Source -ne $SourceOrganization -or $summary.Target -ne $TargetOrganization) { continue }
        if ($summary.Status -eq 'FAIL' -and $summary.Phase -eq 'Preflight' -and $summary.FinishedAt -and
            @($summary.CompletedProjects).Count -eq 0) { continue }
        if (Test-MigrationResumeSummary $summary $SourceOrganization $TargetOrganization) { return $path }
        throw "The latest migration summary for this destination is not safe for automatic resume: '$path'."
    }
    return $null
}

function Invoke-OrganizationMigration {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [string]$SourceOrganization = 'gillesgazdemo',
        [string]$TargetOrganization = 'migrateSample2',
        [string]$ConfigurationPath = (Join-Path $PSScriptRoot 'configuration.json'),
        [string]$MigrationToolPath = 'devopsmigration.exe',
        [string]$LogDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs'),
        [switch]$IgnoreMissingLfs,
        [switch]$UseAzureReposImport,
        [switch]$AutoGenerateFieldMappings,
        [string]$ResumeFromSummary
    )
    $ErrorActionPreference = 'Stop'
    $LogDirectory = [IO.Path]::GetFullPath($LogDirectory)
    $ConfigurationPath = [IO.Path]::GetFullPath($ConfigurationPath)
    if ($SourceOrganization -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$' -or $TargetOrganization -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$') {
        throw 'Supply organization names, not URLs.'
    }
    if ($SourceOrganization -eq $TargetOrganization) { throw 'Source and target must be different organizations.' }
    $action = 'Migrate or resume a compatible interrupted run, including eligible open pull requests; keep pipelines disabled'
    if (-not $PSCmdlet.ShouldProcess("$SourceOrganization -> $TargetOrganization", $action)) { return 0 }

    $script:MigrationScriptRoot = $PSScriptRoot
    $script:MigrationSecrets = @()
    $script:MigrationOrganizations = @{ Source = $SourceOrganization; Target = $TargetOrganization }
    $script:MigrationHeaders = @{}
    $script:MigrationRepositoryMap = @{}
    $script:MigrationResumeVerifiedRepositories = @()
    $script:MigrationSummary = [ordered]@{
        Source = $SourceOrganization; Target = $TargetOrganization
        StartedAt = (Get-Date).ToString('o'); FinishedAt = $null; Status = 'RUNNING'
        Phase = 'Preflight'; CompletedProjects = [System.Collections.Generic.List[string]]::new()
        GitVerified = [System.Collections.Generic.List[string]]::new()
        LfsMissing = [System.Collections.Generic.List[object]]::new()
        Errors = [System.Collections.Generic.List[string]]::new()
        ManualReview = [System.Collections.Generic.List[string]]::new(); Verification = $null; PullRequests = $null
    }
    $script:MigrationRunDirectory = Join-Path $LogDirectory ("full-{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:MigrationRunDirectory -ErrorAction Stop | Out-Null
    $script:MigrationLog = Join-Path $script:MigrationRunDirectory 'migration.log'
    $savedGitEnvironment = @{}
    $canVerify = $false
    $runConfig = $null
    try {
        Write-MigrationLog "Starting $SourceOrganization -> $TargetOrganization. No source writes; no deletion of pre-existing destination resources."
        $patNames = @{
            Source = 'MigrationTools__Endpoints__Source__Authentication__AccessToken'
            Target = 'MigrationTools__Endpoints__Target__Authentication__AccessToken'
        }
        foreach ($side in @('Source', 'Target')) {
            $pat = [Environment]::GetEnvironmentVariable($patNames[$side], 'Process')
            if ([string]::IsNullOrWhiteSpace($pat)) { throw "Missing environment variable '$($patNames[$side])'. No PAT will be requested interactively." }
            $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$pat"))
            $script:MigrationSecrets += @($pat, $basic, [Uri]::EscapeDataString($pat))
            $script:MigrationHeaders[$side] = @{ Authorization = "Basic $basic" }
        }
        foreach ($tool in @('git', 'git-lfs', $MigrationToolPath)) { Get-Command $tool -ErrorAction Stop | Out-Null }
        if ($UseAzureReposImport) {
            Get-Command az -ErrorAction Stop | Out-Null
            Invoke-MigrationNative az @('extension', 'show', '--name', 'azure-devops', '--output', 'none', '--only-show-errors')
        }
        $MigrationToolPath = (Get-Command $MigrationToolPath -ErrorAction Stop).Source
        foreach ($path in @($ConfigurationPath, (Join-Path $PSScriptRoot 'verification\verify-azure-devops-migration.ps1'),
            (Join-Path $PSScriptRoot 'migrate-pull-requests.ps1'), (Join-Path $PSScriptRoot 'verification\verify-workitem-links.ps1'))) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required file not found: $path" }
        }
        $template = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
        if (-not $template.MigrationTools.Endpoints.Source -or -not $template.MigrationTools.Endpoints.Target) { throw 'Missing source/target endpoints in the configuration.' }
        foreach ($endpoint in @($template.MigrationTools.Endpoints.Source, $template.MigrationTools.Endpoints.Target)) {
            if ($endpoint.Authentication.AccessToken) { throw 'Remove stored AccessToken values from the configuration. Use environment variables only.' }
        }
        $processors = @($template.MigrationTools.Processors | Where-Object Enabled)
        if ($processors.Count -ne 1 -or $processors[0].ProcessorType -ne 'TfsWorkItemMigrationProcessor') {
            throw 'The template must enable only TfsWorkItemMigrationProcessor.'
        }
        $fieldMaps = @()
        if ($template.MigrationTools.CommonTools.FieldMappingTool.Enabled) {
            $fieldMaps = @($template.MigrationTools.CommonTools.FieldMappingTool.FieldMaps)
        }
        $typeMaps = @{}
        $typeMappingTool = $template.MigrationTools.CommonTools.WorkItemTypeMappingTool
        if ($typeMappingTool -and $typeMappingTool.Enabled) {
            foreach ($mapping in $typeMappingTool.Mappings.PSObject.Properties) {
                if ([string]::IsNullOrWhiteSpace($mapping.Name) -or [string]::IsNullOrWhiteSpace([string]$mapping.Value)) {
                    throw 'Work item type mapping names must not be empty.'
                }
                $typeMaps[$mapping.Name] = [string]$mapping.Value
            }
        }
        $gitEnvironment = @{
            GIT_CONFIG_COUNT = '3'
            GIT_CONFIG_KEY_0 = "http.https://dev.azure.com/$SourceOrganization/.extraheader"
            GIT_CONFIG_VALUE_0 = "AUTHORIZATION: $($script:MigrationHeaders.Source.Authorization)"
            GIT_CONFIG_KEY_1 = "http.https://dev.azure.com/$TargetOrganization/.extraheader"
            GIT_CONFIG_VALUE_1 = "AUTHORIZATION: $($script:MigrationHeaders.Target.Authorization)"
            GIT_CONFIG_KEY_2 = 'credential.helper'; GIT_CONFIG_VALUE_2 = ''
            GIT_TERMINAL_PROMPT = '0'
        }
        foreach ($key in $gitEnvironment.Keys) {
            $savedGitEnvironment[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
            [Environment]::SetEnvironmentVariable($key, $gitEnvironment[$key], 'Process')
        }
        $sourceProjects = @(Get-MigrationItems Source '_apis/projects?stateFilter=wellFormed&%24top=1000&api-version=7.1')
        if ($sourceProjects.Count -eq 0) { throw 'No source projects are visible to the source PAT.' }
        $targetProjects = @(Get-MigrationItems Target '_apis/projects?stateFilter=all&%24top=1000&api-version=7.1')
        if ($targetProjects.Count -gt 0 -and -not $ResumeFromSummary) {
            $ResumeFromSummary = Find-MigrationResumeSummary $LogDirectory $SourceOrganization $TargetOrganization
            if (-not $ResumeFromSummary) {
                throw 'Destination is not empty: projects exist and no compatible interrupted run was found. No cloud changes were made.'
            }
            Write-MigrationLog "Automatically selected previous migration summary: $ResumeFromSummary"
        }
        $targetFields = @(Get-MigrationItems Target '_apis/wit/fields?api-version=7.1')
        if ($ResumeFromSummary) {
            if (-not (Test-Path -LiteralPath $ResumeFromSummary -PathType Leaf)) { throw 'Resume summary not found.' }
            $previous = Get-Content -LiteralPath $ResumeFromSummary -Raw | ConvertFrom-Json -ErrorAction Stop
            if (-not (Test-MigrationResumeSummary $previous $SourceOrganization $TargetOrganization)) {
                throw 'Resume summary must describe a finished failed Git-phase run for these organizations, before work item migration.'
            }
            $script:MigrationResumeVerifiedRepositories = @($previous.GitVerified)
            $plans = @(Get-MigrationResumePlans -SourceProjects $sourceProjects -TargetProjects $targetProjects)
        }
        else {
            if ($targetProjects.Count -gt 0) { throw 'Destination is not empty: projects exist. No cloud changes were made.' }
            $targetProcesses = @(Get-MigrationItems Target '_apis/work/processes?api-version=7.1')
            $customProcesses = @($targetProcesses | Where-Object {
                $_.customizationType -ne 'system' -or
                ($_.parentProcessTypeId -and $_.parentProcessTypeId -ne [guid]::Empty.ToString())
            })
            if ($customProcesses.Count -gt 0) { throw 'Destination is not empty: non-system processes exist. No cloud changes were made.' }
            $customFields = @($targetFields | Where-Object { $_.referenceName -like 'Custom.*' })
            if ($customFields.Count -gt 0) { throw 'Destination is not empty: custom fields exist. No cloud changes were made.' }
        }

        if ($AutoGenerateFieldMappings) {
            if ($ResumeFromSummary) {
                throw 'Automatic field mapping is unavailable during resume; reuse verification.configuration.json from the previous run with -ConfigurationPath.'
            }
            $script:MigrationSummary.Phase = 'Generating field mappings'
            Add-GeneratedMigrationFieldMappings -Template $template -SourceProjects $sourceProjects -TargetFields $targetFields
            $fieldMaps = if ($template.MigrationTools.CommonTools.FieldMappingTool.Enabled) {
                @($template.MigrationTools.CommonTools.FieldMappingTool.FieldMaps)
            } else { @() }
        }
        $template.MigrationTools.Endpoints.Source.Collection = "https://dev.azure.com/$SourceOrganization/"
        $template.MigrationTools.Endpoints.Target.Collection = "https://dev.azure.com/$TargetOrganization/"
        $verificationConfig = Join-Path $script:MigrationRunDirectory 'verification.configuration.json'
        $template | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $verificationConfig -Encoding utf8
        $runConfig = $verificationConfig
        $canVerify = $true
        if (-not $ResumeFromSummary) {
            $script:MigrationSummary.Phase = 'Creating projects and processes'
            $plans = @(New-MigrationProjects $sourceProjects)
        }
        $script:MigrationSummary.Phase = 'Preparing process fields and states'
        Initialize-MigrationProcesses -Plans $plans -FieldMaps $fieldMaps -TypeMaps $typeMaps
        foreach ($plan in $plans) {
            $script:MigrationSummary.Phase = "Structures and Git: $($plan.Source.name)"
            Write-MigrationLog $script:MigrationSummary.Phase
            Copy-MigrationNodes $plan areas
            Copy-MigrationNodes $plan iterations
            Copy-MigrationTeams $plan
            Copy-MigrationRepositories $plan -IgnoreMissingLfs:$IgnoreMissingLfs -Resume:([bool]$ResumeFromSummary) -UseAzureReposImport:$UseAzureReposImport
        }
        foreach ($plan in $plans) {
            $script:MigrationSummary.Phase = "Work items: $($plan.Source.name)"
            Write-MigrationLog $script:MigrationSummary.Phase
            $template.MigrationTools.Endpoints.Source.Collection = "https://dev.azure.com/$SourceOrganization/"
            $template.MigrationTools.Endpoints.Source.Project = $plan.Source.name
            $template.MigrationTools.Endpoints.Target.Collection = "https://dev.azure.com/$TargetOrganization/"
            $template.MigrationTools.Endpoints.Target.Project = $plan.Target.name
            $template.MigrationTools.Endpoints.Target.ReflectedWorkItemIdField = 'Custom.ReflectedWorkItemId'
            $projectConfig = Join-Path $script:MigrationRunDirectory "$($plan.Source.id).configuration.json"
            $template | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $projectConfig -Encoding utf8
            # Keep third-party tool log files in this run directory, not beside the script.
            Push-Location $script:MigrationRunDirectory
            try { Invoke-MigrationNative $MigrationToolPath @('execute', '--config', $projectConfig) -FailOnErrorOutput }
            finally { Pop-Location }
            $script:MigrationSummary.Phase = "Queries and pipelines: $($plan.Source.name)"
            $projectErrorCount = $script:MigrationSummary.Errors.Count
            Copy-MigrationQueries $plan
            Copy-MigrationPipelines $plan
            if ($script:MigrationSummary.Errors.Count -eq $projectErrorCount) {
                $script:MigrationSummary.CompletedProjects.Add($plan.Source.name)
            }
        }
        $script:MigrationSummary.Phase = 'Pull requests'
        Invoke-MigrationPullRequests
    }
    catch {
        $message = Protect-MigrationText $_.Exception.Message
        $script:MigrationSummary.Errors.Add("$($script:MigrationSummary.Phase): $message")
        Write-MigrationLog "Stopped: $message" ERROR
    }
    finally {
        try {
            if ($canVerify) {
                Write-MigrationLog 'Running final read-only verification, including after a migration failure.'
                if (-not $runConfig) { $runConfig = $ConfigurationPath }
                Invoke-MigrationVerification -ConfigurationPath $runConfig
            }
            $code = Get-MigrationExitCode
            $script:MigrationSummary.Status = switch ($code) { 0 { 'PASS' } 1 { 'FAIL' } 2 { 'REVIEW' } }
            $script:MigrationSummary.FinishedAt = (Get-Date).ToString('o')
            $summaryPath = Join-Path $script:MigrationRunDirectory 'summary.json'
            $summaryJson = $script:MigrationSummary | ConvertTo-Json -Depth 30
            Set-Content -LiteralPath $summaryPath -Value (Protect-MigrationText $summaryJson) -Encoding utf8
            Write-MigrationLog "Result: $($script:MigrationSummary.Status) (exit $code). Summary: $summaryPath"
            # Sanitize text logs written directly by the external migration tool.
            foreach ($file in @(Get-ChildItem -LiteralPath $script:MigrationRunDirectory -Recurse -File |
                Where-Object { $_.Extension -in @('.log', '.txt', '.json', '.md') -and $_.FullName -notlike '*\git\*' })) {
                $text = Get-Content -LiteralPath $file.FullName -Raw
                if ($null -ne $text) { Set-Content -LiteralPath $file.FullName -Value (Protect-MigrationText $text) -Encoding utf8 }
            }
        }
        finally {
            foreach ($key in $savedGitEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($key, $savedGitEnvironment[$key], 'Process')
            }
            $pat = $null
            $basic = $null
            $script:MigrationHeaders = $null
            $script:MigrationSecrets = @()
        }
    }
    return $code
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-OrganizationMigration @PSBoundParameters)
}

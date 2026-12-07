#requires -Version 7.2
<#
.SYNOPSIS
Copies the current PartsUnlimited work-item snapshot using REST, with a read-only source PAT.
.DESCRIPTION
Fixed scope: gillesgazdemo/PartsUnlimited to migratedemo12/PartsUnlimited.
Preflight only unless -Apply is supplied. Does not use Migration Tools, bypass rules,
modify the source, or migrate history, comments, identities, Git, or test management.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [switch]$Apply,
    [string]$LogDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs'),
    [string]$StatePath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'migration-logs\partsunlimited-rest.state.json')
)

. (Join-Path $PSScriptRoot 'verification\verify-workitem-links.ps1') `
    -SourceOrganization 'gillesgazdemo' -TargetOrganization 'migratedemo12'

function Get-SnapshotMarker {
    param([int]$Id)
    return "https://dev.azure.com/gillesgazdemo/PartsUnlimited/_workitems/edit/$Id"
}

function Save-SnapshotState {
    $path = [IO.Path]::GetFullPath($StatePath)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, (ConvertTo-Json -InputObject $script:SnapshotState -Depth 30), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporary, $path, $true)
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Invoke-SnapshotWrite {
    param(
        [ValidateSet('POST', 'PATCH')][string]$Method,
        [string]$Path,
        [object]$Body,
        [string]$InFile
    )
    if ($Path -notmatch '^PartsUnlimited/_apis/wit/(?:workitems|attachments)/') {
        throw 'Only PartsUnlimited target work-item and attachment writes are allowed.'
    }
    if (-not $script:SnapshotApply -and $Path -notmatch '[?&]validateOnly=true(?:&|$)') {
        throw 'Target writes require -Apply.'
    }
    $arguments = @{
        Uri = "https://dev.azure.com/migratedemo12/$Path"
        Method = $Method; Headers = $script:LinkHeaders.Target
        TimeoutSec = 120; ErrorAction = 'Stop'; MaximumRedirection = 0
    }
    if ($InFile) { $arguments.InFile = $InFile; $arguments.ContentType = 'application/octet-stream' }
    else {
        $arguments.Body = ConvertTo-Json -InputObject @($Body) -Depth 50 -Compress
        $arguments.ContentType = 'application/json-patch+json'
    }
    try { return Invoke-RestMethod @arguments }
    catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        throw "Target $Method failed (HTTP $status). No write was retried; its outcome may be uncertain. Inspect the target and rerun preflight."
    }
}

function New-SnapshotFieldPlan {
    param([object]$Item, [hashtable]$Fields, [hashtable]$TypeFields)

    $patch = [System.Collections.Generic.List[object]]::new()
    $omissions = [System.Collections.Generic.List[string]]::new()
    $automatic = @(
        'System.Id', 'System.Rev', 'System.TeamProject', 'System.WorkItemType',
        'System.CreatedDate', 'System.CreatedBy', 'System.ChangedDate', 'System.ChangedBy',
        'System.AuthorizedDate', 'System.AuthorizedAs', 'System.RevisedDate', 'System.Watermark',
        'System.History', 'System.Reason', 'System.Parent', 'System.NodeName',
        'System.AreaId', 'System.IterationId', 'Custom.ReflectedWorkItemId'
    )
    foreach ($property in $Item.fields.PSObject.Properties) {
        $name = $property.Name
        if ($name -in $automatic) { continue }
        if (-not $Fields.ContainsKey($name) -or -not $TypeFields.ContainsKey($name) -or
            $Fields[$name].readOnly -or $Fields[$name].isIdentity) {
            $omissions.Add($name)
            continue
        }
        $escaped = $name.Replace('~', '~0').Replace('/', '~1')
        $patch.Add(@{ op = 'add'; path = "/fields/$escaped"; value = $property.Value })
    }
    if (-not ($patch | Where-Object path -eq '/fields/System.Title')) { throw "Work item $($Item.id) has no compatible title field." }
    if (-not $TypeFields.ContainsKey('Custom.ReflectedWorkItemId')) { throw 'Target work-item type is missing Custom.ReflectedWorkItemId.' }
    $patch.Add(@{ op = 'add'; path = '/fields/Custom.ReflectedWorkItemId'; value = (Get-SnapshotMarker $Item.id) })
    return @{ Patch = $patch.ToArray(); Omitted = $omissions.ToArray() }
}

function Assert-SnapshotFields {
    param([object]$Target, [object[]]$Patch, [string]$Type)
    if ($Target.fields.'System.TeamProject' -ne 'PartsUnlimited' -or $Target.fields.'System.WorkItemType' -ne $Type) {
        throw "Target item $($Target.id) has an unexpected project or type."
    }
    foreach ($operation in $Patch) {
        $name = $operation.path.Substring(8).Replace('~1', '/').Replace('~0', '~')
        if ([string]$Target.fields.$name -cne [string]$operation.value) {
            throw "Target item $($Target.id) differs in $name. Existing fields will not be overwritten."
        }
    }
}

function Get-SnapshotAttachmentPath {
    param([string]$Side, [string]$Url)
    $organization = if ($Side -eq 'Source') { 'gillesgazdemo' } else { 'migratedemo12' }
    if ($Url -notmatch "^https://dev\.azure\.com/$organization/(?:[^/?#]+/)?_apis/wit/attachments/([0-9a-f-]{36})(?:\?.*)?$") {
        throw 'Attachment URL is not a trusted endpoint for this migration.'
    }
    return "PartsUnlimited/_apis/wit/attachments/$($Matches[1])?api-version=7.1"
}

function Copy-SnapshotAttachment {
    param([string]$Url, [string]$Name)
    $sourcePath = Get-SnapshotAttachmentPath Source $Url
    if ($script:SnapshotState.Attachments.ContainsKey($Url)) {
        $cached = $script:SnapshotState.Attachments[$Url]
        $null = Get-SnapshotAttachmentPath Target $cached.Url
        if ((Get-LinkAttachmentHash Target $cached.Url) -cne $cached.Hash) { throw 'Checkpoint attachment hash does not match the target.' }
        return $cached
    }
    $temporary = Join-Path $script:SnapshotRunDirectory ("attachment-$([guid]::NewGuid().ToString('N')).tmp")
    try {
        # A redirect must never forward the source PAT to another host.
        try {
            Invoke-WebRequest -Uri "https://dev.azure.com/gillesgazdemo/$sourcePath" -Headers $script:LinkHeaders.Source `
                -OutFile $temporary -TimeoutSec 120 -MaximumRedirection 0 -ErrorAction Stop
        }
        catch { throw 'Source attachment download failed. No upload was attempted.' }
        if ((Get-Item -LiteralPath $temporary).Length -gt 60MB) { throw 'Attachment exceeds this script''s 60 MiB upload limit.' }
        $hash = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256).Hash
        $upload = Invoke-SnapshotWrite POST "PartsUnlimited/_apis/wit/attachments/?fileName=$([Uri]::EscapeDataString($Name))&api-version=7.1" -InFile $temporary
        $null = Get-SnapshotAttachmentPath Target $upload.url
        $entry = @{ Url = [string]$upload.url; Hash = $hash }
        $script:SnapshotState.Attachments[$Url] = $entry
        Save-SnapshotState
        if ((Get-LinkAttachmentHash Target $entry.Url) -cne $hash) { throw 'Uploaded attachment hash does not match the source.' }
        return $entry
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Get-SnapshotRelationPlan {
    param([object]$Item, [hashtable]$SourceIds)
    $internal = [System.Collections.Generic.List[object]]::new()
    $attachments = [System.Collections.Generic.List[object]]::new()
    $omitted = [System.Collections.Generic.List[string]]::new()
    foreach ($relation in @($Item.relations)) {
        if ($null -eq $relation) { continue }
        if ($relation.rel -eq 'AttachedFile') {
            $null = Get-SnapshotAttachmentPath Source $relation.url
            if ([string]::IsNullOrWhiteSpace($relation.attributes.name)) { throw "Attachment on item $($Item.id) has no name." }
            $attachments.Add($relation)
        }
        elseif ($relation.rel -like 'System.LinkTypes.*' -and
            $relation.url -match '^https://dev\.azure\.com/gillesgazdemo/(?:[^/?#]+/)?_apis/wit/workItems/(\d+)$' -and
            $SourceIds.ContainsKey([string][int]$Matches[1])) {
            $internal.Add(@{ Relation = $relation; SourceId = [int]$Matches[1] })
        }
        else { $omitted.Add([string]$relation.rel) }
    }
    return @{ Internal = $internal.ToArray(); Attachments = $attachments.ToArray(); Omitted = $omitted.ToArray() }
}

function Add-SnapshotRelation {
    param([int]$TargetId, [string]$Relation, [string]$Url, [string]$Name)
    $target = (Invoke-LinkApi Target GET "PartsUnlimited/_apis/wit/workitems/${TargetId}?%24expand=relations&api-version=7.1").Data
    if (@($target.relations | Where-Object { $_.rel -eq $Relation -and $_.url -ieq $Url }).Count -gt 0) { return }
    $value = @{ rel = $Relation; url = $Url }
    if ($Name) { $value.attributes = @{ name = $Name } }
    $patch = @(
        @{ op = 'test'; path = '/rev'; value = [int]$target.rev }
        @{ op = 'add'; path = '/relations/-'; value = $value }
    )
    $null = Invoke-SnapshotWrite PATCH "PartsUnlimited/_apis/wit/workitems/${TargetId}?suppressNotifications=true&api-version=7.1" $patch
}

function Invoke-PartsUnlimitedRestMigration {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()
    $ErrorActionPreference = 'Stop'
    $script:SnapshotApply = [bool]$Apply
    $script:LinkOrganizations = @{ Source = 'gillesgazdemo'; Target = 'migratedemo12' }
    $script:LinkHeaders = @{}
    $secrets = [System.Collections.Generic.List[string]]::new()
    $stateLock = $null
    $script:SnapshotRunDirectory = Join-Path ([IO.Path]::GetFullPath($LogDirectory)) ("partsunlimited-rest-{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = [IO.Directory]::CreateDirectory($script:SnapshotRunDirectory)
    $report = [ordered]@{
        Source = 'gillesgazdemo/PartsUnlimited'; Target = 'migratedemo12/PartsUnlimited'
        Mode = if ($Apply) { 'Apply' } else { 'Preflight' }; Status = 'RUNNING'
        Scope = 'Current compatible fields, internal work-item links and attached files only.'
        Limits = @('No history or comments.', 'No original IDs, authors or timestamps.', 'No identity fields, test plans/suites, test results or Git artifacts.',
            'No process/schema changes or rule bypass.', 'Inline attachment URLs and IDs embedded in HTML, test steps or other text are not rewritten.',
            'Source must remain frozen through preflight, apply and verification.', 'Failed uploads may leave unlinked target attachments; no automatic deletion.')
        SourceItems = 0; Created = 0; Verified = 0
        WorkItems = [System.Collections.Generic.List[object]]::new()
        ManualReview = [System.Collections.Generic.List[object]]::new()
        Error = $null
    }
    try {
        $lockPath = [IO.Path]::GetFullPath($StatePath) + '.lock'
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($lockPath))
        try { $stateLock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch { throw 'Cannot lock the checkpoint. Another migration may be running, or the checkpoint directory is not writable.' }
        foreach ($side in @('Source', 'Target')) {
            $variable = "MigrationTools__Endpoints__${side}__Authentication__AccessToken"
            $pat = [Environment]::GetEnvironmentVariable($variable, 'Process')
            if ([string]::IsNullOrWhiteSpace($pat)) { $pat = Read-Host "$side PAT ($($script:LinkOrganizations[$side]))" -MaskInput }
            if ([string]::IsNullOrWhiteSpace($pat)) { throw "$side PAT is required." }
            $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$pat"))
            $secrets.Add($pat); $secrets.Add($encoded)
            $script:LinkHeaders[$side] = @{ Authorization = "Basic $encoded" }
        }
        $script:SnapshotState = @{
            Version = 1; Source = $report.Source; Target = $report.Target; Items = @{}; Attachments = @{}
        }
        if (Test-Path -LiteralPath $StatePath) {
            $script:SnapshotState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
            if ($script:SnapshotState.Version -ne 1 -or $script:SnapshotState.Source -cne $report.Source -or
                $script:SnapshotState.Target -cne $report.Target -or $script:SnapshotState.Items -isnot [System.Collections.IDictionary] -or
                $script:SnapshotState.Attachments -isnot [System.Collections.IDictionary]) { throw 'Invalid or unrelated REST snapshot state file.' }
        }
        $source = @(Get-LinkWorkItems Source PartsUnlimited)
        $target = @(Get-LinkWorkItems Target PartsUnlimited)
        $report.SourceItems = $source.Count
        if ($source.Count -eq 0) { throw 'No source work items were returned. No migration will be performed.' }
        $sourceIds = @{}
        foreach ($item in $source) {
            if ($item.fields.'System.WorkItemType' -in @('Test Plan', 'Test Suite')) {
                $report.ManualReview.Add(@{ SourceId = $item.id; OmittedType = $item.fields.'System.WorkItemType' })
            }
            else { $sourceIds[[string]$item.id] = $item }
        }
        if ($sourceIds.Count -eq 0) { throw 'No supported source work items were returned.' }
        $existing = @{}
        foreach ($item in $target) {
            $marker = [string]$item.fields.'Custom.ReflectedWorkItemId'
            if ($marker -notmatch '^https://dev\.azure\.com/gillesgazdemo/PartsUnlimited/_workitems/edit/(\d+)$') {
                throw "Target item $($item.id) does not belong to this REST snapshot. No existing item will be overwritten."
            }
            $id = [string][int]$Matches[1]
            if (-not $sourceIds.ContainsKey($id) -or $existing.ContainsKey($id)) { throw 'Unknown or duplicate reflected source ID in target.' }
            $existing[$id] = $item
        }
        foreach ($id in $script:SnapshotState.Items.Keys) {
            if (-not $sourceIds.ContainsKey($id) -or -not $existing.ContainsKey($id) -or
                [int]$existing[$id].id -ne [int]$script:SnapshotState.Items[$id].TargetId) {
                throw 'Checkpoint and target inventory disagree. No automatic recreation will be attempted.'
            }
        }
        $fields = @{}
        foreach ($field in @((Invoke-LinkApi Target GET 'PartsUnlimited/_apis/wit/fields?api-version=7.1').Data.value)) { $fields[$field.referenceName] = $field }
        $typeFields = @{}
        $plans = [System.Collections.Generic.List[object]]::new()
        foreach ($id in @($sourceIds.Keys | Sort-Object { [int]$_ })) {
            $item = $sourceIds[$id]
            $type = [string]$item.fields.'System.WorkItemType'
            $typePath = [Uri]::EscapeDataString($type)
            if (-not $typeFields.ContainsKey($type)) {
                $typeFields[$type] = @{}
                foreach ($field in @((Invoke-LinkApi Target GET "PartsUnlimited/_apis/wit/workitemtypes/$typePath/fields?api-version=7.1").Data.value)) {
                    $typeFields[$type][$field.referenceName] = $field
                }
            }
            $fieldPlan = New-SnapshotFieldPlan $item $fields $typeFields[$type]
            $relations = Get-SnapshotRelationPlan $item $sourceIds
            $fingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $item -Depth 100 -Compress))))
            if ($script:SnapshotState.Items.ContainsKey($id) -and $script:SnapshotState.Items[$id].Fingerprint -cne $fingerprint) {
                throw "Source item $id changed since the checkpoint. Freeze the source and review before continuing."
            }
            if ($existing.ContainsKey($id)) { Assert-SnapshotFields $existing[$id] $fieldPlan.Patch $type }
            else {
                $null = Invoke-SnapshotWrite POST "PartsUnlimited/_apis/wit/workitems/`$${typePath}?validateOnly=true&api-version=7.1" $fieldPlan.Patch
            }
            if ($fieldPlan.Omitted.Count -gt 0 -or $relations.Omitted.Count -gt 0) {
                $report.ManualReview.Add(@{ SourceId = [int]$id; OmittedFields = $fieldPlan.Omitted; OmittedRelations = $relations.Omitted })
            }
            $plans.Add(@{ Id = $id; Item = $item; Type = $type; TypePath = $typePath; Fields = $fieldPlan.Patch; Relations = $relations; Fingerprint = $fingerprint })
            $report.WorkItems.Add(@{ SourceId = [int]$id; Type = $type; TargetId = if ($existing.ContainsKey($id)) { [int]$existing[$id].id } else { $null } })
        }
        if (-not $Apply) { $report.Status = 'PREFLIGHT_PASS'; return 0 }
        if (-not $PSCmdlet.ShouldProcess($report.Target, "Create or resume $($plans.Count) current-state work items using REST")) {
            $report.Status = 'NOT_APPLIED'; return 0
        }
        foreach ($plan in $plans) {
            if (-not $existing.ContainsKey($plan.Id)) {
                $created = Invoke-SnapshotWrite POST "PartsUnlimited/_apis/wit/workitems/`$$($plan.TypePath)?suppressNotifications=true&api-version=7.1" $plan.Fields
                if ([int]$created.id -le 0) { throw 'Target create response contains no work-item ID; inspect the target before retrying.' }
                $existing[$plan.Id] = $created
                $report.Created++
            }
            $script:SnapshotState.Items[$plan.Id] = @{ TargetId = [int]$existing[$plan.Id].id; Fingerprint = $plan.Fingerprint }
            ($report.WorkItems | Where-Object SourceId -eq ([int]$plan.Id)).TargetId = [int]$existing[$plan.Id].id
            Save-SnapshotState
        }
        foreach ($plan in $plans) {
            $targetId = [int]$existing[$plan.Id].id
            foreach ($link in $plan.Relations.Internal) {
                $url = "https://dev.azure.com/migratedemo12/_apis/wit/workItems/$($existing[[string]$link.SourceId].id)"
                Add-SnapshotRelation $targetId $link.Relation.rel $url
            }
            foreach ($attachment in $plan.Relations.Attachments) {
                $entry = Copy-SnapshotAttachment $attachment.url $attachment.attributes.name
                Add-SnapshotRelation $targetId AttachedFile $entry.Url $attachment.attributes.name
            }
        }
        foreach ($plan in $plans) {
            $targetId = [int]$existing[$plan.Id].id
            $actual = (Invoke-LinkApi Target GET "PartsUnlimited/_apis/wit/workitems/${targetId}?%24expand=relations&api-version=7.1").Data
            Assert-SnapshotFields $actual $plan.Fields $plan.Type
            foreach ($link in $plan.Relations.Internal) {
                $linkedId = [int]$existing[[string]$link.SourceId].id
                if (@($actual.relations | Where-Object {
                    $_.rel -eq $link.Relation.rel -and $_.url -match "/_apis/wit/workItems/$linkedId$"
                }).Count -ne 1) { throw "Internal relation verification failed for source item $($plan.Id)." }
            }
            foreach ($attachment in $plan.Relations.Attachments) {
                $entry = $script:SnapshotState.Attachments[$attachment.url]
                if (@($actual.relations | Where-Object { $_.rel -eq 'AttachedFile' -and $_.url -ieq $entry.Url -and $_.attributes.name -eq $attachment.attributes.name }).Count -ne 1 -or
                    (Get-LinkAttachmentHash Source $attachment.url) -cne $entry.Hash -or
                    (Get-LinkAttachmentHash Target $entry.Url) -cne $entry.Hash) { throw "Attachment verification failed for source item $($plan.Id)." }
            }
            $currentSource = (Invoke-LinkApi Source GET "PartsUnlimited/_apis/wit/workitems/$($plan.Id)?api-version=7.1").Data
            if ([int]$currentSource.rev -ne [int]$plan.Item.rev) { throw "Source item $($plan.Id) changed during migration." }
            $report.Verified++
        }
        $finalSourceIds = @((Get-LinkWorkItems Source PartsUnlimited).id | Sort-Object)
        if (($finalSourceIds -join ',') -cne (($source.id | Sort-Object) -join ',')) { throw 'Source work-item inventory changed during migration.' }
        $finalTargetIds = @((Get-LinkWorkItems Target PartsUnlimited).id | Sort-Object)
        $expectedTargetIds = @($existing.Values.id | Sort-Object)
        if (($finalTargetIds -join ',') -cne ($expectedTargetIds -join ',')) { throw 'Target work-item inventory changed unexpectedly during migration.' }
        $report.Status = 'SNAPSHOT_VERIFIED_WITH_LIMITATIONS'
        return 0
    }
    catch {
        $message = $_.Exception.Message
        foreach ($secret in $secrets) { $message = $message.Replace($secret, '[REDACTED]') }
        $report.Error = $message; $report.Status = 'FAIL'
        Write-Warning $message
        return 1
    }
    finally {
        $script:LinkHeaders.Clear()
        $secrets.Clear()
        $pat = $null; $encoded = $null
        if ($null -ne $stateLock) { $stateLock.Dispose() }
        $jsonPath = Join-Path $script:SnapshotRunDirectory 'report.json'
        $report | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $jsonPath -Encoding utf8 -WhatIf:$false
        $markdown = @(
            '# PartsUnlimited REST snapshot migration'
            ''
            "- Status: **$($report.Status)**"
            "- Mode: $($report.Mode)"
            "- Source: $($report.Source)"
            "- Target: $($report.Target)"
            "- Source items: $($report.SourceItems); created this run: $($report.Created); verified: $($report.Verified)"
            ''
            '## Scope and limitations'
            $report.Scope
            ($report.Limits | ForEach-Object { "- $_" })
            ''
            "Manual-review entries: $($report.ManualReview.Count). See report.json for source IDs and omitted field/relation names."
            ''
            '## Work-item ID mapping'
            '| Source ID | Type | Target ID |'
            '| --- | --- | --- |'
            ($report.WorkItems | ForEach-Object { "| $($_.SourceId) | $($_.Type.Replace('|', '\|')) | $($_.TargetId) |" })
            ''
            '## Items requiring manual review'
            '| Source ID | Excluded type | Excluded fields | Excluded relations |'
            '| --- | --- | --- | --- |'
            ($report.ManualReview | ForEach-Object {
                "| $($_.SourceId) | $($_.OmittedType) | $(($_.OmittedFields -join ', ').Replace('|', '\|')) | $(($_.OmittedRelations -join ', ').Replace('|', '\|')) |"
            })
            $(if ($report.Error) { "`n## Failure`n$($report.Error)" })
        )
        $markdown | Set-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.md') -Encoding utf8 -WhatIf:$false
        Write-Host "Result: $($report.Status). Report: $jsonPath"
    }
}

if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-PartsUnlimitedRestMigration) }

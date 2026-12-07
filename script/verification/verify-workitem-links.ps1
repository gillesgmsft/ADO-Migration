#requires -Version 7.2
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')][string]$SourceOrganization,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')][string]$TargetOrganization,
    [string]$ProjectMapPath,
    [string]$ReportPath,
    [string]$SourcePatEnvironmentVariable = 'MigrationTools__Endpoints__Source__Authentication__AccessToken',
    [string]$TargetPatEnvironmentVariable = 'MigrationTools__Endpoints__Target__Authentication__AccessToken'
)

function Invoke-LinkApi {
    param([string]$Side, [ValidateSet('GET', 'POST')][string]$Method = 'GET', [string]$Path, [object]$Body)
    if ($Path -match '^[a-z]+:|^[/\\]') { throw 'Only relative API paths are allowed.' }
    $args = @{
        Uri = "https://dev.azure.com/$($script:LinkOrganizations[$Side])/$Path"
        Method = $Method
        Headers = $script:LinkHeaders[$Side]
        TimeoutSec = 120
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $args.ContentType = 'application/json; charset=utf-8'
        $args.Body = ConvertTo-Json -InputObject $Body -Depth 20 -Compress
    }
    for ($attempt = 0; ; $attempt++) {
        try {
            $headers = $null
            $data = Invoke-RestMethod @args -ResponseHeadersVariable headers
            return @{ Data = $data; Headers = $headers }
        }
        catch {
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            if ($status -in @(429, 500, 502, 503, 504) -and $attempt -lt 4) {
                $delay = [int][Math]::Pow(2, $attempt + 1)
                $retryAfter = $_.Exception.Response.Headers.RetryAfter
                if ($retryAfter -and $retryAfter.Delta) { $delay = [Math]::Max($delay, [int][Math]::Ceiling($retryAfter.Delta.TotalSeconds)) }
                Write-Warning "HTTP $status on $Side; retrying in $delay seconds."
                Start-Sleep -Seconds $delay
                continue
            }
            throw "Azure DevOps API request failed ($Side $Method $Path, HTTP $status)."
        }
    }
}

function Get-LinkProjects {
    param([string]$Side)
    $path = '_apis/projects?stateFilter=wellFormed&%24top=1000&api-version=7.1'
    $seen = @{}
    do {
        $response = Invoke-LinkApi $Side GET $path
        if (-not $response.Data.PSObject.Properties['value']) { throw "Unexpected project list response for $Side." }
        foreach ($project in @($response.Data.value)) { if ($null -ne $project) { $project } }
        $token = [string](@($response.Headers['x-ms-continuationtoken'])[0])
        if ($token) {
            if ($seen.ContainsKey($token)) { throw "Repeated project continuation token for $Side." }
            $seen[$token] = $true
            $path = '_apis/projects?stateFilter=wellFormed&%24top=1000&api-version=7.1&continuationToken=' + [Uri]::EscapeDataString($token)
        }
        elseif (@($response.Data.value).Count -ge 1000) { throw "Project list for $Side may be truncated." }
    } while ($token)
}

function Get-LinkWorkItems {
    param([string]$Side, [string]$Project)
    $encoded = [Uri]::EscapeDataString($Project)
    $escaped = $Project.Replace("'", "''")
    $last = 0
    do {
        $body = @{ query = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$escaped' AND [System.Id] > $last ORDER BY [System.Id]" }
        $result = Invoke-LinkApi $Side POST "$encoded/_apis/wit/wiql?%24top=20000&api-version=7.1" $body
        if (-not $result.Data.PSObject.Properties['workItems']) { throw "Unexpected WIQL response for $Side/$Project." }
        $ids = @($result.Data.workItems | ForEach-Object { [int]$_.id })
        if ($ids.Count -eq 0) { break }
        $maximum = ($ids | Measure-Object -Maximum).Maximum
        if ($maximum -le $last) { throw "WIQL pagination did not advance for $Side/$Project." }
        for ($offset = 0; $offset -lt $ids.Count; $offset += 200) {
            $end = [Math]::Min($offset + 199, $ids.Count - 1)
            $batch = $ids[$offset..$end] -join ','
            $response = Invoke-LinkApi $Side GET "_apis/wit/workitems?ids=$batch&%24expand=all&api-version=7.1"
            $items = @($response.Data.value)
            if ($items.Count -ne ($end - $offset + 1)) { throw "Incomplete work item batch for $Side/$Project." }
            foreach ($item in $items) { $item }
        }
        $last = $maximum
    } while ($ids.Count -eq 20000)
}

function Get-LinkComments {
    param([string]$Side, [string]$Project, [int]$Id)
    $path = "$([Uri]::EscapeDataString($Project))/_apis/wit/workItems/$Id/comments?%24top=200&api-version=7.1-preview.4"
    $seen = @{}
    do {
        $response = Invoke-LinkApi $Side GET $path
        if (-not $response.Data.PSObject.Properties['comments']) { throw "Unexpected comment response for $Side work item $Id." }
        foreach ($comment in @($response.Data.comments)) { if ($null -ne $comment) { $comment } }
        $token = [string]$response.Data.continuationToken
        if ($token) {
            if ($seen.ContainsKey($token)) { throw "Repeated comment continuation token for $Side work item $Id." }
            $seen[$token] = $true
            $path = "$([Uri]::EscapeDataString($Project))/_apis/wit/workItems/$Id/comments?%24top=200&api-version=7.1-preview.4&continuationToken=$([Uri]::EscapeDataString($token))"
        }
    } while ($token)
}

function Get-LinkPagedValues {
    param([string]$Side, [string]$Path)
    $seen = @{}
    $next = $Path
    do {
        $response = Invoke-LinkApi $Side GET $next
        if (-not $response.Data.PSObject.Properties['value']) { throw "Unexpected paged response for $Side/$Path." }
        foreach ($value in @($response.Data.value)) { if ($null -ne $value) { $value } }
        $token = [string](@($response.Headers['x-ms-continuationtoken'])[0])
        if ($token) {
            if ($seen.ContainsKey($token)) { throw "Repeated continuation token for $Side/$Path." }
            $seen[$token] = $true
            $next = "$Path&continuationToken=$([Uri]::EscapeDataString($token))"
        }
    } while ($token)
}

function Get-LinkTestInventory {
    param([string]$Side, [string]$Project)
    $encoded = [Uri]::EscapeDataString($Project)
    foreach ($plan in @(Get-LinkPagedValues $Side "$encoded/_apis/testplan/plans?api-version=7.1")) {
        [pscustomobject]@{ Kind = 'Test Plan'; Id = [int]$plan.id; Name = [string]$plan.name; PlanName = ''; ParentName = '' }
        foreach ($suite in @(Get-LinkPagedValues $Side "$encoded/_apis/testplan/Plans/$($plan.id)/suites?asTreeView=false&api-version=7.1")) {
            [pscustomobject]@{
                Kind = 'Test Suite'; Id = [int]$suite.id; Name = [string]$suite.name
                PlanName = [string]$plan.name; ParentName = [string]$suite.parentSuite.name
            }
        }
    }
}

function Get-LinkUrls {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    $decoded = [Net.WebUtility]::HtmlDecode($Text)
    foreach ($match in [regex]::Matches($decoded, 'https?://[^\s<>"''\]\)]+', 'IgnoreCase')) {
        $match.Value.TrimEnd('.', ',', ';')
    }
}

function Get-LinkFingerprint {
    param([string]$Url)
    $bytes = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Url))
    return [Convert]::ToHexString($bytes).Substring(0, 12)
}

function Convert-LinkArtifact {
    param([string]$Url, [hashtable]$ProjectIds, [hashtable]$RepositoryIds)
    $decoded = [Uri]::UnescapeDataString($Url)
    if ($decoded -notmatch '^(vstfs:///Git/(?:Commit|Ref)/)([0-9a-f-]{36})/([0-9a-f-]{36})(/.*)$') { return $null }
    $prefix, $projectId, $repoId, $suffix = $Matches[1], $Matches[2], $Matches[3], $Matches[4]
    if (-not $ProjectIds.ContainsKey($projectId) -or -not $RepositoryIds.ContainsKey($repoId)) { return $null }
    return "$prefix$($ProjectIds[$projectId])/$($RepositoryIds[$repoId])$suffix"
}

function Get-LinkArtifactDiagnostic {
    param([string]$Url, [hashtable]$ProjectIds, [hashtable]$RepositoryIds)
    $decoded = [Uri]::UnescapeDataString($Url)
    if ($decoded -notmatch '^vstfs:///Git/([A-Za-z0-9._-]+)/') {
        return @{ Reason = 'InvalidGitArtifact'; Details = 'Unrecognized Git artifact format.' }
    }
    $type = $Matches[1]
    if ($type -eq 'PullRequestId') {
        return @{ Reason = 'PullRequestIdRequiresMapping'; Details = 'Pull request identifiers need an independently verified mapping.' }
    }
    if ($type -notin @('Commit', 'Ref')) {
        return @{ Reason = 'UnsupportedGitArtifactType'; Details = "Unsupported Git artifact type $type." }
    }
    if ($decoded -notmatch '^vstfs:///Git/(?:Commit|Ref)/([0-9a-f-]{36})/([0-9a-f-]{36})/.+$') {
        return @{ Reason = 'UnsupportedGitArtifactShape'; Details = "Unsupported $type artifact identifier format." }
    }
    $projectId, $repoId = $Matches[1], $Matches[2]
    $missing = @()
    if (-not $ProjectIds.ContainsKey($projectId)) { $missing += "project $projectId" }
    if (-not $RepositoryIds.ContainsKey($repoId)) { $missing += "repository $repoId" }
    return @{ Reason = 'RepositoryOrProjectMappingMissing'; Details = "Missing mapping: $($missing -join ', ')." }
}

function Get-LinkComparableGitArtifact {
    param([string]$Url, [switch]$AlreadyDecoded)
    $decoded = if ($AlreadyDecoded) { $Url } else { [Uri]::UnescapeDataString($Url) }
    if ($decoded -notmatch '^vstfs:///Git/(Commit|Ref)/([0-9a-f-]{36})/([0-9a-f-]{36})/(.+)$') { return $null }
    $type, $project, $repository, $object = $Matches[1], $Matches[2], $Matches[3], $Matches[4]
    if ($type -ieq 'Commit' -and $object -match '^[0-9a-f]+$') { $object = $object.ToLowerInvariant() }
    return "$($type.ToLowerInvariant())/$($project.ToLowerInvariant())/$($repository.ToLowerInvariant())/$object"
}

function Get-LinkAttachmentHash {
    param([string]$Side, [string]$Url)
    $organization = [regex]::Escape($script:LinkOrganizations[$Side])
    if ($Url -notmatch "^https://dev\.azure\.com/$organization/(?:[^/]+/)?_apis/wit/attachments/([0-9a-f-]{36})(?:\?.*)?$") {
        throw 'Attachment URL is not a trusted Azure DevOps attachment endpoint.'
    }
    $id = $Matches[1]
    $uri = "https://dev.azure.com/$($script:LinkOrganizations[$Side])/_apis/wit/attachments/$($id)?api-version=7.1"
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(120)
    $client.DefaultRequestHeaders.TryAddWithoutValidation('Authorization', $script:LinkHeaders[$Side].Authorization) | Out-Null
    try {
        $response = $client.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            if (-not $response.IsSuccessStatusCode) { throw "Attachment download failed (HTTP $([int]$response.StatusCode))." }
            $limit = 64MB
            if ($response.Content.Headers.ContentLength -gt $limit) { throw 'Attachment exceeds the 64 MiB verification limit.' }
            $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
            try {
                $buffer = [byte[]]::new(65536)
                $total = 0
                while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $total += $read
                    if ($total -gt $limit) { throw 'Attachment exceeds the 64 MiB verification limit.' }
                    $hash.AppendData($buffer, 0, $read)
                }
                return [Convert]::ToHexString($hash.GetHashAndReset())
            }
            finally { $hash.Dispose(); $stream.Dispose() }
        }
        finally { $response.Dispose() }
    }
    finally { $client.Dispose(); $handler.Dispose() }
}

function Add-LinkFinding {
    param([string]$Status, [string]$Category, [string]$Project, [int]$SourceId, [int]$TargetId, [string]$Details, [string]$Reason = '', [int[]]$CandidateIds = @())
    $source = if ($script:LinkSourceItems -and $script:LinkSourceItems.ContainsKey($SourceId)) { $script:LinkSourceItems[$SourceId] } else { $null }
    $target = if ($script:LinkTargetItems -and $script:LinkTargetItems.ContainsKey($TargetId)) { $script:LinkTargetItems[$TargetId] } else { $null }
    $targetProject = if ($target) { [string]$target.fields.'System.TeamProject' } elseif ($script:LinkProjectNames -and $script:LinkProjectNames.ContainsKey($Project)) { [string]$script:LinkProjectNames[$Project] } else { '' }
    $sourceUrl = if ($SourceId -gt 0) { "https://dev.azure.com/$($script:LinkOrganizations.Source)/_workitems/edit/$SourceId" } else { $null }
    $targetUrl = if ($TargetId -gt 0) { "https://dev.azure.com/$($script:LinkOrganizations.Target)/_workitems/edit/$TargetId" } else { $null }
    $script:LinkFindings.Add([pscustomobject]@{
        Status = $Status; Category = $Category; Project = $Project
        SourceId = $SourceId; TargetId = $TargetId; SourceUrl = $sourceUrl; TargetUrl = $targetUrl
        SourceType = if ($source) { [string]$source.fields.'System.WorkItemType' } else { '' }
        SourceTitle = if ($source) { [string]$source.fields.'System.Title' } else { '' }
        TargetProject = $targetProject; Reason = $Reason; CandidateIds = @($CandidateIds)
        CandidateUrls = @($CandidateIds | ForEach-Object { "https://dev.azure.com/$($script:LinkOrganizations.Target)/_workitems/edit/$_" })
        Details = $Details
    })
}

function Get-LinkMappingDiagnostic {
    param([object]$Source, [object[]]$TargetItems, [string]$TargetProject, [object[]]$SourceTests = @(), [object[]]$TargetTests = @(), [string]$TestError = '')
    $type = [string]$Source.fields.'System.WorkItemType'
    $title = [string]$Source.fields.'System.Title'
    if (-not $TargetProject) { return @{ Reason = 'DestinationProjectMissing'; Details = 'Destination project is not available for comparison.'; Candidates = @() } }
    if ($type -in @('Test Plan', 'Test Suite')) {
        if ($TestError) { return @{ Reason = 'TestManagementUnavailable'; Details = "Test Plans API unavailable: $TestError"; Candidates = @() } }
        $tests = @($SourceTests | Where-Object { $_.Id -eq $Source.id -and $_.Kind -eq $type })
        if ($tests.Count -ne 1) { return @{ Reason = 'TestManagementSourceNotUnique'; Details = 'Source item was not found uniquely in Test Plans API.'; Candidates = @() } }
        $test = $tests[0]
        $candidates = @($TargetTests | Where-Object { $_.Kind -eq $type -and $_.Name -eq $test.Name -and $_.PlanName -eq $test.PlanName -and $_.ParentName -eq $test.ParentName } | ForEach-Object { [int]$_.Id })
        if ($candidates.Count -gt 0) { return @{ Reason = 'TestManagementCandidate'; Details = "Test Plans API found $($candidates.Count) candidate(s) by name and parent; identity and links are not proven."; Candidates = $candidates } }
        return @{ Reason = 'TestManagementNoCandidate'; Details = 'Test Plans API found no candidate by name and parent; this does not prove absence.'; Candidates = @() }
    }
    $candidates = @($TargetItems | Where-Object {
        $_.fields.'System.TeamProject' -ieq $TargetProject -and
        $_.fields.'System.WorkItemType' -ieq $type -and
        -not [string]::IsNullOrWhiteSpace($title) -and $_.fields.'System.Title' -ceq $title
    })
    if ($candidates.Count -eq 0) { return @{ Reason = 'NoCandidate'; Details = 'No destination candidate with the same project, type and title; absence is not proven.'; Candidates = @() } }
    $blank = @($candidates | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.fields.'Custom.ReflectedWorkItemId') })
    $reason = if ($candidates.Count -gt 1) { 'MultipleCandidates' } elseif ($blank.Count -eq 1) { 'CandidateWithoutReflectedId' } else { 'CandidateWithDifferentReflectedId' }
    return @{ Reason = $reason; Details = "Found $($candidates.Count) title/type candidate(s); $($blank.Count) have an empty reflected ID. Identity is not proven."; Candidates = @($candidates | ForEach-Object { [int]$_.id }) }
}

function ConvertTo-LinkMarkdownCell {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '\r?\n', ' ' -replace '\\', '\\' -replace '\|', '\|' -replace '([\[\]`])', '\$1' -replace '<', '&lt;' -replace '>', '&gt;')
}

function Write-LinkReport {
    param([object]$Report, [string]$Path)
    $markdownPath = [IO.Path]::ChangeExtension($Path, '.md')
    if ([IO.Path]::GetFullPath($markdownPath) -ieq [IO.Path]::GetFullPath($Path)) { throw 'JSON and Markdown report paths must differ.' }
    if ((Test-Path -LiteralPath $Path) -or (Test-Path -LiteralPath $markdownPath)) { throw "Report already exists: $Path or $markdownPath" }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('# Work Item Link Verification Report')
    $lines.Add('')
    $lines.Add("- **Source organization:** $(ConvertTo-LinkMarkdownCell $Report.SourceOrganization)")
    $lines.Add("- **Target organization:** $(ConvertTo-LinkMarkdownCell $Report.TargetOrganization)")
    $lines.Add('')
    $lines.Add('## Summary')
    $lines.Add('')
    $lines.Add("- **Projects:** $($Report.Summary.Projects)")
    $lines.Add("- **Source work items:** $($Report.Summary.SourceWorkItems)")
    $lines.Add("- **Mapped work items:** $($Report.Summary.MappedWorkItems)")
    $lines.Add('')
    $lines.Add('| Status | Count |')
    $lines.Add('|---|---:|')
    $lines.Add("| 🟢 Pass | $($Report.Summary.Pass) |")
    $lines.Add("| 🟠 Warning | $($Report.Summary.Warning) |")
    $lines.Add("| 🔴 Fail | $($Report.Summary.Fail) |")
    $lines.Add("| 🔵 Inconclusive | $($Report.Summary.Inconclusive) |")
    $lines.Add('')
    $lines.Add('## How to Read the Results')
    $lines.Add('')
    $lines.Add('- 🟢 **Pass:** The checked link matched the expected target or was preserved as expected.')
    $lines.Add('- 🟠 **Warning:** The link requires review. Read the details before approving the migration.')
    $lines.Add('- 🔴 **Fail:** The expected link was missing or incorrect. Review the details; this does not necessarily mean the work item itself is missing.')
    $lines.Add('- 🔵 **Inconclusive:** The check could not establish a reliable result. This is not proof of missing data.')
    $lines.Add('- **Mapped work items** have a target match based on the reflected source ID. This count does not mean all their links passed verification.')
    $lines.Add('- **Candidates** are possible matches, not verified mappings. Use the reason code and details to investigate.')
    $lines.Add('')
    $lines.Add('## Limitations')
    foreach ($limit in $Report.Limitations) { $lines.Add("- $(ConvertTo-LinkMarkdownCell $limit)") }
    $lines.Add('')
    $lines.Add('## Check Details')
    $lines.Add('| Status | Category | Source project | Target project | Work item type | Work item title | Source work item | Target work item | Candidates | Reason code | Details |')
    $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|')
    foreach ($finding in $Report.Findings) {
        $statusIcon = switch ($finding.Status) {
            'Pass' { '🟢' }
            'Fail' { '🔴' }
            'Warning' { '🟠' }
            'Inconclusive' { '🔵' }
            default { '' }
        }
        $status = if ($statusIcon) { "$statusIcon $($finding.Status)" } else { $finding.Status }
        $sourceLink = if ($finding.SourceUrl) { "[$($finding.SourceId)]($($finding.SourceUrl))" } else { '' }
        $targetLink = if ($finding.TargetUrl) { "[$($finding.TargetId)]($($finding.TargetUrl))" } else { '' }
        $candidateLinks = @(for ($i = 0; $i -lt $finding.CandidateIds.Count; $i++) {
            "[$($finding.CandidateIds[$i])]($($finding.CandidateUrls[$i]))"
        }) -join ', '
        $cells = @(
            (ConvertTo-LinkMarkdownCell $status), (ConvertTo-LinkMarkdownCell $finding.Category), (ConvertTo-LinkMarkdownCell $finding.Project), (ConvertTo-LinkMarkdownCell $finding.TargetProject),
            (ConvertTo-LinkMarkdownCell $finding.SourceType), (ConvertTo-LinkMarkdownCell $finding.SourceTitle),
            $sourceLink, $targetLink, $candidateLinks, (ConvertTo-LinkMarkdownCell $finding.Reason),
            (ConvertTo-LinkMarkdownCell $finding.Details)
        )
        $lines.Add('| ' + ($cells -join ' | ') + ' |')
    }
    foreach ($output in @(
        @{ Path = $Path; Content = ($Report | ConvertTo-Json -Depth 30) },
        @{ Path = $markdownPath; Content = ($lines -join "`n") }
    )) {
        $stream = [IO.File]::Open($output.Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
        try {
            $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
            try { $writer.Write($output.Content) }
            finally { $writer.Dispose() }
        }
        finally { $stream.Dispose() }
    }
    return $markdownPath
}

function Compare-LinkAttachment {
    param([object]$Relation, [object[]]$TargetRelations, [string]$Project, [int]$SourceId, [int]$TargetId)
    $name = [string]$Relation.attributes.name
    if ([string]::IsNullOrWhiteSpace($name)) {
        Add-LinkFinding 'Inconclusive' 'Attachment' $Project $SourceId $TargetId 'Source attachment has no filename.' 'MissingAttachmentName'
        return
    }
    $attachments = @($TargetRelations | Where-Object { $_.rel -eq 'AttachedFile' })
    $candidates = @($attachments | Where-Object { [string]$_.attributes.name -ceq $name })
    $unnamed = @($attachments | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.attributes.name) }).Count -gt 0
    if ($candidates.Count -eq 0) {
        if ($unnamed) {
            Add-LinkFinding 'Inconclusive' 'Attachment' $Project $SourceId $TargetId 'Destination attachment filenames are incomplete.' 'MissingAttachmentName'
        }
        else {
            Add-LinkFinding 'Fail' 'Attachment' $Project $SourceId $TargetId "No destination attachment with the same filename (fingerprint $(Get-LinkFingerprint $name))." 'MissingAttachment'
        }
        return
    }
    try {
        $sourceHash = Get-LinkAttachmentHash Source ([string]$Relation.url)
        $unreadable = $false
        foreach ($candidate in $candidates) {
            try { $targetHash = Get-LinkAttachmentHash Target ([string]$candidate.url) }
            catch { $unreadable = $true; continue }
            if ($sourceHash -eq $targetHash) {
                Add-LinkFinding 'Pass' 'Attachment' $Project $SourceId $TargetId "Attachment content matches (fingerprint $(Get-LinkFingerprint $name))." 'ContentHashMatch'
                return
            }
        }
        if ($unreadable -or $unnamed) {
            Add-LinkFinding 'Inconclusive' 'Attachment' $Project $SourceId $TargetId 'A destination attachment could not be read or exceeds the size limit.' 'AttachmentReadFailed'
        }
        else {
            Add-LinkFinding 'Fail' 'Attachment' $Project $SourceId $TargetId "Attachment content differs (fingerprint $(Get-LinkFingerprint $name))." 'ContentHashMismatch'
        }
    }
    catch {
        Add-LinkFinding 'Inconclusive' 'Attachment' $Project $SourceId $TargetId "Source attachment could not be read: $($_.Exception.Message)" 'AttachmentReadFailed'
    }
}

function Compare-LinkWorkItem {
    param([object]$Source, [object]$Target, [string]$Project, [hashtable]$IdMap, [hashtable]$ProjectIds, [hashtable]$RepositoryIds, [hashtable]$ProjectNames = @{})
    $targetRelations = @($Target.relations | Where-Object { $null -ne $_ })
    foreach ($relation in @($Source.relations | Where-Object { $null -ne $_ })) {
        $url = [string]$relation.url
        $expected = $null
        if ($relation.rel -eq 'AttachedFile') {
            Compare-LinkAttachment $relation $targetRelations $Project $Source.id $Target.id
            continue
        }
        elseif ($relation.rel -eq 'Hyperlink') {
            if ($url -notmatch '^https?://') {
                Add-LinkFinding 'Inconclusive' 'Hyperlink' $Project $Source.id $Target.id "Unsupported hyperlink scheme (fingerprint $(Get-LinkFingerprint $url))."
                continue
            }
            $targetHyperlinks = @($targetRelations | Where-Object { $_.rel -eq 'Hyperlink' } | ForEach-Object { [string]$_.url }) -join "`n"
            Compare-LinkText $Project $Source.id $Target.id 'Hyperlink' $url $targetHyperlinks $IdMap $ProjectNames
            continue
        }
        elseif ($url -match '/_apis/wit/workItems/(\d+)(?:\?.*)?$') {
            $relatedId = [int]$Matches[1]
            if ($url -notmatch "^https?://dev\.azure\.com/$([regex]::Escape($script:LinkOrganizations.Source))/(?:[^/]+/)?_apis/wit/workItems/\d+(?:\?.*)?$") {
                Add-LinkFinding 'Inconclusive' 'WorkItemRelation' $Project $Source.id $Target.id "Work item relation points outside the source organization (fingerprint $(Get-LinkFingerprint $url))."
                continue
            }
            if (-not $IdMap.ContainsKey($relatedId)) {
                Add-LinkFinding 'Inconclusive' 'WorkItemRelation' $Project $Source.id $Target.id "Related source work item $relatedId has no unique destination mapping."
                continue
            }
            $expected = "https://dev.azure.com/$($script:LinkOrganizations.Target)/_apis/wit/workItems/$($IdMap[$relatedId])"
        }
        elseif ($url -match '^vstfs:///Git/') {
            $expected = Convert-LinkArtifact $url $ProjectIds $RepositoryIds
            if (-not $expected) {
                $diagnostic = Get-LinkArtifactDiagnostic $url $ProjectIds $RepositoryIds
                Add-LinkFinding 'Inconclusive' 'GitRelation' $Project $Source.id $Target.id "$($diagnostic.Details) Fingerprint $(Get-LinkFingerprint $url)." $diagnostic.Reason
                continue
            }
        }
        else {
            $artifactType = if ($url -match '^vstfs:///([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/') { "$($Matches[1])/$($Matches[2])" } else { 'unknown' }
            if ($artifactType -match '^GitHub/' -and @($targetRelations | Where-Object { $_.rel -eq $relation.rel -and $_.url -ceq $url }).Count -gt 0) {
                Add-LinkFinding 'Pass' 'OtherRelation' $Project $Source.id $Target.id "External $artifactType relation is preserved." 'ExternalArtifactMatch'
            }
            else {
                Add-LinkFinding 'Inconclusive' 'OtherRelation' $Project $Source.id $Target.id "Unsupported relation $($relation.rel), artifact $artifactType (fingerprint $(Get-LinkFingerprint $url))." 'UnsupportedArtifactType'
            }
            continue
        }
        $workItemPattern = if ($expected -match '/_apis/wit/workItems/(\d+)$') {
            '^https?://dev\.azure\.com/' + [regex]::Escape($script:LinkOrganizations.Target) + '/(?:[^/]+/)?_apis/wit/workItems/' + $Matches[1] + '/?(?:\?.*)?$'
        } else { $null }
        $found = @($targetRelations | Where-Object {
            $candidate = [Uri]::UnescapeDataString([string]$_.url)
            if ($_.rel -ne $relation.rel) { return $false }
            if ($workItemPattern) { return $candidate -match $workItemPattern }
            $candidateGit = Get-LinkComparableGitArtifact ([string]$_.url)
            $expectedGit = Get-LinkComparableGitArtifact $expected -AlreadyDecoded
            return $null -ne $candidateGit -and $candidateGit -ceq $expectedGit
        })
        $category = if ($url -match '/_apis/wit/workItems/') { 'WorkItemRelation' } else { 'GitRelation' }
        if ($found.Count -eq 0) { Add-LinkFinding 'Fail' $category $Project $Source.id $Target.id "Missing relation $($relation.rel) (fingerprint $(Get-LinkFingerprint $url))." }
        else { Add-LinkFinding 'Pass' $category $Project $Source.id $Target.id "Matched relation $($relation.rel) (fingerprint $(Get-LinkFingerprint $url))." 'RelationMatch' }
    }
}

function Compare-LinkText {
    param([string]$Project, [int]$SourceId, [int]$TargetId, [string]$Location, [string]$SourceText, [string]$TargetText, [hashtable]$IdMap = @{}, [hashtable]$ProjectMap = @{})
    $targetUrls = @(Get-LinkUrls $TargetText)
    foreach ($url in @(Get-LinkUrls $SourceText | Select-Object -Unique)) {
        $sourceOrgPattern = '^https?://dev\.azure\.com/' + [regex]::Escape($script:LinkOrganizations.Source) + '(/|$)'
        if ($url -match $sourceOrgPattern) {
            if ($url -cin $targetUrls) {
                Add-LinkFinding 'Warning' 'ContentUrl' $Project $SourceId $TargetId "$Location still contains a source URL (fingerprint $(Get-LinkFingerprint $url))."
            }
            $expectedPattern = $null
            $expectedExact = $null
            if ($url -match '/(?:_workitems/edit|_apis/wit/workItems)/(\d+)(?:[/?#]|$)') {
                $relatedId = [int]$Matches[1]
                if ($IdMap.ContainsKey($relatedId)) {
                    $expectedPattern = '^https?://dev\.azure\.com/' + [regex]::Escape($script:LinkOrganizations.Target) +
                        '/(?:[^/]+/)?(?:_workitems/edit|_apis/wit/workItems)/' + $IdMap[$relatedId] + '(?:[/?#]|$)'
                }
            }
            elseif ($url -match '^https?://dev\.azure\.com/[^/]+/([^/]+)/_git/(.+)$') {
                $sourceProject = [Uri]::UnescapeDataString($Matches[1])
                $suffix = $Matches[2]
                if ($ProjectMap.ContainsKey($sourceProject)) {
                    $expectedExact = "https://dev.azure.com/$($script:LinkOrganizations.Target)/$([Uri]::EscapeDataString($ProjectMap[$sourceProject]))/_git/$suffix"
                }
            }
            if ($expectedPattern -or $expectedExact) {
                $matched = if ($expectedExact) { $expectedExact -cin $targetUrls } else { @($targetUrls | Where-Object { $_ -match $expectedPattern }).Count -gt 0 }
                if (-not $matched) {
                    Add-LinkFinding 'Fail' 'ContentUrl' $Project $SourceId $TargetId "$Location is missing the mapped destination URL (fingerprint $(Get-LinkFingerprint $url))."
                }
                else {
                    Add-LinkFinding 'Pass' 'ContentUrl' $Project $SourceId $TargetId "$Location contains the mapped destination URL (fingerprint $(Get-LinkFingerprint $url))." 'MappedUrlMatch'
                }
            }
            elseif ($url -cnotin $targetUrls) {
                Add-LinkFinding 'Inconclusive' 'ContentUrl' $Project $SourceId $TargetId "$Location contains a source URL requiring destination mapping verification (fingerprint $(Get-LinkFingerprint $url))."
            }
        }
        elseif ($url -cnotin $targetUrls) {
            Add-LinkFinding 'Fail' 'ContentUrl' $Project $SourceId $TargetId "$Location is missing a URL (fingerprint $(Get-LinkFingerprint $url))."
        }
        else {
            Add-LinkFinding 'Pass' 'ContentUrl' $Project $SourceId $TargetId "$Location preserves an external URL (fingerprint $(Get-LinkFingerprint $url))." 'ExternalUrlMatch'
        }
    }
}

function Invoke-LinkVerification {
    param([string]$SourceOrganization, [string]$TargetOrganization, [string]$ProjectMapPath, [string]$ReportPath, [string]$SourcePatEnvironmentVariable, [string]$TargetPatEnvironmentVariable)
    $ErrorActionPreference = 'Stop'
    $sourcePat = [Environment]::GetEnvironmentVariable($SourcePatEnvironmentVariable, 'Process')
    $targetPat = [Environment]::GetEnvironmentVariable($TargetPatEnvironmentVariable, 'Process')
    if ([string]::IsNullOrWhiteSpace($sourcePat) -or [string]::IsNullOrWhiteSpace($targetPat)) {
        throw 'Both source and target PAT environment variables must be set in this PowerShell process.'
    }
    if ($SourceOrganization -ieq $TargetOrganization) { throw 'Source and target organizations must differ.' }
    $script:LinkOrganizations = @{ Source = $SourceOrganization; Target = $TargetOrganization }
    $script:LinkHeaders = @{
        Source = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$sourcePat")) }
        Target = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$targetPat")) }
    }
    $script:LinkFindings = [System.Collections.Generic.List[object]]::new()
    $script:LinkSourceItems = @{}
    $script:LinkTargetItems = @{}
    $projectMap = @{}
    if ($ProjectMapPath) {
        $mapping = Get-Content -LiteralPath $ProjectMapPath -Raw | ConvertFrom-Json
        foreach ($property in $mapping.PSObject.Properties) { $projectMap[$property.Name] = [string]$property.Value }
    }
    $sourceProjects = @(Get-LinkProjects Source)
    $targetProjects = @(Get-LinkProjects Target)
    $projectIds = @{}
    $matchedProjectNames = @{}
    $script:LinkProjectNames = $matchedProjectNames
    $matchedTargetProjects = @{}
    $repoIds = @{}
    $sourceItems = [System.Collections.Generic.List[object]]::new()
    $targetItems = [System.Collections.Generic.List[object]]::new()
    foreach ($project in $sourceProjects) {
        foreach ($item in @(Get-LinkWorkItems Source $project.name)) {
            $sourceItems.Add($item)
            $script:LinkSourceItems[[int]$item.id] = $item
        }
        $targetName = if ($projectMap.ContainsKey($project.name)) { $projectMap[$project.name] } else { $project.name }
        $matches = @($targetProjects | Where-Object { $_.name -ieq $targetName })
        if ($matches.Count -ne 1) {
            Add-LinkFinding 'Inconclusive' 'Project' $project.name 0 0 "Destination project '$targetName' was not found uniquely."
            continue
        }
        $targetProject = $matches[0]
        if ($matchedTargetProjects.ContainsKey([string]$targetProject.id)) {
            throw "Multiple source projects map to destination project '$targetName'."
        }
        $matchedTargetProjects[[string]$targetProject.id] = $true
        $projectIds[[string]$project.id] = [string]$targetProject.id
        $matchedProjectNames[$project.name] = [string]$targetProject.name
        Write-Host "Reading project $($project.name) -> $($targetProject.name)..."
        foreach ($item in @(Get-LinkWorkItems Target $targetProject.name)) {
            $targetItems.Add($item)
            $script:LinkTargetItems[[int]$item.id] = $item
        }
        $sourceRepoResponse = Invoke-LinkApi Source GET "$([Uri]::EscapeDataString($project.name))/_apis/git/repositories?api-version=7.1"
        $targetRepoResponse = Invoke-LinkApi Target GET "$([Uri]::EscapeDataString($targetProject.name))/_apis/git/repositories?api-version=7.1"
        if (-not $sourceRepoResponse.Data.PSObject.Properties['value'] -or -not $targetRepoResponse.Data.PSObject.Properties['value']) {
            throw "Unexpected repository list response for project '$($project.name)'."
        }
        $sourceRepos = $sourceRepoResponse.Data.value
        $targetRepos = $targetRepoResponse.Data.value
        foreach ($repo in @($sourceRepos)) {
            $matchingRepos = @($targetRepos | Where-Object { $_.name -ieq $repo.name })
            if ($matchingRepos.Count -eq 1) { $repoIds[[string]$repo.id] = [string]$matchingRepos[0].id }
            else { Add-LinkFinding 'Inconclusive' 'Repository' $project.name 0 0 "Destination repository '$($repo.name)' was not found uniquely." }
        }
    }
    $idMap = @{}
    $targetBySource = @{}
    $duplicates = @{}
    foreach ($item in $targetItems) {
        $reflected = [string]$item.fields.'Custom.ReflectedWorkItemId'
        if ($reflected -match "^https?://dev\.azure\.com/$([regex]::Escape($SourceOrganization))/(?:.*/)?_workitems/edit/(\d+)/?(?:\?.*)?$" -or
            $reflected -match "^https?://dev\.azure\.com/$([regex]::Escape($SourceOrganization))/(?:.*/)?_apis/wit/workItems/(\d+)/?(?:\?.*)?$") {
            $id = [int]$Matches[1]
            if ($targetBySource.ContainsKey($id)) { $duplicates[$id] = $true; continue }
            $targetBySource[$id] = $item
            $idMap[$id] = [int]$item.id
        }
    }
    foreach ($id in $duplicates.Keys) {
        $idMap.Remove($id)
        $targetBySource.Remove($id)
    }
    $testInventories = @{}
    foreach ($source in $sourceItems) {
        $project = [string]$source.fields.'System.TeamProject'
        if (-not $targetBySource.ContainsKey([int]$source.id)) {
            if ($duplicates.ContainsKey([int]$source.id)) {
                Add-LinkFinding 'Inconclusive' 'Mapping' $project $source.id 0 'Multiple destination work items have the same reflected source ID.' 'DuplicateReflectedId'
                continue
            }
            $sourceTests = @()
            $targetTests = @()
            $testError = ''
            if ($source.fields.'System.WorkItemType' -in @('Test Plan', 'Test Suite') -and $matchedProjectNames.ContainsKey($project)) {
                if (-not $testInventories.ContainsKey($project)) {
                    try {
                        $testInventories[$project] = @{
                            Source = @(Get-LinkTestInventory Source $project)
                            Target = @(Get-LinkTestInventory Target $matchedProjectNames[$project])
                            Error = ''
                        }
                    }
                    catch {
                        $testInventories[$project] = @{ Source = @(); Target = @(); Error = $_.Exception.Message }
                    }
                }
                $sourceTests = $testInventories[$project].Source
                $targetTests = $testInventories[$project].Target
                $testError = $testInventories[$project].Error
            }
            $diagnostic = Get-LinkMappingDiagnostic $source $targetItems.ToArray() $matchedProjectNames[$project] $sourceTests $targetTests $testError
            Add-LinkFinding 'Inconclusive' 'Mapping' $project $source.id 0 $diagnostic.Details $diagnostic.Reason $diagnostic.Candidates
            continue
        }
        $target = $targetBySource[[int]$source.id]
        if ([string]$target.fields.'System.TeamProject' -ine $matchedProjectNames[$project]) {
            Add-LinkFinding 'Fail' 'Mapping' $project $source.id $target.id 'Mapped work item is in the wrong destination project.'
        }
        Compare-LinkWorkItem $source $target $project $idMap $projectIds $repoIds $matchedProjectNames
        foreach ($field in $source.fields.PSObject.Properties) {
            if ($field.Value -is [string] -and $field.Name -ne 'Custom.ReflectedWorkItemId') {
                $targetField = $target.fields.PSObject.Properties[$field.Name]
                $targetValue = if ($targetField) { [string]$targetField.Value } else { '' }
                Compare-LinkText $project $source.id $target.id $field.Name $field.Value $targetValue $idMap $matchedProjectNames
            }
        }
        try {
            $sourceComments = @(Get-LinkComments Source $project $source.id)
            $targetComments = @(Get-LinkComments Target ([string]$target.fields.'System.TeamProject') $target.id)
            $allTargetCommentText = ($targetComments | ForEach-Object { [string]$_.text }) -join "`n"
            foreach ($comment in $sourceComments) {
                Compare-LinkText $project $source.id $target.id 'Comments' ([string]$comment.text) $allTargetCommentText $idMap $matchedProjectNames
            }
        }
        catch {
            Add-LinkFinding 'Inconclusive' 'Comments' $project $source.id $target.id "Comments could not be verified: $($_.Exception.Message)"
        }
    }
    $summary = [ordered]@{
        Projects = $sourceProjects.Count; SourceWorkItems = $sourceItems.Count
        MappedWorkItems = @($sourceItems | Where-Object { $idMap.ContainsKey([int]$_.id) }).Count
        Pass = @($script:LinkFindings | Where-Object Status -eq 'Pass').Count
        Fail = @($script:LinkFindings | Where-Object Status -eq 'Fail').Count
        Warning = @($script:LinkFindings | Where-Object Status -eq 'Warning').Count
        Inconclusive = @($script:LinkFindings | Where-Object Status -eq 'Inconclusive').Count
    }
    $report = [ordered]@{
        GeneratedAt = (Get-Date).ToString('o'); SourceOrganization = $SourceOrganization
        TargetOrganization = $TargetOrganization; Summary = $summary
        Limitations = @(
            'Only projects and work items visible to the supplied identities are inventoried.',
            'Test plan and suite candidates are matched by names and parent, not proven identities.',
            'Pull request IDs and unsupported artifact types require independent mapping.',
            'Attachments over 64 MiB or unavailable for download remain inconclusive.',
            'External URL availability, relative links, #ID mentions, history and deleted items are not checked.',
            'Comments are compared collectively per work item; target-only links and duplicate multiplicity are not audited.'
        )
        Findings = @($script:LinkFindings)
    }
    if (-not $ReportPath) { $ReportPath = Join-Path $PSScriptRoot ("workitem-links-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss')) }
    $markdownPath = Write-LinkReport $report $ReportPath
    Write-Host "Report: $ReportPath"
    Write-Host "Markdown: $markdownPath"
    Write-Host "Work items: $($summary.SourceWorkItems), mapped: $($summary.MappedWorkItems), passed checks: $($summary.Pass), failures: $($summary.Fail), warnings: $($summary.Warning), inconclusive: $($summary.Inconclusive)"
    if ($summary.Fail -gt 0) { return 1 }
    if ($summary.Warning -gt 0 -or $summary.Inconclusive -gt 0) { return 2 }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        exit (Invoke-LinkVerification -SourceOrganization $SourceOrganization -TargetOrganization $TargetOrganization -ProjectMapPath $ProjectMapPath -ReportPath $ReportPath -SourcePatEnvironmentVariable $SourcePatEnvironmentVariable -TargetPatEnvironmentVariable $TargetPatEnvironmentVariable)
    }
    catch { Write-Error $_; exit 3 }
}

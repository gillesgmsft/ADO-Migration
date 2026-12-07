. (Join-Path $PSScriptRoot 'migrate-partsunlimited-rest.ps1')
$script:realSnapshotWrite = ${function:Invoke-SnapshotWrite}
$script:realCopySnapshotAttachment = ${function:Copy-SnapshotAttachment}
$script:realSnapshotInventory = ${function:Get-LinkWorkItems}
$script:realSnapshotRead = ${function:Invoke-LinkApi}

Describe 'PartsUnlimited REST snapshot migration' {
    BeforeEach {
        $script:savedSnapshotSourcePat = $env:MigrationTools__Endpoints__Source__Authentication__AccessToken
        $script:savedSnapshotTargetPat = $env:MigrationTools__Endpoints__Target__Authentication__AccessToken
        $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = 'fake-source-read-pat'
        $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = 'fake-target-write-pat'
        $script:LogDirectory = Join-Path $TestDrive 'reports'
        $script:StatePath = Join-Path $TestDrive ("state-$([guid]::NewGuid().ToString('N')).json")
        $script:Apply = $false
        $script:SnapshotApply = $false
        $script:sourceFixture = @(
            [pscustomobject]@{
                id = 10; rev = 2
                fields = [pscustomobject]@{
                    'System.TeamProject' = 'PartsUnlimited'; 'System.WorkItemType' = 'Task'
                    'System.Title' = 'First item'; 'System.Description' = '<p>Current description</p>'
                    'System.State' = 'To Do'; 'System.AssignedTo' = @{ displayName = 'Unmapped identity' }
                    'Custom.SourceOnly' = 'Not copied'; 'System.CreatedDate' = '2020-01-01'
                }
                relations = @()
            }
        )
        $script:targetFixture = @()
        $script:fieldDefinitions = @(
            [pscustomobject]@{ referenceName = 'System.Title'; readOnly = $false; isIdentity = $false }
            [pscustomobject]@{ referenceName = 'System.Description'; readOnly = $false; isIdentity = $false }
            [pscustomobject]@{ referenceName = 'System.State'; readOnly = $false; isIdentity = $false }
            [pscustomobject]@{ referenceName = 'System.AssignedTo'; readOnly = $false; isIdentity = $true }
            [pscustomobject]@{ referenceName = 'Custom.ReflectedWorkItemId'; readOnly = $false; isIdentity = $false }
        )
        Mock Get-LinkWorkItems {
            if ($Side -eq 'Source') { return $script:sourceFixture }
            return $script:targetFixture
        }
        Mock Invoke-LinkApi {
            if ($Path -match '/fields\?') { return @{ Data = @{ value = $script:fieldDefinitions } } }
            if ($Side -eq 'Source') {
                $id = [int]([regex]::Match($Path, 'workitems/(\d+)').Groups[1].Value)
                return @{ Data = ($script:sourceFixture | Where-Object id -eq $id) }
            }
            $id = [int]([regex]::Match($Path, 'workitems/(\d+)').Groups[1].Value)
            return @{ Data = ($script:targetFixture | Where-Object id -eq $id) }
        }
        Mock Invoke-SnapshotWrite {
            if ($Path -match 'validateOnly=true') { return @{ id = 0 } }
            if ($Method -eq 'POST' -and $Path -match '/workitems/') {
                $fields = [ordered]@{ 'System.TeamProject' = 'PartsUnlimited'; 'System.WorkItemType' = 'Task' }
                foreach ($operation in $Body) { $fields[$operation.path.Substring(8)] = $operation.value }
                $item = [pscustomobject]@{ id = (100 + $script:targetFixture.Count); rev = 1; fields = [pscustomobject]$fields; relations = @() }
                $script:targetFixture += $item
                return $item
            }
            throw 'Unexpected target write.'
        }
    }

    AfterEach {
        $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = $script:savedSnapshotSourcePat
        $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = $script:savedSnapshotTargetPat
    }

    It 'PreflightValidatesOnlyAndReportsOmissionsWithoutCreatingItemsOrState' {
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        Assert-MockCalled Invoke-SnapshotWrite -Times 1 -Exactly -Scope It -ParameterFilter {
            $Path -eq 'PartsUnlimited/_apis/wit/workitems/$Task?validateOnly=true&api-version=7.1'
        }
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It -ParameterFilter { $Path -notmatch 'validateOnly=true' }
        (Test-Path -LiteralPath $script:StatePath) | Should Be $false
        $report = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw | ConvertFrom-Json
        $report.Status | Should Be 'PREFLIGHT_PASS'
        ($report.ManualReview[0].OmittedFields -join ',') | Should Match 'Custom.SourceOnly'
        ($report.ManualReview[0].OmittedFields -join ',') | Should Match 'System.AssignedTo'
        $markdown = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.md') -Raw
        $markdown | Should Match '\| Source ID \| Type \| Target ID \|'
        $markdown | Should Match '\| 10 \| Task \|  \|'
        $markdown | Should Match 'No history or comments\.'
        $markdown | Should Match 'System.AssignedTo, Custom.SourceOnly'
    }

    It 'ApplyCopiesCompatibleSnapshotAndPersistsVerifiedIdMapping' {
        $script:Apply = $true
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        $created = $script:targetFixture[0]
        $created.fields.'System.Title' | Should Be 'First item'
        $created.fields.'System.Description' | Should Be '<p>Current description</p>'
        $created.fields.'System.State' | Should Be 'To Do'
        $created.fields.'Custom.ReflectedWorkItemId' | Should Be 'https://dev.azure.com/gillesgazdemo/PartsUnlimited/_workitems/edit/10'
        ($created.fields.PSObject.Properties.Name -contains 'System.AssignedTo') | Should Be $false
        ($created.fields.PSObject.Properties.Name -contains 'System.CreatedDate') | Should Be $false
        ($created.fields.PSObject.Properties.Name -contains 'Custom.SourceOnly') | Should Be $false
        $state = Get-Content -LiteralPath $script:StatePath -Raw | ConvertFrom-Json -AsHashtable
        $state.Items['10'].TargetId | Should Be 100
        $report = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw | ConvertFrom-Json
        $report.Status | Should Be 'SNAPSHOT_VERIFIED_WITH_LIMITATIONS'
        $report.Verified | Should Be 1
        (Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.md') -Raw) | Should Match '\| 10 \| Task \| 100 \|'
        Assert-MockCalled Invoke-LinkApi -Times 0 -Exactly -Scope It -ParameterFilter { $Side -eq 'Source' -and $Method -notin @('GET', 'POST') }
    }

    It 'ResumeReusesVerifiedItemsWithoutCreatingDuplicates' {
        $script:Apply = $true
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        $script:targetFixture.Count | Should Be 1
        Assert-MockCalled Invoke-SnapshotWrite -Times 1 -Exactly -Scope It -ParameterFilter { $Path -notmatch 'validateOnly=true' }
    }

    It 'UnrelatedTargetItemBlocksAllWrites' {
        $script:Apply = $true
        $script:targetFixture = @([pscustomobject]@{ id = 800; fields = [pscustomobject]@{ 'System.Title' = 'Unrelated' } })
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It
    }

    It 'ChangedSourceOrEditedTargetBlocksResumeWithoutOverwriting' {
        $script:Apply = $true
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        $script:sourceFixture[0].rev = 3
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        $script:sourceFixture[0].rev = 2
        $script:targetFixture[0].fields.'System.Title' = 'User edited this'
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        $script:targetFixture[0].fields.'System.Title' | Should Be 'User edited this'
        Assert-MockCalled Invoke-SnapshotWrite -Times 1 -Exactly -Scope It -ParameterFilter { $Path -notmatch 'validateOnly=true' }
    }

    It 'MissingReflectedFieldFailsBeforeAnyWrite' {
        $script:fieldDefinitions = @($script:fieldDefinitions | Where-Object referenceName -ne 'Custom.ReflectedWorkItemId')
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It
    }

    It 'RelationPlanMapsOnlyInScopeLinksAndTrustedAttachments' {
        $script:sourceFixture[0].relations = @(
            @{ rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/workItems/11' }
            @{ rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/workItems/12' }
            @{ rel = 'Hyperlink'; url = 'https://example.test/' }
            @{ rel = 'AttachedFile'; url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; attributes = @{ name = 'example.txt' } }
        )
        $plan = Get-SnapshotRelationPlan $script:sourceFixture[0] @{ '10' = @{}; '11' = @{} }
        $plan.Internal.Count | Should Be 1
        $plan.Internal[0].SourceId | Should Be 11
        $plan.Attachments[0].attributes.name | Should Be 'example.txt'
        ($plan.Omitted -join ',') | Should Be 'System.LinkTypes.Related,Hyperlink'
        { Get-SnapshotAttachmentPath Source 'https://evil.example/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' } | Should Throw 'not a trusted'
        { Get-SnapshotAttachmentPath Source 'https://dev.azure.com/migratedemo12/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' } | Should Throw 'not a trusted'
    }

    It 'AttachmentUploadIsCheckpointedHashedAndTemporaryFileIsRemoved' {
        $script:SnapshotRunDirectory = $TestDrive
        $script:SnapshotState = @{ Attachments = @{} }
        $script:SnapshotApply = $true
        Mock Invoke-WebRequest { [IO.File]::WriteAllText($OutFile, 'attachment bytes') }
        $script:expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('attachment bytes')))
        Mock Get-LinkAttachmentHash { return $script:expectedHash }
        Mock Invoke-SnapshotWrite { return @{ url = 'https://dev.azure.com/migratedemo12/_apis/wit/attachments/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' } }
        $url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $entry = Copy-SnapshotAttachment $url 'example.txt'
        $entry.Hash | Should Be $script:expectedHash
        $entry.Url | Should Match '/migratedemo12/'
        $null = Copy-SnapshotAttachment $url 'example.txt'
        Assert-MockCalled Invoke-SnapshotWrite -Times 1 -Exactly -Scope It
        Assert-MockCalled Invoke-WebRequest -Times 1 -Exactly -Scope It -ParameterFilter { $MaximumRedirection -eq 0 }
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'attachment-*.tmp').Count | Should Be 0
    }

    It 'WriteTransportNeverRetriesOrUsesTheSourcePat' {
        $script:SnapshotApply = $true
        $script:LinkHeaders = @{ Source = @{ Authorization = 'source-read-only' }; Target = @{ Authorization = 'target-write' } }
        Mock Invoke-RestMethod { throw 'request failed' }
        { & $script:realSnapshotWrite POST 'PartsUnlimited/_apis/wit/workitems/$Task?api-version=7.1' @(@{ op = 'add'; path = '/fields/System.Title'; value = 'Example' }) } |
            Should Throw 'No write was retried'
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter {
            $Uri -like 'https://dev.azure.com/migratedemo12/*' -and $Headers.Authorization -eq 'target-write' -and $MaximumRedirection -eq 0
        }
        $script:SnapshotApply = $false
        { & $script:realSnapshotWrite POST 'PartsUnlimited/_apis/wit/workitems/$Task?api-version=7.1' @() } | Should Throw 'require -Apply'
        { & $script:realSnapshotWrite POST 'https://evil.example/' @() } | Should Throw 'Only PartsUnlimited'
    }

    It 'ApplyRemapsInternalLinksAndVerifiesAttachmentBytes' {
        $second = [pscustomobject]@{
            id = 11; rev = 1
            fields = [pscustomobject]@{ 'System.TeamProject' = 'PartsUnlimited'; 'System.WorkItemType' = 'Task'; 'System.Title' = 'Second item' }
            relations = @()
        }
        $script:sourceFixture += $second
        $script:sourceFixture[0].relations = @(
            @{ rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/workItems/11' }
            @{ rel = 'AttachedFile'; url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; attributes = @{ name = 'example.txt' } }
        )
        Mock Invoke-SnapshotWrite {
            if ($Path -match 'validateOnly=true') { return @{ id = 0 } }
            if ($Method -eq 'POST') {
                $fields = [ordered]@{ 'System.TeamProject' = 'PartsUnlimited'; 'System.WorkItemType' = 'Task' }
                foreach ($operation in $Body) { $fields[$operation.path.Substring(8)] = $operation.value }
                $item = [pscustomobject]@{ id = (100 + $script:targetFixture.Count); rev = 1; fields = [pscustomobject]$fields; relations = @() }
                $script:targetFixture += $item
                return $item
            }
            $id = [int]([regex]::Match($Path, 'workitems/(\d+)').Groups[1].Value)
            $item = $script:targetFixture | Where-Object id -eq $id
            $item.relations += [pscustomobject]$Body[1].value
            $item.rev++
            return $item
        }
        Mock Copy-SnapshotAttachment {
            $entry = @{ Url = 'https://dev.azure.com/migratedemo12/_apis/wit/attachments/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; Hash = 'ABC' }
            $script:SnapshotState.Attachments[$Url] = $entry
            return $entry
        }
        Mock Get-LinkAttachmentHash { return 'ABC' }
        $script:Apply = $true
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 0
        $relations = $script:targetFixture[0].relations
        $relations.Count | Should Be 2
        $relations[0].rel | Should Be 'System.LinkTypes.Related'
        $relations[0].url | Should Be 'https://dev.azure.com/migratedemo12/_apis/wit/workItems/101'
        $relations[1].rel | Should Be 'AttachedFile'
        $relations[1].attributes.name | Should Be 'example.txt'
        Assert-MockCalled Get-LinkAttachmentHash -Times 1 -Exactly -Scope It -ParameterFilter { $Side -eq 'Source' }
        Assert-MockCalled Get-LinkAttachmentHash -Times 1 -Exactly -Scope It -ParameterFilter { $Side -eq 'Target' }
        $report = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw | ConvertFrom-Json
        $report.Verified | Should Be 2
    }

    It 'AlreadyPresentRelationIsNotAddedAgain' {
        Mock Invoke-LinkApi {
            return @{ Data = @{ id = 100; rev = 3; relations = @(@{
                rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/migratedemo12/_apis/wit/workItems/101'
            }) } }
        }
        Add-SnapshotRelation 100 'System.LinkTypes.Related' 'https://dev.azure.com/migratedemo12/_apis/wit/workItems/101'
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It
    }

    It 'WhatIfDoesNotCreateItemsOrCheckpoint' {
        $script:Apply = $true
        (Invoke-PartsUnlimitedRestMigration -WhatIf) | Should Be 0
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It -ParameterFilter { $Path -notmatch 'validateOnly=true' }
        (Test-Path -LiteralPath $script:StatePath) | Should Be $false
        $report = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw | ConvertFrom-Json
        $report.Status | Should Be 'NOT_APPLIED'
    }

    It 'ValidationFailureStopsBeforeCreationAndRedactsPatFromReport' {
        $script:Apply = $true
        Mock Invoke-SnapshotWrite { throw 'Target rejected fake-target-write-pat fields' }
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        $json = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw
        $json | Should Not Match 'fake-target-write-pat'
        ($json | ConvertFrom-Json).Status | Should Be 'FAIL'
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It -ParameterFilter { $Path -notmatch 'validateOnly=true' }
    }

    It 'AttachmentHashMismatchFailsAndRemovesDownloadedTemporaryFile' {
        $script:SnapshotRunDirectory = $TestDrive
        $script:SnapshotState = @{ Attachments = @{} }
        Mock Invoke-WebRequest { [IO.File]::WriteAllText($OutFile, 'attachment bytes') }
        Mock Get-LinkAttachmentHash { return 'INCORRECT-HASH' }
        Mock Invoke-SnapshotWrite { return @{ url = 'https://dev.azure.com/migratedemo12/_apis/wit/attachments/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' } }
        { & $script:realCopySnapshotAttachment 'https://dev.azure.com/gillesgazdemo/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' 'example.txt' } |
            Should Throw 'hash does not match'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'attachment-*.tmp').Count | Should Be 0
    }

    It 'CheckpointLockPreventsConcurrentMigrationBeforeCloudAccess' {
        $lock = [IO.File]::Open("$($script:StatePath).lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
            Assert-MockCalled Get-LinkWorkItems -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It
        }
        finally { $lock.Dispose() }
    }

    It 'EmptySourceInventoryFailsInsteadOfReportingMigrationSuccess' {
        $script:sourceFixture = @()
        (Invoke-PartsUnlimitedRestMigration -Confirm:$false) | Should Be 1
        Assert-MockCalled Invoke-SnapshotWrite -Times 0 -Exactly -Scope It
        $report = Get-Content -LiteralPath (Join-Path $script:SnapshotRunDirectory 'report.json') -Raw | ConvertFrom-Json
        $report.Status | Should Be 'FAIL'
    }

    It 'AttachmentSizeLimitAllowsBoundaryAndRejectsNextByte' {
        $script:SnapshotRunDirectory = $TestDrive
        $script:SnapshotState = @{ Attachments = @{} }
        $script:simulatedAttachmentLength = 60MB
        Mock Invoke-WebRequest { [IO.File]::WriteAllText($OutFile, 'attachment bytes') }
        Mock Get-Item { return @{ Length = $script:simulatedAttachmentLength } } -ParameterFilter { $LiteralPath -like '*attachment-*.tmp' }
        $script:expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('attachment bytes')))
        Mock Get-LinkAttachmentHash { return $script:expectedHash }
        Mock Invoke-SnapshotWrite { return @{ url = 'https://dev.azure.com/migratedemo12/_apis/wit/attachments/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' } }
        $url = 'https://dev.azure.com/gillesgazdemo/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        (& $script:realCopySnapshotAttachment $url 'example.txt').Hash | Should Be $script:expectedHash
        $script:SnapshotState.Attachments.Clear()
        $script:simulatedAttachmentLength = 60MB + 1
        { & $script:realCopySnapshotAttachment $url 'example.txt' } | Should Throw '60 MiB upload limit'
        Assert-MockCalled Invoke-SnapshotWrite -Times 1 -Exactly -Scope It
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'attachment-*.tmp').Count | Should Be 0
    }

    It 'SourceInventoryUsesOnlyReadRequestsWithTheSourceCredential' {
        $script:LinkOrganizations = @{ Source = 'gillesgazdemo'; Target = 'migratedemo12' }
        $script:LinkHeaders = @{ Source = @{ Authorization = 'source-read-only' }; Target = @{ Authorization = 'target-write' } }
        Mock Invoke-RestMethod {
            if ($Method -eq 'POST') { return [pscustomobject]@{ workItems = @(@{ id = 10 }) } }
            return [pscustomobject]@{ value = @($script:sourceFixture[0]) }
        }
        Mock Invoke-LinkApi {
            if ($null -ne $Body) { & $script:realSnapshotRead $Side $Method $Path $Body }
            else { & $script:realSnapshotRead $Side $Method $Path }
        }
        $items = @(& $script:realSnapshotInventory Source PartsUnlimited)
        $items.Count | Should Be 1
        $items[0].id | Should Be 10
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter {
            $Method -eq 'POST' -and $Uri -like 'https://dev.azure.com/gillesgazdemo/PartsUnlimited/_apis/wit/wiql?*' -and
            $Headers.Authorization -eq 'source-read-only' -and ($Body | ConvertFrom-Json).query -like 'SELECT *'
        }
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter {
            $Method -eq 'GET' -and $Uri -like 'https://dev.azure.com/gillesgazdemo/_apis/wit/workitems?*' -and $Headers.Authorization -eq 'source-read-only'
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Exactly -Scope It -ParameterFilter { $Method -notin @('GET', 'POST') -or $Uri -notlike 'https://dev.azure.com/gillesgazdemo/*' }
    }
}

. (Join-Path $PSScriptRoot 'migrate-pull-requests.ps1') -SourceOrganization source -TargetOrganization target

Describe 'Pull request migration' {
    BeforeEach {
        [Environment]::SetEnvironmentVariable('PR_TEST_SOURCE', 'source-token')
        [Environment]::SetEnvironmentVariable('PR_TEST_TARGET', 'target-token')
        $script:prSource = [pscustomobject]@{
            pullRequestId = 12; status = 'active'; title = 'Example'; description = 'Full description'
            sourceRefName = 'refs/heads/feature'; targetRefName = 'refs/heads/main'; forkSource = $null; isDraft = $false
        }
        $script:prTarget = $null
        $script:prWriteCount = 0
        Mock Get-LinkProjects {
            if ($Side -eq 'Source') { return [pscustomobject]@{ id = 'source-project'; name = 'Project' } }
            return [pscustomobject]@{ id = 'target-project'; name = 'Project' }
        }
        Mock Get-PrWorkItemMap { return ,@{ 427 = 1 } }
        Mock Get-PrValues {
            if ($Side -eq 'Source') { return [pscustomobject]@{ id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; name = 'Repo' } }
            return [pscustomobject]@{ id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; name = 'Repo' }
        }
        Mock Get-PrList {
            if ($Side -eq 'Source') { return $script:prSource }
            if ($script:prTarget) { return $script:prTarget }
            return @()
        }
        Mock Invoke-LinkApi {
            if ($Side -eq 'Source') { return @{ Data = @($script:prSource)[0]; Headers = @{} } }
            return @{ Data = $script:prTarget; Headers = @{} }
        }
        Mock Get-PrRef { return 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
        Mock Get-PrLinkedItems { if ($Side -eq 'Source') { return 427 }; return 1 }
        Mock Repair-PrWorkItemLinks {}
        Mock Invoke-PrWrite {
            $script:prWriteCount++
            $script:prTarget = [pscustomobject]@{
                pullRequestId = 99; status = 'active'; title = $Body.title; description = $Body.description
                sourceRefName = $Body.sourceRefName; targetRefName = $Body.targetRefName
                artifactId = 'vstfs:///Git/PullRequestId/target-project%2Frepo%2F99'
            }
            return $script:prTarget
        }
    }

    AfterEach {
        [Environment]::SetEnvironmentVariable('PR_TEST_SOURCE', $null)
        [Environment]::SetEnvironmentVariable('PR_TEST_TARGET', $null)
    }

    It 'InventoryIsReadOnlyAndIncludesCompletedPullRequests' {
        $script:prSource = @($script:prSource, [pscustomobject]@{ pullRequestId = 13; status = 'completed'; title = 'Old' })
        $reportPath = Join-Path $TestDrive 'inventory.json'
        $statePath = Join-Path $TestDrive 'state.json'
        $result = Invoke-PrMigration source target '' $reportPath $statePath PR_TEST_SOURCE PR_TEST_TARGET
        $result | Should Be 2
        $report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
        ($report.Results.Status -join ',') | Should Be 'Planned,Historical'
        $report.Results[0].TargetWorkItems[0] | Should Be 1
        Test-Path -LiteralPath $statePath | Should Be $false
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
    }

    It 'ApplyCreatesVerifiesAndResumesWithoutDuplicatePullRequest' {
        $statePath = Join-Path $TestDrive 'state.json'
        $first = Join-Path $TestDrive 'first.json'
        $second = Join-Path $TestDrive 'second.json'
        (Invoke-PrMigration source target '' $first $statePath PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 0
        $one = Get-Content -LiteralPath $first -Raw | ConvertFrom-Json
        $one.Results[0].Status | Should Be 'Migrated'
        $one.Results[0].TargetId | Should Be 99
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
        $state.Entries['aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:12'].Status | Should Be 'Created'
        (Invoke-PrMigration source target '' $second $statePath PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 0
        $two = Get-Content -LiteralPath $second -Raw | ConvertFrom-Json
        $two.Results[0].Status | Should Be 'Existing'
        Assert-MockCalled Invoke-PrWrite -Times 1 -Exactly -Scope It
        Assert-MockCalled Repair-PrWorkItemLinks -Times 2 -Exactly -Scope It -ParameterFilter { $PullRequestId -eq 99 -and $TargetWorkItemIds[0] -eq 1 }
    }

    It 'SkipsPullRequestWhenWorkItemMappingIsMissing' {
        Mock Get-PrWorkItemMap { return ,@{} }
        $path = Join-Path $TestDrive 'missing.json'
        $state = Join-Path $TestDrive 'missing-state.json'
        (Invoke-PrMigration source target '' $path $state PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 2
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Results[0].Reason | Should Match 'Unmapped or ambiguous'
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
    }

    It 'NeverRetriesAnUncertainCreateWithoutManualReview' {
        Mock Invoke-PrWrite { $script:prWriteCount++; throw 'destination request timed out' }
        $statePath = Join-Path $TestDrive 'uncertain-state.json'
        $first = Join-Path $TestDrive 'uncertain-first.json'
        $second = Join-Path $TestDrive 'uncertain-second.json'
        (Invoke-PrMigration source target '' $first $statePath PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 1
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
        $state.Entries['aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:12'].Status | Should Be 'Pending'
        (Invoke-PrMigration source target '' $second $statePath PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 2
        $report = Get-Content -LiteralPath $second -Raw | ConvertFrom-Json
        $report.Results[0].Reason | Should Match 'uncertain outcome'
        Assert-MockCalled Invoke-PrWrite -Times 1 -Exactly -Scope It
    }

    It 'SkipsExistingUnmarkedPullRequestWithSameBranches' {
        $script:prTarget = [pscustomobject]@{
            pullRequestId = 30; status = 'active'; description = 'Existing'
            sourceRefName = 'refs/heads/feature'; targetRefName = 'refs/heads/main'
        }
        $path = Join-Path $TestDrive 'conflict.json'
        (Invoke-PrMigration source target '' $path (Join-Path $TestDrive 'conflict-state.json') PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 2
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Results[0].Reason | Should Match 'unmarked'
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
    }

    It 'SkipsChangedOrForkedBranchesWithoutWriting' {
        Mock Get-PrRef { if ($Side -eq 'Source') { return 'aaaaaaaa' }; return 'bbbbbbbb' }
        $path = Join-Path $TestDrive 'drift.json'
        (Invoke-PrMigration source target '' $path (Join-Path $TestDrive 'drift-state.json') PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 2
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Results[0].Reason | Should Match 'commits differ'
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
        $script:prSource.forkSource = [pscustomobject]@{ id = 'fork' }
        (Test-PrBranches 'P' 'R' 'P' 'R' $script:prSource) | Should Match 'Fork'
    }

    It 'SkipsPullRequestWhenDestinationBranchIsMissing' {
        Mock Get-PrRef { if ($Side -eq 'Source') { return 'aaaaaaaa' }; return $null }
        $path = Join-Path $TestDrive 'missing-branch.json'
        (Invoke-PrMigration source target '' $path (Join-Path $TestDrive 'missing-branch-state.json') PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 2
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Results[0].Reason | Should Match 'Branch missing'
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
    }

    It 'ReportsFailedWhenDestinationWorkItemLinksCannotBeVerified' {
        Mock Repair-PrWorkItemLinks { throw 'Destination PR work item links could not be verified' }
        $path = Join-Path $TestDrive 'unverified.json'
        (Invoke-PrMigration source target '' $path (Join-Path $TestDrive 'unverified-state.json') PR_TEST_SOURCE PR_TEST_TARGET -Apply -Confirm:$false) | Should Be 1
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Results[0].Status | Should Be 'Failed'
        $report.Results[0].Reason | Should Match 'could not be verified'
    }

    It 'WhatIfDoesNotCreateStateOrCloudResources' {
        $path = Join-Path $TestDrive 'whatif.json'
        $state = Join-Path $TestDrive 'whatif-state.json'
        (Invoke-PrMigration source target '' $path $state PR_TEST_SOURCE PR_TEST_TARGET -Apply -WhatIf) | Should Be 0
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $report.Mode | Should Be 'Inventory'
        Test-Path -LiteralPath $state | Should Be $false
        Assert-MockCalled Invoke-PrWrite -Times 0 -Exactly -Scope It
    }
}

Describe 'PR inventory and mapping' {
    It 'PaginatesPullRequests' {
        Mock Get-PrValues {
            if ($Path -match 'skip=0&') {
                return @(1..100 | ForEach-Object { [pscustomobject]@{ pullRequestId = $_ } })
            }
            return [pscustomobject]@{ pullRequestId = 101 }
        }
        $prs = @(Get-PrList Source 'Project' 'repo')
        $prs.Count | Should Be 101
        $prs[-1].pullRequestId | Should Be 101
    }

    It 'RejectsRepeatedPullRequestIdsAcrossPages' {
        Mock Get-PrValues {
            if ($Path -match 'skip=0&') {
                return @(1..100 | ForEach-Object { [pscustomobject]@{ pullRequestId = $_ } })
            }
            return [pscustomobject]@{ pullRequestId = 100 }
        }
        $errorMessage = ''
        try { $null = @(Get-PrList Source 'Project' 'repo') }
        catch { $errorMessage = $_.Exception.Message }
        $errorMessage | Should Match 'repeated PR ID'
    }

    It 'ExcludesAmbiguousReflectedWorkItemMappings' {
        Mock Get-LinkWorkItems {
            return @(
                [pscustomobject]@{ id = 1; fields = [pscustomobject]@{ 'Custom.ReflectedWorkItemId' = 'https://dev.azure.com/source/P/_workitems/edit/427' } }
                [pscustomobject]@{ id = 2; fields = [pscustomobject]@{ 'Custom.ReflectedWorkItemId' = 'https://dev.azure.com/source/P/_workitems/edit/427' } }
                [pscustomobject]@{ id = 3; fields = [pscustomobject]@{ 'Custom.ReflectedWorkItemId' = 'https://dev.azure.com/source/P/_workitems/edit/428' } }
            )
        }
        $map = Get-PrWorkItemMap @([pscustomobject]@{ name = 'P' }) source
        $map.ContainsKey(427) | Should Be $false
        $map[428] | Should Be 3
    }
}

Describe 'PR work item link repair' {
    It 'AddsOnlyMissingLinksAndVerifiesThem' {
        Mock Invoke-LinkApi {
            return @{ Data = [pscustomobject]@{ id = 1; rev = 4; relations = @() }; Headers = @{} }
        }
        Mock Invoke-PrWrite { return [pscustomobject]@{ id = 1 } }
        Mock Get-PrLinkedItems { return 1 }
        Repair-PrWorkItemLinks 'P' 'R' 99 @(1) 'vstfs:///Git/PullRequestId/aaa%2Fbbb%2F99'
        Assert-MockCalled Invoke-PrWrite -Exactly -Times 1 -Scope It -ParameterFilter {
            $Method -eq 'PATCH' -and $Body[0].op -eq 'test' -and $Body[0].value -eq 4 -and $Body[1].value.attributes.name -eq 'Pull Request'
        }
    }

    It 'DoesNotDuplicateExistingWorkItemRelation' {
        Mock Invoke-LinkApi {
            return @{ Data = [pscustomobject]@{
                id = 1; rev = 5; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = 'vstfs:///Git/PullRequestId/aaa%2Fbbb%2F99' })
            }; Headers = @{} }
        }
        Mock Invoke-PrWrite {}
        Mock Get-PrLinkedItems { return 1 }
        Repair-PrWorkItemLinks 'P' 'R' 99 @(1) 'vstfs:///Git/PullRequestId/aaa%2Fbbb%2F99'
        Assert-MockCalled Invoke-PrWrite -Exactly -Times 0 -Scope It
    }

    It 'FailsWhenPatchedRelationIsNotReturnedByDestinationPullRequest' {
        Mock Invoke-LinkApi { return @{ Data = [pscustomobject]@{ id = 1; rev = 4; relations = @() }; Headers = @{} } }
        Mock Invoke-PrWrite { return [pscustomobject]@{ id = 1 } }
        Mock Get-PrLinkedItems { return @() }
        $errorMessage = ''
        try { Repair-PrWorkItemLinks 'P' 'R' 99 @(1) 'vstfs:///Git/PullRequestId/aaa%2Fbbb%2F99' }
        catch { $errorMessage = $_.Exception.Message }
        $errorMessage | Should Match 'links could not be verified: 1'
        Assert-MockCalled Invoke-PrWrite -Exactly -Times 1 -Scope It
    }
}

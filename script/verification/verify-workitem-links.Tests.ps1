. (Join-Path $PSScriptRoot 'verify-workitem-links.ps1') -SourceOrganization source -TargetOrganization target

Describe 'Work item link verification' {
    BeforeEach {
        $script:LinkOrganizations = @{ Source = 'source'; Target = 'target' }
        $script:LinkFindings = [System.Collections.Generic.List[object]]::new()
        $script:LinkSourceItems = @{}
        $script:LinkTargetItems = @{}
        $script:LinkProjectNames = @{}
    }

    It 'RecognizesRemappedWorkItemRelationAndRejectsWrongOrganization' {
        $source = [pscustomobject]@{ id = 427; relations = @([pscustomobject]@{ rel = 'System.LinkTypes.Hierarchy-Reverse'; url = 'https://dev.azure.com/source/_apis/wit/workItems/440' }) }
        $target = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'System.LinkTypes.Hierarchy-Reverse'; url = 'https://dev.azure.com/target/Project/_apis/wit/workItems/14' }) }
        Compare-LinkWorkItem $source $target 'Project' @{ 440 = 14 } @{} @{}
        $script:LinkFindings[0].Status | Should Be 'Pass'
        $target.relations[0].url = 'https://dev.azure.com/source/_apis/wit/workItems/14'
        Compare-LinkWorkItem $source $target 'Project' @{ 440 = 14 } @{} @{}
        $script:LinkFindings[1].Status | Should Be 'Fail'
    }

    It 'ReportsUnmappedRelatedWorkItemAsInconclusive' {
        $source = [pscustomobject]@{ id = 427; relations = @([pscustomobject]@{ rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/source/_apis/wit/workItems/440' }) }
        $target = [pscustomobject]@{ id = 1; relations = @() }
        Compare-LinkWorkItem $source $target 'Project' @{} @{} @{}
        $script:LinkFindings[0].Status | Should Be 'Inconclusive'
        $script:LinkFindings[0].Details | Should Match '440'
    }

    It 'MapsGitArtifactIdsAndFlagsMissingArtifact' {
        $sourceProject = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $targetProject = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $sourceRepo = 'cccccccc-cccc-cccc-cccc-cccccccccccc'
        $targetRepo = 'dddddddd-dddd-dddd-dddd-dddddddddddd'
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = "vstfs:///Git/Commit/$sourceProject%2F$sourceRepo%2Fabcdef" }) }
        $target = [pscustomobject]@{ id = 2; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = "vstfs:///Git/Commit/$targetProject%2F$targetRepo%2Fabcdef" }) }
        Compare-LinkWorkItem $source $target 'Project' @{} @{ $sourceProject = $targetProject } @{ $sourceRepo = $targetRepo }
        $script:LinkFindings[0].Status | Should Be 'Pass'
        $target.relations = @()
        Compare-LinkWorkItem $source $target 'Project' @{} @{ $sourceProject = $targetProject } @{ $sourceRepo = $targetRepo }
        $script:LinkFindings[1].Category | Should Be 'GitRelation'
        $script:LinkFindings[1].Status | Should Be 'Fail'
    }

    It 'MarksUnknownRelationAndUnmappedGitArtifactInconclusive' {
        $source = [pscustomobject]@{ id = 1; relations = @(
            [pscustomobject]@{ rel = 'AttachedFile'; url = 'https://example.test/attachment' },
            [pscustomobject]@{ rel = 'ArtifactLink'; url = 'vstfs:///Git/Commit/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa%2Fcccccccc-cccc-cccc-cccc-cccccccccccc%2Fabcdef' }
        ) }
        Compare-LinkWorkItem $source ([pscustomobject]@{ id = 2; relations = @() }) 'Project' @{} @{} @{}
        $script:LinkFindings.Count | Should Be 2
        @($script:LinkFindings | Where-Object Status -eq 'Inconclusive').Count | Should Be 2
    }

    It 'DetectsSourceUrlAndMissingExternalUrlWithoutWritingSecrets' {
        $sourceText = 'https://dev.azure.com/source/project/_workitems/edit/427?token=secret and https://example.test/missing?token=secret'
        Compare-LinkText 'Project' 427 1 'System.Description' $sourceText 'https://dev.azure.com/source/project/_workitems/edit/427?token=secret'
        $script:LinkFindings.Count | Should Be 2
        $script:LinkFindings[0].Status | Should Be 'Warning'
        $script:LinkFindings[1].Status | Should Be 'Fail'
        ($script:LinkFindings | ConvertTo-Json) | Should Not Match 'secret'
    }

    It 'AcceptsPreservedExternalUrlAndReportsChangedSourceUrlAsInconclusive' {
        Compare-LinkText 'Project' 427 1 'Comments' 'https://example.test/a and https://dev.azure.com/source/P/_workitems/edit/427' 'https://example.test/a and https://dev.azure.com/target/P/_workitems/edit/1'
        $script:LinkFindings.Count | Should Be 2
        $script:LinkFindings[0].Status | Should Be 'Pass'
        $script:LinkFindings[1].Status | Should Be 'Inconclusive'
    }

    It 'VerifiesMappedWorkItemAndRepositoryUrlsInContent' {
        $source = 'https://dev.azure.com/source/Old/_workitems/edit/440 and https://dev.azure.com/source/Old/_git/Repo?version=GBmain'
        $target = 'https://dev.azure.com/target/New/_workitems/edit/14 and https://dev.azure.com/target/New/_git/Repo?version=GBmain'
        Compare-LinkText 'Old' 427 1 'System.Description' $source $target @{ 440 = 14 } @{ Old = 'New' }
        @($script:LinkFindings | Where-Object Status -eq 'Pass').Count | Should Be 2
        Compare-LinkText 'Old' 427 1 'System.Description' $source ($target -replace '/14', '/440') @{ 440 = 14 } @{ Old = 'New' }
        @($script:LinkFindings | Where-Object Status -eq 'Fail').Count | Should Be 1
    }

    It 'DoesNotMapRelationsPointingToOtherOrganizations' {
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'System.LinkTypes.Related'; url = 'https://dev.azure.com/other/_apis/wit/workItems/440' }) }
        Compare-LinkWorkItem $source ([pscustomobject]@{ id = 2; relations = @() }) 'Project' @{ 440 = 14 } @{} @{}
        $script:LinkFindings[0].Status | Should Be 'Inconclusive'
    }

    It 'VerifiesRemappedHyperlinksAsWellAsNativeRelations' {
        $source = [pscustomobject]@{ id = 427; relations = @([pscustomobject]@{ rel = 'Hyperlink'; url = 'https://dev.azure.com/source/Project/_workitems/edit/440' }) }
        $target = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'Hyperlink'; url = 'https://dev.azure.com/target/Project/_workitems/edit/14' }) }
        Compare-LinkWorkItem $source $target 'Project' @{ 440 = 14 } @{} @{}
        $script:LinkFindings[0].Status | Should Be 'Pass'
        $target.relations[0].url = 'https://dev.azure.com/target/Project/_workitems/edit/440'
        Compare-LinkWorkItem $source $target 'Project' @{ 440 = 14 } @{} @{}
        $script:LinkFindings[1].Status | Should Be 'Fail'
    }

    It 'PaginatesCommentsAndRejectsRepeatedContinuationTokens' {
        Mock Invoke-LinkApi {
            if ($Path -match 'continuationToken=') { return @{ Data = [pscustomobject]@{ comments = @([pscustomobject]@{ text = 'second' }); continuationToken = $null }; Headers = @{} } }
            return @{ Data = [pscustomobject]@{ comments = @([pscustomobject]@{ text = 'first' }); continuationToken = 'next' }; Headers = @{} }
        }
        $comments = @(Get-LinkComments Source 'Project' 1)
        ($comments.text -join ',') | Should Be 'first,second'
        Mock Invoke-LinkApi { return @{ Data = [pscustomobject]@{ comments = @(); continuationToken = 'same' }; Headers = @{} } }
        { Get-LinkComments Source 'Project' 1 } | Should Throw 'Repeated comment continuation token'
    }

    It 'ReadsWorkItemsInBoundedBatchesAndRetainsRelations' {
        Mock Invoke-LinkApi {
            if ($Method -eq 'POST') {
                return @{ Data = [pscustomobject]@{ workItems = @([pscustomobject]@{ id = 1 }, [pscustomobject]@{ id = 2 }) }; Headers = @{} }
            }
            return @{ Data = [pscustomobject]@{ value = @(
                [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'Hyperlink'; url = 'https://example.test/a' }) },
                [pscustomobject]@{ id = 2; relations = @() }
            ) }; Headers = @{} }
        }
        $items = @(Get-LinkWorkItems Source 'Project')
        $items.Count | Should Be 2
        $items[0].relations[0].url | Should Be 'https://example.test/a'
        Assert-MockCalled Invoke-LinkApi -Exactly -Times 1 -Scope It -ParameterFilter { $Method -eq 'GET' -and $Path -match 'ids=1,2' }
    }

    It 'RejectsMalformedInventoryResponsesRatherThanReportingSuccess' {
        Mock Invoke-LinkApi { return @{ Data = [pscustomobject]@{}; Headers = @{} } }
        { Get-LinkProjects Source } | Should Throw 'Unexpected project list response'
        { Get-LinkWorkItems Source 'Project' } | Should Throw 'Unexpected WIQL response'
    }

    It 'DistinguishesMissingFieldFromMissingOrAmbiguousCandidates' {
        $source = [pscustomobject]@{ id = 4; fields = [pscustomobject]@{ 'System.WorkItemType' = 'Bug'; 'System.Title' = 'Example' } }
        $target = [pscustomobject]@{ id = 8; fields = [pscustomobject]@{ 'System.TeamProject' = 'New'; 'System.WorkItemType' = 'Bug'; 'System.Title' = 'Example' } }
        (Get-LinkMappingDiagnostic $source @() 'New').Reason | Should Be 'NoCandidate'
        $diagnostic = Get-LinkMappingDiagnostic $source @($target) 'New'
        $diagnostic.Reason | Should Be 'CandidateWithoutReflectedId'
        $diagnostic.Candidates[0] | Should Be 8
        $target.fields | Add-Member NoteProperty 'Custom.ReflectedWorkItemId' 'https://dev.azure.com/source/_workitems/edit/999'
        (Get-LinkMappingDiagnostic $source @($target) 'New').Reason | Should Be 'CandidateWithDifferentReflectedId'
        (Get-LinkMappingDiagnostic $source @($target, $target) 'New').Reason | Should Be 'MultipleCandidates'
        (Get-LinkMappingDiagnostic $source @() '').Reason | Should Be 'DestinationProjectMissing'
    }

    It 'TestManagementCandidateDoesNotClaimIdentityOrMigration' {
        $source = [pscustomobject]@{ id = 473; fields = [pscustomobject]@{ 'System.WorkItemType' = 'Test Plan'; 'System.Title' = 'Plan' } }
        $sourceTest = [pscustomobject]@{ Kind = 'Test Plan'; Id = 473; Name = 'Plan'; PlanName = ''; ParentName = '' }
        $targetTest = [pscustomobject]@{ Kind = 'Test Plan'; Id = 20; Name = 'Plan'; PlanName = ''; ParentName = '' }
        $diagnostic = Get-LinkMappingDiagnostic $source @() 'New' @($sourceTest) @($targetTest)
        $diagnostic.Reason | Should Be 'TestManagementCandidate'
        $diagnostic.Candidates[0] | Should Be 20
        $diagnostic.Details | Should Match 'not proven'
        (Get-LinkMappingDiagnostic $source @() 'New' @($sourceTest) @()).Reason | Should Be 'TestManagementNoCandidate'
        (Get-LinkMappingDiagnostic $source @() 'New' @() @() 'HTTP 403').Reason | Should Be 'TestManagementUnavailable'
    }

    It 'CollectsPaginatedTestPlansAndSuitesWithoutFlatteningCandidates' {
        Mock Invoke-LinkApi {
            if ($Path -match 'plans\?' -and $Path -notmatch 'continuationToken=') {
                return @{ Data = [pscustomobject]@{ value = @([pscustomobject]@{ id = 10; name = 'Plan' }) }; Headers = @{ 'x-ms-continuationtoken' = 'next' } }
            }
            if ($Path -match 'plans\?' -and $Path -match 'continuationToken=') {
                return @{ Data = [pscustomobject]@{ value = @() }; Headers = @{} }
            }
            return @{ Data = [pscustomobject]@{ value = @([pscustomobject]@{ id = 11; name = 'Suite'; parentSuite = [pscustomobject]@{ name = 'Root' } }) }; Headers = @{} }
        }
        $inventory = @(Get-LinkTestInventory Source 'Project')
        $inventory.Count | Should Be 2
        $inventory[1].Kind | Should Be 'Test Suite'
        $inventory[1].ParentName | Should Be 'Root'
        $inventory[1].PlanName | Should Be 'Plan'
    }

    It 'ComparesAttachmentContentsAndTreatsDownloadFailureAsInconclusive' {
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'AttachedFile'; url = 'source-url'; attributes = [pscustomobject]@{ name = 'a.txt' } }) }
        $target = [pscustomobject]@{ id = 2; relations = @([pscustomobject]@{ rel = 'AttachedFile'; url = 'target-url'; attributes = [pscustomobject]@{ name = 'a.txt' } }) }
        Mock Get-LinkAttachmentHash { return 'same-hash' }
        Compare-LinkWorkItem $source $target 'Project' @{} @{} @{}
        $script:LinkFindings[0].Reason | Should Be 'ContentHashMatch'
        Mock Get-LinkAttachmentHash { if ($Side -eq 'Target') { return 'different' }; return 'same-hash' }
        Compare-LinkWorkItem $source $target 'Project' @{} @{} @{}
        $script:LinkFindings[1].Reason | Should Be 'ContentHashMismatch'
        Mock Get-LinkAttachmentHash { throw 'download failed' }
        Compare-LinkWorkItem $source $target 'Project' @{} @{} @{}
        $script:LinkFindings[2].Status | Should Be 'Inconclusive'
        $script:LinkFindings[2].Reason | Should Be 'AttachmentReadFailed'
    }

    It 'DoesNotAssumePullRequestIdsSurviveMigration' {
        $project = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $repo = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $url = "vstfs:///Git/PullRequestId/$project%2F$repo%2F21"
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = $url }) }
        Compare-LinkWorkItem $source ([pscustomobject]@{ id = 2; relations = @() }) 'Project' @{} @{ $project = $project } @{ $repo = $repo }
        $script:LinkFindings[0].Status | Should Be 'Inconclusive'
        $script:LinkFindings[0].Reason | Should Be 'PullRequestIdRequiresMapping'
    }

    It 'DistinguishesGitMappingFailuresAndCaseSensitiveReferences' {
        $p = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $r = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = "vstfs:///Git/Ref/$p%2F$r%2FGBMain" }) }
        $target = [pscustomobject]@{ id = 2; relations = @([pscustomobject]@{ rel = 'ArtifactLink'; url = "vstfs:///Git/Ref/$p%2F$r%2FGBmain" }) }
        Compare-LinkWorkItem $source $target 'P' @{} @{ $p = $p } @{ $r = $r }
        $script:LinkFindings[0].Status | Should Be 'Fail'
        Compare-LinkWorkItem $source $target 'P' @{} @{} @{ $r = $r }
        $script:LinkFindings[1].Reason | Should Be 'RepositoryOrProjectMappingMissing'
        $script:LinkFindings[1].Details | Should Match $p
    }

    It 'DoesNotTreatCaseChangedExternalUrlAsTheSameLink' {
        Compare-LinkText 'P' 1 2 'Description' 'https://example.test/Secret' 'https://example.test/secret'
        $script:LinkFindings[0].Status | Should Be 'Fail'
    }

    It 'KeepsAttachmentComparisonInconclusiveWhenAnUnnamedCandidateExists' {
        $source = [pscustomobject]@{ id = 1; relations = @([pscustomobject]@{ rel = 'AttachedFile'; url = 'source'; attributes = [pscustomobject]@{ name = 'x.txt' } }) }
        $target = [pscustomobject]@{ id = 2; relations = @(
            [pscustomobject]@{ rel = 'AttachedFile'; url = 'target'; attributes = [pscustomobject]@{ name = 'x.txt' } },
            [pscustomobject]@{ rel = 'AttachedFile'; url = 'other'; attributes = [pscustomobject]@{} }
        ) }
        Mock Get-LinkAttachmentHash { if ($Side -eq 'Source') { return 'source-hash' }; return 'different-hash' }
        Compare-LinkWorkItem $source $target 'P' @{} @{} @{}
        $script:LinkFindings[0].Status | Should Be 'Inconclusive'
    }

    It 'BuildsSafeClickableReportsAndCountsSuccessfulChecks' {
        $script:LinkSourceItems[1] = [pscustomobject]@{ fields = [pscustomobject]@{ 'System.WorkItemType' = 'Bug'; 'System.Title' = 'Title | example [text]' } }
        $script:LinkTargetItems[2] = [pscustomobject]@{ fields = [pscustomobject]@{ 'System.TeamProject' = 'Project' } }
        Add-LinkFinding 'Pass' 'WorkItemRelation' 'Project' 1 2 'Matched relation' 'RelationMatch'
        $finding = $script:LinkFindings[0]
        $finding.SourceType | Should Be 'Bug'
        $finding.SourceUrl | Should Be 'https://dev.azure.com/source/_workitems/edit/1'
        $report = [ordered]@{
            SourceOrganization = 'source'; TargetOrganization = 'target'; Findings = @($finding); Limitations = @('Not all links are checked.')
            Summary = @{ Projects = 1; SourceWorkItems = 1; MappedWorkItems = 1; Pass = 1; Fail = 0; Warning = 0; Inconclusive = 0 }
        }
        $json = Join-Path $TestDrive 'readable.json'
        $markdown = Write-LinkReport $report $json
        $text = Get-Content -LiteralPath $markdown -Raw
        $text | Should Match '\[1\]\(https://dev\.azure\.com/source/_workitems/edit/1\)'
        $text | Should Match 'Title \\[|] example'
        $text | Should Match '\\\[text\\\]'
        ($text -split '## Check Details')[0].TrimEnd() | Should Be @'
# Work Item Link Verification Report

- **Source organization:** source
- **Target organization:** target

## Summary

- **Projects:** 1
- **Source work items:** 1
- **Mapped work items:** 1

| Status | Count |
|---|---:|
| 🟢 Pass | 1 |
| 🟠 Warning | 0 |
| 🔴 Fail | 0 |
| 🔵 Inconclusive | 0 |

## How to Read the Results

- 🟢 **Pass:** The checked link matched the expected target or was preserved as expected.
- 🟠 **Warning:** The link requires review. Read the details before approving the migration.
- 🔴 **Fail:** The expected link was missing or incorrect. Review the details; this does not necessarily mean the work item itself is missing.
- 🔵 **Inconclusive:** The check could not establish a reliable result. This is not proof of missing data.
- **Mapped work items** have a target match based on the reflected source ID. This count does not mean all their links passed verification.
- **Candidates** are possible matches, not verified mappings. Use the reason code and details to investigate.

## Limitations
- Not all links are checked.
'@.Replace("`r`n", "`n")
        ($text -split "`n" | Where-Object { $_ -like '| Status |*' }) | Should Be '| Status | Count |', '| Status | Category | Source project | Target project | Work item type | Work item title | Source work item | Target work item | Candidates | Reason code | Details |'
        $text | Should Match 'Not all links are checked'
        { Write-LinkReport $report $json } | Should Throw 'Report already exists'
    }

    It 'ColorsEachMarkdownStatusWithoutChangingJsonStatuses' {
        Add-LinkFinding 'Pass' 'Mapping' 'Project' 1 2 'Matched'
        Add-LinkFinding 'Fail' 'Mapping' 'Project' 3 4 'Missing'
        Add-LinkFinding 'Warning' 'Mapping' 'Project' 5 6 'Warning'
        Add-LinkFinding 'Inconclusive' 'Mapping' 'Project' 7 0 'Unknown'
        $report = [ordered]@{
            SourceOrganization = 'source'; TargetOrganization = 'target'; Findings = @($script:LinkFindings); Limitations = @()
            Summary = @{ Projects = 1; SourceWorkItems = 4; MappedWorkItems = 3; Pass = 1; Fail = 1; Warning = 1; Inconclusive = 1 }
        }
        $json = Join-Path $TestDrive 'colored.json'
        $markdown = Write-LinkReport $report $json
        $text = Get-Content -LiteralPath $markdown -Raw
        $text | Should Match '🟢 Pass'
        $text | Should Match '🔴 Fail'
        $text | Should Match '🟠 Warning'
        $text | Should Match '🔵 Inconclusive'
        $text | Should Match '\| 🟢 Pass \| 1 \|'
        $text | Should Match '\| 🔴 Fail \| 1 \|'
        $text | Should Match '\| 🟠 Warning \| 1 \|'
        $text | Should Match '\| 🔵 Inconclusive \| 1 \|'
        $saved = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
        ($saved.Findings.Status -join ',') | Should Be 'Pass,Fail,Warning,Inconclusive'
    }

    It 'ProcessesAllProjectsAndReportsMissingMappingsWithoutCloudAccess' {
        $sourcePatName = 'LINK_TEST_SOURCE_PAT'
        $targetPatName = 'LINK_TEST_TARGET_PAT'
        [Environment]::SetEnvironmentVariable($sourcePatName, 'test-source')
        [Environment]::SetEnvironmentVariable($targetPatName, 'test-target')
        try {
            Mock Get-LinkProjects {
                if ($Side -eq 'Source') { return @([pscustomobject]@{ name = 'One'; id = 'a' }, [pscustomobject]@{ name = 'Two'; id = 'b' }) }
                return @([pscustomobject]@{ name = 'One'; id = 'c' }, [pscustomobject]@{ name = 'Two'; id = 'd' })
            }
            Mock Get-LinkWorkItems {
                if ($Side -eq 'Source') {
                    $id = if ($Project -eq 'One') { 427 } else { 428 }
                    return [pscustomobject]@{ id = $id; fields = [pscustomobject]@{ 'System.TeamProject' = $Project }; relations = @() }
                }
                if ($Project -eq 'One') {
                    return [pscustomobject]@{ id = 1; fields = [pscustomobject]@{ 'System.TeamProject' = 'One'; 'Custom.ReflectedWorkItemId' = 'https://dev.azure.com/source/One/_workitems/edit/427' }; relations = @() }
                }
                return @()
            }
            Mock Invoke-LinkApi { return @{ Data = [pscustomobject]@{ value = @() }; Headers = @{} } }
            Mock Get-LinkComments { return @() }
            $path = Join-Path $TestDrive 'links.json'
            $result = Invoke-LinkVerification 'source' 'target' '' $path $sourcePatName $targetPatName
            $result | Should Be 2
            $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $report.Summary.Projects | Should Be 2
            $report.Summary.SourceWorkItems | Should Be 2
            $report.Summary.MappedWorkItems | Should Be 1
            $report.Findings[0].SourceId | Should Be 428
            $report.Findings[0].Reason | Should Be 'NoCandidate'
            Test-Path -LiteralPath (Join-Path $TestDrive 'links.md') | Should Be $true
            { Invoke-LinkVerification 'source' 'target' '' $path $sourcePatName $targetPatName } | Should Throw 'Report already exists'
        }
        finally {
            [Environment]::SetEnvironmentVariable($sourcePatName, $null)
            [Environment]::SetEnvironmentVariable($targetPatName, $null)
        }
    }

    It 'UsesTestPlansApiForUnmappedPlansAndIncludesCandidateLinks' {
        [Environment]::SetEnvironmentVariable('LINK_TEST_SOURCE_PAT', 'test-source')
        [Environment]::SetEnvironmentVariable('LINK_TEST_TARGET_PAT', 'test-target')
        try {
            Mock Get-LinkProjects { if ($Side -eq 'Source') { return [pscustomobject]@{ name = 'P'; id = 'a' } }; return [pscustomobject]@{ name = 'P'; id = 'b' } }
            Mock Get-LinkWorkItems {
                if ($Side -eq 'Source') { return [pscustomobject]@{ id = 473; fields = [pscustomobject]@{ 'System.TeamProject' = 'P'; 'System.WorkItemType' = 'Test Plan'; 'System.Title' = 'Plan' }; relations = @() } }
                return @()
            }
            Mock Invoke-LinkApi { return @{ Data = [pscustomobject]@{ value = @() }; Headers = @{} } }
            Mock Get-LinkTestInventory {
                $id = if ($Side -eq 'Source') { 473 } else { 42 }
                return [pscustomobject]@{ Kind = 'Test Plan'; Id = $id; Name = 'Plan'; PlanName = ''; ParentName = '' }
            }
            $path = Join-Path $TestDrive 'test-plans.json'
            $result = Invoke-LinkVerification 'source' 'target' '' $path 'LINK_TEST_SOURCE_PAT' 'LINK_TEST_TARGET_PAT'
            $result | Should Be 2
            $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $report.Findings[0].Reason | Should Be 'TestManagementCandidate'
            $report.Findings[0].CandidateUrls[0] | Should Be 'https://dev.azure.com/target/_workitems/edit/42'
            $report.Findings[0].SourceType | Should Be 'Test Plan'
            Assert-MockCalled Get-LinkTestInventory -Exactly -Times 2 -Scope It
        }
        finally {
            [Environment]::SetEnvironmentVariable('LINK_TEST_SOURCE_PAT', $null)
            [Environment]::SetEnvironmentVariable('LINK_TEST_TARGET_PAT', $null)
        }
    }
}

Describe 'Attachment endpoint validation' {
    It 'RefusesUntrustedAttachmentEndpointsBeforeAnyDownload' {
        $script:LinkOrganizations = @{ Source = 'source'; Target = 'target' }
        { Get-LinkAttachmentHash Source 'https://evil.example/source/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' } | Should Throw 'not a trusted'
        { Get-LinkAttachmentHash Source 'https://dev.azure.com/target/_apis/wit/attachments/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' } | Should Throw 'not a trusted'
    }
}

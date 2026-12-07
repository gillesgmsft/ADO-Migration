. (Join-Path $PSScriptRoot 'migrate-azure-devops.ps1')
$script:realCopyMigrationQueries = ${function:Copy-MigrationQueries}
$script:realMigrationNative = ${function:Invoke-MigrationNative}

Describe 'Migration native error output' {
    BeforeEach {
        $script:MigrationSecrets = @('fake-source-pat')
        $script:MigrationLog = Join-Path $TestDrive 'native-error.log'
    }

    It 'MigrationToolInternalErrorFailsEvenWithZeroExitCode' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        foreach ($level in @('ERR', 'FTL')) {
            $command = "Write-Output '[15:59:59 $level] fake-source-pat Unable to configure store'; exit 0"
            { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -FailOnErrorOutput } |
                Should Throw 'reported an internal error'
        }
        $text = Get-Content -LiteralPath $script:MigrationLog -Raw
        $text | Should Not Match 'fake-source-pat'
        $text | Should Match '\[REDACTED\] Unable to configure store'
    }

    It 'MigrationToolHeartbeatRejectsInternalErrorOnStandardError' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $command = '[Console]::Error.WriteLine("[15:59:59 FTL] Unable to configure store"); exit 0'
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -HeartbeatSeconds 1 -FailOnErrorOutput } |
            Should Throw 'reported an internal error'
    }

    It 'MigrationToolInformationAndWarningsRemainSuccessful' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $command = 'Write-Output "[15:59:59 INF] Processor complete"; Write-Output "[15:59:59 WRN] Review skipped items"; exit 0'
        $lines = @(Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -Capture -FailOnErrorOutput)
        $lines.Count | Should Be 2
        $lines[0] | Should Be '[15:59:59 INF] Processor complete'
        $lines[1] | Should Be '[15:59:59 WRN] Review skipped items'
    }

    It 'InternalProcessorFailureNeverCompletesProjectAndStillVerifies' {
        $sourcePat = $env:MigrationTools__Endpoints__Source__Authentication__AccessToken
        $targetPat = $env:MigrationTools__Endpoints__Target__Authentication__AccessToken
        try {
            $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = 'fake-source-pat'
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = 'fake-target-pat'
            $script:nativeShell = (Get-Command pwsh -ErrorAction Stop).Source
            $script:failurePlan = [pscustomobject]@{
                Source = [pscustomobject]@{ id = 'source-project'; name = 'Project' }
                Target = [pscustomobject]@{ id = 'target-project'; name = 'Project' }
            }
            Mock Get-MigrationItems { if ($Side -eq 'Source') { return @($script:failurePlan.Source) }; return @() }
            Mock New-MigrationProjects { return @($script:failurePlan) }
            Mock Initialize-MigrationProcesses {}
            Mock Copy-MigrationNodes {}
            Mock Copy-MigrationTeams {}
            Mock Copy-MigrationRepositories {}
            Mock Copy-MigrationQueries {}
            Mock Copy-MigrationPipelines {}
            Mock Invoke-MigrationPullRequests {}
            Mock Invoke-MigrationVerification { $script:MigrationSummary.Verification = @{ Overall = 'PASS' } }
            Mock Invoke-MigrationNative {
                & $script:realMigrationNative $script:nativeShell @(
                    '-NoProfile', '-Command', 'Write-Output "[15:59:59 FTL] Unable to configure store"; exit 0'
                ) -FailOnErrorOutput:$FailOnErrorOutput
            }
            (Invoke-OrganizationMigration -LogDirectory $TestDrive -MigrationToolPath $script:nativeShell -Confirm:$false) | Should Be 1
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw | ConvertFrom-Json
            $summary.Status | Should Be 'FAIL'
            $summary.CompletedProjects.Count | Should Be 0
            ($summary.Errors -join ' ') | Should Match 'Work items: Project.*reported an internal error'
            Assert-MockCalled Copy-MigrationQueries -Times 0 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationPipelines -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationPullRequests -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationVerification -Times 1 -Exactly -Scope It
        }
        finally {
            $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = $sourcePat
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = $targetPat
        }
    }
}

Describe 'Azure DevOps migration' {
    BeforeEach {
        $script:MigrationSecrets = @('fake-source-pat', 'fake-target-pat', 'ZmFrZS1iYXNpYw==')
        $script:MigrationLog = Join-Path $TestDrive 'migration.log'
        $script:MigrationRunDirectory = $TestDrive
        $script:MigrationOrganizations = @{ Source = 'source-test'; Target = 'target-test' }
        $script:MigrationHeaders = @{ Source = @{}; Target = @{} }
        $script:MigrationSummary = @{
            Errors = [System.Collections.Generic.List[string]]::new()
            ManualReview = [System.Collections.Generic.List[string]]::new()
            Verification = $null
        }
    }

    It 'LoggingRedactsRawAndEncodedPats' {
        Write-MigrationLog 'fake-source-pat / fake-target-pat / ZmFrZS1iYXNpYw=='
        $text = Get-Content -LiteralPath $script:MigrationLog -Raw
        $text | Should Not Match 'fake-source-pat|fake-target-pat|ZmFrZS1iYXNpYw=='
        ([regex]::Matches($text, '\[REDACTED\]').Count) | Should Be 3
        $text | Should Match '\[INFO\]'
    }

    Context 'Paged inventory' {
    It 'PaginationCollectsAllPages' {
        Mock Invoke-MigrationApi {
            if ($Path -match 'continuationToken=') {
                return @{ Data = @{ value = @(@{ name = 'second' }) }; Headers = @{} }
            }
            return @{ Data = @{ value = @(@{ name = 'first' }) }; Headers = @{ 'x-ms-continuationtoken' = @('next+page') } }
        }
        $items = @(Get-MigrationItems Source '_apis/projects?api-version=7.1')
        ($items.name -join ',') | Should Be 'first,second'
        Assert-MockCalled Invoke-MigrationApi -Times 1 -Exactly -Scope It -ParameterFilter { $Path -match 'continuationToken=next%2Bpage' }
    }

    It 'PaginationRejectsRepeatedTokens' {
        Mock Invoke-MigrationApi { return @{ Data = @{ value = @() }; Headers = @{ 'x-ms-continuationtoken' = @('same') } } }
        { Get-MigrationItems Source '_apis/projects?api-version=7.1' } | Should Throw 'Repeated pagination token'
    }
    }

    Context 'REST failures' {
    It 'PostFailuresAreNotRetried' {
        Mock Invoke-RestMethod { throw 'request failed fake-source-pat' }
        Mock Start-Sleep {}
        { Invoke-MigrationApi Target POST '_apis/projects?api-version=7.1' @{ name = 'demo' } } | Should Throw '[REDACTED]'
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It
        Assert-MockCalled Start-Sleep -Times 0 -Exactly -Scope It
    }

    It 'TransientGetRetriesThenReturnsData' {
        $script:requestCount = 0
        Mock Start-Sleep {}
        Mock Invoke-RestMethod {
            $script:requestCount++
            if ($script:requestCount -lt 3) {
                $exception = New-Object System.Exception 'busy'
                $exception | Add-Member NoteProperty Response ([pscustomobject]@{
                    StatusCode = 429
                    Headers = [pscustomobject]@{ RetryAfter = [pscustomobject]@{ Delta = [TimeSpan]::FromSeconds(10) } }
                })
                throw $exception
            }
            return @{ value = @('ready') }
        }
        $result = Invoke-MigrationApi Source -Path '_apis/projects?api-version=7.1'
        $result.Data.value[0] | Should Be 'ready'
        Assert-MockCalled Invoke-RestMethod -Times 3 -Exactly -Scope It
        Assert-MockCalled Start-Sleep -Times 2 -Exactly -Scope It -ParameterFilter { $Seconds -eq 10 }
    }
    }

    It 'NativeFailureStopsProcessing' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', 'Write-Output "fake-target-pat denied"; exit 17') } | Should Throw 'exit 17'
        (Get-Content -LiteralPath $script:MigrationLog -Raw) | Should Not Match 'fake-target-pat'
    }

    It 'HeartbeatReportsWaitingRedactsOutputAndPreservesFailure' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $command = 'Write-Output "fake-source-pat"; Start-Sleep -Seconds 2; [Console]::Error.WriteLine("push failed"); exit 7'
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -HeartbeatSeconds 1 } | Should Throw 'exit 7'
        $text = Get-Content -LiteralPath $script:MigrationLog -Raw
        $text | Should Match 'still running'
        $text | Should Match 'does not confirm transfer progress'
        $text | Should Match 'push failed'
        $text | Should Match '\[REDACTED\]'
        $text | Should Not Match 'fake-source-pat'
    }

    It 'HeartbeatRunsForWindowsCommandScriptsAndPreservesArguments' {
        if (-not $IsWindows) { return }
        $fixture = Join-Path $TestDrive 'native fixture.cmd'
        @(
            '@echo off'
            'pwsh -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 2"'
            'echo %~1'
        ) | Set-Content -LiteralPath $fixture -Encoding ascii
        $script:heartbeatCount = 0
        $output = @(Invoke-MigrationNative $fixture @('argument with spaces') -Capture -HeartbeatSeconds 1 -HeartbeatAction {
            param($elapsed)
            $script:heartbeatCount++
        })
        $output[-1] | Should Be 'argument with spaces'
        ($script:heartbeatCount -gt 0) | Should Be $true
    }

    It 'HeartbeatUsesFirstApplicationWhenCommandResolvesToMultiplePaths' {
        if (-not $IsWindows) { return }
        $script:firstNativeFixture = Join-Path $TestDrive 'first native.cmd'
        $script:secondNativeFixture = Join-Path $TestDrive 'second native'
        @('@echo off', 'echo first application') | Set-Content -LiteralPath $script:firstNativeFixture -Encoding ascii
        Mock Get-Command -ParameterFilter { $Name -eq 'multi-native' -and $CommandType -eq 'Application' } -MockWith {
            [pscustomobject]@{ Source = $script:firstNativeFixture }
            [pscustomobject]@{ Source = $script:secondNativeFixture }
        }
        $output = @(Invoke-MigrationNative 'multi-native' @() -Capture -HeartbeatSeconds 1)
        $output[-1] | Should Be 'first application'
    }

    It 'LfsHeartbeatPreserves404DetectionAndCapturedOutput' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $oid = 'a' * 64
        $command = "Start-Sleep -Seconds 2; [Console]::Error.WriteLine('[${oid}] LFS object not found: [404] LFS object not found'); exit 2"
        $missing = @(Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -AllowMissingLfs -HeartbeatSeconds 1)
        $missing.Count | Should Be 1
        $missing[0] | Should Be $oid
        $captured = @(Invoke-MigrationNative $shell @('-NoProfile', '-Command', 'Write-Output ''{"files":[]}''') -Capture -HeartbeatSeconds 1)
        ($captured -join '') | Should Be '{"files":[]}'
        (Get-Content -LiteralPath $script:MigrationLog -Raw) | Should Match 'still running'
    }

    It 'LfsHeartbeatDoesNotIgnoreMixedFetchErrors' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $oid = 'b' * 64
        $command = "[Console]::Error.WriteLine('[${oid}] LFS object not found: [404] LFS object not found'); [Console]::Error.WriteLine('batch response: [403] denied'); exit 2"
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -AllowMissingLfs -HeartbeatSeconds 1 } | Should Throw 'exit 2'
    }

    It 'OnlyExplicitObject404FailuresMayBeIgnored' {
        $shell = (Get-Command pwsh -ErrorAction Stop).Source
        $oid = 'a' * 64
        $command = "Write-Output '[${oid}] LFS object not found: [404] LFS object not found'; Write-Output `"error: failed to fetch some objects from 'origin'`"; exit 2"
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) } | Should Throw 'exit 2'
        $missing = @(Invoke-MigrationNative $shell @('-NoProfile', '-Command', $command) -AllowMissingLfs)
        $missing.Count | Should Be 1
        $missing[0] | Should Be $oid
        $mixed = "Write-Output '[${oid}] LFS object not found: [404] LFS object not found'; Write-Output 'batch response: [403] denied'; exit 2"
        { Invoke-MigrationNative $shell @('-NoProfile', '-Command', $mixed) -AllowMissingLfs } | Should Throw 'exit 2'
    }

    It 'VerificationFailureReturnsNonZero' {
        $script:MigrationSummary.Verification = @{ Overall = 'FAIL' }
        $script:MigrationSummary.Errors.Add('Final verification: FAIL')
        (Get-MigrationExitCode) | Should Be 1
    }

    It 'MissingVerificationCannotReturnSuccess' {
        (Get-MigrationExitCode) | Should Be 1
    }

    It 'ManualActionsReturnReviewNotSuccess' {
        $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
        Add-MigrationReview 'Secrets require manual recreation.'
        (Get-MigrationExitCode) | Should Be 2
    }

    It 'WhatIfDoesNotReadCredentialsOrCallAzureDevOps' {
        Mock Invoke-MigrationApi { throw 'Network must not be used.' }
        (Invoke-OrganizationMigration -WhatIf) | Should Be 0
        (Invoke-OrganizationMigration -AutoGenerateFieldMappings -WhatIf) | Should Be 0
        Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
    }

    It 'SameOrganizationIsRejectedBeforeAnyApiCall' {
        Mock Invoke-MigrationApi { throw 'Network must not be used.' }
        { Invoke-OrganizationMigration -SourceOrganization demo -TargetOrganization DEMO -Confirm:$false } | Should Throw 'different organizations'
        Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
    }

    Context 'Inherited WIT preparation' {
        It 'GeneratesMappingsForAllNonPortableFieldsAcrossTypesWithoutChangingTemplateInputs' {
            $templatePath = Join-Path $PSScriptRoot 'configuration.json'
            $original = Get-Content -LiteralPath $templatePath -Raw
            $config = $original | ConvertFrom-Json
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    return @([pscustomobject]@{ referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc' }, [pscustomobject]@{ referenceName = 'Custom.ValidField' })
                }
                if ($Path -match '^_apis/work/processes\?') { return @([pscustomobject]@{ typeId = 'process' }) }
                if ($Path -match '/workitemtypes\?') {
                    return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'custom.Bugs' }, [pscustomobject]@{ name = 'Issue'; referenceName = 'custom.Issue' })
                }
                if ($Path -match '/fields\?') {
                    return @([pscustomobject]@{ referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'; customization = 'custom' }, [pscustomobject]@{ referenceName = 'Custom.ValidField'; customization = 'custom' })
                }
                throw "Unexpected path: $Path"
            }
            Mock Invoke-MigrationApi { return @{ Data = @{ capabilities = @{ processTemplate = @{ templateTypeId = 'process' } } } } }
            Add-GeneratedMigrationFieldMappings $config @([pscustomobject]@{ id = 'p'; name = 'Project' }) @()
            $config.MigrationTools.CommonTools.FieldMappingTool.Enabled | Should Be $true
            $maps = @($config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps)
            $maps.Count | Should Be 2
            ($maps.ApplyTo -join ',') | Should Be 'Bugs,Issue'
            $maps[0].targetField | Should Match '^Custom\.Migrated[A-P]{64}$'
            $maps[1].targetField | Should Be $maps[0].targetField
            $maps[0].sourceField | Should Be 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'
            (Get-Content -LiteralPath $templatePath -Raw) | Should Be $original
        }

        It 'PreservesExplicitMappingAndRejectsUncoveredTypes' {
            $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration-gillesgazdemo.json') -Raw | ConvertFrom-Json
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') { return @([pscustomobject]@{ referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc' }) }
                if ($Path -match '^_apis/work/processes\?') { return @([pscustomobject]@{ typeId = 'process' }) }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'custom.Bugs' }) }
                if ($Path -match '/fields\?') { return @([pscustomobject]@{ referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'; customization = 'custom' }) }
                throw "Unexpected path: $Path"
            }
            Mock Invoke-MigrationApi { return @{ Data = @{ capabilities = @{ processTemplate = @{ templateTypeId = 'process' } } } } }
            Add-GeneratedMigrationFieldMappings $config @([pscustomobject]@{ id = 'p'; name = 'Project' }) @()
            @($config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps).Count | Should Be 1
            $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].targetField | Should Be 'Custom.ChampsAvecAccents'
            $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].ApplyTo = @('Other')
            { Add-GeneratedMigrationFieldMappings $config @([pscustomobject]@{ id = 'p'; name = 'Project' }) @() } | Should Throw 'does not cover'
        }

        It 'RejectsGeneratedReferenceCollisionInsteadOfReusingIt' {
            $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration.json') -Raw | ConvertFrom-Json
            $reference = 'Custom.123-bad'
            $hash = -join ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($reference.ToLowerInvariant())) | ForEach-Object {
                [char]([int][char]'A' + ($_ -shr 4)), [char]([int][char]'A' + ($_ -band 15))
            })
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') { return @([pscustomobject]@{ referenceName = 'Custom.123-bad' }) }
                if ($Path -match '^_apis/work/processes\?') { return @([pscustomobject]@{ typeId = 'process' }) }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'custom.Bugs' }) }
                if ($Path -match '/fields\?') { return @([pscustomobject]@{ referenceName = 'Custom.123-bad'; customization = 'custom' }) }
            }
            Mock Invoke-MigrationApi { return @{ Data = @{ capabilities = @{ processTemplate = @{ templateTypeId = 'process' } } } } }
            { Add-GeneratedMigrationFieldMappings $config @([pscustomobject]@{ id = 'p'; name = 'Project' }) @([pscustomobject]@{ referenceName = "Custom.Migrated$hash" }) } | Should Throw 'conflicts with an existing field or mapping'
        }

        It 'GeneratesDistinctStableReferencesAcrossProcessesAndNonCustomNamespaces' {
            $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration.json') -Raw | ConvertFrom-Json
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    return @([pscustomobject]@{ referenceName = 'Custom.bad-1'; name = 'First' }, [pscustomobject]@{ referenceName = 'Legacy.bad-2'; name = 'Second' }, [pscustomobject]@{ referenceName = 'Custom.Portable'; name = 'Third' })
                }
                if ($Path -match '^_apis/work/processes\?') { return @([pscustomobject]@{ typeId = 'one' }, [pscustomobject]@{ typeId = 'two' }) }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Issue'; referenceName = 'custom.Issue' }) }
                if ($Path -match '/fields\?') {
                    return @([pscustomobject]@{ referenceName = 'Custom.bad-1'; customization = 'custom' }, [pscustomobject]@{ referenceName = 'Legacy.bad-2'; customization = 'custom' }, [pscustomobject]@{ referenceName = 'Custom.Portable'; customization = 'custom' })
                }
                throw "Unexpected path: $Path"
            }
            Mock Invoke-MigrationApi { return @{ Data = @{ capabilities = @{ processTemplate = @{ templateTypeId = $Path -replace '^_apis/projects/([^?]+).*', '$1' } } } } }
            $projects = @([pscustomobject]@{ id = 'one'; name = 'One' }, [pscustomobject]@{ id = 'two'; name = 'Two' })
            Add-GeneratedMigrationFieldMappings $config $projects @()
            $maps = @($config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps)
            $maps.Count | Should Be 2
            $maps[0].targetField | Should Not Be $maps[1].targetField
            @($maps | Where-Object sourceField -eq 'Custom.Portable').Count | Should Be 0
            $config2 = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration.json') -Raw | ConvertFrom-Json
            Add-GeneratedMigrationFieldMappings $config2 $projects @()
            $config2.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].targetField | Should Be $maps[0].targetField
        }

        It 'RejectsConflictingFieldNamesAndInvalidExplicitTargetBeforeCreation' {
            $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration.json') -Raw | ConvertFrom-Json
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') { return @([pscustomobject]@{ referenceName = 'Custom.bad-1'; name = 'Duplicate' }) }
                if ($Path -match '^_apis/work/processes\?') { return @([pscustomobject]@{ typeId = 'process' }) }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Issue'; referenceName = 'custom.Issue' }) }
                if ($Path -match '/fields\?') { return @([pscustomobject]@{ referenceName = 'Custom.bad-1'; customization = 'custom' }) }
            }
            Mock Invoke-MigrationApi { return @{ Data = @{ capabilities = @{ processTemplate = @{ templateTypeId = 'process' } } } } }
            $projects = @([pscustomobject]@{ id = 'p'; name = 'Project' })
            { Add-GeneratedMigrationFieldMappings $config $projects @([pscustomobject]@{ referenceName = 'System.Existing'; name = 'Duplicate' }) } | Should Throw 'Field name'
            $config.MigrationTools.CommonTools.FieldMappingTool.Enabled = $true
            $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps = @([pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Issue'); sourceField = 'Custom.bad-1'; targetField = 'Custom.bad-2' })
            { Add-GeneratedMigrationFieldMappings $config $projects @() } | Should Throw 'not portable'
            $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].targetField = 'Custom.Good'
            $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0] | Add-Member -NotePropertyName fieldMapMode -NotePropertyValue 'TargetToTarget'
            { Add-GeneratedMigrationFieldMappings $config $projects @() } | Should Throw 'SourceToTarget'
        }

        It 'SystemWitIsInheritedBeforeFieldsAreAttachedAndVerified' {
            $script:attached = [System.Collections.Generic.List[string]]::new()
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; name = 'Source'; type = 'string' }) }
                    return @()
                }
                if ($Path -match '/workitemtypes\?') {
                    return @([pscustomobject]@{
                        name = 'Bug'; referenceName = 'Microsoft.VSTS.WorkItemTypes.Bug'
                        customization = 'system'; color = 'red'; icon = 'icon_insect'
                    })
                }
                if ($Path -match '/fields\?') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; customization = 'custom' }) }
                    return @($script:attached | ForEach-Object { [pscustomobject]@{ referenceName = $_ } })
                }
                return @()
            }
            Mock Invoke-MigrationApi {
                if ($Path -match '/workitemtypes\?') {
                    return @{ Data = [pscustomobject]@{ referenceName = 'MigrationAgile.Bug'; name = 'Bug'; customization = 'inherited' } }
                }
                if ($Path -match '/workitemtypes/.+/fields\?') { $script:attached.Add($Body.referenceName) }
                return @{ Data = [pscustomobject]$Body }
            }
            $plan = [pscustomobject]@{
                Source = @{ name = 'Project' }
                SourceProcess = @{ typeId = 'source-process' }
                TargetProcess = @{ typeId = 'target-process'; name = 'Migration-Agile' }
            }
            Initialize-MigrationProcesses @($plan)
            Assert-MockCalled Invoke-MigrationApi -Times 1 -Exactly -Scope It -ParameterFilter {
                $Method -eq 'POST' -and $Body.inheritsFrom -eq 'Microsoft.VSTS.WorkItemTypes.Bug'
            }
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It -ParameterFilter { $Method -eq 'PATCH' }
            ($script:attached -join ',') | Should Be 'Custom.ReflectedWorkItemId,Custom.Source'
        }

        It 'MappedFieldIsCreatedAttachedAndVerifiedUnderTargetReference' {
            $script:attached = [System.Collections.Generic.List[string]]::new()
            $script:createdFields = [System.Collections.Generic.List[object]]::new()
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{
                        referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'; name = 'Champs Avec Accents'; type = 'string'
                    }) }
                    return @()
                }
                if ($Path -match '/workitemtypes\?') {
                    return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'basiccustom.Bugs'; customization = 'custom' })
                }
                if ($Path -match '/fields\?') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{
                        referenceName = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'; customization = 'custom'
                    }) }
                    return @($script:attached | ForEach-Object { [pscustomobject]@{ referenceName = $_ } })
                }
                return @()
            }
            Mock Invoke-MigrationApi {
                if ($Path -eq '_apis/wit/fields?api-version=7.1') { $script:createdFields.Add($Body) }
                if ($Path -match '/workitemtypes/.+/fields\?') { $script:attached.Add($Body.referenceName) }
                return @{ Data = [pscustomobject]$Body }
            }
            $plan = [pscustomobject]@{
                Source = @{ name = 'test' }; SourceProcess = @{ typeId = 'source-process' }
                TargetProcess = @{ typeId = 'target-process'; name = 'basic custom' }
            }
            $map = [pscustomobject]@{
                FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs')
                sourceField = 'Custom.4306adbf-5398-40c7-ae70-2b73a12076dc'; targetField = 'Custom.ChampsAvecAccents'
            }
            Initialize-MigrationProcesses -Plans @($plan) -FieldMaps @($map)
            ($script:createdFields.referenceName -join ',') | Should Be 'Custom.ChampsAvecAccents,Custom.ReflectedWorkItemId'
            ($script:attached -join ',') | Should Be 'Custom.ChampsAvecAccents,Custom.ReflectedWorkItemId'
            $script:createdFields[0].type | Should Be 'string'
        }

        It 'FieldMappingHonorsTypeAndRejectsConflictingMappings' {
            $map = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs'); sourceField = 'Custom.Source'; targetField = 'Custom.Target' }
            (Get-MappedMigrationField 'Custom.Source' 'Bugs' @($map)) | Should Be 'Custom.Target'
            (Get-MappedMigrationField 'Custom.Source' 'Issue' @($map)) | Should Be 'Custom.Source'
            $conflict = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs'); sourceField = 'Custom.Source'; targetField = 'Custom.Other' }
            { Get-MappedMigrationField 'Custom.Source' 'Bugs' @($map, $conflict) } | Should Throw 'Conflicting or empty mapping'
        }

        It 'FieldMappingSupportsWildcardAndIgnoresDisabledEntries' {
            $wildcard = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('*'); sourceField = 'Custom.Source'; targetField = 'Custom.Target' }
            $disabled = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; Enabled = $false; ApplyTo = @('*'); sourceField = 'Custom.Source'; targetField = 'Custom.Other' }
            (Get-MappedMigrationField 'Custom.Source' 'Issue' @($wildcard, $disabled)) | Should Be 'Custom.Target'
            (Get-MappedMigrationField 'Custom.Source' 'Issue' @($disabled)) | Should Be 'Custom.Source'
        }

        It 'CustomTypeExceptionCreatesTheMappedDestinationType' {
            $script:attached = [System.Collections.Generic.List[string]]::new()
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') { return @() }
                if ($Path -match '/workitemtypes\?') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ name = 'Defaut'; referenceName = 'source.Defaut'; customization = 'custom' }) }
                    return @()
                }
                if ($Path -match '/fields\?' -and $Side -eq 'Target') {
                    return @($script:attached | ForEach-Object { [pscustomobject]@{ referenceName = $_ } })
                }
                return @()
            }
            Mock Invoke-MigrationApi {
                if ($Path -match '/workitemtypes\?') {
                    return @{ Data = [pscustomobject]@{ name = $Body.name; referenceName = 'target.Incident'; customization = 'custom' } }
                }
                if ($Path -match '/workitemtypes/.+/fields\?') { $script:attached.Add($Body.referenceName) }
                return @{ Data = [pscustomobject]$Body }
            }
            $plan = [pscustomobject]@{ Source = @{ name = 'Project' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'Target' } }
            Initialize-MigrationProcesses -Plans @($plan) -TypeMaps @{ Defaut = 'Incident' }
            Assert-MockCalled Invoke-MigrationApi -Times 1 -Exactly -Scope It -ParameterFilter {
                $Path -match '/workitemtypes\?' -and $Body.name -eq 'Incident'
            }
            ($script:attached -join ',') | Should Be 'Custom.ReflectedWorkItemId'
        }

        It 'ConflictingFieldDestinationsAreRejectedBeforeCreatingFields' {
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.One'; type = 'string' }, [pscustomobject]@{ referenceName = 'Custom.Two'; type = 'string' }) }
                    return @()
                }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Defaut'; referenceName = 'custom.Defaut'; customization = 'custom' }) }
                if ($Side -eq 'Source' -and $Path -match '/fields\?') {
                    return @([pscustomobject]@{ referenceName = 'Custom.One'; customization = 'custom' }, [pscustomobject]@{ referenceName = 'Custom.Two'; customization = 'custom' })
                }
                return @()
            }
            Mock Invoke-MigrationApi { throw 'Unexpected write' }
            $maps = @(
                [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Defaut'); sourceField = 'Custom.One'; targetField = 'Custom.Shared' }
                [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Defaut'); sourceField = 'Custom.Two'; targetField = 'Custom.Shared' }
            )
            $plan = [pscustomobject]@{ Source = @{ name = 'Project' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'Target' } }
            { Initialize-MigrationProcesses -Plans @($plan) -FieldMaps $maps } | Should Throw "Multiple source fields map to 'Custom.Shared'"
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
        }

        It 'ConflictingTypeMappingsAreRejectedBeforePreparingTypes' {
            Mock Get-MigrationItems {
                if ($Side -eq 'Source' -and $Path -match '/workitemtypes\?') {
                    return @([pscustomobject]@{ name = 'Defaut'; customization = 'custom' }, [pscustomobject]@{ name = 'Incident'; customization = 'custom' })
                }
                return @()
            }
            Mock Invoke-MigrationApi { throw 'Unexpected write' }
            $plan = [pscustomobject]@{ Source = @{ name = 'Project' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'Target' } }
            { Initialize-MigrationProcesses -Plans @($plan) -TypeMaps @{ Defaut = 'Incident' } } | Should Throw "Multiple source work item types map to 'Incident'"
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
        }

        It 'NonCustomTypeRenamingIsRejected' {
            Mock Get-MigrationItems {
                if ($Side -eq 'Source' -and $Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Bug'; customization = 'system' }) }
                return @()
            }
            Mock Invoke-MigrationApi { throw 'Unexpected write' }
            $plan = [pscustomobject]@{ Source = @{ name = 'Project' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'Target' } }
            { Initialize-MigrationProcesses -Plans @($plan) -TypeMaps @{ Bug = 'Incident' } } | Should Throw 'Renaming non-custom work item type'
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
        }

        It 'ExistingMappedFieldWithWrongTypeIsRejected' {
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; type = 'string' }) }
                    return @([pscustomobject]@{ referenceName = 'Custom.Target'; type = 'integer' })
                }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'basiccustom.Bugs'; customization = 'custom' }) }
                if ($Side -eq 'Source' -and $Path -match '/fields\?') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; customization = 'custom' }) }
                return @()
            }
            Mock Invoke-MigrationApi { return @{ Data = [pscustomobject]$Body } }
            $plan = [pscustomobject]@{ Source = @{ name = 'test' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'custom' } }
            $map = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs'); sourceField = 'Custom.Source'; targetField = 'Custom.Target' }
            { Initialize-MigrationProcesses -Plans @($plan) -FieldMaps @($map) } | Should Throw "Conflicting field type or identity setting for 'Custom.Target'"
        }

        It 'ExistingCompatibleMappedFieldIsReusedAndAttached' {
            $script:attached = [System.Collections.Generic.List[string]]::new()
            Mock Get-MigrationItems {
                if ($Path -match '^_apis/wit/fields') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; type = 'string' }) }
                    return @(
                        [pscustomobject]@{ referenceName = 'Custom.Target'; type = 'string' }
                        [pscustomobject]@{ referenceName = 'Custom.ReflectedWorkItemId'; type = 'string' }
                    )
                }
                if ($Path -match '/workitemtypes\?') { return @([pscustomobject]@{ name = 'Bugs'; referenceName = 'basiccustom.Bugs'; customization = 'custom' }) }
                if ($Path -match '/fields\?') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ referenceName = 'Custom.Source'; customization = 'custom' }) }
                    return @($script:attached | ForEach-Object { [pscustomobject]@{ referenceName = $_ } })
                }
                return @()
            }
            Mock Invoke-MigrationApi {
                if ($Path -match '/workitemtypes/.+/fields\?') { $script:attached.Add($Body.referenceName) }
                return @{ Data = [pscustomobject]$Body }
            }
            $plan = [pscustomobject]@{ Source = @{ name = 'test' }; SourceProcess = @{ typeId = 's' }; TargetProcess = @{ typeId = 't'; name = 'custom' } }
            $map = [pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs'); sourceField = 'Custom.Source'; targetField = 'Custom.Target' }
            Initialize-MigrationProcesses -Plans @($plan) -FieldMaps @($map)
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It -ParameterFilter { $Path -eq '_apis/wit/fields?api-version=7.1' }
            ($script:attached -join ',') | Should Be 'Custom.ReflectedWorkItemId,Custom.Target'
        }
    }

    Context 'Existing classification nodes' {
        It 'ExistingIterationIsNotOverwrittenAndDateConflictIsReported' {
            Mock Invoke-MigrationApi {
                if ($Side -eq 'Source') {
                    return @{ Data = @{ children = @(@{ name = 'Sprint 1'; hasChildren = $false; attributes = @{ startDate = '2026-01-01' } }) } }
                }
                return @{ Data = @{ children = @(@{ name = 'Sprint 1'; attributes = @{} }) } }
            }
            $plan = [pscustomobject]@{ Source = @{ id = 's'; name = 'Project' }; Target = @{ id = 't' } }
            Copy-MigrationNodes $plan iterations
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It -ParameterFilter { $Method -eq 'POST' -or $Method -eq 'PATCH' }
            ($script:MigrationSummary.ManualReview -join ' ') | Should Match 'different startDate'
        }
    }

    Context 'Shared query import' {
        It 'FailedQueryAndFolderCreationContinueWithSiblingsAndRecordErrors' {
            Mock Invoke-MigrationApi {
                if ($Method -eq 'POST') {
                    if ($Body.name -in @('Denied query', 'Denied folder')) { throw '403 fake-target-pat' }
                    return @{ Data = @{} }
                }
                if ($Side -eq 'Source') {
                    return @{ Data = @{ children = @(
                        @{ name = 'Denied query'; isFolder = $false; wiql = 'SELECT [System.Title] FROM WorkItems' },
                        @{ name = 'Denied folder'; isFolder = $true },
                        @{ name = 'Allowed query'; isFolder = $false; wiql = 'SELECT [System.Title] FROM WorkItems' }
                    ) } }
                }
                return @{ Data = @{ children = @() } }
            }
            $plan = [pscustomobject]@{ Source = @{ id = 's'; name = 'Project' }; Target = @{ id = 't' } }
            Copy-MigrationQueries $plan
            Assert-MockCalled Invoke-MigrationApi -Times 3 -Exactly -Scope It -ParameterFilter { $Method -eq 'POST' }
            Assert-MockCalled Invoke-MigrationApi -Times 1 -Exactly -Scope It -ParameterFilter { $Method -eq 'POST' -and $Body.name -eq 'Allowed query' }
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It -ParameterFilter { $Path -match 'Denied%20folder' }
            $script:MigrationSummary.Errors.Count | Should Be 2
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Project.*Denied query.*403'
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Denied folder'
            ($script:MigrationSummary.Errors -join ' ') | Should Not Match 'fake-target-pat'
            (Get-Content -LiteralPath $script:MigrationLog -Raw) | Should Match '\[ERROR\].*Denied query'
            $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
            Get-MigrationExitCode | Should Be 1
        }

        It 'SharedQueryReadFailureStillStopsImport' {
            Mock Invoke-MigrationApi { throw 'query read failed' }
            $plan = [pscustomobject]@{ Source = @{ id = 's'; name = 'Project' }; Target = @{ id = 't' } }
            { Copy-MigrationQueries $plan } | Should Throw 'query read failed'
        }
    }

    Context 'Safe pipeline import' {
        It 'YamlPipelineIsDisabledAndSecretVariablesAreNotCopied' {
            $script:MigrationRepositoryMap = @{ 'source-repo' = @{ id = 'target-repo'; name = 'Repo'; url = 'https://dev.azure.com/target-test/_apis/git/repositories/target-repo' } }
            $script:createdBuild = $null
            Mock Get-MigrationItems { return @(@{ id = 12 }) }
            Mock Invoke-MigrationApi {
                if ($Side -eq 'Source') {
                    return @{ Data = [pscustomobject]@{
                        name = 'Build'; path = '\'; process = @{ type = 2; yamlFilename = 'azure-pipelines.yml' }
                        repository = @{ type = 'TfsGit'; id = 'source-repo'; defaultBranch = 'refs/heads/main' }
                        variables = [pscustomobject]@{
                            password = @{ isSecret = $true; value = 'must-not-copy' }
                            configuration = @{ isSecret = $false; value = 'Release' }
                        }
                        variableGroups = @()
                    } }
                }
                if ($Method -eq 'POST') { $script:createdBuild = $Body; return @{ Data = @{ id = 42 } } }
                return @{ Data = @{ queueStatus = 'disabled' } }
            }
            Copy-MigrationPipelines ([pscustomobject]@{ Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' } })
            $script:createdBuild.queueStatus | Should Be 'disabled'
            $script:createdBuild.triggers.Count | Should Be 0
            $script:createdBuild.repository.id | Should Be 'target-repo'
            $script:createdBuild.variables.ContainsKey('password') | Should Be $false
            $script:createdBuild.variables.configuration.value | Should Be 'Release'
            ($script:MigrationSummary.ManualReview -join ' ') | Should Match 'secret variable'
            ($script:MigrationSummary.ManualReview -join ' ') | Should Not Match 'must-not-copy'
        }
    }

    Context 'Git verification without network' {
        BeforeEach {
            $script:MigrationRepositoryMap = @{}
            $script:MigrationSummary.GitVerified = [System.Collections.Generic.List[string]]::new()
            $script:MigrationSummary.LfsMissing = [System.Collections.Generic.List[object]]::new()
            $script:sourceRefs = @(0..1000 | ForEach-Object { '{0:x40}' -f $_ } |
                ForEach-Object -Begin { $index = 0 } -Process { "$_`trefs/heads/branch$index"; $index++ })
            $script:targetReads = 0
            $script:omitLastRef = $false
            $script:headPush = @()
            Mock Get-MigrationItems {
                if ($Side -eq 'Source') { return @([pscustomobject]@{ id = 'source-repo'; name = 'Repo' }) }
                return @([pscustomobject]@{ id = 'target-repo'; name = 'Repo' })
            }
            Mock Get-MigrationGitRefs {
                if ($Url -match '/target-test/') {
                    $script:targetReads++
                    if ($script:targetReads -eq 1) { return @() }
                    if ($script:omitLastRef) { return $script:sourceRefs[0..999] }
                }
                return $script:sourceRefs
            }
            Mock Invoke-MigrationNative {
                if ('refs/heads/*:refs/heads/*' -in $Arguments) { $script:headPush = $Arguments }
            }
        }

        It 'GitCopyVerifiesMoreThan1000RefsWithoutDestructivePush' {
            Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            })
            $script:sourceRefs.Count | Should Be 1001
            $script:MigrationSummary.GitVerified[0] | Should Be 'Project/Repo'
            ('refs/heads/*:refs/heads/*' -in $script:headPush) | Should Be $true
            ('--force' -in $script:headPush) | Should Be $false
            ('--mirror' -in $script:headPush) | Should Be $false
            $script:MigrationRepositoryMap['source-repo'].id | Should Be 'target-repo'
        }

        It 'GitCopyFailsWhenThe1001stRefIsMissing' {
            $script:omitLastRef = $true
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) } | Should Throw 'Git heads/tags differ'
            $script:MigrationSummary.GitVerified.Count | Should Be 0
            $script:MigrationRepositoryMap.ContainsKey('source-repo') | Should Be $false
        }

        It 'ResumeReusesPreviouslyVerifiedRepositoryOnlyWhenRefsStillMatch' {
            $script:MigrationResumeVerifiedRepositories = @('Project/Repo')
            Mock Get-MigrationGitRefs { return $script:sourceRefs }
            Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -Resume
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It
            $script:MigrationRepositoryMap['source-repo'].id | Should Be 'target-repo'
            $script:MigrationSummary.GitVerified[0] | Should Be 'Project/Repo'
        }

        It 'ResumeRejectsChangedPreviouslyVerifiedRefsWithoutPushing' {
            $script:MigrationResumeVerifiedRepositories = @('Project/Repo')
            Mock Get-MigrationGitRefs {
                if ($Url -match '/target-test/') { return $script:sourceRefs[0..999] }
                return $script:sourceRefs
            }
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -Resume } | Should Throw 'has changed'
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It
        }

        It 'ResumeRejectsUnverifiedNonemptyRepositoryWithoutPushing' {
            $script:MigrationResumeVerifiedRepositories = @()
            Mock Get-MigrationGitRefs { return $script:sourceRefs }
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -Resume } | Should Throw 'not empty'
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It
        }

        It 'MissingLfsIsReportedAndAvailableObjectsArePushedBeforeRefs' {
            $script:commands = [System.Collections.Generic.List[object]]::new()
            $oid = 'a' * 64
            $script:missingOid = $oid
            $script:availableOid = 'b' * 64
            $saved = $env:GIT_LFS_SKIP_PUSH
            $env:GIT_LFS_SKIP_PUSH = 'original'
            try {
                Mock Invoke-MigrationNative {
                    $script:commands.Add(@{ Arguments = $Arguments; SkipPush = $env:GIT_LFS_SKIP_PUSH; Allowed = $AllowMissingLfs })
                    if ('fetch' -in $Arguments) { return $script:missingOid }
                    if ('ls-files' -in $Arguments) {
                        return (@{ files = @(
                            @{ oid = $script:missingOid; oid_type = 'sha256'; downloaded = $false },
                            @{ oid = $script:availableOid; oid_type = 'sha256'; downloaded = $true }
                        ) } | ConvertTo-Json -Compress)
                    }
                }
                Copy-MigrationRepositories ([pscustomobject]@{
                    Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
                }) -IgnoreMissingLfs
                $script:commands[1].Allowed | Should Be $true
                ($script:commands[3].Arguments -join ' ') | Should Match "push --object-id .* $($script:availableOid)"
                ($oid -in $script:commands[3].Arguments) | Should Be $false
                $script:commands[4].SkipPush | Should Be '1'
                $env:GIT_LFS_SKIP_PUSH | Should Be 'original'
                $script:MigrationSummary.LfsMissing[0].ObjectIds[0] | Should Be $oid
                ($script:MigrationSummary.Errors -join ' ') | Should Match 'LFS verification FAILED'
                $script:MigrationSummary.GitVerified[0] | Should Be 'Project/Repo'
                $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
                (Get-MigrationExitCode) | Should Be 1
            }
            finally { $env:GIT_LFS_SKIP_PUSH = $saved }
        }

        It 'IncompleteLfsUploadFailureStopsBeforeGitPush' {
            $script:missingOid = 'a' * 64
            Mock Invoke-MigrationNative {
                if ('fetch' -in $Arguments) { return $script:missingOid }
                if ('ls-files' -in $Arguments) {
                    return (@{ files = @(
                        @{ oid = $script:missingOid; oid_type = 'sha256'; downloaded = $false },
                        @{ oid = ('b' * 64); oid_type = 'sha256'; downloaded = $true }
                    ) } | ConvertTo-Json -Compress)
                }
                if ('lfs' -in $Arguments -and 'push' -in $Arguments) { throw 'LFS upload failed' }
            }
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -IgnoreMissingLfs } | Should Throw 'LFS upload failed'
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It -ParameterFilter {
                'push' -in $Arguments -and 'lfs' -notin $Arguments
            }
        }

        It 'UnexplainedMissingLfsObjectStopsBeforeAnyPush' {
            $script:missingOid = 'a' * 64
            Mock Invoke-MigrationNative {
                if ('fetch' -in $Arguments) { return $script:missingOid }
                if ('ls-files' -in $Arguments) {
                    return (@{ files = @(
                        @{ oid = $script:missingOid; oid_type = 'sha256'; downloaded = $false },
                        @{ oid = ('b' * 64); oid_type = 'sha256'; downloaded = $false }
                    ) } | ConvertTo-Json -Compress)
                }
            }
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -IgnoreMissingLfs } | Should Throw 'without a matching source 404'
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It -ParameterFilter { 'push' -in $Arguments }
        }

        It 'AzureImportCopiesLfsAndImportsInsteadOfPushingGitRefs' {
            $script:commands = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-MigrationNative { $script:commands.Add(@($Arguments)) }
            Mock Invoke-MigrationAzureReposImport { $script:commands.Add(@('azure-import', $SourceUrl, $TargetProject, $TargetRepository)) }
            Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -UseAzureReposImport
            (($script:commands | ForEach-Object { $_ -join ' ' }) -join "`n") | Should Match 'lfs push --all'
            (($script:commands | ForEach-Object { $_ -join ' ' }) -join "`n") | Should Match 'azure-import .*source-repo target-project target-repo'
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It -ParameterFilter {
                'push' -in $Arguments -and 'lfs' -notin $Arguments
            }
            $script:MigrationSummary.GitVerified[0] | Should Be 'Project/Repo'
        }

        It 'AzureImportRejectsNonemptyDestinationBeforeImport' {
            Mock Get-MigrationGitRefs { return $script:sourceRefs }
            Mock Invoke-MigrationAzureReposImport {}
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -UseAzureReposImport } | Should Throw 'not empty'
            Assert-MockCalled Invoke-MigrationAzureReposImport -Times 0 -Exactly -Scope It
        }

        It 'AzureImportRestoresAndChecksSourceDefaultBranch' {
            Mock Get-MigrationItems {
                if ($Side -eq 'Source') { return @([pscustomobject]@{ id = 'source-repo'; name = 'Repo'; defaultBranch = 'refs/heads/main' }) }
                return @([pscustomobject]@{ id = 'target-repo'; name = 'Repo' })
            }
            Mock Invoke-MigrationAzureReposImport {}
            Mock Invoke-MigrationApi { return @{ Data = @{ defaultBranch = 'refs/heads/other' } } }
            { Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -UseAzureReposImport } | Should Throw 'Default branch differs'
            Assert-MockCalled Invoke-MigrationApi -Times 1 -Exactly -Scope It -ParameterFilter {
                $Method -eq 'PATCH' -and $Body.defaultBranch -eq 'refs/heads/main'
            }
            $script:MigrationSummary.GitVerified.Count | Should Be 0
        }

        It 'AzureImportReportsMissingLfsAndUploadsOnlyAvailableObjects' {
            $script:missingOid = 'a' * 64
            $script:availableOid = 'b' * 64
            $script:commands = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-MigrationNative {
                $script:commands.Add(@($Arguments))
                if ('fetch' -in $Arguments) { return $script:missingOid }
                if ('ls-files' -in $Arguments) {
                    return (@{ files = @(
                        @{ oid = $script:missingOid; oid_type = 'sha256'; downloaded = $false },
                        @{ oid = $script:availableOid; oid_type = 'sha256'; downloaded = $true }
                    ) } | ConvertTo-Json -Compress)
                }
            }
            Mock Invoke-MigrationAzureReposImport {}
            Copy-MigrationRepositories ([pscustomobject]@{
                Source = @{ id = 'source-project'; name = 'Project' }; Target = @{ id = 'target-project' }
            }) -UseAzureReposImport -IgnoreMissingLfs
            $push = @($script:commands | Where-Object { 'push' -in $_ })[0]
            ($script:availableOid -in $push) | Should Be $true
            ($script:missingOid -in $push) | Should Be $false
            $script:MigrationSummary.LfsMissing[0].ObjectIds[0] | Should Be $script:missingOid
            $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
            Get-MigrationExitCode | Should Be 1
            Assert-MockCalled Invoke-MigrationAzureReposImport -Times 1 -Exactly -Scope It
        }
    }

    Context 'Azure Repos import command' {
        BeforeEach {
            $script:envNames = @('MigrationTools__Endpoints__Source__Authentication__AccessToken', 'MigrationTools__Endpoints__Target__Authentication__AccessToken', 'AZURE_DEVOPS_EXT_PAT', 'AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT', 'AZURE_EXTENSION_USE_DYNAMIC_INSTALL')
            $script:oldEnv = @{}
            foreach ($key in $script:envNames) { $script:oldEnv[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
            $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = 'fake-source-pat'
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = 'fake-target-pat'
            $env:AZURE_DEVOPS_EXT_PAT = 'old-target'
            $env:AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT = 'old-source'
            $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL = 'yes'
            Mock Get-MigrationItems { return @() }
        }
        AfterEach {
            foreach ($key in $script:envNames) { [Environment]::SetEnvironmentVariable($key, $script:oldEnv[$key], 'Process') }
        }
        It 'AzureImportPassesCredentialsViaEnvironmentAndRestoresThemOnSuccess' {
            $script:observed = $null
            Mock Invoke-MigrationNative {
                $script:observed = @{ File = $File; Arguments = $Arguments; Target = $env:AZURE_DEVOPS_EXT_PAT; Source = $env:AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT; Install = $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL }
                return '{"status":"completed","importRequestId":42}'
            }
            Invoke-MigrationAzureReposImport 'https://dev.azure.com/source-test/project/_git/repo' 'project' 'repo'
            $script:observed.File | Should Be 'az'
            ($script:observed.Arguments -join ' ') | Should Match 'repos import create'
            ($script:observed.Arguments -join ' ') | Should Not Match 'fake-source-pat|fake-target-pat'
            $script:observed.Source | Should Be 'fake-source-pat'
            $script:observed.Target | Should Be 'fake-target-pat'
            $script:observed.Install | Should Be 'no'
            $env:AZURE_DEVOPS_EXT_PAT | Should Be 'old-target'
            $env:AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT | Should Be 'old-source'
            $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL | Should Be 'yes'
        }
        It 'AzureImportReportsOnlyNewRequestStatusAndStep' {
            Mock Get-MigrationItems {
                return @(
                    [pscustomobject]@{ importRequestId = 3; status = 'completed' },
                    [pscustomobject]@{ importRequestId = 4; status = 'inProgress'; detailedStatus = @{ currentStep = 2 } }
                )
            }
            Write-MigrationImportProgress -Path 'project/importRequests?api-version=7.1' -Baseline @('3') -ElapsedSeconds 30
            $text = Get-Content -LiteralPath $script:MigrationLog -Raw
            $text | Should Match 'request 4 .*status=inProgress, step=2, elapsed=30s'
            $text | Should Match 'not a percentage'
            $text | Should Not Match 'request 3:'
        }
        It 'AzureImportWarnsWhenStatusIsUnavailableOrAmbiguous' {
            Mock Get-MigrationItems {
                return @(
                    [pscustomobject]@{ importRequestId = 4; status = 'inProgress' },
                    [pscustomobject]@{ importRequestId = 5; status = 'queued' }
                )
            }
            Write-MigrationImportProgress -Path 'unused' -Baseline @() -ElapsedSeconds 30
            Write-MigrationImportProgress -Path 'unused' -Baseline $null -ElapsedSeconds 60
            $text = Get-Content -LiteralPath $script:MigrationLog -Raw
            $text | Should Match 'multiple new server requests'
            $text | Should Match 'Server status is unavailable'
        }
        It 'AzureImportStatusReadErrorsAreReportedWithoutExposingSecrets' {
            Mock Get-MigrationItems { throw 'status error fake-target-pat' }
            Write-MigrationImportProgress -Path 'unused' -Baseline @() -ElapsedSeconds 30
            $text = Get-Content -LiteralPath $script:MigrationLog -Raw
            $text | Should Match 'Unable to read Azure Repos import status'
            $text | Should Match '\[REDACTED\]'
            $text | Should Not Match 'fake-target-pat'
        }
        It 'AzureImportEnablesPeriodicStatusMonitoring' {
            $script:observedHeartbeat = $null
            Mock Invoke-MigrationNative {
                $script:observedHeartbeat = @{ Seconds = $HeartbeatSeconds; Action = $HeartbeatAction }
                return '{"status":"completed","importRequestId":42}'
            }
            Invoke-MigrationAzureReposImport 'https://dev.azure.com/source-test/project/_git/repo' 'project' 'repo'
            $script:observedHeartbeat.Seconds | Should Be 30
            $script:observedHeartbeat.Action | Should Not BeNullOrEmpty
        }
        It 'AzureImportHeartbeatUsesBaselineAndReportsLiveStatus' {
            $script:statusCalls = 0
            Mock Get-MigrationItems {
                $script:statusCalls++
                if ($script:statusCalls -eq 1) { return @([pscustomobject]@{ importRequestId = 3 }) }
                return @(
                    [pscustomobject]@{ importRequestId = 3 },
                    [pscustomobject]@{ importRequestId = 4; status = 'inProgress'; detailedStatus = @{ currentStep = 2 } }
                )
            }
            Mock Invoke-MigrationNative {
                & $HeartbeatAction 30
                return '{"status":"completed","importRequestId":4}'
            }
            Invoke-MigrationAzureReposImport 'https://dev.azure.com/source-test/project/_git/repo' 'project' 'repo'
            $script:statusCalls | Should Be 2
            (Get-Content -LiteralPath $script:MigrationLog -Raw) | Should Match 'request 4 .*status=inProgress, step=2'
            Assert-MockCalled Get-MigrationItems -Times 2 -Exactly -Scope It -ParameterFilter {
                $Side -eq 'Target' -and $Path -eq 'project/_apis/git/repositories/repo/importRequests?includeAbandoned=true&api-version=7.1'
            }
        }
        It 'AzureImportRejectsFailedStatusAndRestoresEnvironment' {
            Mock Invoke-MigrationNative { return '{"status":"failed","detailedStatus":{"errorMessage":"fake-source-pat denied"}}' }
            { Invoke-MigrationAzureReposImport 'https://dev.azure.com/source-test/project/_git/repo' 'project' 'repo' } | Should Throw '[REDACTED] denied'
            $env:AZURE_DEVOPS_EXT_PAT | Should Be 'old-target'
            $env:AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT | Should Be 'old-source'
            $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL | Should Be 'yes'
        }
        It 'AzureImportRestoresEnvironmentWhenCliFails' {
            Mock Invoke-MigrationNative { throw 'CLI failed' }
            { Invoke-MigrationAzureReposImport 'https://dev.azure.com/source-test/project/_git/repo' 'project' 'repo' } | Should Throw 'CLI failed'
            $env:AZURE_DEVOPS_EXT_PAT | Should Be 'old-target'
            $env:AZURE_DEVOPS_EXT_GIT_SOURCE_PASSWORD_OR_PAT | Should Be 'old-source'
            $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL | Should Be 'yes'
        }
    }

    Context 'Resume preflight' {
        BeforeEach {
            $script:sourceProject = [pscustomobject]@{ id = 'source-project'; name = 'Project' }
            $script:targetProject = [pscustomobject]@{ id = 'target-project'; name = 'Project' }
            $script:targetProcessId = 'target-process'
            $script:workItems = @()
            $script:existingBuilds = @()
            Mock Get-MigrationItems {
                if ($Path -match 'work/processes') {
                    if ($Side -eq 'Source') { return @([pscustomobject]@{ typeId = 'source-process'; name = 'Basic'; parentProcessTypeId = [guid]::Empty.ToString() }) }
                    return @([pscustomobject]@{ typeId = 'target-process'; name = 'Migration-Basic'; parentProcessTypeId = 'source-process' })
                }
                return $script:existingBuilds
            }
            Mock Invoke-MigrationApi {
                if ($Path -match '/wiql') { return @{ Data = @{ workItems = $script:workItems } } }
                $typeId = if ($Side -eq 'Source') { 'source-process' } else { $script:targetProcessId }
                return @{ Data = @{ capabilities = @{ versioncontrol = @{ sourceControlType = 'Git' }; processTemplate = @{ templateTypeId = $typeId } } } }
            }
        }

        It 'ResumePreflightMatchesProjectsAndProcessesBeforeReuse' {
            $plans = @(Get-MigrationResumePlans @($script:sourceProject) @($script:targetProject))
            $plans.Count | Should Be 1
            $plans[0].TargetProcess.typeId | Should Be 'target-process'
        }

        It 'ResumePreflightRejectsUnexpectedProcessBeforeWrites' {
            $script:targetProcessId = 'other-process'
            { Get-MigrationResumePlans @($script:sourceProject) @($script:targetProject) } | Should Throw 'unexpected process'
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It -ParameterFilter { $Method -eq 'POST' -and $Path -notmatch '/wiql' }
        }

        It 'ResumePreflightRejectsExistingWorkItemsAndBuildDefinitions' {
            $script:workItems = @(@{ id = 1 })
            { Get-MigrationResumePlans @($script:sourceProject) @($script:targetProject) } | Should Throw 'work items already exist'
            $script:workItems = @()
            $script:existingBuilds = @(@{ id = 2 })
            { Get-MigrationResumePlans @($script:sourceProject) @($script:targetProject) } | Should Throw 'build definitions already exist'
        }

        It 'ResumePreflightRejectsExtraDestinationProjects' {
            $extra = [pscustomobject]@{ id = 'extra'; name = 'Extra' }
            { Get-MigrationResumePlans @($script:sourceProject) @($script:targetProject, $extra) } | Should Throw 'same project inventory'
            Assert-MockCalled Invoke-MigrationApi -Times 0 -Exactly -Scope It
        }
    }

    Context 'Final verifier result handling' {
        BeforeEach {
            $script:MigrationScriptRoot = Join-Path $TestDrive 'verifier-fixture'
            New-Item -ItemType Directory -Path (Join-Path $script:MigrationScriptRoot 'verification') -Force | Out-Null
        }

        It 'VerifierFailReportIsPersistedAndFailsTheRun' {
            @'
param($SourceOrganization, $TargetOrganization, $ConfigurationPath, $ReportPath, $MarkdownReportPath)
@{ Summary = @{ Overall = 'FAIL'; Failed = 3 }; Checks = @() } | ConvertTo-Json | Set-Content -LiteralPath $ReportPath
'@ | Set-Content -LiteralPath (Join-Path $script:MigrationScriptRoot 'verification\verify-azure-devops-migration.ps1')
            Invoke-MigrationVerification -ConfigurationPath 'unused.json'
            $script:MigrationSummary.Verification.Failed | Should Be 3
            (Get-MigrationExitCode) | Should Be 1
            (Test-Path -LiteralPath (Join-Path $script:MigrationRunDirectory 'verification.json')) | Should Be $true
        }

        It 'MalformedVerifierReportCannotPass' {
            @'
param($SourceOrganization, $TargetOrganization, $ConfigurationPath, $ReportPath, $MarkdownReportPath)
'{}' | Set-Content -LiteralPath $ReportPath
'@ | Set-Content -LiteralPath (Join-Path $script:MigrationScriptRoot 'verification\verify-azure-devops-migration.ps1')
            Invoke-MigrationVerification -ConfigurationPath 'unused.json'
            (Get-MigrationExitCode) | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Invalid verifier result'
        }
    }

    Context 'Pull request phase result handling' {
        BeforeEach {
            $script:MigrationScriptRoot = Join-Path $TestDrive 'pr-fixture'
            New-Item -ItemType Directory -Path $script:MigrationScriptRoot -Force | Out-Null
            $global:prFixtureStatus = 'Migrated'
            $global:prFixtureExit = 0
            $global:prFixtureMode = 'Apply'
            @'
[CmdletBinding(SupportsShouldProcess)]
param($SourceOrganization, $TargetOrganization, $ReportPath, $StatePath, [switch]$Apply)
$global:prFixtureArgs = @{ Source = $SourceOrganization; Target = $TargetOrganization; State = $StatePath; Apply = $Apply.IsPresent; Confirm = $PSBoundParameters['Confirm'] }
if ($global:prFixtureMode -ne 'Missing') {
    $results = if ($global:prFixtureStatus -eq 'Empty') { @() } else { @(@{ Status = $global:prFixtureStatus }) }
    @{ SourceOrganization = $SourceOrganization; TargetOrganization = $TargetOrganization; Mode = $global:prFixtureMode; Results = @($results) } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $ReportPath
}
exit $global:prFixtureExit
'@ | Set-Content -LiteralPath (Join-Path $script:MigrationScriptRoot 'migrate-pull-requests.ps1')
            $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
        }

        AfterEach {
            Remove-Variable prFixtureArgs, prFixtureStatus, prFixtureExit, prFixtureMode -Scope Global -ErrorAction SilentlyContinue
        }

        It 'PullRequestPhaseUsesApprovedApplyAndPersistentState' {
            Invoke-MigrationPullRequests
            $global:prFixtureArgs.Apply | Should Be $true
            $global:prFixtureArgs.Confirm | Should Be $false
            $global:prFixtureArgs.Source | Should Be 'source-test'
            $global:prFixtureArgs.Target | Should Be 'target-test'
            $global:prFixtureArgs.State | Should Be (Join-Path (Split-Path $script:MigrationScriptRoot -Parent) 'pull-request-state-source-test-target-test.json')
            $script:MigrationSummary.PullRequests.Counts.Migrated | Should Be 1
            (Get-MigrationExitCode) | Should Be 0
        }

        It 'PullRequestManualReviewAffectsOverallResult' {
            $global:prFixtureStatus = 'Historical'
            $global:prFixtureExit = 2
            Invoke-MigrationPullRequests
            $script:MigrationSummary.PullRequests.Counts.Historical | Should Be 1
            ($script:MigrationSummary.ManualReview -join ' ') | Should Match 'pull-requests.json'
            (Get-MigrationExitCode) | Should Be 2
        }

        It 'EmptyPullRequestInventoryIsSuccessful' {
            $global:prFixtureStatus = 'Empty'
            Invoke-MigrationPullRequests
            $script:MigrationSummary.PullRequests.Counts.Migrated | Should Be 0
            (Get-MigrationExitCode) | Should Be 0
        }

        It 'PullRequestFailureIsNotReportedAsSuccess' {
            $global:prFixtureStatus = 'Failed'
            $global:prFixtureExit = 1
            $message = ''
            try { Invoke-MigrationPullRequests } catch { $message = $_.Exception.Message }
            $message | Should Match 'Pull request migration failed'
            $script:MigrationSummary.PullRequests.Counts.Failed | Should Be 1
        }

        It 'MissingOrInconsistentPullRequestReportFails' {
            $global:prFixtureMode = 'Inventory'
            $message = ''
            try { Invoke-MigrationPullRequests } catch { $message = $_.Exception.Message }
            $message | Should Match 'Invalid pull request migration report'
            Remove-Item -LiteralPath (Join-Path $TestDrive 'pull-requests.json')
            $global:prFixtureMode = 'Missing'
            $message = ''
            try { Invoke-MigrationPullRequests } catch { $message = $_.Exception.Message }
            $message | Should Match 'did not produce its report'
        }

        It 'InconsistentPullRequestExitCodeFails' {
            $global:prFixtureStatus = 'Manual'
            $global:prFixtureExit = 0
            $message = ''
            try { Invoke-MigrationPullRequests } catch { $message = $_.Exception.Message }
            $message | Should Match 'exit code does not match'
        }
    }

    Context 'Orchestration without cloud access' {
        BeforeEach {
            $script:savedSourcePat = $env:MigrationTools__Endpoints__Source__Authentication__AccessToken
            $script:savedTargetPat = $env:MigrationTools__Endpoints__Target__Authentication__AccessToken
            $script:savedGitCount = $env:GIT_CONFIG_COUNT
            $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = 'fake-source-pat'
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = 'fake-target-pat'
            $env:GIT_CONFIG_COUNT = '27'
            $script:plan = [pscustomobject]@{
                Source = [pscustomobject]@{ id = 'source-project'; name = 'Project' }
                Target = [pscustomobject]@{ id = 'target-project'; name = 'Project' }
            }
            Mock Get-MigrationItems {
                if ($Side -eq 'Source') { return @($script:plan.Source) }
                return @()
            }
            Mock New-MigrationProjects { return @($script:plan) }
            Mock Initialize-MigrationProcesses {}
            Mock Copy-MigrationNodes {}
            Mock Copy-MigrationTeams {}
            Mock Copy-MigrationRepositories {}
            Mock Copy-MigrationQueries {}
            Mock Copy-MigrationPipelines {}
            Mock Invoke-MigrationNative {}
            Mock Invoke-MigrationPullRequests {}
            Mock Invoke-MigrationVerification { $script:MigrationSummary.Verification = @{ Overall = 'PASS' } }
        }

        AfterEach {
            $env:MigrationTools__Endpoints__Source__Authentication__AccessToken = $script:savedSourcePat
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = $script:savedTargetPat
            $env:GIT_CONFIG_COUNT = $script:savedGitCount
        }

        It 'MissingPatFailsWithoutPromptOrCloudCall' {
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken = $null
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Missing environment variable'
            Assert-MockCalled Get-MigrationItems -Times 0 -Exactly -Scope It
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
        }

        It 'WhatIfSkipsPullRequestPhase' {
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -WhatIf
            $result | Should Be 0
            Assert-MockCalled Invoke-MigrationPullRequests -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationNative -Times 0 -Exactly -Scope It
        }

        It 'DefaultConfigurationResolvesFromWorkspaceOutsideWorkingDirectory' {
            $logDirectory = Join-Path $TestDrive 'relocated-config-logs'
            New-Item -ItemType Directory -Path $logDirectory | Out-Null
            Push-Location $TestDrive
            try {
                $result = Invoke-OrganizationMigration -LogDirectory $logDirectory -Confirm:$false
                $result | Should Be 0
                Assert-MockCalled New-MigrationProjects -Times 1 -Exactly -Scope It
            }
            finally {
                Pop-Location
            }
        }

        It 'AzureImportOptionFlowsThroughOrchestration' {
            $result = Invoke-OrganizationMigration -LogDirectory (Join-Path $TestDrive 'azure-import') -UseAzureReposImport -Confirm:$false
            $result | Should Be 0
            Assert-MockCalled Invoke-MigrationNative -Times 1 -Exactly -Scope It -ParameterFilter {
                $File -eq 'az' -and 'extension' -in $Arguments -and 'azure-devops' -in $Arguments
            }
            Assert-MockCalled Copy-MigrationRepositories -Times 1 -Exactly -Scope It -ParameterFilter { $UseAzureReposImport }
        }

        It 'NonemptyDestinationIsNeverModified' {
            Mock Get-MigrationItems { return @([pscustomobject]@{ name = 'existing' }) }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Destination is not empty: projects exist'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            $env:GIT_CONFIG_COUNT | Should Be '27'
        }

        It 'DestinationWithCustomProcessIsNeverModified' {
            Mock Get-MigrationItems {
                if ($Side -eq 'Source') { return @($script:plan.Source) }
                if ($Path -match '/work/processes') {
                    return @([pscustomobject]@{ name = 'Custom'; customizationType = 'Inherited'; parentProcessTypeId = [guid]::Empty.ToString() })
                }
                return @()
            }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'non-system processes exist'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
        }

        It 'DestinationWithCustomFieldIsNeverModified' {
            Mock Get-MigrationItems {
                if ($Side -eq 'Source') { return @($script:plan.Source) }
                if ($Path -match '/work/processes') { return @([pscustomobject]@{ customizationType = 'System'; parentProcessTypeId = [guid]::Empty.ToString() }) }
                if ($Path -match '/wit/fields') { return @([pscustomobject]@{ referenceName = 'Custom.Existing' }) }
                return @()
            }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'custom fields exist'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
        }

        It 'ErrorStopsMigrationAndStillVerifies' {
            Mock Initialize-MigrationProcesses { throw 'field creation failed fake-target-pat' }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            Assert-MockCalled Invoke-MigrationVerification -Times 1 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationRepositories -Times 0 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationPullRequests -Times 0 -Exactly -Scope It
            $env:GIT_CONFIG_COUNT | Should Be '27'
            $env:MigrationTools__Endpoints__Target__Authentication__AccessToken | Should Be 'fake-target-pat'
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw
            $summary | Should Not Match 'fake-target-pat'
            ($summary | ConvertFrom-Json).Status | Should Be 'FAIL'
        }

        It 'SuccessfulRunExecutesMigrationBeforeFinalVerification' {
            $script:operations = [System.Collections.Generic.List[string]]::new()
            Mock Invoke-MigrationNative { $script:operations.Add('migrate') }
            Mock Invoke-MigrationPullRequests { $script:operations.Add('pull-requests') }
            Mock Invoke-MigrationVerification {
                $script:operations.Add('verify')
                $script:MigrationSummary.Verification = @{ Overall = 'PASS' }
            }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 0
            ($script:operations -join ',') | Should Be 'migrate,pull-requests,verify'
            Assert-MockCalled Copy-MigrationNodes -Times 2 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationPipelines -Times 1 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationNative -Times 1 -Exactly -Scope It -ParameterFilter { $FailOnErrorOutput }
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw | ConvertFrom-Json
            $summary.Status | Should Be 'PASS'
            $summary.CompletedProjects[0] | Should Be 'Project'
            $env:GIT_CONFIG_COUNT | Should Be '27'
        }

        It 'PullRequestsRunOnlyAfterAllProjectWorkItems' {
            $second = [pscustomobject]@{
                Source = [pscustomobject]@{ id = 'source-project-2'; name = 'Project2' }
                Target = [pscustomobject]@{ id = 'target-project-2'; name = 'Project2' }
            }
            $script:twoPlans = @($script:plan, $second)
            $script:operations = [System.Collections.Generic.List[string]]::new()
            Mock New-MigrationProjects { return $script:twoPlans }
            Mock Invoke-MigrationNative { $script:operations.Add('work-items') }
            Mock Invoke-MigrationPullRequests { $script:operations.Add('pull-requests') }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 0
            ($script:operations -join ',') | Should Be 'work-items,work-items,pull-requests'
        }

        It 'QueryCreationFailureContinuesOtherProjectsAndReportsFailure' {
            $second = [pscustomobject]@{
                Source = [pscustomobject]@{ id = 'source-project-2'; name = 'Project2' }
                Target = [pscustomobject]@{ id = 'target-project-2'; name = 'Project2' }
            }
            $script:twoPlans = @($script:plan, $second)
            Mock New-MigrationProjects { return $script:twoPlans }
            Mock Copy-MigrationQueries { & $script:realCopyMigrationQueries $Plan }
            Mock Invoke-MigrationApi {
                if ($Method -eq 'POST' -and $Path -like 'target-project/*') { throw '403 denied' }
                if ($Side -eq 'Source') {
                    return @{ Data = @{ children = @(@{ name = 'Query'; isFolder = $false; wiql = 'SELECT [System.Title] FROM WorkItems' }) } }
                }
                return @{ Data = @{ children = @() } }
            }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            Assert-MockCalled Invoke-MigrationNative -Times 2 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationPipelines -Times 2 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationPullRequests -Times 1 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationVerification -Times 1 -Exactly -Scope It
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw | ConvertFrom-Json
            $summary.Status | Should Be 'FAIL'
            ($summary.Errors -join ' ') | Should Match 'Project.*Query.*403 denied'
            ($summary.CompletedProjects -join ',') | Should Be 'Project2'
        }

        It 'PullRequestFailureStopsAndStillRunsFinalVerification' {
            Mock Invoke-MigrationPullRequests { throw 'PR operation failed' }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Pull requests: PR operation failed'
            Assert-MockCalled Invoke-MigrationVerification -Times 1 -Exactly -Scope It
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw | ConvertFrom-Json
            $summary.Status | Should Be 'FAIL'
        }

        It 'MissingLfsOptionReachesRepositoryCopyAndDoesNotStopLaterPhases' {
            Mock Copy-MigrationRepositories {
                if ($IgnoreMissingLfs) { $script:MigrationSummary.Errors.Add('LFS verification FAILED') }
            }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -IgnoreMissingLfs -Confirm:$false
            $result | Should Be 1
            Assert-MockCalled Copy-MigrationRepositories -Times 1 -Exactly -Scope It -ParameterFilter { $IgnoreMissingLfs }
            Assert-MockCalled Invoke-MigrationNative -Times 1 -Exactly -Scope It
            Assert-MockCalled Invoke-MigrationVerification -Times 1 -Exactly -Scope It
            $summary = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'summary.json') -Raw | ConvertFrom-Json
            $summary.Status | Should Be 'FAIL'
            $summary.CompletedProjects[0] | Should Be 'Project'
        }

        It 'ResumeRejectsSummaryFromDifferentOrganizationBeforeWrites' {
            $path = Join-Path $TestDrive 'previous.json'
            @{ Source = 'wrong'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Structures and Git: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @() } |
                ConvertTo-Json | Set-Content -LiteralPath $path
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -ResumeFromSummary $path -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'Resume summary must describe'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationRepositories -Times 0 -Exactly -Scope It
        }

        It 'ResumeUsesPriorSummaryAndPreservesExistingProjects' {
            $path = Join-Path $TestDrive 'previous.json'
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Structures and Git: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @('Project/Repo') } |
                ConvertTo-Json | Set-Content -LiteralPath $path
            Mock Get-MigrationResumePlans { return @($script:plan) }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -ResumeFromSummary $path -IgnoreMissingLfs -Confirm:$false
            $result | Should Be 0
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationRepositories -Times 1 -Exactly -Scope It -ParameterFilter { $Resume -and $IgnoreMissingLfs }
            Assert-MockCalled Invoke-MigrationNative -Times 1 -Exactly -Scope It
        }

        It 'ExistingOrganizationAutomaticallyUsesMatchingInterruptedRun' {
            $root = Join-Path $TestDrive 'automatic-resume'
            $old = Join-Path $root 'full-20260101-000000-00000000'
            $recent = Join-Path $root 'full-20260102-000000-00000000'
            New-Item -ItemType Directory -Path $old, $recent -Force | Out-Null
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Structures and Git: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @('Project/Repo') } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $old 'summary.json')
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Preflight'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @() } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $recent 'summary.json')
            Mock Get-MigrationItems { return @($script:plan.Source) }
            Mock Get-MigrationResumePlans { return @($script:plan) }
            $result = Invoke-OrganizationMigration -LogDirectory $root -IgnoreMissingLfs -Confirm:$false
            $result | Should Be 0
            $script:MigrationResumeVerifiedRepositories[0] | Should Be 'Project/Repo'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationRepositories -Times 1 -Exactly -Scope It -ParameterFilter { $Resume -and $IgnoreMissingLfs }
        }

        It 'AutomaticResumeRejectsLaterWorkItemRunInsteadOfUsingOlderSummary' {
            $root = Join-Path $TestDrive 'automatic-unsafe'
            $old = Join-Path $root 'full-20260101-000000-00000000'
            $recent = Join-Path $root 'full-20260102-000000-00000000'
            New-Item -ItemType Directory -Path $old, $recent -Force | Out-Null
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Structures and Git: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @() } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $old 'summary.json')
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Work items: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @() } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $recent 'summary.json')
            Mock Get-MigrationItems { return @($script:plan.Source) }
            $result = Invoke-OrganizationMigration -LogDirectory $root -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'not safe for automatic resume'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            Assert-MockCalled Initialize-MigrationProcesses -Times 0 -Exactly -Scope It
        }

        It 'ResumeRejectsSummaryFromWorkItemPhaseBeforeWrites' {
            $path = Join-Path $TestDrive 'previous.json'
            @{ Source = 'gillesgazdemo'; Target = 'migrateSample2'; Status = 'FAIL'; Phase = 'Work items: Project'; FinishedAt = 'now'; CompletedProjects = @(); GitVerified = @() } |
                ConvertTo-Json | Set-Content -LiteralPath $path
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -ResumeFromSummary $path -Confirm:$false
            $result | Should Be 1
            Assert-MockCalled Initialize-MigrationProcesses -Times 0 -Exactly -Scope It
            Assert-MockCalled Copy-MigrationRepositories -Times 0 -Exactly -Scope It
        }

        It 'EnabledFieldMappingIsPassedToPreparationAndBothConfigurations' {
            $script:receivedMaps = @()
            Mock Initialize-MigrationProcesses { $script:receivedMaps = $FieldMaps }
            $result = Invoke-OrganizationMigration -LogDirectory $TestDrive -ConfigurationPath (Join-Path $PSScriptRoot 'configuration-gillesgazdemo.json') -Confirm:$false
            $result | Should Be 0
            $script:receivedMaps[0].targetField | Should Be 'Custom.ChampsAvecAccents'
            $verification = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'verification.configuration.json') -Raw | ConvertFrom-Json
            $project = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'source-project.configuration.json') -Raw | ConvertFrom-Json
            foreach ($config in @($verification, $project)) {
                $config.MigrationTools.CommonTools.FieldMappingTool.Enabled | Should Be $true
                $config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].targetField | Should Be 'Custom.ChampsAvecAccents'
            }
        }

        It 'GenericConfigurationUsesOrganizationsProjectsAndExactMappings' {
            $result = Invoke-OrganizationMigration -SourceOrganization source-example -TargetOrganization target-example -LogDirectory (Join-Path $TestDrive 'generic') -Confirm:$false
            $result | Should Be 0
            $config = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory 'source-project.configuration.json') -Raw | ConvertFrom-Json
            $config.MigrationTools.Endpoints.Source.Collection | Should Be 'https://dev.azure.com/source-example/'
            $config.MigrationTools.Endpoints.Target.Collection | Should Be 'https://dev.azure.com/target-example/'
            $config.MigrationTools.Endpoints.Source.Project | Should Be 'Project'
            $config.MigrationTools.Endpoints.Target.Project | Should Be 'Project'
            $config.MigrationTools.CommonTools.WorkItemTypeMappingTool.Enabled | Should Be $false
            $config.MigrationTools.CommonTools.FieldMappingTool.Enabled | Should Be $false
            @($config.MigrationTools.CommonTools.FieldMappingTool.FieldMaps).Count | Should Be 0
        }

        It 'AutoGeneratedMappingIsPersistedAndPassedToPreparationBeforeMigration' {
            Mock Add-GeneratedMigrationFieldMappings {
                $Template.MigrationTools.CommonTools.FieldMappingTool.Enabled = $true
                $Template.MigrationTools.CommonTools.FieldMappingTool.FieldMaps = @([pscustomobject]@{ FieldMapType = 'FieldToFieldMap'; ApplyTo = @('Bugs'); sourceField = 'Custom.invalid-1'; targetField = 'Custom.MigratedABC' })
            }
            Mock Initialize-MigrationProcesses { $script:receivedMaps = $FieldMaps }
            $result = Invoke-OrganizationMigration -AutoGenerateFieldMappings -LogDirectory (Join-Path $TestDrive 'automatic-fields') -Confirm:$false
            $result | Should Be 0
            $script:receivedMaps[0].targetField | Should Be 'Custom.MigratedABC'
            foreach ($name in @('verification.configuration.json', 'source-project.configuration.json')) {
                $saved = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory $name) -Raw | ConvertFrom-Json
                $saved.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].sourceField | Should Be 'Custom.invalid-1'
                $saved.MigrationTools.CommonTools.FieldMappingTool.FieldMaps[0].targetField | Should Be 'Custom.MigratedABC'
            }
        }

        It 'AutomaticMappingFailureStopsBeforeDestinationWrites' {
            Mock Add-GeneratedMigrationFieldMappings { throw 'source field inventory failed' }
            $result = Invoke-OrganizationMigration -AutoGenerateFieldMappings -LogDirectory (Join-Path $TestDrive 'automatic-error') -Confirm:$false
            $result | Should Be 1
            ($script:MigrationSummary.Errors -join ' ') | Should Match 'source field inventory failed'
            Assert-MockCalled New-MigrationProjects -Times 0 -Exactly -Scope It
            Assert-MockCalled Initialize-MigrationProcesses -Times 0 -Exactly -Scope It
        }

        It 'ExplicitTypeMappingIsPassedToPreparationAndGeneratedConfigurations' {
            $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'configuration.json') -Raw | ConvertFrom-Json
            $config.MigrationTools.CommonTools.WorkItemTypeMappingTool.Enabled = $true
            $config.MigrationTools.CommonTools.WorkItemTypeMappingTool.Mappings = [pscustomobject]@{ Defaut = 'Incident' }
            $path = Join-Path $TestDrive 'type-exception.json'
            $config | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $path
            Mock Initialize-MigrationProcesses { $script:receivedTypes = $TypeMaps }
            $result = Invoke-OrganizationMigration -ConfigurationPath $path -LogDirectory (Join-Path $TestDrive 'type-mapping') -Confirm:$false
            $result | Should Be 0
            $script:receivedTypes['Defaut'] | Should Be 'Incident'
            foreach ($name in @('verification.configuration.json', 'source-project.configuration.json')) {
                $saved = Get-Content -LiteralPath (Join-Path $script:MigrationRunDirectory $name) -Raw | ConvertFrom-Json
                $saved.MigrationTools.CommonTools.WorkItemTypeMappingTool.Enabled | Should Be $true
                $saved.MigrationTools.CommonTools.WorkItemTypeMappingTool.Mappings.Defaut | Should Be 'Incident'
            }
        }

    }
}

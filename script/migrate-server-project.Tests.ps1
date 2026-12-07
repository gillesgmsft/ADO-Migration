. (Join-Path $PSScriptRoot 'migrate-server-project.ps1')

Describe 'Azure DevOps Server project migration' {
    BeforeEach {
        $script:ServerProjectApiVersions = @{ Source = '5.0'; Target = '7.1' }
        $script:ServerProjectBases = @{
            Source = 'https://tfs.example.com/tfs/DefaultCollection'
            Target = 'https://dev.azure.com/target-org'
        }
        $script:ServerProjectHeaders = @{ Source = @{}; Target = @{} }
    }

    It 'NormalizesAValidServerCollectionUrlWithoutChangingItsPath' {
        (Get-ServerProjectCollectionUrl 'https://tfs.example.com/tfs/DefaultCollection/') |
            Should Be 'https://tfs.example.com/tfs/DefaultCollection'
    }

    It 'RejectsCollectionUrlsWithCredentialsQueryOrFragment' {
        { Get-ServerProjectCollectionUrl 'https://user:password@tfs.example.com/Collection' } |
            Should Throw 'without credentials'
        { Get-ServerProjectCollectionUrl 'https://tfs.example.com/Collection?x=1' } |
            Should Throw 'without credentials'
        { Get-ServerProjectCollectionUrl 'https://tfs.example.com/Collection#part' } |
            Should Throw 'without credentials'
    }

    It 'BuildsRelativeApiUrlsForOnPremAndCloudEndpoints' {
        (Get-ServerProjectApiUri Source '_apis/projects?api-version=5.0') |
            Should Be 'https://tfs.example.com/tfs/DefaultCollection/_apis/projects?api-version=5.0'
        (Get-ServerProjectApiUri Target 'Project/_apis/git/repositories?api-version=7.1') |
            Should Be 'https://dev.azure.com/target-org/Project/_apis/git/repositories?api-version=7.1'
        { Get-ServerProjectApiUri Source 'https://evil.example/api' } |
            Should Throw 'Only relative'
    }

    It 'PaginatesServerInventoriesAndRejectsRepeatedTokens' {
        $script:serverPage = 0
        Mock Invoke-ServerProjectApi {
            $script:serverPage++
            if ($script:serverPage -eq 1) {
                return @{ Data = [pscustomobject]@{ value = @('first') }; Headers = @{ 'x-ms-continuationtoken' = @('page+2') } }
            }
            return @{ Data = [pscustomobject]@{ value = @('second') }; Headers = @{} }
        }
        (Get-ServerProjectItems Source '_apis/projects?api-version=5.0') -join ',' | Should Be 'first,second'
        Assert-MockCalled Invoke-ServerProjectApi -Times 1 -Exactly -Scope It -ParameterFilter {
            $Path -match 'continuationToken=page%2B2'
        }

        Mock Invoke-ServerProjectApi {
            return @{ Data = [pscustomobject]@{ value = @() }; Headers = @{ 'x-ms-continuationtoken' = @('repeat') } }
        }
        { Get-ServerProjectItems Source '_apis/projects?api-version=5.0' } |
            Should Throw 'Repeated pagination token'
    }

    It 'RejectsLargeServerInventoryWithoutContinuationToken' {
        Mock Invoke-ServerProjectApi {
            return @{ Data = [pscustomobject]@{ value = @(1..1000) }; Headers = @{} }
        }
        { Get-ServerProjectItems Source '_apis/projects?api-version=5.0' } |
            Should Throw 'possibly incomplete inventory'
    }

    It 'RewritesOnlyProjectEndpointsAndKeepsPATsOutOfConfiguration' {
        $config = @{
            MigrationTools = @{
                Endpoints = @{
                    Source = @{ Collection = ''; Project = ''; Authentication = @{} }
                    Target = @{ Collection = ''; Project = ''; Authentication = @{} }
                }
                Processors = @(
                    @{ Enabled = $true; ProcessorType = 'TfsWorkItemMigrationProcessor' }
                )
            }
        }
        $result = Set-ServerProjectMigrationConfig $config `
            'https://tfs.example.com/tfs/DefaultCollection' 'Source Project' `
            'https://dev.azure.com/target-org' 'Target Project'
        $result.MigrationTools.Endpoints.Source.Collection | Should Be 'https://tfs.example.com/tfs/DefaultCollection'
        $result.MigrationTools.Endpoints.Source.Project | Should Be 'Source Project'
        $result.MigrationTools.Endpoints.Target.Collection | Should Be 'https://dev.azure.com/target-org'
        $result.MigrationTools.Endpoints.Target.Project | Should Be 'Target Project'
        $result.MigrationTools.Endpoints.Target.ReflectedWorkItemIdField | Should Be 'Custom.ReflectedWorkItemId'
        ($result | ConvertTo-Json -Depth 20) | Should Not Match 'secret-token'
    }

    It 'RejectsConfigWithAdditionalEnabledProcessors' {
        $config = @{
            MigrationTools = @{
                Endpoints = @{
                    Source = @{ Collection = ''; Project = ''; Authentication = @{} }
                    Target = @{ Collection = ''; Project = ''; Authentication = @{} }
                }
                Processors = @(
                    @{ Enabled = $true; ProcessorType = 'TfsWorkItemMigrationProcessor' },
                    @{ Enabled = $true; ProcessorType = 'TfsTeamSettingsMigrationProcessor' }
                )
            }
        }
        { Set-ServerProjectMigrationConfig $config 'https://tfs.example.com/Collection' 'Source' 'https://dev.azure.com/org' 'Target' } |
            Should Throw 'enable only TfsWorkItemMigrationProcessor'
    }

    It 'RejectsConfigThatContainsAStoredPAT' {
        $config = @{
            MigrationTools = @{
                Endpoints = @{
                    Source = @{ Collection = ''; Project = ''; Authentication = @{ AccessToken = 'secret-token' } }
                    Target = @{ Collection = ''; Project = ''; Authentication = @{} }
                }
                Processors = @(@{ Enabled = $true; ProcessorType = 'TfsWorkItemMigrationProcessor' })
            }
        }
        { Set-ServerProjectMigrationConfig $config 'https://tfs.example.com/Collection' 'Source' 'https://dev.azure.com/org' 'Target' } |
            Should Throw 'supply PATs through environment variables'
    }

    It 'AllowsOnlyACompletelyEmptyWorkItemAndGitTarget' {
        Mock Get-ServerProjectGitRefs { return @() }
        Mock Invoke-ServerProjectApi {
            return @{ Data = [pscustomobject]@{ workItems = @() }; Headers = @{} }
        }
        { Test-ServerProjectTargetEmpty -ProjectId 'target-id' -ProjectName 'Target' -Repositories @() } |
            Should Not Throw

        Mock Invoke-ServerProjectApi {
            return @{ Data = [pscustomobject]@{ workItems = @([pscustomobject]@{ id = 1 }) }; Headers = @{} }
        }
        { Test-ServerProjectTargetEmpty -ProjectId 'target-id' -ProjectName 'Target' -Repositories @() } |
            Should Throw 'already contains work items'
    }

    It 'RejectsAnyExistingTargetGitRefsBeforeWriting' {
        Mock Get-ServerProjectGitRefs { return @('deadbeef refs/heads/main') }
        Mock Invoke-ServerProjectApi { throw 'The work item API must not be called.' }
        { Test-ServerProjectTargetEmpty -ProjectId 'target-id' -ProjectName 'Target' -Repositories @(
                [pscustomobject]@{ name = 'Target'; remoteUrl = 'https://dev.azure.com/org/Target/_git/Target' }
            ) } | Should Throw 'not empty'
        Assert-MockCalled Invoke-ServerProjectApi -Times 0 -Exactly -Scope It
    }

    It 'UsesPATHeadersForGitAndRestoresExistingGitEnvironment' {
        $script:ServerProjectHeaders.Source = @{ Authorization = 'Basic source-header' }
        $script:ServerProjectBases.Source = 'https://tfs.example.com/tfs/DefaultCollection'
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', '8', 'Process')
        try {
            Mock Invoke-ServerProjectNative {
                [Environment]::GetEnvironmentVariable('GIT_CONFIG_COUNT', 'Process') | Should Be '1'
                [Environment]::GetEnvironmentVariable('GIT_CONFIG_KEY_0', 'Process') |
                    Should Be 'http.https://tfs.example.com/tfs/DefaultCollection/.extraheader'
                [Environment]::GetEnvironmentVariable('GIT_CONFIG_VALUE_0', 'Process') |
                    Should Be 'AUTHORIZATION: Basic source-header'
                return @('deadbeef refs/heads/main')
            }
            (Get-ServerProjectGitRefs -Side Source -Url 'https://tfs.example.com/repo') |
                Should Be 'deadbeef refs/heads/main'
            [Environment]::GetEnvironmentVariable('GIT_CONFIG_COUNT', 'Process') | Should Be '8'
        }
        finally {
            [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', $null, 'Process')
        }
    }

    It 'WhatIfDoesNotReadCredentialsOrContactEitherEndpoint' {
        Mock Invoke-ServerProjectApi { throw 'Network must not be used.' }
        (Invoke-ServerProjectMigration -SourceCollectionUrl 'https://tfs.example.com/Collection' `
            -SourceProject Source -TargetOrganization target -TargetProject Target `
            -ConfigurationPath 'not-read.json' -WhatIf) | Should Be 0
        Assert-MockCalled Invoke-ServerProjectApi -Times 0 -Exactly -Scope It
    }

    It 'PreflightChecksSourceTargetAndConfigWithoutCreatingRunFiles' {
        $sourcePatName = 'SERVER_PROJECT_TEST_SOURCE_PAT'
        $targetPatName = 'SERVER_PROJECT_TEST_TARGET_PAT'
        [Environment]::SetEnvironmentVariable($sourcePatName, 'test-source-token', 'Process')
        [Environment]::SetEnvironmentVariable($targetPatName, 'test-target-token', 'Process')
        $configPath = Join-Path $TestDrive 'migration.json'
        @{
            MigrationTools = @{
                Endpoints = @{
                    Source = @{ Collection = ''; Project = ''; Authentication = @{} }
                    Target = @{ Collection = ''; Project = ''; Authentication = @{} }
                }
                Processors = @(@{ Enabled = $true; ProcessorType = 'TfsWorkItemMigrationProcessor' })
            }
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath
        $logDirectory = Join-Path $TestDrive 'preflight-should-not-create'
        try {
            Mock Get-Command { return [pscustomobject]@{ Source = 'migration-tool.exe' } }
            Mock Get-ServerProjectItems {
                if ($Path -match '_apis/wit/fields') {
                    return @([pscustomobject]@{ referenceName = 'Custom.ReflectedWorkItemId' })
                }
                return @()
            }
            Mock Invoke-ServerProjectApi {
                if ($Side -eq 'Source') {
                    return @{ Data = [pscustomobject]@{
                        id = 'source-id'
                        capabilities = @{ versioncontrol = @{ sourceControlType = 'Git' } }
                    }; Headers = @{} }
                }
                if ($Method -eq 'POST') {
                    return @{ Data = [pscustomobject]@{ workItems = @() }; Headers = @{} }
                }
                return @{ Data = [pscustomobject]@{ id = 'target-id' }; Headers = @{} }
            }
            (Invoke-ServerProjectMigration -SourceCollectionUrl 'https://tfs.example.com/tfs/Collection' `
                -SourceProject Legacy -TargetOrganization target -TargetProject New `
                -ConfigurationPath $configPath -LogDirectory $logDirectory `
                -SourcePatEnvironmentVariable $sourcePatName -TargetPatEnvironmentVariable $targetPatName `
                -PreflightOnly -Confirm:$false) | Should Be 0
            Test-Path -LiteralPath $logDirectory | Should Be $false
            Assert-MockCalled Invoke-ServerProjectApi -Times 3 -Exactly -Scope It
        }
        finally {
            [Environment]::SetEnvironmentVariable($sourcePatName, $null, 'Process')
            [Environment]::SetEnvironmentVariable($targetPatName, $null, 'Process')
        }
    }
}

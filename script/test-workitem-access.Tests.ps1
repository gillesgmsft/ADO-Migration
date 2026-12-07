. (Join-Path $PSScriptRoot 'test-workitem-access.ps1')

Describe 'Work-item access diagnostic safety' {
    It 'NestedAuthorizationFailuresExposeCodesWithoutSensitiveMessages' {
        $inner = [Exception]::new('HTTP 401 Unauthorized: fake-pat and private identity')
        $outer = [Exception]::new('TF30063: private project details', $inner)
        Get-WorkItemAccessFailure $outer |
            Should Be 'Request failed (401, TF30063). Check PAT scope and project permissions.'
    }

    Context 'PowerShell 7 diagnostic compatibility' {
        It 'CompatibilityChildPreservesParametersAndUsesDesktopRuntime' {
            $fixture = Join-Path $TestDrive "diagnostic's fixture.ps1"
            @(
                'param($SourceOrganization, $TargetOrganization, $Project, $MigrationToolDirectory)'
                '@{ Edition = $PSVersionTable.PSEdition; Source = $SourceOrganization; Target = $TargetOrganization; Project = $Project; Directory = $MigrationToolDirectory } | ConvertTo-Json -Compress'
            ) | Set-Content -LiteralPath $fixture
            $options = @{
                SourceOrganization = 'source-test'
                TargetOrganization = 'target-test'
                Project = 'Project''s "quoted" $name; example'
                MigrationToolDirectory = 'D:\Tool folder\'
            }
            $result = Invoke-WorkItemAccessCompatibility $fixture $options | ConvertFrom-Json
            $result.Edition | Should Be 'Desktop'
            $result.Source | Should Be 'source-test'
            $result.Target | Should Be 'target-test'
            $result.Project | Should Be $options.Project
            $result.Directory | Should Be $options.MigrationToolDirectory
        }

        It 'CompatibilityChildFailureCannotAppearSuccessful' {
            $fixture = Join-Path $TestDrive 'failed-diagnostic.ps1'
            'exit 17' | Set-Content -LiteralPath $fixture
            { Invoke-WorkItemAccessCompatibility $fixture @{} } | Should Throw 'failed (exit 17)'
        }

        It 'PowerShell7EntryPointDelegatesBeforeLoadingAssembliesOrRequestingPats' {
            Mock Invoke-WorkItemAccessCompatibility {}
            Mock Read-Host { throw 'Must not prompt in parent process' }
            Invoke-WorkItemAccessDiagnostic
            Assert-MockCalled Invoke-WorkItemAccessCompatibility -Times 1 -Exactly -Scope It -ParameterFilter {
                $ScriptPath -like '*test-workitem-access.ps1' -and
                $DiagnosticParameters.SourceOrganization -eq 'gillesgazdemo' -and
                $DiagnosticParameters.TargetOrganization -eq 'migratedemo12' -and
                $DiagnosticParameters.Project -eq 'PartsUnlimited' -and
                $DiagnosticParameters.Count -eq 3
            }
            Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        }
    }

    It 'UnexpectedFailuresDoNotExposeServerResponses' {
        Get-WorkItemAccessFailure ([Exception]::new('fake-pat: internal server response')) |
            Should Be 'Request failed. Check connectivity, PAT scope, and project permissions.'
    }

    It 'DuplicateAuthorizationCodesAreReportedOnce' {
        $inner = [Exception]::new('403 denied')
        Get-WorkItemAccessFailure ([Exception]::new('403 denied', $inner)) |
            Should Be 'Request failed (403). Check PAT scope and project permissions.'
    }
}

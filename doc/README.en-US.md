# Detailed Guide — Azure DevOps Migration

This guide covers the scope, preparation, execution, and verification of the
migration scripts in this repository. Replace example organization values
with your own. This is **not a full-fidelity organization clone**; unsupported
resources and manual checks must be addressed before cutover.

For an ordered command-by-command walkthrough, see the
[step-by-step usage guide (English US)](usage.en-US.md).

## Prerequisites

### Workstation

- Windows with **PowerShell 7.2 or later** (`pwsh`), not Windows PowerShell 5.1.
- **Git**, **Git LFS**, and **Azure DevOps Migration Tools** installed.
- `devopsmigration.exe` available in `PATH`, or pass its location using
  `-MigrationToolPath`.
- A Migration Tools version compatible with the supplied configuration
  template, which declares `"Version": "16.0"`. This field does not install
  the tool; validate the selected version during a pilot.
- HTTPS access to both Azure DevOps organizations and related services,
  including Git/LFS and `vsrm.dev.azure.com` for Release checks. Have your
  network team review proxy and firewall restrictions.
- Enough disk space for Git clones, LFS objects, and logs. Working repositories
  are retained after a run.

Check the local tools:

```powershell
$PSVersionTable.PSVersion
git --version
git lfs version
Get-Command devopsmigration.exe
```

The PowerShell scripts do not need to be compiled. Azure CLI is not required
for the standard workflow; it and the `azure-devops` extension are required
only for the `-UseAzureReposImport` option.

### Organizations, target, and permissions

- Identify the source and target organizations.
- Prepare an empty target: no projects, custom processes, or `Custom.*` fields.
  Do not create a project or a preparatory process before the primary migration;
  the script handles this setup.
- Confirm that the identities used can see every project in scope. An
  inventory of visible projects does not prove that the source inventory is
  complete.
- Authorize the required operations on projects, processes, teams,
  repositories, work items, shared queries, pull requests, and Build
  definitions.
- Schedule a window when source contributions are paused or tightly managed;
  the script does not lock the source organization.

The primary scripts do not write to the source. A failure can leave the target
partially populated; there is no automatic rollback. The primary migration
rejects a non-empty target except for a compatible Git resume that meets the
strict requirements below.

## PATs and configuration

A PAT is a password-equivalent secret. Create two separate PATs, each limited
to the relevant organization:

- a source PAT with read access to the projects and resources in scope;
- a target PAT with the permissions needed for the planned creations, updates,
  and verification.

Both the PAT scopes and the identity's effective Azure DevOps permissions
must allow the operations. Do not select `Full access` by default. Have your
Azure DevOps administrator validate the scopes, including read access needed
for final verification.

Never send PATs by email, put them in JSON, commit them, or enter them in
plaintext on a command line. From the repository root, set them in the current
PowerShell process using masked input:

```powershell
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'Source PAT' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'Target PAT' -MaskInput
```

Environment variables are available to the process and its child processes;
use a trusted workstation and session.

The default template is `script\configuration.json`. It is generic and should
not contain PATs or organization/project names specific to an environment.
The primary script accepts `-SourceOrganization` and `-TargetOrganization`;
specify both explicitly. Per-run generated configurations are kept under
`migration-logs` and do not contain PATs.

By default, work item types are mapped by identical name and fields by
identical reference name. For exceptions, provide a separate copy of the
template with `-ConfigurationPath`. Review type and field mappings, data
types, rules, and process behavior: identical names do not guarantee functional
equivalence. Never add credentials to the configuration.

### Automatic field reference mapping

`-AutoGenerateFieldMappings` inventories the processes and fields in the
specified organizations, then generates mappings before target changes:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -AutoGenerateFieldMappings
```

This option continues with the migration after confirmation; it is not a
generate-only mode. `-WhatIf` does not query Azure DevOps or generate a
configuration. The PATs must allow inventory of visible projects, processes,
types, and fields on both sides. An inventory error or detected collision
stops the procedure before changes are made.

Active explicit mappings are preserved. Partial coverage, non-portable target
references, or collisions between references or names stop the run for manual
correction. Review fields and rules before execution. To resume a compatible
Git migration, use the prior run's effective configuration with
`-ConfigurationPath` and omit `-AutoGenerateFieldMappings`.

### Run the primary migration

From the repository root:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

The script requests global confirmation before modifying the target.
`-WhatIf` shows intended actions without reading PATs or calling Azure DevOps;
it does not validate access. Use `-Confirm:$false` only for an already-approved
noninteractive run.

If specific LFS objects return 404 from the source and their absence is
accepted, `-IgnoreMissingLfs` keeps copying available objects and continues
the other phases:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -IgnoreMissingLfs
```

Missing LFS objects are not copied. Branches retain their pointers, but the
affected files cannot be downloaded from the target. The log and `summary.json`
record the missing object IDs, and the overall result remains `FAIL` (exit
code 1). Errors other than these 404 responses still stop the migration.
Test against a dedicated, empty target first.

### Optional: Azure Repos Git import

With Azure CLI and its `azure-devops` extension installed, add
`-UseAzureReposImport`:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -UseAzureReposImport
```

This option imports branches and tags on the Azure DevOps side, compares
references, and restores the default branch. Import runs only against an empty
repository; it does not enable general resumption of a non-empty organization.
Server-side import does not transfer Git LFS objects; the script handles them
separately. `-IgnoreMissingLfs` remains optional, and missing objects leave the
overall result as `FAIL`.

The extension creates a temporary Git service connection using the source PAT
and requests its removal after import. A failure or interruption may leave the
connection behind; check service connections after a problem. The target
identity must be able to create the connection and import the repository. Do
not enable `--debug`. Do not run simultaneous imports against the same
repository.

### Resume an interrupted migration

For a non-empty target, the script looks for a compatible summary from a run
interrupted during the Git phase and before work item migration began.
`-ResumeFromSummary <path>` can specify a summary explicitly. Without a
compatible summary, a non-empty target is rejected.

Before resuming, the script checks projects, their processes, and the absence
of target work items and Build definitions. It rejects a resume after work
item migration has started. Repositories already verified are retained if
their source and target references still match. Any other non-empty repository
or divergence blocks resumption without overwriting data. Do not bypass these
checks by deleting repositories or logs without analysis.

The clone, LFS fetch and inventory, and Git/LFS transfers periodically report
activity. This indicates that a process is running, not that a transfer is
making progress. Missing LFS objects that return 404 remain missing and cause
an overall `FAIL`.

## Scope and limitations

The primary workflow automates:

1. Preflight checks for tools, PATs, configuration, and target requirements.
2. Creation of private projects and corresponding inherited processes.
3. Preparation of supported work item types and custom fields, picklists,
   missing states, and the `Custom.ReflectedWorkItemId` field.
4. Copying area/iteration paths and teams, without team membership or ACLs.
5. Copying Git repositories, branches, tags, and available LFS objects.
6. Actual work item migration, project by project, through Migration Tools.
7. Copying eligible shared queries and Azure Repos Git YAML pipelines. Pipeline
   queuing is disabled; triggers and secret variables are not copied.
8. Recreating eligible open pull requests after work item migration.
9. Read-only final verification, when its preconditions allow.

Work item revision, attachment, link, and identity fidelity also depends on
the Migration Tools version and available permissions. YAML pipelines may
still reference the source organization; review them before enabling.

The primary workflow does not copy classic Build/Release pipelines, service
connections, secrets, variable/task groups, test plans and results, dashboards,
branch policies, wikis, artifact feeds, extensions, or execution history.
Team membership, permissions, team settings, process rules, layouts, and
behavior must be recreated or verified. Completed or abandoned pull requests
and PR history, comments, votes, reviewers, dates, and authors are not
recreated. The summary records these limitations as manual actions; it does
not claim a complete migration.

### Tools used and migration limitations

| Tool | Purpose | Limitations to understand |
| --- | --- | --- |
| `migrate-azure-devops.ps1` | Orchestrates preflight checks, resource preparation, migration, and final verification. | Requires an empty target (except for a compatible Git resume); a failure can leave partial changes, with no automatic rollback. |
| Azure DevOps Migration Tools (`devopsmigration.exe`) | Migrates work items using the configuration template. | Fidelity for revisions, attachments, links, and identities depends on the tool version, mappings, and permissions. |
| Git and Git LFS | Copy repositories, branches, tags, and available LFS objects. Azure Repos Import is an optional alternative. | LFS objects missing from the source cannot be recovered; Azure Repos Import does not transfer LFS objects itself and requires an empty repository. |
| Azure DevOps REST API | Lets scripts read and prepare supported projects, processes, teams, queries, pipelines, and pull requests. | Coverage is limited to visible resources and implemented operations. API limits, insufficient permissions, or network errors can make a check inconclusive. |
| `verify-azure-devops-migration.ps1` and `verify-workitem-links.ps1` | Produce read-only reports for inventories, supported links, URLs, and attachments. | Matching inventories or counts do not prove every field, revision, permission, or configuration is equal; an API error does not prove a resource is absent. |
| Pester | Runs the local automated script tests. | Tests do not validate real permissions, connectivity, or data fidelity in Azure DevOps organizations. |

## Logs, errors, and exit codes

Each run creates `migration-logs\full-<date>-<id>\`, including:

- `migration.log`: phases and tool output, with known PATs masked;
- `summary.json`: phase reached, completed projects, errors, and manual actions;
- `verification.json` and `verification.md`: final comparison;
- detailed pull request results, if that phase ran;
- configurations without PATs and Git working repositories.

These logs can contain organization names, project/work item identifiers,
user identities, URLs, and Git history. Do not publish them. The root
`.gitignore` excludes `migration-logs/` from future Git additions.

Transient GET requests are retried up to four times, respecting `Retry-After`
when available. Writes are not automatically retried to avoid duplicates.
Phase errors stop the migration; final verification runs after an error if its
preconditions are met. Do not enable HTTP tracing that captures authentication
headers.

Exit codes: **0** = automated checks passed with no remaining review;
**1** = error or `FAIL`/`INCONCLUSIVE` verification; **2** = manual review
required. Read the report: `PASS` does not prove a full clone, and an API error
does not prove a resource is absent.

## Open pull requests

The primary migration automatically invokes
`script\migrate-pull-requests.ps1` after work items. To inventory without
making changes:

```powershell
.\script\migrate-pull-requests.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

Review the report, then explicitly request creation:

```powershell
.\script\migrate-pull-requests.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -Apply
```

A global confirmation is requested. `-Apply -WhatIf` creates an inventory
without writing; use `-Confirm:$false` only for approved noninteractive runs.
The script does not merge pull requests or modify branches. It recreates only
eligible open PRs whose branches exist and match the source commits, and whose
linked work items have a unique `Custom.ReflectedWorkItemId` mapping.
Repositories are matched by name; projects can be renamed through
`-ProjectMapPath`.

Forks, missing or divergent branches, ambiguous mappings, descriptions that
are too long, and conflicts with existing PRs require review. The script adds
a marker to created PR descriptions and verifies work item links. It does not
copy authors, dates, reviewers, votes, comments, or historical iterations.
URLs in descriptions are not remapped.

The `pull-request-state-<source>-<target>.json` file stores mappings and
creation state for resumptions. It may contain project information; keep it
private. If an entry remains `Pending`, the creation outcome is uncertain and
the script refuses to retry it. Manually check the target before correcting
state or allowing another attempt. Do not blindly delete the state file.

## Legacy work item script

`script\migrate-organization-workitems.ps1` is a legacy work-item-only
workflow; it does not clone an organization. Each source project must already
exist in the target under the same name, and target inherited processes must
match source processes (same name and parent process).

Review the plan in read-only mode:

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

Prepare target processes. This operation changes target projects:

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -PrepareProcesses
```

Verify the processes and projects in Azure DevOps before continuing. This
preparation does not migrate work items. Only after explicit validation, run
the migration:

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -Migrate
```

Migration is real and runs project by project. Review logs and already-created
work items before retrying to avoid duplicates. This script can use the
Azure CLI identity for read and process-preparation operations with
`-UseAzureCliAuthentication`; migration through `devopsmigration.exe` still
requires the source and target PATs.

## Verification

Run the global read-only verifier:

```powershell
.\script\verification\verify-azure-devops-migration.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -ConfigurationPath '.\script\configuration.json'
```

Check work item links, relations, URLs, and attachments:

```powershell
.\script\verification\verify-workitem-links.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

Verifiers can use PATs from the environment or an Azure CLI identity, if the
corresponding option is available. They do not modify organizations. They
cover only visible resources and implemented checks. Reports can include
titles, URLs, and project details; protect them.

The global verifier checks, among other things, projects, processes and work
item types, required fields, mappings through `Custom.ReflectedWorkItemId`,
teams, area/iteration paths, repositories and Git refs, pipelines, groups,
service connections, test plans/suites, shared queries, and dashboard names.
It primarily compares inventories and counts, not every field, revision, or
configuration. Permissions, identities, secrets, execution history, branch
policies, widget settings, wikis, and artifact feeds require separate review.

The link verifier maps work items using `Custom.ReflectedWorkItemId`, then
compares relations, Git artifacts, hyperlinks, recognized URLs, and same-named
attachments by SHA-256. An attachment larger than 64 MiB or one that cannot
be read may make a check inconclusive. Unsupported links, ambiguous mappings,
unrecognized Azure DevOps URLs, and invisible resources are not reported as
successes. A candidate with the same title is not proof of identity.

A clean result does not replace manual checks. API errors or insufficient
permissions are `Inconclusive`, not proof that a resource is absent. Review
all differences and results before approving migration.

## Tests

Pester tests are intended to run without cloud access:

```powershell
Invoke-Pester .\script\migrate-azure-devops.Tests.ps1
Invoke-Pester .\script\migrate-pull-requests.Tests.ps1
Invoke-Pester .\script\verification\verify-workitem-links.Tests.ps1
```

For the top-level requirements and guide links, see the root
[README](../README.md).

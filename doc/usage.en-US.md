# Step-by-Step Usage Guide — English (US)

This guide walks through the standard workflow, from prerequisites through
verification. Run the commands from the repository root. Replace
`SOURCE_ORGANIZATION` and `TARGET_ORGANIZATION` with your organization names.
Use a dedicated, empty target for the first trial.

## Migration flow

```mermaid
flowchart TD
    A["Prepare tools, access, and an empty target"] --> B["Enter PATs in the PowerShell session"]
    B --> C["Run preflight checks"]
    C --> D{"Checks passed?"}
    D -- No --> X["Stop before making changes"]
    D -- Yes --> E{"Confirm the run"}
    E -- Decline --> X
    E -- Confirm --> F["Prepare projects, processes, teams, and paths"]
    F --> G["Copy Git repositories, refs, and available LFS objects"]
    G --> H["Migrate work items"]
    H --> I["Copy eligible shared queries and YAML pipelines"]
    I --> J["Recreate eligible open pull requests"]
    J --> K["Run final read-only verification"]
    K --> L["Review reports and manual checks"]
    F -. "Error after changes" .-> K
    G -. "Error after changes" .-> K
    H -. "Error after changes" .-> K
    I -. "Error after changes" .-> K
    J -. "Error after changes" .-> K
    C -. "-WhatIf: local preview only" .-> W["No PAT reads or Azure DevOps requests"]
    classDef setup fill:#dbeafe,stroke:#1d4ed8,color:#172554
    classDef migration fill:#dcfce7,stroke:#15803d,color:#052e16
    classDef review fill:#fef3c7,stroke:#b45309,color:#451a03
    classDef output fill:#f3e8ff,stroke:#7e22ce,color:#3b0764
    classDef stop fill:#fee2e2,stroke:#b91c1c,color:#450a0a
    class A,B setup
    class F,G,H,I,J migration
    class C,D,E,K review
    class L,W output
    class X stop
```

### Commands for this flow

Run these commands from the repository root in the same PowerShell 7 session.
Replace the organization placeholders before running them. The `-WhatIf`
command is optional and does not validate credentials or connectivity.

```powershell
# Check tools
Set-Location 'C:\path\to\repository'
$PSVersionTable.PSVersion
git --version
git lfs version
Get-Command devopsmigration.exe

# Optional: preview intent only (no Azure DevOps calls)
.\script\migrate-azure-devops.ps1 -SourceOrganization 'SOURCE_ORGANIZATION' -TargetOrganization 'TARGET_ORGANIZATION' -WhatIf

# Enter PATs securely in this session
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'Source PAT' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'Target PAT' -MaskInput

# Run the migration
.\script\migrate-azure-devops.ps1 -SourceOrganization 'SOURCE_ORGANIZATION' -TargetOrganization 'TARGET_ORGANIZATION'

# Choose report paths outside the repository
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$reportBase = Join-Path $env:TEMP "ado-migration-$stamp"
$globalJson = "$reportBase-global.json"
$globalMd = "$reportBase-global.md"
$linksJson = "$reportBase-links.json"

# Run read-only verification
.\script\verification\verify-azure-devops-migration.ps1 -SourceOrganization 'SOURCE_ORGANIZATION' -TargetOrganization 'TARGET_ORGANIZATION' -ConfigurationPath '.\script\configuration.json' -ReportPath $globalJson -MarkdownReportPath $globalMd
.\script\verification\verify-workitem-links.ps1 -SourceOrganization 'SOURCE_ORGANIZATION' -TargetOrganization 'TARGET_ORGANIZATION' -ReportPath $linksJson
```

If you use custom mappings or `-AutoGenerateFieldMappings`, pass the
effective migration configuration to the global verifier with
`-ConfigurationPath` instead of the generic template shown above. The
link-verification script creates a Markdown report next to its JSON report.

## Azure DevOps Server to an existing cloud project

For a single project from Azure DevOps Server 2019 or later, use the separate
project migration script. It accepts a collection URL, migrates Git branches,
tags, Git LFS objects, and work items, and requires the destination project to
already exist and have no work items or Git refs. The supplied migration-tools
configuration is used for work item mappings; its source and target collection
and project names are set by the script at runtime. PATs are read from the
environment variables above and are never written to that configuration.

Run the read-only connectivity and target check first:

```powershell
$sourceCollection = 'https://tfs.example.com/tfs/DefaultCollection'
$sourceProject = 'LegacyProject'
$targetOrganization = 'TARGET_ORGANIZATION'
$targetProject = 'NewProject'
$migrationConfig = '.\script\configuration-gillesgazdemo.json'

.\script\migrate-server-project.ps1 `
  -SourceCollectionUrl $sourceCollection `
  -SourceProject $sourceProject `
  -TargetOrganization $targetOrganization `
  -TargetProject $targetProject `
  -ConfigurationPath $migrationConfig `
  -PreflightOnly -Confirm:$false
```

After reviewing the preflight, run the same command without `-PreflightOnly`.
The migration tool must be installed, Git and Git LFS must be on `PATH`, and
the PAT identities need access to the source collection and target project.
The source project must use Git; TFVC projects are refused rather than silently
partially migrated. Before running, add `Custom.ReflectedWorkItemId` to the
target process and to each target work item type that requires migration
tracking. The preflight checks that the field exists in the organization;
review its process/type configuration separately.

This project-scoped script does **not** migrate area/iteration paths, teams and
memberships, queries, pipelines, pull requests, test plans, permissions,
service connections, secrets, or complete process rules/layouts. Review the
generated summary and manually validate custom work item fields and process
compatibility before accepting the migration.

## 1. Check prerequisites

Use Windows with PowerShell 7.2 or later (`pwsh`), Git, Git LFS, and Azure
DevOps Migration Tools installed. `devopsmigration.exe` must be on `PATH`
unless you provide its path with `-MigrationToolPath`.

Open PowerShell 7 and change to the repository root:

```powershell
Set-Location 'C:\path\to\repository'
$PSVersionTable.PSVersion
git --version
git lfs version
Get-Command devopsmigration.exe
```

Confirm that the source and target identities have the required permissions
and can see all projects in scope. The target must be empty: no projects,
custom processes, or `Custom.*` fields. Pause or control changes to the source
during migration.

## 2. Preview the intent without calling Azure DevOps (optional)

`-WhatIf` shows the intended actions without reading PATs or calling Azure
DevOps. It does **not** validate access, permissions, or connectivity:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -WhatIf
```

## 3. Enter PATs

Create two separate PATs. Use masked input in the same PowerShell session that
will run the migration and verification:

```powershell
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'Source PAT' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'Target PAT' -MaskInput
```

Do not copy PATs into commands, JSON files, or logs. Environment variables
remain available to child processes. Use a trusted workstation and session.

## 4. Run the migration

Run the standard command. The script runs its preflight checks and asks for
confirmation before modifying the target:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

Add `-AutoGenerateFieldMappings` only when you want the script to inventory
processes and fields to generate mappings, then continue immediately with the
migration after confirmation. This is not a generate-only mode:

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -AutoGenerateFieldMappings
```

Use `-Confirm:$false` only for an already-approved noninteractive run. Do not
interrupt execution without checking the target state: a failure can leave
partial changes, and there is no automatic rollback.

Azure CLI and the `azure-devops` extension are required only for the optional
`-UseAzureReposImport` option. This import requires an empty repository, does
not transfer LFS objects itself, and may leave a temporary service connection
after an interruption.

## 5. Review logs and the summary

Migration output is written under
`migration-logs\full-<date>-<id>\`. Review `migration.log`, `summary.json`,
and the verification reports. Logs may contain organization names,
identifiers, work item details, user identities, URLs, and Git history; do not
publish them. The root `.gitignore` excludes `migration-logs/` from future Git
additions.

Exit codes are **0** (automated checks passed with no remaining review),
**1** (error or failed/inconclusive verification), and **2** (manual review
required). A successful result does not prove a full-fidelity clone.

## 6. Run read-only verification again

The primary migration already runs final verification when its preconditions
allow. To create separate reports, choose paths outside the repository so the
results are not published:

```powershell
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$reportBase = Join-Path $env:TEMP "ado-migration-$stamp"
$globalJson = "$reportBase-global.json"
$globalMd = "$reportBase-global.md"
$linksJson = "$reportBase-links.json"
```

Verify global inventories:

```powershell
.\script\verification\verify-azure-devops-migration.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -ConfigurationPath '.\script\configuration.json' `
  -ReportPath $globalJson `
  -MarkdownReportPath $globalMd
```

Verify work item relations, links, URLs, and attachments:

```powershell
.\script\verification\verify-workitem-links.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -ReportPath $linksJson
```

If the migration used `-AutoGenerateFieldMappings` or a custom mapping file,
pass the corresponding effective configuration to the verifier with
`-ConfigurationPath`. The link verifier writes its Markdown report alongside
the JSON report.

## 7. Interpret results and close out

### Diagnose work-item authentication failures

Do not share PATs in chat or put them in command arguments. For a `TF30063` or
`401` failure, run the following from the workspace root:

```powershell
.\script\test-workitem-access.ps1 `
  -SourceOrganization 'gillesgazdemo' -TargetOrganization 'migratedemo12' `
  -Project 'PartsUnlimited'
```

You can run this command directly in PowerShell 7 on Windows. The script starts
a Windows PowerShell 5.1 compatibility subprocess with process-only
`-ExecutionPolicy RemoteSigned`, without changing user or machine policy.
Organization-enforced policy remains in effect. Parameters are forwarded without
PATs in command arguments; existing PAT environment variables are inherited.
If tokens are missing, masked prompts appear directly in the child process.
Child failures fail the calling script as well.

The compatibility subprocess requires Windows PowerShell 5.1 and the installed Azure DevOps
Migration Tools assemblies. Use `-MigrationToolDirectory` if they are not found.
It reads the usual PAT environment variables or prompts with masked input.
It performs read-only REST queries and initializes `WorkItemStore` with
`BypassRules`, as Migration Tools 16.3.3 does. It never starts migration or
saves credentials. A REST success alone is not sufficient. Share only the
PASS/FAIL table, never the tokens. A successful diagnostic does not establish
write permissions, validate all work items, or authorize a migration retry.

The [16.3.3 endpoint implementation](https://github.com/nkdAgility/azure-devops-migration-tools/blob/v16.3.3/src/MigrationTools.Clients.TfsObjectModel/Endpoints/TfsTeamProjectEndpoint.cs)
documents a full-access PAT requirement for its object model. Confirm this with
your administrator; use short-lived, organization-scoped test PATs rather than
broadening permissions without approval. Project access and bypass permissions
remain separate requirements.

The organization migration now also stops on Migration Tools `ERR`/`FTL` output,
even when the executable returns exit code 0, before marking that project
complete. This is a conservative guard for the tool's log format, not a substitute
for final verification. Do not rerun the full organization migration into a
populated target. A work-items-only retry must be reviewed separately after the
access checks succeed.

Both Markdown verification reports use US English (en-US), consistent status
labels, and explanations of the results. Project names, work item titles, and
other source data retain their original text. JSON property names, status values,
and diagnostic codes are unchanged.

### PartsUnlimited REST snapshot (read-only source PAT)

Use `script\migrate-partsunlimited-rest.ps1` for the fixed
`gillesgazdemo/PartsUnlimited` to `migratedemo12/PartsUnlimited` scenario.
This is a separate **current-state snapshot**, not the organization migration
and not a full-fidelity replacement for Migration Tools.

- Runs natively in PowerShell 7.2+, with no Windows PowerShell subprocess,
  Migration Tools, Git, or source write permission.
- Source PAT: **Work Items: Read**, with project/work-item read permission.
  Target PAT: **Work Items: Read & write**, with project create/edit/link work-item
  and attachment permissions. Full access and bypass-rules permission are not
  required by this script.
- Uses the same two PAT environment variables as the other scripts; when absent,
  prompts with masked input. Existing environment values take precedence.
- Existing target types, compatible fields, area/iteration paths and
  `Custom.ReflectedWorkItemId` must already be prepared. No schema or process is
  changed. Source type names and field reference names must match the target;
  configuration-file field/type mappings are not applied by this script.
- Keep the source frozen and do not edit the migrated target items during the
  run. Keep the checkpoint file for retries.

Run preflight first and inspect the generated US English Markdown/JSON reports:

```powershell
.\script\migrate-partsunlimited-rest.ps1
```

Preflight inventories both projects and submits `validateOnly=true` requests
against the target to check normal creation rules without saving items.
It does not upload attachments or guarantee that later link/upload operations
will succeed. Only after reviewing its omissions and limitations, run:

```powershell
.\script\migrate-partsunlimited-rest.ps1 -Apply
```

`-Apply` asks for confirmation. `-Apply -WhatIf` performs preflight without
creating items. Reports are written under
`migration-logs\partsunlimited-rest-<timestamp>-<suffix>\`; the checkpoint defaults
to `migration-logs\partsunlimited-rest.state.json`. The adjacent `.lock` file
prevents concurrent runs using the same checkpoint; do not run the migration
concurrently with different checkpoint paths.

| Included | Limits |
| --- | --- |
| Current fields with matching target references | Identity, read-only and incompatible fields are excluded and reported. Normal target rules can reject states or values. |
| New IDs with `Custom.ReflectedWorkItemId` source markers | Original IDs, authors, timestamps, revision history and comments are not preserved. |
| Internal work-item links | Only links between supported items in this project. External links, Git artifacts and unsupported relation types are reported, not recreated. |
| Attached files | Downloaded and re-uploaded, with SHA-256 verification; 60 MiB upload limit per file. Inline HTML attachment URLs are not rewritten. |
| Test Case work items as ordinary items | No test plans/suites, test results or test-management configuration. IDs embedded in steps or other text are not rewritten. |
| Safe retry of unchanged items | Matching reflected IDs and field equality are required; unknown items, duplicate mappings, deleted checkpoint items, or changed source/target fields stop the run. Existing fields are never overwritten. |

After an error, inspect the target and report, then rerun preflight using the
same checkpoint before retrying `-Apply`. Target writes are never automatically
retried: a timeout can leave an uncertain create/upload outcome. A matching item
created just before a checkpoint failure can be recovered by its source marker,
provided its fields still match. Interrupted uploads can leave unlinked files;
the script does not delete them automatically.

`SNAPSHOT_VERIFIED_WITH_LIMITATIONS` means copied fields, expected internal links,
attachment bytes and observed source revisions were checked. It does not mean
full-fidelity migration or continuous synchronization. Review the ID mapping,
excluded fields/relations and declared omissions in every report. No live
migration has been validated merely by the offline tests.

Read the complete reports, including `Manual`, `Warning`, and `Inconclusive`
items. Verifiers are read-only, but cover only visible resources and implemented
checks. An API error or insufficient access does not prove that a resource is
absent. Permissions, secrets, branch policies, execution history, and other
unsupported resources need separate review.

Approve cutover only after reviewing differences, resolving errors, and
assigning manual checks. Reports can contain sensitive data; store them in an
approved location and do not commit them.

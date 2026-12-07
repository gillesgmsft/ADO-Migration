# Azure DevOps Organization Migration

This repository contains PowerShell scripts for migrating selected Azure DevOps
organization resources. It is not a full-fidelity organization clone. Review
the scope and limitations in the guides before running a migration.

## Requirements

- Windows with PowerShell 7.2 or later (`pwsh`), not Windows PowerShell 5.1.
- Git and Git LFS installed and available in `PATH`.
- Azure DevOps Migration Tools installed; `devopsmigration.exe` must be
  available in `PATH`, or its location must be supplied with
  `-MigrationToolPath`.
- Access to both Azure DevOps organizations.
- Separate source and destination Personal Access Tokens (PATs). The source
  identity needs the required read permissions; the destination identity needs
  the permissions required to create and update the resources being migrated.
- A destination organization that meets the preflight requirements described
  in the guides. The primary migration script is designed for an empty
  destination; do not use it to overwrite existing resources.

Set the PATs in the current PowerShell session. Do not put credentials in
configuration files, command-line arguments, logs, or source control:

```powershell
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'Source PAT' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'Target PAT' -MaskInput
```

Azure CLI and its `azure-devops` extension are optional. They are required only
for the `-UseAzureReposImport` Git import option.

## Guides

- [Step-by-step usage guide (English US)](doc/usage.en-US.md)
- [Guide d'utilisation pas à pas (français)](doc/usage.fr-FR.md)
- [English (US) guide](doc/README.en-US.md)
- [Guide en français](doc/README.fr-FR.md)

The guides cover setup, execution, verification, security considerations, and
the resources that require manual migration or review.

For the fixed `gillesgazdemo/PartsUnlimited` to `migratedemo12/PartsUnlimited`
scenario with a **Work Items: Read source PAT**, use the separate
[REST snapshot migration](doc/usage.en-US.md#partsunlimited-rest-snapshot-read-only-source-pat).
It runs natively in PowerShell 7 without Migration Tools or Git, defaults to
preflight, and copies current compatible fields, internal links and attached
files only. It does not preserve history, comments or identities.

For a single project from Azure DevOps Server 2019 or later into an existing
empty Azure DevOps Services project, see the dedicated
[server-to-cloud project migration instructions](doc/usage.en-US.md#azure-devops-server-to-an-existing-cloud-project)
and `script/migrate-server-project.ps1`. This path migrates Git repositories
and work items only; the remaining project resources require manual migration.

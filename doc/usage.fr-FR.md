# Guide d'utilisation pas à pas — français

Ce guide présente le parcours standard, des prérequis jusqu'à la vérification.
Les commandes partent de la racine du dépôt. Remplacez
`SOURCE_ORGANIZATION` et `TARGET_ORGANIZATION` par les noms réels de vos
organisations. Utilisez une destination dédiée et vide pour le premier essai.

## Schéma du mécanisme de migration

```mermaid
flowchart TD
    A["Préparer les outils, les accès et une destination vide"] --> B["Saisir les PAT dans la session PowerShell"]
    B --> C["Contrôles préalables"]
    C --> D{"Contrôles réussis ?"}
    D -- Non --> X["Arrêt avant les modifications"]
    D -- Oui --> E{"Confirmation de l'exécution"}
    E -- Refus --> X
    E -- Acceptation --> F["Préparer projets, processus, équipes et chemins"]
    F --> G["Copier dépôts Git, références et objets LFS disponibles"]
    G --> H["Migrer les work items"]
    H --> I["Copier requêtes partagées et pipelines YAML admissibles"]
    I --> J["Recréer les pull requests ouvertes admissibles"]
    J --> K["Vérification finale en lecture seule"]
    K --> L["Rapports et revue manuelle"]
    F -. "Erreur après modification" .-> K
    G -. "Erreur après modification" .-> K
    H -. "Erreur après modification" .-> K
    I -. "Erreur après modification" .-> K
    J -. "Erreur après modification" .-> K
    C -. "-WhatIf : aperçu local seulement" .-> W["Aucune lecture des PAT ou requête Azure DevOps"]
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

## 1. Vérifier les prérequis

Utilisez Windows avec PowerShell 7.2 ou ultérieur (`pwsh`), Git, Git LFS et
Azure DevOps Migration Tools installés. `devopsmigration.exe` doit être dans
`PATH`, sauf si son chemin est fourni avec `-MigrationToolPath`.

Ouvrez PowerShell 7 et placez-vous à la racine du dépôt :

```powershell
Set-Location 'C:\path\to\repository'
$PSVersionTable.PSVersion
git --version
git lfs version
Get-Command devopsmigration.exe
```

Confirmez que les identités source et destination ont les permissions
nécessaires et voient tous les projets concernés. La destination doit être
vide : sans projets, processus personnalisés ni champs `Custom.*`. Suspendez
ou maîtrisez les changements apportés à la source pendant la migration.

## 2. Examiner l'intention sans appeler Azure DevOps (facultatif)

`-WhatIf` affiche l'intention sans lire les PAT ni appeler Azure DevOps. Il
n'effectue donc **aucune validation** de l'accès, des permissions ou de la
connectivité :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -WhatIf
```

## 3. Saisir les PAT

Créez deux PAT distincts et utilisez une saisie masquée dans la même session
PowerShell qui servira à la migration et à la vérification :

```powershell
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'PAT source' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'PAT destination' -MaskInput
```

Ne copiez pas les PAT dans les commandes, les fichiers JSON ou les journaux.
Les variables restent accessibles aux processus enfants. Utilisez une session
et un poste de confiance.

### Migration d’un projet Azure DevOps Server vers le cloud

Pour une source Azure DevOps Server 2019 ou ultérieure, utilisez le script
distinct. Il migre les dépôts Git (branches, étiquettes et objets Git LFS) et
les work items vers un projet cloud existant et vide. Le fichier fourni conserve
ses correspondances de champs; les collections et projets sont définis par les
paramètres du script. Les PAT sont lus depuis les variables d’environnement et
ne sont pas enregistrés dans le fichier de configuration.

Exécutez d’abord le contrôle en lecture seule :

```powershell
$sourceCollection = 'https://tfs.example.com/tfs/DefaultCollection'
$sourceProject = 'LegacyProject'
$targetOrganization = 'TARGET_ORGANIZATION'
$targetProject = 'NewProject'

.\script\migrate-server-project.ps1 `
  -SourceCollectionUrl $sourceCollection `
  -SourceProject $sourceProject `
  -TargetOrganization $targetOrganization `
  -TargetProject $targetProject `
  -ConfigurationPath '.\script\configuration-gillesgazdemo.json' `
  -PreflightOnly -Confirm:$false
```

Après un contrôle réussi, relancez la commande sans `-PreflightOnly`. Git,
Git LFS et `devopsmigration.exe` doivent être disponibles. Le PAT source doit
avoir accès à la collection; le PAT cible doit pouvoir lire le projet et y
créer les dépôts et work items. Les projets TFVC sont refusés.
Avant de lancer la migration, ajoutez `Custom.ReflectedWorkItemId` au
processus cible et à chaque type de work item concerné. Le précontrôle vérifie
que le champ existe dans l’organisation; validez séparément son affectation aux
types et au processus.

Ce script ne migre pas les zones/itérations, équipes, requêtes, pipelines,
pull requests, plans de test, permissions, connexions de service, secrets ni
l’intégralité des règles de processus. Les champs et processus personnalisés
doivent être vérifiés manuellement.

## 4. Lancer la migration

Lancez la commande standard. Le script effectue ses contrôles préalables et
demande une confirmation avant de modifier la destination :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION'
```

N'ajoutez `-AutoGenerateFieldMappings` que si vous voulez que le script
inventorie les processus et champs pour générer les correspondances, puis
continue immédiatement avec la migration après confirmation. Ce n'est pas un
mode de génération seule :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -AutoGenerateFieldMappings
```

N'utilisez `-Confirm:$false` que pour une exécution non interactive déjà
approuvée. N'interrompez pas l'exécution sans examiner l'état de la destination :
une erreur peut laisser des changements partiels et il n'y a pas de retour
arrière automatique.

Azure CLI et l'extension `azure-devops` ne sont nécessaires que pour l'option
facultative `-UseAzureReposImport`. Cet import nécessite un dépôt vide, ne
transfère pas lui-même les objets LFS et peut laisser une connexion de service
temporaire après une interruption.

## 5. Examiner les journaux et le bilan

Les résultats de la migration se trouvent sous
`migration-logs\full-<date>-<identifiant>\`. Consultez `migration.log`,
`summary.json` et les rapports de vérification. Les journaux peuvent contenir
des noms d'organisations, identifiants, détails de work items, identités,
URL et historiques Git : ne les publiez pas. `.gitignore` exclut
`migration-logs/` des nouveaux ajouts à Git.

Les codes de sortie sont **0** (contrôles automatisés réussis sans revue
restante), **1** (erreur ou vérification en échec/non concluante) et **2**
(revue manuelle requise). Un résultat réussi ne prouve pas un clonage intégral.

## 6. Relancer les vérifications en lecture seule

La migration principale lance déjà une vérification finale si les
préconditions le permettent. Pour produire des rapports distincts, choisissez
des chemins hors du dépôt afin de ne pas publier les résultats :

```powershell
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$reportBase = Join-Path $env:TEMP "ado-migration-$stamp"
$globalJson = "$reportBase-global.json"
$globalMd = "$reportBase-global.md"
$linksJson = "$reportBase-links.json"
```

Vérification globale des inventaires :

```powershell
.\script\verification\verify-azure-devops-migration.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -ConfigurationPath '.\script\configuration.json' `
  -ReportPath $globalJson `
  -MarkdownReportPath $globalMd
```

Vérification des relations, liens, URL et pièces jointes de work items :

```powershell
.\script\verification\verify-workitem-links.ps1 `
  -SourceOrganization 'SOURCE_ORGANIZATION' `
  -TargetOrganization 'TARGET_ORGANIZATION' `
  -ReportPath $linksJson
```

Si la migration a utilisé `-AutoGenerateFieldMappings` ou un fichier de
correspondances personnalisé, fournissez au vérificateur la configuration
effective correspondante avec `-ConfigurationPath`. Le rapport Markdown du
vérificateur de liens est créé à côté de son rapport JSON.

## 7. Interpréter les résultats et clôturer

### Diagnostiquer un échec d'authentification des work items

Ne partagez pas les PAT dans le chat ou dans les arguments d'une commande.
Pour une erreur `TF30063` ou `401`, lancez depuis la racine du workspace :

```powershell
.\script\test-workitem-access.ps1 `
  -SourceOrganization 'gillesgazdemo' -TargetOrganization 'migratedemo12' `
  -Project 'PartsUnlimited'
```

Cette commande fonctionne directement dans PowerShell 7 sous Windows. Le script
lance un sous-processus de compatibilité Windows PowerShell 5.1 avec
`-ExecutionPolicy RemoteSigned` limité à ce processus, sans modifier la stratégie
utilisateur ou machine. Les stratégies imposées par l'organisation restent
applicables. Les paramètres sont transmis sans PAT dans les arguments ; les
variables PAT existantes sont héritées. Si elles sont absentes, la saisie masquée
se fait directement dans le sous-processus. Un échec remonte au script appelant.

Le sous-processus exige Windows PowerShell 5.1 et les assemblies de Migration Tools
installées. Utilisez `-MigrationToolDirectory` si elles ne sont pas trouvées.
Il lit les variables PAT habituelles ou propose une saisie masquée, puis teste
REST et initialise `WorkItemStore` avec `BypassRules`, comme Migration Tools
16.3.3. Il ne lance aucune migration et n'enregistre aucun identifiant.
Partagez uniquement le tableau PASS/FAIL, jamais les jetons. Un succès REST
seul ne suffit pas ; le diagnostic ne prouve pas les droits d'écriture.

L'[implémentation de l'endpoint 16.3.3](https://github.com/nkdAgility/azure-devops-migration-tools/blob/v16.3.3/src/MigrationTools.Clients.TfsObjectModel/Endpoints/TfsTeamProjectEndpoint.cs)
indique une exigence de PAT full access pour son modèle objet. Faites valider
cette exigence par l'administrateur et privilégiez des PAT de test à courte
durée, limités à l'organisation. Les droits projet et de contournement des
règles restent nécessaires séparément.

L'orchestrateur s'arrête désormais sur les messages `ERR`/`FTL` de Migration
Tools, même si l'exécutable renvoie 0, avant de déclarer le projet terminé.
Cette protection conservatrice dépend du format de log et ne remplace pas la
vérification finale. Ne relancez pas la migration de toute l'organisation vers
une cible déjà peuplée. La reprise limitée aux work items devra être examinée
après le succès des contrôles d'accès.

Les deux rapports de vérification Markdown sont rédigés en anglais américain
(en-US), avec des statuts cohérents et une explication des résultats. Les noms
de projets, titres des work items et autres données source conservent leur texte
d'origine. Les noms de propriétés JSON, valeurs des statuts et codes de
diagnostic restent inchangés.

### Snapshot REST PartsUnlimited (PAT source en lecture seule)

Le script séparé `script\migrate-partsunlimited-rest.ps1` couvre uniquement
`gillesgazdemo/PartsUnlimited` vers `migratedemo12/PartsUnlimited`.
Il fonctionne nativement dans PowerShell 7.2+, sans Migration Tools ni
sous-processus Windows PowerShell.

- Source : PAT **Work Items: Read**, avec droits de lecture du projet.
- Cible : PAT **Work Items: Read & write**, avec droits de création, modification
  et liaison des work items et pièces jointes. Ni Full access ni contournement
  des règles ne sont requis par ce script.
- Les variables PAT habituelles sont prioritaires ; sinon, saisie masquée.
- Les types, champs, zones, itérations et `Custom.ReflectedWorkItemId` doivent
  déjà exister dans la cible. Les noms de types et références de champs doivent
  correspondre ; les mappings du fichier de configuration ne sont pas appliqués.
- Figez la source et ne modifiez pas les éléments cibles pendant l'opération.

Précontrôle par défaut, sans création d'éléments :

```powershell
.\script\migrate-partsunlimited-rest.ps1
```

Le précontrôle utilise notamment `validateOnly=true` dans la cible pour vérifier
les règles de création sans sauvegarde. Il ne valide pas encore les transferts
de pièces jointes ni toutes les contraintes de liaison.
Après revue des rapports et exclusions :

```powershell
.\script\migrate-partsunlimited-rest.ps1 -Apply
```

`-Apply` demande confirmation ; `-Apply -WhatIf` ne fait que le précontrôle.
Les rapports Markdown et JSON en anglais US sont créés dans
`migration-logs\partsunlimited-rest-<timestamp>-<suffix>\`. Conservez le checkpoint
`migration-logs\partsunlimited-rest.state.json` pour les reprises. Le fichier
`.lock` adjacent empêche deux exécutions utilisant le même checkpoint ;
ne lancez pas plusieurs migrations avec des chemins de checkpoint différents.

| Repris | Limites |
| --- | --- |
| État actuel des champs compatibles | Identités et champs incompatibles ou en lecture seule exclus et signalés ; les règles cibles restent actives. |
| Nouveaux IDs avec référence source | Pas d'IDs, auteurs, dates, révisions ou commentaires d'origine. |
| Liens internes entre éléments pris en charge | Liens externes, artefacts Git et autres relations non pris en charge signalés. |
| Pièces jointes | Réimportation et vérification SHA-256 ; limite de 60 Mio par fichier. Pas de réécriture des URL intégrées dans le HTML. |
| Work items Test Case ordinaires | Pas de plans/suites, résultats ou configuration de tests ; références textuelles intégrées non réécrites. |
| Reprise sans écrasement des champs | Arrêt si cible étrangère, mapping ambigu, source modifiée ou champs cibles différents. |

En cas d'erreur, examinez les rapports et la cible, puis relancez le précontrôle
avec le même checkpoint avant `-Apply`. Les écritures ne sont pas réessayées
automatiquement : un timeout peut laisser une création ou un upload au résultat
incertain. Les fichiers uploadés mais non liés ne sont pas supprimés.
Le statut `SNAPSHOT_VERIFIED_WITH_LIMITATIONS` ne désigne jamais une migration
complète de l'historique. La validation hors ligne ne remplace pas un test réel.

Lisez les rapports complets, y compris les éléments `Manual`, `Warning` et
`Inconclusive`. Les vérificateurs sont en lecture seule, mais ne couvrent que
les ressources visibles et les contrôles implémentés. Une erreur API ou un
accès insuffisant ne prouve pas qu'une ressource est absente. Les permissions,
secrets, stratégies de branches, historiques d'exécution et autres ressources
non prises en charge doivent être vérifiés séparément.

Ne validez la bascule qu'après avoir examiné les écarts, corrigé les erreurs
et attribué les contrôles manuels. Les rapports peuvent contenir des données
sensibles : conservez-les dans un emplacement approuvé et ne les commitez pas.

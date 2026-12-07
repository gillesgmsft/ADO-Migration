# Guide détaillé — migration Azure DevOps

Ce guide décrit le périmètre, la préparation, l'exécution et la vérification
des scripts de migration du dépôt. Remplacez les valeurs d'exemple par les
noms de vos organisations. La migration n'est **pas un clonage intégral** :
les ressources non prises en charge et les contrôles manuels doivent être
traités avant toute bascule.

Pour suivre les commandes dans l'ordre, consultez le
[guide d'utilisation pas à pas en français](usage.fr-FR.md).

## Prérequis

### Poste d'exécution

- Windows avec **PowerShell 7.2 ou ultérieur** (`pwsh`), et non Windows
  PowerShell 5.1.
- **Git**, **Git LFS** et **Azure DevOps Migration Tools** installés.
- `devopsmigration.exe` accessible dans `PATH`, ou son chemin transmis avec
  `-MigrationToolPath`.
- Une version de Migration Tools compatible avec le modèle fourni, qui déclare
  `"Version": "16.0"`. Ce champ ne remplace pas l'installation de l'outil ;
  validez la version retenue pendant un essai pilote.
- Un accès HTTPS aux deux organisations Azure DevOps et aux services associés,
  notamment Git/LFS et `vsrm.dev.azure.com` pour les contrôles Release.
  Faites valider les restrictions proxy et pare-feu par l'équipe réseau.
- Un espace disque suffisant pour les clones Git, les objets LFS et les
  journaux. Les dépôts de travail sont conservés après exécution.

Vérification locale des outils :

```powershell
$PSVersionTable.PSVersion
git --version
git lfs version
Get-Command devopsmigration.exe
```

Il n'y a pas de compilation des scripts PowerShell à effectuer. Azure CLI
n'est pas nécessaire au parcours standard ; elle est requise, avec son
extension `azure-devops`, uniquement pour l'option `-UseAzureReposImport`.

### Organisations, destination et permissions

- Identifier les organisations source et destination.
- Préparer une destination vide : sans projets, processus personnalisés ni
  champs `Custom.*`. Ne créez pas de projet ou de processus de préparation
  avant la migration principale ; le script s'en charge.
- Vérifier que les identités utilisées voient tous les projets à migrer.
  Un inventaire des projets visibles ne prouve pas l'exhaustivité de la source.
- Faire autoriser les opérations nécessaires sur les projets, processus,
  équipes, dépôts, work items, requêtes partagées, pull requests et définitions
  Build.
- Prévoir une fenêtre pendant laquelle les contributions à la source sont
  suspendues ou strictement maîtrisées : le script ne verrouille pas la source.

Les scripts principaux n'écrivent pas dans la source. Une erreur peut laisser
une destination partiellement alimentée ; il n'existe pas de retour arrière
automatique. La migration principale refuse une destination non vide, sauf
reprise Git compatible répondant aux conditions strictes décrites plus bas.

## PAT et configuration

Un PAT est un secret équivalent à un mot de passe. Créez deux jetons distincts,
chacun limité à l'organisation concernée :

- un PAT source en lecture pour les projets et ressources à migrer ;
- un PAT destination avec les permissions nécessaires aux créations,
  modifications et vérifications prévues.

Les scopes du PAT et les permissions effectives de son identité doivent tous
deux autoriser les opérations. Ne choisissez pas `Full access` par défaut.
Faites valider les scopes par l'administrateur Azure DevOps, y compris les
droits de lecture requis pour les contrôles finaux.

Ne transmettez jamais les PAT par email, ne les inscrivez pas dans un JSON, ne
les commitez pas et ne les saisissez pas en clair sur une ligne de commande.
Depuis la racine du dépôt, définissez-les dans le processus PowerShell courant
avec une saisie masquée :

```powershell
$env:MigrationTools__Endpoints__Source__Authentication__AccessToken = Read-Host 'PAT source' -MaskInput
$env:MigrationTools__Endpoints__Target__Authentication__AccessToken = Read-Host 'PAT destination' -MaskInput
```

Les variables d'environnement restent accessibles au processus et à ses
processus enfants ; utilisez un poste et une session de confiance.

Le modèle par défaut est `script\configuration.json`. Il est générique et ne
doit contenir ni PAT, ni noms d'organisation ou de projet propres à un
environnement. Le script principal accepte `-SourceOrganization` et
`-TargetOrganization` ; indiquez-les explicitement. Les configurations générées
par exécution sont conservées dans `migration-logs`, sans PAT.

Par défaut, les types de work items sont associés par nom identique et les
champs par nom de référence identique. Pour les exceptions, fournissez une
copie distincte du modèle avec `-ConfigurationPath`. Vérifiez les
correspondances de types et de champs, les types de données, les règles et les
comportements du processus : un nom identique ne garantit pas une équivalence
fonctionnelle. Les secrets ne doivent jamais être ajoutés au modèle.

### Génération automatique des références de champs

L'option `-AutoGenerateFieldMappings` inventorie les processus et champs des
organisations fournies, puis génère des correspondances avant les modifications
de destination :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -AutoGenerateFieldMappings
```

Cette option lance ensuite la migration après confirmation ; ce n'est pas un
mode de génération seule. `-WhatIf` n'interroge pas Azure DevOps et ne génère
pas de configuration. Les PAT doivent permettre l'inventaire des projets,
processus, types et champs visibles des deux côtés. Une erreur d'inventaire ou
une collision détectée arrête la procédure avant les modifications.

Les mappings explicites actifs sont conservés. Une couverture partielle, des
références cibles non portables ou des collisions entre références ou noms
provoquent un arrêt à corriger manuellement. Les champs et règles doivent être
revus avant l'exécution. Pour reprendre une migration Git compatible, utilisez
la configuration effective de l'exécution précédente avec
`-ConfigurationPath`, sans `-AutoGenerateFieldMappings`.

### Exécution principale

Depuis la racine du dépôt :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE'
```

Le script demande une confirmation globale avant de modifier la destination.
`-WhatIf` montre l'intention sans lire les PAT ni appeler Azure DevOps ; ce
n'est pas une validation des accès. Utilisez `-Confirm:$false` uniquement pour
une exécution non interactive déjà approuvée.

Si certains objets LFS retournent 404 depuis la source et que leur absence est
acceptée, `-IgnoreMissingLfs` conserve la copie des objets disponibles et
poursuit les autres phases :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -IgnoreMissingLfs
```

Les objets LFS absents ne sont pas copiés ; les branches conservent leurs
pointeurs, mais les fichiers concernés ne peuvent pas être téléchargés depuis
la destination. Le journal et `summary.json` indiquent les identifiants
manquants ; le bilan global reste `FAIL` (code 1). Les erreurs autres que ces
404 continuent d'arrêter la migration. Tester d'abord sur une destination
dédiée et vide.

### Variante : import Git par Azure Repos

Avec Azure CLI et son extension `azure-devops` installées, ajouter
`-UseAzureReposImport` :

```powershell
.\script\migrate-azure-devops.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -UseAzureReposImport
```

Cette variante importe les branches et tags côté Azure DevOps, compare les
références puis restaure la branche par défaut. L'import n'est réalisé que
dans un dépôt vide ; il ne rend pas possible la reprise générale d'une
organisation non vide. Les objets LFS ne sont pas transférés par l'import
serveur : le script les traite séparément. `-IgnoreMissingLfs` reste
facultatif, et des objets manquants conservent un bilan `FAIL`.

L'extension crée une connexion de service Git temporaire avec le PAT source et
demande sa suppression après l'import. Une erreur ou une interruption peut
laisser cette connexion : vérifiez les connexions de service en cas de
problème. L'identité destination doit pouvoir créer cette connexion et importer
le dépôt. N'activez pas `--debug`. Ne lancez pas plusieurs imports simultanés
sur le même dépôt.

### Reprise d'une migration interrompue

Pour une destination non vide, le script cherche un bilan compatible d'un essai
interrompu pendant la phase Git et avant le début de la migration des work
items. `-ResumeFromSummary <chemin>` permet de préciser un bilan. Sans bilan
compatible, la destination non vide est refusée.

Avant la reprise, le script vérifie les projets, leurs processus et l'absence
de work items et définitions Build à destination. Il refuse toute reprise
après le début de la migration des work items. Les dépôts déjà vérifiés sont
conservés si leurs références source et destination correspondent toujours.
Tout dépôt non vide ou toute divergence bloque la reprise sans écrasement.
N'essayez pas de contourner ces contrôles en supprimant des dépôts ou journaux
sans analyse.

Le clone, la récupération et l'inventaire LFS ainsi que les transferts Git/LFS
affichent périodiquement un message d'activité. Cela indique que le processus
tourne, pas que le transfert progresse. Les objets LFS en 404 restent absents
et conduisent à un bilan `FAIL`.

## Périmètre et limites

Le flux principal automatise :

1. Les contrôles des outils, PAT, modèle et préconditions de destination.
2. La création de projets privés et de processus hérités correspondants.
3. La préparation des types de work items et champs personnalisés pris en
   charge, des listes de choix, états manquants et du champ
   `Custom.ReflectedWorkItemId`.
4. La copie des zones, itérations et équipes, sans membres ni ACL.
5. La copie des dépôts Git, branches, tags et objets LFS disponibles.
6. La migration réelle des work items, projet par projet, par Migration Tools.
7. La copie de requêtes partagées admissibles et de pipelines YAML Azure Repos
   Git, avec file d'exécution désactivée et sans déclencheurs ni variables
   secrètes copiés.
8. La recréation de pull requests ouvertes admissibles après les work items.
9. Une vérification finale en lecture seule, si les préconditions le permettent.

La fidélité des révisions, pièces jointes, liens et identités des work items
dépend aussi de la version de Migration Tools et des permissions disponibles.
Les pipelines YAML peuvent toujours contenir des références à la source :
examinez-les avant activation.

Les éléments suivants ne sont pas copiés par ce flux principal : pipelines
Build/Release classiques, connexions de service, secrets, groupes de
variables/tâches, plans et résultats de tests, tableaux de bord, stratégies de
branches, wikis, flux d'artefacts, extensions et historiques d'exécution.
Les membres, droits, réglages d'équipes, règles, dispositions et
comportements des processus doivent être recréés ou vérifiés. Les pull
requests terminées ou abandonnées, ainsi que l'historique, commentaires,
votes, réviseurs, dates et auteurs des PR, ne sont pas recréés. Le bilan
signale ces limites comme actions manuelles ; il ne présente pas la migration
comme complète.

### Outils utilisés et limites

| Outil | Rôle | Limites à connaître |
| --- | --- | --- |
| `migrate-azure-devops.ps1` | Orchestre les contrôles préalables, la préparation des ressources, la migration et la vérification finale. | Nécessite une destination vide (sauf reprise Git compatible) ; une erreur peut laisser des changements partiels, sans retour arrière automatique. |
| Azure DevOps Migration Tools (`devopsmigration.exe`) | Migre les work items à partir du modèle de configuration. | La fidélité des révisions, pièces jointes, liens et identités dépend de la version de l'outil, des mappings et des permissions. |
| Git et Git LFS | Copient les dépôts, branches, tags et objets LFS disponibles. Azure Repos Import est une variante facultative. | Les objets LFS absents en source ne sont pas récupérables ; l'import Azure Repos ne copie pas lui-même les objets LFS et nécessite un dépôt vide. |
| API REST Azure DevOps | Permet aux scripts de lire et préparer les projets, processus, équipes, requêtes, pipelines et pull requests pris en charge. | Seules les ressources visibles et les opérations implémentées sont couvertes. Les limites d'API, permissions insuffisantes ou erreurs réseau peuvent rendre un contrôle non concluant. |
| `verify-azure-devops-migration.ps1` et `verify-workitem-links.ps1` | Produisent des rapports en lecture seule sur les inventaires, liens, URL et pièces jointes prises en charge. | Un inventaire ou un compte identique ne prouve pas l'égalité de chaque champ, révision, permission ou configuration ; une erreur API ne prouve pas qu'une ressource est absente. |
| Pester | Exécute les tests automatisés locaux des scripts. | Les tests ne valident pas les permissions réelles, la connectivité ni la fidélité des données dans les organisations Azure DevOps. |

## Journaux, erreurs et codes de sortie

Chaque exécution crée `migration-logs\full-<date>-<identifiant>\`, contenant
notamment :

- `migration.log` : étapes et sorties des outils, avec masquage des PAT connus ;
- `summary.json` : phase atteinte, projets terminés, erreurs et actions manuelles ;
- `verification.json` et `verification.md` : comparaison finale ;
- résultat détaillé de la phase PR, si elle a été lancée ;
- configurations sans PAT et dépôts de travail Git.

Ces journaux peuvent contenir des noms d'organisation, identifiants de projets,
work items, identités d'utilisateurs, URL et historiques Git. Ils ne doivent
pas être publiés. Le fichier `.gitignore` à la racine exclut le dossier
`migration-logs/` des nouveaux ajouts à Git.

Les lectures GET transitoires sont retentées au maximum quatre fois, en
respectant `Retry-After` lorsqu'il est disponible. Les écritures ne sont pas
retentées automatiquement afin d'éviter les doublons. Les erreurs de phase
arrêtent la migration ; le vérificateur final est exécuté après une erreur si
ses préconditions sont satisfaites. Ne créez pas de trace HTTP contenant des
en-têtes d'authentification.

Codes de sortie : **0** = contrôles automatisés réussis sans revue restante ;
**1** = erreur ou vérification `FAIL`/`INCONCLUSIVE` ; **2** = revue manuelle
requise. Consultez le rapport : un résultat `PASS` ne prouve pas un clonage
intégral et une erreur d'API ne prouve pas qu'une ressource est absente.

## Pull requests ouvertes

La migration principale appelle automatiquement
`script\migrate-pull-requests.ps1` après les work items. Pour inventorier sans
modification :

```powershell
.\script\migrate-pull-requests.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE'
```

Examinez le rapport, puis demandez explicitement la création :

```powershell
.\script\migrate-pull-requests.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -Apply
```

Une confirmation globale est demandée. `-Apply -WhatIf` produit un inventaire
sans écriture ; `-Confirm:$false` est réservé aux exécutions non interactives
approuvées. Le script ne fusionne aucune PR et ne modifie aucune branche. Il
ne recrée que les PR ouvertes dont les deux branches existent et correspondent
aux commits source, et dont chaque work item lié a une correspondance unique
dans `Custom.ReflectedWorkItemId`. Les dépôts sont associés par nom ; les
projets peuvent être renommés avec `-ProjectMapPath`.

Les forks, branches absentes ou divergentes, correspondances ambiguës,
descriptions trop longues et conflits avec des PR existantes nécessitent une
revue. Le script ajoute un marqueur aux PR créées puis vérifie leurs liens
vers les work items. Il ne copie pas auteurs, dates, réviseurs, votes,
commentaires ni itérations historiques. Les URL présentes dans les descriptions
ne sont pas remappées.

Un fichier `pull-request-state-<source>-<destination>.json` conserve les
correspondances et l'état des créations pour les reprises. Il peut contenir
des informations de projet : gardez-le privé. Si une entrée reste `Pending`,
le résultat de création est incertain ; le script refuse de la retenter.
Vérifiez manuellement la destination avant toute correction ou nouvelle
tentative. Ne supprimez pas aveuglément le fichier d'état.

## Scripts historiques de work items

`script\migrate-organization-workitems.ps1` est un flux historique limité aux
work items ; il ne clone pas une organisation. Il requiert que chaque projet
source existe déjà à destination sous le même nom et que les processus hérités
cibles correspondent aux processus source (même nom et même parent).

Examiner le plan en lecture seule :

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE'
```

Préparer les processus de destination, opération qui modifie les projets :

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -PrepareProcesses
```

Vérifiez les processus et les projets dans Azure DevOps avant de continuer.
Cette préparation ne migre pas les work items. Ensuite seulement, et après
validation explicite, lancer la migration :

```powershell
.\script\migrate-organization-workitems.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -Migrate
```

La migration est réelle et s'exécute projet par projet. Examinez les journaux
et les work items déjà créés avant toute relance afin d'éviter les doublons.
Ce script peut utiliser l'identité Azure CLI pour les opérations de lecture et
de préparation avec `-UseAzureCliAuthentication` ; la migration réelle via
`devopsmigration.exe` nécessite toujours les PAT source et destination.

## Vérification

Vérification globale en lecture seule :

```powershell
.\script\verification\verify-azure-devops-migration.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE' `
  -ConfigurationPath '.\script\configuration.json'
```

Vérification des liens, relations, URL et pièces jointes de work items :

```powershell
.\script\verification\verify-workitem-links.ps1 `
  -SourceOrganization 'ORGANISATION_SOURCE' `
  -TargetOrganization 'ORGANISATION_CIBLE'
```

Les vérificateurs peuvent réutiliser les PAT de l'environnement ou l'identité
Azure CLI, si l'option correspondante est disponible. Ils ne modifient pas les
organisations. Ils ne couvrent que les ressources visibles et les contrôles
implémentés. Les rapports peuvent contenir des titres, URL et détails de
projets : protégez-les.

Le vérificateur global compare notamment projets, processus et types de work
items, champs requis, associations via `Custom.ReflectedWorkItemId`, équipes,
chemins de zones/itérations, dépôts et références Git, pipelines, groupes,
connexions de service, plans/suites de tests, requêtes partagées et noms des
tableaux de bord. Il compare surtout des inventaires et des comptes, pas
l'égalité de chaque champ, révision ou configuration. Permissions, identités,
secrets, historiques, politiques de branches, paramètres des widgets, wikis et
flux d'artefacts restent à vérifier séparément.

Le vérificateur de liens associe les work items par
`Custom.ReflectedWorkItemId`, puis compare les relations, artefacts Git,
hyperliens, URL reconnues et pièces jointes de même nom par SHA-256. Une pièce
jointe supérieure à 64 Mio ou illisible peut rendre le contrôle non concluant.
Les liens non pris en charge, correspondances ambiguës, URL Azure DevOps non
reconnues et éléments invisibles ne sont pas déclarés comme des succès. Un
candidat ayant le même titre n'est pas une preuve d'identité.

Un résultat sans écart ne dispense pas des contrôles manuels. Les erreurs API
ou permissions insuffisantes sont `Inconclusive`, pas une preuve d'absence.
Les différences et résultats doivent être examinés avant d'approuver la
migration.

## Tests

Les tests Pester sont prévus pour fonctionner sans accès cloud :

```powershell
Invoke-Pester .\script\migrate-azure-devops.Tests.ps1
Invoke-Pester .\script\migrate-pull-requests.Tests.ps1
Invoke-Pester .\script\verification\verify-workitem-links.Tests.ps1
```

Pour les limites d'une migration et la liste des prérequis, voir aussi le
[README racine](../README.md).

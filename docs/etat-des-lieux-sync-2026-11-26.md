# Étape 0 : état des lieux de la synchronisation

Plan de référence : [plan-sync-hors-ligne-2026-11-26.md](plan-sync-hors-ligne-2026-11-26.md).
But : savoir exactement ce qui attend d'être envoyé, et tout mettre à l'abri, avant de modifier le moindre code.
Toutes les actions de cette étape sont en lecture seule, sauf la création du fichier de sauvegarde.

## 1. Sauvegarde NocoDB (à faire en premier)

À lancer sur le serveur, là où tournent déjà les outils de sauvegarde (`tools/backup-and-upload.sh`). Le fichier contient des données de santé : il reste sur le serveur et sur le stockage de sauvegarde habituel, jamais sur un poste personnel.

**Constat du 26/11 :** aucune sauvegarde automatique n'existe. Il n'y a ni tâche cron, ni conteneur de sauvegarde, ni fichier `aidhabitat-*.json.gz` sur le serveur. Les scripts sont présents dans `/etc/easypanel/projects/apps/aidhabitat-api-staging/code/tools/`, mais l'image de l'API ne les embarque pas.

**Sauvegarde manuelle du 26/11 à 10 h 43 (UTC) : réussie et vérifiée.**
- Fichier : `/root/backups-nocodb/aidhabitat-2026-11-26_10-43-08-700.json.gz` (1,3 Go compressé, 1,8 Go décompressé, accès root seul).
- 29 tables, 22 585 lignes. Le nombre de lignes relu est identique, table par table, à celui lu dans NocoDB (95 bénéficiaires, 97 dossiers, 92 logements, 43 contextes de vie, 44 diagnostics sanitaires, 1 053 pages de notes, 698 documents, 19 210 morceaux de photos).
- 91 morceaux de photos ne sont rattachés à aucun document. Ce n'est pas un défaut de la sauvegarde : c'est l'état actuel de la base. On ne supprime rien pendant l'étape 0, on regardera ce point à part.
- Espace disque après la sauvegarde : 7,7 Go libres sur 38 Go. **Chaque sauvegarde pèse 1,3 Go** : une sauvegarde quotidienne gardée 30 jours sur le serveur remplirait le disque en moins d'une semaine. Il faut donc garder au plus 3 sauvegardes sur le serveur et copier les autres ailleurs.
- Le dossier de code d'Easypanel (`/etc/easypanel/projects/apps/aidhabitat-api-staging/code`) contient une version plus ancienne que l'image déployée. Pour la sauvegarde, on envoie donc les outils à jour depuis le Mac dans `/root/aidhabitat-tools`.

Pour relancer une sauvegarde manuelle depuis le Mac : Le script utilise l'image de l'API et ses accès NocoDB, sans les afficher. Il refuse de tourner s'il reste moins de 3 Go libres, écrit dans `/root/backups-nocodb/` puis vérifie le fichier :
   ```bash
   COPYFILE_DISABLE=1 tar -C tools -cf - backup-nocodb.mjs nocodbBackupLib.mjs verify-nocodb-backup-stream.mjs | ssh root@157.180.20.97 'rm -rf /root/aidhabitat-tools && mkdir -p /root/aidhabitat-tools && tar -C /root/aidhabitat-tools -xf -'
   ssh root@157.180.20.97 'bash -s' < tools/run-nocodb-backup-on-server.sh
   ```
2. Copie hors serveur sur le NAS UGREEN, et sauvegarde quotidienne automatique : voir ci-dessous.

### Sauvegarde quotidienne et copie sur le NAS

Principe :
- Chaque nuit à 2 h 30, le serveur sauvegarde NocoDB, vérifie le fichier, puis le dépose dans `/srv/nocodb-backups`. Il n'en garde que 2, soit 2,6 Go.
- À 5 h (heure de Paris), le NAS vient chercher les nouvelles sauvegardes, en lecture seule. Il garde les 30 dernières, plus celle du 1er de chaque mois pendant 12 mois.
- Le serveur n'a aucun accès au NAS. Le compte `nasbackup` du serveur ne sait faire qu'une chose : lire ce dossier.
- Un fichier non vérifié n'est jamais déposé, et une sauvegarde déjà sur le NAS n'est jamais réécrite ni effacée par le serveur.

Fichiers : [tools/run-nocodb-backup-on-server.sh](../tools/run-nocodb-backup-on-server.sh), [tools/setup-nas-backup-on-server.sh](../tools/setup-nas-backup-on-server.sh), [tools/nas-backup-pull/](../tools/nas-backup-pull/).

Mise en place, dans l'ordre :

1. **Envoyer les outils à jour au serveur** (depuis le Mac, à la racine du dépôt) :
   ```bash
   COPYFILE_DISABLE=1 tar -C tools -cf - backup-nocodb.mjs nocodbBackupLib.mjs verify-nocodb-backup-stream.mjs run-nocodb-backup-on-server.sh | ssh root@157.180.20.97 'rm -rf /root/aidhabitat-tools && mkdir -p /root/aidhabitat-tools && tar -C /root/aidhabitat-tools -xf -'
   ```
2. **Sur le NAS** :
   - créer un dossier partagé réservé à l'administrateur, par exemple `Sauvegardes/aidhabitat-nocodb` ;
   - copier `compose.yaml` et `pull.sh` dans un dossier du NAS ;
   - dans `compose.yaml`, remplacer `/volume1/Sauvegardes/aidhabitat-nocodb` par le vrai chemin ;
   - dans l'application Docker, créer un **Projet** à partir de ce `compose.yaml` et le démarrer ;
   - ouvrir le journal du conteneur `aidhabitat-backup-pull` et copier la ligne qui commence par `ssh-ed25519`. La première récupération échoue à ce moment-là : c'est normal, la clé n'est pas encore installée.
3. **Installer la clé et la sauvegarde quotidienne sur le serveur** (depuis le Mac, avec la ligne copiée) :
   ```bash
   ssh root@157.180.20.97 "NAS_PUBLIC_KEY='ssh-ed25519 AAAA... aidhabitat-nas' bash -s" < tools/setup-nas-backup-on-server.sh
   ```
   Le script doit finir par `INSTALLATION OK`. Il dépose aussi la sauvegarde du 26/11.
4. **Redémarrer le conteneur du NAS.** Il récupère tout de suite la sauvegarde du 26/11 (1,3 Go). Le journal doit afficher « Récupération réussie ».
5. **Le lendemain matin** : le journal du serveur doit contenir `SAUVEGARDE OK`, et le NAS une sauvegarde datée du jour.
   ```bash
   ssh root@157.180.20.97 'tail -3 /var/log/aidhabitat-nocodb-backup.log; ls -lh /srv/nocodb-backups'
   ```

| Contrôle | Résultat | Date |
|---|---|---|
| Outils à jour envoyés au serveur | Oui (4 fichiers) | 26/11/2026 |
| NAS préparé sans Docker (non installé) : script dans `~/aidhabitat-nocodb/`, clé créée, destination `/volume1/Backups_AidHabitat/NocoDB` (accès Aidhabitat seul) | Oui | 26/11/2026 |
| Droits de `~/.ssh` du NAS refermés (étaient modifiables par tous les comptes) | Oui | 26/11/2026 |
| Tâche quotidienne **5 h** sur le NAS (cron du compte Aidhabitat, UGOS n'a pas de planificateur graphique) | Oui | 26/11/2026 |
| `INSTALLATION OK` sur le serveur (compte `nasbackup`, cron 2 h 30 UTC, soit 3 h 30 ou 4 h 30 à Paris) | Oui | 26/11/2026 |
| Sauvegarde du 26/11 présente sur le NAS (même taille qu'au serveur, 1 388 991 354 octets) | Oui | 26/11/2026 |
| Compte du NAS sur le serveur : écriture et terminal refusés (contrôlé) | Oui | 26/11/2026 |
| Première sauvegarde automatique (`SAUVEGARDE OK`) | | |
| Sauvegarde automatique présente sur le NAS | | |

| Contrôle | Résultat | Date |
|---|---|---|
| Sauvegarde automatique active | Non, à mettre en place | 26/11/2026 |
| Sauvegarde manuelle créée (nom du fichier) | `aidhabitat-2026-11-26_10-43-08-700.json.gz` | 26/11/2026 |
| Vérification réussie | Oui, 29 tables, 22 585 lignes | 26/11/2026 |
| Copie hors serveur présente | Non, destination à choisir | |

## 2. Relevé des conflits côté serveur (pendant deux semaines)

Script en lecture seule : [tools/collect-sync-conflicts.sh](../tools/collect-sync-conflicts.sh). Il ne lit que le type de conflit et les noms de champs, jamais le contenu des dossiers. Il garde l'historique dans `/var/log/aidhabitat-sync-conflicts.log` sur le serveur, car les journaux Docker sont effacés au fil de l'eau.

Depuis le Mac :
```bash
ssh root@157.180.20.97 'bash -s' < tools/collect-sync-conflicts.sh
```

À relancer tous les 2 ou 3 jours jusqu'au 10/12/2026. Coller ici le résumé de chaque passage.

| Date | Total | Principaux types | Principaux champs |
|---|---|---|---|
| 26/11/2026 | 0 | aucun (ni champs, ni notes, ni contexte, ni anciens builds) | aucun |

**Lecture du premier relevé (26/11) :**
- La période couverte par les journaux actuels n'est pas encore connue. Si le conteneur API a été redéployé récemment, ce zéro ne couvre que quelques jours.
- Les conflits que l'iPad crée lui-même ne passent jamais par le serveur, donc ils n'apparaissent pas ici. C'est le cas de « la fiche locale a changé pendant que le formulaire était ouvert » et de « la référence de la sauvegarde précédente doit être vérifiée ». Seul l'inventaire des appareils (section 3) les montre.
- Les conflits de notes sont bien journalisés (`[note-sync]`) et sont couverts par le relevé : aucun dans la période.

## 3. Inventaire de chaque iPad et de chaque navigateur

À faire sur **chaque** appareil utilisé (iPad de chaque ergothérapeute, Mac, autres postes web), réseau actif, app ouverte.

**Ne pas faire pendant l'inventaire :**
- supprimer ou réinstaller l'app, vider les données du navigateur, se déconnecter ;
- toucher « Abandonner » sur une opération ;
- choisir « version locale » ou « version serveur » dans une fenêtre de conflit. On note d'abord, on résout ensuite ensemble.

**Marche à suivre :**
1. Ouvrir la fenêtre du compte, puis **Sauvegardes en attente**.
2. Noter le nombre affiché et, pour chaque ligne : le type (par exemple `patient · update`), le statut (En attente, Échec, Conflit), l'auteur et l'erreur affichée.
3. Pour chaque ligne en **Conflit** : toucher la ligne pour ouvrir le diagnostic, et faire une capture d'écran. Noter le dossier concerné.
4. Si la liste est vide : noter « 0 » et la date.

| Appareil | Utilisateur | Build | En attente | Échec | Conflit | Dossiers concernés | Date |
|---|---|---|---|---|---|---|---|
| iPad de Coralie | Coralie | ? | 12 au total | 0 vu | 6 | D. J., P. E. (×2), A. B., foyer R. (prénom double « X et Y »), 1 non vu | 26/11/2026 |
| iPad de Christelle | Christelle | ? | 2 | 0 | 0 | 1 document (dossier non identifié) | 26/11/2026 |

**iPad de Coralie, constats du 26/11 :**
- **Les 6 conflits visibles portent tous sur le Logement :** cases « Rez-de-chaussée » et « Premier étage », et « Pièces par niveau ». À chaque fois, l'iPad a la saisie réelle (cases cochées, liste des pièces), et le serveur n'a **rien** : « Non » et « Aucun élément » partout.
- **Cause trouvée dans le code : ce sont de faux conflits.** Le serveur affiche une case jamais remplie comme « Non » (`toBool` de `null` donne `false`, [server/index.mjs:699](../server/index.mjs:699)), et une liste de pièces vide comme 5 niveaux « Aucun élément ». Ces champs sont contrôlés en mode strict (liste `changesCollection`, [server/index.mjs:529](../server/index.mjs:529)). L'iPad envoie comme valeur de départ « non renseigné », le serveur voit « Non » ou une structure vide : les deux ne sont pas égaux, donc conflit. Personne n'a rien saisi sur le web.
- **Conséquence :** à chaque premier remplissage des niveaux ou des pièces d'un logement, il y a conflit, et la saisie n'arrive jamais au serveur tant que personne ne choisit. Les rapports générés côté serveur pour ces dossiers n'ont donc pas les pièces.
- **Correctif à prévoir (au début de l'étape 2) :** traiter « non renseigné », « Non » par défaut et « liste vide » comme une même valeur de départ dans la comparaison.
- **Documents bloqués (aussi sur l'iPad de Christelle, envoi du 14/10) :** une opération `document · upload_file` du **23/10/2026** n'a jamais été tentée (0 tentative), et la mise à jour des informations de ce document attend derrière (147 tentatives). Ce document n'existe que sur cet iPad. Ne rien abandonner, diagnostic à ouvrir.
- **Cause des documents bloqués, trouvée dans le code : blocage en boucle.** Quand un fichier est remplacé (rotation, annotation) alors qu'une mise à jour de ses informations attend déjà, l'app supprime l'ancien envoi et en crée un nouveau, daté de ce moment ([document_repository.dart:1010](../aid_habitat_app/lib/services/document_repository.dart:1010)). Les opérations d'un document partent par date de création ([sync_repository.dart:134](../aid_habitat_app/lib/services/sync_repository.dart:134)). La mise à jour, plus ancienne, part donc la première, voit l'envoi en attente, s'arrête ([nocodb_sync_service.dart:1723](../aid_habitat_app/lib/services/nocodb_sync_service.dart:1723)) et bloque tout le document. L'envoi du fichier n'est jamais tenté. « Relancer » ne débloque rien, et « Résoudre les blocages » ne le détecte pas (« Aucun blocage dans la file locale »). Les fichiers sont intacts sur les iPad, mais absents du serveur. Correctif à prévoir : envoyer le fichier avant la mise à jour de ses informations, quel que soit l'ordre de création.


Un appareil qui affiche « Auteur à confirmer » ou « Autre compte » doit rester tel quel : ses saisies appartiennent peut-être à un autre ergothérapeute.

## 4. Résolution des conflits en cours (après l'inventaire)

Pour chaque conflit relevé, dossier par dossier, avec Renan :
1. Garder la capture du diagnostic (valeur locale et valeur serveur).
2. Décider de la bonne valeur ensemble.
3. Seulement ensuite, faire le choix dans l'app.
4. Contrôler sur le web que le dossier affiche la bonne valeur.

| Dossier | Appareil | Champ(s) | Valeur gardée | Valeur écartée (copie) | Fait le |
|---|---|---|---|---|---|
| | | | | | |

## 5. Condition pour passer à l'étape 1

- Sauvegarde vérifiée et copiée hors serveur.
- Inventaire rempli pour tous les appareils.
- Plus aucun conflit non noté.
- Premier relevé serveur fait (les suivants continuent pendant l'étape 1, qui ne change aucune règle).

## Points relevés en passant (hors synchronisation)

- **NAS, risque de prise de contrôle : corrigé le 26/11.** Le script de la sauvegarde Drive, lancé chaque nuit par root, était modifiable par tous les comptes du NAS. Il est maintenant dans `/volume1/@aidhabitat-scripts/` (root seul, hors partages), copie vérifiée identique. La tâche de 3 h pointe vers cette copie. L'ancien fichier est renommé `backup_gdrive.sh.ancien-non-utilise` et plus rien ne le lance. À vérifier le 27/11 : la sauvegarde Drive de 3 h est bien passée.
- **NAS, journal Drive :** `backup.log` pèse 3 Go et grossit chaque nuit (une ligne par fichier copié). À limiter.
- **NAS, adresse :** le NAS a déjà changé d'adresse (`192.168.31.53`, `192.168.10.125`, maintenant `192.168.10.126`). Lui réserver une adresse fixe dans la box.
- **Base NocoDB :** 91 morceaux de photos sans document rattaché. À examiner à part, sans rien supprimer pendant l'étape 0.

## Corrections des deux défauts trouvés à l'inventaire (26/11)

Commit `b6153ae` sur la branche `claude/sync-faux-conflits-documents`, préparé dans une copie séparée du dépôt (`.claude/worktrees/sync-fixes`) pour ne pas se mélanger avec les modifications en cours d'une autre session. Pas encore fusionné ni déployé.

- **Faux conflits sur le logement (serveur) :** une liste de pièces entièrement vide est maintenant égale à « jamais rempli » ([server/nocodbScalarValues.mjs](../server/nocodbScalarValues.mjs)). Une seule pièce renseignée garde le contrôle strict. Après déploiement de l'API, il suffit de toucher « Réessayer sans remplacer » sur l'iPad : pas besoin de nouvelle version de l'app.
- **Documents bloqués (app iPad) :** pour un même document, l'envoi du fichier passe toujours avant la mise à jour de ses informations ([sync_repository.dart](../aid_habitat_app/lib/services/sync_repository.dart)). La file locale n'est pas réécrite, donc les envois déjà bloqués partiront d'eux-mêmes. Il faut une nouvelle version de l'app iPad.
- **Tests :** 429 sur 429 côté serveur, 930 sur 930 côté app (services), analyse sans remarque. Le nouveau test serveur échoue bien avec l'ancien code.

### Mise à jour : ce qui est réellement à déployer

- **La production ne tourne pas sur `main`.** L'image API active (`agenda-visit-fix-6963aeb…`) correspond au commit `6963aeb` de la branche `fix/agenda-dossier-selection` (23/11). Elle contient 266 commits absents de `main`. Toute correction doit partir de cette version, sinon on retire des corrections en production.
- **Faux conflits du logement : déjà corrigés en production depuis le 14/10** (commit `c48163b`, fonction `isEmptyRoomBreakdown`). Rien à déployer côté serveur. Les conflits de Coralie sont restés en attente d'un choix. « Réessayer sans remplacer » renvoie la saisie, et le serveur doit maintenant l'accepter.
- **Documents bloqués : pas encore corrigé en production.** La correction est appliquée sur la version de production : commit `0b5cce4` sur la branche `claude/sync-fixes-sur-prod` (copie `.claude/worktrees/sync-fixes-prod`). 1 062 tests de services sur 1 062, analyse sans remarque. Il reste à publier une version iPad (dernière connue : 1.0.0+114).
- La branche `claude/sync-faux-conflits-documents` (commit `b6153ae`) part d'une base trop ancienne : **ne pas la déployer**. À supprimer après accord.

### Résolution des conflits de l'iPad de Coralie (26/11)

- Le bouton « Réessayer sans remplacer » n'existe que pour les conflits d'occupants. Pour le logement, la seule voie est « Choisir la version à garder » puis « Valider mes choix ».
- 5 dossiers sur 6 sont résolus en gardant la version de l'iPad (le serveur n'avait aucune valeur réelle) : D. J., P. E. (×2), A. B., et un sixième dossier.
- **foyer R. (prénom double « X et Y ») reste en conflit** après validation. À examiner.

### foyer R. (prénom double « X et Y ») : conflit qui revient (26/11)

- Section « Bénéficiaire », sans aucun champ affiché à choisir. « Valider mes choix » et « Réessayer sans remplacer » font disparaître le conflit, qui revient à la relecture.
- Journaux serveur : 5 refus `SYNC_FIELD_CONFLICT`, tous sur `date_naissance_madame` (relevé `tools/collect-sync-conflicts.sh`).
- Fiche serveur (Id 144, diagnostic `tools/diagnose-occupant-birthdates.sh`, sans afficher de date) : pas de liste d'occupants (`occupants_json` vide), date de Monsieur remplie, date de Madame vide.
- Lecture : l'iPad envoie pour Madame une valeur de départ non vide, alors que le serveur n'a rien. Comme l'écran de l'iPad compare la liste des occupants et non la colonne, il ne montre aucune différence. Cause exacte à confirmer : probablement le découpage du prénom double « X et Y » en deux occupants, sans liste d'occupants côté serveur. À reproduire par un test avant toute correction. Ce cas rejoint l'étape 3 du plan (identifiants stables des occupants).
- Les saisies restent sur l'iPad. Ne pas abandonner l'opération.

**Cause foyer R. trouvée et corrigée (26/11), commit `6d8ad1f` sur `claude/sync-fixes-sur-prod`.** Le serveur n'expose qu'un occupant pour ce foyer importé (« X et Y », date de Monsieur seule, pas de liste d'occupants). Quand l'iPad ajoute la date de Madame, la valeur de départ « un seul occupant » faisait **disparaître** les colonnes du 2ᵉ occupant au lieu de les mettre à vide ([server/index.mjs](../server/index.mjs), `mapBeneficiaryBaselineToFields`). La date de Madame était donc comparée à une valeur de départ inconnue et refusée à chaque essai. Désormais, une liste de départ de moins de deux occupants vaut « vide » pour les trois colonnes qui font apparaître un 2ᵉ occupant. Une date réellement saisie ailleurs entre-temps reste un conflit, sans écriture. Le cas est reproduit dans `server/beneficiarySecondOccupantBaseline.test.mjs`. Résultats : 609 tests serveur sur 609, contrats de synchronisation 12 sur 12, parcours critiques 20 sur 20. **Pas encore déployé.** Après déploiement de l'API, toucher « Réessayer sans remplacer » sur foyer R..

### Déploiement de l'API (26/11, vers 14 h 10)

- Branche `claude/sync-fixes-sur-prod` poussée sur GitHub. Workflow « Build & Deploy API » ([run 45825511035](https://github.com/contact-aid/aidhabitat-manager/actions/runs/45825511035)) : tous les tests rejoués, image publiée `ghcr.io/contact-aid/aidhabitat-api:sync-fixes-6d8ad1fb1e2febb09d63f2d672fa6ef9af4f9d54`.
- Service Easypanel `apps/aidhabitat-api-staging` (l'API de production malgré son nom) pointé sur cette image, puis redéployé avec la CLI `ep`.
- Contrôle : `https://api.aidhabitat.fr/api/health` répond `ready` avec `buildSha` `6d8ad1f…`, 20 secondes après le déploiement. `check-live-stack` : `live` et `ready` OK. Les 404 sur `/` et `/openapi.json` sont voulus pour une API sans surface publique. `check-data-sync-stability` ne peut pas tourner depuis le Mac (identifiants NocoDB absents en local) : ce n'est pas lié au déploiement.
- **Retour arrière si besoin :**
  ```bash
  ep app update-source-image apps/aidhabitat-api-staging --image ghcr.io/contact-aid/aidhabitat-api:agenda-visit-fix-6963aeb84a26d755f5b71663eece3c1df1dfcd4c --yes
  ep app deploy apps/aidhabitat-api-staging --yes
  ```
- La production tourne désormais sur `6d8ad1f` = `6963aeb` (ancienne production) + correction documents (app iPad, sans effet sur l'API) + correction foyer R. (serveur). Tout nouveau correctif doit partir de `claude/sync-fixes-sur-prod`.

- **Vérifié sur l'iPad de Coralie après déploiement : foyer R. est passé** avec « Réessayer sans remplacer » et ne réapparaît plus. Coralie n'a plus aucun conflit. Restent sur son iPad : les documents bloqués, qui attendent la nouvelle version de l'app.

### Correction d'une erreur d'analyse (26/11)

La copie locale de `main` était en retard de plusieurs semaines. Comparée au vrai `origin/main` (24/11), la production `6963aeb` y est **entièrement incluse**, et `origin/main` a 15 commits de plus (build iPad 115 : plans, scan, qualité d'image). La phrase « la production ne tourne pas sur `main` » plus haut est donc fausse. Le déploiement API du jour reste correct (version de production + 2 correctifs, rien retiré). Le build iPad doit partir de `origin/main`, avec le numéro **116**.

### Version iPad 1.0.0+116 (26/11)

- Branche `claude/ipad-116-sync-fixes` = `origin/main` (contient la 115) + correction documents + correction foyer R. + numéro 116. Tests : 615 serveur, 12 contrats, 20 parcours critiques, 1 414 app. Analyse : une seule remarque, déjà présente dans `main`.
- Archive construite et copiée dans `~/Downloads/AppErgo-TestFlight-1.0.0-116/` (archive Xcode, manifeste, symboles à conserver pour lire les rapports de plantage). Version 1.0.0, build 116, `com.aidhabitat.manager`.
- L'export automatique de l'IPA a échoué pour deux raisons extérieures au code : un **nouvel accord de licence Apple** est à accepter sur le compte développeur, et il n'y a pas de certificat de distribution local (la signature gérée par Xcode suffit, comme pour la 47).
- Reste à faire par Renan : accepter l'accord sur developer.apple.com, puis Xcode, Organizer, Distribute App, TestFlight.
- **Envoyée à App Store Connect le 26/11 à 14 h 25** (accord de licence accepté par Renan, export signé par Xcode avec la signature gérée par Apple, upload terminé). À faire : attendre le traitement Apple, activer le build 116 pour les testeurs, installer par-dessus sur chaque iPad via TestFlight (sans supprimer l'app), puis vérifier que les lignes `document · upload_file` disparaissent chez Coralie et Christelle.
- **Vérifié le 26/11 après installation de la 116 sur l'iPad de Coralie :** file locale vide (0 sauvegarde en attente). Côté serveur (`tools/check-documents-on-server.sh`), le document `doc_1792760666569820` est mis à jour le 26/11 à 13 h 31 UTC, avec 381 morceaux de fichier : la version bloquée depuis le 23/10 est arrivée. Le document de Christelle (`doc_1791986649318776`) est encore dans sa version du 14/10 sur le serveur : il attend la 116 sur son iPad.
- **Vérifié le 26/11 après installation de la 116 sur l'iPad de Christelle :** file locale vide (0 sauvegarde en attente). Côté serveur, le document `doc_1791986649318776` est mis à jour le 26/11 à 13 h 41 UTC (190 morceaux, même nombre qu'avant, cohérent avec une rotation). **Les deux documents bloqués sont réglés.**

### Reste à faire après le 26/11

- **Fusionner `claude/ipad-116-sync-fixes` dans `main`** : [pull request #133](https://github.com/contact-aid/aidhabitat-manager/pull/133), ouverte le 26/11. Sinon, le prochain build iPad partirait de `main` sans les deux correctifs et avec un numéro déjà utilisé.
- Redéployer l'API depuis `main` après la fusion : elle ajoutera le journal durable des refus (`syncRejectionLog`), utile pour la mesure de l'étape 0.
- Vérifier le 27/11 au matin : sauvegarde NocoDB de 3 h 30 (`SAUVEGARDE OK`), récupération du NAS à 5 h, sauvegarde Drive de 3 h passée par le nouveau chemin.
- Inventaire des autres appareils (autres iPad, navigateurs web).
- Supprimer la branche `claude/sync-faux-conflits-documents` (base périmée) et les copies de travail `.claude/worktrees/` quand tout est fusionné.
- Commit final du plan, de la fiche et des outils de sauvegarde.

## Étape 1 : archive des valeurs écrasées (commencée le 26/11)

Commit `e6bdfbe` sur la branche `claude/sync-archive-etape1` (partie de `claude/ipad-116-sync-fixes`, donc de la PR #133). Copie de travail : `.claude/worktrees/sync-archive`. **Non poussé, non déployé.**

- **Fait :** avant qu'un envoi remplace une valeur que l'appareil n'avait pas vue, le serveur en garde une copie dans la table NocoDB `sync_archive` (champ, ancienne et nouvelle valeur, table, fiche, dossier, identifiant d'envoi, auteur). Couvre les champs simples et les sections du contexte de vie. Les notes restent strictes ; les préconisations sont traitées par l'autre session. Si l'archive est impossible, l'écriture est refusée (503, réessai automatique) et rien n'est écrasé.
- **Interrupteur :** `AIDHABITAT_SYNC_ARCHIVE=1`. Éteint par défaut : déployer le code ne change rien tant qu'il n'est pas allumé.
- **Table :** `tools/create-sync-archive-table.mjs` (lecture seule sans `--apply`, ne modifie jamais une table existante), lancé sur le serveur par `tools/run-sync-archive-setup-on-server.sh`.
- **Tests :** 8 tests unitaires de l'archive, 1 test de bout en bout sur la vraie route (archive impossible = refus et aucune écriture), 1 test du script de création. 624 tests serveur sur 624, contrats 12 sur 12, parcours critiques 20 sur 20.
- **Écran admin (commit `926e44b`) :** « Valeurs archivées » dans la fenêtre du compte, visible des seuls administrateurs. Chaque entrée montre le bénéficiaire, la fiche, le champ, la valeur remplacée et celle qui l'a remplacée, qui et quand. « Restaurer cette valeur » demande confirmation. Côté serveur, la restauration archive d'abord la valeur qu'elle remplace (elle est donc réversible), puis écrit avec la condition de révision : si la fiche change entre-temps, rien n'est écrit. Routes réservées aux administrateurs (vérifié : 401 sans connexion, 403 pour un compte non administrateur). Tests : 629 serveur, 12 contrats, 20 parcours critiques, 1 419 app.
- **Reste dans l'étape 1 :** envoi au serveur des historiques de conflits déjà stockés sur les iPad (facultatif). L'écran arrivera dans l'app avec la prochaine version iPad et la prochaine publication web.
- **Ordre de mise en service :** (1) déployer l'API avec l'interrupteur éteint, (2) créer la table et vérifier, (3) allumer l'interrupteur, (4) vérifier qu'une écriture normale passe et qu'un écrasement produit une ligne d'archive.

### Mise en service de l'étape 1 (26/11)

- API déployée depuis `claude/sync-archive-etape1` (commit `926e44b`, image `sync-archive-926e44b…`), archive **éteinte** : `/api/health` prêt sur ce commit, route admin refusée sans connexion (401).
- Table NocoDB `sync_archive` créée et vérifiée (id `msislm6oxaedggl`, 14 colonnes).
- Retour arrière API : `ep app update-source-image apps/aidhabitat-api-staging --image ghcr.io/contact-aid/aidhabitat-api:sync-fixes-6d8ad1fb1e2febb09d63f2d672fa6ef9af4f9d54 --yes` puis `ep app deploy apps/aidhabitat-api-staging --yes`.
- Archive **allumée** le 26/11 : `AIDHABITAT_SYNC_ARCHIVE=1` ajouté par Renan dans Easypanel, API redéployée. Conteneur démarré à 14 h 41 UTC, variable présente, `AIDHABITAT_CONDITIONAL_SYNC=1` toujours présent. Pour éteindre : retirer la ligne et redéployer.
- App web publiée en **1.0.0+116** (image `aidhabitat-web:sync-archive-926e44b…`), avec l'écran « Valeurs archivées ». Retour arrière web : image `aidhabitat-web:release115-plan-quality-007edb5dcf9b61fa31f13ebb07b1ccf2dd6e200b`.

## Préconisations : fusion une par une (03/12/2026)

Branche `claude/sync-base-consolidee`, demande de fusion #137. **Non déployé.**

- **Constat :** la règle « la vraie heure gagne » écrite le 26/11 comparait les listes entières et ne tenait pas. Après un refus, l'app se recalait sur la version du serveur et renvoyait sa liste : une saisie iPad de 10 h écrasait une saisie web de 11 h, sans archive.
- **Nouvelle règle (serveur) :** quand deux appareils ont modifié la liste d'un même dossier, le serveur fusionne préconisation par préconisation. Un ajout d'un côté et une correction de l'autre sont gardés tous les deux. Si la même préconisation a changé des deux côtés, la saisie la plus récente reste et l'autre part dans `sync_archive`. Une suppression ne s'applique que si personne n'a modifié la préconisation entre-temps. Si l'archive est impossible, rien n'est écrit (503, réessai automatique).
- **Point de départ de chaque appareil :** le serveur garde l'empreinte des 12 dernières versions de chaque liste (identifiants et hachages, aucun contenu) dans `visit-recommendations-history/` du dossier de données. Version de départ inconnue : la fusion ne supprime jamais rien.
- **App :** elle annonce `merge: true` et applique la liste fusionnée renvoyée, sans toucher à ce qui a été saisi pendant l'envoi.
- **Anciennes versions de l'app (jusqu'à la 117) :** comportement inchangé, la liste qui arrive remplace l'autre. Nouveauté : ce qu'elle écrase sans l'avoir vu est archivé.
- **Interrupteur :** `AIDHABITAT_RECOMMENDATIONS_MERGE=1`. Éteint par défaut : déployer le code ne change que l'archive.
- **Ordre de mise en service :** (1) API avec l'interrupteur éteint, (2) nouvelle version iPad et web, (3) allumer l'interrupteur, (4) rejouer sur le staging : ajout hors ligne sur l'iPad pendant une correction sur le web.
- **Tests :** 640 serveur sur 640 (11 nouveaux scénarios de fusion), contrats 12, parcours critiques 20 sur 20, 1 076 tests de services de l'app. Pas encore essayé sur un vrai iPad ni sur le staging.
- **Limites connues :** l'écran « Valeurs archivées » affiche ces entrées mais ne sait pas encore les restaurer d'un clic. L'heure d'une préconisation est celle de l'appareil, plafonnée à l'heure du serveur.

### Essai sur le staging (04/12/2026)

- API du staging (`aidhabitat-api-staging2`) sur l'image `reco-merge-903f697…`, `AIDHABITAT_RECOMMENDATIONS_MERGE=1` et archive allumés. Production inchangée.
- App de test sur un iPad simulé, branchée sur le staging. Dossier utilisé : « TEST-MPAERGO Denis » (`crm:48`), auquel on a donné une date de visite (01/12) et le statut « En cours » pour qu'il apparaisse dans l'app. Le « web » est joué par un script qui écrit une nouvelle version de la liste dans la base de staging.
- Résultat, deux fois de suite : le web corrige la note de la préconisation 1 pendant que l'iPad, resté sur l'ancienne version, en ajoute une autre. Le serveur garde la correction du web et l'ajout de l'iPad ; rien dans l'archive, puisque rien n'est perdu.
- **Défaut trouvé pendant l'essai :** après la fusion, l'écran des préconisations gardait en mémoire la liste qu'il avait envoyée. Une saisie faite ensuite depuis cet écran aurait remis l'ancienne note. Corrigé : l'écran se recharge dès que le serveur renvoie une liste fusionnée, et tant qu'il ne l'a pas fait, chaque enregistrement est recalé sur cette liste. Vérifié sur le simulateur : la correction du web apparaît sans quitter l'écran.
- Non essayé : la même préconisation modifiée des deux côtés (passage par l'archive) sur le staging, le vrai mode avion sur un iPad, et un second appareil réel à la place du script.
- Le mot de passe Admin du staging a été remplacé le 04/12 (voir `tmp/staging-credentials.txt`, non versionné).

### Essai en vrai mode avion (04/12/2026, iPad pro de Renan, staging)

App de test (branche `claude/sync-base-consolidee`, build release pointé sur le
staging) installée sur un iPad vierge.

- iPad en mode avion : ajout d'une préconisation (« Barre d'appui coudée ») et
  modification de la note de la préconisation 2.
- Pendant la coupure : correction « web » de la note de la préconisation 1
  (script, révision `906a753b…`).
- Retour du Wi-Fi : le serveur finit à la révision `2367e9d4…` avec les quatre
  préconisations, la note iPad, et les trois corrections web. `sync_archive` : 0
  ligne (rien de perdu). L'écran de l'iPad affiche la correction web sans avoir
  été quitté.

Reste non joué sur le staging : la même préconisation modifiée des deux côtés
(passage par l'archive).

### Même préconisation des deux côtés : défaut d'heure trouvé (04/12/2026)

Essai sur l'iPad réel : note de la préconisation 1 modifiée en mode avion
(≈ 11:20:40 UTC), puis modifiée « sur le web » (11:21:10 UTC). Attendu : le web
gagne (plus récent). Obtenu : l'iPad a gagné ; la version web a bien été rangée
dans `sync_archive` (1 ligne, raison `older_server_edit`), donc rien de perdu,
mais le gagnant était le mauvais.

Cause : l'écran écrivait l'heure de modification en heure locale sans fuseau
(`2026-12-04T12:20:40`), que le serveur lisait comme du temps universel : un
iPad en France paraissait 1 h (hiver) ou 2 h (été) plus récent qu'en réalité et
gagnait toute comparaison contre une modification web de la dernière heure.

Correctif (app seulement) : l'écran écrit l'heure en temps universel, et l'envoi
convertit les heures locales déjà enregistrées. À rejouer sur le staging.

### Règle précisée par Renan : les textes libres ne disparaissent jamais (04/12/2026)

- Champs courts d'une préconisation (titre, fiche wiki) : la vraie heure gagne,
  l'autre version est archivée.
- Note : fusion du texte (`mergeVisitRecommendationNotes`). Ajouts à des endroits
  différents : les deux sont gardés. Ajouts au même endroit : gardés l'un après
  l'autre, dans l'ordre des modifications. Même passage réécrit des deux côtés :
  la note garde la version la plus récente, puis l'autre sous une ligne
  « — Autre version, modifiée le JJ/MM/AAAA à HH:MM — ».
- La version la plus ancienne reste archivée dans `sync_archive` (raisons
  `note_combined`, `note_kept_both_versions`) par sécurité.
- L'historique des révisions garde désormais aussi le texte des notes des 12
  dernières révisions (fichier serveur), pour connaître le texte de départ.

Staging : image `reco-merge-e17c6fbd…` déployée sur `aidhabitat-api-staging2`.
Production inchangée (`926e44b`). À rejouer sur l'iPad réel.

### Liste vide sur l'iPad : trois préconisations retirées à tort (04/12/2026)

Après réinstallation de l'app de test, l'écran des préconisations de l'iPad
était vide (cause non établie : données locales vidées par la réinstallation,
ou liste non rechargée). Renan a ajouté une préconisation en mode avion ; au
retour du réseau l'iPad a publié une liste d'un seul élément, et le serveur a
traité les trois autres comme supprimées (archivées, raison `removed`). La
quatrième a survécu parce qu'elle venait d'être modifiée côté web ; la fusion
du texte de sa note a fonctionné.

Correctif : une préconisation n'est retirée du serveur que si l'utilisateur
l'a supprimée à la main. L'app envoie `removedIds` ; le serveur garde toute
préconisation simplement absente de la liste reçue, y compris quand la
révision correspond. Les anciennes versions (≤ 117) gardent leur comportement.

Staging : image `reco-merge-8a001f51…`, les trois préconisations remises depuis
l'archive (révision `20554843…`). Production inchangée (`926e44b`).

Reste à établir : pourquoi l'écran était vide après la réinstallation.

### Suppression annulée en silence par un écran périmé (04/12/2026)

Constat sur l'iPad réel : une préconisation supprimée à la main disparaissait de
l'écran mais restait sur le serveur, sans bandeau d'erreur ; au redémarrage de
l'app elle réapparaissait. Cause : après une fusion, le rechargement de l'écran
pouvait être annulé par une saisie en cours ; l'écran gardait son ancienne
liste, et chaque enregistrement, recalé sur la réponse fusionnée, remettait la
préconisation supprimée : enregistrement identique, donc rien n'était publié.

Correctif (app) : le recalage respecte les suppressions faites à la main, et le
rechargement annulé est relancé après l'enregistrement. Serveur : une ligne de
journal par publication (identifiants et nombres, pas de texte).

Vérifié sur l'iPad réel, en ligne : suppression du doublon → 4 préconisations
sur le serveur (révision `eddc04bf…`), doublon archivé (raison `removed`).
Reste à rejouer : la séquence complète en mode avion (note modifiée + suppression
+ modification web de la même note).

### Séquence complète en mode avion réussie (04/12/2026, iPad réel, staging)

iPad en mode avion (aucun envoi reçu par le serveur pendant la coupure) : note de
« Abattant automatique » complétée (« essaie 4 »), « Barre d'appui coudée »
supprimée à la main. Pendant la coupure : même note modifiée côté web (13:47:00).
Retour du Wi-Fi (13:49:15) : révision `5a2c77d4…`, trois préconisations ; la note
contient « essaie 4 » et la mention web ; la préconisation supprimée est archivée
(`removed`), l'ancienne version de la note aussi (`note_combined`).

Points encore ouverts :
- écran vide constaté une fois après une réinstallation (non reproduit) ;
- lors d'un essai précédent, une suppression faite hors ligne n'était pas dans
  l'envoi (non expliqué ; non reproduit depuis le correctif) ;
- la ligne de journal `[visit-recommendations] publish` n'apparaît pas dans les
  journaux du conteneur de staging ;
- les versions ≤ 117 gardent l'ancien comportement (remplacement de la liste).

### Relecture du serveur et dernier essai (04/12/2026)

Relecture de `server/visitRecommendationsPublication.mjs` : neuf constats.
Corrigés (commit `cd0cd6f2`) : un envoi relancé après fusion est de nouveau
signalé comme fusionné ; un appareil qui fusionne ne supprime jamais par
omission, même interrupteur de fusion éteint ; libellé de date indépendant de la
version de Node ; détails de bibliothèque tenus à jour.

Restent ouverts : versions ≤ 117 (remplacement de liste, propagé aux nouvelles
versions) ; suppression ignorée si la révision de départ n'est plus connue
(> 12 publications) ; texte des notes en clair dans les fichiers d'historique ;
lignes d'archive en double possibles ; identifiant d'écriture réutilisé accepté.

Essai iPad réel sur l'image `reco-merge-cd0cd6f2…` : mode avion, note complétée
(« essaie 5 ») + préconisation ajoutée, même note modifiée côté web (14:00:35).
Retour du Wi-Fi (14:01:16) : révision `2e13854d…`, quatre préconisations, note
contenant les deux textes. La ligne de journal de publication apparaît bien.

Signalement production (Coralie, build 117, dossier LEDEVIN, matin du 04/12) : à
la génération du rapport, une préconisation retirée et une partie du texte de la
précédente perdue. Non analysé : lecture des données de production non autorisée
dans cette session.

### HELLIN : conflit « Bénéficiaire » sans champ à choisir, qui revient (04/12)

- Signalé par Renan : depuis la veille de la visite, « Informations à vérifier » sur HELLIN, « 3 information(s) sans conflit », aucun champ proposé, et « Valider mes choix » ne le fait pas partir.
- Journaux de production (lecture seule, accord de Renan) : 9 refus le 30/11 entre 11:11 et 11:21 UTC, tous sur `date_naissance_madame` (1 `SYNC_REMOTE_VALUES_REQUIRE_REVIEW`, puis 8 `SYNC_FIELD_CONFLICT`). Les journaux ne nomment pas le dossier.
- Fiche de production (Id 155, lecture seule, sans afficher de date) : `occupants_json` contient 1 occupant, mais la colonne `date_naissance_madame` est remplie, avec la même date que `date_naissance_monsieur`. Les colonnes prénom et nom du 2ᵉ occupant sont vides.
- Cause : dès qu'une liste d'occupants est enregistrée, l'app ne reçoit que la liste. La colonne « Madame » est donc invisible sur tous les appareils. Quand l'ergo ajoute un 2ᵉ occupant, le serveur compare son envoi à cette date cachée et refuse : d'abord « saisie annulée localement » (2ᵉ occupant sans date), puis « conflit » (2ᵉ occupant avec date). L'écran de comparaison, qui travaille sur la liste, ne voit aucune différence. Le correctif du 26/11 (foyer R.) supposait qu'une liste de moins de deux occupants prouve des colonnes vides ; c'est faux ici.
- Origine de la date cachée : non vérifiée pour cette fiche. L'ancien import Airtable écrivait la date dans la colonne « Madame » quand la civilité était « Madame » ([server/airtableAdaptation.mjs](../server/airtableAdaptation.mjs)). Nombre d'autres fiches dans ce cas : non compté.
- Correctif (commit `49dcf4f2`, branche `claude/sync-base-consolidee`) : quand une liste est enregistrée, les trois colonnes du 2ᵉ occupant (`prenom_occupant_2`, `nom_occupant_2`, `date_naissance_madame`) sont comparées telles que la liste les montre. La fiche enregistrée n'est pas modifiée par la comparaison. Test `server/beneficiaryHiddenSecondOccupantDate.test.mjs` : il échouait avant avec les deux mêmes refus qu'en production. 617 tests serveur sur 617.
- Limite : quand une vraie date est saisie pour le 2ᵉ occupant, elle remplace la date cachée sans copie dans l'archive (personne ne pouvait la voir). Un 2ᵉ occupant ajouté sans date laisse la date cachée en place.
- **Pas en production.** Après déploiement de l'API en production, toucher « Réessayer sans remplacer » sur HELLIN. Ne pas abandonner l'opération en attendant.

### Déploiement du correctif HELLIN en production (04/12, vers 17 h)

- Accord de Renan le 04/12 (« Va y fait tout ce que tu dois faire », en réponse à la question « je prépare ce correctif seul pour la production ? »).
- Branche `claude/prod-occupant-cache` = version en ligne `926e44b` + le seul commit du correctif (`df46a1ce`, report de `49dcf4f2`). La fusion des préconisations n'y est pas. 600 tests serveur sur 600.
- Image `ghcr.io/contact-aid/aidhabitat-api:occupant-cache-df46a1ce3e8842c0d6effd4a723c1c580e7ed5c2` ([run 47369275995](https://github.com/contact-aid/aidhabitat-manager/actions/runs/47369275995)), déployée sur `apps/aidhabitat-api-staging` (la production).
- Contrôle : `https://api.aidhabitat.fr/api/health` répond `ready` avec `buildSha` `df46a1ce…` ; conteneur sur la base `pskgbjythubfzv9` ; aucune erreur dans les journaux des 3 premières minutes.
- Sauvegarde avant déploiement : `aidhabitat-2026-12-04_15-54-23-111.json.gz` (1,6 Go, vérifiée, 102 bénéficiaires, 104 dossiers), dans `/srv/nocodb-backups`.
- **Retour arrière :**
  ```bash
  ep app update-source-image apps/aidhabitat-api-staging --image ghcr.io/contact-aid/aidhabitat-api:sync-archive-926e44bc6e7e514ce65de5ee9ec99b522b11729e --yes
  ep app deploy apps/aidhabitat-api-staging --yes
  ```
- Reste à faire par Renan : toucher « Réessayer sans remplacer » sur HELLIN. Non vérifié sur son appareil au moment d'écrire.
- Tout nouveau correctif de production doit partir de `claude/prod-occupant-cache`.

### Sauvegarde de nuit : le staging sauvegardé à la place de la production (04/12)

- Constat : la sauvegarde du 04/12 à 02:30 pèse 8 Mo au lieu de 1,5 Go. Son journal indique la base `pxbqakyll77f2ly` (staging), 1 bénéficiaire.
- Cause : `run-nocodb-backup-on-server.sh` prenait le premier conteneur dont le nom contient `aidhabitat-api`. Depuis la création de `aidhabitat-api-staging2`, c'est le staging qui sort en premier.
- Conséquence : une seule nuit touchée (04/12). La sauvegarde de production du 03/12 est toujours sur le serveur. Avec la rotation à 2 fichiers, deux nuits de plus auraient suffi pour ne plus avoir aucune sauvegarde de production sur le serveur.
- Correction (04/12) : le script choisit le conteneur dont `NOCODB_BASE_ID` vaut `pskgbjythubfzv9` et s'arrête s'il n'y en a aucun ou plusieurs. Ancien script gardé sur le serveur : `/root/aidhabitat-tools/run-nocodb-backup-on-server.sh.avant-2026-12-04`. Sauvegarde manuelle relancée et vérifiée (voir ci-dessus).
- À contrôler : la sauvegarde de la nuit du 04 au 05/12 doit de nouveau peser environ 1,6 Go ; et la copie du NAS du 04/12 est celle du staging.
- Les scripts `tools/collect-sync-conflicts.sh` et `tools/diagnose-occupant-birthdates.sh` ont le même défaut (premier conteneur trouvé) : préciser le conteneur à la main en attendant.

### Deux protections ajoutées à la fusion des préconisations (04/12, soir)

Origine : l'enquête LEDEVIN sur la 117 a montré qu'un écran web resté sur une ancienne liste la réenregistre à la première retouche, en se présentant comme « à jour ». La cause complète du cas de Coralie n'est pas démontrée (voir `repro-ledevin-117/COMPTE-RENDU.md` dans le dossier de notes partagé) ; ces deux protections ferment le mécanisme reproduit, pas forcément son cas.

- **Serveur ([server/visitRecommendationsPublication.mjs](../server/visitRecommendationsPublication.mjs)) :** l'historique garde, pour chaque préconisation, les empreintes de ses 60 derniers états (sans texte). Un envoi dont une préconisation est identique à un état antérieur, sans heure de modification plus récente que celle du serveur, est une copie d'écran en retard : la version du serveur est gardée, la copie part dans l'archive (`stale_device_copy`), et l'appareil reçoit la liste à appliquer. Revenir volontairement à un ancien texte reste possible (l'heure de modification est alors plus récente). Limite : au-delà de 60 états d'une même préconisation, une très vieille copie n'est plus reconnue.
- **App ([dossier_repository.dart](../aid_habitat_app/lib/services/dossier_repository.dart), `mergeRemoteVisitRecommendationsPayload`) :** dès que la liste du serveur est enregistrée sur l'appareil et qu'elle diffère, l'écran ouvert est prévenu et se recharge, sans attendre le rechargement de tous les dossiers.
- Tests : 3 nouveaux tests serveur, 1 test de service, 1 test d'écran. 620 tests serveur sur 620, 1 276 tests app (services et écrans) sur 1 276.
- État : serveur déployé sur le **staging** seulement. La partie app demande un nouveau build (l'iPad de test de Renan est encore sur `9b012954`). Rien de cela n'est en production.
- Le chemin « fiche de Bibliothèque tout juste créée » trouvé par l'enquête n'est pas traité ni testé sur cette branche.

### Fiche de Bibliothèque tout juste créée, et relecture du code de l'app (04/12, soir)

- **Chemin « fiche tout juste créée » : reproduit sur cette branche, puis corrigé.** Le test de l'enquête, repris dans `aid_habitat_app/test/services/recommendation_fresh_library_card_test.dart`, échouait ici aussi (8 préconisations envoyées au lieu de 9). Correction dans `saveVisitRecommendationsInTransaction` : quand l'écran renvoie une préconisation avec l'identifiant provisoire d'une fiche qui n'existe plus, alors que la liste enregistrée porte déjà l'identifiant définitif, l'identifiant définitif est gardé.
- **Relecture du code de l'app de la fusion** (418 lignes modifiées depuis la version en production, 7 fichiers) :
  - Corrigé : les heures de modification des préconisations utilisaient l'horloge de l'appareil, alors que l'heure de la liste utilisait l'horloge corrigée sur le serveur (`ServerClock`). Un iPad dont l'horloge retarde perdait à tort une comparaison. Les trois endroits de `recommendations_tab.dart` utilisent maintenant l'heure corrigée. Limite : après un redémarrage de l'app hors ligne, la correction repart de zéro jusqu'à la première réponse du serveur.
  - Noté, non corrigé : si le serveur fusionne deux fois de suite avant que l'écran se recharge, seule la dernière réponse sert à recaler la sauvegarde suivante ; une préconisation ajoutée ailleurs peut disparaître de la liste locale jusqu'à la réponse suivante du serveur, qui la remet (le serveur ne la supprime pas). À reproduire par un test avant de décider.
  - Rien d'autre relevé dans `visit_recommendations_publication.dart`, `sync_repository.dart`, `nocodb_sync_service.dart`, `nocodb_api_client.dart`, `server_clock.dart`.
- Tests : 1 277 tests app (services et écrans) sur 1 277 ; serveur inchangé depuis `277dec04`.
- État : changements d'app seulement, donc rien à déployer côté serveur. L'iPad de test de Renan est toujours sur le build `9b012954`. Rien en production.
- Le script `tools/run-nocodb-backup-on-server.sh` corrigé (choix du conteneur par base) est enregistré dans ce commit.

## 04/12 soir — essais réels iPad (staging) : deux défauts trouvés et corrigés

Essais en mode avion sur l'iPad de Renan contre le staging, avec une
modification « web » simulée pendant le hors-ligne.

- **Défaut serveur (prouvé, reproduit, corrigé — commit `6d97b188`)** : quand
  une publication arrivait sur la bonne révision avec une suppression à la main
  et rien de changé ailleurs, la liste enregistrée gardait les dates du serveur
  mais l'empreinte (`request_hash`) de la demande. Si les dates étaient écrites
  différemment (anciennes versions de l'app : dates sans fuseau), l'empreinte ne
  correspondait plus à la ligne, que le serveur refusait ensuite de lire
  (503 `VISIT_RECOMMENDATIONS_SNAPSHOT_CORRUPT`) en lecture comme en écriture,
  jusqu'à la prochaine réécriture de la ligne. Vu dans le journal de l'iPad
  (`update failed (503)` en boucle) et vérifié sur la ligne de test (deux
  empreintes différentes). Non présent en production (code de la fusion).
- **Défaut app (lu dans le code, testé, corrigé — même commit)** : « garder ma
  version » après un refus du serveur reconstruisait la publication sans les
  suppressions faites à la main ; le serveur rendait alors la préconisation
  supprimée.
- **Non expliqué avec certitude** : un essai où la préconisation supprimée hors
  ligne est revenue sans aucune trace côté serveur. Le même enchaînement rejoué
  après les deux corrections passe (suppression appliquée, note web conservée).
- Une ligne déjà illisible n'est pas réparée par la correction : il faut la
  réécrire. Aucune n'existe en production.
- Pour lire le journal d'une app iPad en version finale : `idevicesyslog` fourni
  avec Flutter (`bin/cache/artifacts/libimobiledevice`), copié avec ses
  bibliothèques dans un dossier et lancé avec `DYLD_LIBRARY_PATH`.

# Photos et documents de l'app dans le Google Drive du dossier

## Ce qui change

Avant : chaque photo et document de l'app est stocké en base64 dans NocoDB
(`mobile_documents.contenu_base64` et `mobile_document_chunks`), ce qui fait
grossir la base du serveur.

Après, en deux phases :

1. **Phase parallèle (par défaut)** : quelques secondes après l'enregistrement,
   l'API copie le fichier dans le dossier Drive du client. La copie NocoDB est
   gardée et l'app continue de la lire, comme aujourd'hui. On vérifie que tout
   arrive bien dans Drive.
2. **Bascule** (`DRIVE_PURGE_SERVER_COPY=true`, plus tard, sur décision) : la
   copie NocoDB est effacée une fois le fichier revérifié dans Drive. L'app lit
   alors le fichier dans Drive via l'API, sans changement visible.

La ligne `mobile_documents` reste toujours (titre, tags, dossier) et garde le
lien Drive (`drive_file_id`, `drive_url`).

## Où vont les fichiers

Le dossier Drive est lu dans Airtable (lecture seule), sur la fiche Client
liée au dossier (`airtable:<recDossier>` → « No Client ») :

| Type | Champ Airtable (fiche Client) | Repli |
|---|---|---|
| Photos (image/*) | `URL 4 - Photos` | `URL Drive` |
| Rapport de visite généré (tag « Rapport ») | `URL 2 - Diag et PFs` | `URL Drive` |
| Documents scannés sur place et autres fichiers | `URL 1 - Documents` | `URL Drive` |

Le rapport reste visible dans l'écran Documents de l'app ; la prévisualisation
passe toujours par le lien de l'API (`publicUrl`), qui lit le fichier dans
Drive. Le lien Drive est aussi renvoyé (`driveUrl`).

Pas de dossier Drive sur la fiche, dossier créé dans l'app sans lien Airtable,
ou mandat (`doc_mandat_*`) : le fichier reste dans NocoDB, comme avant.

## Règles de sûreté

- L'enregistrement par l'ergo ne dépend jamais de Google : l'envoi Drive se fait après coup, en tâche de fond.
- En phase parallèle, rien n'est jamais effacé du serveur.
- À la bascule, la copie NocoDB n'est effacée qu'après vérification dans Drive (même MD5, même taille, fichier non supprimé).
- Si le document a été modifié ou remplacé pendant l'envoi, rien n'est effacé.
- Un document remplacé (nouveau rapport, photo annotée) efface son ancien lien Drive et repart dans Drive.
- Supprimer un document dans l'app ne supprime pas le fichier dans Drive.
- Reprise : un fichier déjà envoyé (propriété `aidhabitatDocumentId`) n'est pas renvoyé en double.

## Mise en route

1. Accès Google (au choix), en variables d'environnement de l'API :
   - compte de service : `GOOGLE_DRIVE_SERVICE_ACCOUNT_JSON` (JSON de la clé, brut ou base64), ajouté en Éditeur sur le Drive des clients ;
     option `GOOGLE_DRIVE_IMPERSONATE=<adresse>` si délégation Workspace ;
   - ou OAuth : `GOOGLE_DRIVE_CLIENT_ID`, `GOOGLE_DRIVE_CLIENT_SECRET`, `GOOGLE_DRIVE_REFRESH_TOKEN` (scope `drive`).
2. `AIRTABLE_TOKEN` (déjà présent) doit pouvoir lire les tables Dossiers et Clients.
3. Colonnes NocoDB : `npm run nocodb:bootstrap-mobile-schema` ajoute `drive_file_id`, `drive_url`, `drive_md5`, `drive_synced_at` à `mobile_documents`.
4. Activer la copie automatique : `DRIVE_OFFLOAD_ENABLED=true` (phase parallèle).
5. Rattrapage des anciens fichiers : `DRIVE_BACKFILL_ENABLED=true` puis redéployer. Une minute après le
   démarrage, l'API copie en tâche de fond tous les documents pas encore dans Drive (rien n'est effacé).
   Un fichier strictement identique (même MD5) déjà présent dans le dossier Drive est relié au lieu
   d'être renvoyé. État : `GET /api/admin/drive/status` (admin).
6. Plus tard, bascule : `DRIVE_PURGE_SERVER_COPY=true` puis `npm run drive:offload -- --purge`.

Sans ces réglages, rien ne change : tout reste dans NocoDB.

## Ménage des anciens fichiers

```
npm run drive:offload                                # simulation, ne modifie rien
npm run drive:offload -- --apply --limit 20          # copie 20 anciens documents, serveur intact
npm run drive:offload -- --purge                     # simulation de la bascule
npm run drive:offload -- --apply --purge --limit 20  # bascule : libère 20 documents du serveur
```

Un rapport JSON est écrit dans `tmp/`. Commencer par une simulation, puis un
petit lot, vérifier dans Drive, puis élargir.

## Onglet Photos : « Depuis le Drive »

- Le « + » d'une section propose : Prendre une photo, Photothèque de l'appareil,
  Depuis le Drive (grisé hors connexion).
- « Depuis le Drive » liste les images du dossier « 4 - Photos » du client
  (`GET /api/drive-photos/:patientId`), avec vignettes
  (`…/:fileId/thumbnail`). L'ergo touche les photos dans l'ordre voulu :
  numéro 1 sur la première, retoucher retire et renumérote. « Ajouter (n) »
  télécharge chaque photo en JPEG réduit à 2048 px (`…/:fileId/content`, les
  HEIC passent par la vignette Google) et l'importe comme une photo prise sur
  place, à la suite de la section, dans cet ordre. L'ordre se change ensuite
  par glisser-déposer et reste mémorisé comme pour les autres photos.
- Bouton « Ouvrir dans le Drive » dans le sélecteur : ouvre le dossier
  « 4 - Photos » du client.
- Chaque photo importée ainsi porte le tag `drive-source:<idFichier>`. La copie
  Drive la relie à l'original (`linked_source`) au lieu d'en déposer un second
  exemplaire. À la bascule, sa petite copie serveur est gardée
  (`kept_drive_source`) : c'est la version réduite utilisée par le rapport.
- Sécurité : le serveur vérifie l'accès au bénéficiaire, puis que le fichier
  est rangé directement dans le dossier « 4 - Photos » de ce client.

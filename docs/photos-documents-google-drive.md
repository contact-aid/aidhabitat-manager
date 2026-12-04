# Photos et documents de l'app dans le Google Drive du dossier

## Ce qui change

Avant : chaque photo et document de l'app est stocké en base64 dans NocoDB
(`mobile_documents.contenu_base64` et `mobile_document_chunks`), ce qui fait
grossir la base du serveur.

Après : quelques secondes après l'enregistrement, l'API envoie le fichier dans
le dossier Drive du client, puis libère la copie NocoDB. La ligne
`mobile_documents` reste (titre, tags, dossier) et garde le lien Drive
(`drive_file_id`, `drive_url`). L'app ne change pas : elle télécharge toujours
le fichier par l'API, qui va le chercher dans Drive.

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
- La copie NocoDB n'est effacée qu'après vérification dans Drive (même MD5, même taille, fichier non supprimé).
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
4. Activer l'envoi automatique : `DRIVE_OFFLOAD_ENABLED=true`.

Sans ces réglages, rien ne change : tout reste dans NocoDB.

## Ménage des anciens fichiers

```
npm run drive:offload                       # simulation, ne modifie rien
npm run drive:offload -- --apply --limit 20 # vrai envoi sur 20 documents
```

Un rapport JSON est écrit dans `tmp/`. Commencer par une simulation, puis un
petit lot, vérifier dans Drive, puis élargir.

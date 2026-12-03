# App Ergo Staging NocoDB

## État au 2026-11-26

L'ancienne base `p7jzofcton1tabh` n'existait plus. Une nouvelle base a été
recréée par duplication NocoDB de la production **sans données** :

- Nom NocoDB : `App Ergo Staging`
- Base ID : `pxbqakyll77f2ly` (même NocoDB que la prod, `apps/nocodb`)
- Base production à ne pas toucher : `pskgbjythubfzv9` (`Application Ergo`)
- 30 tables, relations, lookups et formules identiques à la prod. Écarts :
  pas de colonnes système `nc_created_by` / `nc_updated_by`, et noms SQL des
  clés étrangères en majuscule initiale (`Etablissements_id`). Les titres sont
  identiques, donc l'API (REST par titre) n'est pas concernée.
- Aucune donnée de bénéficiaire. Tables de référence copiées depuis la prod
  avec leurs `Id` d'origine : Epci, Communes, Caisses_de_retraite(_complementaires),
  Type_de_logement, Porte_de_garage, Portail, Statut_occupation,
  Situation_proprietaire, Dependances_particulieres, Etablissements,
  Baremes_anah, Ergotherapeutes, Wiki_tags, Wiki_table. Les fiches wiki 1087 et
  1262 n'ont pas de `photo_base64` (plus de 100 000 caractères, refusé par
  NocoDB à l'insertion).
- `mot_de_passe` vidé pour tous les ergos, sauf le compte ADMIN réservé au CRM
  (Id 1), qui a un mot de passe propre au staging (`tmp/staging-credentials.txt`,
  non versionné).

Service API dédié : `apps/aidhabitat-api-staging2` (Easypanel), volume
`aidhabitat-api-staging2-data`, domaines `api-staging.aidhabitat.fr` et
`apps-aidhabitat-api-staging2.z5avx1.easypanel.host`. Même image que la prod,
sans `AIRTABLE_TOKEN`, sans SMTP, sans sauvegarde des notes, avec ses propres
secrets de session. Correspondance des tables : `tmp/app-ergo-staging-table-ids.json`.

⚠️ `apps/aidhabitat-api-staging` est la **production** (`api.aidhabitat.fr`,
appelée aussi par le CRM) malgré son nom.

## Historique : snapshot de juin 2026 (base supprimée)

Snapshot anonymisé généré depuis le backup production du 2026-06-03 :

- 28 tables
- 1563 lignes importées
- 3 bénéficiaires/dossiers anonymisés
- 391 chunks documents
- 112 pages de notes
- 26 documents

Tous les totaux importés correspondent aux totaux attendus.

## Schéma validé

Validation finale du 2026-06-03 :

- 28 tables staging
- 1563 / 1563 lignes importées
- 24 / 24 relations recréées
- 6 / 6 lookups recréés
- 3 / 3 formules recréées
- 0 mismatch de volume de données

## Commandes utiles

Créer/patcher le schéma staging :

```bash
NOCODB_BASE_ID=p7jzofcton1tabh \
NOCODB_RESTORE_ALLOW_APPLY=1 \
NOCODB_RESTORE_TARGET=staging \
NOCODB_STAGING_REQUEST_DELAY_MS=350 \
npm run staging:bootstrap-schema -- \
  tmp/nocodb-test-staging-run/staging-schema-plan \
  tmp/nocodb-test-staging-run/staging-import-batches-full-10 \
  --apply \
  --write-map tmp/nocodb-test-staging-run/app-ergo-staging-table-map.json
```

Importer les lots staging :

```bash
NOCODB_BASE_ID=p7jzofcton1tabh \
NOCODB_RESTORE_ALLOW_APPLY=1 \
NOCODB_RESTORE_TARGET=staging \
NOCODB_RESTORE_BATCH_DELAY_MS=500 \
NOCODB_RESTORE_MAX_RETRIES=6 \
DOTENV_CONFIG_PATH=.env.local \
node -r dotenv/config tools/import-nocodb-batches.mjs \
  tmp/nocodb-test-staging-run/staging-import-batches-full-10 \
  tmp/nocodb-test-staging-run/app-ergo-staging-table-map.json \
  --apply
```

Reconstruire les relations staging :

```bash
NOCODB_BASE_ID=p7jzofcton1tabh \
NOCODB_RESTORE_ALLOW_APPLY=1 \
NOCODB_RESTORE_TARGET=staging \
NOCODB_RESTORE_MAX_RETRIES=8 \
NOCODB_RESTORE_REQUEST_DELAY_MS=2000 \
npm run staging:rebuild-relations -- \
  tmp/nocodb-test-staging-run/schema-full/prod-full-schema.json \
  --apply
```

Reconstruire les lookups et formules staging :

```bash
NOCODB_BASE_ID=p7jzofcton1tabh \
NOCODB_RESTORE_ALLOW_APPLY=1 \
NOCODB_RESTORE_TARGET=staging \
NOCODB_RESTORE_MAX_RETRIES=8 \
NOCODB_RESTORE_REQUEST_DELAY_MS=1000 \
npm run staging:rebuild-derived -- \
  tmp/nocodb-test-staging-run/schema-full/prod-full-schema.json \
  --apply
```

## Notes

Certaines anciennes colonnes simples ont été renommées en `_legacy` avant de
créer les vraies relations/lookups/formules. Cela permet de conserver les
valeurs importées tout en redonnant aux champs principaux le même type que la
production.

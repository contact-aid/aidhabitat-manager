# Bascule de la base app ergo vers la base CRM

Décision de Renan du 5 décembre 2026 : les tables de l'app ergo sont copiées à
l'identique dans la base NocoDB du CRM, sous le nom « Ergo - … ». L'ancienne base
reste la référence jusqu'à la bascule. Une copie à sens unique, toutes les heures,
tient la base CRM à jour. Il n'y a pas de double écriture dans l'API.

Plan détaillé et correspondance des tables : document « Plan de bascule de l'app
ergo dans la base CRM » (lien dans le fil du projet).

## Ce que fait l'outil

`tools/crm-mirror/crm-mirror.mjs` a quatre commandes :

| Commande | Effet | Écrit ? |
| --- | --- | --- |
| `plan` | Liste les tables et colonnes à créer, les relations et colonnes calculées | Non |
| `schema` | Crée les tables « Ergo - … », leurs colonnes, relations, lookups et formules | Avec `--apply` |
| `sync` | Copie les lignes nouvelles ou modifiées, retire les supprimées, recopie les liens, remplit les colonnes `crm_*` | Avec `--apply` |
| `report` | Compare les deux bases table par table, liste les colonnes manquantes (code de sortie 2 si écart) | Non |

Garanties :

- La base de l'app ergo n'est jamais modifiée : son client n'a aucune méthode d'écriture.
- Dans la base CRM, seules les tables dont le nom commence par « Ergo - » peuvent être écrites.
  Les tables Dossiers, Logements et Intervenants du CRM sont seulement lues.
- Chaque ligne copiée garde son numéro source dans `ergo_source_id` ; la comparaison et les liens
  passent par lui. L'API v3 ignore l'`Id` envoyé et prend le suivant de son compteur, et refuse
  plus de 10 lignes par requête (l'outil découpe). Les colonnes « utilisateur NocoDB » (User) sont
  copiées en texte (e-mail du compte) : ces comptes n'existent pas dans l'espace du CRM.
- Un texte de plus de 100 000 caractères (limite LongText du CRM) est laissé vide et signalé dans
  le journal (« texte trop long laissé vide »). Cas connu : 2 photos base64 de Wiki_table. À régler
  avant la bascule (photo réduite ou rangée ailleurs), sinon l'app perdrait ces 2 photos.
- `Id` identiques obligatoires pour beneficiaires, dossiers, logements, ergotherapeutes (l'app
  s'en sert) ; gardés aussi pour une table quand cela coûte moins de 3 000 lignes bouche-trou.
  Méthode : création dans l'ordre croissant, trous comblés par des lignes « bouche-trou »
  (`ergo_source_updated_at = __reserve__`) effacées aussitôt, chaque `Id` rendu vérifié ; au
  moindre écart la copie s'arrête (il faut alors vider et recréer la table « Ergo - … »).
- Tables très creuses (mobile_document_chunks, mobile_note_pages) : nouveaux numéros. L'app les
  retrouve par leurs clés (`document_uuid_source`, identité de page), pas par l'`Id`.
- Les lignes en trop (absentes de la source) sont effacées avant les créations.
- Les mots de passe des comptes ergo (`mot_de_passe`) ne sont copiés qu'avec
  `--avec-mots-de-passe`, réservé à la copie finale de la bascule.
- Le rattachement au CRM se fait par de simples colonnes numériques (`crm_dossier_id`,
  `crm_client_id`, `crm_logement_id`, `crm_intervenant_id`). Aucune colonne n'est ajoutée
  aux tables du CRM pendant l'essai.

Les colonnes que NocoDB nomme lui-même en créant une relation (le côté « appartient à »,
les clés étrangères comme `beneficiaires_id`) sont renommées comme dans la source, car l'API
les lit par leur nom. Celles qui ne peuvent pas l'être apparaissent dans `missingColumns` du
rapport. Les lookups et cumuls dont les options ne se traduisent pas sont signalés « à recréer
à la main ».

Rattachement : un dossier ergo `crm:<n>` va au dossier CRM n ; un dossier `airtable:rec…` va au
dossier CRM dont « Identifiant Airtable » est le même. Le client et le logement suivent le
dossier CRM. Un ergothérapeute est relié à l'intervenant de même e-mail. Les dossiers non
reliés sont listés par `sync`.

## Routes NocoDB utilisées

Sur le serveur NocoDB d'Aid'Habitat (version 2026.11.0), les tables de la base CRM ne
répondent qu'aux routes où la base figure dans le chemin : `/api/v3/meta/bases/<base>/…` et
`/api/v3/data/<base>/<table>/…` (le CRM les utilise aussi). Les routes v2 « par table seule »
(`/api/v2/tables/<table>/records`, `/api/v2/meta/tables/<table>`) y répondent 404.
L'outil passe donc entièrement par la v3, pour la base ergo comme pour la base CRM.

**Pourquoi** (vérifié le 6 décembre 2026) : la base CRM est une base NocoDB « version 3 », la base
ergo une « version 2 ». Même espace de travail, même type de source : seule la version change.
Sur une base v3, les routes qui ne donnent que la table (v2 `/tables/<T>`, v1 et v2
`/meta/tables/<T>`) répondent 404 avec n'importe quel jeton ; `/api/v1/db/data/noco/<base>/<T>`
et toutes les routes v3 répondent.

**Côté API ergo** : `server/nocodbBaseRoutes.mjs`, branché dans `server/nocodbMcpClient.mjs`
(point de passage unique des appels REST de l'API). Avec `NOCODB_BASE_ROUTES=v3` :
lectures → v1 avec base (réponse identique à v2), écritures → v3 avec base par lots de 10,
méta → v3 remise au format v2. Sans cette variable, rien ne change. Les mises à jour
conditionnelles `/api/v1/db/data/bulk/noco/<base>/<table>/all?where=…` (garde de la synchro)
passent telles quelles : **à vérifier sur une base v3 avant toute bascule**.

**Clés étrangères** : NocoDB cache les `…_id` d'une base v3. La copie garde donc une vraie
colonne numérique du même nom (`beneficiaires_id`, `dossiers_id`…), remplie depuis la source :
l'API les lit, les filtre et les écrit comme aujourd'hui. Les liens « Ergo - » (`beneficiaire`…)
restent tenus par la copie jusqu'à la bascule ; après, il faudra que l'API les tienne aussi
ou qu'ils soient recalculés (phase B).

Le lookup `Dossiers.nom_complet` est à recréer à la main (constat du 6 décembre 2026).

## Réglages

| Variable | Rôle |
| --- | --- |
| `CRM_MIRROR_SOURCE_URL`, `_TOKEN`, `_BASE_ID` | Base app ergo (par défaut `NOCODB_API_URL`, `NOCODB_API_TOKEN`, `NOCODB_BASE_ID`). Un jeton en lecture seule suffit. |
| `CRM_MIRROR_TARGET_URL`, `_TOKEN`, `_BASE_ID` | Base CRM |
| `CRM_MIRROR_ALLOW_APPLY=1` | Obligatoire pour `--apply` |
| `CRM_MIRROR_EXPECTED_TARGET_BASE_ID` | Doit répéter la base cible pour `--apply` |
| `CRM_MIRROR_CRM_DOSSIERS_TABLE`, `_LOGEMENTS_TABLE`, `_INTERVENANTS_TABLE` | Tables CRM lues (valeurs par défaut : celles de la base CRM au 2 décembre 2026) |
| `CRM_MIRROR_CRM_BASE_ID` | Base où lire les tables CRM du rattachement (par défaut la base cible ; à régler pour une copie d'essai) |
| `NOCODB_TABLE_IDS_JSON` | Comme l'API : repère quelles tables sont bénéficiaires, dossiers, logements, ergothérapeutes |
| `CRM_MIRROR_REQUEST_DELAY_MS` | Pause entre deux écritures |

## Déroulé

1. `npm run crm-mirror:plan -- --out tmp/crm-mirror/plan.json` puis relecture du plan.
   Vérifier surtout les colonnes de clé étrangère (`beneficiaires_id`…) que l'API lit.
2. Avec l'accord de Renan : `npm run crm-mirror:schema -- --apply`, puis
   `npm run crm-mirror:report`. La liste `missingColumns` doit être vide ou expliquée.
3. Première copie : `npm run crm-mirror:sync -- --apply --full`, puis rapport.
4. Copie horaire : service Easypanel (voir « Copie automatique »).
5. Essai : l'API de staging pointe sur la base CRM avec `NOCODB_BASE_ID`,
   `NOCODB_TABLE_IDS_JSON` (identifiants des tables « Ergo - … ») et les noms des tables
   mobiles (`NOCODB_MOBILE_DOCUMENTS_TABLE_NAME=Ergo - mobile_documents`, etc.).
   La staging ne doit jamais écrire dans les tables copiées tant que la copie horaire
   tourne : utiliser une copie séparée ou couper la copie pendant l'essai d'écriture.

## Copie automatique (service Easypanel « aidhabitat-crm-mirror »)

Choix de Renan (6 décembre 2026) : la copie horaire tourne sur le serveur Easypanel, dans un
service à part. L'arrêter ne touche ni l'API ni NocoDB.

- Image : `Dockerfile.crm-mirror` (lance `tools/crm-mirror/hourly.mjs`).
- Toutes les heures : `sync --apply` (lignes modifiées), puis `report`. Chaque nuit à 3 h (Paris) :
  `sync --apply --full`, qui recopie aussi tous les liens (environ une heure).
- Un passage qui dure encore au passage suivant fait sauter celui-ci.
- Rapports JSON dans `/data/crm-mirror` (volume), gardés 14 jours ; résumé dans les logs Easypanel.
- Pause sans arrêter le service : `CRM_MIRROR_PAUSED=1`.
- Jamais de mots de passe des ergos dans cette copie.

Réglage du service (type App, sans domaine) :

| Réglage | Valeur |
| --- | --- |
| Source | dépôt GitHub `contact-aid/aidhabitat-manager`, branche de la PR (puis `main` une fois fusionnée) |
| Build | Dockerfile, chemin `Dockerfile.crm-mirror` |
| Volume | `/data` |
| `CRM_MIRROR_SOURCE_URL`, `CRM_MIRROR_TARGET_URL` | URL NocoDB |
| `CRM_MIRROR_SOURCE_TOKEN`, `CRM_MIRROR_TARGET_TOKEN` | jeton NocoDB qui lit la base app ergo et écrit dans la base CRM |
| `CRM_MIRROR_SOURCE_BASE_ID` | `pskgbjythubfzv9` |
| `CRM_MIRROR_TARGET_BASE_ID`, `CRM_MIRROR_EXPECTED_TARGET_BASE_ID` | `pav7rhwaxbb91me` |
| `CRM_MIRROR_ALLOW_APPLY` | `1` |

## Bascule (avec l'accord de Renan)

1. Un soir sans visite, chaque iPad synchronise (aucun envoi en attente).
2. Mettre l'API de production en maintenance.
3. `sync --apply --full --avec-mots-de-passe`, puis `report` : aucun écart.
4. Remettre les compteurs d'`Id` des tables copiées au-dessus du plus grand `Id`
   (`select setval(pg_get_serial_sequence(…), max(id))` sur chaque table), sans quoi les
   nouvelles lignes entreraient en conflit avec les lignes copiées.
5. Changer dans l'API de production `NOCODB_BASE_ID`, `NOCODB_TABLE_IDS_JSON` et les noms des
   tables mobiles. Arrêter la copie horaire.
6. Retour arrière : remettre les anciens réglages. Les écritures faites entre-temps dans la
   base CRM seraient à recopier à la main.

Les colonnes `crm_*` restent vides tant que les anciens dossiers Airtable ne sont pas importés
dans le CRM (au 6 décembre 2026 : 12 dossiers dans le CRM, aucun « Identifiant Airtable »).
Renan a décidé que cet import serait la dernière étape du projet ; la copie et la bascule
n'en dépendent pas.

Le bouton « Actualiser » (lecture d'Airtable) n'a rien à changer : il écrit dans la base que
l'API utilise.

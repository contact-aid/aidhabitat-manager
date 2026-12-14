import { resolveWikiPrimaryTag } from './wikiLibraryTags.mjs';
import { fitWikiImageDataUrl } from './wikiImage.mjs';
import { wikiImagePatch } from './wikiLibrarySync.mjs';
import { normalizeHousingAccessBaseline, sameHousingSourceVersion } from './housingNullableAccess.mjs';
import { createJournaledHousingWriter } from './housingWriteJournal.mjs';
import { joinReportNotePagesText } from './reports/noteText.mjs';
import { retirementFundLabelsForReport } from './reports/retirementFundNames.mjs';
import { resolveReportPigPloermel } from './reports/pigPloermel.mjs';
import { assertCollectionMutationAllowed } from './collectionMutationContract.mjs';
import { assertMandateImportIdentity } from './mandateImportIdentity.mjs';
import crypto from 'node:crypto';
import dns from 'node:dns/promises';
import fs from 'node:fs/promises';
import net from 'node:net';
import path from 'node:path';
import process from 'node:process';
import { isDeepStrictEqual } from 'node:util';
import express from 'express';
import aiRouter from './routes/ai.mjs';
import { registerVisitAssistantRoutes } from './visitAssistantRoutes.mjs';
import {appendVisitResultNotes} from './visitResultNotes.mjs';
import dataRetentionRouter from './routes/dataRetention.mjs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import dotenv from 'dotenv';
import multer from 'multer';
import { callNocoTool, closeMcpClient, requestConditionalNocodbRest, configureConditionalSyncTables } from './nocodbMcpClient.mjs';
import { createConditionalRecordWriter, ConditionalWriteUncertainError, validateConditionalSchema } from './nocodbConditionalWrite.mjs';
import { createGuardedMutation, SyncMutationError, SYNC_REVISION_FIELD } from './guardedMutation.mjs';
import { createSyncArchive, SYNC_ARCHIVE_TABLE_NAME } from './syncArchive.mjs';
import { createSyncArchiveRestorer, registerSyncArchiveRoutes } from './syncArchiveRoutes.mjs';
import { createSyncRejectionLog } from './syncRejectionLog.mjs';
import { createDatabaseValueComparator, toDatabaseDossierStatus } from './nocodbScalarValues.mjs';
import { inspectLegacyRecovery, mappedDatabaseValueEquals } from './legacySyncRecovery.mjs';
import { createKeyedSerialExecutor } from './keyedSerialExecutor.mjs';
import { registerContextRoutes } from './contextRoutes.mjs';
import { isTechnicianEmail } from './technicianProfiles.mjs';
import { contextServerReference, contextRecordToSections } from './contextGuardedSync.mjs';
import { createMobileSyncStore, getDefaultDriveDeps, NotePageMutationError } from './mobileSyncStore.mjs';
import { createDrivePhotoPicker, sharpResizeToJpeg } from './drivePhotoPicker.mjs';
import { noteSyncDiagnostics, safeNoteErrorCode } from './noteSyncDiagnostic.mjs';
import { registerNoteBackupRoutes, captureSubmittedNoteBackup } from './noteBackupRoutes.mjs';
import { createAirtableAdaptationReader, projectAirtableDossier, resolveAirtableLinks } from './airtableAdaptation.mjs';
import { syncCurrentProfileDossiers } from './airtableDossierSync.mjs';
import { preserveLegacyOccupantGender } from './occupantGender.mjs';
import { importCurrentProfileNotes } from './airtableNoteImport.mjs';
import {
  resyncBeneficiaireDenormalizedNames,
} from './resyncLegacyNames.mjs';
import { getRetirementFundMeta, buildLogoDataUri } from './retirementFundsCatalog.mjs';
import { getPrincipalFundBranding } from './principalRetirementFundsCatalog.mjs';
import { WIKI_FILTER_TAGS, WIKI_LIBRARY_SEED } from './wikiLibraryCatalog.mjs';
import {
  deleteWikiRecord,
  persistWikiRecord,
} from './wikiLibraryPersistence.mjs';
import {
  buildPasswordCredential,
  parsePasswordCredential,
  verifyPasswordHash,
} from './passwordCredential.mjs';
import {
  normalizeNotePageScope,
  selectCanonicalNotePages,
} from './notePageScope.mjs';
import { LOCAL_SESSION_TOKEN_PREFIX } from '../shared/localAuthProfiles.js';
import {
  AUTONOMY_ITEMS,
  autonomyChecklistToMap,
  normalizeAutonomyChecklist,
} from '../shared/autonomyContract.js';
// 2026-05-06 — Vercel Blob entièrement éliminé. Seuls les helpers
// chunks (in-memory désormais) restent utilisés depuis storage.mjs.
// putObject/statObject/getJson/putJson ne sont plus appelés.
import {
  putChunk,
  reassembleChunks,
  deleteChunks,
  listChunks,
} from './storage.mjs';
import {
  generateVisitReport,
  buildReportFileName,
} from './reports/generateVisitReport.mjs';
import { mergeInlineDocuments } from './reports/inlineReportDocuments.mjs';
import { createVisitPhotoOrderStore } from './visitPhotoOrderStore.mjs';
import { isDriveBackfillEnabled, isDriveOffloadEnabled, isDriveServerPurgeEnabled } from './driveOffload.mjs';
import { resolveReportEpciAid } from './reports/reportEpciAid.mjs';
import { readReportRecommendations } from './reports/reportRecommendationSource.mjs';
import { readLocalWikiReportImage } from './reports/localWikiReportImage.mjs';
import {
  createConcurrencyGate,
  executeSyncBatch,
  validateSyncBatchPayload,
} from './syncBatch.mjs';
import { readAuthorizedDossierRecord } from './dossierReadQueries.mjs';
import { latestRecord, selectDossierRecord, selectDossierByField } from './dossierRecordSelection.mjs';
import { resolveNocodbTables } from './nocodbTables.mjs';
import {
  buildImplicitDossierFields,
  canAccessDossierAssignment,
  normalizeDossierAssignment,
} from './dossierAssignments.mjs';
import {
  VisitRecommendationsPublicationError,
  createNocodbVisitRecommendationsSnapshotStore,
  createVisitRecommendationsPublisher,
  createVisitRecommendationsRevisionHistory,
} from './visitRecommendationsPublication.mjs';

dotenv.config({ path: '.env.local' });
dotenv.config();

// ---------------------------------------------------------------------------
// Constants (mirrors helpers.mjs — index.mjs is self-contained for Vercel)
// ---------------------------------------------------------------------------
const port = Number(process.env.API_PORT || 3001);
const SERVER_DIR_PATH = path.dirname(fileURLToPath(import.meta.url));
const DIST_DIR_PATH = path.resolve(SERVER_DIR_PATH, '../dist');
const DIST_INDEX_PATH = path.join(DIST_DIR_PATH, 'index.html');
const PUBLIC_DIR_PATH = path.resolve(SERVER_DIR_PATH, '../public');
const BUNDLED_WIKI_OFFLINE_DIR_PATH = path.join(PUBLIC_DIR_PATH, 'wiki-offline');
const LOCAL_DATA_DIR_PATH = fileURLToPath(new URL('./data/', import.meta.url));
// Cf. helpers.mjs:DATA_DIR_PATH pour le détail des priorités.
// Sur Easypanel / Docker : set `AIDHABITAT_DATA_DIR_PATH=/data/aidhabitat`
// (avec un volume monté à `/data` pour la persistence).
const DATA_DIR_PATH = process.env.AIDHABITAT_DATA_DIR_PATH
  ? String(process.env.AIDHABITAT_DATA_DIR_PATH).trim()
  : process.env.VERCEL
    ? path.join('/tmp', 'aidhabitat-data')
    : LOCAL_DATA_DIR_PATH;
const DATA_DIR_URL = pathToFileURL(DATA_DIR_PATH.endsWith(path.sep) ? DATA_DIR_PATH : `${DATA_DIR_PATH}${path.sep}`);
const dataFileUrl = (relativePath) => new URL(relativePath, DATA_DIR_URL);
const visitPhotoOrderStore = createVisitPhotoOrderStore(path.join(DATA_DIR_PATH, 'visit-photo-order'));
const AUTH_STORE_URL = dataFileUrl('auth-store.json');
const PROFILE_PHOTOS_DIR_URL = dataFileUrl('profile-photos/');
const DOCUMENTS_DIR_URL = dataFileUrl('documents/');
const VISIT_PLANS_DIR_URL = dataFileUrl('visit-plans/');
const WIKI_LIBRARY_DIR_URL = dataFileUrl('wiki-library/');
const DOCUMENT_STORE_URL = dataFileUrl('documents-store.json');
const NOTE_PAGES_STORE_URL = dataFileUrl('note-pages-store.json');
const RETIREMENT_FUNDS_STORE_URL = dataFileUrl('retirement-funds.json');
const VISIT_RECOMMENDATIONS_STORE_URL = dataFileUrl('visit-recommendations.json');
const VISIT_RECOMMENDATIONS_HISTORY_DIR_URL = dataFileUrl('visit-recommendations-history/');
// Merge of recommendation lists edited on two devices. Off by default:
// deploying the code changes nothing until the flag is set to 1.
const VISIT_RECOMMENDATIONS_MERGE_ENABLED = process.env.AIDHABITAT_RECOMMENDATIONS_MERGE === '1';
const VISIT_RECOMMENDATIONS_TABLE_NAME = process.env.NOCODB_VISIT_RECOMMENDATIONS_TABLE_NAME || 'mobile_visit_recommendations';
const VISIT_RECOMMENDATIONS_SNAPSHOT_TABLE_NAME = process.env.NOCODB_VISIT_RECOMMENDATIONS_SNAPSHOT_TABLE_NAME
  || 'mobile_visit_recommendation_snapshots';
const WIKI_LIBRARY_STORE_URL = dataFileUrl('wikiLibraryStatic.json');
const BUNDLED_WIKI_LIBRARY_PATH = path.resolve(SERVER_DIR_PATH, '../data/wikiLibraryStatic.json');
// Cache court partagé par les endpoints authentifiés et les sous-opérations
// batchées. Il évite une lecture NocoDB par appel tout en propageant un
// changement de mot de passe ou une révocation en 10 secondes maximum.
const AUTH_CACHE_TTL_MS = 10_000;
const SESSION_TTL_MS = 1000 * 60 * 60 * 24 * 7;
const REFRESH_SESSION_TTL_MS = 1000 * 60 * 60 * 24 * 90;
const ANAH_STATUS_TTL_MS = 60_000;
const ANAH_PUBLIC_URL = 'https://www.anah.gouv.fr/';
const ANAH_REGISTRATION_URL = 'https://monprojet.anah.gouv.fr/';
const APP_PUBLIC_BASE_URL = String(process.env.APP_PUBLIC_BASE_URL || '').trim().replace(/\/+$/, '')
  || (process.env.VERCEL_URL ? `https://${String(process.env.VERCEL_URL).trim()}` : '');
const APP_PUBLIC_BASE_HOST = (() => {
  try {
    return APP_PUBLIC_BASE_URL ? new URL(APP_PUBLIC_BASE_URL).hostname.toLowerCase() : '';
  } catch {
    return '';
  }
})();
const LOCALHOST_URL_PATTERN = /^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\//i;
// Accepts every Vercel preview + prod host belonging to this project family:
//   - aid-habitat-manager.vercel.app      (legacy React + API root)
//   - aid-habitat-manager-xxx.vercel.app  (Vercel preview deploys)
//   - aid-habitat-app.vercel.app          (Flutter PWA iPad)
//   - aid-habitat-app-xxx.vercel.app      (Flutter PWA previews)
const PROJECT_VERCEL_HOST_PATTERN = /^aid-habitat-(manager|app)(?:-[a-z0-9-]+)?\.vercel\.app$/i;
let anahStatusCache = null;
let bundledWikiItemsCache = null;

const MEMBER_PROFILES = {
  'contact@aidhabitat.fr': { displayName: "Aid'habitat", role: 'ADMIN', selectable: false, establishmentId: null, establishmentLabel: '' },
  'c.demenais@aidhabitat.fr': { displayName: 'Coralie', role: 'ERGO', selectable: true, establishmentId: 2, establishmentLabel: "Aid'habitat" },
  'c.jeuland@aidhabitat.fr': { displayName: 'Christelle', role: 'ERGO', selectable: true, establishmentId: 2, establishmentLabel: "Aid'habitat" },
};
const MEMBER_EMAIL_MIGRATIONS = {
  'joris.aidhabitat@gmail.com': 'c.demenais@aidhabitat.fr',
  'joris.balluais@gmail.com': 'c.jeuland@aidhabitat.fr',
};
const DEFAULT_LEGACY_ERGO_EMAIL = 'c.demenais@aidhabitat.fr';
let memberRegistryCache = null;

const app = express();
app.disable('x-powered-by');

const parseCorsOrigins = (value) => String(value || '')
  .split(',')
  .map((origin) => origin.trim().replace(/\/+$/, ''))
  .filter(Boolean);

const ALLOWED_ORIGINS = new Set([
  APP_PUBLIC_BASE_URL,
  ...parseCorsOrigins(process.env.CORS_EXTRA_ORIGIN),
].filter(Boolean));

const parseHostAllowlist = (value) => String(value || '')
  .split(',')
  .map((entry) => entry.trim())
  .filter(Boolean)
  .map((entry) => {
    try {
      return new URL(/^https?:\/\//i.test(entry) ? entry : `https://${entry}`).hostname.toLowerCase();
    } catch {
      return '';
    }
  })
  .filter(Boolean);

function requestHostname(req) {
  const forwardedHost = String(req.headers['x-forwarded-host'] || '')
    .split(',')
    .at(0)
    ?.trim();
  const rawHost = forwardedHost || String(req.headers.host || '');
  return rawHost.split(':').at(0)?.toLowerCase() || '';
}

function isApiOnlyPublicSurface(req) {
  if (process.env.AIDHABITAT_API_ONLY === '1') return true;
  return requestHostname(req) === 'api.aidhabitat.fr'
    || APP_PUBLIC_BASE_HOST === 'api.aidhabitat.fr';
}

const REPORT_IMAGE_ALLOWED_HOSTS = new Set([
  ...parseHostAllowlist(APP_PUBLIC_BASE_URL),
  ...parseHostAllowlist(process.env.REPORT_IMAGE_ALLOWED_HOSTS),
]);
const REPORT_IMAGE_MAX_BYTES = Number(process.env.REPORT_IMAGE_MAX_BYTES || 5 * 1024 * 1024);
const parsePositiveNumber = (value, fallback) => {
  const parsed = Number(value);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
};
const REPORT_INLINE_FILE_MAX_BYTES = parsePositiveNumber(
  process.env.REPORT_INLINE_FILE_MAX_BYTES,
  24 * 1024 * 1024,
);
const REPORT_INLINE_TOTAL_MAX_BYTES = parsePositiveNumber(
  process.env.REPORT_INLINE_TOTAL_MAX_BYTES,
  80 * 1024 * 1024,
);
const REPORT_INLINE_MAX_FILES = Math.max(
  1,
  Math.floor(parsePositiveNumber(process.env.REPORT_INLINE_MAX_FILES, 32)),
);
const REPORT_INLINE_FIELD_MAX_BYTES = parsePositiveNumber(
  process.env.REPORT_INLINE_FIELD_MAX_BYTES,
  256 * 1024,
);
const REPORT_DIRECT_SAVE_RETRIES = Math.max(
  1,
  Math.floor(parsePositiveNumber(process.env.REPORT_DIRECT_SAVE_RETRIES, 3)),
);
const REPORT_DIRECT_SAVE_RETRY_DELAY_MS = parsePositiveNumber(
  process.env.REPORT_DIRECT_SAVE_RETRY_DELAY_MS,
  400,
);

function isOriginAllowed(origin) {
  if (!origin) return true; // same-origin / non-browser requests
  if (ALLOWED_ORIGINS.has(origin)) return true;
  try {
    const { hostname } = new URL(origin);
    if (hostname === 'localhost' || hostname === '127.0.0.1') return true;
  } catch { /* malformed origin */ }
  return false;
}

app.use((req, res, next) => {
  const origin = req.headers.origin;
  if (origin && isOriginAllowed(origin)) {
    res.header('Access-Control-Allow-Origin', origin);
    res.header('Vary', 'Origin');
    // Only allow credentials when the origin is explicitly allowed — the
    // spec forbids `Allow-Origin: *` together with `Allow-Credentials: true`.
    // The Flutter PWA keeps its Express session via cookies in some
    // flows, so the browser needs this to accept responses served over
    // cross-origin requests made with `credentials: 'include'`.
    res.header('Access-Control-Allow-Credentials', 'true');
  }
  res.header('Strict-Transport-Security', 'max-age=31536000');
  res.header('X-Content-Type-Options', 'nosniff');
  res.header('Referrer-Policy', 'no-referrer');
  res.header('X-Frame-Options', 'DENY');
  res.header(
    'Permissions-Policy',
    'camera=(), microphone=(), geolocation=(), payment=(), usb=()',
  );
  res.header('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-App-Session, If-Unmodified-Since');
  res.header('Access-Control-Allow-Methods', 'GET,POST,PUT,PATCH,DELETE,OPTIONS');
  // Expose les headers custom au JavaScript du PWA. Sans cette ligne, le
  // navigateur n'expose PAS `Content-Disposition` à `fetch()` — Flutter
  // ne pouvait donc pas extraire le nom de fichier proprement formaté du
  // rapport PDF (« Rapport - DENA Paul.pdf ») et tombait sur le fallback
  // hard-codé `'rapport.pdf'`. Conséquence : le doc apparaissait dans
  // l'espace Documents du bénéficiaire avec le titre « rapport » au lieu
  // du nom complet. On expose aussi `X-Report-Stats` qui sert au debug
  // du mapping AcroForm côté Flutter.
  res.header(
    'Access-Control-Expose-Headers',
    'Content-Disposition, X-Report-Stats, X-Saved-Doc-Uuid, X-Request-Id, X-Drive-File-Name, X-Drive-Source-Tag',
  );
  // The Flutter PWA runs in a crossOriginIsolated context
  // (COEP: credentialless + COOP: same-origin) so SharedArrayBuffer —
  // required by sqflite_common_ffi_web's shared worker — is available.
  // A side effect is that cross-origin responses without an explicit
  // Cross-Origin-Resource-Policy get blocked at the browser level,
  // producing a silent `TypeError: Failed to fetch`. Declaring the API
  // as `cross-origin` tells the browser these responses are safe to
  // consume from the PWA origin (CORS still gates the actual data).
  res.header('Cross-Origin-Resource-Policy', 'cross-origin');
  if (req.method === 'OPTIONS') {
    res.sendStatus(204);
    return;
  }
  next();
});

app.use(express.json({ limit: '30mb' }));
app.use(createSyncRejectionLog({ directory: path.join(DATA_DIR_PATH, 'sync-diagnostics') }).middleware);

const documentUpload = multer({ storage: multer.memoryStorage(), limits: { fileSize: 30 * 1024 * 1024 } });

/**
 * Multer dédié au endpoint /api/reports/visit/:dossierId. Plus tolérant
 * en taille (ergo peut envoyer 8-10 photos × ~3 MB en HEIC/JPG haute
 * résolution + 4 plans PNG rasterisés).
 *
 * Utilisation : `reportInlineUpload.any()` → tous les fichiers sont mis
 * dans `req.files`, on les pioche par `fieldname` (`inline_doc_<id>`,
 * `inline_plan_<id>`).
 */
const reportInlineUpload = multer({
  storage: multer.memoryStorage(),
  limits: {
    fileSize: REPORT_INLINE_FILE_MAX_BYTES, // par fichier
    files: REPORT_INLINE_MAX_FILES,         // photos + plans + reco-images + marge
    fieldSize: REPORT_INLINE_FIELD_MAX_BYTES,
  },
});

/**
 * Middleware conditionnel : applique `multer.any()` SEULEMENT si la
 * requête est en multipart/form-data. Sinon (JSON ou body vide), on
 * passe au handler sans rien parser. Permet aux anciens clients (POST
 * sans body) de continuer à fonctionner sans casser leur déploiement
 * pendant la transition.
 */
const conditionalReportMultipart = (req, res, next) => {
  const contentType = String(req.headers['content-type'] || '');
  if (contentType.toLowerCase().includes('multipart/form-data')) {
    return reportInlineUpload.any()(req, res, next);
  }
  return next();
};
// SECURITY 2026-05-15 — Audit P0 #2 : on gate tous les `/uploads/*` derrière
// un middleware d'auth. Avant : `express.static` servait n'importe quel
// fichier à qui en devinait l'URL (photos profil, documents PII, plans
// de logement). Maintenant : le token doit être fourni soit dans le
// header `X-App-Session` (méthode standard, utilisée par
// `MediaCacheService` côté Flutter). Les tokens dans les paramètres
// d'URL sont volontairement refusés : ils fuitent dans les historiques,
// journaux reverse-proxy et en-têtes Referer. La validation réutilise
// la même logique HMAC que
// `resolveSessionUser` (mais inlinée pour éviter de muter `req` avant
// que les autres middlewares puissent y toucher).
const requireAuthForUploads = async (req, res, next) => {
  try {
    const headerToken = String(req.get('x-app-session') || '').trim();
    const token = headerToken;
    if (!token) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    // Tokens local-auth: rejetés (cf. fix P0 #1).
    if (token.startsWith(LOCAL_SESSION_TOKEN_PREFIX)) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    const [encodedPayload, signature] = token.split('.');
    if (!encodedPayload || !signature) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    const { store, members } = await loadMemberRegistry();
    const expected = crypto.createHmac('sha256', store.secret)
      .update(encodedPayload).digest('base64url');
    if (!timingSafeStringEqual(signature, expected)) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    const payload = decodeBase64Url(encodedPayload);
    if (!payload?.email || Number(payload.exp) < Date.now()) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    // Un refresh token ne doit jamais donner accès aux fichiers privés.
    const tokenType = stringValue(payload.typ) || 'access';
    if (tokenType !== 'access') {
      return res.status(401).json({ error: 'unauthorized' });
    }
    const email = normalizeEmail(payload.email);
    const currentSv = resolveCredentialSessionVersion(store.users[email], store.secret);
    const tokenSv = stringValue(payload.sv);
    if (tokenSv !== currentSv) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    const member = members.find((m) => m.email === email);
    if (!member) {
      return res.status(401).json({ error: 'unauthorized' });
    }
    return next();
  } catch (error) {
    console.error('[uploads-auth] erreur middleware', error);
    return res.status(500).json({ error: 'auth_error' });
  }
};

app.use('/uploads/profile-photos', requireAuthForUploads, express.static(PROFILE_PHOTOS_DIR_URL.pathname));
app.use('/uploads/documents', requireAuthForUploads, express.static(DOCUMENTS_DIR_URL.pathname));
app.use('/uploads/visit-plans', requireAuthForUploads, express.static(VISIT_PLANS_DIR_URL.pathname));
app.use('/uploads/wiki-library', requireAuthForUploads, express.static(WIKI_LIBRARY_DIR_URL.pathname));

const TABLES = resolveNocodbTables();

const FIELD_SETS = {
  beneficiaires: [
    'prenom', 'nom', 'prenom_occupant_2', 'nom_occupant_2', 'occupants_json', 'adresse_logement', 'ville_libre', 'code_postal_libre', 'commune', 'communes_id', 'code_postal',
    'telephone', 'mail', 'date_naissance_monsieur', 'date_naissance_madame', 'date_visite',
    'situation_proprietaire', 'statut_occupation', 'nombre_personnes', 'categorie_revenu_calculee',
    'revenu_fiscal_reference', 'beneficiaire_apa', 'reconnaissance_invalidite_mdph',
    'reconnaissance_invalidité_mdph_txt', 'aide_a_domicile', 'aide_a_domicile_txt',
    'dependance_particuliere', 'dependance_particuliere_txt', 'personne_confiance',
    'telephone_personne_confiance', 'mail_personne_confiance', 'numero_securite_sociale_monsieur',
    'numero_securite_sociale_madame', 'caisse_retraite_principale', 'caisse_retraite_secondaire',
    'situation_proprietaire_id1', 'statut_occupation_id1', 'dependances_particulieres_id',
    'categorie_revenu_id1', 'caisses_de_retraite_id', 'caisses_de_retraite_complementaires_id',
    'CreatedAt', 'UpdatedAt',
  ],
  dossiers: [
    'airtable_stage', 'airtable_report_sent_date',
    'uuid_source', 'patient_id', 'beneficiaires_id', 'status', 'ergo_id', 'visit_date', 'compte_anah',
    'nature_accompagnement', 'envoi_rapport', 'personnes_presentes_visite', 'beneficiaire_prepare', 'created_at', 'CreatedAt', 'UpdatedAt',
  ],
  logements: [
    'uuid_source', 'beneficiaire_id', 'beneficiaires_id', 'type_de_logement', 'type_de_logement_id', 'annee_construction', 'annee_habitation',
    'surface_habitable', 'nombre_niveaux', 'sous_sol', 'description_sous_sol', 'rdc', 'description_rdc',
    'etage', 'second_etage', 'third_etage', 'description_etage', 'garage', 'veranda', 'balcon', 'terrasse', 'jardin', 'chauffage',
    'radiateurs_electrique', 'chaudiere_gaz', 'chaudiere_fioul', 'pompe_a_chaleur', 'chaudiere_collective',
    'cheminee_pole_bois', 'poele_granules', 'autre_chauffage', 'volets_roulants_manuels_localisation',
    'volets_roulants_manuels_entier', 'volets_roulants_electriques_localisation',
    'volets_roulants_electriques_entier', 'volets_persiennes_localisation', 'volets_persiennes_entier',
    'cheminement_escalier_exterieur', 'cheminement_escalier_interieur', 'cheminement_pente_douce',
    'cheminement_plat', 'cheminement_quelques_marches', 'cheminement_par_arriere', 'cheminement_seuil_porte',
    'difficultes_circulation_interieure', 'porte_de_garage', 'portail', 'acces_facile_rue',
    'commentaire', 'observation_accessibilite',
    // Liste des pièces par niveau, encodée en JSON :
    // `{"basement": ["Cave"], "rdc": ["Salle de bain", "WC"], "floor": [...]}`.
    // Avant 2026-05-07 : les pièces étaient stockées UNIQUEMENT en SQLite
    // local (`rdc_rooms_json` etc.) → perdues au moindre wipe / nouveau
    // device. Désormais source de vérité côté NocoDB. Si la colonne
    // n'existe pas encore en base, NocoDB renvoie `null` → comportement
    // identique à avant (pas de pièces affichées).
    'rooms_breakdown_json',
    'type_de_logement_id', 'porte_de_garage_id', 'portail_id1',
    'CreatedAt', 'UpdatedAt',
  ],
  contexteDeVie: [
    'uuid_source', 'dossier_id', 'beneficiaire_id', 'beneficiaires_id', 'aide_technique_deplacement', 'restrictions_conduite',
    'difficultes_escalier', 'autonomie_toilette', 'autonomie_repas', 'autonomie_menage',
    'autonomie_demarches_admin', 'nom_pathologie', 'pathologie_maladie', 'maladie_evolutive',
    'suivi_medical', 'frequence_suivi_medical', 'deficience_auditive_visuelle', 'deficience_auditive',
    'deficience_visuelle', 'taille_approximative', 'poids_exact', 'surcharge_pondérale',
    'utilise_fauteuil', 'utilise_canne', 'utilise_deambulateur', 'occupants_json',
    'CreatedAt', 'UpdatedAt',
  ],
  informationsAdministratives: [
    'uuid_source', 'dossier_id', 'beneficiaire_id', 'beneficiaires_id',
    'date_visite', 'personnes_presentes', 'CreatedAt', 'UpdatedAt',
  ],
  diagnosticSanitaires: [
    'uuid_source', 'dossier_id', 'sdb_niveau_pieces_vie', 'wc_niveau', 'wc_etage', 'sdb_baignoire',
    'sdb_baignoire_hauteur', 'sdb_bac_douche', 'sdb_bac_douche_hauteur', 'sdb_vasque_suspendue',
    'sdb_vasque_suspendue_hauteur', 'sdb_vasque_colonne', 'sdb_vasque_colonne_hauteur',
    'sdb_meuble_vasque', 'sdb_meuble_vasque_hauteur', 'sdb_bidet', 'sdb_bidet_hauteur',
    'sdb_paroi_douche', 'sdb_paroi_douche_hauteur', 'sdb_sol_glissant',
    'sdb_machine_a_laver', 'sdb_machine_a_laver_hauteur', 'wc_cuvette_bonne_hauteur', 'wc_cuvette_trop_basse', 'wc_cuvette_trop_haute', 'wc_cuvette_hauteur',
    'wc_barre_relevement', 'porte_sdb_largeur_suffisante', 'porte_sdb_dimension', 'porte_sdb_sens_adapte',
    'porte_wc_largeur_suffisante', 'porte_wc_dimension', 'porte_wc_sens_adapte',
    'observation_equipements_utilisation', 'sdb_instances_json', 'wc_instances_json', 'updated_at', 'UpdatedAt', 'CreatedAt',
  ],
  mesuresAnthropometriques: [
    'uuid_source', 'dossier_id', 'debout_hauteur_coude', 'assis_hauteur_assise', 'assis_profondeur_genoux',
    'assis_hauteur_coudes', 'observations', 'updated_at', 'UpdatedAt', 'CreatedAt',
  ],
  observations: ['uuid_source', 'dossier_id', 'observation_equipements', 'projet_souhait_usage', 'resume_preconisations', 'UpdatedAt', 'CreatedAt'],
  referencesLibelle: ['libelle'],
  referencesNom: ['nom'],
  ergotherapeutes: ['uuid_source', 'nom', 'prenom', 'email', 'user_id', 'nom_etablissement_id', 'User', 'etablissements_id', 'etablissement', 'mot_de_passe', 'profile_photo_base64'],
  communes: ['nom', 'code_postal', 'epci_id1', 'epci'],
  baremesAnah: ['libelle', 'nombre_personnes', 'annee_plafond', 'revenu_tres_modeste', 'revenu_modeste', 'revenu_intermediaire'],
  caissesRetraiteComplementaires: ['nom', 'numero_telephone_contact', 'aide_complementaire', 'a_une_aide_specifique', 'metadata_json'],
  wikiTags: ['uuid_source', 'tags'],
  wiki: ['uuid_source', 'titre', 'photos', 'photo_base64', 'contenu', 'wiki_tags_id', 'wiki_tags'],
};

// Keep production behavior unchanged until every writer/client and the table
// revisions have been prepared and verified during the controlled rollout.
const conditionalSyncEnabled = process.env.AIDHABITAT_CONDITIONAL_SYNC === '1';
const conditionalCreatesReady = process.env.AIDHABITAT_UNIQUE_CHILDREN_READY === '1';
const conditionalTables = [TABLES.beneficiaires, TABLES.logements, TABLES.dossiers,
  TABLES.contexteDeVie, TABLES.mesuresAnthropometriques, TABLES.observations, TABLES.diagnosticSanitaires];
if (conditionalSyncEnabled) {
  configureConditionalSyncTables(conditionalTables);
  for (const name of ['beneficiaires', 'logements', 'dossiers', 'contexteDeVie',
    'mesuresAnthropometriques', 'observations', 'diagnosticSanitaires']) {
    FIELD_SETS[name].push(SYNC_REVISION_FIELD);
  }
}
const conditionalWriter = conditionalSyncEnabled ? createConditionalRecordWriter({
  baseId: process.env.NOCODB_BASE_ID,
  allowedTableIds: conditionalTables,
  request: requestConditionalNocodbRest,
}) : null;
const serializeHousingMutation = createKeyedSerialExecutor();
// Étape 1 du plan de synchronisation : copie des valeurs écrasées avant
// écriture. Désactivée tant que AIDHABITAT_SYNC_ARCHIVE n'est pas à 1 ; une
// fois activée, une archive impossible bloque l'écriture (réessai client).
const syncArchive = createSyncArchive({
  enabled: process.env.AIDHABITAT_SYNC_ARCHIVE === '1',
  findTableId: async () => {
    const tables = await callNocoTool('getTablesList');
    const table = (Array.isArray(tables) ? tables : []).find((t) =>
      String(t?.title || '').trim().toLowerCase() === SYNC_ARCHIVE_TABLE_NAME.toLowerCase());
    return table ? String(table.id) : null;
  },
  createRecord: (tableId, fields) => createRecord(tableId, fields),
  queryAll: (tableId, options) => queryAll(tableId, options),
  updateRecord: (tableId, id, fields) => updateRecord(tableId, id, fields),
});
const guardedMutationOptions = {
  archive: syncArchive,
  writer: conditionalWriter,
  readColumns: async (tableId) => {
    if (!conditionalTables.includes(tableId)) throw new SyncMutationError(400, 'SYNC_RECORD_INVALID');
    const schema = await requestConditionalNocodbRest({ method: 'GET', path: `/api/v2/meta/tables/${tableId}` });
    return validateConditionalSchema(schema, { tableId, baseId: process.env.NOCODB_BASE_ID });
  },
  readRecord: async (tableId, recordId) => {
    if (!conditionalTables.includes(tableId) || !Number.isSafeInteger(recordId) || recordId <= 0) {
      throw new SyncMutationError(400, 'SYNC_RECORD_INVALID');
    }
    const params = new URLSearchParams({ where: `(Id,eq,${recordId})`, limit: '2' });
    const result = await requestConditionalNocodbRest({ method: 'GET',
      path: `/api/v2/tables/${tableId}/records?${params}` });
    if (!Array.isArray(result?.list) || result.list.length > 1 ||
        (result.list.length && Number(result.list[0].Id) !== recordId)) {
      throw new SyncMutationError(503, 'SYNC_RECORD_READ_INVALID');
    }
    return result.list[0] ?? null;
  },
};
const guardedMutation = conditionalWriter ? createGuardedMutation({ ...guardedMutationOptions, preferLocal: true }) : null;
const strictCollectionMutation = conditionalWriter ? createGuardedMutation({ ...guardedMutationOptions, preferLocal: false }) : null;
const housingVisitMutation = conditionalWriter ? createGuardedMutation({
  ...guardedMutationOptions,
  writer: createJournaledHousingWriter({
    directory: path.join(DATA_DIR_PATH, 'housing-write-journal'),
    writer: conditionalWriter,
    readRecord: guardedMutationOptions.readRecord,
  }),
  preferLocal: false,
}) : null;
const changesCollection = (tableId, body) => {
  const keys = tableId === TABLES.beneficiaires ? ['occupants', 'dependenceTxt']
    : tableId === TABLES.logements ? ['roomsBreakdown', 'basement', 'rdc', 'floor', 'secondFloor', 'thirdFloor']
    : tableId === TABLES.diagnosticSanitaires ? ['sdbInstances', 'wcInstances'] : [];
  return keys.some(key => Object.hasOwn(body || {}, key));
};

async function applyConditionalSync(req, res, { tableId, record, fields, mapBaseline,
  normalizeObserved, normalizeBaseline, canPromoteDefault }) {
  if (!guardedMutation) return false;
  try {
    const guard = req.body?.concurrency;
    if (guard?.version !== 1 || !guard.baseValues || typeof guard.baseValues !== 'object' ||
        Array.isArray(guard.baseValues)) {
      throw new SyncMutationError(428, 'SYNC_BASELINE_REQUIRED');
    }
    const newHousingPolicy = tableId === TABLES.logements &&
      guard.housingPolicy === 'housing-visit-v1';
    const mutate = newHousingPolicy ? housingVisitMutation
      : changesCollection(tableId, req.body) ? strictCollectionMutation : guardedMutation;
    await mutate({ tableId, recordId: Number(record.id), fields,
      baseFields: await mapBaseline(guard.baseValues), writeId: guard.writeId,
      normalizeObserved, normalizeBaseline, canPromoteDefault,
      actor: req.appUser?.email || req.appUser?.id || null,
      dossierId: tableId === TABLES.dossiers ? field(record, 'uuid_source') || null
        : field(record, 'dossier_id') || null,
      beneficiaryId: tableId === TABLES.beneficiaires ? field(record, 'uuid_source') || null
        : field(record, 'beneficiaire_id') || field(record, 'patient_id') || null,
      authorizeObserved: tableId === TABLES.dossiers
        ? (row) => canAccessDossierRecord(req.appUser, { id: String(record.id), fields: row })
        : undefined,
    });
    return false;
  } catch (error) {
    if (error instanceof ConditionalWriteUncertainError) {
      res.status(503).json({ success: false, error: 'SYNC_WRITE_UNCONFIRMED' });
      return true;
    }
    if (!(error instanceof SyncMutationError)) throw error;
    const observed = error.observed;
    if (error.status === 409) {
      console.warn('[sync-conflict]', {
        code: error.code,
        conflictFields: error.details?.conflicts ?? [],
        retainedFields: error.details?.retainedFields ?? [],
        writeId: error.details?.writeId ?? req.body?.concurrency?.writeId ?? null,
      });
    }
    res.status(error.status).json({ success: false, error: error.code,
      ...(error.status === 409 ? { conflict: true,
        remoteUpdatedAt: observed ? getRecordUpdatedAt({ fields: observed }) : null,
        remoteData: observed,
        conflictFields: error.details?.conflicts ?? [],
        retainedFields: error.details?.retainedFields ?? [],
        writeId: error.details?.writeId ?? req.body?.concurrency?.writeId ?? null,
      } : (error.details ? { details: error.details } : {})),
    });
    return true;
  }
}

const VISIT_RECOMMENDATION_FIELDS = [
  'uuid_source',
  'dossier_id',
  'beneficiaire_id',
  'beneficiaire_prenom',
  'beneficiaire_nom',
  'beneficiaire_nom_complet',
  'dossier_libelle',
  'wiki_item_id',
  'wiki_title',
  'wiki_image_url',
  'wiki_tag',
  'custom_title',
  'note',
  'created_at',
  'updated_at',
];

const asArray = (value) => Array.isArray(value) ? value : [];
const field = (record, name) => record?.fields?.[name];
const firstDefined = (...values) => values.find((value) => value !== undefined);
const stringValue = (value) => value == null ? '' : String(value);
const safeParseJsonArray = (value) => {
  try {
    const parsed = JSON.parse(stringValue(value) || '[]');
    return asArray(parsed).map((entry) => String(entry));
  } catch {
    return [];
  }
};
const normalizeEmail = (value) => String(value || '').trim().toLowerCase();
// Fix critique 2026-05-15 : passe-through pour `undefined`.
//
// AVANT : `nullableString(undefined)` renvoyait `null`, qui passait
// `sanitizeUndefined` (filtre uniquement `undefined`) et écrasait le
// champ en NocoDB à chaque PATCH partiel. Symptôme : dossier Girard
// Suzanne a perdu année construction, année habitation, surface,
// niveaux, etc. parce que chaque PATCH partiel les remettait à null.
//
// APRÈS : `nullableString(undefined)` renvoie `undefined`, donc
// `sanitizeUndefined` le strippe et NocoDB n'écrase rien sur les
// champs absents du payload. Sémantique sain :
//   - field absent du PATCH      → undefined → skip
//   - field présent à null/''    → null → effacement explicite
//   - field présent avec valeur  → string → écriture
const nullableString = (value) => {
  if (value === undefined) return undefined;
  if (value === null || value === '') return null;
  return String(value);
};
const absoluteUrl = (value) => {
  const stringified = String(value || '').trim();
  if (!stringified) return '';
  if (stringified.startsWith('data:')) return stringified;
  if (LOCALHOST_URL_PATTERN.test(stringified)) {
    try {
      const parsed = new URL(stringified);
      const normalizedPath = `${parsed.pathname}${parsed.search}${parsed.hash}`;
      if (APP_PUBLIC_BASE_URL) {
        return `${APP_PUBLIC_BASE_URL}${normalizedPath.startsWith('/') ? normalizedPath : `/${normalizedPath}`}`;
      }
      return `http://127.0.0.1:${port}${normalizedPath.startsWith('/') ? normalizedPath : `/${normalizedPath}`}`;
    } catch {
      // Fall through to generic handling.
    }
  }
  if (/^https?:\/\//i.test(stringified)) {
    if (!APP_PUBLIC_BASE_URL) return stringified;
    try {
      const parsed = new URL(stringified);
      if (PROJECT_VERCEL_HOST_PATTERN.test(parsed.hostname)) {
        const normalizedPath = `${parsed.pathname}${parsed.search}${parsed.hash}`;
        return `${APP_PUBLIC_BASE_URL}${normalizedPath.startsWith('/') ? normalizedPath : `/${normalizedPath}`}`;
      }
    } catch {
      // Keep original absolute URL if parsing fails.
    }
    return stringified;
  }
  const normalizedPath = stringified.startsWith('/') ? stringified : `/${stringified}`;
  if (APP_PUBLIC_BASE_URL) {
    return `${APP_PUBLIC_BASE_URL}${normalizedPath}`;
  }
  return `http://127.0.0.1:${port}${normalizedPath}`;
};
const resolveClientMediaUrl = (value) => {
  const stringified = String(value || '').trim();
  if (!stringified) return '';
  // Data URL `data:image/...;base64,...` (migration 2026-05-06 hors
  // de Vercel Blob) → passe-plat. Sans cette branche, le code finit
  // dans le fallback qui préfixe avec `/`, donnant une URL invalide
  // type `/data:image/...` qui rend la photo profil ininterprétable
  // côté client (symptôme : photo qui clignote puis disparaît).
  if (stringified.startsWith('data:')) return stringified;
  if (LOCALHOST_URL_PATTERN.test(stringified)) {
    try {
      const parsed = new URL(stringified);
      return `${parsed.pathname}${parsed.search}${parsed.hash}`;
    } catch {
      return stringified.replace(/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?/i, '');
    }
  }
  if (/^https?:\/\//i.test(stringified)) return stringified;
  return stringified.startsWith('/') ? stringified : `/${stringified}`;
};
const withTimeout = async (promiseFactory, timeoutMs = 5000) => {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await promiseFactory(controller.signal);
  } finally {
    clearTimeout(timeout);
  }
};
const toNumber = (value) => {
  if (value == null || value === '') return undefined;
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : undefined;
};
const toBool = (value) => {
  if (typeof value === 'boolean') return value;
  if (value == null) return false;
  return ['true', '1', 'yes', 'oui', 'x'].includes(String(value).trim().toLowerCase());
};
// Variante nullable : renvoie null si la valeur NocoDB est null/'' (= non
// renseigné), sinon le bool normal. Utilisé pour les champs où l'ergo
// doit pouvoir laisser « non répondu » (cf. acces_facile_rue côté
// accessibility_tab Flutter et le validateur de pré-génération PDF).
const toBoolOrNull = (value) => {
  if (value == null || value === '') return null;
  return toBool(value);
};
// Fix critique 2026-05-15 — cf. nullableString : passe-through pour
// `undefined` afin que les PATCH partiels n'écrasent pas les booléens.
// `boolText(undefined)` renvoyait `"false"` (String(Boolean(undefined)))
// → tout PATCH partiel mettait tous les booléens absents à false en
// NocoDB. Symptôme : chauffage gaz coché côté app mais "false" en base
// parce qu'un PATCH ultérieur sur une autre catégorie a refait passer
// le champ à false.
const boolText = (value) => {
  if (value === undefined) return undefined;
  return String(Boolean(value));
};
// Variante qui préserve `null` (distinct de `undefined` pour
// `sanitizeUndefined`). Utilisée pour les champs nullables côté
// Flutter (acces_facile_rue + portes SDB/WC depuis refonte
// 2026-05-16) : on envoie `null` explicite à NocoDB pour clear la
// case (= « non renseigné »), vs `undefined` qui = « ne pas
// toucher », vs `"true"`/`"false"`.
const boolTextOrNull = (value) => {
  if (value === undefined) return undefined;
  if (value === null) return null;
  return String(Boolean(value));
};
const httpError = (statusCode, message) => Object.assign(new Error(message), { statusCode });

/**
 * Validate that a binary buffer represents a COMPLETE image (correct
 * end-of-file marker). Returns `null` if valid, or a descriptive error
 * string if truncated/corrupt. Used to reject silent uploads of broken
 * images that would otherwise be cached on NocoDB and silently truncated
 * forever.
 *
 * Bug rapporté 2026-05-07 — un PNG uploadé depuis macOS a fini stocké à
 * exactement 1 MiB (1024×1024 bytes) sur NocoDB, sans bloc IEND, donc
 * Safari iPad PWA l'affichait avec la moitié inférieure en gris.
 * Probablement une coupure côté Vercel Edge ou browser FileReader.
 * Sans validation côté serveur, l'utilisateur ne s'aperçoit du problème
 * qu'au moment où un autre device essaie de l'afficher (trop tard).
 *
 * Couvre PNG (`IEND` chunk = 0x49 0x45 0x4E 0x44 0xAE 0x42 0x60 0x82 sur
 * 8 bytes finaux après les 4 bytes de longueur=0) et JPEG (EOI marker
 * `FF D9` sur 2 bytes finaux). Pour les autres formats (WebP, HEIC, GIF,
 * BMP) on vérifie juste la signature de tête, faute de marqueur EOF
 * standard simple.
 */
const validateImageBufferIsComplete = (buffer, hintedMimeType = '') => {
  if (!Buffer.isBuffer(buffer) || buffer.length === 0) {
    return 'Buffer vide';
  }
  const mt = String(hintedMimeType || '').toLowerCase();

  // PNG : 89 50 4E 47 0D 0A 1A 0A en tête + 00 00 00 00 49 45 4E 44 AE 42 60 82 en queue
  if (
    buffer[0] === 0x89 && buffer[1] === 0x50 && buffer[2] === 0x4E && buffer[3] === 0x47
    && buffer[4] === 0x0D && buffer[5] === 0x0A && buffer[6] === 0x1A && buffer[7] === 0x0A
  ) {
    if (buffer.length < 12) return 'PNG trop court';
    const tail = buffer.subarray(buffer.length - 12);
    const expected = Buffer.from([
      0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44,
      0xAE, 0x42, 0x60, 0x82,
    ]);
    if (!tail.equals(expected)) {
      return 'PNG tronqué (bloc IEND manquant)';
    }
    return null;
  }

  // JPEG : FF D8 FF en tête + FF D9 en queue
  if (buffer[0] === 0xFF && buffer[1] === 0xD8 && buffer[2] === 0xFF) {
    if (buffer.length < 4) return 'JPEG trop court';
    const tail = buffer.subarray(buffer.length - 2);
    if (tail[0] !== 0xFF || tail[1] !== 0xD9) {
      return 'JPEG tronqué (marqueur EOI 0xFFD9 manquant)';
    }
    return null;
  }

  // GIF, WebP, BMP, HEIC : on vérifie juste la signature de tête. Pas
  // de marqueur EOF universellement simple.
  if (buffer[0] === 0x47 && buffer[1] === 0x49 && buffer[2] === 0x46) return null; // GIF
  if (
    buffer.length >= 12
    && buffer[0] === 0x52 && buffer[1] === 0x49 && buffer[2] === 0x46 && buffer[3] === 0x46
    && buffer[8] === 0x57 && buffer[9] === 0x45 && buffer[10] === 0x42 && buffer[11] === 0x50
  ) {
    return null; // WebP
  }
  if (buffer[0] === 0x42 && buffer[1] === 0x4D) return null; // BMP
  if (
    buffer.length >= 12
    && buffer[4] === 0x66 && buffer[5] === 0x74 && buffer[6] === 0x79 && buffer[7] === 0x70
  ) {
    return null; // HEIC/HEIF
  }

  // Pas une image — laisse passer (PDF, autres docs validés ailleurs).
  if (mt.startsWith('image/')) {
    return 'Format image non reconnu (signature inconnue)';
  }
  return null;
};
const normalizeOccupation = (label) => label?.startsWith('Usufruitier') ? 'Usufruitier' : (label || '');

const parseOccupantsJson = (rawValue) => {
  const source = stringValue(rawValue).trim();
  if (!source) return [];
  try {
    const parsed = JSON.parse(source);
    if (!Array.isArray(parsed)) return [];
    return parsed
      .filter((entry) => entry && typeof entry === 'object')
      .map((entry) => ({
        firstName: stringValue(entry.firstName).trim(),
        lastName: stringValue(entry.lastName).trim(),
        ...(Object.hasOwn(entry, 'gender') && entry.gender != null
          ? { gender: ['Homme', 'Femme'].includes(entry.gender) ? entry.gender : '' } : {}),
        ...(Object.hasOwn(entry, 'maidenName')
          ? { maidenName: stringValue(entry.maidenName).trim() } : {}),
        ...(typeof entry.fiscalRevenue === 'number' && Number.isFinite(entry.fiscalRevenue)
          ? { fiscalRevenue: entry.fiscalRevenue } : {}),
        birthDate: stringValue(entry.birthDate).trim(),
        ...(Object.hasOwn(entry, 'apaDetails') ? { apaDetails: stringValue(entry.apaDetails).trim() } : {}),
        ...(Object.hasOwn(entry, 'invalidityDetails') ? { invalidityDetails: stringValue(entry.invalidityDetails).trim() } : {}),
        ...(Object.hasOwn(entry, 'fiscalReferenceYear') ? { fiscalReferenceYear: stringValue(entry.fiscalReferenceYear).trim() } : {}),
        apa: Boolean(entry.apa),
        // GIR (Groupe Iso-Ressources) — sélectionné dans l'onglet
        // bénéficiaire quand `apa` est true. Doit être préservé sinon le
        // PDF affiche « Oui » sans le numéro de GIR (bug 2026-04-29).
        apaGir: stringValue(entry.apaGir).trim(),
        invalidity: Boolean(entry.invalidity),
        invalidityTxt: stringValue(entry.invalidityTxt).trim(),
        homeHelp: Boolean(entry.homeHelp),
        homeHelpTxt: stringValue(entry.homeHelpTxt).trim(),
        dependenceTxt: stringValue(entry.dependenceTxt).trim(),
        numeroSecuriteSociale: stringValue(entry.numeroSecuriteSociale).trim(),
        caisseRetraitePrincipale: stringValue(entry.caisseRetraitePrincipale).trim(),
        caissesRetraiteComplementaires: stringValue(entry.caissesRetraiteComplementaires).trim(),
      }));
  } catch {
    return [];
  }
};
const filterValue = (value) => `"${String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
const unwrapRecordFields = (record) => (
  record && typeof record === 'object' && record.fields && typeof record.fields === 'object'
    ? record.fields
    : record
);

const refLabel = (record) => {
  if (record == null) return '';
  if (typeof record === 'string' || typeof record === 'number') return String(record);
  if (Array.isArray(record)) {
    for (const entry of record) {
      const label = refLabel(entry);
      if (label) return label;
    }
    return '';
  }

  const source = unwrapRecordFields(record);
  if (!source || typeof source !== 'object') return '';
  if (source.libelle) return String(source.libelle);
  if (source.nom && source.prenom) return `${source.prenom} ${source.nom}`.trim();
  if (source.nom) return String(source.nom);
  if (source.prenom) return String(source.prenom);
  if (source.title) return String(source.title);
  if (source.name) return String(source.name);
  return '';
};

const groupBy = (records, key) => {
  const map = new Map();
  for (const record of records) {
    const value = field(record, key);
    if (value == null || value === '') continue;
    const normalized = String(value);
    if (!map.has(normalized)) map.set(normalized, []);
    map.get(normalized).push(record);
  }
  return map;
};

const findByUuidSource = (records, sourceId) => records.find((record) => field(record, 'uuid_source') === sourceId);
const findByFieldValue = (records, fieldName, value) => records.find((record) => field(record, fieldName) === value);
const findByRecordId = (records, recordId) => records.find((record) => String(record.id) === String(recordId));
const latestByFieldValue = (records, fieldName, value) => latestRecord(
  records.filter((record) => String(field(record, fieldName) ?? '') === String(value ?? ''))
);
const getRecordUpdatedAt = (record) => {
  const raw = field(record, 'updated_at') || field(record, 'UpdatedAt') || field(record, 'created_at') || field(record, 'CreatedAt');
  return raw ? new Date(raw).toISOString() : null;
};
const getWorkspaceUpdatedAt = (...records) => {
  const timestamps = records
    .map(getRecordUpdatedAt)
    .filter(Boolean)
    .map((value) => new Date(value).getTime())
    .filter(Number.isFinite);
  if (timestamps.length === 0) return null;
  return new Date(Math.max(...timestamps)).toISOString();
};
function recoverLegacySync(req, res, record, fields, baseFields = {}, options = {}) {
  if (!record) return false;
  if (typeof req.body?.expectedUpdatedAt !== 'string'
      || !/^\d{4}-\d{2}-\d{2}[T ](?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(req.body.expectedUpdatedAt)
      || !Number.isFinite(Date.parse(req.body.expectedUpdatedAt))
      || new Date(`${req.body.expectedUpdatedAt.slice(0, 10)}T00:00:00Z`).toISOString().slice(0, 10)
        !== req.body.expectedUpdatedAt.slice(0, 10)) return false;
  const updatedAt = options.updatedAt || getRecordUpdatedAt(record);
  const outcome = inspectLegacyRecovery({ guard: req.body?.concurrency,
    fields, baseFields, observed: unwrapRecordFields(record), updatedAt,
    equals: options.equals });
  if (outcome === 'replay') {
    res.json({ success: true, error: null, data: { updatedAt, ...options.identity } });
    return true;
  }
  if (outcome === 'conflict') {
    res.status(409).json({ conflict: true, error: 'SYNC_FIELD_CONFLICT',
      remoteUpdatedAt: updatedAt, remoteData: unwrapRecordFields(record) });
    return true;
  }
  return false;
}
const sendConflictIfStale = (req, res, record) => {
  const expectedRaw = req.body?.expectedUpdatedAt || req.get('If-Unmodified-Since');
  if (!expectedRaw) return false;

  const remoteUpdatedAt = getRecordUpdatedAt(record);
  if (!remoteUpdatedAt) return false;

  const expectedTime = new Date(expectedRaw).getTime();
  const remoteTime = new Date(remoteUpdatedAt).getTime();
  if (isNaN(expectedTime) || isNaN(remoteTime)) return false;

  if (remoteTime > expectedTime) {
    const remoteData = {};
    if (record?.fields) {
      for (const [key, value] of Object.entries(record.fields)) {
        remoteData[key] = value;
      }
    }
    res.status(409).json({ conflict: true, remoteUpdatedAt, remoteData });
    return true;
  }
  return false;
};
const normalizeLabelForMatch = (value) => String(value || '')
  .normalize('NFD')
  .replace(/[\u0300-\u036f]/g, '')
  .toLowerCase()
  .replace(/['’`()/-]/g, ' ')
  .replace(/\s+/g, ' ')
  .trim();
const findByLabel = (records, value) => {
  if (!value) return undefined;
  const normalized = normalizeLabelForMatch(value);
  if (!normalized) return undefined;
  return records.find((record) => normalizeLabelForMatch(refLabel(record)) === normalized)
    || records.find((record) => normalizeLabelForMatch(refLabel(record)).startsWith(normalized));
};
const normalizeCommuneKey = (value) => String(value || '')
  .normalize('NFD')
  .replace(/[\u0300-\u036f]/g, '')
  .toLowerCase()
  .replace(/['’`-]/g, ' ')
  .replace(/\s+/g, ' ')
  .trim();
const findCommuneMatch = (records, city, zipCode) => {
  const normalizedCity = normalizeCommuneKey(city);
  const normalizedZip = String(zipCode || '').trim();

  if (normalizedCity && normalizedZip) {
    const exact = records.find((record) =>
      normalizeCommuneKey(field(record, 'nom')) === normalizedCity
      && String(field(record, 'code_postal') || '').trim() === normalizedZip
    );
    if (exact) return exact;
  }

  if (normalizedCity) {
    const byCity = records.find((record) => normalizeCommuneKey(field(record, 'nom')) === normalizedCity);
    if (byCity) return byCity;
    const byCityStartsWith = records.find((record) => normalizeCommuneKey(field(record, 'nom')).startsWith(normalizedCity));
    if (byCityStartsWith) return byCityStartsWith;
  }

  if (normalizedZip) {
    const byZip = records.filter((record) => String(field(record, 'code_postal') || '').trim() === normalizedZip);
    if (byZip.length === 1) return byZip[0];
  }

  return undefined;
};
const resolveCommuneMatch = async (city, zipCode, fallbackRecords = []) => {
  return findCommuneMatch(fallbackRecords, city, zipCode);
};
const specialMemberProfile = (email) => MEMBER_PROFILES[normalizeEmail(email)];
const splitDisplayName = (displayName) => {
  const parts = String(displayName || '').trim().split(/\s+/).filter(Boolean);
  if (parts.length === 0) return { prenom: '', nom: '' };
  if (parts.length === 1) return { prenom: parts[0], nom: '' };
  return { prenom: parts.slice(0, -1).join(' '), nom: parts.at(-1) };
};
const randomSecret = (size = 48) => crypto.randomBytes(size).toString('base64url');
const hashPassword = (password, salt) => crypto.scryptSync(String(password), salt, 64).toString('hex');
const PASSWORD_POLICY = Object.freeze({
  minLength: 14,
  maxLength: 128,
});
const PASSWORD_LOWER_RE = /[a-z]/;
const PASSWORD_UPPER_RE = /[A-Z]/;
const PASSWORD_DIGIT_RE = /\d/;
const PASSWORD_SYMBOL_RE = /[^A-Za-z0-9]/;
const resolveCredentialSessionVersion = (credentials, secret) => {
  const numericVersion = Number(credentials?.sessionVersion) || 0;
  const passwordMarker = stringValue(credentials?.nocoPasswordChecksum || credentials?.passwordHash || '');
  const passwordFingerprint = crypto.createHmac('sha256', secret)
    .update(passwordMarker || 'no-password-marker')
    .digest('base64url');
  return `${numericVersion}:${passwordFingerprint}`;
};
const validatePasswordPolicy = (password) => {
  const value = String(password || '');
  const missing = [];
  if (value.length < PASSWORD_POLICY.minLength) missing.push(`au moins ${PASSWORD_POLICY.minLength} caractères`);
  if (value.length > PASSWORD_POLICY.maxLength) missing.push(`au maximum ${PASSWORD_POLICY.maxLength} caractères`);
  if (!PASSWORD_LOWER_RE.test(value)) missing.push('une minuscule');
  if (!PASSWORD_UPPER_RE.test(value)) missing.push('une majuscule');
  if (!PASSWORD_DIGIT_RE.test(value)) missing.push('un chiffre');
  if (!PASSWORD_SYMBOL_RE.test(value)) missing.push('un caractère spécial');
  return {
    valid: missing.length === 0,
    error: missing.length === 0 ? null : `Le mot de passe doit contenir ${missing.join(', ')}.`,
  };
};
const assertPasswordPolicy = (password) => {
  const result = validatePasswordPolicy(password);
  if (!result.valid) throw httpError(400, result.error);
};
const pickPasswordChar = (alphabet) => alphabet[crypto.randomInt(alphabet.length)];
const shufflePasswordChars = (chars) => {
  for (let index = chars.length - 1; index > 0; index -= 1) {
    const swapIndex = crypto.randomInt(index + 1);
    [chars[index], chars[swapIndex]] = [chars[swapIndex], chars[index]];
  }
  return chars;
};
const generatePassword = () => {
  const lower = 'abcdefghijkmnopqrstuvwxyz';
  const upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  const digits = '23456789';
  const symbols = '!@#$%?*-_+=';
  const all = `${lower}${upper}${digits}${symbols}`;
  const chars = [
    pickPasswordChar(lower),
    pickPasswordChar(upper),
    pickPasswordChar(digits),
    pickPasswordChar(symbols),
    ...Array.from({ length: 16 }, () => pickPasswordChar(all)),
  ];
  return shufflePasswordChars(chars).join('');
};
const writeMemberPasswordToNoco = async (member, password) => {
  const recordId = stringValue(member?.ergoRecordId).trim();
  if (!recordId) {
    throw httpError(409, 'Impossible de modifier ce mot de passe : membre absent de NocoDB');
  }
  const credential = buildPasswordCredential(password);
  await updateRecord(TABLES.ergotherapeutes, recordId, {
    mot_de_passe: credential.serialized,
  });
  return credential;
};
const storeMemberCredentials = (store, {
  email,
  password,
  credential = null,
  displayName = '',
  role = 'ERGO',
  profilePhotoUrl = '',
}) => {
  const normalizedEmail = normalizeEmail(email);
  if (!normalizedEmail) throw httpError(400, 'Email manquant');
  const resolvedCredential = credential || buildPasswordCredential(password);
  const existing = store.users[normalizedEmail] || {};
  const nextSessionVersion = (Number(existing.sessionVersion) || 0) + 1;
  store.users[normalizedEmail] = {
    ...existing,
    salt: resolvedCredential.salt,
    passwordHash: resolvedCredential.hash,
    nocoPasswordSalt: resolvedCredential.salt,
    nocoPasswordHash: resolvedCredential.hash,
    nocoPasswordChecksum: resolvedCredential.checksum,
    sessionVersion: nextSessionVersion,
    createdAt: existing.createdAt || new Date().toISOString(),
    profilePhotoUrl: existing.profilePhotoUrl || profilePhotoUrl || '',
  };
  store.pendingCredentials[normalizedEmail] = {
    displayName,
    role,
    createdAt: new Date().toISOString(),
  };
};
const encodeBase64Url = (payload) => Buffer.from(JSON.stringify(payload)).toString('base64url');
const decodeBase64Url = (payload) => JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
const decodeLocalAuthEmail = (token) => {
  if (!String(token || '').startsWith(LOCAL_SESSION_TOKEN_PREFIX)) return null;
  const rawPayload = String(token).slice(LOCAL_SESSION_TOKEN_PREFIX.length).trim();
  if (!rawPayload) return null;
  try {
    return Buffer.from(rawPayload, 'base64').toString('utf8');
  } catch {
    return rawPayload;
  }
};
const getTokenFromRequest = (req) => {
  const header = req.get('authorization') || '';
  if (header.toLowerCase().startsWith('bearer ')) {
    return header.slice(7).trim();
  }
  return String(req.get('x-app-session') || '').trim();
};
const timingSafeStringEqual = (left, right) => {
  const leftBuffer = Buffer.from(String(left || ''));
  const rightBuffer = Buffer.from(String(right || ''));
  return leftBuffer.length === rightBuffer.length
    && crypto.timingSafeEqual(leftBuffer, rightBuffer);
};
const LOGIN_RATE_LIMIT_WINDOW_MS = 15 * 60 * 1000;
const LOGIN_RATE_LIMIT_MAX_FAILURES = 8;
const LOGIN_RATE_LIMIT_MAX_IP_FAILURES = 40;
const loginFailureBuckets = new Map();
let loginRateLimitLastCleanup = 0;
const loginClientIp = (req) => {
  const forwardedFor = String(req.headers['x-forwarded-for'] || '').split(',', 1)[0].trim();
  return forwardedFor || req.ip || req.socket?.remoteAddress || 'unknown-ip';
};
const loginRateLimitKey = (req, email) =>
  `account:${loginClientIp(req)}:${normalizeEmail(email) || 'unknown-email'}`;
const loginIpRateLimitKey = (req) => `ip:${loginClientIp(req)}`;
const pruneLoginFailureBuckets = (now) => {
  if (
    now - loginRateLimitLastCleanup < 60_000
    && loginFailureBuckets.size < 5000
  ) {
    return;
  }
  for (const [key, bucket] of loginFailureBuckets.entries()) {
    if (bucket.resetAt <= now) loginFailureBuckets.delete(key);
  }
  loginRateLimitLastCleanup = now;
};
const getLoginFailureBucketByKey = (key) => {
  const now = Date.now();
  pruneLoginFailureBuckets(now);
  const current = loginFailureBuckets.get(key);
  if (!current || current.resetAt <= now) {
    const fresh = { key, count: 0, resetAt: now + LOGIN_RATE_LIMIT_WINDOW_MS };
    loginFailureBuckets.set(key, fresh);
    return fresh;
  }
  return current;
};
const getLoginFailureBuckets = (req, email) => ({
  account: getLoginFailureBucketByKey(loginRateLimitKey(req, email)),
  ip: getLoginFailureBucketByKey(loginIpRateLimitKey(req)),
});
const isLoginRateLimited = (buckets) =>
  (
    buckets.account.count >= LOGIN_RATE_LIMIT_MAX_FAILURES
    || buckets.ip.count >= LOGIN_RATE_LIMIT_MAX_IP_FAILURES
  )
  && Math.max(buckets.account.resetAt, buckets.ip.resetAt) > Date.now();
const recordLoginFailure = (bucket) => {
  bucket.count += 1;
  loginFailureBuckets.set(bucket.key, bucket);
};
const recordLoginFailures = (buckets) => {
  recordLoginFailure(buckets.account);
  recordLoginFailure(buckets.ip);
};
const clearLoginFailures = (req, email) => {
  loginFailureBuckets.delete(loginRateLimitKey(req, email));
};
const DUMMY_PASSWORD_CREDENTIAL = buildPasswordCredential(
  crypto.randomBytes(32).toString('base64url'),
);
const uploadOwnerKeyForUser = (user) => `user:${normalizeEmail(user?.email)}`;
const syntheticBeneficiaryId = (recordId) => `nocodb-beneficiaire-${recordId}`;
const parseSyntheticBeneficiaryId = (value) => {
  const match = String(value || '').match(/^nocodb-beneficiaire-(\d+)$/);
  return match ? Number(match[1]) : null;
};
const mobileSyncStore = createMobileSyncStore({ absoluteUrl, preferLocal: true });
const deriveBeneficiaryAppId = ({ beneficiaryRecord, dossierRecords = [], housingRecords = [], contextRecords = [], infoRecords = [] }) => {
  const relatedExternalId = [
    field(selectDossierRecord(dossierRecords), 'patient_id'),
    latestRecord(housingRecords) ? field(latestRecord(housingRecords), 'beneficiaire_id') : undefined,
    latestRecord(contextRecords) ? field(latestRecord(contextRecords), 'beneficiaire_id') : undefined,
    latestRecord(infoRecords) ? field(latestRecord(infoRecords), 'beneficiaire_id') : undefined,
  ].find(Boolean);

  return String(relatedExternalId || syntheticBeneficiaryId(beneficiaryRecord.id));
};
const resolveBeneficiaryRecord = ({ beneficiaires, dossiers = [], logements = [], contextes = [], infosAdmin = [], appBeneficiaryId }) => {
  const syntheticId = parseSyntheticBeneficiaryId(appBeneficiaryId);
  if (syntheticId != null) {
    return findByRecordId(beneficiaires, syntheticId);
  }

  const linkedRecord = selectDossierByField(dossiers, 'patient_id', appBeneficiaryId)
    || selectDossierByField(dossiers, 'uuid_source', appBeneficiaryId)
    || latestByFieldValue(logements, 'beneficiaire_id', appBeneficiaryId)
    || latestByFieldValue(contextes, 'beneficiaire_id', appBeneficiaryId)
    || latestByFieldValue(infosAdmin, 'beneficiaire_id', appBeneficiaryId);

  if (!linkedRecord) {
    return undefined;
  }

  return findByRecordId(beneficiaires, field(linkedRecord, 'beneficiaires_id'));
};

const parseChecklistDone = (contextRecord) => {
  if (!contextRecord) {
    return { done: false, checklist: AUTONOMY_ITEMS.map((name) => ({ name, checked: false })), occupants: [] };
  }

  const rawOccupantsJson = stringValue(field(contextRecord, 'occupants_json')).trim();
  if (rawOccupantsJson) {
    try {
      const parsed = JSON.parse(rawOccupantsJson);
      if (Array.isArray(parsed) && parsed.length > 0) {
        const normalizedOccupants = parsed
          .filter((entry) => entry && typeof entry === 'object')
          .map((entry) => ({
            medical: {
              pathology: stringValue(entry?.medical?.pathology),
              followUp: stringValue(entry?.medical?.followUp),
              sensory: stringValue(entry?.medical?.sensory),
              heightCm: stringValue(entry?.medical?.heightCm),
              weightKg: stringValue(entry?.medical?.weightKg),
            },
            autonomyDone: Boolean(entry?.autonomyDone),
            autonomy: normalizeAutonomyChecklist(entry?.autonomy),
            // Pull du 3e état autonomie « ! » (cf. push dans
            // upsertContexte). Permet à Flutter de relire la coche
            // attention au prochain hydrate du dossier.
            attention: normalizeAutonomyChecklist(entry?.attention),
            humanHelp: normalizeAutonomyChecklist(entry?.humanHelp),
          }));
        const primary = normalizedOccupants[0];
        const checklist = primary?.autonomy || AUTONOMY_ITEMS.map((name) => ({ name, checked: false }));
        return {
          done: Boolean(primary?.autonomyDone) || checklist.some((item) => item.checked),
          checklist,
          occupants: normalizedOccupants,
        };
      }
    } catch {
      // Ignore malformed legacy payloads and fall back to column-based parsing.
    }
  }

  const values = {
    'Déplacements/transferts': toBool(field(contextRecord, 'aide_technique_deplacement')) || toBool(field(contextRecord, 'utilise_fauteuil')) || toBool(field(contextRecord, 'utilise_canne')) || toBool(field(contextRecord, 'utilise_deambulateur')),
    'Escaliers': Boolean(field(contextRecord, 'difficultes_escalier')),
    'Conduite automobile': Boolean(field(contextRecord, 'restrictions_conduite')),
    'Transports en commun': false,
    'Toilette/habillage': Boolean(field(contextRecord, 'autonomie_toilette')),
    'Continence': false,
    'Repas (y compris courses)': Boolean(field(contextRecord, 'autonomie_repas')),
    'Tâches ménagères': Boolean(field(contextRecord, 'autonomie_menage')),
    'Démarches admin': Boolean(field(contextRecord, 'autonomie_demarches_admin')),
    'Cognition': false,
    'Communication': false,
  };

  const checklist = AUTONOMY_ITEMS.map((name) => ({ name, checked: Boolean(values[name]) }));
  return { done: checklist.some((item) => item.checked), checklist, occupants: [] };
};

const safeSlug = (value, fallback = 'item') => {
  const normalized = String(value || '')
    .trim()
    .replace(/[^a-z0-9._-]+/gi, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '')
    .toLowerCase();
  return normalized || fallback;
};

const buildRetirementFundLogoDataUri = (name) => {
  const label = stringValue(name).trim() || 'Caisse';
  const initials = label
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0]?.toUpperCase() || '')
    .join('') || 'CR';
  const svg = `
    <svg xmlns="http://www.w3.org/2000/svg" width="240" height="160" viewBox="0 0 240 160" role="img" aria-label="${label}">
      <defs>
        <linearGradient id="g" x1="0%" y1="0%" x2="100%" y2="100%">
          <stop offset="0%" stop-color="#907CA1" />
          <stop offset="100%" stop-color="#554A63" />
        </linearGradient>
      </defs>
      <rect width="240" height="160" rx="28" fill="url(#g)" />
      <circle cx="198" cy="40" r="16" fill="rgba(255,255,255,0.18)" />
      <circle cx="42" cy="124" r="18" fill="rgba(255,255,255,0.12)" />
      <text x="120" y="96" text-anchor="middle" font-family="Arial, sans-serif" font-size="52" font-weight="700" fill="#ffffff">${initials}</text>
    </svg>
  `.trim();
  return `data:image/svg+xml;charset=UTF-8,${encodeURIComponent(svg)}`;
};

const normalizeRetirementFundPayload = (fund) => {
  const normalizedName = stringValue(fund?.name).trim();
  return {
    id: stringValue(fund?.id).trim() || `custom-${crypto.randomUUID()}`,
    name: normalizedName,
    phone: stringValue(fund?.phone).trim(),
    audience: stringValue(fund?.audience).trim(),
    requestMethod: stringValue(fund?.requestMethod).trim(),
    requestDelay: stringValue(fund?.requestDelay).trim(),
    aidAmount: stringValue(fund?.aidAmount).trim(),
    therapistNote: stringValue(fund?.therapistNote).trim(),
    website: stringValue(fund?.website).trim(),
    logoUrl: stringValue(fund?.logoUrl).trim(),
    lastEditedAt: fund?.lastEditedAt || null,
    lastEditedBy: stringValue(fund?.lastEditedBy).trim(),
  };
};

const buildRetirementFundResponse = (fund) => {
  const meta = getRetirementFundMeta(fund?.name || '');
  const normalized = normalizeRetirementFundPayload(fund);
  return {
    ...normalized,
    name: normalized.name || meta?.displayName || '',
    phone: normalized.phone || meta?.contactPhone || '',
    audience: normalized.audience || meta?.audience || '',
    requestMethod: normalized.requestMethod || meta?.requestMethod || 'Procédure à confirmer auprès de l’organisme.',
    requestDelay: normalized.requestDelay || meta?.requestDelay || 'Délai à confirmer.',
    aidAmount: normalized.aidAmount || meta?.aidAmount || '',
    therapistNote: normalized.therapistNote || meta?.therapistNote || '',
    website: normalized.website || meta?.website || '',
    logoUrl: normalized.logoUrl || meta?.logoUrl || buildRetirementFundLogoDataUri(normalized.name || meta?.displayName || 'Caisse'),
  };
};

const safeFileName = (value, fallback = 'document.bin') => {
  const normalized = String(value || '')
    .trim()
    .replace(/[/\\?%*:|"<>]+/g, '-')
    .replace(/\s+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '');
  return normalized || fallback;
};

const inferExtensionFromMimeType = (mimeType) => ({
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
  'image/gif': 'gif',
  'application/pdf': 'pdf',
})[String(mimeType || '').trim().toLowerCase()] || 'bin';

const safeDecodeUriComponent = (value) => {
  try {
    return decodeURIComponent(String(value || ''));
  } catch {
    return String(value || '');
  }
};

const decodeBase64FilePayload = ({ contentBase64, mimeType }) => {
  const rawValue = String(contentBase64 || '').trim();
  if (!rawValue) {
    throw new Error('Contenu fichier manquant');
  }

  const dataUrlMatch = rawValue.match(/^data:([^;]+);base64,(.+)$/);
  const resolvedMimeType = dataUrlMatch?.[1]?.toLowerCase() || String(mimeType || '').trim().toLowerCase() || 'application/octet-stream';
  const base64Payload = dataUrlMatch?.[2] || rawValue;
  const buffer = Buffer.from(base64Payload, 'base64');

  if (buffer.length === 0) {
    throw new Error('Contenu fichier invalide');
  }

  return {
    mimeType: resolvedMimeType,
    buffer,
  };
};

const mapMedicalContext = (contextRecord) => {
  if (!contextRecord) return undefined;

  const pathology = [field(contextRecord, 'nom_pathologie'), field(contextRecord, 'pathologie_maladie'), field(contextRecord, 'maladie_evolutive')].filter(Boolean).join(' • ');
  const followUp = [field(contextRecord, 'suivi_medical'), field(contextRecord, 'frequence_suivi_medical')].filter(Boolean).join(' • ');
  const sensory = [field(contextRecord, 'deficience_auditive_visuelle'), field(contextRecord, 'deficience_auditive'), field(contextRecord, 'deficience_visuelle')].filter(Boolean).join(' • ');
  const heightCm = stringValue(field(contextRecord, 'taille_approximative')).replace(/[^\d.,]/g, '').replace(',', '.');
  const weightKg = stringValue(field(contextRecord, 'poids_exact')).replace(/[^\d.,]/g, '').replace(',', '.');
  const sizeWeight = [
    heightCm ? `${heightCm} cm` : '',
    weightKg ? `${weightKg} kg` : '',
    field(contextRecord, 'surcharge_pondérale'),
  ].filter(Boolean).join(' • ');

  if (!pathology && !followUp && !sensory && !sizeWeight) {
    return undefined;
  }

  return {
    pathology,
    followUp,
    sensory,
    heightCm,
    weightKg,
    sizeWeight,
  };
};

const AUTH_STORE_KEY = 'auth-store.json';

// Migration 2026-05-06 — auth-store déconnecté de Vercel Blob (cf.
// version helpers.mjs pour le rationale détaillé). Le secret HMAC
// vient maintenant de l'env `AUTH_SESSION_SECRET` (ou `JWT_SECRET`
// pour la compat ascendante), avec fallback dérivé du token NocoDB.
// `_ramAuthStore` cache l'objet store en mémoire pour que les writes
// successifs (changement password, photo) restent cohérents au sein
// d'un même process Node — perdus au cold restart, ce qui est OK
// car les hash NocoDB sont recalculés au boot via loadMemberRegistry.
const STATIC_JWT_SECRET =
    stringValue(process.env.AUTH_SESSION_SECRET).trim()
    || stringValue(process.env.JWT_SECRET).trim();

let _ramAuthStoreLocal = null;

const _isProductionEnv = () => {
  const vercelEnv = stringValue(process.env.VERCEL_ENV).trim().toLowerCase();
  const nodeEnv = stringValue(process.env.NODE_ENV).trim().toLowerCase();
  return vercelEnv === 'production' || nodeEnv === 'production';
};

const _resolveAuthSecret = () => {
  if (STATIC_JWT_SECRET && STATIC_JWT_SECRET.length >= 32) {
    return STATIC_JWT_SECRET;
  }
  // SECURITY 2026-05-15 — Audit P0 #5 : en PRODUCTION, refus de
  // démarrer sans `AUTH_SESSION_SECRET` ≥ 32 chars (cf. helpers.mjs
  // pour le rationale détaillé). Le fallback dérivé du NOCODB_API_TOKEN
  // reste autorisé en dev local UNIQUEMENT.
  if (_isProductionEnv()) {
    const reason = STATIC_JWT_SECRET
      ? `AUTH_SESSION_SECRET trop court (${STATIC_JWT_SECRET.length} chars < 32 requis)`
      : 'AUTH_SESSION_SECRET non défini';
    throw new Error(
      `[auth] ${reason}. `
      + 'Générer un secret aléatoire de 48+ chars (ex: `openssl rand -base64 48`) '
      + 'et le poser dans les variables d\'environnement Vercel/Easypanel.',
    );
  }
  console.warn(
    '[auth] AUTH_SESSION_SECRET non défini — fallback dérivé du token NocoDB. '
    + 'OK en dev local, INTERDIT en prod (le serveur throw au démarrage).',
  );
  const seed = stringValue(process.env.NOCODB_API_TOKEN || 'aidhabitat-fallback');
  return crypto.createHmac('sha256', 'aidhabitat-auth-secret-derivation')
      .update(seed).digest('base64url');
};

const readAuthStore = async () => {
  if (_ramAuthStoreLocal) return _ramAuthStoreLocal;
  _ramAuthStoreLocal = {
    version: 1,
    secret: _resolveAuthSecret(),
    users: {},
    pendingCredentials: {},
  };
  return _ramAuthStoreLocal;
};

const writeAuthStore = async (store) => {
  // Plus de Blob — store conservé en RAM uniquement pour cohérence
  // intra-process. Les hash NocoDB sont recalculés au démarrage via
  // loadMemberRegistry (cf. helpers.mjs `readAuthStore` pour le
  // rationale complet de la migration).
  _ramAuthStoreLocal = store;
};

const readJsonStore = async (storeUrl, fallbackValue) => {
  try {
    const raw = await fs.readFile(storeUrl, 'utf8');
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object') {
      return fallbackValue;
    }
    return parsed;
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
    return fallbackValue;
  }
};

const writeJsonStore = async (storeUrl, payload) => {
  await fs.mkdir(DATA_DIR_URL, { recursive: true });
  await fs.writeFile(storeUrl, JSON.stringify(payload, null, 2));
};

const readDocumentStore = async () => {
  const store = await readJsonStore(DOCUMENT_STORE_URL, { version: 1, documents: [] });
  return {
    version: 1,
    documents: asArray(store.documents),
  };
};

const writeDocumentStore = async (store) => {
  await writeJsonStore(DOCUMENT_STORE_URL, {
    version: 1,
    documents: asArray(store.documents),
  });
};

const readNotePagesStore = async () => {
  const store = await readJsonStore(NOTE_PAGES_STORE_URL, { version: 1, notePages: [] });
  return {
    version: 1,
    notePages: asArray(store.notePages),
  };
};

const writeNotePagesStore = async (store) => {
  await writeJsonStore(NOTE_PAGES_STORE_URL, {
    version: 1,
    notePages: asArray(store.notePages),
  });
};

const readRetirementFundsStore = async () => {
  const store = await readJsonStore(RETIREMENT_FUNDS_STORE_URL, { version: 1, funds: {}, customFunds: [] });
  return {
    version: 1,
    funds: store.funds && typeof store.funds === 'object' ? store.funds : {},
    customFunds: asArray(store.customFunds).map((fund) => normalizeRetirementFundPayload(fund)).filter((fund) => fund.name),
  };
};

const writeRetirementFundsStore = async (store) => {
  await writeJsonStore(RETIREMENT_FUNDS_STORE_URL, {
    version: 1,
    funds: store.funds || {},
    customFunds: asArray(store.customFunds).map((fund) => normalizeRetirementFundPayload(fund)),
  });
};

const normalizeVisitRecommendationItem = (item, wikiMap = new Map()) => {
  const wikiItem = resolveRecommendationWikiItem(item, wikiMap);
  const now = new Date().toISOString();

  return {
    id: stringValue(item?.id).trim() || crypto.randomUUID(),
    wikiItemId: stringValue(wikiItem?.id || item?.wikiItemId).trim(),
    wikiTitle: stringValue(wikiItem?.title || item?.wikiTitle).trim(),
    wikiImageUrl: stringValue(wikiItem?.imageUrl || absoluteUrl(item?.wikiImageUrl)).trim(),
    wikiTag: stringValue(wikiItem?.tags?.[0] || item?.wikiTag).trim(),
    wikiDescription: stringValue(wikiItem?.description || item?.wikiDescription).trim(),
    customTitle: stringValue(item?.customTitle).trim(),
    note: stringValue(item?.note),
    createdAt: item?.createdAt || now,
    updatedAt: now,
  };
};

const readVisitRecommendationsStore = async () => {
  const store = await readJsonStore(VISIT_RECOMMENDATIONS_STORE_URL, { version: 1, dossiers: {} });
  return {
    version: 1,
    dossiers: store.dossiers && typeof store.dossiers === 'object' ? store.dossiers : {},
  };
};

// Fingerprints (ids and hashes, no content) of the latest revisions of each
// dossier's recommendations. A merge reads them to know what a device started
// from; without them it falls back to a merge that never removes anything.
const visitRecommendationsHistoryUrl = (dossierId) => new URL(
  `${crypto.createHash('sha256').update(String(dossierId)).digest('hex')}.json`,
  VISIT_RECOMMENDATIONS_HISTORY_DIR_URL,
);
const visitRecommendationsRevisionHistory = createVisitRecommendationsRevisionHistory({
  read: (dossierId) => readJsonStore(visitRecommendationsHistoryUrl(dossierId), null),
  write: async (dossierId, payload) => {
    const target = fileURLToPath(visitRecommendationsHistoryUrl(dossierId));
    await fs.mkdir(path.dirname(target), { recursive: true });
    const temporary = `${target}.${process.pid}.${Date.now()}.tmp`;
    await fs.writeFile(temporary, JSON.stringify(payload));
    await fs.rename(temporary, target);
  },
});

const writeVisitRecommendationsStore = async (store) => {
  await writeJsonStore(VISIT_RECOMMENDATIONS_STORE_URL, {
    version: 1,
    dossiers: store.dossiers && typeof store.dossiers === 'object' ? store.dossiers : {},
  });
};

const loadBundledWikiItems = async () => {
  if (Array.isArray(bundledWikiItemsCache)) return bundledWikiItemsCache;
  try {
    const raw = await fs.readFile(BUNDLED_WIKI_LIBRARY_PATH, 'utf8');
    const parsed = JSON.parse(raw);
    bundledWikiItemsCache = asArray(parsed?.items);
  } catch {
    bundledWikiItemsCache = [];
  }
  return bundledWikiItemsCache;
};

const readWikiLibraryStore = async ({ requirePrimary = false } = {}) => {
  // Bug fix 2026-05-12 — NocoDB devient la SOURCE PRIMAIRE.
  //
  // Avant ce changement, le filesystem `/tmp/aidhabitat-data/
  // wikiLibraryStatic.json` (éphémère sur Vercel) était la source
  // primaire et NocoDB un mirror "best effort". Conséquence : toute
  // modification (notamment l'ajout d'une 2e description, format JSON
  // array dans la colonne `description`) se perdait au premier cold
  // start Vercel — `/tmp` est purgé entre invocations, et le fallback
  // `bundledItems` (`server/data/wikiLibraryStatic.json` du repo) ne
  // contient que des descriptions plain text.
  //
  // Maintenant on lit NocoDB en premier (où le push du PUT a bien
  // persisté), avec fallback filesystem + bundle si NocoDB est
  // inaccessible. Bonus : on rafraîchit aussi le filesystem en
  // arrière-plan pour que le fallback futur soit propre.
  try {
    const wikiRecords = await queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki });
    if (Array.isArray(wikiRecords) && wikiRecords.length > 0) {
      const items = wikiRecords.map((record) => {
        const item = mapWikiRecordToItem(record);
        return normalizeWikiItemPayload({
          id: String(item.id),
          title: stringValue(item.title),
          description: stringValue(item.description),
          imageUrl: stringValue(item.imageUrl),
          tags: asArray(item.tags).map((tag) => String(tag)),
          category: stringValue(item.category) || 'Autre',
          createdAt: item.createdAt || new Date().toISOString(),
          updatedAt:
            item.updatedAt || item.createdAt || new Date().toISOString(),
        });
      });
      const normalized = { version: 1, items };
      // Best-effort : on persiste aussi côté filesystem pour servir
      // de fallback rapide si NocoDB est temporairement hors service
      // au prochain cycle. Aucune attente — si l'écriture rate, on s'en
      // fout, NocoDB reste source primaire.
      try {
        await writeJsonStore(WIKI_LIBRARY_STORE_URL, normalized);
      } catch (_) {
        // swallow
      }
      return normalized;
    }
    if (requirePrimary) {
      throw new Error('Bibliothèque NocoDB vide pendant la génération du rapport');
    }
  } catch (err) {
    // A fallback copy may lack recently added base64 photos. The report must
    // fail instead of silently producing a PDF with empty illustration cells.
    if (requirePrimary) throw err;
    console.warn(
      '[wiki] NocoDB unavailable, fallback to filesystem/bundle:',
      err?.message || err,
    );
  }

  // Fallback : ancien chemin (filesystem + bundle) — préservé pour
  // les cas où NocoDB est inaccessible OU vide au premier démarrage
  // (premier déploiement, base fresh, etc.).
  const store = await readJsonStore(WIKI_LIBRARY_STORE_URL, { version: 1, items: [] });
  const bundledItems = await loadBundledWikiItems();
  const storedItems = asArray(store.items);
  const hasModernStoredImages = storedItems.some((item) => {
    const imageUrl = stringValue(item?.imageUrl);
    return imageUrl.includes('/wiki-offline/') || imageUrl.includes('/uploads/wiki-library/');
  });
  const seededItems = bundledItems.length > 0 ? bundledItems : WIKI_LIBRARY_SEED;
  const items = storedItems.length > 0 && hasModernStoredImages ? storedItems : seededItems;
  const normalized = {
    version: 1,
    items: items.map((item) => normalizeWikiItemPayload({
      id: String(item.id),
      title: stringValue(item.title),
      description: stringValue(item.description),
      imageUrl: stringValue(item.imageUrl),
      tags: asArray(item.tags).map((tag) => String(tag)),
      category: stringValue(item.category) || 'Autre',
      createdAt: item.createdAt || new Date().toISOString(),
      updatedAt: item.updatedAt || item.createdAt || new Date().toISOString(),
    })),
  };

  if (asArray(store.items).length === 0) {
    await writeJsonStore(WIKI_LIBRARY_STORE_URL, normalized);
  }

  return normalized;
};

const writeWikiLibraryStore = async (store) => {
  await writeJsonStore(WIKI_LIBRARY_STORE_URL, {
    version: 1,
    items: asArray(store.items),
  });
};

const MAX_WIKI_DESCRIPTIONS = 3;

const normalizeWikiDescriptionsValue = (value) => {
  const raw = stringValue(value).trim();
  if (!raw) return '';
  if (raw.startsWith('[')) {
    try {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed)) {
        const clean = parsed
          .map((entry) => stringValue(entry).trim())
          .filter(Boolean)
          .slice(0, MAX_WIKI_DESCRIPTIONS);
        if (clean.length === 0) return '';
        if (clean.length === 1) return clean[0];
        return JSON.stringify(clean);
      }
    } catch {
      // Legacy plain text fallback below.
    }
  }
  return raw;
};

const normalizeWikiItemPayload = (item) => ({
  ...item,
  title: stringValue(item.title),
  description: normalizeWikiDescriptionsValue(item.description),
  imageUrl: stringValue(item.imageUrl),
  category: stringValue(item.category) || 'Autre',
  tags: [resolveWikiPrimaryTag(item)],
});

const normalizeLookupKey = (value) => stringValue(value)
  .normalize('NFD')
  .replace(/[\u0300-\u036f]/g, '')
  .toLowerCase()
  .replace(/[^a-z0-9]+/g, ' ')
  .trim();

const mediaFileNameKey = (value) => {
  const raw = stringValue(value).trim();
  if (!raw) return '';

  try {
    const parsed = /^https?:\/\//i.test(raw)
      ? new URL(raw)
      : new URL(raw, APP_PUBLIC_BASE_URL || `http://127.0.0.1:${port}`);
    const fileName = parsed.pathname.split('/').filter(Boolean).at(-1) || '';
    return normalizeLookupKey(decodeURIComponent(fileName));
  } catch {
    const fileName = raw.split(/[/?#]/).filter(Boolean).at(-1) || '';
    return normalizeLookupKey(fileName);
  }
};

const buildWikiRecommendationLookup = (wikiItems = []) => {
  const byId = new Map();
  const byTitle = new Map();
  const byImageFile = new Map();

  for (const wikiItem of wikiItems) {
    const id = stringValue(wikiItem?.id).trim();
    const titleKey = normalizeLookupKey(wikiItem?.title);
    const imageKey = mediaFileNameKey(wikiItem?.imageUrl);
    if (id && !byId.has(id)) byId.set(id, wikiItem);
    if (titleKey && !byTitle.has(titleKey)) byTitle.set(titleKey, wikiItem);
    if (imageKey && !byImageFile.has(imageKey)) byImageFile.set(imageKey, wikiItem);
  }

  return { byId, byTitle, byImageFile, items: wikiItems };
};

const fuzzyMatchWikiItem = (title, wikiItems = []) => {
  const normalizedTitle = normalizeLookupKey(title);
  if (!normalizedTitle || wikiItems.length === 0) return null;
  const sourceTokens = normalizedTitle.split(' ').filter(Boolean);
  if (sourceTokens.length === 0) return null;

  let best = null;
  let bestScore = 0;

  for (const wikiItem of wikiItems) {
    const candidateKey = normalizeLookupKey(wikiItem?.title);
    if (!candidateKey) continue;
    const candidateTokens = candidateKey.split(' ').filter(Boolean);
    if (candidateTokens.length === 0) continue;

    const overlapCount = sourceTokens.filter((token) => candidateTokens.includes(token)).length;
    const tokenScore = overlapCount / sourceTokens.length;
    const prefixBonus = candidateKey.startsWith(sourceTokens[0]) ? 0.1 : 0;
    const score = tokenScore + prefixBonus;
    if (score > bestScore) {
      best = wikiItem;
      bestScore = score;
    }
  }

  return bestScore >= 0.45 ? best : null;
};

const resolveRecommendationWikiItem = (item, lookup) => {
  const byId = lookup?.byId || new Map();
  const byTitle = lookup?.byTitle || new Map();
  const byImageFile = lookup?.byImageFile || new Map();
  const wikiItems = Array.isArray(lookup?.items) ? lookup.items : [];
  const wikiItemId = stringValue(item?.wikiItemId).trim();
  const titleKey = normalizeLookupKey(item?.wikiTitle);
  const imageKey = mediaFileNameKey(item?.wikiImageUrl);

  return byId.get(wikiItemId)
    || byTitle.get(titleKey)
    || byImageFile.get(imageKey)
    || fuzzyMatchWikiItem(item?.wikiTitle, wikiItems)
    || null;
};

const parseWikiContent = (value) => {
  const raw = stringValue(value).trim();
  if (!raw) {
    return { description: '', category: 'Autre', tags: [] };
  }

  try {
    const parsed = JSON.parse(raw);
    return {
      description: stringValue(parsed?.description),
      category: stringValue(parsed?.category) || 'Autre',
      tags: asArray(parsed?.tags).map((tag) => String(tag)),
    };
  } catch {
    return { description: raw, category: 'Autre', tags: [] };
  }
};

const serializeWikiContent = ({ description, category, tags }) => JSON.stringify({
  description: normalizeWikiDescriptionsValue(description),
  category: stringValue(category) || 'Autre',
  tags: asArray(tags).slice(0, 1).map((tag) => String(tag)),
});

const parseJsonArrayField = (value) => {
  const raw = stringValue(value).trim();
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
};

const buildLegacyBathroomInstances = (payload) => {
  const hasLegacyBathroomData = [
    payload?.sdbBaignoire,
    payload?.sdbBacDouche,
    payload?.sdbVasqueSuspendue,
    payload?.sdbVasqueColonne,
    payload?.sdbMeubleVasque,
    payload?.sdbBidet,
    payload?.sdbParoiDouche,
    payload?.sdbSolGlissant,
    payload?.sdbMachineALaver,
    payload?.porteSdbLargeurSuffisante,
    payload?.porteSdbDimension,
    payload?.porteSdbSensAdapte,
  ].some((value) => value !== null && value !== undefined && value !== false && value !== '');

  if (!hasLegacyBathroomData) return [];

  return [{
    id: 'sdb-legacy',
    levelField: payload?.sdbNiveauPiecesVie ? 'rdc' : 'floor',
    levelLabel: payload?.sdbNiveauPiecesVie ? 'RDC' : '1er étage',
    sdbBaignoire: Boolean(payload?.sdbBaignoire),
    sdbBaignoireHauteur: payload?.sdbBaignoireHauteur ?? null,
    sdbBacDouche: Boolean(payload?.sdbBacDouche),
    sdbBacDoucheHauteur: payload?.sdbBacDoucheHauteur ?? null,
    sdbVasqueSuspendue: Boolean(payload?.sdbVasqueSuspendue),
    sdbVasqueSuspendueHauteur: payload?.sdbVasqueSuspendueHauteur ?? null,
    sdbVasqueColonne: Boolean(payload?.sdbVasqueColonne),
    sdbVasqueColonneHauteur: payload?.sdbVasqueColonneHauteur ?? null,
    sdbMeubleVasque: Boolean(payload?.sdbMeubleVasque),
    sdbMeubleVasqueHauteur: payload?.sdbMeubleVasqueHauteur ?? null,
    sdbBidet: Boolean(payload?.sdbBidet),
    sdbBidetHauteur: payload?.sdbBidetHauteur ?? null,
    sdbParoiDouche: Boolean(payload?.sdbParoiDouche),
    sdbParoiDoucheHauteur: payload?.sdbParoiDoucheHauteur ?? null,
    sdbSolGlissant: Boolean(payload?.sdbSolGlissant),
    sdbMachineALaver: Boolean(payload?.sdbMachineALaver),
    sdbMachineALaverHauteur: payload?.sdbMachineALaverHauteur ?? null,
    porteSdbLargeurSuffisante: payload?.porteSdbLargeurSuffisante ?? null,
    porteSdbDimension: payload?.porteSdbDimension ?? null,
    porteSdbSensAdapte: payload?.porteSdbSensAdapte ?? null,
  }];
};

const buildLegacyWcInstances = (payload) => {
  const hasLegacyWcData = [
    payload?.wcCuvetteBonneHauteur,
    payload?.wcCuvetteTropBasse,
    payload?.wcCuvetteTropHaute,
    payload?.wcCuvetteHauteur,
    payload?.wcBarreRelevement,
    payload?.porteWcLargeurSuffisante,
    payload?.porteWcDimension,
    payload?.porteWcSensAdapte,
    payload?.observationEquipementsUtilisation,
  ].some((value) => value !== null && value !== undefined && value !== false && value !== '');

  if (!hasLegacyWcData) return [];

  return [{
    id: 'wc-legacy',
    levelField: payload?.wcNiveau ? 'rdc' : 'floor',
    levelLabel: payload?.wcNiveau ? 'RDC' : '1er étage',
    wcCuvetteBonneHauteur: Boolean(payload?.wcCuvetteBonneHauteur),
    wcCuvetteTropBasse: Boolean(payload?.wcCuvetteTropBasse),
    wcCuvetteTropHaute: Boolean(payload?.wcCuvetteTropHaute),
    wcCuvetteHauteur: payload?.wcCuvetteHauteur ?? null,
    wcBarreRelevement: Boolean(payload?.wcBarreRelevement),
    porteWcLargeurSuffisante: payload?.porteWcLargeurSuffisante ?? null,
    porteWcDimension: payload?.porteWcDimension ?? null,
    porteWcSensAdapte: payload?.porteWcSensAdapte ?? null,
    observationEquipementsUtilisation: stringValue(payload?.observationEquipementsUtilisation),
  }];
};

const mapWikiLibraryItem = (item) => {
  const raw = String(item.imageUrl || '');
  // Migration 2026-05-06 — data URL (image base64 NocoDB) en pass-through.
  let imageUrl;
  if (raw.startsWith('data:')) imageUrl = raw;
  else if (raw.startsWith('/wiki-')) imageUrl = raw;
  else imageUrl = absoluteUrl(item.imageUrl);
  return {
  id: String(item.id),
  title: stringValue(item.title),
  description: stringValue(item.description),
  imageUrl,
  tags: normalizeWikiItemPayload(item).tags,
  category: stringValue(item.category) || 'Autre',
  createdAt: item.createdAt,
  updatedAt: item.updatedAt,
};
};

const mapWikiRecordToItem = (record) => {
  const metadata = parseWikiContent(field(record, 'contenu'));
  const linkedTag = stringValue(field(record, 'wiki_tags')?.fields?.tags);
  const tags = metadata.tags.length > 0
    ? metadata.tags
    : linkedTag ? [linkedTag] : [];

  // Migration 2026-05-06 — la photo est désormais en base64 dans
  // `photo_base64`. La colonne `photos` legacy contient une URL Blob
  // pour les anciennes lignes — on l'utilise en fallback.
  const photoB64 = stringValue(field(record, 'photo_base64')).trim();
  const photoLegacy = stringValue(field(record, 'photos')).trim();
  return mapWikiLibraryItem({
    id: field(record, 'uuid_source') || `wiki-record-${record.id}`,
    title: stringValue(field(record, 'titre')),
    description: metadata.description,
    imageUrl: photoB64 || photoLegacy,
    tags,
    category: metadata.category,
    createdAt: field(record, 'CreatedAt') || new Date().toISOString(),
    updatedAt: field(record, 'UpdatedAt') || field(record, 'CreatedAt') || new Date().toISOString(),
  });
};

const ensureWikiTagsInNocodb = async (tagNames, existingTagRecords = null) => {
  const records = existingTagRecords || await queryAll(TABLES.wikiTags, { fields: FIELD_SETS.wikiTags });
  const normalizedMap = new Map(
    records.map((record) => [stringValue(field(record, 'tags')).trim().toLowerCase(), record]),
  );

  for (const tagName of tagNames) {
    const normalized = stringValue(tagName).trim().toLowerCase();
    if (!normalized || normalizedMap.has(normalized)) continue;
    const created = await createRecord(TABLES.wikiTags, {
      uuid_source: crypto.randomUUID(),
      tags: stringValue(tagName).trim(),
    });
    records.push(created);
    normalizedMap.set(normalized, created);
  }

  return { records, normalizedMap };
};

const WIKI_CLIENT_MUTATION_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,159}$/;

const resolveWikiCreationId = (body) => {
  const supplied = stringValue(body?.clientMutationId).trim();
  if (!supplied) return crypto.randomUUID();
  if (!WIKI_CLIENT_MUTATION_ID_PATTERN.test(supplied)) {
    throw httpError(400, 'Identifiant de création bibliothèque invalide');
  }
  return supplied;
};

const wikiNocodbPayload = (item, primaryTagRecord) => {
  const isDataUrl = String(item.imageUrl || '').startsWith('data:');
  return {
    uuid_source: item.id,
    titre: item.title,
    photos: isDataUrl ? '' : item.imageUrl,
    photo_base64: isDataUrl ? item.imageUrl : '',
    contenu: serializeWikiContent(item),
    wiki_tags_id: primaryTagRecord ? Number(primaryTagRecord.id) : null,
  };
};

const persistWikiItemInNocodb = async ({ operation, item }) => {
  const [wikiRecords, initialTagRecords] = await Promise.all([
    queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki }),
    queryAll(TABLES.wikiTags, { fields: FIELD_SETS.wikiTags }),
  ]);
  const { normalizedMap } = await ensureWikiTagsInNocodb(
    WIKI_FILTER_TAGS,
    initialTagRecords,
  );
  const primaryTag = stringValue(item.tags[0]).trim();
  const primaryTagRecord = primaryTag
    ? normalizedMap.get(primaryTag.toLowerCase())
    : undefined;
  const payload = wikiNocodbPayload({
    ...item,
    imageUrl: await fitWikiImageDataUrl(item.imageUrl),
  }, primaryTagRecord);
  return persistWikiRecord({
    operation,
    itemId: item.id,
    fields: payload,
    initialRecords: wikiRecords,
    readRecords: () => queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki }),
    createRecord: (fields) => createRecord(TABLES.wiki, fields),
    updateRecord: (record, fields) => updateRecord(TABLES.wiki, record.id, fields),
  });
};

const deleteWikiItemInNocodb = async (itemId) => {
  const initialRecords = await queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki });
  return deleteWikiRecord({
    itemId,
    initialRecords,
    readRecords: () => queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki }),
    deleteRecord: (record) => callNocoTool('deleteRecords', {
      tableId: TABLES.wiki,
      records: [{ id: String(record.id) }],
    }),
  });
};

const cleanupWikiTagsInNocodb = async (tagRecords, wikiRecords) => {
  const allowed = new Set(WIKI_FILTER_TAGS.map((tag) => tag.toLowerCase()));
  const wikiTagIdsInUse = new Set(
    wikiRecords.map((record) => String(field(record, 'wiki_tags_id') || '').trim()).filter(Boolean),
  );

  const deletions = tagRecords
    .filter((record) => !allowed.has(stringValue(field(record, 'tags')).trim().toLowerCase()))
    .filter((record) => !wikiTagIdsInUse.has(String(record.id)))
    .map((record) => ({ id: String(record.id) }));

  if (deletions.length > 0) {
    await callNocoTool('deleteRecords', {
      tableId: TABLES.wikiTags,
      records: deletions,
    });
  }
};

const syncLocalWikiStoreToNocodb = async () => {
  const localStore = await readWikiLibraryStore();
  const localItems = localStore.items.map((item) => normalizeWikiItemPayload(item));
  await writeWikiLibraryStore({ version: 1, items: localItems });
  const [wikiRecords, initialTagRecords] = await Promise.all([
    queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki }),
    queryAll(TABLES.wikiTags, { fields: FIELD_SETS.wikiTags }),
  ]);

  const { records: tagRecords, normalizedMap } = await ensureWikiTagsInNocodb(WIKI_FILTER_TAGS, initialTagRecords);
  const wikiByUuid = new Map(
    wikiRecords.map((record) => [stringValue(field(record, 'uuid_source')).trim(), record]),
  );

  for (const item of localItems) {
    // Une ligne en échec (image impossible à réduire, refus NocoDB) ne doit
    // plus bloquer la synchro des autres ni la faire échouer à chaque appel.
    try {
      const primaryTag = stringValue(asArray(item.tags)[0]).trim();
      const primaryTagRecord = primaryTag ? normalizedMap.get(primaryTag.toLowerCase()) : undefined;
      const existing = wikiByUuid.get(stringValue(item.id));
      const image = await wikiImagePatch({
        desiredImageUrl: item.imageUrl,
        existing: existing ? {
          photoBase64: field(existing, 'photo_base64'),
          photos: field(existing, 'photos'),
          mappedImageUrl: mapWikiRecordToItem(existing).imageUrl,
        } : null,
        fitImage: fitWikiImageDataUrl,
      });
      const payload = {
        uuid_source: stringValue(item.id),
        titre: stringValue(item.title),
        ...image.fields,
        contenu: serializeWikiContent({
          description: item.description,
          category: item.category,
          tags: item.tags,
        }),
        wiki_tags_id: primaryTagRecord ? Number(primaryTagRecord.id) : null,
      };

      if (!existing) {
        const created = await createRecord(TABLES.wiki, payload);
        wikiRecords.push(created);
        wikiByUuid.set(stringValue(item.id), created);
        continue;
      }

      const existingMetadata = parseWikiContent(field(existing, 'contenu'));
      const existingPrimaryTagId = field(existing, 'wiki_tags_id');
      const shouldUpdate =
        stringValue(field(existing, 'titre')) !== payload.titre
        || image.changed
        || stringValue(existingMetadata.description) !== stringValue(item.description)
        || stringValue(existingMetadata.category) !== stringValue(item.category)
        || JSON.stringify(asArray(existingMetadata.tags)) !== JSON.stringify(asArray(item.tags))
        || String(existingPrimaryTagId ?? '') !== String(payload.wiki_tags_id ?? '');

      if (shouldUpdate) {
        await updateRecord(TABLES.wiki, existing.id, payload);
      }
    } catch (error) {
      console.error(
        '[wiki] synchro NocoDB impossible pour un élément de la Bibliothèque',
        stringValue(item.id),
        error?.message || error,
      );
    }
  }

  const localIds = new Set(localItems.map((item) => stringValue(item.id).trim()));
  const wikiRecordsToDelete = wikiRecords.filter((record) => !localIds.has(stringValue(field(record, 'uuid_source')).trim()));
  if (wikiRecordsToDelete.length > 0) {
    await callNocoTool('deleteRecords', {
      tableId: TABLES.wiki,
      records: wikiRecordsToDelete.map((record) => ({ id: String(record.id) })),
    });
  }
  const activeWikiRecords = wikiRecords.filter((record) => localIds.has(stringValue(field(record, 'uuid_source')).trim()));

  for (const record of activeWikiRecords) {
    const normalizedItem = normalizeWikiItemPayload(mapWikiRecordToItem(record));
    const primaryTag = stringValue(asArray(normalizedItem.tags)[0]).trim();
    const primaryTagRecord = primaryTag ? normalizedMap.get(primaryTag.toLowerCase()) : undefined;
    const normalizedContent = serializeWikiContent({
      description: normalizedItem.description,
      category: normalizedItem.category,
      tags: normalizedItem.tags,
    });
    const existingMetadata = parseWikiContent(field(record, 'contenu'));
    const currentPrimaryTagId = String(field(record, 'wiki_tags_id') ?? '').trim();
    const desiredPrimaryTagId = String(primaryTagRecord?.id ?? '').trim();
    const currentContent = serializeWikiContent({
      description: existingMetadata.description,
      category: existingMetadata.category,
      tags: existingMetadata.tags,
    });

    if (currentPrimaryTagId === desiredPrimaryTagId && currentContent === normalizedContent) {
      continue;
    }

    await updateRecord(TABLES.wiki, record.id, {
      contenu: normalizedContent,
      wiki_tags_id: primaryTagRecord ? Number(primaryTagRecord.id) : null,
    });
    syncRecordFieldsLocally(record, {
      contenu: normalizedContent,
      wiki_tags_id: primaryTagRecord ? Number(primaryTagRecord.id) : null,
    });
  }

  const refreshedWikiRecords = await queryAll(TABLES.wiki, { fields: FIELD_SETS.wiki });
  await cleanupWikiTagsInNocodb(tagRecords, refreshedWikiRecords);

  return { wikiRecords: refreshedWikiRecords, tagRecords };
};

// Cache module-scope de la wiki library — partagé entre les invocations
// d'une même lambda. Évite de re-fetcher NocoDB sur CHAQUE PUT
// visit-recommendations (~100-500 ms par call) alors que la wiki bouge
// rarement. TTL court (60 s) pour garder une fraîcheur acceptable :
// quand un admin édite la wiki via /api/wiki, la nouvelle version
// apparaît côté ergo dans la minute. Si besoin d'une invalidation
// immédiate, voir `invalidateWikiLibraryCache()`.
let _wikiLibraryCache = null;
let _wikiLibraryCacheExpiresAt = 0;
const _WIKI_LIBRARY_CACHE_TTL_MS = 60_000;

const invalidateWikiLibraryCache = () => {
  _wikiLibraryCache = null;
  _wikiLibraryCacheExpiresAt = 0;
};

const loadWikiLibrary = async ({ requirePrimary = false } = {}) => {
  if (!requirePrimary && _wikiLibraryCache && Date.now() < _wikiLibraryCacheExpiresAt) {
    return _wikiLibraryCache;
  }

  const localStore = await readWikiLibraryStore({ requirePrimary });

  if (!requirePrimary) {
    try {
      await syncLocalWikiStoreToNocodb();
    } catch (error) {
      console.error('Wiki sync failed, serving local library', error);
    }
  }

  const items = localStore.items
    .map(mapWikiLibraryItem)
    .sort((a, b) => a.title.localeCompare(b.title));
  if (!requirePrimary) {
    _wikiLibraryCache = items;
    _wikiLibraryCacheExpiresAt = Date.now() + _WIKI_LIBRARY_CACHE_TTL_MS;
  }
  return items;
};

const readAnahStatus = async ({ forceRefresh = false } = {}) => {
  if (!forceRefresh && anahStatusCache && anahStatusCache.expiresAt > Date.now()) {
    return anahStatusCache.value;
  }

  const evaluateUrl = async (url) => {
    try {
      const response = await withTimeout((signal) => fetch(url, {
        method: 'GET',
        redirect: 'follow',
        signal,
        headers: {
          'user-agent': 'AidHabitatManager/1.0',
          accept: 'text/html,application/xhtml+xml',
        },
      }));

      const xFrameOptions = String(response.headers.get('x-frame-options') || '').toUpperCase();
      const csp = String(response.headers.get('content-security-policy') || '');
      const frameAncestorsBlocked = /frame-ancestors\s+('none'|'self')/i.test(csp);

      return {
        ok: response.ok,
        status: response.status,
        canEmbed: !(xFrameOptions === 'DENY' || xFrameOptions === 'SAMEORIGIN' || frameAncestorsBlocked),
        reason: response.ok ? '' : `HTTP ${response.status}`,
      };
    } catch (error) {
      return {
        ok: false,
        status: 0,
        canEmbed: false,
        reason: error?.name === 'AbortError' ? 'Délai dépassé' : 'Site indisponible',
      };
    }
  };

  const [registrationStatus, publicStatus] = await Promise.all([
    evaluateUrl(ANAH_REGISTRATION_URL),
    evaluateUrl(ANAH_PUBLIC_URL),
  ]);

  const available = registrationStatus.ok;
  const value = {
    available,
    checkedAt: new Date().toISOString(),
    registrationUrl: ANAH_REGISTRATION_URL,
    publicUrl: ANAH_PUBLIC_URL,
    canEmbed: registrationStatus.canEmbed && publicStatus.canEmbed,
    reason: available ? '' : registrationStatus.reason || 'Site indisponible',
  };

  anahStatusCache = {
    value,
    expiresAt: Date.now() + ANAH_STATUS_TTL_MS,
  };

  return value;
};

const syncRecordFieldsLocally = (record, updates) => {
  if (!record?.fields) return;
  record.fields = { ...record.fields, ...updates };
};

const backfillChildDossierLinks = async ({ tableId, records, dossiers, beneficiaryField = 'beneficiaires_id' }) => {
  const updates = [];

  for (const record of records) {
    const beneficiaryRowId = field(record, beneficiaryField);
    if (!beneficiaryRowId) continue;

    const dossierRecord = selectDossierByField(dossiers, 'beneficiaires_id', beneficiaryRowId);
    if (!dossierRecord) continue;

    const desiredDossierUuid = field(dossierRecord, 'uuid_source');
    const desiredDossierRowId = Number(dossierRecord.id);
    const patch = {};

    if (field(record, 'dossier_id') !== desiredDossierUuid) {
      patch.dossier_id = desiredDossierUuid;
    }

    if (String(field(record, 'dossiers_id') ?? '') !== String(desiredDossierRowId)) {
      patch.dossiers_id = desiredDossierRowId;
    }

    if (Object.keys(patch).length === 0) continue;

    updates.push({ id: String(record.id), fields: patch });
    syncRecordFieldsLocally(record, patch);
  }

  if (updates.length === 0) return;

  for (let index = 0; index < updates.length; index += 10) {
    await callNocoTool('updateRecords', {
      tableId,
      records: updates.slice(index, index + 10),
    });
  }
};

const createBlankDossierForBeneficiary = async ({ beneficiaryRecord, dossiers, logements, contextes, infosAdmin }) => {
  const beneficiaryRowId = String(beneficiaryRecord.id);
  const existing = selectDossierByField(dossiers, 'beneficiaires_id', beneficiaryRowId);
  if (existing) return existing;

  const beneficiaryHousings = logements.filter((record) => String(field(record, 'beneficiaires_id') ?? '') === beneficiaryRowId);
  const beneficiaryContexts = contextes.filter((record) => String(field(record, 'beneficiaires_id') ?? '') === beneficiaryRowId);
  const beneficiaryInfos = infosAdmin.filter((record) => String(field(record, 'beneficiaires_id') ?? '') === beneficiaryRowId);
  const patientId = deriveBeneficiaryAppId({
    beneficiaryRecord,
    dossierRecords: [],
    housingRecords: beneficiaryHousings,
    contextRecords: beneficiaryContexts,
    infoRecords: beneficiaryInfos,
  });

  const created = await createRecord(TABLES.dossiers, buildImplicitDossierFields({
    uuidSource: crypto.randomUUID(),
    patientId,
    beneficiaryRecordId: Number(beneficiaryRecord.id),
    createdAt: new Date().toISOString(),
  }));

  dossiers.push(created);
  return created;
};

const ensureDossiersForBeneficiaries = async ({ beneficiaires, dossiers, logements, contextes, infosAdmin }) => {
  for (const beneficiaryRecord of beneficiaires) {
    await createBlankDossierForBeneficiary({
      beneficiaryRecord,
      dossiers,
      logements,
      contextes,
      infosAdmin,
    });
  }
};

const mapHousing = (housingRecord) => {
  // Pas de branche « valeurs par défaut » séparée : un logement pas
  // encore créé côté NocoDB (housingRecord absent, ex. saisie locale
  // avant 1er sync) doit renvoyer le même jeu de clés qu'un logement
  // existant, juste vides/false/null. Avant ce fix, la branche par
  // défaut ne renvoyait qu'une dizaine de clés (les booléens) sans
  // `id` ni `updatedAt` ni les champs texte (surface, typology, …) →
  // côté Flutter, `reviewConflicts` (dossier_repository.dart) détectait
  // ces clés manquantes et bloquait toute résolution de conflit sur un
  // logement fraîchement créé en local avec « Version serveur absente :
  // resolution suspendue » (signalé 2026-09-22, dossier
  // demo-technicien-20260917-annegaelle).
  return {
    id: housingRecord
      ? field(housingRecord, 'uuid_source') || `nocodb-housing-${housingRecord.id}`
      : undefined,
    yearConstruction: stringValue(field(housingRecord, 'annee_construction')),
    yearHabitation: stringValue(field(housingRecord, 'annee_habitation')),
    surface: stringValue(field(housingRecord, 'surface_habitable')),
    // Keep the key on the JSON wire when empty: older iPads require an
    // explicit value to review a retained housing conflict. Undefined is
    // removed by JSON serialization and blocks the whole dossier review.
    levels: toNumber(field(housingRecord, 'nombre_niveaux')) ?? null,
    // A UI default is not a concurrency baseline. The Flutter form may still
    // suggest Maison, but an absent relation remains absent on the wire.
    typology: refLabel(field(housingRecord, 'type_de_logement')),
    basement: toBool(field(housingRecord, 'sous_sol')),
    basementDesc: stringValue(field(housingRecord, 'description_sous_sol')),
    rdc: toBool(field(housingRecord, 'rdc')),
    rdcDesc: stringValue(field(housingRecord, 'description_rdc')),
    floor: toBool(field(housingRecord, 'etage')),
    secondFloor: toBool(field(housingRecord, 'second_etage')),
    thirdFloor: toBool(field(housingRecord, 'third_etage')),
    floorDesc: stringValue(field(housingRecord, 'description_etage')),
    garage: toBool(field(housingRecord, 'garage')),
    veranda: toBool(field(housingRecord, 'veranda')),
    balcon: toBool(field(housingRecord, 'balcon')),
    terrasse: toBool(field(housingRecord, 'terrasse')),
    jardin: toBool(field(housingRecord, 'jardin')),
    heatingMain: toBool(field(housingRecord, 'chauffage')),
    heatingDetails: {
      electric: toBool(field(housingRecord, 'radiateurs_electrique')),
      gas: toBool(field(housingRecord, 'chaudiere_gaz')),
      oil: toBool(field(housingRecord, 'chaudiere_fioul')),
      heatPump: toBool(field(housingRecord, 'pompe_a_chaleur')),
      collective: toBool(field(housingRecord, 'chaudiere_collective')),
      wood: toBool(field(housingRecord, 'cheminee_pole_bois')),
      pellet: toBool(field(housingRecord, 'poele_granules')),
      other: toBool(field(housingRecord, 'autre_chauffage')),
    },
    voletsRoulantsManuelsLocalisation: stringValue(field(housingRecord, 'volets_roulants_manuels_localisation')),
    voletsRoulantsManuelsEntier: toBool(field(housingRecord, 'volets_roulants_manuels_entier')),
    voletsRoulantsElectriquesLocalisation: stringValue(field(housingRecord, 'volets_roulants_electriques_localisation')),
    voletsRoulantsElectriquesEntier: toBool(field(housingRecord, 'volets_roulants_electriques_entier')),
    voletsPersiennesLocalisation: stringValue(field(housingRecord, 'volets_persiennes_localisation')),
    voletsPersiennesEntier: toBool(field(housingRecord, 'volets_persiennes_entier')),
    cheminementEscalierExterieur: toBool(field(housingRecord, 'cheminement_escalier_exterieur')),
    cheminementEscalierInterieur: toBool(field(housingRecord, 'cheminement_escalier_interieur')),
    cheminementPenteDouce: toBool(field(housingRecord, 'cheminement_pente_douce')),
    cheminementPlat: toBool(field(housingRecord, 'cheminement_plat')),
    cheminementQuelquesMarches: toBool(field(housingRecord, 'cheminement_quelques_marches')),
    cheminementParArriere: toBool(field(housingRecord, 'cheminement_par_arriere')),
    cheminementSeuilPorte: toBool(field(housingRecord, 'cheminement_seuil_porte')),
    difficultesCirculationInterieure: toBool(field(housingRecord, 'difficultes_circulation_interieure')),
    porteGarageId: field(housingRecord, 'porte_de_garage')?.id ? String(field(housingRecord, 'porte_de_garage').id) : '',
    portailId: stringValue(field(housingRecord, 'portail_id1')
      ?? field(housingRecord, 'portail')?.id
      ?? field(housingRecord, 'portail')?.Id),
    motorisationPorteGarage: refLabel(field(housingRecord, 'porte_de_garage')),
    motorisationPortail: refLabel(field(housingRecord, 'portail')),
    // Nullable : l'ergo doit pouvoir laisser le champ vide (le validateur
    // pré-génération signale alors « accès depuis la rue non renseigné »).
    // Sans toBoolOrNull, NocoDB null → false côté serveur → Flutter
    // interprétait comme « À revoir » et la pill restait pré-sélectionnée.
    easyAccess: toBoolOrNull(field(housingRecord, 'acces_facile_rue')),
    comments: stringValue(field(housingRecord, 'commentaire')),
    accessObservation: stringValue(field(housingRecord, 'observation_accessibilite')),
    // Pièces par niveau : décodées du JSON stocké dans NocoDB (cf.
    // FIELD_SETS.logements.rooms_breakdown_json). Si null/manquant ou
    // malformé, on renvoie un objet vide → côté Flutter les rooms_json
    // restent intacts si déjà en SQLite (préserve le legacy local-only).
    roomsBreakdown: parseRoomsBreakdownJson(field(housingRecord, 'rooms_breakdown_json')),
    // Fix 2026-05-11 : sans `updatedAt` ici, le client Flutter
    // (`_extractRemoteUpdatedAt`) faisait fallback sur createdAt,
    // figeant le `expectedUpdatedAt` à la date de création →
    // 409 Conflict permanent sur les PATCH /api/logements.
    // Cf. commentaire détaillé dans `createDossier`.
    //
    // Le fallback `new Date().toISOString()` ne doit jamais s'appliquer
    // quand `housingRecord` est absent (logement pas encore créé côté
    // NocoDB) : ça injecterait un horodatage fictif « maintenant » que
    // le client stockerait comme `remote_updated_at`, puis renverrait
    // en `expectedUpdatedAt` lors du 1er vrai PATCH une fois le
    // logement créé — mismatch garanti avec le vrai `UpdatedAt` NocoDB
    // → faux conflit 409. `null` signale explicitement « pas de version
    // serveur, ce logement n'existe pas encore ».
    updatedAt: housingRecord
      ? field(housingRecord, 'UpdatedAt')
          || field(housingRecord, 'updated_at')
          || field(housingRecord, 'CreatedAt')
          || field(housingRecord, 'created_at')
          || new Date().toISOString()
      : null,
  };
};

/**
 * Parse safe d'un JSON `rooms_breakdown_json` venant de NocoDB. Format
 * attendu : `{ "basement": ["Cave"], "rdc": ["WC"], ... }`. Renvoie
 * `null` si invalide / manquant — le client Flutter saura interpréter
 * `null` comme « pas de données serveur, garde la version SQLite ».
 */
const parseRoomsBreakdownJson = (raw) => {
  const str = stringValue(raw).trim();
  if (!str) return null;
  try {
    const parsed = JSON.parse(str);
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      return parsed;
    }
  } catch (_) {
    // JSON cassé — on traite comme absent.
  }
  return null;
};

// Base CRM (NocoDB v3) : l'API écrit les choix de liste dans les colonnes
// numériques `…_id`, mais le lien NocoDB du même nom n'est pas mis à jour.
// Relire seulement le lien rendait la valeur vide à l'app, qui la renvoyait
// vide ; le serveur refusait d'effacer la valeur saisie et la file de synchro
// tournait en boucle (rapport bloqué en « Connexion perdue », 10/12/2026).
// Le numéro fait foi quand il désigne une référence connue ; sinon le lien.
let relationLabelIndex = null;
const buildRelationLabelIndex = (references) => Object.fromEntries(
  ['caisses', 'caissesComp', 'situations', 'statuts', 'dependances', 'communes'].map((kind) => [
    kind,
    new Map((references?.[kind] || []).map((record) => [String(record.id ?? record.Id), refLabel(record)])),
  ]),
);
const relationLabel = (record, linkField, idField, kind) => {
  const id = field(record, idField);
  if (id != null && id !== '') {
    const label = relationLabelIndex?.[kind]?.get(String(id));
    if (label) return label;
  }
  return refLabel(field(record, linkField));
};

// Même cause pour la catégorie de revenus : `categorie_revenu_calculee` est
// une formule NocoDB qui lit les plafonds du barème par le lien
// `categorie_revenu`. Depuis la bascule sur la base CRM, l'API ne remplit que
// `categorie_revenu_id1` : la formule reste vide pour les bénéficiaires créés
// ou modifiés depuis (signalé le 14/12/2026), et l'app n'affiche aucune
// catégorie. On la recalcule alors depuis le RFR et les barèmes ANAH, avec la
// même règle que l'app (barème du foyer le plus récent).
let incomeBaremes = [];
const occupantCountOf = (beneficiaryRecord) => {
  const stored = Number(field(beneficiaryRecord, 'nombre_personnes'));
  if (Number.isFinite(stored) && stored > 0) return stored;
  const occupants = parseOccupantsJson(field(beneficiaryRecord, 'occupants_json'));
  if (occupants.length > 0) return occupants.length;
  return (field(beneficiaryRecord, 'prenom_occupant_2') || field(beneficiaryRecord, 'nom_occupant_2')) ? 2 : 1;
};
const incomeCategoryFromBaremes = (beneficiaryRecord) => {
  const revenue = Number(field(beneficiaryRecord, 'revenu_fiscal_reference'));
  if (!Number.isFinite(revenue) || revenue <= 0) return '';
  const bareme = selectBaremeAnah(incomeBaremes, occupantCountOf(beneficiaryRecord));
  if (!bareme) return '';
  const threshold = (name) => {
    const value = Number(field(bareme, name));
    return Number.isFinite(value) && value > 0 ? value : null;
  };
  const tresModeste = threshold('revenu_tres_modeste');
  const modeste = threshold('revenu_modeste');
  const intermediaire = threshold('revenu_intermediaire');
  if (tresModeste == null && modeste == null && intermediaire == null) return '';
  if (tresModeste != null && revenue <= tresModeste) return 'Très modeste';
  if (modeste != null && revenue <= modeste) return 'Modeste';
  if (intermediaire != null && revenue <= intermediaire) return 'Intermédiaire';
  return 'Supérieur';
};
const incomeCategoryOf = (beneficiaryRecord) => (
  stringValue(field(beneficiaryRecord, 'categorie_revenu_calculee')).trim()
  || incomeCategoryFromBaremes(beneficiaryRecord)
);

const mapPatient = (beneficiaryRecord, appBeneficiaryId) => ({
  id: String(appBeneficiaryId),
  firstName: stringValue(field(beneficiaryRecord, 'prenom')),
  lastName: stringValue(field(beneficiaryRecord, 'nom')),
  secondFirstName: stringValue(field(beneficiaryRecord, 'prenom_occupant_2')),
  secondLastName: stringValue(field(beneficiaryRecord, 'nom_occupant_2')),
  occupants: (() => {
    const parsed = parseOccupantsJson(field(beneficiaryRecord, 'occupants_json'));
    if (parsed.length > 0) return parsed;
    return [
      {
        firstName: stringValue(field(beneficiaryRecord, 'prenom')),
        lastName: stringValue(field(beneficiaryRecord, 'nom')),
        birthDate: stringValue(field(beneficiaryRecord, 'date_naissance_monsieur')),
        apa: Boolean(field(beneficiaryRecord, 'beneficiaire_apa')),
        invalidity: Boolean(field(beneficiaryRecord, 'reconnaissance_invalidite_mdph')),
        invalidityTxt: stringValue(field(beneficiaryRecord, 'reconnaissance_invalidité_mdph_txt')),
        homeHelp: Boolean(field(beneficiaryRecord, 'aide_a_domicile')),
        homeHelpTxt: stringValue(field(beneficiaryRecord, 'aide_a_domicile_txt')),
        dependenceTxt: stringValue(field(beneficiaryRecord, 'dependance_particuliere_txt')).trim() || relationLabel(beneficiaryRecord, 'dependance_particuliere', 'dependances_particulieres_id', 'dependances'),
        numeroSecuriteSociale: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_monsieur')),
        caisseRetraitePrincipale: relationLabel(beneficiaryRecord, 'caisse_retraite_principale', 'caisses_de_retraite_id', 'caisses'),
        caissesRetraiteComplementaires: relationLabel(beneficiaryRecord, 'caisse_retraite_secondaire', 'caisses_de_retraite_complementaires_id', 'caissesComp'),
      },
      ...((field(beneficiaryRecord, 'prenom_occupant_2') || field(beneficiaryRecord, 'nom_occupant_2') || field(beneficiaryRecord, 'date_naissance_madame')) ? [{
        firstName: stringValue(field(beneficiaryRecord, 'prenom_occupant_2')),
        lastName: stringValue(field(beneficiaryRecord, 'nom_occupant_2')),
        birthDate: stringValue(field(beneficiaryRecord, 'date_naissance_madame')),
        numeroSecuriteSociale: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_madame')),
      }] : []),
    ];
  })(),
  address: stringValue(field(beneficiaryRecord, 'adresse_logement')),
  city: stringValue(field(beneficiaryRecord, 'ville_libre')) || relationLabel(beneficiaryRecord, 'commune', 'communes_id', 'communes'),
  cityId: field(beneficiaryRecord, 'communes_id') ? String(field(beneficiaryRecord, 'communes_id')) : '',
  zipCode: stringValue(field(beneficiaryRecord, 'code_postal_libre')) || stringValue(field(beneficiaryRecord, 'code_postal')),
  phone: stringValue(field(beneficiaryRecord, 'telephone')),
  email: stringValue(field(beneficiaryRecord, 'mail')),
  birthDate: field(beneficiaryRecord, 'date_naissance_monsieur') || field(beneficiaryRecord, 'date_naissance_madame') || null,
  birthDateMr: field(beneficiaryRecord, 'date_naissance_monsieur') || null,
  birthDateMme: field(beneficiaryRecord, 'date_naissance_madame') || null,
  occupant1BirthDate: field(beneficiaryRecord, 'date_naissance_monsieur') || null,
  occupant2BirthDate: field(beneficiaryRecord, 'date_naissance_madame') || null,
  familySituation: normalizeLabelForMatch(relationLabel(beneficiaryRecord, 'situation_proprietaire', 'situation_proprietaire_id1', 'situations')).startsWith('pacs')
    ? 'Pacsé' : relationLabel(beneficiaryRecord, 'situation_proprietaire', 'situation_proprietaire_id1', 'situations'),
  occupationStatus: normalizeOccupation(relationLabel(beneficiaryRecord, 'statut_occupation', 'statut_occupation_id1', 'statuts')),
  numberPeople: toNumber(field(beneficiaryRecord, 'nombre_personnes')),
  // This is derived data; do not manufacture a stored baseline.
  incomeCategory: incomeCategoryOf(beneficiaryRecord),
  fiscalRevenue: toNumber(field(beneficiaryRecord, 'revenu_fiscal_reference')),
  apa: Boolean(field(beneficiaryRecord, 'beneficiaire_apa')),
  invalidity: Boolean(field(beneficiaryRecord, 'reconnaissance_invalidite_mdph')),
  invalidityTxt: stringValue(field(beneficiaryRecord, 'reconnaissance_invalidité_mdph_txt')),
  homeHelp: Boolean(field(beneficiaryRecord, 'aide_a_domicile')),
  homeHelpTxt: stringValue(field(beneficiaryRecord, 'aide_a_domicile_txt')),
  dependenceTxt: stringValue(field(beneficiaryRecord, 'dependance_particuliere_txt')).trim() || relationLabel(beneficiaryRecord, 'dependance_particuliere', 'dependances_particulieres_id', 'dependances'),
  trustedPerson: {
    name: stringValue(field(beneficiaryRecord, 'personne_confiance')),
    phone: stringValue(field(beneficiaryRecord, 'telephone_personne_confiance')),
    email: stringValue(field(beneficiaryRecord, 'mail_personne_confiance')),
  },
  numeroSecuriteSocialeMonsieur: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_monsieur')),
  numeroSecuriteSocialeMadame: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_madame')),
  occupant1SocialSecurityNumber: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_monsieur')),
  occupant2SocialSecurityNumber: stringValue(field(beneficiaryRecord, 'numero_securite_sociale_madame')),
  caisseRetraitePrincipale: relationLabel(beneficiaryRecord, 'caisse_retraite_principale', 'caisses_de_retraite_id', 'caisses'),
  caissesRetraiteComplementaires: relationLabel(beneficiaryRecord, 'caisse_retraite_secondaire', 'caisses_de_retraite_complementaires_id', 'caissesComp'),
  // Fix 2026-05-11 : exposition de l'`updatedAt` NocoDB pour
  // l'optimistic concurrency côté Flutter. Sans ce champ, le client
  // tombait sur `createdAt` (figé) et envoyait `expectedUpdatedAt`
  // obsolète → 409 sur tous les PATCH /api/beneficiaires.
  // Cf. commentaire détaillé dans `createDossier`.
  updatedAt: field(beneficiaryRecord, 'UpdatedAt')
      || field(beneficiaryRecord, 'updated_at')
      || field(beneficiaryRecord, 'CreatedAt')
      || field(beneficiaryRecord, 'created_at')
      || new Date().toISOString(),
});

const createVirtualDossier = (beneficiaryRecord, appBeneficiaryId, housingRecord, contextRecord, dossierRecord, infoRecord) => ({
  id: `temp-${appBeneficiaryId}`,
  patient: mapPatient(beneficiaryRecord, appBeneficiaryId),
  status: 'À visiter',
  ergoId: normalizeDossierAssignment(field(dossierRecord, 'ergo_id')),
  visitDate: field(dossierRecord, 'visit_date') || field(beneficiaryRecord, 'date_visite') || field(infoRecord, 'date_visite') || undefined,
  housing: mapHousing(housingRecord),
  medicalContext: mapMedicalContext(contextRecord),
  autonomy: parseChecklistDone(contextRecord),
  ...(conditionalSyncEnabled ? { ...contextRecordToSections(contextRecord),
    contextServerReference: contextRecord ? contextServerReference(contextRecord) : null } : {}),
  compteAnah: stringValue(field(dossierRecord, 'compte_anah')),
  natureAccompagnement: stringValue(field(dossierRecord, 'nature_accompagnement')),
  envoiRapport: stringValue(field(dossierRecord, 'envoi_rapport')),
  personnesPresentesVisite: stringValue(field(dossierRecord, 'personnes_presentes_visite') || field(infoRecord, 'personnes_presentes')),
  beneficiaryPrepared: toBool(field(dossierRecord, 'beneficiaire_prepare')),
  autonomyNotes: '',
  plans: {
    PF1: { id: 'PF1', works: [], grants: [] },
    PF2: { id: 'PF2', works: [], grants: [] },
    PF3: { id: 'PF3', works: [], grants: [] },
  },
  createdAt: field(beneficiaryRecord, 'CreatedAt') || new Date().toISOString(),
  workspaceUpdatedAt: getWorkspaceUpdatedAt(
    beneficiaryRecord,
    housingRecord,
    contextRecord,
    infoRecord,
  ),
});

const createDossier = (beneficiaryRecord, appBeneficiaryId, dossierRecord, housingRecord, contextRecord, infoRecord) => ({
  id: field(dossierRecord, 'uuid_source'),
  airtableStage: field(dossierRecord, 'airtable_stage') ?? null,
  airtableReportSentDate: field(dossierRecord, 'airtable_report_sent_date') ?? null,
  patient: mapPatient(beneficiaryRecord, appBeneficiaryId),
  status: stringValue(field(dossierRecord, 'status')) || 'À visiter',
  ergoId: normalizeDossierAssignment(field(dossierRecord, 'ergo_id')),
  visitDate: field(dossierRecord, 'visit_date') || field(beneficiaryRecord, 'date_visite') || field(infoRecord, 'date_visite') || undefined,
  housing: mapHousing(housingRecord),
  medicalContext: mapMedicalContext(contextRecord),
  autonomy: parseChecklistDone(contextRecord),
  ...(conditionalSyncEnabled ? { ...contextRecordToSections(contextRecord),
    contextServerReference: contextRecord ? contextServerReference(contextRecord) : null } : {}),
  compteAnah: stringValue(field(dossierRecord, 'compte_anah')),
  natureAccompagnement: stringValue(field(dossierRecord, 'nature_accompagnement')),
  envoiRapport: stringValue(field(dossierRecord, 'envoi_rapport')),
  personnesPresentesVisite: stringValue(field(dossierRecord, 'personnes_presentes_visite') || field(infoRecord, 'personnes_presentes')),
  beneficiaryPrepared: toBool(field(dossierRecord, 'beneficiaire_prepare')),
  autonomyNotes: '',
  plans: {
    PF1: { id: 'PF1', works: [], grants: [] },
    PF2: { id: 'PF2', works: [], grants: [] },
    PF3: { id: 'PF3', works: [], grants: [] },
  },
  createdAt: field(dossierRecord, 'created_at') || field(dossierRecord, 'CreatedAt') || new Date().toISOString(),
  // CRITIQUE — fix 2026-05-11. Avant ce fix, `updatedAt` n'était pas
  // exposé dans le payload dossier. Le client Flutter
  // (`_extractRemoteUpdatedAt`) faisait alors fallback sur `createdAt`,
  // qui est FIGÉ à la date de création du dossier. Conséquence :
  // `remote_updated_at` côté SQLite restait bloqué à mars (date de
  // création), et chaque PATCH `/api/dossiers/:id` envoyait
  // `expectedUpdatedAt=<mars>` → le serveur (sendConflictIfStale)
  // renvoyait 409 → l'op tournait en boucle.
  //
  // Symptôme reporté 2026-05-11 (capture Network DevTools) :
  // « PATCH dossier en rouge, expectedUpdatedAt: 2026-03-10 11:39:00 »
  // (alors qu'on était en mai 2026).
  //
  // Désormais on lit `UpdatedAt` (colonne NocoDB auto-mise-à-jour
  // à chaque updateRecord) et on l'expose au client. Au prochain pull,
  // le client stocke ce timestamp frais → PATCH suivant passe sans 409.
  updatedAt: field(dossierRecord, 'UpdatedAt')
      || field(dossierRecord, 'updated_at')
      || field(dossierRecord, 'CreatedAt')
      || field(dossierRecord, 'created_at')
      || new Date().toISOString(),
  // Horodatage de lecture global, distinct de `updatedAt` qui reste celui
  // de la row dossier pour l'optimistic concurrency. Une modification du
  // logement ou du contexte doit invalider le cache web même si la row
  // dossier elle-même n'a pas été touchée.
  workspaceUpdatedAt: getWorkspaceUpdatedAt(
    dossierRecord,
    beneficiaryRecord,
    housingRecord,
    contextRecord,
    infoRecord,
  ),
});

const queryAll = async (tableId, options = {}) => {
  const records = [];
  let page = 1;

  while (true) {
    const payload = await callNocoTool('queryRecords', {
      tableId,
      page,
      pageSize: 100,
      ...options,
    });

    const batch = asArray(payload?.records);
    records.push(...batch);

    if (!payload?.next || batch.length === 0) {
      break;
    }

    page += 1;
  }

  return records;
};

const updateRecord = async (tableId, id, fields) => {
  if (conditionalSyncEnabled && conditionalTables.includes(tableId)) {
    // Fail closed for any overlooked legacy writer of a protected table.
    throw new SyncMutationError(428, 'SYNC_UNGUARDED_WRITE_FORBIDDEN');
  }
  await callNocoTool('updateRecords', {
    tableId,
    records: [{ id: String(id), fields }],
  });
};

const createRecord = async (tableId, fields) => {
  if (conditionalSyncEnabled && conditionalTables.includes(tableId)) {
    const schema = await requestConditionalNocodbRest({ method: 'GET', path: `/api/v2/meta/tables/${tableId}` });
    if (schema?.id !== tableId || schema.base_id !== process.env.NOCODB_BASE_ID ||
        !schema.columns?.some(column => column.title === SYNC_REVISION_FIELD && column.uidt === 'SingleLineText')) {
      throw new SyncMutationError(503, 'SYNC_REVISION_NOT_PREPARED');
    }
    const suppliedRevision = fields[SYNC_REVISION_FIELD];
    if (suppliedRevision !== undefined && !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(suppliedRevision)) {
      throw new SyncMutationError(400, 'SYNC_MUTATION_ID_REQUIRED');
    }
    fields = { ...fields, [SYNC_REVISION_FIELD]: suppliedRevision ?? crypto.randomUUID() };
  }
  const payload = await callNocoTool('createRecords', {
    tableId,
    records: [{ fields }],
  });

  const created = asArray(payload).at(0) || asArray(payload?.records).at(0);
  return created;
};

let visitRecommendationsTableIdCache = null;
let visitRecommendationsSnapshotTableIdCache = null;

const discoverTableIdByTitle = async (tableTitle) => {
  const payload = await callNocoTool('getTablesList');
  const tables = asArray(payload);
  const match = tables.find((table) => String(table.title).trim().toLowerCase() === String(tableTitle).trim().toLowerCase());
  return match ? String(match.id) : null;
};

const getVisitRecommendationsTableId = async () => {
  if (visitRecommendationsTableIdCache) {
    return visitRecommendationsTableIdCache;
  }

  const tableId = await discoverTableIdByTitle(VISIT_RECOMMENDATIONS_TABLE_NAME);
  if (tableId) {
    visitRecommendationsTableIdCache = tableId;
  }
  return tableId;
};

const getVisitRecommendationsSnapshotStore = async () => {
  if (!visitRecommendationsSnapshotTableIdCache) {
    visitRecommendationsSnapshotTableIdCache = await discoverTableIdByTitle(
      VISIT_RECOMMENDATIONS_SNAPSHOT_TABLE_NAME,
    );
  }
  if (!visitRecommendationsSnapshotTableIdCache) {
    throw new VisitRecommendationsPublicationError(
      503,
      'VISIT_RECOMMENDATIONS_SNAPSHOT_NOT_PREPARED',
    );
  }
  return createNocodbVisitRecommendationsSnapshotStore({
    baseId: process.env.NOCODB_BASE_ID,
    tableId: visitRecommendationsSnapshotTableIdCache,
    request: requestConditionalNocodbRest,
  });
};

const buildVisitRecommendationMetadata = async (dossierRecord) => {
  const beneficiaires = await queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires });
  const beneficiaryRecord = findByRecordId(beneficiaires, field(dossierRecord, 'beneficiaires_id'));
  const patientFirstName = stringValue(field(beneficiaryRecord, 'prenom')).trim();
  const patientLastName = stringValue(field(beneficiaryRecord, 'nom')).trim();
  const patientDisplayName = [patientFirstName, patientLastName].filter(Boolean).join(' ').trim();

  return {
    dossierId: stringValue(field(dossierRecord, 'uuid_source')),
    patientId: stringValue(field(dossierRecord, 'patient_id')),
    patientFirstName,
    patientLastName,
    patientDisplayName,
    dossierLabel: patientDisplayName || stringValue(field(dossierRecord, 'uuid_source')).trim(),
  };
};

const mapVisitRecommendationRecord = (record) => ({
  id: stringValue(field(record, 'uuid_source')) || String(record.id || ''),
  wikiItemId: stringValue(field(record, 'wiki_item_id')),
  wikiTitle: stringValue(field(record, 'wiki_title')),
  wikiImageUrl: absoluteUrl(field(record, 'wiki_image_url')),
  wikiTag: stringValue(field(record, 'wiki_tag')),
  wikiDescription: stringValue(field(record, 'wiki_description')),
  customTitle: stringValue(field(record, 'custom_title')),
  note: stringValue(field(record, 'note')),
  createdAt: field(record, 'created_at') || field(record, 'updated_at') || new Date().toISOString(),
  updatedAt: field(record, 'updated_at') || field(record, 'created_at') || new Date().toISOString(),
});

const visitRecommendationRecordFields = (item, metadata) => ({
  uuid_source: item.id,
  dossier_id: metadata.dossierId,
  beneficiaire_id: metadata.patientId,
  beneficiaire_prenom: metadata.patientFirstName || null,
  beneficiaire_nom: metadata.patientLastName || null,
  beneficiaire_nom_complet: metadata.patientDisplayName || null,
  dossier_libelle: metadata.dossierLabel || null,
  wiki_item_id: item.wikiItemId,
  wiki_title: item.wikiTitle || null,
  wiki_image_url: item.wikiImageUrl || null,
  wiki_tag: item.wikiTag || null,
  custom_title: item.customTitle || null,
  note: item.note || null,
  created_at: item.createdAt,
  updated_at: item.updatedAt,
});

const persistVisitRecommendationsInNocodb = async ({
  tableId,
  dossierId,
  metadata,
  items,
}) => {
  const existingRecords = await queryAll(tableId, {
    fields: ['uuid_source'],
    where: `(dossier_id,eq,${JSON.stringify(String(dossierId))})`,
  });
  const existingByUuid = new Map(
    existingRecords
      .map((record) => [stringValue(field(record, 'uuid_source')).trim(), record])
      .filter(([uuid]) => uuid),
  );
  const desiredIds = new Set(items.map((item) => stringValue(item.id).trim()).filter(Boolean));

  const recordsToCreate = [];
  const recordsToUpdate = [];

  for (const item of items) {
    const fields = visitRecommendationRecordFields(item, metadata);
    const existing = existingByUuid.get(stringValue(item.id).trim());
    if (existing?.id) {
      recordsToUpdate.push({
        id: String(existing.id),
        fields,
      });
    } else {
      recordsToCreate.push({ fields });
    }
  }

  const recordsToDelete = existingRecords
    .filter((record) => !desiredIds.has(stringValue(field(record, 'uuid_source')).trim()))
    .map((record) => ({ id: String(record.id) }))
    .filter((record) => record.id);

  // Upsert différentiel au lieu de delete-all/create-all :
  // moins de round-trips, pas de fenêtre où les préconisations disparaissent,
  // et surtout moins de risques de 500 NocoDB pendant la génération PDF.
  for (const record of recordsToUpdate) {
    await callNocoTool('updateRecords', {
      tableId,
      records: [record],
    });
  }
  if (recordsToCreate.length > 0) {
    await callNocoTool('createRecords', {
      tableId,
      records: recordsToCreate,
    });
  }
  if (recordsToDelete.length > 0) {
    await callNocoTool('deleteRecords', {
      tableId,
      records: recordsToDelete,
    });
  }
};

const buildMemberFromErgoRecord = (record) => {
  const email = normalizeEmail(field(record, 'email') || asArray(field(record, 'User')).at(0)?.email);
  if (!email) return null;
  const special = specialMemberProfile(email);
  const derivedName = special?.displayName || refLabel(record) || email;
  const nocoPassword = stringValue(field(record, 'mot_de_passe')).trim() || null;
  // Migration 2026-05-06 : la photo profil est maintenant stockée en
  // base64 dans `profile_photo_base64`. Fallback `nom_etablissement_id`
  // pour les anciennes lignes qui ont encore l'URL Blob (legacy —
  // sera nettoyé quand l'ergo réuploade sa photo).
  const profilePhotoB64 = stringValue(field(record, 'profile_photo_base64')).trim();
  const profilePhotoLegacy = stringValue(field(record, 'nom_etablissement_id')).trim();
  // 2026-05-11 : on ne sert plus les URLs Vercel Blob mortes au
  // client. Elles consommaient le quota Blob Advanced Operations
  // (140% dépassé) à chaque fetch d'un avatar dont le fichier blob
  // a été purgé.
  //
  // 2026-05-15 : on étend le filtre aux URLs `/uploads/profile-photos/...`
  // (anciennes photos écrites sur le filesystem express avant la
  // migration 2026-05-06). Sur Vercel le FS est éphémère (read-only
  // sauf /tmp), donc ces fichiers n'existent plus en prod → 404 garanti
  // côté client. On retourne '' → avatar par défaut. L'ergo réuploade
  // sa photo (compressée + stockée en data URL via profile_photo_base64).
  const isDeadLegacyPhotoUrl = (url) => {
    if (typeof url !== 'string') return false;
    if (/^https?:\/\/[^/]*blob\.vercel-storage\.com/i.test(url)) return true;
    // Path style ou URL absolue contenant /uploads/profile-photos/
    if (/\/uploads\/profile-photos\//i.test(url)) return true;
    return false;
  };
  const resolvedPhotoUrl = profilePhotoB64
      || (isDeadLegacyPhotoUrl(profilePhotoLegacy)
        ? ''
        : resolveClientMediaUrl(profilePhotoLegacy));
  return {
    email,
    displayName: derivedName,
    role: special?.role || (isTechnicianEmail(email) ? 'TECHNICIAN' : 'ERGO'),
    selectable: special?.selectable ?? true,
    profilePhotoUrl: resolvedPhotoUrl,
    establishmentId: field(record, 'etablissements_id') ? String(field(record, 'etablissements_id')) : '',
    establishmentLabel: refLabel(field(record, 'etablissement')) || special?.establishmentLabel || '',
    ergoRecordId: String(record.id),
    ergoLabel: special?.role === 'ADMIN' ? '' : derivedName,
    // Mot de passe défini directement dans NocoDB — prioritaire sur l'auth-store.
    nocoPassword,
  };
};

const buildFallbackMemberFromProfile = ([email, profile]) => ({
  email,
  displayName: profile.displayName,
  role: profile.role,
  selectable: profile.selectable,
  profilePhotoUrl: '',
  establishmentId: profile.establishmentId ? String(profile.establishmentId) : '',
  establishmentLabel: profile.establishmentLabel || '',
  ergoRecordId: '',
  ergoLabel: profile.role === 'ADMIN' ? '' : profile.displayName,
});

const buildFallbackMembers = () => (
  Object.entries(MEMBER_PROFILES)
    .map(buildFallbackMemberFromProfile)
    .sort((a, b) => a.displayName.localeCompare(b.displayName))
);

const legacyEmailsForMember = (email) => Object.entries(MEMBER_EMAIL_MIGRATIONS)
  .filter(([, currentEmail]) => currentEmail === email)
  .map(([legacyEmail]) => legacyEmail);

const normalizeMemberRegistryMembers = (members) => {
  const byEmail = new Map();
  for (const member of asArray(members)) {
    const email = normalizeEmail(member?.email);
    if (!email) continue;
    // Les emails historiques restent dans la table NocoDB sur certains
    // déploiements après migration. Ils ne doivent plus apparaître comme
    // profils séparés dans l'app ni servir à l'authentification.
    if (MEMBER_EMAIL_MIGRATIONS[email]) continue;
    const existing = byEmail.get(email);
    if (
      !existing
      || (member.nocoPassword && !existing.nocoPassword)
      || (member.ergoRecordId && !existing.ergoRecordId)
    ) {
      byEmail.set(email, member);
    }
  }
  return [...byEmail.values()]
    .sort((a, b) => a.displayName.localeCompare(b.displayName));
};

const normalizeReportErgoKey = (value) => stringValue(value)
  .normalize('NFD')
  .replace(/[̀-ͯ]/g, '')
  .trim()
  .toLowerCase();

const memberToReportErgoProfile = (member) => {
  if (!member) return null;
  return {
    displayName: stringValue(member.displayName || member.ergoLabel).trim(),
    email: normalizeEmail(member.email),
    role: member.role,
    establishmentLabel: stringValue(member.establishmentLabel).trim() || "Aid'Habitat",
  };
};

const ergoRecordToReportProfile = (record) => {
  if (!record) return null;
  const email = normalizeEmail(field(record, 'email') || asArray(field(record, 'User')).at(0)?.email);
  const firstName = stringValue(field(record, 'prenom')).trim();
  const lastName = stringValue(field(record, 'nom')).trim();
  const fullName = [firstName, lastName].filter(Boolean).join(' ').trim();
  return {
    displayName: fullName || refLabel(record) || email,
    email,
    role: specialMemberProfile(email)?.role || (isTechnicianEmail(email) ? 'TECHNICIAN' : 'ERGO'),
    establishmentLabel: refLabel(field(record, 'etablissement')) || "Aid'Habitat",
  };
};

const resolveReportErgoProfile = async ({ dossier, appUser }) => {
  const candidates = [
    dossier?.ergo?.displayName,
    dossier?.ergo?.name,
    dossier?.ergo?.label,
    dossier?.ergoId,
    dossier?.assignedErgoLabel,
  ].map(normalizeReportErgoKey).filter(Boolean);

  try {
    const records = await queryAll(TABLES.ergotherapeutes, {
      fields: FIELD_SETS.ergotherapeutes,
    });
    for (const candidate of candidates) {
      const record = records.find((entry) => [
        field(entry, 'prenom'),
        field(entry, 'nom'),
        [field(entry, 'prenom'), field(entry, 'nom')].filter(Boolean).join(' '),
        refLabel(entry),
        field(entry, 'email'),
        asArray(field(entry, 'User')).at(0)?.email,
      ].map(normalizeReportErgoKey).includes(candidate));
      if (record) return ergoRecordToReportProfile(record);
    }

    const { members } = await loadMemberRegistry();
    for (const candidate of candidates) {
      const member = members.find((entry) => [
        entry.displayName,
        entry.ergoLabel,
        entry.email,
      ].map(normalizeReportErgoKey).includes(candidate));
      if (member) return memberToReportErgoProfile(member);
    }
  } catch (error) {
    console.warn('[report] résolution profil ergo échouée :', error?.message || error);
  }

  if (['ERGO', 'TECHNICIAN'].includes(appUser?.role)) {
    return memberToReportErgoProfile(appUser);
  }
  const fallbackLabel = stringValue(dossier?.ergoId || dossier?.assignedErgoLabel).trim();
  if (fallbackLabel) {
    return {
      displayName: fallbackLabel,
      email: '',
      establishmentLabel: "Aid'Habitat",
    };
  }
  return memberToReportErgoProfile(appUser);
};

const resolveStoredProfilePhotoUrl = (store, email) => {
  const rawValue = stringValue(store?.users?.[email]?.profilePhotoUrl).trim();
  if (!rawValue) return '';
  // 2026-05-15 : filtre legacy URLs mortes (Vercel Blob purgé ou
  // /uploads/profile-photos/* sur FS éphémère). Cf. note dans
  // `buildMemberFromErgoRecord` (`isDeadLegacyPhotoUrl`).
  if (/^https?:\/\/[^/]*blob\.vercel-storage\.com/i.test(rawValue)) return '';
  if (/\/uploads\/profile-photos\//i.test(rawValue)) return '';
  return resolveClientMediaUrl(rawValue);
};

const parseImageDataUrl = (dataUrl) => {
  const match = String(dataUrl || '').match(/^data:(image\/[a-zA-Z0-9.+-]+);base64,(.+)$/);
  if (!match) {
    throw new Error('Format d’image invalide');
  }

  const mimeType = match[1].toLowerCase();
  const extension = ({
    'image/jpeg': 'jpg',
    'image/png': 'png',
    'image/webp': 'webp',
    'image/gif': 'gif',
  })[mimeType];

  if (!extension) {
    throw new Error('Format d’image non supporté');
  }

  return {
    mimeType,
    extension,
    buffer: Buffer.from(match[2], 'base64'),
  };
};

const getVisitPlanRelativeUrl = (dossierId) => {
  const folderName = safeSlug(dossierId, 'dossier');
  return `/uploads/visit-plans/${folderName}/plan_logement.png`;
};

const getVisitPlanFileUrl = (dossierId) => {
  const folderName = safeSlug(dossierId, 'dossier');
  return new URL(`${folderName}/plan_logement.png`, VISIT_PLANS_DIR_URL);
};

const readVisitPlanMeta = async (dossierId, beneficiaireId = null) => {
  // Migration 2026-05-06 — plus de Vercel Blob. Le plan visite est
  // stocké en base64 dans `mobile_documents` avec
  // `client_document_id = plan_logement_<dossierId>` (id stable, donc
  // upsert remplace l'ancien). On lit la dernière version en filtrant
  // sur cet id et on retourne la data URL `data:image/png;base64,…`.
  const documents = await mobileSyncStore.listDocumentsByPatient(
    beneficiaireId,
    {},
  ).catch(() => []);
  const planClientId = `plan_logement_${dossierId}`;
  const planDoc = documents.find((d) => d.clientDocumentId === planClientId);
  if (!planDoc) return { publicUrl: null, updatedAt: null };
  const contentBase64 = stringValue(planDoc.contentBase64);
  if (!contentBase64) return { publicUrl: null, updatedAt: null };
  return {
    publicUrl: `data:image/png;base64,${contentBase64}`,
    updatedAt: planDoc.updatedAt || null,
  };
};

const syncPresetMembersInErgos = async () => {
  const records = await queryAll(TABLES.ergotherapeutes, { fields: FIELD_SETS.ergotherapeutes });
  for (const [email, profile] of Object.entries(MEMBER_PROFILES)) {
    const legacyEmails = legacyEmailsForMember(email);
    const existing = records.find((record) => normalizeEmail(field(record, 'email')) === email)
      || records.find((record) => legacyEmails.includes(normalizeEmail(field(record, 'email'))));
    const { prenom, nom } = splitDisplayName(profile.displayName);
    const patch = sanitizeUndefined({
      prenom,
      nom,
      email,
      etablissements_id: profile.establishmentId ?? undefined,
    });

    if (existing && Number(existing.id) > 0) {
      await updateRecord(TABLES.ergotherapeutes, existing.id, patch);
      syncRecordFieldsLocally(existing, patch);
      continue;
    }

    const created = await createRecord(TABLES.ergotherapeutes, {
      uuid_source: crypto.randomUUID(),
      ...patch,
      created_at: new Date().toISOString(),
    });
    records.push(created);
  }

  return records;
};

const loadMemberRegistry = async ({ forceRefresh = false } = {}) => {
  if (!forceRefresh && memberRegistryCache && memberRegistryCache.expiresAt > Date.now()) {
    return memberRegistryCache.value;
  }

  let members;
  try {
    const ergos = await syncPresetMembersInErgos();
    members = normalizeMemberRegistryMembers(
      ergos.map(buildMemberFromErgoRecord).filter(Boolean),
    );
  } catch (error) {
    console.warn('[auth] NocoDB indisponible, utilisation du registre local.', error);
    members = Object.entries(MEMBER_PROFILES)
      .map(buildFallbackMemberFromProfile)
      .sort((a, b) => a.displayName.localeCompare(b.displayName));
  }

  const store = await readAuthStore();
  let storeMutated = false;

  for (const member of members) {
    if (store.users[member.email]) continue;
    const password = generatePassword(member.displayName);
    const salt = randomSecret(16);
    store.users[member.email] = {
      salt,
      passwordHash: hashPassword(password, salt),
      createdAt: new Date().toISOString(),
      profilePhotoUrl: '',
    };
    // SECURITY 2026-05-15 (audit P0 #3) : ne plus stocker le password en
    // clair dans pendingCredentials. Cf. commentaire identique dans
    // helpers.mjs.
    store.pendingCredentials[member.email] = {
      displayName: member.displayName,
      role: member.role,
      createdAt: new Date().toISOString(),
    };
    storeMutated = true;
  }

  for (const member of members) {
    const storedUser = store.users[member.email];
    const currentPhotoPath = stringValue(storedUser?.profilePhotoUrl).trim();
    const memberPhotoPath = stringValue(member.profilePhotoUrl).trim();
    if (storedUser && memberPhotoPath && memberPhotoPath !== currentPhotoPath) {
      store.users[member.email] = {
        ...storedUser,
        profilePhotoUrl: memberPhotoPath,
      };
      storeMutated = true;
    }
  }

  // Synchronise le mot de passe NocoDB avec l'auth-store :
  //  - `nocoPassword` est UNDEFINED si NocoDB a échoué et qu'on est
  //    tombé sur les `MEMBER_PROFILES` hardcoded → on NE TOUCHE PAS
  //    au store (le hash en cache reste valide). Bug rapporté
  //    2026-05-07 : « de temps en temps mot de passe invalide même
  //    avec le bon mdp ». Symptôme exact : NocoDB rame ou timeout au
  //    cold start, fallback hardcoded → reset des nocoPasswordHash →
  //    login échoue jusqu'au prochain refresh NocoDB réussi.
  //  - `nocoPassword` est une STRING non-vide → on hache avec scrypt
  //    et on stocke le hash si différent du précédent.
  //  - `nocoPassword` est NULL (string vide ou champ explicitement
  //    effacé côté NocoDB) → on supprime les `noco*` du store.
  // Dans tous les cas, nocoPassword est effacé de l'objet membre.
  for (const member of members) {
    const storedPassword = member.nocoPassword;
    member.nocoPassword = null; // jamais conservé en clair

    if (typeof storedPassword === 'string' && storedPassword.length > 0) {
      let credential = parsePasswordCredential(storedPassword);
      if (!credential) {
        credential = buildPasswordCredential(storedPassword);
        try {
          await updateRecord(TABLES.ergotherapeutes, member.ergoRecordId, {
            mot_de_passe: credential.serialized,
          });
        } catch (migrationError) {
          console.error(
            '[auth] migration du mot de passe NocoDB vers scrypt impossible',
            { memberId: member.ergoRecordId, error: migrationError?.message || migrationError },
          );
        }
      }
      const checksum = credential.checksum;
      const stored = store.users[member.email];
      if (stored?.nocoPasswordChecksum !== checksum) {
        // Bump `sessionVersion` à chaque changement effectif de mdp
        // NocoDB → invalide TOUS les tokens X-App-Session existants
        // pour cet email (cf. resolveSessionUser). C'est le mécanisme
        // attendu : changer le mdp = déconnecter immédiatement.
        // 1ère mise en cache (stored absent) : on n'incrémente PAS
        // pour ne pas invalider les sessions existantes basées sur le
        // passwordHash auto-généré historique.
        const previousSv = Number(stored?.sessionVersion) || 0;
        const nextSv = stored?.nocoPasswordChecksum
          ? previousSv + 1
          : previousSv;
        store.users[member.email] = {
          ...(stored || { createdAt: new Date().toISOString(), profilePhotoUrl: '' }),
          nocoPasswordHash: credential.hash,
          nocoPasswordSalt: credential.salt,
          nocoPasswordChecksum: checksum,
          sessionVersion: nextSv,
        };
        storeMutated = true;
      }
    } else if (storedPassword === null) {
      // mot_de_passe NocoDB explicitement vide → reset noco* + bump sv
      // (l'effacement intentionnel doit aussi déconnecter les sessions).
      const stored = store.users[member.email];
      if (stored?.nocoPasswordHash) {
        const { nocoPasswordHash: _h, nocoPasswordSalt: _s, nocoPasswordChecksum: _c, ...rest } = stored;
        store.users[member.email] = {
          ...rest,
          sessionVersion: (Number(stored?.sessionVersion) || 0) + 1,
        };
        storeMutated = true;
      }
    }
    // Si plain === undefined : on garde le hash en cache (fallback
    // NocoDB KO).
  }

  if (storeMutated) {
    await writeAuthStore(store);
  }

  members = members.map((member) => ({
    ...member,
    profilePhotoUrl: resolveStoredProfilePhotoUrl(store, member.email) || member.profilePhotoUrl || '',
  }));

  const value = { members, store };
  memberRegistryCache = { value, expiresAt: Date.now() + AUTH_CACHE_TTL_MS };
  return value;
};

const loadMemberRegistryForAuth = async () => {
  // Force un rechargement NocoDB à chaque tentative de connexion pour que
  // le champ mot_de_passe soit toujours la valeur actuelle — pas de risque
  // de valider un ancien mot de passe depuis le cache.
  return loadMemberRegistry({ forceRefresh: true });
};

const signTypedSessionToken = async (
  email,
  { type = 'access', ttlMs = SESSION_TTL_MS } = {},
) => {
  // Le login vient de rafraîchir le registre. Réutiliser ce cache évite
  // deux lectures NocoDB supplémentaires lors de l'émission des jetons.
  const { store } = await loadMemberRegistry();
  // Per-user `sessionVersion` + empreinte HMAC du mot de passe courant.
  // L'empreinte rend les changements de `mot_de_passe` durables à travers
  // les cold restarts : le checksum vient de NocoDB, pas seulement de la RAM.
  const sessionVersion = resolveCredentialSessionVersion(store.users[email], store.secret);
  const payload = {
    email,
    exp: Date.now() + ttlMs,
    sv: sessionVersion,
    typ: type,
  };
  const encodedPayload = encodeBase64Url(payload);
  const signature = crypto.createHmac('sha256', store.secret).update(encodedPayload).digest('base64url');
  return `${encodedPayload}.${signature}`;
};

const signSessionToken = (email) => signTypedSessionToken(email);
const signRefreshToken = (email) => signTypedSessionToken(email, {
  type: 'refresh',
  ttlMs: REFRESH_SESSION_TTL_MS,
});

const resolveSignedSessionUser = async (token, { expectedType = 'access' } = {}) => {
  if (!token) return null;

  // SECURITY 2026-05-15 — Audit P0 #1 : on REJETTE les tokens
  // `local-auth:<base64-email>`. Ils n'étaient PAS signés
  // cryptographiquement, donc quiconque connaissait un email autorisé
  // (les 3 emails admin sont en dur dans le code Flutter public) pouvait
  // forger un token valide en base64-encodant l'email — bypass complet
  // de l'auth. Le client Flutter continue à les générer en mode offline
  // comme placeholder local, mais le serveur ne les honore plus : un
  // vrai /api/auth/login signé sera demandé dès le retour en ligne.
  if (token.startsWith(LOCAL_SESSION_TOKEN_PREFIX)) return null;

  const [encodedPayload, signature] = token.split('.');
  if (!encodedPayload || !signature) return null;

  // Le cache court absorbe les rafales API produites au retour online.
  const { store, members } = await loadMemberRegistry();
  const expectedSignature = crypto.createHmac('sha256', store.secret).update(encodedPayload).digest('base64url');
  if (!timingSafeStringEqual(signature, expectedSignature)) return null;

  const payload = decodeBase64Url(encodedPayload);
  if (!payload?.email || Number(payload.exp) < Date.now()) return null;
  // Les anciens jetons sans `typ` restent valides comme jetons d'accès
  // pendant leur durée de vie. Un jeton de renouvellement ne peut jamais
  // être présenté directement à un endpoint métier.
  const tokenType = stringValue(payload.typ) || 'access';
  if (tokenType !== expectedType) return null;

  // Révocation per-user via `sessionVersion`. Si le bump a eu lieu
  // (changement mdp NocoDB ou révocation admin explicite), le token
  // antérieur a une `sv` plus ancienne que celle stockée → invalide.
  const email = normalizeEmail(payload.email);
  const currentSv = resolveCredentialSessionVersion(store.users[email], store.secret);
  const tokenSv = stringValue(payload.sv);
  if (tokenSv !== currentSv) return null;

  return members.find((member) => member.email === email) || null;
};

const resolveSessionUser = async (req) => resolveSignedSessionUser(
  getTokenFromRequest(req),
  { expectedType: 'access' },
);

const resolveRefreshSessionUser = async (token) => resolveSignedSessionUser(
  token,
  { expectedType: 'refresh' },
);

const requireAuth = async (req, res, next) => {
  try {
    const user = await resolveSessionUser(req);
    if (!user) {
      res.status(401).json({ success: false, error: 'Session invalide ou expirée' });
      return;
    }
    // Ne jamais exposer nocoPassword vers le client via req.appUser.
    const { nocoPassword: _omit, ...safeUser } = user;
    req.appUser = safeUser;
    next();
  } catch (error) {
    next(error);
  }
};

const requireAdmin = async (req, res, next) => {
  try {
    const user = await resolveSessionUser(req);
    if (!user) {
      res.status(401).json({ success: false, error: 'Session invalide ou expirée' });
      return;
    }
    if (user.role !== 'ADMIN') {
      res.status(403).json({ success: false, error: 'Accès administrateur requis' });
      return;
    }
    const { nocoPassword: _omit, ...safeUser } = user;
    req.appUser = safeUser;
    next();
  } catch (error) {
    next(error);
  }
};

// Deux lots au maximum sont traités simultanément sur le serveur. Chaque lot
// reste séquentiel en interne, ce qui protège le VPS/NocoDB lors du retour en
// ligne simultané de plusieurs iPad après une journée de visites.
const runSyncBatchWithLimit = createConcurrencyGate(2);

app.post('/api/sync/batch', requireAuth, async (req, res, next) => {
  try {
    const operations = validateSyncBatchPayload(req.body);
    const sessionToken = String(req.headers['x-app-session'] || '').trim();
    const origin = String(
      process.env.SYNC_BATCH_INTERNAL_ORIGIN || `http://127.0.0.1:${port}`,
    ).replace(/\/+$/, '');
    const results = await runSyncBatchWithLimit(() =>
      executeSyncBatch({ operations, origin, sessionToken }),
    );

    res.setHeader('Cache-Control', 'no-store');
    res.json({ success: true, results });
  } catch (error) {
    if (error instanceof TypeError) {
      res.status(400).json({ success: false, error: error.message });
      return;
    }
    next(error);
  }
});

const getAdminAccessMembers = async () => {
  const { members, store } = await loadMemberRegistry({ forceRefresh: true });
  return members.map((member) => ({
    email: member.email,
    displayName: member.displayName,
    role: member.role,
    selectable: member.selectable,
    establishmentLabel: member.establishmentLabel,
    ergoLabel: member.ergoLabel,
    hasPassword: Boolean(store.users[member.email]),
    // SECURITY 2026-05-15 (audit P0 #3) : ne JAMAIS exposer le password
    // dans la liste GET. Cf. commentaire détaillé dans helpers.mjs.
    generatedPassword: '',
    createdAt: store.users[member.email]?.createdAt || null,
  }));
};

const buildLocalAccessScopes = (member) => {
  if (!member) return [];
  if (member.role === 'ADMIN') {
    return [{ type: 'dossier_access', value: '*' }];
  }

  const scopes = [];
  if (member.establishmentId) {
    scopes.push({ type: 'establishment_id', value: String(member.establishmentId) });
  }
  if (member.ergoLabel) {
    scopes.push({ type: 'ergo_label', value: String(member.ergoLabel) });
    scopes.push({ type: 'dossier_ergo', value: String(member.ergoLabel) });
  }
  return scopes;
};

const buildLocalAuthUserPayload = (member) => ({
  email: member.email,
  displayName: member.displayName,
  role: member.role,
  establishmentId: member.establishmentId ? String(member.establishmentId) : '',
  ergoLabel: member.ergoLabel || '',
  isActive: true,
  scopes: buildLocalAccessScopes(member),
  // `profilePhotoUrl` exposé pour que `mergeRemoteUsers` côté Flutter
  // (auth_service.dart) puisse persister la photo de chaque membre dans
  // le SQLite local. Sans ça, un device qui n'a JAMAIS uploadé la
  // photo de l'utilisateur courant (typiquement : on s'est inscrit
  // sur l'iPad puis on se connecte sur macOS web) restait avec un
  // `profile_photo_url` vide en local, et l'avatar du sidebar
  // affichait les initiales au lieu de la photo. Bug signalé
  // 2026-04-29 : « la photo de profil que j'ai mis à Coralie sur Ipad
  // marche bien mais sur la version macOs même si je me login de
  // nouveau la photo de profil n'apparait pas ».
  profilePhotoUrl: member.profilePhotoUrl || '',
});

const resolveRequestedErgoLabel = async (appUser, requestedErgoLabel) => {
  const normalizedRequested = stringValue(requestedErgoLabel).trim();
  if (appUser.role !== 'ADMIN') {
    return appUser.ergoLabel;
  }

  if (!normalizedRequested) {
    throw new Error('Un ergothérapeute doit être sélectionné');
  }

  const { members } = await loadMemberRegistry();
  const match = members.find((member) => member.selectable && member.displayName === normalizedRequested);
  if (!match) {
    throw new Error('Ergothérapeute sélectionné invalide');
  }
  return match.displayName;
};

const canAccessDossierRecord = (appUser, dossierRecord) => {
  return canAccessDossierAssignment(appUser, field(dossierRecord, 'ergo_id'));
};

/**
 * Tente le fast path filtré pour `resolveBeneficiaryAccess`. Renvoie
 * `undefined` si on doit retomber sur le slow path (5 queryAll
 * complets), sinon `{ beneficiaryRecord, dossierRecord }`.
 *
 * Couvre les 2 cas standards :
 *   1. `patientId` est synthétique (`synthetic-N`) → fetch direct par
 *      row ID du bénéficiaire.
 *   2. `patientId` est un UUID applicatif présent dans
 *      `dossiers.patient_id` → 1 queryAll dossiers filtré, puis 1
 *      queryAll bénéficiaire filtré par `beneficiaires_id`.
 *
 * Si le `patientId` n'a pas de dossier associé (cas rare : bénéficiaire
 * créé via logement/contexte sans dossier), on renvoie undefined →
 * fallback slow path qui scanne les 4 tables filles.
 */
const _tryResolveBeneficiaryAccessFast = async (appUser, patientId) => {
  const syntheticId = parseSyntheticBeneficiaryId(patientId);
  if (syntheticId != null) {
    const beneficiaires = await queryAll(TABLES.beneficiaires, {
      fields: FIELD_SETS.beneficiaires,
      where: `(Id,eq,${syntheticId})`,
    });
    if (beneficiaires.length === 0) return undefined;
    return _resolveAccessFromBeneficiary(appUser, beneficiaires[0]);
  }

  const escapedId = String(patientId).replace(/[(),]/g, '');
  if (!escapedId) return undefined;
  let dossiers = await queryAll(TABLES.dossiers, {
    fields: FIELD_SETS.dossiers,
    where: `(patient_id,eq,${escapedId})`,
  });
  // Older offline databases can retain the Airtable/dossier identifier as
  // patientId. Resolve that alias before falling back to the expensive scan.
  if (dossiers.length === 0) {
    dossiers = await queryAll(TABLES.dossiers, {
      fields: FIELD_SETS.dossiers,
      where: `(uuid_source,eq,${escapedId})`,
    });
  }
  if (dossiers.length === 0) return undefined;
  const beneficiaireRowId = field(latestRecord(dossiers), 'beneficiaires_id');
  if (!beneficiaireRowId) return undefined;

  const beneficiaires = await queryAll(TABLES.beneficiaires, {
    fields: FIELD_SETS.beneficiaires,
    where: `(Id,eq,${beneficiaireRowId})`,
  });
  if (beneficiaires.length === 0) return undefined;
  return _resolveAccessFromBeneficiary(
    appUser,
    beneficiaires[0],
    dossiers,
  );
};

/**
 * Étape commune entre les 2 branches du fast path : applique le scope
 * check (avec retry refresh memberRegistry) puis renvoie
 * `{ beneficiaryRecord, dossierRecord }`. Si `knownDossiers` est fourni
 * on évite un nouveau fetch. Throw 403 si l'accès est refusé.
 */
const _resolveAccessFromBeneficiary = async (
  appUser,
  beneficiaryRecord,
  knownDossiers = null,
) => {
  let dossiers = knownDossiers;
  if (!dossiers) {
    dossiers = await queryAll(TABLES.dossiers, {
      fields: FIELD_SETS.dossiers,
      where: `(beneficiaires_id,eq,${beneficiaryRecord.id})`,
    });
  }
  const dossierRecord = selectDossierByField(
    dossiers,
    'beneficiaires_id',
    beneficiaryRecord.id,
  );

  if (dossierRecord && !canAccessDossierRecord(appUser, dossierRecord)) {
    // Retry avec refresh memberRegistry (cf. commentaire historique
    // dans le slow path) pour absorber un cache stale post-login.
    try {
      const { members } = await loadMemberRegistry({ forceRefresh: true });
      const refreshed = members.find((m) => m.email === appUser?.email);
      if (refreshed) {
        const refreshedAppUser = { ...appUser, ergoLabel: refreshed.ergoLabel };
        if (canAccessDossierRecord(refreshedAppUser, dossierRecord)) {
          return { beneficiaryRecord, dossierRecord };
        }
      }
    } catch (_) {
      // Refresh échoué : on tombe sur le 403.
    }
    throw httpError(403, 'Accès interdit à ce bénéficiaire');
  }

  return { beneficiaryRecord, dossierRecord };
};

const resolveBeneficiaryAccess = async (appUser, patientId) => {
  // Fast path 2026-05-07 : pour le cas standard où `patientId` est un
  // UUID stocké dans `dossiers.patient_id`, on filtre dès NocoDB →
  // 2 queryAll filtrés au lieu de 5 queryAll complets.
  //
  // Avant : ~30-60 s en cold start (5 × queryAll(N rows) = ~5-10 s
  // par table sur grosse base, somme = 30-60 s).
  // Après : ~500 ms-1 s (chaque fetch filtré ramène 1-3 rows).
  //
  // Demande utilisateur 2026-05-07 : « réduire les délais
  // d'importation d'une image sur photos » — `resolveBeneficiaryAccess`
  // est appelé à CHAQUE finalize (donc chaque photo importée).
  //
  // Si le fast path ne trouve rien (edge case : appBeneficiaryId
  // stocké uniquement dans `logements.beneficiaire_id` /
  // `contextes.beneficiaire_id` / etc. SANS dossier associé), on
  // retombe sur le slow path historique (5 queryAll complets) pour
  // préserver la compat.
  const fast = await _tryResolveBeneficiaryAccessFast(appUser, patientId);
  if (fast !== undefined) return fast;

  // Slow path : ancien comportement (5 queryAll non filtrés).
  const [beneficiaires, dossiers, logements, contextes, infosAdmin] = await Promise.all([
    queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
    queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
    queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
    queryAll(TABLES.contexteDeVie, { fields: FIELD_SETS.contexteDeVie }),
    queryAll(TABLES.informationsAdministratives, { fields: FIELD_SETS.informationsAdministratives }),
  ]);

  const beneficiaryRecord = resolveBeneficiaryRecord({
    beneficiaires,
    dossiers,
    logements,
    contextes,
    infosAdmin,
    appBeneficiaryId: patientId,
  });

  if (!beneficiaryRecord) {
    throw httpError(404, `Bénéficiaire ${patientId} introuvable`);
  }

  const dossierRecord = selectDossierByField(dossiers, 'beneficiaires_id', beneficiaryRecord.id);
  if (dossierRecord && !canAccessDossierRecord(appUser, dossierRecord)) {
    // Avant de rejeter en 403, on retente avec un refresh FORCÉ du
    // memberRegistry. Le cache (TTL ~30s) peut avoir une version stale
    // du `ergoLabel` quelques secondes après un login ou un changement
    // de rôle côté NocoDB → 1er finalize en 403, retry réussit.
    // Demande utilisateur 2026-04-29 : « la génération de mon document
    // met plus de 3 minutes, j'ai eu ce problème puis la generation a
    // été validée » — ce ré-essai côté serveur évite le dialog
    // "Opération en échec" cosmétique.
    try {
      const { members } = await loadMemberRegistry({ forceRefresh: true });
      const refreshed = members.find((m) => m.email === appUser?.email);
      if (refreshed) {
        const refreshedAppUser = { ...appUser, ergoLabel: refreshed.ergoLabel };
        if (canAccessDossierRecord(refreshedAppUser, dossierRecord)) {
          // Refresh du cache a résolu le mismatch — on laisse passer.
          return { beneficiaryRecord, dossierRecord };
        }
      }
    } catch (_) {
      // Refresh échoué : on tombe sur le 403 d'origine.
    }
    throw httpError(403, 'Accès interdit à ce bénéficiaire');
  }

  return {
    beneficiaryRecord,
    dossierRecord,
  };
};

const mapStoredDocument = (document) => ({
  id: document.id,
  patientId: document.patientId,
  dossierId: document.dossierId || null,
  patientFirstName: stringValue(document.patientFirstName),
  patientLastName: stringValue(document.patientLastName),
  patientDisplayName: stringValue(document.patientDisplayName),
  dossierLabel: stringValue(document.dossierLabel),
  title: document.title,
  fileName: document.fileName,
  mimeType: document.mimeType,
  tags: asArray(document.tags).map((tag) => String(tag)),
  createdAt: document.createdAt,
  updatedAt: document.updatedAt,
  remotePath: document.remotePath || document.relativeUrl || '',
  publicUrl: document.publicUrl || (document.relativeUrl ? absoluteUrl(document.relativeUrl) : ''),
});

const buildBeneficiaryDocumentContext = ({ beneficiaryRecord, dossierRecord, patientId }) => {
  const patientFirstName = stringValue(field(beneficiaryRecord, 'prenom')).trim();
  const patientLastName = stringValue(field(beneficiaryRecord, 'nom')).trim();
  const patientDisplayName = [patientFirstName, patientLastName].filter(Boolean).join(' ').trim()
    || patientId;
  const dossierLabel = patientDisplayName;

  return {
    patientFirstName,
    patientLastName,
    patientDisplayName,
    dossierLabel,
  };
};

const mapStoredNotePage = (notePage) => ({
  id: notePage.id,
  patientId: notePage.patientId,
  dossierId: notePage.dossierId || null,
  patientFirstName: stringValue(notePage.patientFirstName),
  patientLastName: stringValue(notePage.patientLastName),
  patientDisplayName: stringValue(notePage.patientDisplayName),
  dossierLabel: stringValue(notePage.dossierLabel),
  scopeType: notePage.scopeType || 'legacy',
  scopeId: notePage.scopeId || notePage.dossierId || notePage.patientId,
  tabKey: notePage.tabKey,
  subTabKey: stringValue(notePage.subTabKey),
  pageNumber: Number(notePage.pageNumber) || 0,
  textContent: stringValue(notePage.textContent),
  drawingJson: stringValue(notePage.drawingJson),
  previewDataUrl: stringValue(notePage.previewDataUrl),
  previewUrl: absoluteUrl(`/public/note-pages/${encodeURIComponent(notePage.id)}/preview`),
  layoutKind: stringValue(notePage.layoutKind) || 'freeform',
  planPhase: notePage.planPhase || null,
  revision: notePage.revision || null,
  updatedAt: notePage.updatedAt,
  remotePath: `note-pages/${notePage.patientId}/${notePage.scopeType || 'legacy'}/${notePage.scopeId || notePage.dossierId || notePage.patientId}/${notePage.tabKey}/${stringValue(notePage.subTabKey) || 'general'}/${Number(notePage.pageNumber) || 0}`,
  remoteUrl: absoluteUrl(`/api/note-pages/${encodeURIComponent(notePage.patientId)}?scopeType=${encodeURIComponent(notePage.scopeType || 'legacy')}&scopeId=${encodeURIComponent(notePage.scopeId || notePage.dossierId || notePage.patientId)}&tabKey=${encodeURIComponent(notePage.tabKey)}&subTabKey=${encodeURIComponent(stringValue(notePage.subTabKey) || 'general')}&pageNumber=${Number(notePage.pageNumber) || 0}`),
});

const escapeHtml = (value) => String(value || '')
  .replace(/&/g, '&amp;')
  .replace(/</g, '&lt;')
  .replace(/>/g, '&gt;')
  .replace(/"/g, '&quot;')
  .replace(/'/g, '&#39;');

const formatBeneficiaryDisplayName = (beneficiaryRecord) => {
  const firstName = stringValue(field(beneficiaryRecord, 'prenom')).trim();
  const lastName = stringValue(field(beneficiaryRecord, 'nom')).trim();
  return [firstName, lastName].filter(Boolean).join(' ').trim();
};

const getReferences = async (appUser) => {
  const [situations, dependances, porteGarage, portail, baremesAnah, ergos, etablissements, communes, epcis] = await Promise.all([
    queryAll(TABLES.situationProprietaire, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.dependancesParticulieres, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.porteDeGarage, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.portail, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.baremesAnah, { fields: ['libelle', 'nombre_personnes', 'revenu_tres_modeste', 'revenu_modeste', 'revenu_intermediaire', 'revenu_haut', 'annee_plafond'] }),
    queryAll(TABLES.ergotherapeutes, { fields: FIELD_SETS.ergotherapeutes }),
    queryAll(TABLES.etablissements, { fields: FIELD_SETS.referencesNom }),
    queryAll(TABLES.communes, { fields: FIELD_SETS.communes }),
    queryAll(TABLES.epci, { fields: FIELD_SETS.referencesNom }),
  ]);

  return {
    situations: situations.map((record) => ({ id: String(record.id), label: refLabel(record) })),
    dependances: dependances.map((record) => ({ id: String(record.id), label: refLabel(record) })),
    porteGarage: porteGarage.map((record) => ({ id: String(record.id), label: refLabel(record) })),
    portail: portail.map((record) => ({ id: String(record.id), label: refLabel(record) })),
    baremesAnah: baremesAnah.map((record) => ({
      id: String(record.id),
      label: refLabel(record),
      householdSize: Number(field(record, 'nombre_personnes')) || 0,
      revenueTresModeste: toNumber(field(record, 'revenu_tres_modeste')),
      revenueModeste: toNumber(field(record, 'revenu_modeste')),
      revenueIntermediaire: toNumber(field(record, 'revenu_intermediaire')),
      revenueHaut: toNumber(field(record, 'revenu_haut')),
      plafondYear: toNumber(field(record, 'annee_plafond')),
    })),
    ergos: ergos
      .map(buildMemberFromErgoRecord)
      .filter((member) => member && member.selectable)
      .filter((member) => appUser?.role === 'ADMIN' || member.email === appUser?.email)
      .map((member) => ({
        id: member.ergoRecordId,
        label: member.displayName,
        establishmentId: member.establishmentId,
        establishmentLabel: member.establishmentLabel,
      })),
    etablissements: etablissements.map((record) => ({ id: String(record.id), label: refLabel(record) })),
    communes: communes
      .map((record) => ({
        id: String(record.id),
        label: refLabel(record),
        zipCode: stringValue(field(record, 'code_postal')),
        epciId: field(record, 'epci_id1') ? String(field(record, 'epci_id1')) : '',
        epciLabel: refLabel(field(record, 'epci')),
      }))
      .sort((a, b) => a.label.localeCompare(b.label) || a.zipCode.localeCompare(b.zipCode)),
    epcis: epcis.map((record) => ({ id: String(record.id), label: refLabel(record) })),
  };
};

const getDossiersForApp = async (appUser) => {
  await loadRelationLabels();
  const [beneficiaires, dossiers, logements, contextes, infosAdmin] = await Promise.all([
    queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
    queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
    queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
    queryAll(TABLES.contexteDeVie, { fields: FIELD_SETS.contexteDeVie }),
    queryAll(TABLES.informationsAdministratives, { fields: FIELD_SETS.informationsAdministratives }),
  ]);

  await ensureDossiersForBeneficiaries({ beneficiaires, dossiers, logements, contextes, infosAdmin });

  const dossiersByBeneficiary = groupBy(dossiers, 'beneficiaires_id');
  const logementsByBeneficiary = groupBy(logements, 'beneficiaires_id');
  const contextByBeneficiaryRowId = groupBy(contextes, 'beneficiaires_id');
  const infoByBeneficiaryRowId = groupBy(infosAdmin, 'beneficiaires_id');
  const contextByDossier = groupBy(contextes, 'dossier_id');
  const infoByDossier = groupBy(infosAdmin, 'dossier_id');

  const mapped = beneficiaires.map((beneficiaryRecord) => {
    const beneficiaryRowId = String(beneficiaryRecord.id);
    const beneficiaryDossiers = dossiersByBeneficiary.get(beneficiaryRowId) || [];
    const beneficiaryHousings = logementsByBeneficiary.get(beneficiaryRowId) || [];
    const beneficiaryContexts = contextByBeneficiaryRowId.get(beneficiaryRowId) || [];
    const beneficiaryInfos = infoByBeneficiaryRowId.get(beneficiaryRowId) || [];
    const appBeneficiaryId = deriveBeneficiaryAppId({
      beneficiaryRecord,
      dossierRecords: beneficiaryDossiers,
      housingRecords: beneficiaryHousings,
      contextRecords: beneficiaryContexts,
      infoRecords: beneficiaryInfos,
    });
    const dossierRecord = selectDossierRecord(beneficiaryDossiers);
    const dossierSourceId = field(dossierRecord, 'uuid_source');
    const housingRecord = latestRecord(beneficiaryHousings);
    const contextRecord = latestRecord((dossierSourceId && contextByDossier.get(String(dossierSourceId))) || beneficiaryContexts || []);
    const infoRecord = latestRecord((dossierSourceId && infoByDossier.get(String(dossierSourceId))) || beneficiaryInfos || []);

    if (!dossierRecord) {
      return createVirtualDossier(beneficiaryRecord, appBeneficiaryId, housingRecord, contextRecord, null, infoRecord);
    }

    return createDossier(beneficiaryRecord, appBeneficiaryId, dossierRecord, housingRecord, contextRecord, infoRecord);
  });

  // Filtrage scope-based (parité avec Flutter `auth_service.filterDossiersForUser`).
  // Avant : filtre simple `dossier.ergoId === appUser.ergoLabel` → divergence
  // entre serveur et client en cas de scopes `dossier_id` (accès dossier
  // unique) ou `dossier_ergo` (accès tout-ergo) — l'app pouvait afficher
  // localement un dossier que le serveur refusait silencieusement au push,
  // ou inversement (audit critique 2026-05-04).
  const filtered = filterDossiersByScopes(mapped, appUser);

  return filtered.sort((a, b) => a.patient.lastName.localeCompare(b.patient.lastName) || a.patient.firstName.localeCompare(b.patient.firstName));
};

/**
 * Variante CIBLÉE de [getDossiersForApp] qui charge UNIQUEMENT le
 * dossier dont `uuid_source === dossierId`. Au lieu des 5 `queryAll`
 * complets (beneficiaires + dossiers + logements + contextes + infos
 * admin) qui peuvent ramener plusieurs centaines de rows et prendre
 * 30-60 s en cold start sur une base peuplée, on filtre dès la
 * requête NocoDB → 5 fetches ciblés ramenant 1-3 rows chacun, ~1 s
 * total même cold.
 *
 * Comme la liste générale, cette lecture ne répare pas les anciennes
 * relations NocoDB. Les migrations restent hors des routes GET afin
 * qu'une lecture ne puisse jamais échouer à cause d'une écriture de
 * maintenance refusée par les protections de synchronisation.
 *
 * Retourne `null` si le dossier n'existe pas ou est hors scope du
 * `appUser` — mêmes règles que `filterDossiersByScopes`.
 *
 * Utilisé par `POST /api/reports/visit/:dossierId` (chemin critique
 * de génération PDF) — demande utilisateur 2026-05-07 : « il faut
 * que les délais [PDF] soient plus courts ».
 */
const getDossierByIdForApp = async (dossierId, appUser) => {
  if (!dossierId) return null;
  await loadRelationLabels();

  // 1. Charge UN seul dossier par uuid_source.
  const escapedId = String(dossierId).replace(/[(),]/g, '');
  const dossiers = await queryAll(TABLES.dossiers, {
    fields: FIELD_SETS.dossiers,
    where: `(uuid_source,eq,${escapedId})`,
  });
  if (dossiers.length === 0) return null;
  const dossierRecord = dossiers[0];
  const beneficiaireRowId = field(dossierRecord, 'beneficiaires_id');
  if (!beneficiaireRowId) return null;

  // 2. Charge en parallèle les autres tables filtrées sur ce
  //    bénéficiaire (beneficiaires, logements, contextes, infos).
  const beneficiaireFilter = `(beneficiaires_id,eq,${beneficiaireRowId})`;
  const [beneficiaires, logements, contextes, infosAdmin] = await Promise.all([
    queryAll(TABLES.beneficiaires, {
      fields: FIELD_SETS.beneficiaires,
      where: `(Id,eq,${beneficiaireRowId})`,
    }),
    queryAll(TABLES.logements, {
      fields: FIELD_SETS.logements,
      where: beneficiaireFilter,
    }),
    queryAll(TABLES.contexteDeVie, {
      fields: FIELD_SETS.contexteDeVie,
      where: beneficiaireFilter,
    }),
    queryAll(TABLES.informationsAdministratives, {
      fields: FIELD_SETS.informationsAdministratives,
      where: beneficiaireFilter,
    }),
  ]);
  if (beneficiaires.length === 0) return null;
  const beneficiaryRecord = beneficiaires[0];

  // 3. Construit le dossier — mêmes règles que getDossiersForApp.
  const appBeneficiaryId = deriveBeneficiaryAppId({
    beneficiaryRecord,
    dossierRecords: dossiers,
    housingRecords: logements,
    contextRecords: contextes,
    infoRecords: infosAdmin,
  });
  const dossierSourceId = field(dossierRecord, 'uuid_source');
  const housingRecord = latestRecord(logements);
  const contextByDossier = groupBy(contextes, 'dossier_id');
  const infoByDossier = groupBy(infosAdmin, 'dossier_id');
  const contextRecord = latestRecord(
    (dossierSourceId && contextByDossier.get(String(dossierSourceId))) ||
      contextes ||
      [],
  );
  const infoRecord = latestRecord(
    (dossierSourceId && infoByDossier.get(String(dossierSourceId))) ||
      infosAdmin ||
      [],
  );
  const dossier = createDossier(
    beneficiaryRecord,
    appBeneficiaryId,
    dossierRecord,
    housingRecord,
    contextRecord,
    infoRecord,
  );

  // 4. Scope check (même règle que la liste complète).
  const filtered = filterDossiersByScopes([dossier], appUser);
  return filtered[0] || null;
};

/**
 * Filtre une liste de dossiers selon les scopes du membre — mirroir
 * de `auth_service.dart::filterDossiersForUser` côté Flutter.
 *
 * Règles :
 *   1. ADMIN ou wildcard (`dossier_access=*`) → accès total
 *   2. Sinon : dossier visible si
 *      - son `id` est dans la liste des scopes `dossier_id`, OU
 *      - son `ergoId` est dans la liste des scopes `dossier_ergo`, OU
 *      - aucun scope explicite n'est posé ET `ergoId === ergoLabel`
 *        du membre (fallback historique).
 */
const filterDossiersByScopes = (dossiers, appUser) => {
  if (!appUser) return [];
  const scopes = buildLocalAccessScopes(appUser);
  const isWildcard = scopes.some(
    (s) => s.type === 'dossier_access' && s.value === '*',
  );
  if (appUser.role === 'ADMIN') return dossiers;

  const norm = (s) => String(s || '').trim().toLowerCase();
  const dossierIds = new Set(
    scopes.filter((s) => s.type === 'dossier_id').map((s) => norm(s.value)),
  );
  const dossierErgos = new Set(
    scopes.filter((s) => s.type === 'dossier_ergo').map((s) => norm(s.value)),
  );
  const expectedErgo = norm(appUser.ergoLabel);

  return dossiers.filter((dossier) => {
    const dossierId = norm(dossier.id);
    const ergoId = norm(normalizeDossierAssignment(dossier.ergoId));
    // Legacy placeholders do not identify an owner. Keep them admin-only even
    // when a non-admin account has a wildcard or an explicit dossier scope.
    if (!ergoId) return false;
    if (isWildcard) return true;
    if (dossierIds.has(dossierId) || dossierErgos.has(ergoId)) return true;
    if (dossierIds.size === 0 && dossierErgos.size === 0 && expectedErgo) {
      return ergoId === expectedErgo;
    }
    return false;
  });
};

const ensureDossierRecord = async (dossierIdOrTemp) => {
  const dossiers = await queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers });

  if (!dossierIdOrTemp.startsWith('temp-')) {
    const dossierRecord = findByUuidSource(dossiers, dossierIdOrTemp);
    if (!dossierRecord) {
      throw new Error(`Dossier ${dossierIdOrTemp} introuvable dans la base métier`);
    }
    return dossierRecord;
  }

  const patientId = dossierIdOrTemp.replace(/^temp-/, '');
  const existing = selectDossierByField(dossiers, 'patient_id', patientId);
  if (existing) return existing;

  const [beneficiaires, logements, contextes, infosAdmin] = await Promise.all([
    queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
    queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
    queryAll(TABLES.contexteDeVie, { fields: FIELD_SETS.contexteDeVie }),
    queryAll(TABLES.informationsAdministratives, { fields: FIELD_SETS.informationsAdministratives }),
  ]);
  const beneficiaryRecord = resolveBeneficiaryRecord({
    beneficiaires,
    dossiers,
    logements,
    contextes,
    infosAdmin,
    appBeneficiaryId: patientId,
  });
  if (!beneficiaryRecord) {
    throw new Error(`Bénéficiaire ${patientId} introuvable pour créer un dossier`);
  }

  const newUuid = crypto.randomUUID();
  const created = await createRecord(TABLES.dossiers, {
    uuid_source: newUuid,
    patient_id: patientId,
    beneficiaires_id: Number(beneficiaryRecord.id),
    status: 'À visiter',
    created_at: new Date().toISOString(),
  });

  return created;
};

const upsertContexte = async (
  dossierUuid,
  beneficiaryUuid,
  medicalContext,
  autonomy,
  options = {},
) => {
  const contextes = await queryAll(TABLES.contexteDeVie, { fields: FIELD_SETS.contexteDeVie });
  const existing = latestByFieldValue(contextes, 'dossier_id', dossierUuid)
    || latestByFieldValue(contextes, 'beneficiaire_id', beneficiaryUuid);
  const dossierRecord = options.dossierRecord || null;
  const beneficiaryRecordId = options.beneficiaryRecordId ?? null;

  const checklistMap = autonomyChecklistToMap(autonomy?.checklist);
  const normalizedOccupants = Array.isArray(autonomy?.occupants)
    ? autonomy.occupants
      .filter((entry) => entry && typeof entry === 'object')
      .map((entry) => ({
        medical: {
          pathology: stringValue(entry?.medical?.pathology).trim(),
          followUp: stringValue(entry?.medical?.followUp).trim(),
          sensory: stringValue(entry?.medical?.sensory).trim(),
          heightCm: stringValue(entry?.medical?.heightCm).trim(),
          weightKg: stringValue(entry?.medical?.weightKg).trim(),
        },
        autonomyDone: Boolean(entry?.autonomyDone),
        autonomy: normalizeAutonomyChecklist(entry?.autonomy),
        // 3e état autonomie « ! » (attention/vigilance) — ajouté
        // 2026-05-04 (audit sync) : auparavant ce champ était saisi
        // côté Flutter (`OccupantAutonomy.attention`) et envoyé dans
        // le payload API mais silencieusement perdu ici lors du push
        // vers NocoDB (puis relu vide au pull → effacement). Le 3e
        // état coexiste avec `autonomy` et `humanHelp` (cf. context_tab
        // qui les rend indépendants).
        attention: normalizeAutonomyChecklist(entry?.attention),
        humanHelp: normalizeAutonomyChecklist(entry?.humanHelp),
      }))
    : [];
  // Fix critique 2026-05-15 (audit P0) — PATCH partiel :
  //
  // Avant : `fields` incluait TOUJOURS toutes les colonnes medical
  // (`nom_pathologie`, `suivi_medical`, `deficience_auditive_visuelle`,
  // `taille_approximative`, `poids_exact`) ET toutes les colonnes
  // autonomy (`aide_technique_deplacement`, `difficultes_escalier`,
  // `restrictions_conduite`, `autonomie_toilette/repas/menage/demarches`)
  // + `occupants_json`. Si le caller passait `medicalContext=undefined`
  // (= save d'autonomy seul), les colonnes medical étaient résolues à
  // `nullableString(undefined?.pathology)` = `null`/`''` → ÉCRASEMENT
  // côté NocoDB. Inversement, `autonomy=undefined` faisait que tous
  // les `checklistMap.get(...) ? 'Oui' : ''` retournaient `''` →
  // toutes les autonomies écrasées à vide.
  //
  // Symptôme typique : « les cases autonomie disparaissent quand je
  // sauve la taille/poids » et inversement. Pendant des dossiers
  // déjà corrompus, voir le ré-upsert via l'app (chaque save remet
  // l'état complet local). Pattern miroir du fix housing
  // `_kHousingBoolColumnsToAlwaysPush` côté Flutter (audit P0).
  //
  // Après : on conditionne l'inclusion par `has(key)`. Si la section
  // n'est PAS dans le payload, ses colonnes sont absentes du write
  // → `sanitizeUndefined` les strip → NocoDB ne touche à rien.
  const hasMedical = medicalContext !== undefined && medicalContext !== null;
  const hasAutonomy = autonomy !== undefined && autonomy !== null;

  const fields = {
    dossier_id: dossierUuid,
    beneficiaire_id: beneficiaryUuid,
    dossiers_id: dossierRecord ? Number(dossierRecord.id) : undefined,
    beneficiaires_id: beneficiaryRecordId != null ? Number(beneficiaryRecordId) : undefined,
  };

  if (hasMedical) {
    const legacySizeWeight = stringValue(medicalContext?.sizeWeight).replace(',', '.');
    const legacyHeightMatch = legacySizeWeight.match(/(\d+(?:\.\d+)?)\s*cm/i);
    const legacyWeightMatch = legacySizeWeight.match(/(\d+(?:\.\d+)?)\s*kg/i);
    const heightCm = stringValue(medicalContext?.heightCm).trim() || legacyHeightMatch?.[1] || '';
    const weightKg = stringValue(medicalContext?.weightKg).trim() || legacyWeightMatch?.[1] || '';
    fields.nom_pathologie = nullableString(medicalContext?.pathology);
    fields.suivi_medical = nullableString(medicalContext?.followUp);
    fields.deficience_auditive_visuelle = nullableString(medicalContext?.sensory);
    fields.taille_approximative = nullableString(heightCm);
    fields.poids_exact = nullableString(weightKg);
  }

  if (hasAutonomy) {
    fields.aide_technique_deplacement = checklistMap.get('Déplacements/transferts') ? true : false;
    fields.difficultes_escalier = checklistMap.get('Escaliers') ? 'Oui' : '';
    fields.restrictions_conduite = checklistMap.get('Conduite automobile') ? 'Oui' : '';
    fields.autonomie_toilette = checklistMap.get('Toilette/habillage') ? 'Oui' : '';
    fields.autonomie_repas = checklistMap.get('Repas (y compris courses)') ? 'Oui' : '';
    fields.autonomie_menage = checklistMap.get('Tâches ménagères') ? 'Oui' : '';
    fields.autonomie_demarches_admin = checklistMap.get('Démarches admin') ? 'Oui' : '';
    // `occupants_json` mélange medical + autonomy par occupant. On
    // ne le push que si autonomy est présent (cas typique : edit des
    // occupants ou de leur autonomie individuelle).
    fields.occupants_json = normalizedOccupants.length > 0 ? JSON.stringify(normalizedOccupants) : null;
  }

  if (existing) {
    await updateRecord(TABLES.contexteDeVie, existing.id, fields);
  } else {
    await createRecord(TABLES.contexteDeVie, {
      uuid_source: crypto.randomUUID(),
      ...fields,
    });
  }
};

const sanitizeUndefined = (fields) => Object.fromEntries(
  Object.entries(fields).filter(([, value]) => value !== undefined)
);

let beneficiaryReferenceSetsCache = null;
let beneficiaryReferenceSetsCachedAt = 0;
const BENEFICIARY_REFERENCE_CACHE_TTL_MS = 5 * 60 * 1000;

const loadBeneficiaryReferenceSets = async () => {
  if (
    beneficiaryReferenceSetsCache
    && (Date.now() - beneficiaryReferenceSetsCachedAt) < BENEFICIARY_REFERENCE_CACHE_TTL_MS
  ) {
    return beneficiaryReferenceSetsCache;
  }

  const [communes, situations, statuts, dependances, caisses, caissesComp, baremesAnah] = await Promise.all([
    queryAll(TABLES.communes, { fields: FIELD_SETS.communes }),
    queryAll(TABLES.situationProprietaire, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.statutOccupation, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.dependancesParticulieres, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.caissesRetraite, { fields: FIELD_SETS.referencesNom }),
    queryAll(TABLES.caissesRetraiteComplementaires, { fields: FIELD_SETS.referencesNom }),
    queryAll(TABLES.baremesAnah, { fields: FIELD_SETS.baremesAnah }),
  ]);

  beneficiaryReferenceSetsCache = { communes, situations, statuts, dependances, caisses, caissesComp, baremesAnah };
  relationLabelIndex = buildRelationLabelIndex(beneficiaryReferenceSetsCache);
  incomeBaremes = baremesAnah;
  beneficiaryReferenceSetsCachedAt = Date.now();
  return beneficiaryReferenceSetsCache;
};

// Un échec de lecture des références ne doit pas bloquer la liste des
// dossiers : on retombe alors sur la lecture du lien seul.
const loadRelationLabels = async () => {
  try {
    await loadBeneficiaryReferenceSets();
  } catch (error) {
    console.warn('[relation-labels] références indisponibles', error?.message || error);
  }
};

const selectBaremeAnah = (records, householdSize) => {
  const size = Number(householdSize);
  if (!Number.isFinite(size) || size <= 0) return undefined;

  const exactMatches = records.filter((record) => Number(field(record, 'nombre_personnes')) === size);
  const candidates = exactMatches.length > 0
    ? exactMatches
    : records.filter((record) => Number(field(record, 'nombre_personnes')) <= size);

  if (candidates.length === 0) return undefined;

  return [...candidates].sort((a, b) => {
    const yearDiff = Number(field(b, 'annee_plafond') || 0) - Number(field(a, 'annee_plafond') || 0);
    if (yearDiff !== 0) return yearDiff;
    return Number(field(b, 'nombre_personnes') || 0) - Number(field(a, 'nombre_personnes') || 0);
  })[0];
};

let pacseReferenceCreation = null;
const ensurePacseReference = async (updates, references) => {
  if (!normalizeLabelForMatch(updates.familySituation).startsWith('pacs')) return;
  if (references.situations.some(record => normalizeLabelForMatch(refLabel(record)).startsWith('pacs'))) return;
  if (!pacseReferenceCreation) {
    pacseReferenceCreation = createRecord(TABLES.situationProprietaire, { libelle: 'Pacsé' })
      .finally(() => { pacseReferenceCreation = null; });
  }
  const record = await pacseReferenceCreation;
  if (!references.situations.some(item => String(item.id) === String(record.id))) references.situations.push(record);
};

const mapBeneficiaryUpdatesToFields = (updates, references) => {
  const has = (key) => Object.prototype.hasOwnProperty.call(updates, key);
  const hasTrustedPerson = has('trustedPerson') && updates.trustedPerson && typeof updates.trustedPerson === 'object';
  const trustedPersonPayload = hasTrustedPerson ? updates.trustedPerson : {};
  const trustedPersonNameValue = hasTrustedPerson && Object.prototype.hasOwnProperty.call(trustedPersonPayload, 'name')
    ? trustedPersonPayload?.name
    : (has('trustedName') ? updates.trustedName : undefined);
  const trustedPersonPhoneValue = hasTrustedPerson && Object.prototype.hasOwnProperty.call(trustedPersonPayload, 'phone')
    ? trustedPersonPayload?.phone
    : (has('trustedPhone') ? updates.trustedPhone : undefined);
  const trustedPersonEmailValue = hasTrustedPerson && Object.prototype.hasOwnProperty.call(trustedPersonPayload, 'email')
    ? trustedPersonPayload?.email
    : (has('trustedEmail') ? updates.trustedEmail : undefined);
  // Flutter labels the pill "Concubinage" while the NocoDB reference is
  // "En concubinage". Resolve that known alias before mapping both the
  // desired patch and its baseline through this same function.
  const situationLabel = normalizeLabelForMatch(updates.familySituation) === 'concubinage'
    ? 'En concubinage' : updates.familySituation;
  const situationMatch = findByLabel(references.situations, situationLabel)
    || (normalizeLabelForMatch(situationLabel).startsWith('pacs')
      ? references.situations.find(record => normalizeLabelForMatch(refLabel(record)).startsWith('pacs')) : undefined);
  const normalizedOccupation = normalizeLabelForMatch(updates.occupationStatus);
  const occupationMatch = findByLabel(references.statuts, updates.occupationStatus === 'Usufruitier' ? 'Usufruitier(e)' : updates.occupationStatus)
    || (normalizedOccupation.startsWith('usufruitier')
      ? findByLabel(references.statuts, 'Usufruitier')
      : undefined);
  const dependenceMatch = findByLabel(references.dependances, updates.dependenceTxt);
  const caisseMatch = findByLabel(references.caisses, updates.caisseRetraitePrincipale);
  const caisseCompMatch = findByLabel(references.caissesComp, updates.caissesRetraiteComplementaires);
  const hasCommuneInput = has('city') || has('cityId') || has('zipCode');
  const communeMatch = has('cityId')
    ? references.communes.find((record) => String(record.id) === String(updates.cityId))
    : (hasCommuneInput ? findCommuneMatch(references.communes, updates.city, updates.zipCode) : undefined);
  const resolvedCommuneLabel = (communeMatch ? stringValue(field(communeMatch, 'nom')) : stringValue(updates.city)).trim();
  const resolvedZipCode = (communeMatch ? stringValue(field(communeMatch, 'code_postal')) : stringValue(updates.zipCode)).trim();
  const baremeMatch = has('numberPeople') ? selectBaremeAnah(references.baremesAnah, updates.numberPeople) : undefined;
  const normalizedOccupantsBase = Array.isArray(updates.occupants)
    ? updates.occupants
      .filter((entry) => entry && typeof entry === 'object')
      .map((entry) => ({
        firstName: stringValue(entry.firstName).trim(),
        lastName: stringValue(entry.lastName).trim(),
        ...(Object.hasOwn(entry, 'gender') && entry.gender != null
          ? { gender: ['Homme', 'Femme'].includes(entry.gender) ? entry.gender : '' } : {}),
        ...(Object.hasOwn(entry, 'maidenName')
          ? { maidenName: stringValue(entry.maidenName).trim() } : {}),
        ...(typeof entry.fiscalRevenue === 'number' && Number.isFinite(entry.fiscalRevenue)
          ? { fiscalRevenue: entry.fiscalRevenue } : {}),
        birthDate: stringValue(entry.birthDate).trim(),
        ...(Object.hasOwn(entry, 'apaDetails') ? { apaDetails: stringValue(entry.apaDetails).trim() } : {}),
        ...(Object.hasOwn(entry, 'invalidityDetails') ? { invalidityDetails: stringValue(entry.invalidityDetails).trim() } : {}),
        ...(Object.hasOwn(entry, 'fiscalReferenceYear') ? { fiscalReferenceYear: stringValue(entry.fiscalReferenceYear).trim() } : {}),
        apa: Boolean(entry.apa),
        // GIR (Groupe Iso-Ressources) — préservé pour le rapport PDF.
        // Sans cette ligne, le serveur dépouille `apaGir` lors du
        // round-trip Flutter→NocoDB et la valeur n'arrive jamais au
        // générateur (bug 2026-04-29).
        apaGir: stringValue(entry.apaGir).trim(),
        invalidity: Boolean(entry.invalidity),
        invalidityTxt: stringValue(entry.invalidityTxt).trim(),
        homeHelp: Boolean(entry.homeHelp),
        homeHelpTxt: stringValue(entry.homeHelpTxt).trim(),
        dependenceTxt: stringValue(entry.dependenceTxt).trim(),
        numeroSecuriteSociale: stringValue(entry.numeroSecuriteSociale).trim(),
        caisseRetraitePrincipale: stringValue(entry.caisseRetraitePrincipale).trim(),
        caissesRetraiteComplementaires: stringValue(entry.caissesRetraiteComplementaires).trim(),
      }))
    : null;
  const normalizedOccupants = normalizedOccupantsBase ? [...normalizedOccupantsBase] : null;

  if (normalizedOccupants?.[0]) {
    normalizedOccupants[0] = {
      ...normalizedOccupants[0],
      firstName: has('firstName') ? stringValue(updates.firstName).trim() : normalizedOccupants[0].firstName,
      lastName: has('lastName') ? stringValue(updates.lastName).trim() : normalizedOccupants[0].lastName,
      birthDate: has('occupant1BirthDate')
        ? stringValue(updates.occupant1BirthDate).trim()
        : (has('birthDateMr') ? stringValue(updates.birthDateMr).trim() : normalizedOccupants[0].birthDate),
      apa: has('apa') ? Boolean(updates.apa) : normalizedOccupants[0].apa,
      invalidity: has('invalidity') ? Boolean(updates.invalidity) : normalizedOccupants[0].invalidity,
      invalidityTxt: has('invalidityTxt') ? stringValue(updates.invalidityTxt).trim() : normalizedOccupants[0].invalidityTxt,
      homeHelp: has('homeHelp') ? Boolean(updates.homeHelp) : normalizedOccupants[0].homeHelp,
      homeHelpTxt: has('homeHelpTxt') ? stringValue(updates.homeHelpTxt).trim() : normalizedOccupants[0].homeHelpTxt,
      dependenceTxt: has('dependenceTxt') ? stringValue(updates.dependenceTxt).trim() : normalizedOccupants[0].dependenceTxt,
      numeroSecuriteSociale: has('occupant1SocialSecurityNumber')
        ? stringValue(updates.occupant1SocialSecurityNumber).trim()
        : (has('numeroSecuriteSocialeMonsieur')
          ? stringValue(updates.numeroSecuriteSocialeMonsieur).trim()
          : normalizedOccupants[0].numeroSecuriteSociale),
      caisseRetraitePrincipale: has('caisseRetraitePrincipale')
        ? stringValue(updates.caisseRetraitePrincipale).trim()
        : normalizedOccupants[0].caisseRetraitePrincipale,
      caissesRetraiteComplementaires: has('caissesRetraiteComplementaires')
        ? stringValue(updates.caissesRetraiteComplementaires).trim()
        : normalizedOccupants[0].caissesRetraiteComplementaires,
    };
  }

  if (normalizedOccupants?.[1]) {
    normalizedOccupants[1] = {
      ...normalizedOccupants[1],
      firstName: has('secondFirstName') ? stringValue(updates.secondFirstName).trim() : normalizedOccupants[1].firstName,
      lastName: has('secondLastName') ? stringValue(updates.secondLastName).trim() : normalizedOccupants[1].lastName,
      birthDate: has('occupant2BirthDate')
        ? stringValue(updates.occupant2BirthDate).trim()
        : (has('birthDateMme') ? stringValue(updates.birthDateMme).trim() : normalizedOccupants[1].birthDate),
      numeroSecuriteSociale: has('occupant2SocialSecurityNumber')
        ? stringValue(updates.occupant2SocialSecurityNumber).trim()
        : (has('numeroSecuriteSocialeMadame')
          ? stringValue(updates.numeroSecuriteSocialeMadame).trim()
          : normalizedOccupants[1].numeroSecuriteSociale),
    };
  }

  const primaryOccupant = normalizedOccupants?.[0];
  const secondaryOccupant = normalizedOccupants?.[1];

  return sanitizeUndefined({
    prenom: normalizedOccupants ? nullableString(primaryOccupant?.firstName) : (has('firstName') ? nullableString(updates.firstName) : undefined),
    nom: normalizedOccupants ? nullableString(primaryOccupant?.lastName) : (has('lastName') ? nullableString(updates.lastName) : undefined),
    prenom_occupant_2: normalizedOccupants ? nullableString(secondaryOccupant?.firstName) : (has('secondFirstName') ? nullableString(updates.secondFirstName) : undefined),
    nom_occupant_2: normalizedOccupants ? nullableString(secondaryOccupant?.lastName) : (has('secondLastName') ? nullableString(updates.secondLastName) : undefined),
    occupants_json: normalizedOccupants ? JSON.stringify(normalizedOccupants) : undefined,
    mail: has('email') ? nullableString(updates.email) : undefined,
    telephone: has('phone') ? nullableString(updates.phone) : undefined,
    adresse_logement: has('address') ? nullableString(updates.address) : undefined,
    ville_libre: hasCommuneInput ? nullableString(resolvedCommuneLabel) : undefined,
    code_postal_libre: hasCommuneInput ? nullableString(resolvedZipCode) : undefined,
    communes_id: hasCommuneInput ? (communeMatch ? Number(communeMatch.id) : null) : undefined,
    date_naissance_monsieur: normalizedOccupants
      ? nullableString(primaryOccupant?.birthDate)
      : (has('occupant1BirthDate')
        ? nullableString(updates.occupant1BirthDate)
        : (has('birthDateMr') ? nullableString(updates.birthDateMr) : undefined)),
    date_naissance_madame: normalizedOccupants
      ? nullableString(secondaryOccupant?.birthDate)
      : (has('occupant2BirthDate')
        ? nullableString(updates.occupant2BirthDate)
        : (has('birthDateMme') ? nullableString(updates.birthDateMme) : undefined)),
    // Si l'utilisateur envoie une étiquette non vide mais que
    // `findByLabel` ne matche AUCUNE entrée de la table de référence,
    // on `undefined` (= ne touche pas la colonne NocoDB) plutôt que
    // d'écrire `null` (= efface la sélection). Avant ce garde-fou,
    // un label légèrement différent de la valeur stockée dans NocoDB
    // (typo, accent, parenthèse…) provoquait l'EFFACEMENT silencieux
    // du statut d'occupation côté serveur, qui revenait ensuite vide
    // au prochain pull workspace. Symptôme reporté : "le statut se
    // ré-initialise tout seul quand je quitte/reviens sur le relevé".
    //
    // Cas vraiment "user veut vider" : on l'attrape par `updates.X === ''`
    // — chaîne explicitement vide → `null`. Sinon (pas matché ET non
    // vide), on log et on no-op.
    situation_proprietaire_id1: (() => {
      if (!has('familySituation')) return undefined;
      const v = updates.familySituation;
      if (v === '' || v == null) return null;
      if (situationMatch) return Number(situationMatch.id);
      console.warn(`[patient] familySituation "${v}" ne matche aucune ref. statut → no-op`);
      return undefined;
    })(),
    statut_occupation_id1: (() => {
      if (!has('occupationStatus')) return undefined;
      const v = updates.occupationStatus;
      if (v === '' || v == null) return null;
      if (occupationMatch) return Number(occupationMatch.id);
      console.warn(`[patient] occupationStatus "${v}" ne matche aucune ref. statut_occupation → no-op`);
      return undefined;
    })(),
    nombre_personnes: has('numberPeople') ? updates.numberPeople : undefined,
    // Catégorie de revenu : dérivée serveur du nombre d'occupants via
    // les barèmes ANAH. Si `selectBaremeAnah` ne trouve aucun barème
    // applicable (rare, ex. valeur extrême), on `undefined` plutôt que
    // `null` pour ne pas effacer la catégorie déjà calculée. Le pull
    // workspace ne réinitialisera plus à "Modeste" (fallback hardcodé
    // côté lecture).
    categorie_revenu_id1: (() => {
      if (!has('numberPeople')) return undefined;
      if (baremeMatch) return Number(baremeMatch.id);
      console.warn(`[patient] aucun bareme ANAH applicable pour numberPeople="${updates.numberPeople}" → no-op`);
      return undefined;
    })(),
    revenu_fiscal_reference: has('fiscalRevenue') ? updates.fiscalRevenue : undefined,
    beneficiaire_apa: has('apa') ? Boolean(updates.apa) : undefined,
    reconnaissance_invalidite_mdph: has('invalidity') ? Boolean(updates.invalidity) : undefined,
    reconnaissance_invalidité_mdph_txt: has('invalidityTxt') ? nullableString(updates.invalidityTxt) : undefined,
    aide_a_domicile: has('homeHelp') ? Boolean(updates.homeHelp) : undefined,
    aide_a_domicile_txt: has('homeHelpTxt') ? nullableString(updates.homeHelpTxt) : undefined,
    dependance_particuliere_txt: has('dependenceTxt') ? nullableString(updates.dependenceTxt) : undefined,
    // Dépendance particulière : la table de réf NocoDB `dependances`
    // est limitée (Canne / Déambulateur / Fauteuil…). Le `_txt` au-
    // dessus garantit que la valeur saisie est préservée même si la
    // ref ne matche pas → on suit la même règle protective.
    dependances_particulieres_id: (() => {
      if (!has('dependenceTxt')) return undefined;
      const v = updates.dependenceTxt;
      if (v === '' || v == null || ['aucun', 'aucune', 'non'].includes(normalizeLabelForMatch(v))) return null;
      if (dependenceMatch) return Number(dependenceMatch.id);
      console.warn(`[patient] dependenceTxt "${v}" ne matche aucune ref. dependances → no-op (fallback _txt préservé)`);
      return undefined;
    })(),
    personne_confiance: trustedPersonNameValue === undefined ? undefined : nullableString(trustedPersonNameValue),
    telephone_personne_confiance: trustedPersonPhoneValue === undefined ? undefined : nullableString(trustedPersonPhoneValue),
    mail_personne_confiance: trustedPersonEmailValue === undefined ? undefined : nullableString(trustedPersonEmailValue),
    numero_securite_sociale_monsieur: has('occupant1SocialSecurityNumber')
      ? nullableString(updates.occupant1SocialSecurityNumber)
      : (has('numeroSecuriteSocialeMonsieur') ? nullableString(updates.numeroSecuriteSocialeMonsieur) : undefined),
    numero_securite_sociale_madame: has('occupant2SocialSecurityNumber')
      ? nullableString(updates.occupant2SocialSecurityNumber)
      : (has('numeroSecuriteSocialeMadame') ? nullableString(updates.numeroSecuriteSocialeMadame) : undefined),
    // Caisses de retraite : ces deux colonnes n'ont PAS de fallback
    // texte côté NocoDB — si la ref ne matche pas et qu'on écrit
    // null, la sélection ergo est définitivement perdue côté serveur
    // (même symptôme que occupationStatus). On applique le même garde-
    // fou : non-vide non-matché → `undefined` (no-op), '' explicite →
    // `null` (vidage volontaire).
    caisses_de_retraite_id: (() => {
      if (!has('caisseRetraitePrincipale')) return undefined;
      const v = updates.caisseRetraitePrincipale;
      if (v === '' || v == null) return null;
      if (caisseMatch) return Number(caisseMatch.id);
      console.warn(`[patient] caisseRetraitePrincipale "${v}" ne matche aucune ref. caisses_retraite → no-op`);
      return undefined;
    })(),
    caisses_de_retraite_complementaires_id: (() => {
      if (!has('caissesRetraiteComplementaires')) return undefined;
      const v = updates.caissesRetraiteComplementaires;
      if (v === '' || v == null) return null;
      if (caisseCompMatch) return Number(caisseCompMatch.id);
      console.warn(`[patient] caissesRetraiteComplementaires "${v}" ne matche aucune ref. caisses_retraite_comp → no-op`);
      return undefined;
    })(),
  });
};

// Baselines describe independently stored columns, not a new form submission.
// A legacy scalar can differ from occupant 1; projecting it into the JSON
// baseline makes an unchanged server value look like a permanent conflict.
// The read contract only exposes a second occupant when one of these three
// columns is filled. A known baseline list with fewer than two occupants
// therefore proves they were empty: map them to null instead of dropping
// them, otherwise the first entry of a second occupant (e.g. a birth date for
// a household imported as "X et Y") is compared with an unknown baseline and
// rejected forever. Other occupant-2 columns stay unknown.
const SECOND_OCCUPANT_EXPOSURE_COLUMNS = ['prenom_occupant_2', 'nom_occupant_2', 'date_naissance_madame'];
const mapBeneficiaryBaselineToFields = (baseline, references) => {
  const fields = {
    ...mapBeneficiaryUpdatesToFields(baseline, references),
    ...(Array.isArray(baseline.occupants) ? {
      occupants_json: mapBeneficiaryUpdatesToFields({ occupants: baseline.occupants }, references).occupants_json,
    } : {}),
  };
  if (Array.isArray(baseline.occupants) && baseline.occupants.length < 2) {
    for (const column of SECOND_OCCUPANT_EXPOSURE_COLUMNS) {
      if (fields[column] === undefined) fields[column] = null;
    }
  }
  return fields;
};

app.post('/api/auth/login', async (req, res, next) => {
  try {
    const email = normalizeEmail(req.body?.email);
    const password = String(req.body?.password || '');
    const loginBuckets = getLoginFailureBuckets(req, email);
    if (isLoginRateLimited(loginBuckets)) {
      res.status(429).json({ success: false, error: 'Trop de tentatives, réessayez plus tard' });
      return;
    }
    const rejectLogin = (status, error) => {
      recordLoginFailures(loginBuckets);
      res.status(status).json({ success: false, error });
    };
    // 2026-05-07 — fix login intermittent. Avant : `loadMemberRegistryForAuth`
    // se contentait du cache RAM, retournait un store VIDE
    // (`users: {}`) si l'instance Vercel n'avait pas encore hydraté le
    // cache. Conséquence : 401 "Mot de passe incorrect" aléatoire après
    // chaque cold start, jusqu'à ce qu'un autre endpoint (ex. /api/dossiers)
    // déclenche `loadMemberRegistry` et remplisse le cache.
    // Maintenant : login force `loadMemberRegistry()` qui pull NocoDB
    // + calcule les `nocoPasswordHash` si pas en cache → toujours
    // valide même au cold start.
    const { members, store } = await loadMemberRegistry({ forceRefresh: true });
    const member = members.find((entry) => entry.email === email);
    const credentials = store.users[email];
    let isValid;
    if (credentials?.nocoPasswordHash) {
      isValid = verifyPasswordHash(
        password,
        credentials.nocoPasswordSalt,
        credentials.nocoPasswordHash,
      );
    } else if (credentials?.passwordHash) {
      isValid = verifyPasswordHash(password, credentials.salt, credentials.passwordHash);
    } else {
      // Effectue malgré tout un scrypt pour que le temps de réponse ne
      // permette pas de distinguer un compte inconnu d'un mauvais mot de passe.
      isValid = verifyPasswordHash(
        password,
        DUMMY_PASSWORD_CREDENTIAL.salt,
        DUMMY_PASSWORD_CREDENTIAL.hash,
      );
    }

    if (!member || !credentials || !isValid) {
      rejectLogin(401, 'Identifiants incorrects');
      return;
    }

    clearLoginFailures(req, email);
    const token = await signSessionToken(email);
    const refreshToken = await signRefreshToken(email);
    res.json({
      success: true,
      error: null,
      data: {
        token,
        refreshToken,
        user: member,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/auth/refresh', async (req, res, next) => {
  try {
    const presentedToken = String(req.body?.refreshToken || '').trim();
    const member = await resolveRefreshSessionUser(presentedToken);
    if (!member) {
      res.status(401).json({ success: false, error: 'Session de renouvellement invalide ou expirée' });
      return;
    }

    // Rotation à chaque utilisation : le client remplace atomiquement ses
    // deux jetons, sans conserver le mot de passe en mémoire ou sur disque.
    const token = await signSessionToken(member.email);
    const refreshToken = await signRefreshToken(member.email);
    res.json({
      success: true,
      error: null,
      data: { token, refreshToken },
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/auth/session', requireAuth, async (req, res) => {
  res.json({
    success: true,
    error: null,
    data: { user: req.appUser },
  });
});

app.get('/api/auth/local-state', requireAuth, async (req, res, next) => {
  try {
    // `loadMemberRegistry` (vs `loadMemberRegistryForAuth`) respecte
    // un TTL court qui force un refresh NocoDB régulier — sinon le
    // cache permanent par-instance Vercel Fluid Compute fait que la
    // photo profil mise à jour sur Mac n'arrive jamais sur iPad si
    // les requêtes tombent sur des instances différentes (rapporté
    // 2026-05-07). Le coût (1 GET NocoDB toutes les ~10 s par
    // instance active) est négligeable.
    const { members } = await loadMemberRegistry();
    const currentUser = req.appUser;
    const visibleMembers = currentUser?.role === 'ADMIN'
      ? members
      : members.filter((member) => member.email === currentUser?.email);

    res.json({
      success: true,
      error: null,
      data: {
        users: visibleMembers.map(buildLocalAuthUserPayload),
        syncedAt: new Date().toISOString(),
      },
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/auth/logout', requireAuth, async (_req, res) => {
  res.json({ success: true, error: null });
});

app.post('/api/profile/photo', requireAuth, async (req, res, next) => {
  try {
    const imageDataUrl = String(req.body?.imageDataUrl || '').trim();
    if (!imageDataUrl) {
      res.status(400).json({ success: false, error: 'Image manquante' });
      return;
    }

    const currentUser = req.appUser;
    if (!currentUser?.email) {
      res.status(400).json({ success: false, error: 'Utilisateur introuvable' });
      return;
    }

    const { extension, buffer } = parseImageDataUrl(imageDataUrl);
    if (buffer.length > 5 * 1024 * 1024) {
      res.status(400).json({ success: false, error: 'Image trop volumineuse' });
      return;
    }

    // Migration 2026-05-06 — plus de Vercel Blob. La photo est
    // encodée en data URL (`data:image/jpeg;base64,…`) et stockée
    // directement dans `ergotherapeutes.profile_photo_base64` (colonne
    // ajoutée 2026-05-06). Le client Flutter affiche les data URLs
    // nativement (cf. `cached_remote_image.dart` qui parse
    // `data:image/…`).
    const mimeType = `image/${extension === 'jpg' ? 'jpeg' : extension}`;
    const photoUrl = `data:${mimeType};base64,${buffer.toString('base64')}`;

    // Garde-fou taille NocoDB : la colonne LongText est limitée à
    // 100 000 caractères (limite par défaut NocoDB v2). Au-delà, le
    // PATCH renvoie 422 ERR_INVALID_VALUE_FOR_FIELD. On rejette ici
    // avec 413 explicite pour que le client puisse reproposer une
    // photo plus petite (la nouvelle UI compresse à 400×400 q70 →
    // ~50 KB en data URL, largement sous la limite).
    if (photoUrl.length > 95_000) {
      res.status(413).json({
        success: false,
        error:
          `Image trop grosse (${Math.round(photoUrl.length / 1024)} KB) — `
          + `merci de re-tenter avec une photo plus petite. La PWA récente `
          + `compresse automatiquement, peut-être que ton client est obsolète `
          + `(hard-refresh Cmd+Shift+R).`,
      });
      return;
    }

    const store = await readAuthStore();
    const credentials = store.users[currentUser.email];
    if (credentials) {
      store.users[currentUser.email] = {
        ...credentials,
        profilePhotoUrl: photoUrl,
      };
      await writeAuthStore(store);
    }

    // Bug rapporté 2026-05-07 : la photo de profil changée sur Mac
    // n'apparaissait jamais sur iPad, même après reconnexion. Cause :
    // l'écriture NocoDB échouait silencieusement (timeout, validation
    // de longueur de champ LongText, etc.) et la photo restait
    // uniquement dans `auth-store` RAM (volatile cross-deploy depuis
    // la migration 2026-05-06 qui a sorti l'auth-store de Vercel Blob).
    // Au prochain cold start serveur, la RAM était purgée → iPad lisait
    // NocoDB qui n'avait jamais reçu la photo → vieille photo affichée.
    //
    // Maintenant on fail HARD en cas d'erreur NocoDB : le client reçoit
    // un 5xx, le sync engine reclassifie en transient et retry au cycle
    // suivant. Si NocoDB est durablement KO, l'utilisateur verra son
    // sync-op rester en attente, ce qui est meilleur qu'une perte
    // silencieuse.
    if (currentUser.ergoRecordId) {
      try {
        await updateRecord(TABLES.ergotherapeutes, currentUser.ergoRecordId, {
          profile_photo_base64: photoUrl,
        });
      } catch (error) {
        console.error(
          '[profile-photo] échec sync NocoDB — '
          + 'le client retentera (op transient).',
          error,
        );
        throw httpError(
          503,
          `Synchronisation profil indisponible (${error.message || error}). `
          + `La photo sera ré-uploadée automatiquement dès que possible.`,
        );
      }
    } else {
      // ergoRecordId manquant — fallback risqué (la photo ne va PAS dans
      // NocoDB). On log clairement et on refuse plutôt que silencieuse-
      // ment perdre la photo.
      console.error(
        `[profile-photo] ergoRecordId manquant pour ${currentUser.email} — `
        + 'photo non synchronisée NocoDB. Vérifier que cet utilisateur '
        + 'a bien une ligne dans `ergotherapeutes`.',
      );
      throw httpError(
        500,
        'Compte ergothérapeute introuvable côté NocoDB. Contactez le support.',
      );
    }

    // Invalide juste le cache — NE PAS re-fetch immédiatement.
    // Avant 2026-05-07 : `loadMemberRegistry({forceRefresh: true})`
    // re-pull TOUTES les lignes `ergotherapeutes` (avec leurs photos
    // base64 désormais), payload qui peut atteindre plusieurs MB →
    // Vercel function timeout (503 vu côté client) sur Fluid Compute.
    // Maintenant : on invalide juste le cache, le prochain hit
    // `local-state` (le pull du sync engine, 2-3 s plus tard) refera
    // un load fraîchement avec la nouvelle photo.
    memberRegistryCache = null;

    // Construit la version refreshed du user à partir du store qu'on
    // vient de muter — pas besoin de re-fetch NocoDB.
    const refreshedUser = {
      ...currentUser,
      profilePhotoUrl: photoUrl,
    };

    res.json({
      success: true,
      error: null,
      data: {
        user: refreshedUser,
        photoUrl: resolveClientMediaUrl(photoUrl),
      },
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/auth/provision', requireAdmin, async (req, res, next) => {
  try {
    const requestedEmail = normalizeEmail(req.body?.email);
    const forceReset = Boolean(req.body?.forceReset);
    const requestedPassword = stringValue(req.body?.password).trim();
    if (requestedPassword) assertPasswordPolicy(requestedPassword);
    if (requestedPassword && !requestedEmail) {
      throw httpError(400, 'Email requis pour définir un mot de passe explicite');
    }
    const { members } = await loadMemberRegistry({ forceRefresh: true });
    const store = await readAuthStore();
    const targets = requestedEmail
      ? members.filter((member) => member.email === requestedEmail)
      : members;

    if (targets.length === 0) {
      throw new Error('Aucun membre correspondant');
    }

    const generated = [];

    for (const member of targets) {
      if (!forceReset && !requestedPassword && store.users[member.email]) continue;
      const password = requestedPassword || generatePassword();
      const credential = await writeMemberPasswordToNoco(member, password);
      storeMemberCredentials(store, {
        email: member.email,
        password,
        credential,
        displayName: member.displayName,
        role: member.role,
        profilePhotoUrl: member.profilePhotoUrl,
      });
      // Le password est renvoyé UNE FOIS au caller via la response,
      // pas conservé en RAM.
      generated.push({
        email: member.email,
        displayName: member.displayName,
        role: member.role,
        password,
      });
    }

    await writeAuthStore(store);
    memberRegistryCache = null;
    res.json({ success: true, error: null, data: { generated } });
  } catch (error) {
    next(error);
  }
});

// Copie Google Drive : état du rattrapage des anciens fichiers (admin).
app.get('/api/admin/drive/status', requireAdmin, (_req, res) => {
  res.json({
    success: true,
    error: null,
    data: {
      copyEnabled: isDriveOffloadEnabled(),
      backfillEnabled: isDriveBackfillEnabled(),
      purgeEnabled: isDriveServerPurgeEnabled(),
      backfill: mobileSyncStore.getDriveBackfillStatus(),
    },
  });
});

app.get('/api/admin/access-members', requireAdmin, async (_req, res, next) => {
  try {
    const members = await getAdminAccessMembers();
    res.json({
      success: true,
      error: null,
      data: { members },
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/admin/access-members', requireAdmin, async (req, res, next) => {
  try {
    const { email, displayName, role, establishmentId, password } = req.body || {};
    if (!email || !displayName) {
      return res.status(400).json({ success: false, error: 'email et displayName requis' });
    }
    const normalizedEmail = normalizeEmail(email);
    if (role && !['ADMIN', 'ERGO', 'TECHNICIAN'].includes(role)) {
      return res.status(400).json({ success: false, error: 'Role invalide' });
    }
    if (role === 'TECHNICIAN' && !isTechnicianEmail(normalizedEmail)) {
      return res.status(400).json({ success: false, error: 'Profil technicien non configure' });
    }
    const { members: existingMembers } = await loadMemberRegistry({ forceRefresh: true });
    if (existingMembers.some(member => member.email === normalizedEmail)) {
      return res.status(409).json({ success: false, error: 'Un compte existe deja pour cet email' });
    }
    const explicitPassword = stringValue(password).trim();
    if (explicitPassword) assertPasswordPolicy(explicitPassword);
    const chosenPassword = explicitPassword || generatePassword();
    const credential = buildPasswordCredential(chosenPassword);
    const { prenom, nom } = splitDisplayName(displayName);
    const created = await createRecord(TABLES.ergotherapeutes, sanitizeUndefined({
      uuid_source: crypto.randomUUID(),
      prenom,
      nom,
      email: normalizedEmail,
      etablissements_id: establishmentId ? Number(establishmentId) : undefined,
      mot_de_passe: credential.serialized,
      created_at: new Date().toISOString(),
    }));
    // Provision credentials in auth store
    const store = await readAuthStore();
    // Le mot de passe est écrit dans NocoDB puis renvoyé une seule fois
    // dans `data.password` pour l'affichage admin immédiat.
    storeMemberCredentials(store, {
      email: normalizedEmail,
      password: chosenPassword,
      credential,
      displayName,
      role: role || 'ERGO',
    });
    await writeAuthStore(store);
    memberRegistryCache = null;
    const members = await getAdminAccessMembers();
    const member = members.find((m) => m.email === normalizedEmail) || {
      email: normalizedEmail,
      displayName,
      role: role || 'ERGO',
      selectable: true,
      establishmentLabel: '',
      ergoLabel: displayName,
      hasPassword: Boolean(store.users[normalizedEmail]),
      // Le password n'est plus exposé dans `member`. Le caller doit
      // récupérer le password depuis `data.password` ci-dessous.
      generatedPassword: '',
      createdAt: store.users[normalizedEmail]?.createdAt || null,
    };
    // Le password généré (lecture unique) est renvoyé séparément à
    // côté de `member` pour que l'UI puisse l'afficher en state local.
    res.status(201).json({
      success: true,
      error: null,
      data: { member, password: chosenPassword },
    });
  } catch (error) {
    next(error);
  }
});

app.patch('/api/admin/access-members/:email', requireAdmin, async (req, res, next) => {
  try {
    const targetEmail = normalizeEmail(decodeURIComponent(req.params.email));
    const { displayName, establishmentId } = req.body || {};
    const records = await queryAll(TABLES.ergotherapeutes, { fields: FIELD_SETS.ergotherapeutes });
    const existing = records.find((r) => normalizeEmail(field(r, 'email') || asArray(field(r, 'User')).at(0)?.email) === targetEmail);
    if (!existing) {
      return res.status(404).json({ success: false, error: 'Membre introuvable' });
    }
    const patch = sanitizeUndefined({
      ...(displayName ? splitDisplayName(displayName) : {}),
      ...(establishmentId !== undefined ? { etablissements_id: establishmentId ? Number(establishmentId) : null } : {}),
    });
    await updateRecord(TABLES.ergotherapeutes, existing.id, patch);
    memberRegistryCache = null;
    const members = await getAdminAccessMembers();
    const member = members.find((m) => m.email === targetEmail);
    if (!member) {
      return res.status(404).json({ success: false, error: 'Membre introuvable après mise à jour' });
    }
    res.json({ success: true, error: null, data: { member } });
  } catch (error) {
    next(error);
  }
});

app.delete('/api/admin/access-members/:email', requireAdmin, async (req, res, next) => {
  try {
    const targetEmail = normalizeEmail(decodeURIComponent(req.params.email));
    const records = await queryAll(TABLES.ergotherapeutes, { fields: FIELD_SETS.ergotherapeutes });
    const existing = records.find((r) => normalizeEmail(field(r, 'email') || asArray(field(r, 'User')).at(0)?.email) === targetEmail);
    if (!existing) {
      return res.status(404).json({ success: false, error: 'Membre introuvable' });
    }
    await callNocoTool('deleteRecords', { tableId: TABLES.ergotherapeutes, recordIds: [String(existing.id)] });
    // Remove from auth store
    const store = await readAuthStore();
    if (store.users[targetEmail] || store.pendingCredentials[targetEmail]) {
      delete store.users[targetEmail];
      delete store.pendingCredentials[targetEmail];
      await writeAuthStore(store);
    }
    memberRegistryCache = null;
    res.json({ success: true, error: null, data: {} });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/admin/access-members/:email/revoke-sessions
 *
 * Révoque toutes les sessions actives d'un membre — incrémente son
 * `sessionVersion` dans le auth-store. Tous les tokens X-App-Session
 * antérieurs deviennent immédiatement invalides (cf. resolveSessionUser
 * qui compare `payload.sv` à `store.users[email].sessionVersion`).
 *
 * Cas d'usage typique : ergo viré, mdp compromis, retrait d'accès en
 * urgence. Le bump auto se déclenche aussi quand on change le
 * `mot_de_passe` directement dans NocoDB (cf. loadMemberRegistry) — cet
 * endpoint sert pour les cas où on veut révoquer SANS changer le mdp.
 */
app.post('/api/admin/access-members/:email/revoke-sessions', requireAdmin, async (req, res, next) => {
  try {
    const targetEmail = normalizeEmail(decodeURIComponent(req.params.email));
    if (!targetEmail) {
      return res.status(400).json({ success: false, error: 'Email manquant' });
    }
    const store = await readAuthStore();
    if (!store.users[targetEmail]) {
      return res.status(404).json({ success: false, error: `Aucun utilisateur trouvé pour ${targetEmail}` });
    }
    const previousSv = Number(store.users[targetEmail].sessionVersion) || 0;
    const nextSv = previousSv + 1;
    store.users[targetEmail] = {
      ...store.users[targetEmail],
      sessionVersion: nextSv,
    };
    await writeAuthStore(store);
    memberRegistryCache = null;
    res.json({
      success: true,
      error: null,
      data: {
        email: targetEmail,
        previousSessionVersion: previousSv,
        sessionVersion: nextSv,
        message: `Sessions révoquées pour ${targetEmail}. Tous les tokens antérieurs sont invalides.`,
      },
    });
  } catch (error) {
    next(error);
  }
});

// Publish only a full commit SHA, never arbitrary environment contents.
const activeBuildShaCandidate = String(process.env.APP_BUILD_SHA || '').trim();
const activeBuildSha = /^[a-f0-9]{40}$/i.test(activeBuildShaCandidate)
  ? activeBuildShaCandidate.toLowerCase()
  : null;

app.get('/api/health/live', (_req, res) => {
  res.set('Cache-Control', 'no-store');
  res.json({
    success: true,
    status: 'live',
    buildSha: activeBuildSha,
    message: 'OK',
  });
});

const sendReadyHealth = async (_req, res) => {
  res.set('Cache-Control', 'no-store');
  try {
    await queryAll(TABLES.beneficiaires, { fields: ['Id'], limit: 1 });
    res.json({
      success: true,
      status: 'ready',
      buildSha: activeBuildSha,
      message: 'OK',
    });
  } catch {
    res.status(503).json({
      success: false,
      status: 'not_ready',
      buildSha: activeBuildSha,
      message: 'Not ready',
    });
  }
};

app.get('/api/health/ready', sendReadyHealth);
app.get('/api/health', sendReadyHealth);

app.get('/api/references', requireAuth, async (req, res, next) => {
  try {
    res.json(await getReferences(req.appUser));
  } catch (error) {
    next(error);
  }
});

app.get('/api/retirement-funds', requireAuth, async (_req, res, next) => {
  try {
    // Cache HTTP côté navigateur — données quasi-statiques (caisses
    // de retraite, mises à jour rares). Pendant les 30 premières
    // secondes le browser sert sa cache SANS hitter Vercel (fresh).
    // Entre 30s et 330s il sert la cache stale puis revalide en
    // background. Effet user : page Caisses INSTANTANÉE à la
    // réouverture si déjà visitée dans les 5 dernières minutes.
    // `private` interdit aux CDN intermédiaires de cacher (auth-gated).
    // `Vary: X-App-Session` garantit que le cache est per-user.
    res.set('Cache-Control', 'private, max-age=300, stale-while-revalidate=1800');
    res.set('Vary', 'X-App-Session');
    const records = await queryAll(TABLES.caissesRetraiteComplementaires, { fields: FIELD_SETS.caissesRetraiteComplementaires });
    const store = await readRetirementFundsStore();
    const remoteFunds = records
      .filter((record) => normalizeEmail(field(record, 'nom')).replace(/\s+/g, ' ') !== 'humanis')
      .map((record) => {
      const name = field(record, 'nom') || '';
      // Bug fix 2026-05-13 — lecture des champs étendus depuis NocoDB
      // en priorité (colonne `metadata_json` ajoutée ce jour). Avant
      // ce changement, les champs `audience`, `requestMethod`,
      // `requestDelay`, `aidAmount`, `website`, `logoUrl` étaient
      // stockés UNIQUEMENT dans le filesystem `/tmp/.../retirement-
      // funds.json` (éphémère sur Vercel) — ils disparaissaient au
      // prochain cold start. Maintenant NocoDB est la source primaire,
      // avec fallback filesystem pour rétrocompatibilité.
      let metadata = {};
      try {
        const rawMeta = field(record, 'metadata_json');
        if (rawMeta && typeof rawMeta === 'string' && rawMeta.trim().startsWith('{')) {
          metadata = JSON.parse(rawMeta);
        }
      } catch (_) {/* JSON invalide : on retombe sur fallback filesystem */}
      const override = store.funds[String(record.id)] || {};
      // Priorité : metadata NocoDB > override filesystem > colonne NocoDB raw > ''
      return buildRetirementFundResponse({
        id: String(record.id),
        name: metadata.name || override.name || name,
        phone: metadata.phone || override.phone || field(record, 'numero_telephone_contact') || '',
        audience: metadata.audience || override.audience || '',
        requestMethod: metadata.requestMethod || override.requestMethod || '',
        requestDelay: metadata.requestDelay || override.requestDelay || '',
        aidAmount: metadata.aidAmount || override.aidAmount || '',
        therapistNote: metadata.therapistNote || override.therapistNote || field(record, 'aide_complementaire') || '',
        website: metadata.website || override.website || '',
        logoUrl: metadata.logoUrl || override.logoUrl || '',
        lastEditedAt: metadata.lastEditedAt || override.lastEditedAt || field(record, 'UpdatedAt') || field(record, 'CreatedAt') || null,
      });
      })
      .sort((a, b) => a.name.localeCompare(b.name));
    const customFunds = store.customFunds
      .map((fund) => buildRetirementFundResponse(fund))
      .sort((a, b) => a.name.localeCompare(b.name));
    const funds = [...remoteFunds, ...customFunds].sort((a, b) => a.name.localeCompare(b.name));

    res.json({ success: true, error: null, data: { funds } });
  } catch (error) {
    next(error);
  }
});

// Palette de gradients pour les logos auto-générés des caisses
// principales — chaque caisse récupère une paire (primary, secondary)
// dérivée d'un hash stable de son nom (couleur déterministe). Tirée
// du même style que les complémentaires (cf. retirementFundsCatalog
// `buildLogoDataUri`). Demande utilisateur 2026-05-12.
const PRINCIPAL_FUND_PALETTES = [
  { primary: '#7C6DAA', secondary: '#3F2D69' }, // violet (charte app)
  { primary: '#0E7C86', secondary: '#123C5A' }, // teal
  { primary: '#2563EB', secondary: '#1E3A8A' }, // bleu profond
  { primary: '#DC2626', secondary: '#7F1D1D' }, // rouge bordeaux
  { primary: '#059669', secondary: '#064E3B' }, // vert forêt
  { primary: '#D97706', secondary: '#78350F' }, // ambre
  { primary: '#DB2777', secondary: '#831843' }, // rose magenta
  { primary: '#0891B2', secondary: '#164E63' }, // cyan
];

const fundNameToInitials = (name) => {
  const trimmed = String(name || '').trim();
  if (!trimmed) return '?';
  // Si le nom contient des parenthèses, on prend ce qu'il y a avant.
  const head = trimmed.split('(')[0].trim() || trimmed;
  // Sépare sur espaces, tirets, apostrophes — garde les "tokens" non
  // vides commençant par une lettre/chiffre.
  const tokens = head
    .split(/[\s\-']+/)
    .filter((t) => /[A-Za-z0-9]/.test(t));
  if (tokens.length === 0) return trimmed.substring(0, 2).toUpperCase();
  if (tokens.length === 1) {
    // Un seul mot → on prend les 4 premiers caractères majuscules
    // (CNRACL, CNAVPL, etc.).
    return tokens[0].substring(0, 4).toUpperCase();
  }
  // Plusieurs mots → 1ère lettre de chaque, max 4 caractères.
  return tokens.map((t) => t.charAt(0)).slice(0, 4).join('').toUpperCase();
};

const hashStringToIndex = (str, modulo) => {
  let hash = 0;
  for (let i = 0; i < str.length; i += 1) {
    hash = (hash * 31 + str.charCodeAt(i)) >>> 0;
  }
  return hash % modulo;
};

/// Cache in-memory des logos de caisses principales encodés en data URI
/// (SVG/PNG inline base64). Évite de relire les fichiers depuis disk à
/// chaque requête. Le catalog est petit (~15 entrées), ~kB par logo.
const _PRINCIPAL_LOGO_DATA_URI_CACHE = new Map();

/// Lit un fichier `/retirement-logos/principal/xxx.{svg,png}` depuis le
/// dossier `public/` du repo et renvoie un data URI prêt à être servi
/// dans le JSON. Indispensable en prod Vercel : les fichiers sous
/// `public/retirement-logos/` ne sont PAS servis (le `vercel.json` du
/// projet Flutter rewrite tout vers `/index.html`, et le projet API
/// n'a pas de handler `/retirement-logos/*`). En inlinant le contenu,
/// on supprime entièrement la dépendance au routing static. Demande
/// utilisateur 2026-05-15 : « les images n'apparaissent pas des caisses
/// principales en prod ».
const readPrincipalLogoAsDataUri = async (relativePath) => {
  if (!relativePath) return null;
  if (_PRINCIPAL_LOGO_DATA_URI_CACHE.has(relativePath)) {
    return _PRINCIPAL_LOGO_DATA_URI_CACHE.get(relativePath);
  }
  try {
    // Le `public/` est à la racine du repo, et `server/index.mjs` y est
    // dans `server/`. On résout via path.resolve depuis le fichier courant.
    const __filename = fileURLToPath(import.meta.url);
    const __dirname = path.dirname(__filename);
    const fullPath = path.resolve(__dirname, '..', 'public', relativePath.replace(/^\//, ''));
    const buffer = await fs.readFile(fullPath);
    const ext = path.extname(fullPath).toLowerCase();
    let mime;
    if (ext === '.svg') mime = 'image/svg+xml';
    else if (ext === '.png') mime = 'image/png';
    else if (ext === '.jpg' || ext === '.jpeg') mime = 'image/jpeg';
    else mime = 'application/octet-stream';
    const dataUri = `data:${mime};base64,${buffer.toString('base64')}`;
    _PRINCIPAL_LOGO_DATA_URI_CACHE.set(relativePath, dataUri);
    return dataUri;
  } catch (err) {
    console.warn(`[retirement-logo] failed to inline ${relativePath}:`, err?.message || err);
    return null;
  }
};

app.get('/api/retirement-funds-principal', requireAuth, async (_req, res, next) => {
  try {
    // Cache HTTP per-user : 5 min fresh + 30 min stale-while-revalidate.
    // Données quasi-statiques (15 caisses, mises à jour rares côté
    // admin). Réduit drastiquement le Fast Origin Transfer Vercel
    // (quota Hobby 10 GB) — la page Caisses principales touche un
    // referentiel partagé qui n'a pas besoin d'être re-fetché à chaque
    // ouverture.
    res.set('Cache-Control', 'private, max-age=300, stale-while-revalidate=1800');
    res.set('Vary', 'X-App-Session');
    const records = await queryAll(TABLES.caissesRetraite, { fields: ['nom', 'numero_telephone_contact'] });
    // Refonte 2026-05-15 : on inline les logos brandés en data URI
    // (au lieu de retourner une URL `/retirement-logos/...` qui n'est
    // pas servie en prod Vercel — cf. note dans
    // `readPrincipalLogoAsDataUri`). Le mapping passe maintenant en
    // async pour pouvoir lire les fichiers depuis disk.
    const fundsRaw = await Promise.all(records.map(async (record) => {
      const name = String(field(record, 'nom') || '').trim();
      const branded = getPrincipalFundBranding(name);
      let logoUrl;
      if (branded?.logoUrl) {
        // Priorité 1 : tenter d'inliner le SVG/PNG officiel en data URI.
        // Si la lecture échoue (asset manquant en prod), on tombe sur
        // le SVG auto-généré ci-dessous (fallback gracieux).
        logoUrl = await readPrincipalLogoAsDataUri(branded.logoUrl);
      }
      if (!logoUrl) {
        // Priorité 2 (fallback) : SVG auto-généré (data URI). Initiales
        // + couleurs déterministes via hash du nom.
        const palette = PRINCIPAL_FUND_PALETTES[
          hashStringToIndex(name, PRINCIPAL_FUND_PALETTES.length)
        ];
        logoUrl = buildLogoDataUri({
          initials: fundNameToInitials(name),
          primary: palette.primary,
          secondary: palette.secondary,
          name,
        });
      }
      return {
        id: String(record.id),
        name,
        phone: String(field(record, 'numero_telephone_contact') || '').trim(),
        logoUrl,
      };
    }));
    const funds = fundsRaw
      .filter((fund) => fund.name)
      .sort((a, b) => a.name.localeCompare(b.name));

    res.json({ success: true, error: null, data: { funds } });
  } catch (error) {
    next(error);
  }
});

/// POST /api/retirement-funds-principal — crée une caisse de retraite
/// principale (table `caisses_de_retraite` NocoDB). Demande utilisateur
/// 2026-05-12 : bouton « Ajouter une caisse de retraite » disponible
/// aussi sur la page Caisses principales (parité avec Caisses
/// complémentaires). Schema simpler : juste `nom` + `numero_telephone_contact`.
app.post('/api/retirement-funds-principal', requireAuth, async (req, res, next) => {
  try {
    const name = stringValue(req.body?.name).trim();
    const phone = stringValue(req.body?.phone).trim();

    if (!name) {
      res.status(400).json({ success: false, error: 'Nom obligatoire' });
      return;
    }

    const created = await createRecord(TABLES.caissesRetraite, {
      uuid_source: crypto.randomUUID(),
      nom: name,
      numero_telephone_contact: phone || null,
    });

    res.json({
      success: true,
      error: null,
      data: {
        fund: {
          id: String(created?.id || ''),
          name,
          phone,
        },
      },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/retirement-funds-principal/:fundId', requireAuth, async (req, res, next) => {
  try {
    const fundId = String(req.params.fundId || '').trim();
    const name = stringValue(req.body?.name).trim();
    const phone = stringValue(req.body?.phone).trim();
    if (!name) return res.status(400).json({ success: false, error: 'Nom obligatoire' });
    const records = await queryAll(TABLES.caissesRetraite, { fields: ['nom'] });
    if (!records.some((record) => String(record.id) === fundId)) {
      return res.status(404).json({ success: false, error: 'Caisse introuvable' });
    }
    await updateRecord(TABLES.caissesRetraite, fundId, {
      nom: name, numero_telephone_contact: nullableString(phone),
    });
    res.json({ success: true, error: null, data: { fund: { id: fundId, name, phone } } });
  } catch (error) { next(error); }
});

app.delete('/api/retirement-funds-principal/:fundId', requireAuth, async (req, res, next) => {
  try {
    const fundId = String(req.params.fundId || '').trim();
    const records = await queryAll(TABLES.caissesRetraite, { fields: ['nom'] });
    if (!records.some((record) => String(record.id) === fundId)) {
      return res.status(404).json({ success: false, error: 'Caisse introuvable' });
    }
    await callNocoTool('deleteRecords', { tableId: TABLES.caissesRetraite, records: [{ id: fundId }] });
    res.status(204).end();
  } catch (error) { next(error); }
});

app.get('/api/anah-status', requireAuth, async (_req, res, next) => {
  try {
    // Cache HTTP : ANAH status (feature flag + URLs) change quasi
    // jamais. 30s fresh + 5min stale-while-revalidate. cf. commentaire
    // sur /api/retirement-funds pour le détail.
    res.set('Cache-Control', 'private, max-age=300, stale-while-revalidate=1800');
    res.set('Vary', 'X-App-Session');
    const status = await readAnahStatus();
    res.json({
      success: true,
      error: null,
      data: {
        status,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/wiki-library', requireAuth, async (_req, res, next) => {
  try {
    // Cache HTTP : wiki/bibliothèque mis à jour manuellement par
    // l'admin → 30s fresh + 5min stale-while-revalidate. cf.
    // commentaire sur /api/retirement-funds.
    res.set('Cache-Control', 'private, max-age=300, stale-while-revalidate=1800');
    res.set('Vary', 'X-App-Session');
    const items = await loadWikiLibrary();
    res.json({
      success: true,
      error: null,
      data: {
        items,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/wiki-library', requireAuth, async (req, res, next) => {
  try {
    const now = new Date().toISOString();
    const store = await readWikiLibraryStore();
    const title = stringValue(req.body?.title).trim();
    const description = stringValue(req.body?.description).trim();
    const category = stringValue(req.body?.category).trim() || 'Autre';
    const tags = asArray(req.body?.tags).map((tag) => String(tag).trim()).filter(Boolean);

    if (!title) {
      res.status(400).json({ success: false, error: 'Titre obligatoire' });
      return;
    }

    let imageUrl = stringValue(req.body?.imageUrl).trim() || '/wiki-access.svg';
    const imageDataUrl = stringValue(req.body?.imageDataUrl).trim();
    if (imageDataUrl) {
      parseImageDataUrl(imageDataUrl);
      imageUrl = await fitWikiImageDataUrl(imageDataUrl);
    }

    const item = normalizeWikiItemPayload({
      // New clients persist this id in their local sync operation. Legacy
      // clients may omit it and keep the historical server-generated UUID.
      id: resolveWikiCreationId(req.body),
      title,
      description,
      imageUrl,
      tags,
      category,
      createdAt: now,
      updatedAt: now,
    });

    const persisted = await persistWikiItemInNocodb({
      operation: 'create',
      item,
    });
    const saved = mapWikiRecordToItem(persisted.record);

    // The filesystem is only a fallback cache. Mutate it after NocoDB has
    // been confirmed so it can never manufacture a false success.
    store.items = store.items.filter((entry) => String(entry.id) !== saved.id);
    store.items.unshift(saved);
    await writeWikiLibraryStore(store);

    // Invalide le cache module-scope (cf. loadWikiLibrary) — sinon les
    // lambdas chaudes continueraient à servir l'ancien set jusqu'à 60 s.
    invalidateWikiLibraryCache();

    res.json({
      success: true,
      error: null,
      data: {
        item: saved,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/wiki-library/:itemId', requireAuth, async (req, res, next) => {
  try {
    const store = await readWikiLibraryStore();
    const index = store.items.findIndex((item) => String(item.id) === String(req.params.itemId));
    if (index === -1) {
      res.status(404).json({ success: false, error: 'Element introuvable' });
      return;
    }

    const current = store.items[index];
    const title = Object.prototype.hasOwnProperty.call(req.body || {}, 'title') ? stringValue(req.body?.title).trim() : current.title;
    if (!title) {
      res.status(400).json({ success: false, error: 'Titre obligatoire' });
      return;
    }

    let imageUrl = current.imageUrl;
    const imageDataUrl = stringValue(req.body?.imageDataUrl).trim();
    if (imageDataUrl) {
      parseImageDataUrl(imageDataUrl);
      imageUrl = await fitWikiImageDataUrl(imageDataUrl);
    }

    const updated = normalizeWikiItemPayload({
      ...current,
      title,
      description: Object.prototype.hasOwnProperty.call(req.body || {}, 'description') ? stringValue(req.body?.description).trim() : current.description,
      category: Object.prototype.hasOwnProperty.call(req.body || {}, 'category') ? stringValue(req.body?.category).trim() || 'Autre' : current.category,
      tags: Object.prototype.hasOwnProperty.call(req.body || {}, 'tags') ? asArray(req.body?.tags).map((tag) => String(tag).trim()).filter(Boolean) : current.tags,
      imageUrl,
      updatedAt: new Date().toISOString(),
    });

    const persisted = await persistWikiItemInNocodb({
      operation: 'update',
      item: updated,
    });
    const saved = mapWikiRecordToItem(persisted.record);
    store.items[index] = saved;
    await writeWikiLibraryStore(store);

    invalidateWikiLibraryCache();

    res.json({
      success: true,
      error: null,
      data: {
        item: saved,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.delete('/api/wiki-library/:itemId', requireAuth, async (req, res, next) => {
  try {
    const store = await readWikiLibraryStore();
    await deleteWikiItemInNocodb(String(req.params.itemId));
    store.items = store.items.filter(
      (item) => String(item.id) !== String(req.params.itemId),
    );
    await writeWikiLibraryStore(store);

    invalidateWikiLibraryCache();

    res.status(204).end();
  } catch (error) {
    next(error);
  }
});

app.post('/api/retirement-funds', requireAuth, async (req, res, next) => {
  try {
    const name = stringValue(req.body?.name).trim();
    const phone = stringValue(req.body?.phone).trim();
    const audience = stringValue(req.body?.audience).trim();
    const requestMethod = stringValue(req.body?.requestMethod).trim();
    const requestDelay = stringValue(req.body?.requestDelay).trim();
    const aidAmount = stringValue(req.body?.aidAmount).trim();
    const therapistNote = stringValue(req.body?.therapistNote).trim();
    const website = stringValue(req.body?.website).trim();
    const logoUrl = stringValue(req.body?.logoUrl).trim();

    if (!name) {
      res.status(400).json({ success: false, error: 'Nom obligatoire' });
      return;
    }

    const store = await readRetirementFundsStore();
    const lastEditedAt = new Date().toISOString();
    const storePayload = {
      name,
      phone,
      audience,
      requestMethod,
      requestDelay,
      aidAmount,
      therapistNote,
      website,
      logoUrl,
      lastEditedAt,
      lastEditedBy: req.appUser?.displayName || req.appUser?.email || '',
    };

    let createdId = null;
    try {
      // Bug fix 2026-05-13 — on persiste les champs étendus dans la
      // nouvelle colonne `metadata_json` côté NocoDB pour qu'ils
      // survivent au cold start Vercel. Avant : tous les extras
      // (audience, requestMethod, aidAmount, etc.) étaient en /tmp
      // uniquement → perdus à chaque cold start.
      const created = await createRecord(TABLES.caissesRetraiteComplementaires, {
        nom: nullableString(name),
        numero_telephone_contact: nullableString(phone),
        aide_complementaire: nullableString(therapistNote),
        metadata_json: JSON.stringify(storePayload),
      });
      createdId = String(created?.id || '').trim() || null;
    } catch (createError) {
      console.error('Retirement fund Noco sync failed on create', createError);
    }

    if (createdId) {
      store.funds[createdId] = {
        ...(store.funds[createdId] || {}),
        ...storePayload,
      };
    } else {
      store.customFunds.unshift(normalizeRetirementFundPayload({
        id: `custom-${crypto.randomUUID()}`,
        ...storePayload,
      }));
    }
    await writeRetirementFundsStore(store);

    const createdFund = createdId
      ? buildRetirementFundResponse({ id: createdId, ...storePayload })
      : buildRetirementFundResponse(store.customFunds[0]);

    res.json({
      success: true,
      error: null,
      data: {
        fund: createdFund,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/retirement-funds/:fundId', requireAuth, async (req, res, next) => {
  try {
    const fundId = String(req.params.fundId || '').trim();
    if (!fundId) {
      res.status(400).json({ success: false, error: 'Identifiant de caisse manquant' });
      return;
    }

    const updates = req.body || {};
    const store = await readRetirementFundsStore();

    if (fundId.startsWith('custom-')) {
      const customIndex = store.customFunds.findIndex((fund) => fund.id === fundId);
      if (customIndex === -1) {
        res.status(404).json({ success: false, error: 'Caisse introuvable' });
        return;
      }

      const current = store.customFunds[customIndex];
      const updatedFund = normalizeRetirementFundPayload({
        ...current,
        name: stringValue(updates.name ?? current.name).trim(),
        phone: stringValue(updates.phone ?? current.phone).trim(),
        audience: stringValue(updates.audience ?? current.audience).trim(),
        requestMethod: stringValue(updates.requestMethod ?? current.requestMethod).trim(),
        requestDelay: stringValue(updates.requestDelay ?? current.requestDelay).trim(),
        aidAmount: stringValue(updates.aidAmount ?? current.aidAmount).trim(),
        therapistNote: stringValue(updates.therapistNote ?? current.therapistNote).trim(),
        website: stringValue(updates.website ?? current.website).trim(),
        logoUrl: stringValue(updates.logoUrl ?? current.logoUrl).trim(),
        lastEditedAt: new Date().toISOString(),
        lastEditedBy: req.appUser?.displayName || req.appUser?.email || '',
      });

      store.customFunds[customIndex] = updatedFund;
      await writeRetirementFundsStore(store);

      res.json({
        success: true,
        error: null,
        data: {
          fund: buildRetirementFundResponse(updatedFund),
        },
      });
      return;
    }

    const records = await queryAll(TABLES.caissesRetraiteComplementaires, { fields: FIELD_SETS.caissesRetraiteComplementaires });
    const record = records.find((entry) => String(entry.id) === fundId);
    if (!record) {
      res.status(404).json({ success: false, error: 'Caisse introuvable' });
      return;
    }

    if (normalizeEmail(field(record, 'nom')).replace(/\s+/g, ' ') === 'humanis') {
      res.status(410).json({ success: false, error: 'Cette caisse a été retirée' });
      return;
    }

    const meta = getRetirementFundMeta(field(record, 'nom') || '');
    const nextName = String(updates.name || meta?.displayName || field(record, 'nom') || '').trim();
    const nextPhone = String(updates.phone || '').trim();
    const nextAudience = String(updates.audience || '').trim();
    const nextRequestMethod = String(updates.requestMethod || '').trim();
    const nextRequestDelay = String(updates.requestDelay || '').trim();
    const nextAidAmount = String(updates.aidAmount || '').trim();
    const nextTherapistNote = String(updates.therapistNote || '').trim();
    const nextWebsite = String(updates.website || '').trim();
    const nextLogoUrl = String(updates.logoUrl || '').trim();
    const lastEditedAt = new Date().toISOString();

    const metadata = {
      name: nextName,
      phone: nextPhone,
      audience: nextAudience,
      requestMethod: nextRequestMethod,
      requestDelay: nextRequestDelay,
      aidAmount: nextAidAmount,
      therapistNote: nextTherapistNote,
      website: nextWebsite,
      logoUrl: nextLogoUrl,
      lastEditedAt,
      lastEditedBy: req.appUser?.displayName || req.appUser?.email || '',
    };
    // Bug fix 2026-05-13 — on persiste les champs étendus dans NocoDB
    // `metadata_json` (avant : uniquement filesystem `/tmp` éphémère
    // → perdus à chaque cold start Vercel).
    await updateRecord(TABLES.caissesRetraiteComplementaires, fundId, {
      nom: nullableString(nextName),
      numero_telephone_contact: nullableString(nextPhone),
      aide_complementaire: nullableString(nextTherapistNote),
      metadata_json: JSON.stringify(metadata),
    });

    store.funds[fundId] = {
      ...(store.funds[fundId] || {}),
      ...metadata,
    };
    await writeRetirementFundsStore(store);

    res.json({
      success: true,
      error: null,
      data: {
        fund: {
          id: fundId,
          name: nextName,
          phone: nextPhone,
          audience: nextAudience,
          requestMethod: nextRequestMethod,
          requestDelay: nextRequestDelay,
          aidAmount: nextAidAmount,
          therapistNote: nextTherapistNote,
          website: nextWebsite,
          logoUrl: nextLogoUrl || meta?.logoUrl || '',
          lastEditedAt,
        },
      },
    });
  } catch (error) {
    next(error);
  }
});

app.delete('/api/retirement-funds/:fundId', requireAuth, async (req, res, next) => {
  try {
    const fundId = String(req.params.fundId || '').trim();
    const store = await readRetirementFundsStore();
    if (fundId.startsWith('custom-')) {
      const count = store.customFunds.length;
      store.customFunds = store.customFunds.filter((fund) => fund.id !== fundId);
      if (store.customFunds.length === count) return res.status(404).json({ success: false, error: 'Caisse introuvable' });
    } else {
      const records = await queryAll(TABLES.caissesRetraiteComplementaires, { fields: ['nom'] });
      if (!records.some((record) => String(record.id) === fundId)) {
        return res.status(404).json({ success: false, error: 'Caisse introuvable' });
      }
      await callNocoTool('deleteRecords', { tableId: TABLES.caissesRetraiteComplementaires, records: [{ id: fundId }] });
      delete store.funds[fundId];
    }
    await writeRetirementFundsStore(store);
    res.status(204).end();
  } catch (error) { next(error); }
});

app.get('/api/mobile-sync/schema', requireAuth, async (_req, res, next) => {
  try {
    res.json({
      success: true,
      error: null,
      data: {
        mode: await mobileSyncStore.getMode(),
        schema: mobileSyncStore.schemaSpec,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/mobile-sync/migration-status', requireAuth, async (_req, res, next) => {
  try {
    res.json({
      success: true,
      error: null,
      data: await mobileSyncStore.getMigrationStatus(),
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/mobile-sync/schema-check', requireAuth, async (_req, res, next) => {
  try {
    res.json({
      success: true,
      error: null,
      data: await mobileSyncStore.getSchemaCheck(),
    });
  } catch (error) {
    next(error);
  }
});

app.post('/api/mobile-sync/migrate', requireAdmin, async (_req, res, next) => {
  try {
    res.json({
      success: true,
      error: null,
      data: await mobileSyncStore.migrateLocalToNocodb(),
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/dossiers', requireAuth, async (req, res, next) => {
  try {
    res.json(await getDossiersForApp(req.appUser));
  } catch (error) {
    next(error);
  }
});

// Airtable itself is read only. Exact airtable:rec... UUIDs identify dossiers.
app.get('/api/airtable/adaptation-dossiers', requireAuth, async (req, res, next) => {
  try {
    const fullName = stringValue(req.appUser?.ergoLabel).trim();
    if (req.appUser?.role !== 'ERGO' || !fullName) {
      res.status(403).json({ success: false, error: 'Intervenant requis' });
      return;
    }
    if (!process.env.AIRTABLE_TOKEN) {
      res.status(503).json({ success: false, error: 'Lecture Airtable indisponible' });
      return;
    }
    const firstName = fullName.split(/\s+/)[0];
    const read = createAirtableAdaptationReader({ token: process.env.AIRTABLE_TOKEN });
    const records = (await read(firstName, {
      fullName: fullName === 'Coralie' ? '' : fullName,
    }))
      .map(projectAirtableDossier);
    const dossierRows = await queryAll(TABLES.dossiers, {
      fields: ['uuid_source', 'patient_id', 'ergo_id'],
    });
    const scopedIds = new Set(filterDossiersByScopes(
      dossierRows.map((row) => ({
        id: stringValue(field(row, 'uuid_source')),
        ergoId: field(row, 'ergo_id'),
      })), req.appUser,
    ).map((row) => row.id));
    const scopedRows = dossierRows.filter((row) =>
      scopedIds.has(stringValue(field(row, 'uuid_source'))));
    const linked = resolveAirtableLinks(records, scopedRows);
    res.json({ success: true, error: null, data: { records: linked } });
  } catch (error) {
    next(error);
  }
});

const serializeAirtableSync = createKeyedSerialExecutor();
const airtableSyncProfiles = async (appUser) => {
  if (appUser?.role === 'ADMIN') {
    const { members } = await loadMemberRegistry();
    return [...new Set(members
      .filter((member) => ['ERGO', 'TECHNICIAN'].includes(member.role))
      .map((member) => stringValue(member.ergoLabel).trim())
      .filter(Boolean))];
  }
  if (['ERGO', 'TECHNICIAN'].includes(appUser?.role)) {
    const label = stringValue(appUser.ergoLabel).trim();
    if (label) return [label];
  }
  throw httpError(403, 'Profil intervenant requis');
};
const readAssignedAirtableDossiers = (read, ergoLabel) => {
  const firstName = ergoLabel.split(/\s+/)[0];
  return read(firstName, { fullName: ergoLabel.includes(' ') ? ergoLabel : '' });
};
const combinedAirtableResult = (results) => ({
  profiles: results,
  eligible: results.reduce((sum, item) => sum + (item.eligible || 0), 0),
  created: results.reduce((sum, item) => sum + (item.created || 0), 0),
  updated: results.reduce((sum, item) => sum + (item.updated || 0), 0),
  imported: results.reduce((sum, item) => sum + (item.imported || 0), 0),
  alreadyPresent: results.reduce((sum, item) => sum + (item.alreadyPresent || 0), 0),
  remaining: results.reduce((sum, item) => sum + item.remaining, 0),
  skipped: results.flatMap((item) => item.skipped.map((skip) => ({
    ...skip, profile: item.profile,
  }))),
});
const airtableRefreshPreviews = new Map();
const airtableRefreshPreviewTtlMs = 10 * 60 * 1000;
const currentAirtableSnapshot = async (profiles) => {
  const read = createAirtableAdaptationReader({ token: process.env.AIRTABLE_TOKEN });
  const [dossierRows, beneficiaryRows, baremeRows, housingRows, housingTypes, occupationTypes] = await Promise.all([
    queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
    queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
    queryAll(TABLES.baremesAnah, { fields: FIELD_SETS.baremesAnah }),
    queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
    queryAll(TABLES.typeDeLogement, { fields: FIELD_SETS.referencesLibelle }),
    queryAll(TABLES.statutOccupation, { fields: FIELD_SETS.referencesLibelle }),
  ]);
  const sourceRowsByProfile = [];
  for (const profile of profiles) {
    sourceRowsByProfile.push({ profile, sourceRows: await readAssignedAirtableDossiers(read, profile) });
  }
  return { dossierRows, beneficiaryRows, baremeRows, housingRows,
    housingTypes, occupationTypes, sourceRowsByProfile };
};
const currentAirtableRefreshPreview = async (snapshot) => {
  const dossierChanges = [];
  const noteChanges = [];
  const skipped = [];
  for (const { profile, sourceRows } of snapshot.sourceRowsByProfile) {
    const dossierPlan = await syncCurrentProfileDossiers({
      ergoLabel: profile, sourceRows, ...snapshot, dryRun: true, enhancedWeb: true,
    });
    dossierChanges.push(...dossierPlan.changes);
    skipped.push(...dossierPlan.skipped.map((item) => ({ ...item, profile })));
    const pendingCreateIds = new Set(dossierPlan.changes
      .filter((item) => item.kind === 'create').map((item) => item.id));
    const pendingReassignIds = new Set(dossierPlan.changes
      .filter((item) => item.fields.dossier.ergo_id).map((item) => item.id));
    const notePlan = await importCurrentProfileNotes({
      ergoLabel: profile, sourceRows, ...snapshot, dryRun: true,
      pendingCreateIds, pendingReassignIds,
      listNotePages: (patientId) => mobileSyncStore.listNotePagesByPatient(patientId),
    });
    noteChanges.push(...notePlan.changes);
    skipped.push(...notePlan.skipped.map((item) => ({ ...item, profile })));
  }
  const byId = new Map();
  for (const change of [...dossierChanges, ...noteChanges]) {
    const key = `${change.profile}:${change.id}`;
    const item = byId.get(key) ?? { id: change.id, profile: change.profile,
      name: change.name, kind: 'update', fields: {} };
    if (change.kind !== 'note') item.kind = change.kind;
    if (change.previousOwner) item.previousOwner = change.previousOwner;
    Object.assign(item.fields, change.fields);
    byId.set(key, item);
  }
  return {
    items: [...byId.values()].sort((a, b) =>
      a.profile.localeCompare(b.profile, 'fr') || a.id.localeCompare(b.id)),
    skipped: skipped.sort((a, b) =>
      a.profile.localeCompare(b.profile, 'fr') || a.id.localeCompare(b.id)),
  };
};
const airtableRefreshPreviewSignature = (preview) => crypto.createHash('sha256')
  .update(JSON.stringify(preview)).digest('hex');

app.post('/api/airtable/preview-current-dossiers', requireAuth, async (req, res, next) => {
  try {
    const profiles = await airtableSyncProfiles(req.appUser);
    if (!process.env.AIRTABLE_TOKEN) throw httpError(503, 'Lecture Airtable indisponible');
    const preview = await serializeAirtableSync('all-profiles', async () =>
      currentAirtableRefreshPreview(await currentAirtableSnapshot(profiles)));
    for (const [id, entry] of airtableRefreshPreviews) {
      if (entry.expiresAt < Date.now()) airtableRefreshPreviews.delete(id);
    }
    const previewId = crypto.randomUUID();
    airtableRefreshPreviews.set(previewId, {
      owner: req.appUser.email, profiles, expiresAt: Date.now() + airtableRefreshPreviewTtlMs,
      signature: airtableRefreshPreviewSignature(preview),
      itemIds: preview.items.map((item) => item.id),
    });
    res.json({ success: true, error: null, data: { previewId, ...preview } });
  } catch (error) { next(error); }
});

app.post('/api/airtable/apply-current-dossiers', requireAuth, async (req, res, next) => {
  try {
    const previewId = stringValue(req.body?.previewId).trim();
    const selectedIds = req.body?.selectedIds;
    const entry = airtableRefreshPreviews.get(previewId);
    if (!entry || entry.expiresAt < Date.now() || entry.owner !== req.appUser.email) {
      throw httpError(409, 'Prévisualisation expirée. Actualisez à nouveau.');
    }
    if (!Array.isArray(selectedIds) || selectedIds.some((id) =>
      typeof id !== 'string' || !entry.itemIds.includes(id)) || new Set(selectedIds).size !== selectedIds.length) {
      throw httpError(400, 'Sélection de dossiers invalide');
    }
    const profiles = await airtableSyncProfiles(req.appUser);
    if (JSON.stringify(profiles) !== JSON.stringify(entry.profiles)) {
      throw httpError(409, 'Les profils ont changé. Actualisez à nouveau.');
    }
    if (!process.env.AIRTABLE_TOKEN) throw httpError(503, 'Lecture Airtable indisponible');
    const result = await serializeAirtableSync('all-profiles', async () => {
      const snapshot = await currentAirtableSnapshot(profiles);
      const freshPreview = await currentAirtableRefreshPreview(snapshot);
      if (airtableRefreshPreviewSignature(freshPreview) !== entry.signature) {
        throw httpError(409, 'Les dossiers ont changé. Actualisez à nouveau.');
      }
      const selected = new Set(selectedIds);
      const updateFromAirtable = async (tableId, row, fields) => {
        if (!conditionalWriter) {
          await updateRecord(tableId, row.id, fields);
          return;
        }
        const write = await conditionalWriter({
          tableId, recordId: Number(row.id),
          expectedRevision: stringValue(field(row, SYNC_REVISION_FIELD)),
          writeId: crypto.randomUUID(), fields,
        });
        if (write.status !== 'applied') {
          throw httpError(409, 'Le dossier a changé pendant l’actualisation. Réessayez.');
        }
      };
      const results = [];
      for (const { profile, sourceRows } of snapshot.sourceRowsByProfile) {
        const profileResult = await syncCurrentProfileDossiers({
          ergoLabel: profile, sourceRows, ...snapshot,
          selectedIds: selected, maxChanges: Number.MAX_SAFE_INTEGER, enhancedWeb: true,
          createBeneficiary: (fields) => createRecord(TABLES.beneficiaires, fields),
          createDossier: (fields) => createRecord(TABLES.dossiers, fields),
          updateBeneficiary: (row, fields) => updateFromAirtable(TABLES.beneficiaires, row, fields),
          updateDossier: (row, fields) => updateFromAirtable(TABLES.dossiers, row, fields),
          createHousing: (fields) => createRecord(TABLES.logements, fields),
          updateHousing: (row, fields) => updateFromAirtable(TABLES.logements, row, fields),
        });
        results.push({ profile, ...profileResult });
      }
      const [dossierRows, beneficiaryRows] = await Promise.all([
        queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
        queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
      ]);
      for (const { profile, sourceRows } of snapshot.sourceRowsByProfile) {
        const notesResult = await importCurrentProfileNotes({
          ergoLabel: profile, sourceRows, dossierRows, beneficiaryRows,
          selectedIds: selected, maxChanges: Number.MAX_SAFE_INTEGER,
          listNotePages: (patientId) => mobileSyncStore.listNotePagesByPatient(patientId),
          upsertNotePage: (payload) => mobileSyncStore.upsertNotePage(payload),
        });
        const profileResult = results.find((item) => item.profile === profile);
        profileResult.imported = notesResult.imported;
        profileResult.skipped.push(...notesResult.skipped);
      }
      return combinedAirtableResult(results);
    });
    airtableRefreshPreviews.delete(previewId);
    res.json({ success: true, error: null, data: result });
  } catch (error) { next(error); }
});
app.post('/api/airtable/sync-current-dossiers', requireAuth, async (req, res, next) => {
  try {
    const profiles = await airtableSyncProfiles(req.appUser);
    if (!process.env.AIRTABLE_TOKEN) {
      res.status(503).json({ success: false, error: 'Lecture Airtable indisponible' });
      return;
    }
    const result = await serializeAirtableSync('all-profiles', async () => {
      const read = createAirtableAdaptationReader({ token: process.env.AIRTABLE_TOKEN });
      const [dossierRows, beneficiaryRows, baremeRows, housingRows, housingTypes, occupationTypes] = await Promise.all([
        queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
        queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
        queryAll(TABLES.baremesAnah, { fields: FIELD_SETS.baremesAnah }),
        queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
        queryAll(TABLES.typeDeLogement, { fields: FIELD_SETS.referencesLibelle }),
        queryAll(TABLES.statutOccupation, { fields: FIELD_SETS.referencesLibelle }),
      ]);
      const updateFromAirtable = async (tableId, row, fields) => {
        if (!conditionalWriter) {
          await updateRecord(tableId, row.id, fields);
          return;
        }
        const result = await conditionalWriter({
          tableId, recordId: Number(row.id),
          expectedRevision: stringValue(field(row, SYNC_REVISION_FIELD)),
          writeId: crypto.randomUUID(), fields,
        });
        if (result.status !== 'applied') {
          throw httpError(409, 'Le dossier a changé pendant l’actualisation. Réessayez.');
        }
      };
      const results = [];
      for (const ergoLabel of profiles) {
        const sourceRows = await readAssignedAirtableDossiers(read, ergoLabel);
        const profileResult = await syncCurrentProfileDossiers({
          ergoLabel, sourceRows, dossierRows, beneficiaryRows, baremeRows,
          housingRows, housingTypes, occupationTypes,
          enhancedWeb: req.body?.enhancedWeb === true,
          createBeneficiary: (fields) => createRecord(TABLES.beneficiaires, fields),
          createDossier: (fields) => createRecord(TABLES.dossiers, fields),
          updateBeneficiary: (row, fields) => updateFromAirtable(TABLES.beneficiaires, row, fields),
          updateDossier: (row, fields) => updateFromAirtable(TABLES.dossiers, row, fields),
          createHousing: (fields) => createRecord(TABLES.logements, fields),
          updateHousing: (row, fields) => updateFromAirtable(TABLES.logements, row, fields),
        });
        results.push({ profile: ergoLabel, ...profileResult });
      }
      return combinedAirtableResult(results);
    });
    res.json({ success: true, error: null, data: result });
  } catch (error) {
    next(error);
  }
});

app.post('/api/airtable/import-current-notes', requireAuth, async (req, res, next) => {
  try {
    if (req.body?.enhancedWeb !== true) {
      res.status(403).json({ success: false, error: 'Import web requis' });
      return;
    }
    const profiles = await airtableSyncProfiles(req.appUser);
    if (!process.env.AIRTABLE_TOKEN) {
      res.status(503).json({ success: false, error: 'Lecture Airtable indisponible' });
      return;
    }
    const result = await serializeAirtableSync('all-profiles', async () => {
      const read = createAirtableAdaptationReader({ token: process.env.AIRTABLE_TOKEN });
      const [dossierRows, beneficiaryRows] = await Promise.all([
        queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
        queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
      ]);
      const results = [];
      for (const ergoLabel of profiles) {
        const sourceRows = await readAssignedAirtableDossiers(read, ergoLabel);
        const profileResult = await importCurrentProfileNotes({
          ergoLabel, sourceRows, dossierRows, beneficiaryRows,
          listNotePages: (patientId) => mobileSyncStore.listNotePagesByPatient(patientId),
          upsertNotePage: (payload) => mobileSyncStore.upsertNotePage(payload),
        });
        results.push({ profile: ergoLabel, ...profileResult });
      }
      return combinedAirtableResult(results);
    });
    res.json({ success: true, error: null, data: result });
  } catch (error) {
    next(error);
  }
});

/// Génère le rapport de visite PDF pour un dossier donné. Retourne
/// directement les bytes du PDF en `application/pdf` avec un
/// `Content-Disposition: attachment` — le client n'a qu'à streamer
/// la réponse vers un téléchargement / un upload Drive / un attach
/// NocoDB selon ses besoins (voir Chunk 5).
///
/// Filtrage d'accès : `getDossiersForApp(req.appUser)` applique déjà
/// les scopes de l'utilisateur. On cherche le dossier dans cette
/// liste — un appel à un dossierId hors scope renvoie 404 plutôt que
/// 403 pour ne pas leak l'existence de dossiers d'autres ergos.
///
/// L'header `X-Report-Stats` est joint à la réponse en debug — le
/// client peut le lire pour afficher "X champs remplis, Y absents
/// du template" et détecter une dérive de mapping.
/**
 * Lecture (sans middleware HTTP) des sanitaires pour un dossierId.
 * Réutilisable depuis le générateur de rapport. Renvoie `null` si
 * aucune ligne n'existe pour ce dossier — le PDF aura simplement
 * page 6 vide, ce qui est OK.
 */
const fetchSanitairesForDossier = async (dossierId) => {
  const records = await queryAll(TABLES.diagnosticSanitaires, {
    fields: FIELD_SETS.diagnosticSanitaires,
  });
  const record = latestByFieldValue(records, 'dossier_id', dossierId);
  if (!record) return null;
  const sdbFromJson = parseJsonArrayField(field(record, 'sdb_instances_json'));
  const wcFromJson = parseJsonArrayField(field(record, 'wc_instances_json'));
  return {
    id: field(record, 'uuid_source') || String(record.id),
    dossierId: field(record, 'dossier_id'),
    sdbInstances: sdbFromJson.length > 0
      ? sdbFromJson
      : buildLegacyBathroomInstances({
        sdbNiveauPiecesVie: toBool(field(record, 'sdb_niveau_pieces_vie')),
        sdbBaignoire: toBool(field(record, 'sdb_baignoire')),
        sdbBaignoireHauteur: toNumber(field(record, 'sdb_baignoire_hauteur')),
        sdbBacDouche: toBool(field(record, 'sdb_bac_douche')),
        sdbBacDoucheHauteur: toNumber(field(record, 'sdb_bac_douche_hauteur')),
        sdbVasqueSuspendue: toBool(field(record, 'sdb_vasque_suspendue')),
        sdbVasqueSuspendueHauteur: toNumber(field(record, 'sdb_vasque_suspendue_hauteur')),
        sdbVasqueColonne: toBool(field(record, 'sdb_vasque_colonne')),
        sdbVasqueColonneHauteur: toNumber(field(record, 'sdb_vasque_colonne_hauteur')),
        sdbMeubleVasque: toBool(field(record, 'sdb_meuble_vasque')),
        sdbMeubleVasqueHauteur: toNumber(field(record, 'sdb_meuble_vasque_hauteur')),
        sdbBidet: toBool(field(record, 'sdb_bidet')),
        sdbBidetHauteur: toNumber(field(record, 'sdb_bidet_hauteur')),
        sdbParoiDouche: toBool(field(record, 'sdb_paroi_douche')),
        sdbParoiDoucheHauteur: toNumber(field(record, 'sdb_paroi_douche_hauteur')),
        sdbSolGlissant: toBool(field(record, 'sdb_sol_glissant')),
        sdbMachineALaver: toBool(field(record, 'sdb_machine_a_laver')),
        sdbMachineALaverHauteur: toNumber(field(record, 'sdb_machine_a_laver_hauteur')),
        porteSdbLargeurSuffisante: toBoolOrNull(field(record, 'porte_sdb_largeur_suffisante')),
        porteSdbDimension: toNumber(field(record, 'porte_sdb_dimension')),
        porteSdbSensAdapte: toBoolOrNull(field(record, 'porte_sdb_sens_adapte')),
      }),
    wcInstances: wcFromJson.length > 0
      ? wcFromJson
      : buildLegacyWcInstances({
        wcNiveau: toBool(field(record, 'wc_niveau')),
        wcCuvetteBonneHauteur: toBool(field(record, 'wc_cuvette_bonne_hauteur')),
        wcCuvetteTropBasse: toBool(field(record, 'wc_cuvette_trop_basse')),
        wcCuvetteTropHaute: toBool(field(record, 'wc_cuvette_trop_haute')),
        wcCuvetteHauteur: toNumber(field(record, 'wc_cuvette_hauteur')),
        wcBarreRelevement: toBool(field(record, 'wc_barre_relevement')),
        porteWcLargeurSuffisante: toBoolOrNull(field(record, 'porte_wc_largeur_suffisante')),
        porteWcDimension: toNumber(field(record, 'porte_wc_dimension')),
        porteWcSensAdapte: toBoolOrNull(field(record, 'porte_wc_sens_adapte')),
        observationEquipementsUtilisation: stringValue(field(record, 'observation_equipements_utilisation')),
      }),
  };
};

/**
 * Résout la communauté de communes associée à la commune du bénéficiaire
 * pour la ligne EPCI du descriptif des aides prévisionnelles.
 *
 * Le dossier expose `patient.cityId` (= row Id de la table `communes`)
 * quand la commune est liée à NocoDB. Si la commune a été saisie en
 * libre ou que la relation EPCI est absente, on affiche `/` plutôt que
 * de laisser un champ vide ou une ancienne valeur du template.
 */
const resolveEpciLabelForPatient = patient => resolveReportEpciAid(patient, { queryAll, tables: TABLES });

/**
 * Mapping `categorie` (colonne NocoDB de mobile_visit_photos) → tag
 * canonique attendu par le générateur PDF (`generateVisitReport.mjs`
 * branche les photos par tag pour les slots de la page 8 et 9-10).
 *
 * Inverse de `TAG_TO_CAT` du script de migration. Doit rester aligné
 * avec `kVisitPhotoTags` côté Flutter (`models/visit_report_categories.dart`).
 */
const VISIT_PHOTO_CAT_TO_TAG = {
  logement: 'Visite - Logement',
  accessibilite: 'Visite - Accessibilité',
  sanitaires: 'Visite - Sanitaires',
  plan_avant: 'Visite - Plan avant',
  plan_apres: 'Visite - Plan après',
  autres: 'Visite - Autres',
};

/**
 * Liste les photos visite d'un patient. Source primaire :
 * `mobile_visit_photos` (table dédiée depuis 2026-04-30). Fallback
 * legacy : `mobile_documents` filtré par tags `Visite - *` pour les
 * dossiers ayant encore des photos avant migration complète côté
 * Flutter (transition).
 *
 * Format de retour uniforme — chaque entry a `id`, `tags`, `mimeType`,
 * + un champ `_source` ('visit_photo' | 'document') consommé par
 * `fetchImageBytesForReport` pour router vers la bonne table.
 */
const fetchVisitPhotosForPatient = async (patientId) => {
  const photos = [];

  // 1) Nouvelle source : mobile_visit_photos
  //
  // ⚠️ Filtre crucial (2026-05-04) : on n'inclut que les rows AVEC
  // un `contenu_base64` non vide. Le pipeline d'upload Flutter
  // (`photos_tab.dart` → `importDocumentBytes`) cible TOUJOURS
  // `mobile_documents` ; `mobile_visit_photos` ne se peuple que via
  // une migration post-coup qui a laissé certains rows en STUB
  // (UUID + métadonnées, mais 0 byte de contenu). Avant ce fix, les
  // stubs étaient quand même listés comme source primaire et la dédup
  // par `clientDocumentId` (étape 2 plus bas) masquait ensuite la vraie
  // photo dans `mobile_documents` → le slot du PDF restait vide.
  try {
    const records = await queryAll(TABLES.visitPhotos, {
      fields: [
        'uuid_source',
        'beneficiaire_id',
        'client_document_id',
        'titre',
        'nom_fichier',
        'mime_type',
        'categorie',
        'category_order',
        'contenu_base64',
        'created_at1',
        'updated_at1',
      ],
    });
    const matching = records.filter((r) => {
      if (String(field(r, 'beneficiaire_id') || '') !== String(patientId)) {
        return false;
      }
      const inline = stringValue(field(r, 'contenu_base64')).trim();
      // Si pas de contenu inline → row de migration stub, on l'ignore
      // pour laisser le fallback `mobile_documents` (étape 2) prendre
      // le relais. Quand la migration sera complète (chunks ajoutés ou
      // base64 backfillé), cette ligne deviendra équivalente à la
      // version d'avant — pas de regression.
      return inline.length > 0;
    });
    for (const r of matching) {
      const cat = String(field(r, 'categorie') || '').trim().toLowerCase();
      const tag = VISIT_PHOTO_CAT_TO_TAG[cat] || 'Visite - Autres';
      photos.push({
        id: field(r, 'uuid_source') || String(r.id),
        clientDocumentId: field(r, 'client_document_id') || '',
        title: field(r, 'titre') || '',
        fileName: field(r, 'nom_fichier') || '',
        mimeType: field(r, 'mime_type') || 'image/jpeg',
        tags: [tag],
        categoryOrder: parseOptionalFiniteNumber(field(r, 'category_order')),
        updatedAt:
            field(r, 'updated_at1') || field(r, 'UpdatedAt') || null,
        // Marqueur consommé par fetchImageBytesForReport pour router
        // vers la table mobile_visit_photos (au lieu de mobile_documents).
        _source: 'visit_photo',
      });
    }
  } catch (error) {
    console.warn(
      '[report] échec query mobile_visit_photos :',
      error?.message || error,
    );
  }

  // 2) Fallback legacy : mobile_documents filtré par tag visite (pour
  //    les rows pas encore migrées — le client Flutter peut encore
  //    poster ici tant que le refactor Flutter n'est pas fini).
  try {
    const docs = await mobileSyncStore.listDocumentsByPatient(patientId, {});
    const normalizeTag = (s) => String(s || '')
      .toLowerCase()
      .normalize('NFD')
      .replace(/[̀-ͯ]/g, '')
      .replace(/\s+/g, ' ')
      .trim();
    const visitTagsNormalized = new Set([
      'visite - logement',
      'visite - accessibilite',
      'visite - sanitaires',
      'visite - plan avant',
      'visite - plan apres',
      'visite - autres',
    ]);
    // Une photo appartient à une visite si son tag matche EXACTEMENT
    // une base OU si elle porte un suffixe `(#N)` indiquant une
    // section supplémentaire ajoutée par l'ergo via « + Ajouter une
    // partie » (ex. « Visite - Sanitaires (#1) »). Sans le 2e check,
    // les photos extras étaient silencieusement filtrées et n'arrivaient
    // jamais au générateur (rapporté 2026-05-05 sur BARBIER Léon).
    const matchesVisitBase = (tag) => {
      const tn = normalizeTag(tag);
      if (visitTagsNormalized.has(tn)) return true;
      const m = tn.match(/^(.+) \(#\d+\)$/);
      return Boolean(m && visitTagsNormalized.has(m[1]));
    };
    for (const doc of asArray(docs)) {
      const mime = String(doc?.mimeType || '');
      if (!mime.startsWith('image/')) continue;
      const hasVisitTag = asArray(doc?.tags).some(matchesVisitBase);
      if (!hasVisitTag) continue;
      // Si la photo existe déjà dans `mobile_visit_photos`, on garde cette
      // source pour les bytes mais on fusionne les métadonnées legacy
      // `mobile_documents` : titre renommé et tags PDF (`__pdf_show_label`)
      // peuvent y être plus à jour. Sans cette fusion, le switch "Afficher
      // le nom dans le PDF" était perdu dès que la source primaire était
      // `mobile_visit_photos`.
      const cid = String(doc?.clientDocumentId || '');
      const existing = photos.find((p) => (
        (cid && String(p.clientDocumentId || '') === cid)
        || String(p.id || '') === String(doc?.id || '')
      ));
      if (existing) {
        const docTags = asArray(doc?.tags).map((tag) => String(tag));
        if (docTags.length > 0) {
          existing.tags = Array.from(new Set([
            ...asArray(existing.tags).map((tag) => String(tag)),
            ...docTags,
          ]));
        }
        const docTitle = stringValue(doc?.title).trim();
        if (docTitle) existing.title = docTitle;
        const docFileName = stringValue(doc?.fileName).trim();
        if (docFileName) existing.fileName = docFileName;
        const docOrder = parseOptionalFiniteNumber(doc?.categoryOrder);
        if (docOrder !== null) existing.categoryOrder = docOrder;
        continue;
      }
      photos.push({
        ...doc,
        _source: 'document',
      });
    }
  } catch (error) {
    console.warn(
      '[report] échec listDocumentsByPatient (fallback) :',
      error?.message || error,
    );
  }

  return photos;
};

/**
 * Liste les notes-pages de l'onglet Plans pour un patient/dossier.
 * Filtre côté API par `tabKey='Plans'`. Renvoie celles avec un
 * `planPhase` défini ('avant' ou 'apres'). Trie par pageNumber.
 */
const fetchPlanNotePagesForPatient = async (patientId, dossierId) => {
  try {
    const pages = await mobileSyncStore.listNotePagesByPatient(patientId, {
      tabKey: 'Plans',
    });
    return asArray(pages)
      .filter((pg) => pg && (pg.planPhase === 'avant' || pg.planPhase === 'apres'))
      // Optionnel : restreindre au scope du dossier passé. Utile si
      // l'ergo a plusieurs dossiers pour le même patient (rare).
      .filter((pg) => !dossierId || !pg?.scopeId || String(pg.scopeId) === String(dossierId))
      .sort((a, b) => Number(a.pageNumber) - Number(b.pageNumber));
  } catch (error) {
    console.warn('[report] échec listNotePagesByPatient :', error?.message || error);
    return [];
  }
};

/** Written report sources, including historical prose for read-only migration.
 * Environment reuses beneficiary notes; medical/autonomy handwriting keeps its
 * own identity. Canonical text wins after the first edit, including a clear.
 */
const fetchContexteNotePagesForPatient = async (patientId, dossierId) => {
  try {
    const allTabs = await Promise.all([
      mobileSyncStore.listNotePagesByPatient(patientId, { tabKey: 'Bénéficiaire-Notes' }),
      mobileSyncStore.listNotePagesByPatient(patientId, { tabKey: 'Contexte de vie-Habitudes' }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Contexte de vie-Médical',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Contexte de vie-Autonomie',
      }),
    ]);
    return selectCanonicalNotePages(allTabs.flat(), { patientId, dossierId })
      .filter((pg) => !!pg)
      // Filtre scope tolérant : dossierId match OU patientId match OU
      // scopeId vide (cf. fetchVadOverlayNotesForReport pour le rationale).
      // Sans ce relâchement, les notes Contexte de vie étaient
      // rejetées car `saveDrawingJson` ne push pas de dossierId, donc
      // le sync_service fallback `scopeId = patientId` ≠ dossierId.
      .filter((pg) => {
        if (!dossierId) return true;
        const scopeId = pg?.scopeId;
        if (!scopeId) return true;
        const s = String(scopeId);
        if (s === String(dossierId)) return true;
        if (patientId && s === String(patientId)) return true;
        return false;
      })
      .sort((a, b) => Number(a.pageNumber) - Number(b.pageNumber));
  } catch (error) {
    console.warn('[report] échec contexte notes :', error?.message || error);
    return [];
  }
};

/**
 * Récupère les NotesWidget VAD qui ont remplacé l'ancien onglet
 * « Observations » (cf. demande utilisateur 2026-04-28). tabKeys
 * sources :
 *   - `Préconisations-Projet`     → page 7 PDF, champ « Projet ou souhait
 *                                   de l'usager »
 *   - `Préconisations-Résumé`     → page 7 PDF, champ « Résumé des
 *                                   préconisations »
 *   - `Accessibilité-Notes`       → page 5 PDF, champ `Observations1`
 *                                   (« Observations sur l'accessibilité »).
 *                                   Note unique partagée entre TOUTES les
 *                                   sous-sections de l'onglet Accessibilité
 *                                   (Général / Niveaux / Équipements /
 *                                   Extérieur), comme la note Sanitaires
 *                                   est partagée entre SDB et WC.
 *                                   Demande utilisateur 2026-04-29 :
 *                                   « la note ecrite (comme sanitaire avec
 *                                    wc et salle de bain) doit être associé
 *                                    entre chaque page de accessibilité ».
 *                                   Fallback legacy sur les anciens tabKeys
 *                                   par sous-section pour les dossiers déjà
 *                                   saisis avant cette unification.
 *
 * Assemble les textes distincts des pages d'un même tabKey
 * (séparateur double-newline) si l'ergo a fait défiler plusieurs
 * pages dans le NotesWidget. Renvoie un objet plat avec :
 *   - `projet` : page 7 PDF
 *   - `resume` : page 7 PDF
 *   - `accessibilite` : page 5 PDF (Observations1)
 * Si aucune note n'existe pour un tabKey, le champ correspondant
 * est `null`.
 */
const fetchVadOverlayNotesForReport = async (patientId, dossierId) => {
  if (!patientId) {
    return {
      projet: null,
      resume: null,
      accessibilite: null,
      sanitaires: null,
    };
  }
  try {
    const [
      projetPages,
      resumePages,
      accSharedPages,
      accGeneralPages,
      accNiveauxPages,
      accExterieurPages,
      legacyEquipPages,
      sanitairesUnifiedPages,
      sdbPages,
      wcPages,
    ] = await Promise.all([
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Préconisations-Projet',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Préconisations-Résumé',
      }),
      // NOUVEAU (2026-04-29) : tabKey unique partagé entre toutes les
      // sous-sections Accessibilité. Cf. visit_report_screen
      // _kSharedAccessibiliteNotesTabKey.
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Accessibilité-Notes',
      }),
      // Refonte 2026-05-13 (visit_report_screen.dart) : les 4
      // sous-sections d'Accessibilité ont chacune leur propre tabKey
      // (`Général`, `Niveaux`, `Équipements`, `Extérieur`). Avant le
      // fix 2026-05-15, on lisait Général + Extérieur + Équipements
      // mais on AVAIT OUBLIÉ « Niveaux » → les notes saisies dans le
      // panneau latéral de la sous-section Niveaux n'apparaissaient
      // pas dans le champ « Observations sur l'accessibilité » du
      // rapport PDF (bug reporté sur Girard Suzanne).
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Accessibilité-Général',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Accessibilité-Niveaux',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Accessibilité-Extérieur',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Accessibilité-Équipements',
      }),
      // NOUVEAU (2026-04-29 v2) : note unifiée SDB+WC sous le tabKey
      // partagé `Sanitaires-Notes`. Avant : 2 tabKeys séparés (`Salle
      // de bain-Équipements` + `WC-Config. & équipements`) — purgés
      // depuis (cf. `purgeLegacySanitairesNotes`). Désormais SDB et
      // WC partagent la même note dans l'app, qui alimente le champ
      // `obs` page 6 PDF (« Observations sur les équipements et
      // utilisation »).
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Sanitaires-Notes',
      }),
      // Fallback legacy : pour les rares dossiers où l'admin n'aurait
      // pas encore re-saisi la note sous le nouveau tabKey unifié,
      // on lit aussi les anciens — au cas où une ligne aurait été
      // restaurée depuis un backup. Inoffensif si vide.
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'Salle de bain-Équipements',
      }),
      mobileSyncStore.listNotePagesByPatient(patientId, {
        tabKey: 'WC-Config. & équipements',
      }),
    ]);
    const joinPages = (pages, options) => {
      const filtered = asArray(pages)
        .filter((pg) => !!pg)
        // Filtre scope : on accepte les notes dont le scopeId est :
        //  • absent (note legacy ou patient-level)
        //  • égal au dossierId (note vraiment scoped au dossier)
        //  • égal au patientId (cas réel : Flutter `saveDrawingJson` ne
        //    push PAS de dossierId dans le payload, donc le sync_service
        //    fallback `scopeId = patientId`. Sans ce 3ème cas, TOUTES
        //    les notes Préconisations / Contexte / SDB / WC se voyaient
        //    rejetées et le PDF restait vide — bug reporté 2026-04-29).
        .filter((pg) => {
          if (!dossierId) return true;
          const scopeId = pg?.scopeId;
          if (!scopeId) return true;
          const s = String(scopeId);
          if (s === String(dossierId)) return true;
          if (patientId && s === String(patientId)) return true;
          return false;
        })
        .sort((a, b) => Number(a.pageNumber) - Number(b.pageNumber));
      const text = joinReportNotePagesText(filtered, options);
      // An explicitly cleared canonical observation must also suppress legacy fallback.
      if (options?.canonicalPageZero && filtered.some((pg) => {
        if (Number(pg.pageNumber) !== 0) return false;
        try { return JSON.parse(String(pg.drawingJson || '{}')).noteTextInitialized === true; }
        catch { return false; }
      })) return text;
      return text || null;
    };
    // `accessibilite` du PDF (page 5 / champ `Observations1` =
    // « Observations sur l'accessibilité ») : priorité au tabKey
    // unifié `Accessibilité-Notes` (note partagée entre toutes les
    // sous-sections). Fallback : on assemble les anciens tabKeys par
    // sous-section pour les dossiers historiques (Général + Extérieur
    // + Équipements). Une fois le déploiement passé, la note unifiée
    // gagne automatiquement.
    const accSharedText = joinPages(accSharedPages);
    const accGeneralText = joinPages(accGeneralPages);
    const accNiveauxText = joinPages(accNiveauxPages);
    const accExterieurText = joinPages(accExterieurPages);
    const legacyEquipText = joinPages(legacyEquipPages);
    const accessibilite = (() => {
      if (accSharedText && accSharedText.trim()) return accSharedText;
      // Fix 2026-05-15 : on inclut `accNiveauxText` (tabKey
      // `Accessibilité-Niveaux`) qui était auparavant omis — la note
      // saisie dans la sous-section « Niveaux » du panneau
      // Accessibilité ne remontait pas dans le rapport PDF.
      const mergedLegacy = [
        accGeneralText,
        accNiveauxText,
        accExterieurText,
        legacyEquipText,
      ]
        .filter((s) => typeof s === 'string' && s.trim())
        .join('\n\n');
      return mergedLegacy.trim() ? mergedLegacy : null;
    })();
    // `sanitaires` du PDF (page 6 / champ `obs` = « Observations sur
    // les équipements et utilisation ») : priorité au tabKey unifié
    // `Sanitaires-Notes` (note partagée SDB+WC depuis 2026-04-29).
    // Fallback : concat des anciens tabKeys séparés au cas où un
    // dossier historique aurait encore des lignes legacy après le
    // déploiement de la migration.
    const sanitairesUnifiedText = joinPages(sanitairesUnifiedPages, { canonicalPageZero: true });
    const sdbText = joinPages(sdbPages);
    const wcText = joinPages(wcPages);
    const sanitaires = (() => {
      if (sanitairesUnifiedText !== null) {
        return sanitairesUnifiedText;
      }
      const merged = [sdbText, wcText]
        .filter((s) => typeof s === 'string' && s.trim())
        .join('\n\n');
      return merged.trim() ? merged : null;
    })();
    // Diagnostic verbose retiré 2026-05-04 (audit) — exposait IDs
    // patient/dossier en clair dans les Vercel Functions Logs (donnée
    // santé indirecte). Le bug "obs vide" était lié au champ manquant
    // `observationEquipements` dans `observationsView` (cf. fix
    // generateVisitReport.mjs), rien à voir avec ces compteurs.
    return {
      projet: joinPages(projetPages),
      resume: joinPages(resumePages),
      accessibilite,
      sanitaires,
    };
  } catch (error) {
    console.warn('[report] échec fetchVadOverlayNotes :', error?.message || error);
    return {
      projet: null,
      resume: null,
      accessibilite: null,
      sanitaires: null,
    };
  }
};

/**
 * Liste les recommandations d'un dossier — réutilise la logique
 * de l'endpoint /api/visit-recommendations/:dossierId.
 */
const fetchVisitRecommendationsForDossier = async (dossierId) => {
  const items = await readReportRecommendations({
    readSnapshot: async () => {
      try {
        return await (await getVisitRecommendationsSnapshotStore()).read(dossierId);
      } catch (error) {
        // Older installations have only the legacy table. Once the snapshot
        // table exists, all other read failures must stop PDF generation.
        if (error?.code === 'VISIT_RECOMMENDATIONS_SNAPSHOT_NOT_PREPARED') return null;
        throw error;
      }
    },
    readLegacy: async () => {
      const tableId = await getVisitRecommendationsTableId();
      if (tableId) {
        const records = await queryAll(tableId, {
          fields: VISIT_RECOMMENDATION_FIELDS,
          where: `(dossier_id,eq,${JSON.stringify(String(dossierId))})`,
        });
        return records
          .map(mapVisitRecommendationRecord)
          .sort((left, right) => new Date(left.createdAt).getTime() - new Date(right.createdAt).getTime());
      }
      const store = await readVisitRecommendationsStore();
      return asArray(store.dossiers?.[dossierId]?.items);
    },
  });
  if (items.length === 0) return items;
  const wikiItems = await loadWikiLibrary({ requirePrimary: true });
  const wikiLookup = buildWikiRecommendationLookup(wikiItems);
  return items.map((item) => {
    const matchedWikiItem = resolveRecommendationWikiItem(item, wikiLookup);
    if (!matchedWikiItem) {
      return {
        ...item,
        wikiImageUrl: absoluteUrl(item?.wikiImageUrl),
      };
    }
    return {
      ...item,
      wikiItemId: stringValue(matchedWikiItem.id),
      wikiTitle: stringValue(matchedWikiItem.title),
      wikiImageUrl: absoluteUrl(matchedWikiItem.imageUrl),
      wikiTag: stringValue(matchedWikiItem.tags?.[0] || item?.wikiTag),
      wikiDescription: stringValue(matchedWikiItem.description),
    };
  });
};

const isPrivateIpAddress = (address) => {
  const raw = String(address || '').trim().toLowerCase().replace(/^::ffff:/, '');
  if (!raw) return true;
  const version = net.isIP(raw);
  if (version === 4) {
    const parts = raw.split('.').map((part) => Number(part));
    if (parts.length !== 4 || parts.some((part) => !Number.isInteger(part) || part < 0 || part > 255)) return true;
    const [a, b] = parts;
    return a === 0
      || a === 10
      || a === 127
      || (a === 100 && b >= 64 && b <= 127)
      || (a === 169 && b === 254)
      || (a === 172 && b >= 16 && b <= 31)
      || (a === 192 && b === 168)
      || a >= 224;
  }
  if (version === 6) {
    return raw === '::1'
      || raw === '::'
      || raw.startsWith('fe80:')
      || raw.startsWith('fc')
      || raw.startsWith('fd');
  }
  return false;
};

const isAllowedReportImageHost = (hostname) => {
  const normalized = String(hostname || '').trim().toLowerCase();
  if (!normalized || normalized === 'localhost' || normalized.endsWith('.localhost')) return false;
  if (REPORT_IMAGE_ALLOWED_HOSTS.has(normalized)) return true;
  return PROJECT_VERCEL_HOST_PATTERN.test(normalized);
};

const resolveSafeRemoteReportImageUrl = async (rawUrl) => {
  let parsed;
  try {
    parsed = new URL(String(rawUrl || '').trim());
  } catch {
    return null;
  }

  if (parsed.protocol !== 'https:') return null;
  if (parsed.username || parsed.password) return null;
  if (!isAllowedReportImageHost(parsed.hostname)) return null;
  if (isPrivateIpAddress(parsed.hostname)) return null;

  const resolvedAddresses = await dns.lookup(parsed.hostname, { all: true }).catch(() => []);
  if (resolvedAddresses.length === 0) return null;
  if (resolvedAddresses.some((entry) => isPrivateIpAddress(entry.address))) return null;
  return parsed;
};

/**
 * Récupère les bytes d'une image (document, URL allowlistée, data URL) sous
 * forme de Buffer + mimeType. Renvoie `null` si l'image n'est pas
 * accessible / le format ne convient pas. Appelé par le générateur
 * via le callback `fetchImageBytes`.
 */
const fetchImageBytesForReport = async (descriptor) => {
  try {
    if (!descriptor) return null;
    // `note_page` est un kind virtuel introduit pour le routing inline
    // (cf. buildInlineFirstFetcher). Si on arrive ici sans wrapper, ça
    // veut dire qu'il n'y a pas d'inline pour ce plan → on retourne
    // null et le générateur enchaîne sur previewDataUrl/previewUrl.
    if (descriptor.kind === 'note_page') return null;
    // Idem pour `inline_resolved` : descriptor factice utilisé quand
    // les bytes sont déjà résolus en amont (cf. générateur, étape 0
    // des plans). Le fetcher passé est inline, ce wrapper n'est pas
    // appelé — mais par sûreté on no-op.
    if (descriptor.kind === 'inline_resolved') return null;
    if (descriptor.kind === 'document' && descriptor.id) {
      // 1) Cas legacy : doc dans mobile_documents — go through the
      //    standard mobileSyncStore.getDocumentContent path.
      const content = await mobileSyncStore.getDocumentContent(descriptor.id);
      if (content?.buffer && content.buffer.length > 0) {
        return {
          buffer: content.buffer,
          mimeType: content.mimeType || 'image/jpeg',
        };
      }
      // 2) Cas nouveau : photo visite dans mobile_visit_photos (id =
      //    `uuid_source`). On lit directement le row + sa colonne
      //    `contenu_base64`. Ce path se déclenche pour les photos que
      //    `fetchVisitPhotosForPatient` a marquées `_source: 'visit_photo'`.
      try {
        const records = await queryAll(TABLES.visitPhotos, {
          fields: ['uuid_source', 'mime_type', 'contenu_base64'],
        });
        const match = records.find(
          (r) => String(field(r, 'uuid_source') || '') === String(descriptor.id),
        );
        if (match) {
          const base64 = String(field(match, 'contenu_base64') || '').trim();
          if (base64) {
            return {
              buffer: Buffer.from(base64, 'base64'),
              mimeType: field(match, 'mime_type') || 'image/jpeg',
            };
          }
        }
      } catch (error) {
        console.warn(
          '[report] échec query mobile_visit_photos :',
          error?.message || error,
        );
      }
      return null;
    }
    if (descriptor.kind === 'dataurl' && descriptor.dataUrl) {
      const m = String(descriptor.dataUrl).match(/^data:([^;]+);base64,(.+)$/);
      if (!m) return null;
      return {
        buffer: Buffer.from(m[2], 'base64'),
        mimeType: m[1] || 'image/png',
      };
    }
    if (descriptor.kind === 'url' && descriptor.url) {
      const rawUrl = String(descriptor.url || '').trim();
      const dataUrlMatch = rawUrl.match(/^data:([^;]+);base64,(.+)$/);
      if (dataUrlMatch) {
        return {
          buffer: Buffer.from(dataUrlMatch[2], 'base64'),
          mimeType: dataUrlMatch[1] || 'image/png',
        };
      }
      const localWikiImage = await readLocalWikiReportImage(rawUrl, {
        offlineDir: BUNDLED_WIKI_OFFLINE_DIR_PATH,
        uploadsDir: WIKI_LIBRARY_DIR_URL.pathname,
      });
      if (localWikiImage) return localWikiImage;
      const safeUrl = await resolveSafeRemoteReportImageUrl(rawUrl);
      if (!safeUrl) return null;
      const res = await fetch(safeUrl, { redirect: 'manual' });
      if (!res.ok) return null;
      const contentLength = Number(res.headers.get('content-length') || 0);
      if (contentLength > REPORT_IMAGE_MAX_BYTES) return null;
      const mimeType = String(res.headers.get('content-type') || 'image/jpeg').split(';', 1)[0].trim().toLowerCase();
      if (!['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(mimeType)) return null;
      const arrayBuffer = await res.arrayBuffer();
      if (arrayBuffer.byteLength > REPORT_IMAGE_MAX_BYTES) return null;
      return {
        buffer: Buffer.from(arrayBuffer),
        mimeType,
      };
    }
    return null;
  } catch (error) {
    console.warn('[report] échec fetchImageBytesForReport :', descriptor?.kind, error?.message || error);
    return null;
  }
};

/**
 * Lecture (sans middleware HTTP) des observations de synthèse pour
 * un dossier. Renvoie `null` si pas de ligne — page 7 du rapport
 * reste vide.
 */
const fetchObservationsForDossier = async (dossierId) => {
  const records = await queryAll(TABLES.observations, {
    fields: FIELD_SETS.observations,
  });
  const record = latestByFieldValue(records, 'dossier_id', dossierId);
  if (!record) return null;
  return {
    id: field(record, 'uuid_source') || String(record.id),
    dossierId: field(record, 'dossier_id'),
    observationEquipements: stringValue(field(record, 'observation_equipements')),
    projetSouhaitUsage: stringValue(field(record, 'projet_souhait_usage')),
    resumePreconisations: stringValue(field(record, 'resume_preconisations')),
  };
};

/**
 * Parse les assets inline (multipart) envoyés par le client Flutter
 * avec la requête de génération PDF. Permet au client d'embarquer les
 * bytes des images locales (photos VAD non-encore-syncées, plans PNG
 * rasterisés) directement dans la requête, garantissant que le PDF
 * reflète l'état SQLite local même quand la sync NocoDB est en retard
 * ou intermittente. Cf. discussion edge case « réseau intermittent ».
 *
 * Convention de fieldname multipart :
 *   - `inline_doc_<localId>` : binary blob d'une photo
 *   - `inline_doc_<localId>_meta` : champ texte JSON `{fileName, mimeType, tags, dossierId, title}`
 *   - `inline_doc_order` : JSON `[{id, categoryOrder}]` pour l'ordre local
 *   - `inline_plan_<localId>` : binary blob PNG d'un plan rasterisé
 *   - `inline_plan_<localId>_meta` : JSON `{planPhase, pageNumber, scopeId}`
 *
 * Retourne :
 *   { documents: Map<localId, doc>, documentOrder: Map<localId, number>, plans: Map<localId, plan> }
 */
const parseOptionalFiniteNumber = (raw) => {
  const value = Number(raw);
  return raw !== null && raw !== undefined && raw !== '' && Number.isFinite(value)
    ? value
    : null;
};

const parseInlineReportAssets = (req) => {
  const documents = new Map();
  const documentOrder = new Map();
  const plans = new Map();
  const files = Array.isArray(req?.files) ? req.files : [];
  const body = req?.body || {};

  const rawDocumentOrder = body.inline_doc_order;
  if (typeof rawDocumentOrder === 'string' && rawDocumentOrder.length > 0) {
    try {
      const parsed = JSON.parse(rawDocumentOrder);
      if (Array.isArray(parsed)) {
        for (const item of parsed) {
          const id = String(item?.id || '').trim();
          const order = parseOptionalFiniteNumber(item?.categoryOrder);
          if (id && order !== null) documentOrder.set(id, order);
        }
      }
    } catch {
      // Ordre invalide : non bloquant, les photos retombent sur l'ordre distant.
    }
  }

  for (const file of files) {
    const fname = String(file?.fieldname || '');
    let match = fname.match(/^inline_doc_(.+)$/);
    if (match) {
      const localId = match[1];
      let meta = {};
      const rawMeta = body[`inline_doc_${localId}_meta`];
      if (typeof rawMeta === 'string' && rawMeta.length > 0) {
        try { meta = JSON.parse(rawMeta); } catch { /* meta invalide, on continue */ }
      }
      const tags = Array.isArray(meta.tags) ? meta.tags.map(String) : [];
      documents.set(localId, {
        id: localId,
        clientDocumentId: localId,
        fileName: String(meta.fileName || file.originalname || `${localId}.bin`),
        mimeType: String(meta.mimeType || file.mimetype || 'application/octet-stream'),
        tags,
        title: typeof meta.title === 'string' ? meta.title : '',
        categoryOrder: parseOptionalFiniteNumber(meta.categoryOrder)
          ?? documentOrder.get(localId)
          ?? null,
        dossierId: typeof meta.dossierId === 'string' ? meta.dossierId : null,
        buffer: file.buffer,
      });
      continue;
    }
    match = fname.match(/^inline_plan_(.+)$/);
    if (match) {
      const localId = match[1];
      let meta = {};
      const rawMeta = body[`inline_plan_${localId}_meta`];
      if (typeof rawMeta === 'string' && rawMeta.length > 0) {
        try { meta = JSON.parse(rawMeta); } catch { /* meta invalide */ }
      }
      plans.set(localId, {
        id: localId,
        planPhase: typeof meta.planPhase === 'string' ? meta.planPhase : null,
        pageNumber: Number.isFinite(Number(meta.pageNumber)) ? Number(meta.pageNumber) : 0,
        scopeId: typeof meta.scopeId === 'string' ? meta.scopeId : null,
        mimeType: String(meta.mimeType || file.mimetype || 'image/png'),
        buffer: file.buffer,
      });
    }
  }

  return { documents, documentOrder, plans };
};

const inlineReportAssetBytes = (inlineAssets) => {
  let total = 0;
  for (const asset of inlineAssets.documents.values()) {
    total += Number(asset?.buffer?.byteLength || asset?.buffer?.length || 0);
  }
  for (const asset of inlineAssets.plans.values()) {
    total += Number(asset?.buffer?.byteLength || asset?.buffer?.length || 0);
  }
  return total;
};

/**
 * Construit un wrapper de `fetchImageBytesForReport` qui privilégie le
 * cache inline. Si le descriptor cible un document/plan que le client
 * a embarqué dans la requête multipart, on lit les bytes directement
 * depuis le buffer en mémoire (zéro round-trip NocoDB). Sinon fallback
 * sur le fetcher d'origine (lecture NocoDB ou data URL ou URL HTTP).
 *
 * Effet : la génération PDF n'est plus sensible au délai de sync. Si
 * l'ergo ferme un VAD au moment où une partie des photos viennent
 * d'être uploadées et l'autre pas encore, le PDF a quand même toutes
 * les images parce qu'elles sont dans la requête.
 */
const buildInlineFirstFetcher = (inlineAssets) => async (descriptor) => {
  // Documents (photos page 8) embarqués inline.
  if (descriptor && descriptor.kind === 'document' && descriptor.id) {
    const inline = inlineAssets.documents.get(String(descriptor.id));
    if (inline?.buffer && inline.buffer.length > 0) {
      return { buffer: inline.buffer, mimeType: inline.mimeType || 'image/jpeg' };
    }
  }
  // Plans (pages 9-10) embarqués inline. Le générateur appelle avec
  // `{kind: 'note_page', id}` AVANT d'essayer previewDataUrl, donc on
  // intercepte ici. Si pas en cache → null → le générateur enchaîne
  // sur le fallback NocoDB (previewDataUrl persisté côté serveur).
  if (descriptor && descriptor.kind === 'note_page' && descriptor.id) {
    const inline = inlineAssets.plans.get(String(descriptor.id));
    if (inline?.buffer && inline.buffer.length > 0) {
      return { buffer: inline.buffer, mimeType: inline.mimeType || 'image/png' };
    }
    return null; // pas d'inline pour ce plan → fallback dans le générateur
  }
  return fetchImageBytesForReport(descriptor);
};

/**
 * Fusionne la liste de photos remontée par NocoDB avec les documents
 * inline embarqués par le client. Les inline gagnent sur les remote en
 * cas de doublon d'id (plus à jour côté local). Les inline absents de
 * NocoDB sont ajoutés à la liste — c'est le cas de l'edge case réseau
 * intermittent : photo non-encore-uploadée mais présente côté SQLite.
 *
 * On filtre quand même par tags VAD pour cohérence avec la sémantique
 * de fetchVisitPhotosForPatient (page 8 = uniquement les photos taggées
 * Visite-*).
 */

/**
 * Fusionne les plans NocoDB avec les plans inline. Critère d'identité :
 * `localId` (id côté client). Si NocoDB a un plan avec un autre id mais
 * la même phase/page, on garde les deux côte à côte ; le générateur
 * PDF déduplique par slot s'il y a saturation (4 slots seulement).
 */
const mergeInlineNotePages = (remotePages, inlineMap) => {
  const merged = [];
  const seenIds = new Set();
  for (const inline of inlineMap.values()) {
    if (!inline.planPhase) continue;
    merged.push({
      id: inline.id,
      planPhase: inline.planPhase,
      pageNumber: inline.pageNumber || 0,
      scopeId: inline.scopeId,
      // Pas de `previewDataUrl` côté server-side ; le générateur passera
      // par fetchImageBytes(notePageId) → cache inline → buffer direct.
      previewDataUrl: null,
      _inline: true,
    });
    seenIds.add(String(inline.id));
  }
  for (const page of Array.isArray(remotePages) ? remotePages : []) {
    if (!page) continue;
    if (seenIds.has(String(page.id))) continue;
    merged.push(page);
  }
  // Tri par phase puis pageNumber pour un ordre stable.
  return merged.sort((a, b) => {
    if (a.planPhase !== b.planPhase) {
      return String(a.planPhase || '').localeCompare(String(b.planPhase || ''));
    }
    return Number(a.pageNumber) - Number(b.pageNumber);
  });
};

const isReportDocument = (document) => asArray(document?.tags).some(
  (tag) => stringValue(tag).trim().toLowerCase() === 'rapport',
);

const deleteObsoleteReportDocuments = async ({
  patientId,
  dossierId,
  keepDocumentId,
  keepClientDocumentId,
}) => {
  if (!patientId || !dossierId) return 0;
  const documents = await mobileSyncStore.listDocumentsByPatient(patientId, {
    dossierId,
  });
  let deletedCount = 0;
  for (const document of documents) {
    if (!isReportDocument(document)) continue;
    const documentId = stringValue(document?.id);
    const clientDocumentId = stringValue(document?.clientDocumentId);
    if (keepDocumentId) {
      if (documentId === keepDocumentId) continue;
    } else if (clientDocumentId && clientDocumentId === keepClientDocumentId) {
      continue;
    }
    try {
      await mobileSyncStore.deleteDocument(documentId);
      deletedCount += 1;
    } catch (error) {
      console.warn(
        `[report] suppression ancien rapport ${documentId} échouée :`,
        error?.message || error,
      );
    }
  }
  return deletedCount;
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const retryReportPersistence = async (label, callback) => {
  let lastError;
  for (let attempt = 1; attempt <= REPORT_DIRECT_SAVE_RETRIES; attempt += 1) {
    try {
      return await callback();
    } catch (error) {
      lastError = error;
      if (attempt >= REPORT_DIRECT_SAVE_RETRIES) break;
      const delayMs = Math.round(REPORT_DIRECT_SAVE_RETRY_DELAY_MS * attempt);
      console.warn(
        `[report] ${label} échoué tentative ${attempt}/${REPORT_DIRECT_SAVE_RETRIES}, ` +
        `retry dans ${delayMs}ms :`,
        error?.message || error,
      );
      await sleep(delayMs);
    }
  }
  throw lastError;
};

app.post(
  '/api/reports/visit/:dossierId',
  requireAuth,
  conditionalReportMultipart,
  async (req, res, next) => {
  try {
    const dossierId = String(req.params.dossierId || '').trim();
    if (!dossierId) {
      throw httpError(400, 'dossierId manquant');
    }

    // 0) Parse les assets inline (multipart). Si la requête est en JSON
    // ou sans body, `inlineAssets.documents` et `.plans` sont vides → le
    // comportement est strictement identique à l'ancien endpoint.
    const inlineAssets = parseInlineReportAssets(req);
    if (inlineAssets.documents.size > 0 || inlineAssets.plans.size > 0) {
      const inlineBytes = inlineReportAssetBytes(inlineAssets);
      if (inlineBytes > REPORT_INLINE_TOTAL_MAX_BYTES) {
        throw httpError(
          413,
          'Trop de photos/plans à embarquer directement dans le rapport. '
          + 'La synchronisation doit terminer les fichiers avant la génération PDF.',
        );
      }
      console.log(
        `[report] inline assets reçus pour ${dossierId} : ` +
        `${inlineAssets.documents.size} doc(s) + ${inlineAssets.plans.size} plan(s), ` +
        `${inlineBytes} bytes`
      );
    }

    // 1) Dossier ciblé (1 seule row au lieu de tout charger).
    //
    // Avant 2026-05-07 : `getDossiersForApp(req.appUser)` chargeait
    // les 5 tables complètes (beneficiaires + dossiers + logements +
    // contextes + infos) puis filtrait — 30-60 s sur grosse base.
    // Maintenant : `getDossierByIdForApp` filtre dès NocoDB par
    // `uuid_source` puis par `beneficiaires_id` → ~1 s même cold.
    const dossier = await getDossierByIdForApp(dossierId, req.appUser);
    if (!dossier) {
      throw httpError(404, `Dossier ${dossierId} introuvable ou hors scope`);
    }

    const patientId = String(dossier?.patient?.id || '').trim();

    // 2) Tout en parallèle. Tout est optionnel — si l'ergo n'a pas
    // rempli telle ou telle section, le PDF a juste les zones vides.
    const [
      sanitaires,
      legacyObservations,
      remoteDocuments,
      remoteNotePages,
      contexteNotes,
      recommendations,
      vadOverlayNotes,
      caisseComplementaireResolved,
      epciResolved,
    ] = await Promise.all([
      fetchSanitairesForDossier(dossierId).catch((err) => {
        console.warn(`[report] échec fetch sanitaires pour ${dossierId}:`, err?.message || err);
        return null;
      }),
      fetchObservationsForDossier(dossierId).catch((err) => {
        console.warn(`[report] échec fetch observations pour ${dossierId}:`, err?.message || err);
        return null;
      }),
      patientId ? fetchVisitPhotosForPatient(patientId) : Promise.resolve([]),
      patientId ? fetchPlanNotePagesForPatient(patientId, dossierId) : Promise.resolve([]),
      patientId ? fetchContexteNotePagesForPatient(patientId, dossierId) : Promise.resolve([]),
      fetchVisitRecommendationsForDossier(dossierId),
      // NEW (2026-04-28) : les 3 textes VAD sont maintenant dans des
      // NotesWidget (Préconisations-Projet, Préconisations-Résumé,
      // Accessibilité-Équipements) au lieu de la table
      // `observations_synthese`. On lit les 2 sources et on merge —
      // les notes gagnent en priorité, observations_synthese reste un
      // fallback pour les dossiers historiques.
      patientId
        ? fetchVadOverlayNotesForReport(patientId, dossierId)
        : Promise.resolve({ projet: null, resume: null, observation: null }),
      // All selected complementary funds, globally deduplicated. Principal
      // funds belong in the correspondence and are excluded from this cell.
      retirementFundLabelsForReport(
        Array.isArray(dossier?.patient?.occupants)
          && dossier.patient.occupants.length > 0
          ? dossier.patient.occupants.map(
              (occ) => occ?.caissesRetraiteComplementaires || '',
            )
          : [dossier?.patient?.caissesRetraiteComplementaires || ''],
      ),
      resolveEpciLabelForPatient(dossier?.patient),
    ]);

    // 3) Merge inline + remote. Inline gagne en cas de doublon (state
    // local plus récent que NocoDB pendant la fenêtre intermittente).
    const documents = mergeInlineDocuments(
      await visitPhotoOrderStore.apply(patientId, remoteDocuments),
      inlineAssets.documents,
      inlineAssets.documentOrder,
      patientId,
    );
    const notePages = mergeInlineNotePages(remoteNotePages, inlineAssets.plans);

    // Inline assets are partial: missing local bytes do not imply deletion.
    // Document removal belongs exclusively to explicit delete operations.

    // 3b) Merge VAD overlay notes (nouvelle source) avec
    // `observations_synthese` (ancienne source). Notes gagnent.
    //
    // Champ `accessibiliteObservation` ajouté en avril 2026 — alimente
    // « Observations sur l'accessibilité » page 5 du PDF
    // (`Observations1`) à partir de la note PARTAGÉE entre toutes les
    // sous-sections de l'onglet Accessibilité (cf.
    // `_kSharedAccessibiliteNotesTabKey` côté Flutter et
    // `fetchVadOverlayNotesForReport.accessibilite` côté serveur).
    const observations = (() => {
      const base = legacyObservations || {
        id: null,
        dossierId,
        observationEquipements: '',
        projetSouhaitUsage: '',
        resumePreconisations: '',
      };
      return {
        ...base,
        projetSouhaitUsage:
          (vadOverlayNotes.projet && vadOverlayNotes.projet.trim()) ||
          base.projetSouhaitUsage,
        resumePreconisations:
          (vadOverlayNotes.resume && vadOverlayNotes.resume.trim()) ||
          base.resumePreconisations,
        // `observationEquipements` alimente `obs` page 6 PDF
        // (« Observations sur les équipements et utilisation »).
        // Source 2026-04-29 : concat des notes panneau Salle de bain
        // + WC (cf. fetchVadOverlayNotesForReport.sanitaires).
        // Fallback : observation legacy de `observations_synthese` pour
        // les dossiers historiques.
        observationEquipements: (() => {
          const fromNotes =
            (vadOverlayNotes.sanitaires &&
              vadOverlayNotes.sanitaires.trim()) || '';
          const fromLegacy = String(base.observationEquipements || '').trim();
          return fromNotes || fromLegacy;
        })(),
        accessibiliteObservation:
          (vadOverlayNotes.accessibilite &&
              vadOverlayNotes.accessibilite.trim()) ||
          null,
      };
    })();

    const pigPloermelResolved = await resolveReportPigPloermel(dossierId, { token: process.env.AIRTABLE_TOKEN });
    const ergoProfile = await resolveReportErgoProfile({ dossier, appUser: req.appUser });

    const { bytes, stats } = await generateVisitReport({
      dossier,
      sanitaires,
      observations,
      documents,
      notePages,
      // Notes Contexte de vie (sous-onglets Médical + Autonomie). Le
      // générateur extrait leur `textContent` pour remplir
      // « Environnement » et « Habitudes de vie » du PDF (demande
      // utilisateur).
      contexteNotes,
      recommendations,
      // Libellé pré-résolu pour la cellule « Caisse de retraite
      // complémentaire » de la page descriptif des aides
      // prévisionnelles : toutes les complémentaires sélectionnées,
      // dédupliquées pour l'ensemble du foyer, sans les principales.
      caisseComplementaireResolved,
      epciResolved,
      ergoProfile,
      pigPloermelResolved,
      // Wrapper inline-first : si le descriptor cible un asset embarqué
      // dans la requête multipart, on lit le buffer en mémoire (zéro
      // round-trip). Fallback sur le fetcher d'origine (NocoDB / URL).
      fetchImageBytes: buildInlineFirstFetcher(inlineAssets),
    });
    if (stats.recoImagesApplied !== stats.recoImagesRequested) {
      throw httpError(
        503,
        'Une illustration de préconisation est momentanément indisponible. Réessayez la génération du rapport.',
      );
    }
    const fileName = buildReportFileName(dossier);

    // Sauvegarde IMMÉDIATE du PDF dans NocoDB côté serveur.
    //
    // Pourquoi : le PDF est déjà en mémoire côté API. Le sauvegarder ici
    // évite au client Flutter de le ré-uploader ensuite, ce qui réduit les
    // risques terrain (connexion lente, gros PDF, proxy qui coupe le body).
    //
    // L'UUID du doc créé est retourné via le header `X-Saved-Doc-Uuid`
    // pour que Flutter puisse l'insérer directement comme `synced`
    // localement (sans queuer un upload qui ferait 413).
    //
    // Best-effort : si la sauvegarde NocoDB échoue malgré les retries, on
    // retourne quand même les bytes au Flutter. Il les importera localement
    // puis retentera l'upload via la file de sync au lieu de bloquer l'ergo.
    let savedDocUuid = '';
    try {
      const patientId = stringValue(dossier?.patient?.id);
      if (patientId && bytes && bytes.length > 0) {
        const contentBase64 = Buffer.from(bytes).toString('base64');
        // ID STABLE par dossier (pas de Date.now()) : `upsertDocument`
        // dédoublonne sur (beneficiaire_id, client_document_id), donc
        // un id stable garantit qu'une regénération REMPLACE la ligne
        // précédente au lieu d'en créer une nouvelle. Cf. règle déjà
        // appliquée côté Flutter dans `visit_report_screen.dart` :
        // « localId déterministe par dossier → 1 seul doc Rapport ».
        // Symptôme avant fix (2026-05-04) : l'ergo génère le PDF, voit
        // 2 lignes apparaître dans Documents (1 NocoDB direct + 1 polling
        // legacy), et chaque clic « Régénérer » ajoute encore 2 lignes.
        const documentLocalId = `doc_report_${dossierId}`;
        const titleNoExt = fileName.replace(/\.pdf$/i, '');
        const savedDoc = await retryReportPersistence(
          'sauvegarde PDF NocoDB',
          () => mobileSyncStore.upsertDocument({
            patientId,
            dossierId,
            documentLocalId,
            title: titleNoExt,
            fileName,
            mimeType: 'application/pdf',
            tags: ['Rapport'],
            contentBase64,
            patientFirstName: dossier?.patient?.firstName || '',
            patientLastName: dossier?.patient?.lastName || '',
            patientDisplayName:
              [dossier?.patient?.firstName, dossier?.patient?.lastName]
                .filter(Boolean)
                .join(' ')
                .trim(),
            dossierLabel:
              [dossier?.patient?.firstName, dossier?.patient?.lastName]
                .filter(Boolean)
                .join(' ')
                .trim(),
          }),
        );
        savedDocUuid = stringValue(savedDoc?.id || savedDoc?.uuid_source);
        let deletedReports = 0;
        try {
          deletedReports = await retryReportPersistence(
            'nettoyage anciens rapports',
            () => deleteObsoleteReportDocuments({
              patientId,
              dossierId,
              keepDocumentId: savedDocUuid,
              keepClientDocumentId: documentLocalId,
            }),
          );
        } catch (cleanupErr) {
          console.warn(
            `[report] nettoyage anciens rapports échoué (dossier=${dossierId}) :`,
            cleanupErr?.message || cleanupErr,
          );
        }
        console.log(
          `[report] PDF sauvegardé directement dans NocoDB ` +
          `(dossier=${dossierId}, uuid=${savedDocUuid.slice(0, 8)}…, ` +
          `${bytes.length} bytes, anciens rapports supprimés=${deletedReports})`,
        );
      }
    } catch (saveErr) {
      console.warn(
        `[report] échec sauvegarde directe NocoDB (dossier=${dossierId}) :`,
        saveErr?.message || saveErr,
      );
      // Fallback silencieux : Flutter retombera sur l'upload classique.
    }

    res.setHeader('Content-Type', 'application/pdf');
    res.setHeader(
      'Content-Disposition',
      `attachment; filename="${encodeURIComponent(fileName)}"`,
    );
    res.setHeader('X-Report-Stats', JSON.stringify(stats));
    if (savedDocUuid) {
      res.setHeader('X-Saved-Doc-Uuid', savedDocUuid);
    }
    // Bytes Uint8Array → Buffer pour Express.
    res.send(Buffer.from(bytes));
  } catch (error) {
    next(error);
  }
  },
);

app.post('/api/beneficiaires', requireAuth, async (req, res, next) => {
  try {
    const updates = req.body || {};
    const assignedErgoLabel = await resolveRequestedErgoLabel(req.appUser, updates.ergoId);
    const references = await loadBeneficiaryReferenceSets();
    await ensurePacseReference(updates, references);
    const fields = mapBeneficiaryUpdatesToFields(updates, references);
    const relationFieldNames = [
      'situation_proprietaire_id1',
      'statut_occupation_id1',
      'dependances_particulieres_id',
      'caisses_de_retraite_id',
      'caisses_de_retraite_complementaires_id',
      'categorie_revenu_id1',
    ];
    const relationFields = Object.fromEntries(
      Object.entries(fields).filter(([key]) => relationFieldNames.includes(key))
    );
    const baseFields = Object.fromEntries(
      Object.entries(fields).filter(([key]) => !relationFieldNames.includes(key))
    );

    if (!fields.nom) {
      throw new Error('Le nom du bénéficiaire est obligatoire');
    }

    // Clé d'idempotence — Flutter envoie son `local_id` (ex:
    // `patient_<timestamp>`) comme `clientLocalId`. On le réutilise
    // comme `uuid_source` du dossier (champ existant côté NocoDB, pas
    // de migration de schéma nécessaire). Si un dossier avec ce
    // `uuid_source` existe déjà → la création précédente a abouti
    // côté NocoDB mais la réponse n'est pas arrivée au client (timeout
    // Wi-Fi, lambda Vercel coupée…) ; le client a rejoué l'op, et
    // sans cette garde on créerait un duplicate. On renvoie les IDs
    // existants au lieu de re-créer.
    const clientLocalId = stringValue(updates.clientLocalId).trim();
    if (clientLocalId) {
      try {
        const existingDossiers = await queryAll(TABLES.dossiers, {
          fields: ['uuid_source', 'patient_id', 'beneficiaires_id'],
          where: `(uuid_source,eq,${JSON.stringify(clientLocalId)})`,
        });
        if (existingDossiers.length > 0) {
          const existing = existingDossiers[0];
          const beneficiaireRecordId = field(existing, 'beneficiaires_id');
          const existingPatientSyntheticId = beneficiaireRecordId
            ? syntheticBeneficiaryId(beneficiaireRecordId)
            : stringValue(field(existing, 'patient_id'));
          // ignore: avoid_print
          console.log(
            `[POST /beneficiaires] idempotent skip — dossier déjà créé (uuid_source=${clientLocalId})`,
          );
          res.status(200).json({
            success: true,
            error: null,
            data: {
              id: existingPatientSyntheticId,
              dossierId: clientLocalId,
              alreadyExisted: true,
            },
          });
          return;
        }
      } catch (err) {
        // Si la requête NocoDB échoue, on continue sur le chemin
        // normal de création (la garde côté Flutter reste un filet
        // de sécurité).
        console.warn('[POST /beneficiaires] idempotency check failed:', err?.message || err);
      }
    }

    const created = await createRecord(TABLES.beneficiaires, baseFields);
    if (Object.keys(relationFields).length > 0) {
      if (conditionalSyncEnabled) {
        // The creation owns the initial values; link fields are initialized
        // through the same atomic path, never the legacy updateRecords call.
        const result = await conditionalWriter({ tableId: TABLES.beneficiaires,
          recordId: Number(created.id), expectedRevision: field(created, SYNC_REVISION_FIELD),
          writeId: crypto.randomUUID(), fields: relationFields });
        if (result.status !== 'applied') throw new SyncMutationError(503, 'SYNC_CREATE_LINKS_UNCONFIRMED');
      } else {
        await updateRecord(TABLES.beneficiaires, created.id, relationFields);
      }
    }
    // `natureAccompagnement` : envoyé depuis le formulaire de création
    // côté Flutter (CreateBeneficiaryScreen). Champ dossier, pas
    // bénéficiaire — donc géré ici en direct, pas dans
    // `mapBeneficiaryUpdatesToFields`. Whitelist sur les 3 valeurs
    // attendues (`ergo` / `complet` / `diagnostic`) — toute autre valeur
    // tombe sur `''` pour éviter d'écrire de la donnée corrompue.
    const rawNature = String(updates.natureAccompagnement || '').trim().toLowerCase();
    const natureAccompagnement = ['ergo', 'complet', 'diagnostic'].includes(rawNature)
      ? rawNature
      : '';
    const dossierUuid = clientLocalId || crypto.randomUUID();
    const createdDossier = await createRecord(TABLES.dossiers, {
      // `uuid_source` : si le client a fourni `clientLocalId`, on
      // l'utilise tel quel (clé d'idempotence). Sinon fallback sur
      // un UUID random (ex. dossiers créés via une UI tierce).
      uuid_source: dossierUuid,
      patient_id: syntheticBeneficiaryId(created.id),
      beneficiaires_id: Number(created.id),
      ergo_id: assignedErgoLabel,
      status: 'À visiter',
      // Type d'accompagnement saisi à la création (peut rester vide
      // pour les ergos qui ne le décident qu'à la première visite).
      ...(natureAccompagnement ? { nature_accompagnement: natureAccompagnement } : {}),
      created_at: new Date().toISOString(),
    });
    res.status(201).json({
      success: true,
      error: null,
      data: {
        id: syntheticBeneficiaryId(created.id),
        dossierId: dossierUuid,
      },
    });
  } catch (error) {
    next(error);
  }
});

app.patch('/api/beneficiaires/:patientId', requireAuth, async (req, res, next) => {
  try {
    const patientId = req.params.patientId;
    const updates = req.body || {};
    const syntheticId = parseSyntheticBeneficiaryId(patientId);
    const [beneficiaires, references, dossiers] = await Promise.all([
      queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
      loadBeneficiaryReferenceSets(),
      queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
    ]);

    const beneficiaryRecord = syntheticId != null
      ? findByRecordId(beneficiaires, syntheticId)
      : resolveBeneficiaryRecord({
          beneficiaires,
          dossiers,
          appBeneficiaryId: patientId,
        });
    if (!beneficiaryRecord) {
      throw new Error(`Bénéficiaire ${patientId} introuvable`);
    }

    const dossierRecord = selectDossierByField(dossiers, 'beneficiaires_id', beneficiaryRecord.id);
    if (dossierRecord && !canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce bénéficiaire' });
      return;
    }

    assertCollectionMutationAllowed({ kind: 'patient', payload: updates });
    await ensurePacseReference(updates, references);
    const storedOccupantsJson = field(beneficiaryRecord, 'occupants_json');
    const protectedUpdates = preserveLegacyOccupantGender(updates, storedOccupantsJson);
    const fields = mapBeneficiaryUpdatesToFields(protectedUpdates, references);
    const comparisonFields = (record) => {
      const source = unwrapRecordFields(record);
      const rawOccupants = source?.occupants_json;
      const usesScalarOccupants = rawOccupants == null || rawOccupants === ''
        || (typeof rawOccupants === 'string' && /^\[\s*\]$/.test(rawOccupants.trim()));
      if (!usesScalarOccupants) {
        // Compare against the normalized shape sent to clients while retaining
        // fields an older client does not know how to serialize.
        let entries;
        try { entries = JSON.parse(rawOccupants); } catch { return source; }
        if (!Array.isArray(entries) || entries.some(entry => !entry || typeof entry !== 'object')) return source;
        const normalized = JSON.parse(mapBeneficiaryUpdatesToFields({ occupants: entries }, references).occupants_json);
        // Once a list is stored, clients only ever receive that list: the
        // legacy second-occupant columns are invisible to them. A leftover
        // value there (e.g. an import that put a single woman's birth date
        // in Madame's column) can be neither confirmed nor cleared by any
        // client and blocked every later second-occupant entry. Compare
        // those columns as the list shows them; the stored row is untouched.
        const second = normalized[1];
        return { ...source,
          prenom_occupant_2: nullableString(second?.firstName ?? null),
          nom_occupant_2: nullableString(second?.lastName ?? null),
          date_naissance_madame: nullableString(second?.birthDate ?? null),
          occupants_json: JSON.stringify(entries.map((entry, index) => {
            const combined = { ...entry, ...normalized[index] };
            if (combined.fiscalRevenue == null) delete combined.fiscalRevenue;
            return combined;
          })) };
      }
      const mappedRecord = { fields: source };
      return {
        ...source,
        occupants_json: mapBeneficiaryUpdatesToFields({
          occupants: mapPatient(mappedRecord, patientId).occupants,
        }, references).occupants_json,
      };
    };
    if (!conditionalSyncEnabled) {
      // GET derives occupants from scalar columns until the first JSON write.
      // Compare that same representation, not a null storage implementation detail.
      if (recoverLegacySync(req, res, {
        ...beneficiaryRecord, fields: comparisonFields(beneficiaryRecord),
      }, fields,
        mapBeneficiaryBaselineToFields(preserveLegacyOccupantGender(
          updates.concurrency?.baseValues || {}, storedOccupantsJson, { strict: false }), references))) return;
      if (sendConflictIfStale(req, res, beneficiaryRecord)) return;
    }

    // Some app fields have no column of their own: the income category is
    // derived server-side from the ANAH scales, and an unmatched list label is
    // a no-op by design. A change made only of such fields maps to an empty
    // patch; the guarded writer rejects that as SYNC_MUTATION_INVALID forever,
    // blocking the device's queue. Nothing to store: confirm like the dossier
    // route does, and let the next pull bring the server value back.
    if (Object.keys(fields).length === 0) {
      console.warn('[patient] mise à jour sans colonne à écrire, acquittée sans écriture', {
        patientId, keys: Object.keys(updates).filter((key) => key !== 'concurrency' && key !== 'expectedUpdatedAt'),
      });
    } else if (conditionalSyncEnabled) {
      if (await applyConditionalSync(req, res, {
        tableId: TABLES.beneficiaires, record: beneficiaryRecord, fields,
        mapBaseline: (base) => mapBeneficiaryBaselineToFields(
          preserveLegacyOccupantGender(base, storedOccupantsJson, { strict: false }), references),
        normalizeObserved: comparisonFields,
      })) return;
    } else {
      await updateRecord(TABLES.beneficiaires, beneficiaryRecord.id, fields);
    }
    const refreshedDossier = dossierRecord
      ? await getDossierByIdForApp(field(dossierRecord, 'uuid_source'), req.appUser)
      : null;
    if (refreshedDossier?.patient) {
      await mobileSyncStore.syncNotePagesBeneficiaryMetadata(patientId, {
        patientFirstName: refreshedDossier.patient.firstName,
        patientLastName: refreshedDossier.patient.lastName,
        patientDisplayName: [refreshedDossier.patient.firstName, refreshedDossier.patient.lastName].filter(Boolean).join(' ').trim(),
        dossierLabel: refreshedDossier.label || [refreshedDossier.patient.firstName, refreshedDossier.patient.lastName].filter(Boolean).join(' ').trim(),
        dossierId: refreshedDossier.id,
      });

      // Resync des champs dénormalisés (`beneficiaire_prenom`,
      // `beneficiaire_nom`, `beneficiaire_nom_complet`, `dossier_libelle`)
      // dans les 4 tables `mobile_*` qui les snapshot à l'écriture
      // (mobile_documents, mobile_document_chunks, mobile_note_pages,
      // mobile_visit_recommendations). Sans ce hook, un renommage de
      // bénéficiaire laissait des libellés legacy stale dans NocoDB
      // (cf. checkup 2026-04-29 : « Paul SAKA » devenu Paul DENA, etc.).
      //
      // Idempotent — ne PATCHe que les lignes effectivement stale.
      // Best-effort : un échec ici ne fait pas échouer le PATCH du
      // bénéficiaire (qui a déjà réussi).
      try {
        const stats = await resyncBeneficiaireDenormalizedNames({
          beneficiaireUuid: patientId,
          prenom: refreshedDossier.patient.firstName,
          nom: refreshedDossier.patient.lastName,
          dossierLabel:
            refreshedDossier.label ||
            [refreshedDossier.patient.firstName, refreshedDossier.patient.lastName]
              .filter(Boolean)
              .join(' ')
              .trim(),
          apiUrl: process.env.NOCODB_API_URL?.replace(/\/$/, ''),
          baseId: process.env.NOCODB_BASE_ID,
          token: process.env.NOCODB_API_TOKEN,
        });
        if (stats.total > 0) {
          console.log(
            `[resync-legacy-names] beneficiaire ${patientId} : ${stats.total} ligne(s) re-synchronisée(s)`,
          );
        }
      } catch (resyncErr) {
        console.warn(
          `[resync-legacy-names] échec pour ${patientId} :`,
          resyncErr?.message || resyncErr,
        );
      }
    }
    // Fix 2026-05-13 : on renvoie le nouvel `updatedAt` du bénéficiaire
    // pour que le client puisse mettre à jour son `remote_updated_at`
    // local. Sans ça, le client garde l'ancien timestamp jusqu'au
    // prochain pull → toute édition consécutive (avant pull) tombe sur
    // un 409 et passe en force-local (bruyant mais fonctionnel).
    const confirmedRows = await queryAll(TABLES.beneficiaires, {
      fields: FIELD_SETS.beneficiaires,
      where: `(Id,eq,${Number(beneficiaryRecord.id)})`,
    });
    const confirmed = confirmedRows.find((row) => String(row.id) === String(beneficiaryRecord.id));
    const updatedAt = confirmed ? getRecordUpdatedAt(confirmed) : null;
    if (!updatedAt || !Number.isFinite(Date.parse(updatedAt))) {
      throw new SyncMutationError(503, 'SYNC_WRITE_UNCONFIRMED');
    }
    res.json({ success: true, error: null, data: { updatedAt } });
  } catch (error) {
    next(error);
  }
});

registerContextRoutes(app, { requireAuth, enabled: conditionalSyncEnabled,
  preferLocal: true,
  creationReady: conditionalCreatesReady,
  tableId: TABLES.contexteDeVie, writer: conditionalWriter, createRecord, queryAll,
  ensureDossierRecord, canAccessDossierRecord, field, archive: syncArchive });

if (conditionalWriter) {
  registerSyncArchiveRoutes(app, {
    requireAdmin,
    archive: syncArchive,
    restore: createSyncArchiveRestorer({
      archive: syncArchive,
      readRecord: guardedMutationOptions.readRecord,
      writer: conditionalWriter,
      contextTableId: TABLES.contexteDeVie,
      allowedTableIds: conditionalTables,
    }),
    tableLabels: {
      [TABLES.beneficiaires]: 'Bénéficiaire', [TABLES.logements]: 'Logement',
      [TABLES.dossiers]: 'Dossier', [TABLES.contexteDeVie]: 'Contexte de vie',
      [TABLES.mesuresAnthropometriques]: 'Mesures', [TABLES.observations]: 'Observations',
      [TABLES.diagnosticSanitaires]: 'Salles de bain et WC',
    },
    describeBeneficiaries: async (ids) => {
      const safe = ids.map((id) => String(id).replace(/[^\w:.-]/g, '')).filter(Boolean).slice(0, 100);
      if (!safe.length) return {};
      const rows = await queryAll(TABLES.beneficiaires, { fields: ['uuid_source', 'prenom', 'nom'],
        where: safe.map((id) => `(uuid_source,eq,${id})`).join('~or') });
      return Object.fromEntries(rows.map((row) => [field(row, 'uuid_source'),
        [field(row, 'prenom'), field(row, 'nom')].filter(Boolean).join(' ').trim() || null]));
    },
  });
}

app.patch('/api/dossiers/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const updates = req.body || {};
    if (conditionalSyncEnabled && (updates.medicalContext || updates.autonomy)) {
      throw new SyncMutationError(428, 'CONTEXT_DEDICATED_ROUTE_REQUIRED');
    }
    const dossierRecord = await ensureDossierRecord(req.params.dossierId);
    if (!canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    if ((updates.medicalContext || updates.autonomy)
        && sendConflictIfStale(req, res, dossierRecord)) return;

    const dossierUuid = field(dossierRecord, 'uuid_source');
    const beneficiaryUuid = field(dossierRecord, 'patient_id');

    const mapDossierFields = async (updates) => sanitizeUndefined({
      compte_anah: updates.compteAnah,
      nature_accompagnement: updates.natureAccompagnement,
      envoi_rapport: updates.envoiRapport,
      personnes_presentes_visite: updates.personnesPresentesVisite,
      beneficiaire_prepare: Object.prototype.hasOwnProperty.call(updates, 'beneficiaryPrepared')
        ? Boolean(updates.beneficiaryPrepared)
        : undefined,
      status: Object.prototype.hasOwnProperty.call(updates, 'status')
        ? toDatabaseDossierStatus(updates.status)
        : undefined,
      visit_date: nullableString(updates.visitDate),
      ergo_id: Object.prototype.hasOwnProperty.call(updates, 'ergoId')
        ? nullableString(await resolveRequestedErgoLabel(req.appUser, updates.ergoId))
        : undefined,
    });
    const fields = await mapDossierFields(updates);
    if (!conditionalSyncEnabled && !updates.medicalContext && !updates.autonomy) {
      if (recoverLegacySync(req, res, dossierRecord, fields,
        await mapDossierFields(updates.concurrency?.baseValues || {}))) return;
      if (sendConflictIfStale(req, res, dossierRecord)) return;
    }

    if (Object.keys(fields).length > 0) {
      if (conditionalSyncEnabled) {
        if (await applyConditionalSync(req, res, {
          tableId: TABLES.dossiers, record: dossierRecord, fields,
          mapBaseline: mapDossierFields,
        })) return;
      } else {
        await updateRecord(TABLES.dossiers, dossierRecord.id, fields);
      }
    }

    if (updates.medicalContext || updates.autonomy) {
      await upsertContexte(dossierUuid, beneficiaryUuid, updates.medicalContext, updates.autonomy, {
        dossierRecord,
        beneficiaryRecordId: field(dossierRecord, 'beneficiaires_id'),
      });
    }

    // Fix 2026-05-13 : on renvoie le nouvel `updatedAt` du dossier
    // (idem PATCH /api/beneficiaires/:id). Sans ça, le client garde
    // l'ancien timestamp jusqu'au prochain pull → toute édition
    // consécutive (avant pull) tombe sur un 409. On refetch le record
    // pour obtenir le `UpdatedAt` actuel après nos écritures.
    let refreshedUpdatedAt = null;
    try {
      const refreshedDossierRecord = await ensureDossierRecord(req.params.dossierId);
      refreshedUpdatedAt = getRecordUpdatedAt(refreshedDossierRecord);
    } catch (_) {
      // Best-effort : si le refetch échoue, on renvoie null — le client
      // gardera l'ancien `remote_updated_at` jusqu'au prochain pull.
    }

    if (!refreshedUpdatedAt) throw new SyncMutationError(503, 'SYNC_WRITE_UNCONFIRMED');
    res.json({ success: true, error: null,
      data: { id: dossierUuid, updatedAt: refreshedUpdatedAt } });
  } catch (error) {
    next(error);
  }
});

app.patch('/api/logements/by-beneficiary/:beneficiaryId', requireAuth, async (req, res, next) => {
  try {
    const beneficiaryId = req.params.beneficiaryId;
    const updates = req.body || {};
    if (updates.concurrency?.housingPolicy === 'housing-visit-v1' && !conditionalSyncEnabled) {
      return res.status(503).json({ success: false, error: 'SYNC_CONDITIONAL_REQUIRED' });
    }
    const syntheticId = parseSyntheticBeneficiaryId(beneficiaryId);
    const [beneficiaires, logements, typeLogements, porteGarageRefs, portailRefs, dossiers] = await Promise.all([
      queryAll(TABLES.beneficiaires, { fields: FIELD_SETS.beneficiaires }),
      queryAll(TABLES.logements, { fields: FIELD_SETS.logements }),
      queryAll(TABLES.typeDeLogement, { fields: FIELD_SETS.referencesLibelle }),
      queryAll(TABLES.porteDeGarage, { fields: FIELD_SETS.referencesLibelle }),
      queryAll(TABLES.portail, { fields: FIELD_SETS.referencesLibelle }),
      queryAll(TABLES.dossiers, { fields: FIELD_SETS.dossiers }),
    ]);

    const beneficiaryRecord = syntheticId != null
      ? findByRecordId(beneficiaires, syntheticId)
      : resolveBeneficiaryRecord({
          beneficiaires,
          dossiers,
          logements,
          appBeneficiaryId: beneficiaryId,
        });
    if (!beneficiaryRecord) {
      throw new Error(`Bénéficiaire ${beneficiaryId} introuvable pour le logement`);
    }

    const dossierRecord = selectDossierByField(dossiers, 'beneficiaires_id', beneficiaryRecord.id);
    if (dossierRecord && !canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce logement' });
      return;
    }
    assertCollectionMutationAllowed({ kind: 'housing', payload: updates });


    const existingHousing = latestRecord(
      logements.filter((record) => field(record, 'beneficiaire_id') === beneficiaryId || String(field(record, 'beneficiaires_id')) === String(beneficiaryRecord.id))
    );
    const guard = updates.concurrency;
    const guardedCreation = guard?.version === 1 && guard.createIfAbsent === true
      && /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(guard.writeId ?? '');
    if (guard?.createIfAbsent === true && !guardedCreation) {
      throw new SyncMutationError(428, 'SYNC_CREATION_BASELINE_REQUIRED');
    }
    const creationId = guardedCreation ? guard.writeId : crypto.randomUUID();
    const mapHousingFields = (updates) => {
    const typeLogement = findByLabel(typeLogements, updates.typology);
    const porteGarage = findByLabel(porteGarageRefs, updates.motorisationPorteGarage);
    const portail = findByLabel(portailRefs, updates.motorisationPortail);
    const relationId = (key, value, match) => {
      if (!Object.prototype.hasOwnProperty.call(updates, key)) return undefined;
      if (value == null || String(value).trim() === '') return null;
      if (match) return Number(match.id);
      throw new SyncMutationError(422, 'SYNC_RELATION_UNRESOLVED', null, {
        relationField: key,
      });
    };

    return sanitizeUndefined({
      uuid_source: existingHousing ? undefined : creationId,
      beneficiaire_id: beneficiaryId,
      beneficiaires_id: Number(beneficiaryRecord.id),
      annee_construction: nullableString(updates.yearConstruction),
      annee_habitation: nullableString(updates.yearHabitation),
      surface_habitable: nullableString(updates.surface),
      nombre_niveaux: updates.levels,
      sous_sol: boolText(updates.basement),
      description_sous_sol: nullableString(updates.basementDesc),
      rdc: boolText(updates.rdc),
      description_rdc: nullableString(updates.rdcDesc),
      etage: boolText(updates.floor),
      second_etage: boolText(updates.secondFloor),
      third_etage: boolText(updates.thirdFloor),
      description_etage: nullableString(updates.floorDesc),
      garage: boolText(updates.garage),
      veranda: boolText(updates.veranda),
      balcon: boolText(updates.balcon),
      terrasse: boolText(updates.terrasse),
      jardin: boolText(updates.jardin),
      chauffage: boolText(updates.heatingMain),
      radiateurs_electrique: boolText(updates.heatingDetails?.electric),
      chaudiere_gaz: boolText(updates.heatingDetails?.gas),
      chaudiere_fioul: boolText(updates.heatingDetails?.oil),
      pompe_a_chaleur: boolText(updates.heatingDetails?.heatPump),
      chaudiere_collective: boolText(updates.heatingDetails?.collective),
      cheminee_pole_bois: boolText(updates.heatingDetails?.wood),
      poele_granules: boolText(updates.heatingDetails?.pellet),
      autre_chauffage: boolText(updates.heatingDetails?.other),
      volets_roulants_manuels_localisation: nullableString(updates.voletsRoulantsManuelsLocalisation),
      volets_roulants_manuels_entier: boolText(updates.voletsRoulantsManuelsEntier),
      volets_roulants_electriques_localisation: nullableString(updates.voletsRoulantsElectriquesLocalisation),
      volets_roulants_electriques_entier: boolText(updates.voletsRoulantsElectriquesEntier),
      volets_persiennes_localisation: nullableString(updates.voletsPersiennesLocalisation),
      volets_persiennes_entier: boolText(updates.voletsPersiennesEntier),
      cheminement_escalier_exterieur: boolText(updates.cheminementEscalierExterieur),
      cheminement_escalier_interieur: boolText(updates.cheminementEscalierInterieur),
      cheminement_pente_douce: boolText(updates.cheminementPenteDouce),
      cheminement_plat: boolText(updates.cheminementPlat),
      cheminement_quelques_marches: boolText(updates.cheminementQuelquesMarches),
      cheminement_par_arriere: boolText(updates.cheminementParArriere),
      cheminement_seuil_porte: boolText(updates.cheminementSeuilPorte),
      difficultes_circulation_interieure: boolText(updates.difficultesCirculationInterieure),
      acces_facile_rue: boolTextOrNull(updates.easyAccess),
      commentaire: nullableString(updates.comments),
      observation_accessibilite: nullableString(updates.accessObservation),
      // Pièces par niveau — fix 2026-05-07 : avant ce mapping, les
      // *_rooms_json étaient ignorés silencieusement par le PATCH →
      // les pièces saisies en RDC/Sous-sol/Étage n'étaient jamais
      // sauvegardées en NocoDB → perdues au prochain wipe SQLite ou
      // nouveau device. Symptôme reporté : « les pièces que j'ai
      // indiqué dans niveaux ne se sont pas save alors que j'avais
      // salle de bain et wc dans rdc ».
      //
      // Désormais, le client envoie un objet `roomsBreakdown` (5 niveaux
      // possibles : basement, rdc, floor, secondFloor, thirdFloor) qu'on
      // sérialise en JSON pour le stocker dans la colonne LongText
      // `rooms_breakdown_json` côté NocoDB.
      //
      // Si la colonne `rooms_breakdown_json` n'existe pas encore dans
      // NocoDB, l'écriture retournera une erreur 422 — `sanitizeUndefined`
      // ne strippe pas les `undefined`, mais ici on a une string. NocoDB
      // dropper silencieusement les colonnes inconnues côté update donc
      // c'est safe.
      rooms_breakdown_json:
          updates.roomsBreakdown && typeof updates.roomsBreakdown === 'object'
              ? JSON.stringify(updates.roomsBreakdown)
              : undefined,
      type_de_logement_id: relationId('typology', updates.typology, typeLogement),
      porte_de_garage_id: relationId('motorisationPorteGarage',
        updates.motorisationPorteGarage, porteGarage),
      portail_id1: relationId('motorisationPortail', updates.motorisationPortail, portail),
    });
    };
    const fields = mapHousingFields(updates);

    const readConfirmedHousing = async (recordId) => {
      const refreshedLogements = await queryAll(TABLES.logements, { fields: FIELD_SETS.logements });
      const refreshed = refreshedLogements.find((record) => String(record.id) === String(recordId));
      const updatedAt = refreshed ? getRecordUpdatedAt(refreshed) : null;
      if (!refreshed || !updatedAt || !Number.isFinite(Date.parse(updatedAt))) {
        throw new SyncMutationError(503, 'SYNC_WRITE_UNCONFIRMED');
      }
      return { record: refreshed, updatedAt };
    };

    if (existingHousing && guard?.createIfAbsent === true) {
      const observed = unwrapRecordFields(existingHousing);
      const desired = Object.entries(fields).filter(([, value]) => value !== undefined);
      const sameContents = desired.every(([key, value]) =>
        Object.hasOwn(observed, key) && mappedDatabaseValueEquals(key, observed[key], value));
      const sameWrite = field(existingHousing, 'uuid_source') === guard.writeId;
      if (!sameContents) {
        res.status(409).json({ conflict: true,
          error: sameWrite ? 'SYNC_WRITE_ID_MISMATCH' : 'SYNC_CREATE_CONFLICT',
          remoteUpdatedAt: getRecordUpdatedAt(existingHousing),
          remoteData: observed });
        return;
      }
      const confirmed = await readConfirmedHousing(existingHousing.id);
      res.json({ success: true, error: null, data: {
        id: field(confirmed.record, 'uuid_source') || `nocodb-housing-${existingHousing.id}`,
        updatedAt: confirmed.updatedAt,
      } });
      return;
    }

    if (existingHousing) {
      if (conditionalSyncEnabled) {
        if (await applyConditionalSync(req, res, {
          tableId: TABLES.logements, record: existingHousing, fields,
          mapBaseline: mapHousingFields,
          // A known nullable baseline already merges normally. Do not infer
          // that a later clear is an old default when the legacy reference
          // was projected to false; the timestamp-bound repair handles it.
          canPromoteDefault: (key, observed) => key !== 'acces_facile_rue' || sameHousingSourceVersion(
            updates.concurrency?.expectedUpdatedAt, getRecordUpdatedAt({fields:observed})),
          normalizeBaseline: (baseline, observed) => normalizeHousingAccessBaseline({
            baseline, observed, desiredAccess:fields.acces_facile_rue,
            expectedUpdatedAt: updates.concurrency?.expectedUpdatedAt,
            observedUpdatedAt: getRecordUpdatedAt({fields:observed}),
          }),
        })) return;
      } else {
        if (recoverLegacySync(req, res, existingHousing, fields,
          mapHousingFields(updates.concurrency?.baseValues || {}))) return;
        if (sendConflictIfStale(req, res, existingHousing)) return;
        await updateRecord(TABLES.logements, existingHousing.id, fields);
      }
      // Fix 2026-05-13 : on renvoie le nouvel `updatedAt` du logement
      // pour que le client puisse mettre à jour son `remote_updated_at`
      // local. Sans ça, le 2e save consécutif envoie l'ancien
      // `expectedUpdatedAt` → 409 conflit garanti → retry force-local
      // bruyant. Cf. fix identique sur PATCH /api/beneficiaires/:id.
      const confirmed = await readConfirmedHousing(existingHousing.id);
      res.json({
        success: true,
        error: null,
        data: {
          id: field(existingHousing, 'uuid_source') || `nocodb-housing-${existingHousing.id}`,
          updatedAt: confirmed.updatedAt,
        },
      });
      return;
    }

    await serializeHousingMutation(String(beneficiaryRecord.id), async () => {
      const currentRows = await queryAll(TABLES.logements, { fields: FIELD_SETS.logements });
      const current = latestRecord(currentRows.filter((record) =>
        field(record, 'beneficiaire_id') === beneficiaryId
        || String(field(record, 'beneficiaires_id')) === String(beneficiaryRecord.id)));
      if (current) {
        const observed = unwrapRecordFields(current);
        const desired = Object.entries(fields).filter(([, value]) => value !== undefined);
        const sameContents = desired.every(([key, value]) =>
          Object.hasOwn(observed, key) && mappedDatabaseValueEquals(key, observed[key], value));
        if (!sameContents) {
          res.status(409).json({ conflict: true, error: 'SYNC_CREATE_CONFLICT',
            remoteUpdatedAt: getRecordUpdatedAt(current), remoteData: observed });
          return;
        }
        const confirmed = await readConfirmedHousing(current.id);
        res.json({ success: true, error: null, data: {
          id: field(confirmed.record, 'uuid_source') || `nocodb-housing-${current.id}`,
          updatedAt: confirmed.updatedAt,
        } });
        return;
      }
      if (conditionalSyncEnabled && !conditionalCreatesReady) {
        throw new SyncMutationError(503, 'SYNC_HOUSING_CREATION_NOT_PREPARED');
      }
      if (conditionalSyncEnabled && !guardedCreation) {
        throw new SyncMutationError(428, 'SYNC_CREATION_BASELINE_REQUIRED');
      }
      const created = await createRecord(TABLES.logements, {
        ...fields,
        ...(conditionalSyncEnabled ? { [SYNC_REVISION_FIELD]: guard.writeId } : {}),
      });
      const confirmed = await readConfirmedHousing(created.id);
      res.json({ success: true, error: null, data: {
        id: field(confirmed.record, 'uuid_source') || `nocodb-housing-${created.id}`,
        updatedAt: confirmed.updatedAt,
      } });
    });
  } catch (error) {
    next(error);
  }
});

const canonicalPatientIdForDocumentAccess = (access) => (
  syntheticBeneficiaryId(access.beneficiaryRecord.id)
);

const scopeDocumentForRequestedPatient = (document, requestedPatientId) => ({
  ...document,
  // The native cache uses this value as a global SQLite primary key. Scope it
  // to the requested beneficiary so legacy Airtable/canonical aliases cannot
  // move the same row between two local workspaces during background refresh.
  id: `${requestedPatientId}::${document.id}`,
  sourceDocumentId: document.id,
});

const listDocumentsForBeneficiary = async ({ requestedPatientId, access, dossierId }) => {
  const canonicalPatientId = canonicalPatientIdForDocumentAccess(access);
  const patientIds = [...new Set([
    canonicalPatientId,
    requestedPatientId,
    field(access.dossierRecord, 'patient_id'),
    field(access.dossierRecord, 'uuid_source'),
  ].map((value) => stringValue(value).trim()).filter(Boolean))];
  const documentLists = await Promise.all(patientIds.map((patientId) => (
    mobileSyncStore.listDocumentsByPatient(patientId, {
      dossierId: dossierId || undefined,
    })
  )));

  // Historical documents can use an Airtable/dossier alias. Keep reading both
  // identifiers while all new writes use the canonical beneficiary identifier.
  return [...new Map(
    documentLists.flat().map((document) => [String(document.id), document]),
  ).values()];
};

app.get('/api/documents/:patientId', requireAuth, async (req, res, next) => {
  try {
    const access = await resolveBeneficiaryAccess(req.appUser, req.params.patientId);
    const dossierId = stringValue(req.query?.dossierId).trim();
    const documents = await listDocumentsForBeneficiary({
      requestedPatientId: req.params.patientId,
      access,
      dossierId,
    });
    const canonicalPatientId = canonicalPatientIdForDocumentAccess(access);
    const documentContext = buildBeneficiaryDocumentContext({
      beneficiaryRecord: access.beneficiaryRecord,
      dossierRecord: access.dossierRecord,
      patientId: canonicalPatientId,
    });

    res.json({
      success: true,
      error: null,
      data: {
        documents: (await visitPhotoOrderStore.apply(canonicalPatientId, documents)).map((document) => ({
          ...documentContext,
          ...scopeDocumentForRequestedPatient(document, req.params.patientId),
        })),
      },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/visit-photo-order/:patientId', requireAuth, async (req, res, next) => {
  try {
    const access = await resolveBeneficiaryAccess(req.appUser, req.params.patientId);
    const patientId = canonicalPatientIdForDocumentAccess(access);
    const order = await visitPhotoOrderStore.save(patientId, req.body || {});
    res.json({ success: true, error: null, data: { order } });
  } catch (error) { next(error); }
});

// Sélecteur « Depuis le Drive » : photos du dossier « 4 - Photos » du client.
let drivePhotoPicker;
const getDrivePhotoPicker = () => {
  if (!drivePhotoPicker) {
    const deps = getDefaultDriveDeps();
    drivePhotoPicker = createDrivePhotoPicker({
      drive: deps?.drive || null,
      resolveFolders: deps?.resolveFolders || null,
      resizeToJpeg: sharpResizeToJpeg,
    });
  }
  return drivePhotoPicker;
};

const driveDossierIdForAccess = (access) => stringValue(field(access.dossierRecord, 'uuid_source')).trim();

const sendDrivePickerError = (res, error, next) => {
  if (error?.pickerError) {
    res.status(error.status).json({ success: false, error: error.message, data: null });
    return;
  }
  next(error);
};

app.get('/api/drive-photos/:patientId', requireAuth, async (req, res, next) => {
  try {
    const access = await resolveBeneficiaryAccess(req.appUser, req.params.patientId);
    const listing = await getDrivePhotoPicker().listPhotos(driveDossierIdForAccess(access));
    res.json({ success: true, error: null, data: listing });
  } catch (error) { sendDrivePickerError(res, error, next); }
});

app.get('/api/drive-photos/:patientId/:fileId/thumbnail', requireAuth, async (req, res, next) => {
  try {
    const access = await resolveBeneficiaryAccess(req.appUser, req.params.patientId);
    const thumb = await getDrivePhotoPicker().getThumbnail(
      driveDossierIdForAccess(access), req.params.fileId, { size: req.query?.size },
    );
    res.set('Content-Type', thumb.mimeType);
    res.set('Cache-Control', 'private, max-age=3600');
    res.send(thumb.buffer);
  } catch (error) { sendDrivePickerError(res, error, next); }
});

app.get('/api/drive-photos/:patientId/:fileId/content', requireAuth, async (req, res, next) => {
  try {
    const access = await resolveBeneficiaryAccess(req.appUser, req.params.patientId);
    const photo = await getDrivePhotoPicker().getPhotoForImport(driveDossierIdForAccess(access), req.params.fileId);
    res.set('Content-Type', photo.mimeType);
    res.set('Cache-Control', 'private, no-store');
    res.set('X-Drive-File-Name', encodeURIComponent(photo.fileName));
    res.set('X-Drive-Source-Tag', photo.tag);
    res.send(photo.buffer);
  } catch (error) { sendDrivePickerError(res, error, next); }
});

app.post(
  '/api/documents/upload',
  requireAuth,
  express.raw({ type: () => true, limit: '30mb' }),
  async (req, res, next) => {
    try {
      const patientId = stringValue(req.query?.patientId).trim();
      const documentLocalId = stringValue(req.query?.documentLocalId).trim();
      const title = stringValue(req.query?.title).trim() || 'Document';
      const requestedFileName = stringValue(req.query?.fileName).trim();
      const requestedDossierId = stringValue(req.query?.dossierId).trim();
      if (!patientId) throw httpError(400, 'patientId manquant');
      const access = await resolveBeneficiaryAccess(req.appUser, patientId);
      assertMandateImportIdentity(
        req.appUser, documentLocalId, requestedDossierId,
        field(access.dossierRecord, 'uuid_source'),
      );
      const tags = safeParseJsonArray(req.query?.tagsJson).map((tag) => String(tag).trim()).filter(Boolean);
      const mimeType = stringValue(req.get('content-type')).trim() || 'application/octet-stream';
      const bodyBuffer = Buffer.isBuffer(req.body) ? req.body : Buffer.alloc(0);

      if (!patientId) {
        throw httpError(400, 'patientId manquant');
      }

      if (bodyBuffer.length === 0) {
        throw httpError(400, 'Fichier manquant');
      }

      // Garde-fou anti-corruption : refuser les images tronquées avant
      // de les stocker sur NocoDB. cf. validateImageBufferIsComplete.
      const corruptionReason = validateImageBufferIsComplete(bodyBuffer, mimeType);
      if (corruptionReason) {
        // ignore: avoid_print
        console.warn(
          `[upload] refus fichier corrompu patient=${patientId} `
          + `documentLocalId=${documentLocalId} fileName=${requestedFileName} `
          + `size=${bodyBuffer.length} reason=${corruptionReason}`,
        );
        throw httpError(
          422,
          `Fichier image corrompu / incomplet (${corruptionReason}). `
          + `Veuillez réessayer l'import depuis l'application.`,
        );
      }

      const canonicalPatientId = canonicalPatientIdForDocumentAccess(access);
      const documentContext = buildBeneficiaryDocumentContext({
        beneficiaryRecord: access.beneficiaryRecord,
        dossierRecord: access.dossierRecord,
        patientId: canonicalPatientId,
      });
      const document = await mobileSyncStore.upsertDocument({
        patientId: canonicalPatientId,
        dossierId: requestedDossierId || field(access.dossierRecord, 'uuid_source') || null,
        documentLocalId,
        title,
        fileName: requestedFileName || `${title}.bin`,
        mimeType,
        tags,
        contentBase64: bodyBuffer.toString('base64'),
        ...documentContext,
      });

      res.status(201).json({
        success: true,
        error: null,
        data: { document: mapStoredDocument(document) },
      });
    } catch (error) {
      next(error);
    }
  },
);

app.post('/api/documents', requireAuth, documentUpload.single('file'), async (req, res, next) => {
  try {
    const patientId = stringValue(req.body?.patientId).trim();
    const documentLocalId = stringValue(req.body?.documentLocalId).trim();
    const title = stringValue(req.body?.title).trim() || 'Document';
    const requestedFileName = stringValue(req.body?.fileName).trim();
    const requestedDossierId = stringValue(req.body?.dossierId).trim();
    if (!patientId) throw httpError(400, 'patientId manquant');
    const access = await resolveBeneficiaryAccess(req.appUser, patientId);
    assertMandateImportIdentity(
      req.appUser, documentLocalId, requestedDossierId,
      field(access.dossierRecord, 'uuid_source'),
    );

    // tags may arrive as JSON string (multipart) or array (JSON body)
    const rawTags = req.body?.tags;
    const parsedTags = typeof rawTags === 'string' ? (() => { try { const p = JSON.parse(rawTags); return Array.isArray(p) ? p : [rawTags]; } catch { return [rawTags]; } })() : rawTags;
    const tags = asArray(parsedTags).map((tag) => String(tag).trim()).filter(Boolean);

    if (!patientId) {
      throw httpError(400, 'patientId manquant');
    }

    // Multipart file upload: convert buffer to base64 for downstream compatibility
    let contentBase64 = req.body?.contentBase64;
    if (!contentBase64 && req.file?.buffer) {
      contentBase64 = req.file.buffer.toString('base64');
    }

    // Garde-fou anti-corruption (cf. /api/documents/upload). Vérifie
    // sur le buffer multer ou sur le base64 fourni inline.
    const validationBuffer = req.file?.buffer
      || (contentBase64 ? Buffer.from(contentBase64, 'base64') : null);
    const validationMime = stringValue(req.body?.mimeType).trim()
      || req.file?.mimetype
      || '';
    if (validationBuffer && validationBuffer.length > 0) {
      const corruptionReason = validateImageBufferIsComplete(
        validationBuffer,
        validationMime,
      );
      if (corruptionReason) {
        // ignore: avoid_print
        console.warn(
          `[upload-multipart] refus fichier corrompu patient=${patientId} `
          + `documentLocalId=${documentLocalId} fileName=${requestedFileName} `
          + `size=${validationBuffer.length} reason=${corruptionReason}`,
        );
        throw httpError(
          422,
          `Fichier image corrompu / incomplet (${corruptionReason}). `
          + `Veuillez réessayer l'import depuis l'application.`,
        );
      }
    }

    const canonicalPatientId = canonicalPatientIdForDocumentAccess(access);
    const documentContext = buildBeneficiaryDocumentContext({
      beneficiaryRecord: access.beneficiaryRecord,
      dossierRecord: access.dossierRecord,
      patientId: canonicalPatientId,
    });
    const document = await mobileSyncStore.upsertDocument({
      patientId: canonicalPatientId,
      dossierId: requestedDossierId || field(access.dossierRecord, 'uuid_source') || null,
      documentLocalId,
      title,
      fileName: requestedFileName || `${title}.bin`,
      mimeType: stringValue(req.body?.mimeType).trim() || req.file?.mimetype || 'application/octet-stream',
      tags,
      contentBase64,
      ...documentContext,
    });

    res.status(201).json({
      success: true,
      error: null,
      data: { document: mapStoredDocument(document) },
    });
  } catch (error) {
    next(error);
  }
});

// ---------------------------------------------------------------------------
// Chunked upload — contourne le timeout 10s de Vercel Hobby pour les gros
// fichiers (PDF rapport, photos haute définition…).
//
// Pourquoi : sur Hobby, une fonction Vercel a 10s pour répondre. Pour un
// fichier de 5MB qui doit être base64-encodé puis poussé via NocoDB MCP
// (api request + ingestion DB), on dépasse facilement → 504 Gateway
// Timeout → l'app web voit "CORS missing header" car Vercel ne passe pas
// par notre middleware en cas de timeout.
//
// Solution : le client splitte le fichier en chunks de ~1MB, chaque
// chunk fait son propre POST (< 2s), puis un dernier appel `finalize`
// reassemble côté serveur et insère en NocoDB.
//
// Demande utilisateur 2026-04-29 : « ajoute un mécanisme de chunked
// upload pour contourner les timeouts ».
// ---------------------------------------------------------------------------

/**
 * POST /api/documents/upload/chunk — uploade UN chunk d'un fichier.
 * Le client envoie multipart avec :
 *   - chunk      : binaire du chunk
 *   - uploadId   : ID unique de la session d'upload (généré client-side)
 *   - chunkIndex : 0..totalChunks-1
 *   - totalChunks: nombre total attendu
 *
 * Le chunk est stocké dans Vercel Blob sous `_chunks/<uploadId>/<idx>.bin`.
 * Réponse 202 + `{uploadId, received, total}` pour permettre au client
 * d'afficher la progression.
 */
app.post(
  '/api/documents/upload/chunk',
  requireAuth,
  documentUpload.single('chunk'),
  async (req, res, next) => {
    try {
      const uploadId = stringValue(req.body?.uploadId).trim();
      const chunkIndex = Number(req.body?.chunkIndex);
      const totalChunks = Number(req.body?.totalChunks);
      if (!uploadId) throw httpError(400, 'uploadId manquant');
      if (!Number.isInteger(chunkIndex) || chunkIndex < 0) {
        throw httpError(400, 'chunkIndex invalide');
      }
      if (!Number.isInteger(totalChunks) || totalChunks <= 0) {
        throw httpError(400, 'totalChunks invalide');
      }
      if (!req.file?.buffer || req.file.buffer.length === 0) {
        throw httpError(400, 'Chunk vide');
      }
      // Limite de taille par chunk pour rester < 10s côté Vercel — un
      // chunk > 4MB en upload peut prendre > 5s sur 4G médiocre + le
      // round-trip Vercel→Blob ajoute encore. On limite à 2MB pour
      // garder de la marge.
      if (req.file.buffer.length > 2 * 1024 * 1024) {
        throw httpError(
          413,
          'Chunk trop volumineux (max 2 MB) — réduire la taille de chunk côté client',
        );
      }
      await putChunk({
        uploadId,
        chunkIndex,
        buffer: req.file.buffer,
        ownerKey: uploadOwnerKeyForUser(req.appUser),
      });
      // On ne compte pas les chunks reçus en base — le client connaît
      // le total et envoie séquentiellement. Si tu veux supporter le
      // resume après crash, ajoute ici un appel `listChunks(uploadId)`
      // pour retourner `received: existingChunks.length`.
      res.status(202).json({
        success: true,
        error: null,
        data: { uploadId, chunkIndex, totalChunks },
      });
    } catch (error) {
      next(error);
    }
  },
);

/**
 * POST /api/documents/upload/finalize — assemble les chunks d'un upload
 * en un fichier complet et le persiste comme un document normal
 * (équivalent du POST /api/documents classique mais avec le contenu
 * pris depuis Blob plutôt que multipart). Body JSON :
 *   - uploadId
 *   - patientId, dossierId, documentLocalId, title, fileName,
 *     mimeType, tags  (mêmes champs que /api/documents)
 *
 * Cleanup : les chunks sont supprimés de Blob APRÈS l'insertion
 * NocoDB réussie. En cas d'erreur, ils restent (purge cron).
 */
app.post(
  '/api/documents/upload/finalize',
  requireAuth,
  async (req, res, next) => {
    try {
      const uploadId = stringValue(req.body?.uploadId).trim();
      const patientId = stringValue(req.body?.patientId).trim();
      const documentLocalId = stringValue(req.body?.documentLocalId).trim();
      const title = stringValue(req.body?.title).trim() || 'Document';
      const requestedFileName = stringValue(req.body?.fileName).trim();
      const requestedDossierId = stringValue(req.body?.dossierId).trim();
      if (!patientId) throw httpError(400, 'patientId manquant');
      const access = await resolveBeneficiaryAccess(req.appUser, patientId);
      assertMandateImportIdentity(
        req.appUser, documentLocalId, requestedDossierId,
        field(access.dossierRecord, 'uuid_source'),
      );
      const rawTags = req.body?.tags;
      const parsedTags = typeof rawTags === 'string'
        ? (() => {
            try {
              const p = JSON.parse(rawTags);
              return Array.isArray(p) ? p : [rawTags];
            } catch {
              return [rawTags];
            }
          })()
        : rawTags;
      const tags = asArray(parsedTags).map((t) => String(t).trim()).filter(Boolean);

      if (!uploadId) throw httpError(400, 'uploadId manquant');
      if (!patientId) throw httpError(400, 'patientId manquant');

      // Reassemble — fail-fast si chunks manquants ou non contigus.
      const uploadOwnerKey = uploadOwnerKeyForUser(req.appUser);
      const buffer = await reassembleChunks(uploadId, uploadOwnerKey);

      // Garde-fou anti-corruption : si l'image réassemblée est tronquée
      // (chunk manquant en fin → IEND/EOI absent), on refuse plutôt que
      // de la stocker. Le client recevra un 422 + pourra retenter.
      const finalizeMime = stringValue(req.body?.mimeType).trim()
        || 'application/octet-stream';
      const finalizeCorruptionReason = validateImageBufferIsComplete(
        buffer,
        finalizeMime,
      );
      if (finalizeCorruptionReason) {
        // ignore: avoid_print
        console.warn(
          `[finalize] refus fichier corrompu uploadId=${uploadId} `
          + `patient=${patientId} documentLocalId=${documentLocalId} `
          + `fileName=${requestedFileName} size=${buffer.length} `
          + `reason=${finalizeCorruptionReason}`,
        );
        // Cleanup tout de suite — pas la peine de garder les chunks
        // d'un upload qu'on refuse. Le client va retenter avec un
        // nouvel uploadId.
        await deleteChunks(uploadId, uploadOwnerKey);
        throw httpError(
          422,
          `Fichier image corrompu / incomplet `
          + `(${finalizeCorruptionReason}). Veuillez réessayer l'import.`,
        );
      }

      const contentBase64 = buffer.toString('base64');

      const documentContext = buildBeneficiaryDocumentContext({
        beneficiaryRecord: access.beneficiaryRecord,
        dossierRecord: access.dossierRecord,
        patientId,
      });
      const document = await mobileSyncStore.upsertDocument({
        patientId,
        dossierId:
            requestedDossierId
            || field(access.dossierRecord, 'uuid_source')
            || null,
        documentLocalId,
        title,
        fileName: requestedFileName || `${title}.bin`,
        mimeType: stringValue(req.body?.mimeType).trim()
            || 'application/octet-stream',
        tags,
        contentBase64,
        ...documentContext,
      });

      // Cleanup. Best-effort — un chunk orphelin n'est pas critique.
      await deleteChunks(uploadId, uploadOwnerKey);

      res.status(201).json({
        success: true,
        error: null,
        data: { document: mapStoredDocument(document) },
      });
    } catch (error) {
      next(error);
    }
  },
);

/**
 * GET /api/documents/upload/:uploadId/status — utilisé par le client
 * pour reprendre un upload après un crash (liste les chunks déjà reçus).
 */
app.get(
  '/api/documents/upload/:uploadId/status',
  requireAuth,
  async (req, res, next) => {
    try {
      const uploadId = stringValue(req.params.uploadId).trim();
      if (!uploadId) throw httpError(400, 'uploadId manquant');
      const chunks = await listChunks(uploadId, uploadOwnerKeyForUser(req.appUser));
      res.json({
        success: true,
        error: null,
        data: {
          uploadId,
          receivedChunks: chunks.map((c) => c.index),
        },
      });
    } catch (error) {
      next(error);
    }
  },
);

app.patch('/api/documents/:documentId', requireAuth, async (req, res, next) => {
  try {
    const document = await mobileSyncStore.getDocumentById(req.params.documentId);
    if (!document) {
      throw httpError(404, 'Document introuvable');
    }

    await resolveBeneficiaryAccess(req.appUser, document.patientId);
    const title = req.body?.title == null ? undefined : stringValue(req.body.title).trim();
    const tags = req.body?.tags == null
      ? undefined
      : asArray(req.body.tags).map((tag) => String(tag).trim()).filter(Boolean);

    const updated = await mobileSyncStore.updateDocument(req.params.documentId, {
      title,
      tags,
    });

    if (!updated) {
      throw httpError(404, 'Document introuvable');
    }

    res.json({
      success: true,
      error: null,
      data: { document: mapStoredDocument(updated) },
    });
  } catch (error) {
    next(error);
  }
});

app.delete('/api/documents/:documentId', requireAuth, async (req, res, next) => {
  try {
    const document = await mobileSyncStore.getDocumentById(req.params.documentId);
    if (!document) {
      throw httpError(404, 'Document introuvable');
    }

    await resolveBeneficiaryAccess(req.appUser, document.patientId);
    const deleted = await mobileSyncStore.deleteDocument(req.params.documentId);

    res.json({
      success: deleted,
      error: deleted ? null : 'Document introuvable',
      data: { deleted },
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/mobile-documents/:documentId/content', requireAuth, async (req, res, next) => {
  try {
    const content = await mobileSyncStore.getDocumentContent(req.params.documentId);
    if (!content) {
      throw httpError(404, 'Document introuvable');
    }
    // Garde-fou : un record peut exister côté NocoDB sans contenu binaire
    // (upload échoué entre la création de la row et le push des chunks
    // base64). Avant ce filet, on renvoyait 200 + 0 bytes → côté Flutter
    // `webCachedFetch` retournait null → l'aperçu sortait en
    // « Aperçu indisponible » avec point vert (l'app voyait la row
    // synced mais ne pouvait rien afficher). On signale maintenant
    // explicitement par un 404 — le client peut alors afficher un
    // message diagnostic clair (fichier corrompu côté serveur).
    if (!content.buffer || content.buffer.length === 0) {
      throw httpError(404, 'Document sans contenu (corrompu côté serveur)');
    }

    await resolveBeneficiaryAccess(req.appUser, content.patientId);
    res.setHeader('Content-Type', content.mimeType || 'application/octet-stream');
    res.setHeader('Content-Disposition', 'inline');
    res.send(content.buffer);
  } catch (error) {
    next(error);
  }
});

app.get('/public/note-pages/:notePageId/preview', requireAuth, async (req, res, next) => {
  try {
    const noteMetadata = await mobileSyncStore.getNotePageById(req.params.notePageId, { metadataOnly: true });
    if (!noteMetadata) {
      throw httpError(404, 'Note introuvable');
    }
    const notePatientId = stringValue(noteMetadata.patientId).trim();
    if (!notePatientId) {
      throw httpError(409, 'Note sans bénéficiaire');
    }
    await resolveBeneficiaryAccess(req.appUser, notePatientId);
    const notePage = await mobileSyncStore.getNotePageById(req.params.notePageId);
    if (!notePage || notePage.patientId !== notePatientId) throw httpError(409, 'Note modifiée pendant la lecture');

    const previewDataUrl = stringValue(notePage.previewDataUrl).trim();
    const noteTitle = [
      stringValue(notePage.patientFirstName).trim(),
      stringValue(notePage.patientLastName).trim(),
    ].filter(Boolean).join(' ').trim() || 'Note';
    const textPreview = stringValue(notePage.textContent).trim();

    res.setHeader('Content-Type', 'text/html; charset=utf-8');
    res.send(`<!doctype html>
<html lang="fr">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>${escapeHtml(noteTitle)} - Prévisualisation note</title>
    <style>
      body { margin:0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background:#f8fafc; color:#0f172a; }
      .shell { min-height:100vh; display:flex; align-items:center; justify-content:center; padding:32px 20px; }
      .card { width:min(820px, 100%); background:#fff; border:1px solid #e2e8f0; border-radius:24px; box-shadow:0 20px 40px rgba(15, 23, 42, 0.08); overflow:hidden; }
      .header { padding:20px 24px 12px; border-bottom:1px solid #e2e8f0; }
      .meta { color:#64748b; font-size:13px; font-weight:600; text-transform:uppercase; letter-spacing:.08em; }
      h1 { margin:8px 0 0; font-size:22px; }
      .body { padding:24px; display:grid; gap:20px; }
      .preview { border:1px solid #e2e8f0; border-radius:18px; background:#fff; overflow:hidden; }
      .preview img { display:block; width:100%; height:auto; }
      .empty { padding:48px 24px; color:#94a3b8; text-align:center; font-weight:600; }
      .text { white-space:pre-wrap; line-height:1.6; color:#334155; border:1px solid #e2e8f0; border-radius:18px; background:#f8fafc; padding:18px; }
    </style>
  </head>
  <body>
    <div class="shell">
      <article class="card">
        <header class="header">
          <div class="meta">${escapeHtml(notePage.tabKey)} · page ${Number(notePage.pageNumber) + 1}</div>
          <h1>${escapeHtml(noteTitle)}</h1>
        </header>
        <div class="body">
          <section class="preview">
            ${previewDataUrl ? `<img src="${escapeHtml(previewDataUrl)}" alt="Prévisualisation de la note" />` : '<div class="empty">Aucune miniature disponible</div>'}
          </section>
          ${textPreview ? `<section class="text">${escapeHtml(textPreview)}</section>` : ''}
        </div>
      </article>
    </div>
  </body>
</html>`);
  } catch (error) {
    next(error);
  }
});

app.get('/api/note-pages/:patientId', requireAuth, async (req, res, next) => {
  try {
    res.setHeader('Cache-Control', 'private, no-store, no-cache, must-revalidate');
    res.setHeader('Pragma', 'no-cache');
    res.setHeader('Expires', '0');
    const access = await resolveBeneficiaryAccess(
      req.appUser,
      req.params.patientId,
    );
    const scopeType = stringValue(req.query?.scopeType).trim();
    const scopeId = stringValue(req.query?.scopeId).trim();
    const tabKey = stringValue(req.query?.tabKey).trim();
    const subTabKey = stringValue(req.query?.subTabKey).trim();
    const pageNumber = req.query?.pageNumber == null || req.query.pageNumber === ''
      ? null
      : Number(req.query.pageNumber);
    const storedNotePages = await mobileSyncStore.listNotePagesByPatient(
      req.params.patientId,
      { scopeType, scopeId, tabKey, subTabKey, pageNumber },
    );
    const notePages = selectCanonicalNotePages(storedNotePages, {
      patientId: req.params.patientId,
      dossierId: field(access.dossierRecord, 'uuid_source'),
    });

    res.json({
      success: true,
      error: null,
      data: { notePages },
    });
  } catch (error) {
    next(error);
  }
});

registerNoteBackupRoutes(app, { requireAuth, resolveBeneficiaryAccess });

app.put('/api/note-pages', requireAuth, noteSyncDiagnostics, async (req, res, next) => {
  try {
    const notePageId = stringValue(req.body?.notePageId).trim();
    const patientId = stringValue(req.body?.patientId).trim();
    const requestedScopeType = stringValue(req.body?.scopeType).trim();
    const requestedScopeId = stringValue(req.body?.scopeId).trim();
    const tabKey = stringValue(req.body?.tabKey).trim();
    const subTabKey = stringValue(req.body?.subTabKey).trim();
    const pageNumber = Number(req.body?.pageNumber ?? 0);
    const textContent = typeof req.body?.textContent === 'string' ? req.body.textContent : '';
    const drawingJson = typeof req.body?.drawingJson === 'string' ? req.body.drawingJson : JSON.stringify(req.body?.drawingJson ?? '');
    const previewDataUrl = typeof req.body?.previewDataUrl === 'string' ? req.body.previewDataUrl : '';
    const layoutKind = stringValue(req.body?.layoutKind).trim() || 'freeform';
    const expectedRevision = req.body?.expectedRevision == null
      ? null
      : stringValue(req.body.expectedRevision).trim();
    const writeId = stringValue(req.body?.writeId).trim();
    // Phase d'un dessin Plans : 'avant' ou 'apres' (autres valeurs
    // → null). Permet au générateur de rapport PDF de placer le
    // dessin dans le bon emplacement (pages 9 vs 10 du template).
    const planPhaseRaw = stringValue(req.body?.planPhase).trim().toLowerCase();
    const planPhase = (planPhaseRaw === 'avant' || planPhaseRaw === 'apres')
      ? planPhaseRaw
      : null;

    if (!patientId) {
      throw httpError(400, 'patientId manquant');
    }
    if (!requestedScopeType) {
      throw httpError(400, 'scopeType manquant');
    }
    if (!requestedScopeId) {
      throw httpError(400, 'scopeId manquant');
    }
    if (!tabKey) {
      throw httpError(400, 'tabKey manquant');
    }
    if (!Number.isFinite(pageNumber) || pageNumber < 0) {
      throw httpError(400, 'pageNumber invalide');
    }

    let targetPatientId = patientId;
    if (notePageId) {
      const existingNotePage = await mobileSyncStore.getNotePageById(notePageId, { metadataOnly: true });
      if (existingNotePage) {
        const storedPatientId = stringValue(existingNotePage.patientId).trim();
        if (!storedPatientId || storedPatientId !== patientId) {
          throw httpError(403, 'Note hors bénéficiaire');
        }
        targetPatientId = storedPatientId;
      }
    }

    const access = await resolveBeneficiaryAccess(req.appUser, targetPatientId);
    const { scopeType, scopeId } = normalizeNotePageScope({
      patientId: targetPatientId,
      dossierId: field(access.dossierRecord, 'uuid_source'),
      scopeType: requestedScopeType,
      scopeId: requestedScopeId,
      tabKey,
    });
    const notePageContext = buildBeneficiaryDocumentContext({
      beneficiaryRecord: access.beneficiaryRecord,
      dossierRecord: access.dossierRecord,
      patientId: targetPatientId,
    });
    await captureSubmittedNoteBackup(req, res);
    const notePage = await mobileSyncStore.upsertNotePage({
      notePageId: notePageId || null,
      patientId: targetPatientId,
      dossierId: field(access.dossierRecord, 'uuid_source') || null,
      scopeType,
      scopeId,
      tabKey,
      subTabKey,
      pageNumber,
      textContent,
      drawingJson,
      previewDataUrl,
      layoutKind,
      planPhase,
      expectedRevision,
      writeId,
      ...notePageContext,
    });

    res.json({
      success: true,
      error: null,
      data: { notePage: mapStoredNotePage(notePage),
        ...(res.locals.noteBackupReceipt ? { backupReceipt: res.locals.noteBackupReceipt } : {}) },
    });
  } catch (error) {
    res.locals.noteErrorCode = safeNoteErrorCode(error?.code);
    if (error instanceof NotePageMutationError) {
      res.status(error.status).json({
        success: false,
        error: error.code,
        requestId: res.locals.noteRequestId,
        ...(res.locals.noteBackupReceipt ? { backupReceipt: res.locals.noteBackupReceipt } : {}),
        ...(res.locals.noteBackupStatus ? { backupStatus: res.locals.noteBackupStatus } : {}),
        ...(error.observed ? { conflict: error.status === 409, remoteData: error.observed } : {}),
      });
      return;
    }
    next(error);
  }
});

app.post('/api/note-pages', requireAuth, async (req, res, next) => {
  try {
    const patientId = stringValue(req.body?.patientId).trim();
    const requestedScopeType = stringValue(req.body?.scopeType).trim();
    const requestedScopeId = stringValue(req.body?.scopeId).trim();
    const tabKey = stringValue(req.body?.tabKey).trim();
    const subTabKey = stringValue(req.body?.subTabKey).trim();
    const layoutKind = stringValue(req.body?.layoutKind).trim() || 'freeform';

    if (!patientId) {
      throw httpError(400, 'patientId manquant');
    }
    if (!requestedScopeType) {
      throw httpError(400, 'scopeType manquant');
    }
    if (!requestedScopeId) {
      throw httpError(400, 'scopeId manquant');
    }
    if (!tabKey) {
      throw httpError(400, 'tabKey manquant');
    }

    const access = await resolveBeneficiaryAccess(req.appUser, patientId);
    const { scopeType, scopeId } = normalizeNotePageScope({
      patientId,
      dossierId: field(access.dossierRecord, 'uuid_source'),
      scopeType: requestedScopeType,
      scopeId: requestedScopeId,
      tabKey,
    });
    const notePageContext = buildBeneficiaryDocumentContext({
      beneficiaryRecord: access.beneficiaryRecord,
      dossierRecord: access.dossierRecord,
      patientId,
    });
    const notePage = await mobileSyncStore.createNotePage({
      patientId,
      dossierId: field(access.dossierRecord, 'uuid_source') || null,
      scopeType,
      scopeId,
      tabKey,
      subTabKey,
      layoutKind,
      ...notePageContext,
    });

    res.json({
      success: true,
      error: null,
      data: { notePage: mapStoredNotePage(notePage) },
    });
  } catch (error) {
    next(error);
  }
});

app.delete('/api/note-pages/:notePageId', requireAuth, async (req, res, next) => {
  try {
    const patientId = stringValue(req.query?.patientId).trim();
    const existingNotePage = await mobileSyncStore.getNotePageById(req.params.notePageId, { metadataOnly: true });
    if (!existingNotePage) {
      throw httpError(404, 'Note introuvable');
    }
    const storedPatientId = stringValue(existingNotePage.patientId).trim();
    if (!storedPatientId) {
      throw httpError(409, 'Note sans bénéficiaire');
    }
    if (patientId && patientId !== storedPatientId) {
      throw httpError(403, 'Note hors bénéficiaire');
    }

    await resolveBeneficiaryAccess(req.appUser, storedPatientId);
    const deleted = await mobileSyncStore.deleteNotePage(req.params.notePageId, storedPatientId);
    if (!deleted) {
      throw httpError(404, 'Note introuvable');
    }

    res.json({
      success: true,
      error: null,
      data: { deleted: true },
    });
  } catch (error) {
    next(error);
  }
});

app.get('/api/visit-plans/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierRecord = await ensureDossierRecord(req.params.dossierId);
    if (!canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }

    const dossierIdResolved =
        field(dossierRecord, 'uuid_source') || req.params.dossierId;
    const beneficiaireId =
        field(dossierRecord, 'beneficiaires_id')
        || field(dossierRecord, 'patient_id')
        || null;
    const visitPlan = await readVisitPlanMeta(
        dossierIdResolved, beneficiaireId);
    res.json({
      success: true,
      error: null,
      data: { visitPlan },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/visit-plans/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierRecord = await ensureDossierRecord(req.params.dossierId);
    if (!canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }

    const contentBase64 = stringValue(req.body?.contentBase64).trim();
    if (!contentBase64) {
      throw httpError(400, 'Contenu du plan manquant');
    }

    const image = parseImageDataUrl(contentBase64);
    const dossierId = field(dossierRecord, 'uuid_source') || req.params.dossierId;
    const beneficiaireId =
        field(dossierRecord, 'beneficiaires_id')
        || field(dossierRecord, 'patient_id')
        || null;
    if (!beneficiaireId) {
      throw httpError(400, 'beneficiaireId introuvable pour ce dossier');
    }
    // Migration 2026-05-06 — plus de Vercel Blob. Stockage en base64
    // dans `mobile_documents` avec id stable (upsert = remplacement).
    const planContentB64 = image.buffer.toString('base64');
    const saved = await mobileSyncStore.upsertDocument({
      patientId: beneficiaireId,
      dossierId,
      documentLocalId: `plan_logement_${dossierId}`,
      title: 'Plan logement',
      fileName: 'plan_logement.png',
      mimeType: 'image/png',
      tags: ['plan-logement'],
      contentBase64: planContentB64,
    });
    const planUrl = `data:image/png;base64,${planContentB64}`;
    const visitPlan = {
      publicUrl: planUrl,
      updatedAt: saved?.updatedAt || new Date().toISOString(),
    };
    res.json({
      success: true,
      error: null,
      data: { visitPlan },
    });
  } catch (error) {
    next(error);
  }
});

// Secondary rows have their own clock; a dossier timestamp cannot guard them.
const secondaryUpdatedAt = (record) => {
  const raw = field(record, 'UpdatedAt') || field(record, 'updated_at') || field(record, 'CreatedAt');
  const time = raw ? Date.parse(raw) : NaN;
  return Number.isFinite(time) ? new Date(time).toISOString() : null;
};
const secondaryIdentity = (record, canonicalDossierId = field(record, 'dossier_id')) => ({
  id: field(record, 'uuid_source') || String(record.id),
  dossierId: canonicalDossierId,
  updatedAt: secondaryUpdatedAt(record),
});
const secondaryWriteConflict = (req, res, record) => {
  const guarded = Object.hasOwn(req.body || {}, 'concurrency');
  if (guarded && req.body?.concurrency?.createIfAbsent === true &&
      !conditionalSyncEnabled) {
    res.status(503).json({ success: false, error: 'SYNC_CONDITIONAL_NOT_PREPARED' });
    return true;
  }
  const guard = req.body?.concurrency;
  const expected = req.body?.expectedUpdatedAt ?? req.get('If-Unmodified-Since');
  const expectedTime = typeof expected === 'string' && expected.trim() ? Date.parse(expected) : NaN;
  if (guarded && (!guard || Array.isArray(guard) || guard.version !== 1
      || typeof req.body.expectedUpdatedAt !== 'string'
      || !/^\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(req.body.expectedUpdatedAt)
      || !Number.isFinite(expectedTime)
      || new Date(`${req.body.expectedUpdatedAt.slice(0, 10)}T00:00:00.000Z`).toISOString().slice(0, 10)
        !== req.body.expectedUpdatedAt.slice(0, 10))) {
    res.status(428).json({ success: false, error: 'SYNC_EXPECTED_VERSION_REQUIRED' });
    return true;
  }
  const remoteUpdatedAt = secondaryUpdatedAt(record);
  const remoteTime = remoteUpdatedAt ? Date.parse(remoteUpdatedAt) : NaN;
  if ((Number.isFinite(expectedTime) && (!record || !remoteUpdatedAt))
      || (guarded && (!remoteUpdatedAt || remoteTime !== expectedTime))
      || (Number.isFinite(expectedTime) && remoteTime > expectedTime)) {
    res.status(409).json({
      conflict: true,
      remoteUpdatedAt,
      remoteData: record ? { ...unwrapRecordFields(record) } : null,
    });
    return true;
  }
  return false;
};
const secondaryScalarEquals = createDatabaseValueComparator([
  { title: 'updated_at', uidt: 'DateTime' },
  { title: 'created_at', uidt: 'DateTime' },
]);
function recoverSecondarySync(req, res, record, fields, mapping) {
  if (!record) return false;
  const base = req.body?.concurrency?.baseValues || {};
  const baseFields = {};
  for (const [appKey, dbKey] of Object.entries(mapping)) {
    if (!Object.hasOwn(base, appKey)) continue;
    baseFields[dbKey] = appKey.endsWith('Instances')
      ? (Array.isArray(base[appKey]) && base[appKey].length ? JSON.stringify(base[appKey]) : null)
      : nullableString(base[appKey]);
  }
  return recoverLegacySync(req, res, record,
    Object.fromEntries(Object.entries(fields).filter(([key]) => !['updated_at', 'created_at', 'dossier_id', 'dossiers_id'].includes(key))),
    baseFields, { updatedAt: secondaryUpdatedAt(record), equals: secondaryValueMatches,
      identity: secondaryIdentity(record) });
}
const secondaryValueMatches = (key, expected, observed) => {
  if (secondaryScalarEquals(key, expected, observed)) return true;
  if ((expected == null && observed === '') || (observed == null && expected === '')) return true;
  if (expected == null || observed == null) return false;
  if (key === 'sdb_instances_json' || key === 'wc_instances_json') {
    try {
      return isDeepStrictEqual(JSON.parse(expected), JSON.parse(observed));
    } catch {
      return false;
    }
  }
  // These are the numeric fields explicitly mapped by the three routes below.
  const numeric = key === 'dossiers_id' || key === 'assis_profondeur_genoux'
    || /^(?:debout_hauteur_coude|assis_hauteur_assise|assis_hauteur_coudes)$/.test(key)
    || /^(?:sdb_.*_hauteur|wc_cuvette_hauteur|porte_(?:sdb|wc)_dimension)$/.test(key);
  if (numeric && ['number', 'string'].includes(typeof observed)
      && ['number', 'string'].includes(typeof expected)
      && String(observed).trim() && String(expected).trim()) {
    return Number.isFinite(Number(expected)) && Number(expected) === Number(observed);
  }
  return false;
};
const saveSecondaryRecord = async (tableId, projection, existing, fields) => {
  const uuid = existing ? field(existing, 'uuid_source') : crypto.randomUUID();
  const persistedFields = Object.fromEntries(Object.entries({
    ...(!existing ? { uuid_source: uuid } : {}), ...fields,
  }).filter(([, value]) => value !== undefined));
  // NocoDB stores these application clocks at whole-second precision.
  // Send that precision explicitly; keep strict readback checks for all fields.
  for (const key of ['updated_at', 'created_at']) {
    if (typeof persistedFields[key] === 'string') {
      persistedFields[key] = persistedFields[key].replace(/\.\d{3}Z$/, '.000Z');
    }
  }
  if (existing) {
    await updateRecord(tableId, existing.id, persistedFields);
  } else {
    await createRecord(tableId, persistedFields);
  }
  // Never acknowledge a locally invented clock or the parent's version.
  const rows = await queryAll(tableId, {
    fields: [...new Set([...projection, ...Object.keys(persistedFields), 'Id'])],
    where: existing ? `(Id,eq,${Number(existing.id)})` : `(uuid_source,eq,${filterValue(uuid)})`,
  });
  if (rows.length !== 1 || !secondaryUpdatedAt(rows[0])
      || (existing && String(rows[0].id) !== String(existing.id))
      || !Object.entries(persistedFields).every(([key, value]) =>
        secondaryValueMatches(key, value, field(rows[0], key)))) {
    throw new SyncMutationError(503, 'SYNC_WRITE_UNCONFIRMED');
  }
  return secondaryIdentity(rows[0]);
};

async function saveConditionalSecondary(req, res, tableId, projection, existing, fields, mapBaseline,
  normalizeObserved) {
  if (!conditionalSyncEnabled) return false;
  if (!existing) {
    if (!conditionalCreatesReady) throw new SyncMutationError(503, 'SYNC_SECONDARY_CREATION_NOT_PREPARED');
    const guard = req.body?.concurrency;
    if (guard?.version !== 1 || guard.createIfAbsent !== true
        || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(guard.writeId ?? '')) {
      throw new SyncMutationError(428, 'SYNC_CREATION_BASELINE_REQUIRED');
    }
    // dossier_id uniqueness is a rollout prerequisite checked outside traffic.
    // A concurrent creation or lost response is retried with this same writeId.
    try {
      await createRecord(tableId, { ...fields, uuid_source: guard.writeId, [SYNC_REVISION_FIELD]: guard.writeId });
    } catch (_) { throw new SyncMutationError(503, 'SYNC_CREATE_UNCONFIRMED'); }
    const rows = await queryAll(tableId, { fields: projection,
      where: `(uuid_source,eq,${guard.writeId})` });
    if (rows.length !== 1 || !secondaryUpdatedAt(rows[0])
        || field(rows[0], SYNC_REVISION_FIELD) !== guard.writeId
        || !Object.entries(fields).every(([key, value]) => value === undefined
          || ['updated_at', 'created_at'].includes(key)
          || secondaryValueMatches(key, value, field(rows[0], key)))) {
      throw new SyncMutationError(503, 'SYNC_CREATE_UNCONFIRMED');
    }
    res.json({ success: true, error: null, data: secondaryIdentity(rows[0]) });
    return true;
  }
  const domainFields = (values) => Object.fromEntries(Object.entries(values)
    .filter(([key, value]) => value !== undefined && !['dossier_id', 'dossiers_id', 'updated_at', 'created_at'].includes(key)));
  if (await applyConditionalSync(req, res, { tableId, record: existing,
    fields: domainFields(fields), mapBaseline: (base) => domainFields(mapBaseline(base)),
    normalizeObserved })) return true;
  const rows = await queryAll(tableId, { fields: projection, where: `(Id,eq,${Number(existing.id)})` });
  if (rows.length !== 1 || !secondaryUpdatedAt(rows[0])) throw new SyncMutationError(503, 'SYNC_WRITE_UNCONFIRMED');
  res.json({ success: true, error: null, data: secondaryIdentity(rows[0]) });
  return true;
}

// The sanitary GET contract reconstructs structured room arrays for legacy
// rows. Conditional comparison must observe that same canonical value while
// leaving the actual row and the guarded write untouched.
const canonicalSanitaryComparisonFields = (record) => {
  const source = unwrapRecordFields(record);
  const value = (key) => source?.[key];
  const storedArray = (key) => {
    const raw = stringValue(value(key)).trim();
    if (!raw) return { synthesize: true, value: [] };
    try {
      const parsed = JSON.parse(raw);
      if (!Array.isArray(parsed)) return { synthesize: false, value: null };
      return { synthesize: parsed.length === 0, value: parsed };
    } catch {
      // A corrupt non-empty value is not a legacy empty representation.
      // Preserve it so the planner fails closed with a real conflict.
      return { synthesize: false, value: null };
    }
  };
  const sdbStored = storedArray('sdb_instances_json');
  const wcStored = storedArray('wc_instances_json');
  const sdbInstances = sdbStored.synthesize ? buildLegacyBathroomInstances({
    sdbNiveauPiecesVie: toBool(value('sdb_niveau_pieces_vie')),
    sdbBaignoire: toBool(value('sdb_baignoire')),
    sdbBaignoireHauteur: toNumber(value('sdb_baignoire_hauteur')),
    sdbBacDouche: toBool(value('sdb_bac_douche')),
    sdbBacDoucheHauteur: toNumber(value('sdb_bac_douche_hauteur')),
    sdbVasqueSuspendue: toBool(value('sdb_vasque_suspendue')),
    sdbVasqueSuspendueHauteur: toNumber(value('sdb_vasque_suspendue_hauteur')),
    sdbVasqueColonne: toBool(value('sdb_vasque_colonne')),
    sdbVasqueColonneHauteur: toNumber(value('sdb_vasque_colonne_hauteur')),
    sdbMeubleVasque: toBool(value('sdb_meuble_vasque')),
    sdbMeubleVasqueHauteur: toNumber(value('sdb_meuble_vasque_hauteur')),
    sdbBidet: toBool(value('sdb_bidet')),
    sdbBidetHauteur: toNumber(value('sdb_bidet_hauteur')),
    sdbParoiDouche: toBool(value('sdb_paroi_douche')),
    sdbParoiDoucheHauteur: toNumber(value('sdb_paroi_douche_hauteur')),
    sdbSolGlissant: toBool(value('sdb_sol_glissant')),
    sdbMachineALaver: toBool(value('sdb_machine_a_laver')),
    sdbMachineALaverHauteur: toNumber(value('sdb_machine_a_laver_hauteur')),
    porteSdbLargeurSuffisante: toBoolOrNull(value('porte_sdb_largeur_suffisante')),
    porteSdbDimension: toNumber(value('porte_sdb_dimension')),
    porteSdbSensAdapte: toBoolOrNull(value('porte_sdb_sens_adapte')),
  }) : sdbStored.value;
  const wcInstances = wcStored.synthesize ? buildLegacyWcInstances({
    wcNiveau: toBool(value('wc_niveau')),
    wcCuvetteBonneHauteur: toBool(value('wc_cuvette_bonne_hauteur')),
    wcCuvetteTropBasse: toBool(value('wc_cuvette_trop_basse')),
    wcCuvetteTropHaute: toBool(value('wc_cuvette_trop_haute')),
    wcCuvetteHauteur: toNumber(value('wc_cuvette_hauteur')),
    wcBarreRelevement: toBool(value('wc_barre_relevement')),
    porteWcLargeurSuffisante: toBoolOrNull(value('porte_wc_largeur_suffisante')),
    porteWcDimension: toNumber(value('porte_wc_dimension')),
    porteWcSensAdapte: toBoolOrNull(value('porte_wc_sens_adapte')),
    observationEquipementsUtilisation: stringValue(value('observation_equipements_utilisation')),
  }) : wcStored.value;
  return {
    ...source,
    sdb_instances_json: Array.isArray(sdbInstances)
      ? (sdbInstances.length > 0 ? JSON.stringify(sdbInstances) : null)
      : value('sdb_instances_json'),
    wc_instances_json: Array.isArray(wcInstances)
      ? (wcInstances.length > 0 ? JSON.stringify(wcInstances) : null)
      : value('wc_instances_json'),
  };
};

app.get('/api/diagnostic-sanitaires/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const { accessAllowed, record, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: req.params.dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.diagnosticSanitaires,
      fields: FIELD_SETS.diagnosticSanitaires,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    res.json(record ? {
      ...secondaryIdentity(record, field(dossierRecord, 'uuid_source') || req.params.dossierId),
      sdbInstances: (() => {
        const parsed = parseJsonArrayField(field(record, 'sdb_instances_json'));
        return parsed.length > 0 ? parsed : buildLegacyBathroomInstances({
          sdbNiveauPiecesVie: toBool(field(record, 'sdb_niveau_pieces_vie')),
          sdbBaignoire: toBool(field(record, 'sdb_baignoire')),
          sdbBaignoireHauteur: toNumber(field(record, 'sdb_baignoire_hauteur')),
          sdbBacDouche: toBool(field(record, 'sdb_bac_douche')),
          sdbBacDoucheHauteur: toNumber(field(record, 'sdb_bac_douche_hauteur')),
          sdbVasqueSuspendue: toBool(field(record, 'sdb_vasque_suspendue')),
          sdbVasqueSuspendueHauteur: toNumber(field(record, 'sdb_vasque_suspendue_hauteur')),
          sdbVasqueColonne: toBool(field(record, 'sdb_vasque_colonne')),
          sdbVasqueColonneHauteur: toNumber(field(record, 'sdb_vasque_colonne_hauteur')),
          sdbMeubleVasque: toBool(field(record, 'sdb_meuble_vasque')),
          sdbMeubleVasqueHauteur: toNumber(field(record, 'sdb_meuble_vasque_hauteur')),
          sdbBidet: toBool(field(record, 'sdb_bidet')),
          sdbBidetHauteur: toNumber(field(record, 'sdb_bidet_hauteur')),
          sdbParoiDouche: toBool(field(record, 'sdb_paroi_douche')),
          sdbParoiDoucheHauteur: toNumber(field(record, 'sdb_paroi_douche_hauteur')),
          sdbSolGlissant: toBool(field(record, 'sdb_sol_glissant')),
          sdbMachineALaver: toBool(field(record, 'sdb_machine_a_laver')),
          sdbMachineALaverHauteur: toNumber(field(record, 'sdb_machine_a_laver_hauteur')),
          porteSdbLargeurSuffisante: toBoolOrNull(field(record, 'porte_sdb_largeur_suffisante')),
          porteSdbDimension: toNumber(field(record, 'porte_sdb_dimension')),
          porteSdbSensAdapte: toBoolOrNull(field(record, 'porte_sdb_sens_adapte')),
        });
      })(),
      wcInstances: (() => {
        const parsed = parseJsonArrayField(field(record, 'wc_instances_json'));
        return parsed.length > 0 ? parsed : buildLegacyWcInstances({
          wcNiveau: toBool(field(record, 'wc_niveau')),
          wcCuvetteBonneHauteur: toBool(field(record, 'wc_cuvette_bonne_hauteur')),
          wcCuvetteTropBasse: toBool(field(record, 'wc_cuvette_trop_basse')),
          wcCuvetteTropHaute: toBool(field(record, 'wc_cuvette_trop_haute')),
          wcCuvetteHauteur: toNumber(field(record, 'wc_cuvette_hauteur')),
          wcBarreRelevement: toBool(field(record, 'wc_barre_relevement')),
          porteWcLargeurSuffisante: toBoolOrNull(field(record, 'porte_wc_largeur_suffisante')),
          porteWcDimension: toNumber(field(record, 'porte_wc_dimension')),
          porteWcSensAdapte: toBoolOrNull(field(record, 'porte_wc_sens_adapte')),
          observationEquipementsUtilisation: stringValue(field(record, 'observation_equipements_utilisation')),
        });
      })(),
      sdbNiveauPiecesVie: toBool(field(record, 'sdb_niveau_pieces_vie')),
      wcNiveau: toBool(field(record, 'wc_niveau')),
      wcEtage: toBool(field(record, 'wc_etage')),
      sdbBaignoire: toBool(field(record, 'sdb_baignoire')),
      sdbBaignoireHauteur: toNumber(field(record, 'sdb_baignoire_hauteur')),
      sdbBacDouche: toBool(field(record, 'sdb_bac_douche')),
      sdbBacDoucheHauteur: toNumber(field(record, 'sdb_bac_douche_hauteur')),
      sdbVasqueSuspendue: toBool(field(record, 'sdb_vasque_suspendue')),
      sdbVasqueSuspendueHauteur: toNumber(field(record, 'sdb_vasque_suspendue_hauteur')),
      sdbVasqueColonne: toBool(field(record, 'sdb_vasque_colonne')),
      sdbVasqueColonneHauteur: toNumber(field(record, 'sdb_vasque_colonne_hauteur')),
      sdbMeubleVasque: toBool(field(record, 'sdb_meuble_vasque')),
      sdbMeubleVasqueHauteur: toNumber(field(record, 'sdb_meuble_vasque_hauteur')),
      sdbBidet: toBool(field(record, 'sdb_bidet')),
      sdbBidetHauteur: toNumber(field(record, 'sdb_bidet_hauteur')),
      sdbParoiDouche: toBool(field(record, 'sdb_paroi_douche')),
      sdbParoiDoucheHauteur: toNumber(field(record, 'sdb_paroi_douche_hauteur')),
      sdbSolGlissant: toBool(field(record, 'sdb_sol_glissant')),
      sdbMachineALaver: toBool(field(record, 'sdb_machine_a_laver')),
      sdbMachineALaverHauteur: toNumber(field(record, 'sdb_machine_a_laver_hauteur')),
      wcCuvetteBonneHauteur: toBool(field(record, 'wc_cuvette_bonne_hauteur')),
      wcCuvetteTropBasse: toBool(field(record, 'wc_cuvette_trop_basse')),
      wcCuvetteTropHaute: toBool(field(record, 'wc_cuvette_trop_haute')),
      wcCuvetteHauteur: toNumber(field(record, 'wc_cuvette_hauteur')),
      wcBarreRelevement: toBool(field(record, 'wc_barre_relevement')),
      porteSdbLargeurSuffisante: toBoolOrNull(field(record, 'porte_sdb_largeur_suffisante')),
      porteSdbDimension: toNumber(field(record, 'porte_sdb_dimension')),
      porteSdbSensAdapte: toBoolOrNull(field(record, 'porte_sdb_sens_adapte')),
      porteWcLargeurSuffisante: toBoolOrNull(field(record, 'porte_wc_largeur_suffisante')),
      porteWcDimension: toNumber(field(record, 'porte_wc_dimension')),
      porteWcSensAdapte: toBoolOrNull(field(record, 'porte_wc_sens_adapte')),
      observationEquipementsUtilisation: stringValue(field(record, 'observation_equipements_utilisation')),
    } : null);
  } catch (error) {
    next(error);
  }
});

app.put('/api/diagnostic-sanitaires/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierId = req.params.dossierId;
    const payload = req.body || {};
    const { accessAllowed, record: existing, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.diagnosticSanitaires,
      fields: FIELD_SETS.diagnosticSanitaires,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    assertCollectionMutationAllowed({ kind: 'sanitary', payload });

    const mapFields = (payload) => {
      const sdbInstances = Array.isArray(payload.sdbInstances) ? payload.sdbInstances : [];
      const wcInstances = Array.isArray(payload.wcInstances) ? payload.wcInstances : [];
      const hasBathroom = sdbInstances.length > 0;
      const hasWc = wcInstances.length > 0;
      const primaryBathroom = sdbInstances[0] || {};
      const primaryWc = wcInstances[0] || {};
      // Sparse historical objects and their observed baselines use identical
      // scalar defaults. Their original JSON stays exact for atomic comparison.
      const fields = {
        dossier_id: field(dossierRecord, 'uuid_source'),
        dossiers_id: Number(dossierRecord.id),
        sdb_instances_json: nullableString(sdbInstances.length > 0 ? JSON.stringify(sdbInstances) : null),
        wc_instances_json: nullableString(wcInstances.length > 0 ? JSON.stringify(wcInstances) : null),
        sdb_niveau_pieces_vie: boolText(hasBathroom && primaryBathroom.levelField === 'rdc'),
        wc_niveau: boolText(hasWc && primaryWc.levelField === 'rdc'),
        wc_etage: boolText(hasWc && primaryWc.levelField !== 'rdc'),
        sdb_baignoire: boolText(hasBathroom && Boolean(primaryBathroom.sdbBaignoire)),
        sdb_baignoire_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbBaignoireHauteur ?? null) : null),
        sdb_bac_douche: boolText(hasBathroom && Boolean(primaryBathroom.sdbBacDouche)),
        sdb_bac_douche_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbBacDoucheHauteur ?? null) : null),
        sdb_vasque_suspendue: boolText(hasBathroom && Boolean(primaryBathroom.sdbVasqueSuspendue)),
        sdb_vasque_suspendue_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbVasqueSuspendueHauteur ?? null) : null),
        sdb_vasque_colonne: boolText(hasBathroom && Boolean(primaryBathroom.sdbVasqueColonne)),
        sdb_vasque_colonne_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbVasqueColonneHauteur ?? null) : null),
        sdb_meuble_vasque: boolText(hasBathroom && Boolean(primaryBathroom.sdbMeubleVasque)),
        sdb_meuble_vasque_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbMeubleVasqueHauteur ?? null) : null),
        sdb_bidet: boolText(hasBathroom && Boolean(primaryBathroom.sdbBidet)),
        sdb_bidet_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbBidetHauteur ?? null) : null),
        sdb_paroi_douche: boolText(hasBathroom && Boolean(primaryBathroom.sdbParoiDouche)),
        sdb_paroi_douche_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbParoiDoucheHauteur ?? null) : null),
        sdb_sol_glissant: boolText(hasBathroom && Boolean(primaryBathroom.sdbSolGlissant)),
        sdb_machine_a_laver: boolText(hasBathroom && Boolean(primaryBathroom.sdbMachineALaver)),
        sdb_machine_a_laver_hauteur: nullableString(hasBathroom ? (primaryBathroom.sdbMachineALaverHauteur ?? null) : null),
        wc_cuvette_bonne_hauteur: boolText(hasWc && Boolean(primaryWc.wcCuvetteBonneHauteur)),
        wc_cuvette_trop_basse: boolText(hasWc && Boolean(primaryWc.wcCuvetteTropBasse)),
        wc_cuvette_trop_haute: boolText(hasWc && Boolean(primaryWc.wcCuvetteTropHaute)),
        wc_cuvette_hauteur: nullableString(hasWc ? (primaryWc.wcCuvetteHauteur ?? null) : null),
        wc_barre_relevement: boolText(hasWc && Boolean(primaryWc.wcBarreRelevement)),
        porte_sdb_largeur_suffisante: boolTextOrNull(hasBathroom ? (primaryBathroom.porteSdbLargeurSuffisante ?? null) : null),
        porte_sdb_dimension: nullableString(hasBathroom ? (primaryBathroom.porteSdbDimension ?? null) : null),
        porte_sdb_sens_adapte: boolTextOrNull(hasBathroom ? (primaryBathroom.porteSdbSensAdapte ?? null) : null),
        porte_wc_largeur_suffisante: boolTextOrNull(hasWc ? (primaryWc.porteWcLargeurSuffisante ?? null) : null),
        porte_wc_dimension: nullableString(hasWc ? (primaryWc.porteWcDimension ?? null) : null),
        porte_wc_sens_adapte: boolTextOrNull(hasWc ? (primaryWc.porteWcSensAdapte ?? null) : null),
        observation_equipements_utilisation: nullableString(hasWc ? (primaryWc.observationEquipementsUtilisation ?? null) : null),
        updated_at: new Date().toISOString(),
      };

      // Each supplied list replaces that room family, never the absent family.
      if (existing) {
        for (const key of Object.keys(fields)) {
          const bathroomField = key.startsWith('sdb_') || key.startsWith('porte_sdb_');
          const wcField = key.startsWith('wc_') || key.startsWith('porte_wc_')
            || key === 'observation_equipements_utilisation';
          if ((bathroomField && !Object.hasOwn(payload, 'sdbInstances'))
              || (wcField && !Object.hasOwn(payload, 'wcInstances'))) delete fields[key];
        }
      }
      return fields;
    };
    const fields = mapFields(payload);
    const normalizeSanitaryObserved = (record) => {
      const canonical = canonicalSanitaryComparisonFields(record);
      const validArray = (raw) => {
        if (raw == null || raw === '') return [];
        try {
          const parsed = JSON.parse(raw);
          return Array.isArray(parsed) ? parsed : undefined;
        } catch { return undefined; }
      };
      const sdbInstances = validArray(canonical.sdb_instances_json);
      const wcInstances = validArray(canonical.wc_instances_json);
      const structured = {
        ...(sdbInstances === undefined ? {} : { sdbInstances }),
        ...(wcInstances === undefined ? {} : { wcInstances }),
      };
      return { ...canonical, ...mapFields(structured) };
    };
    if (await saveConditionalSecondary(req, res, TABLES.diagnosticSanitaires,
      FIELD_SETS.diagnosticSanitaires, existing, fields, mapFields,
      normalizeSanitaryObserved)) return;
    if (recoverSecondarySync(req, res, existing, fields,
      { sdbInstances: 'sdb_instances_json', wcInstances: 'wc_instances_json' })) return;
    if (secondaryWriteConflict(req, res, existing)) return;
    const data = await saveSecondaryRecord(TABLES.diagnosticSanitaires,
      FIELD_SETS.diagnosticSanitaires, existing,
      { ...(!existing ? { created_at: new Date().toISOString() } : {}), ...fields });
    res.json({ success: true, error: null, data });
  } catch (error) {
    next(error);
  }
});

app.get('/api/mesures/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const { accessAllowed, record, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: req.params.dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.mesuresAnthropometriques,
      fields: FIELD_SETS.mesuresAnthropometriques,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    res.json(record ? {
      ...secondaryIdentity(record, field(dossierRecord, 'uuid_source') || req.params.dossierId),
      deboutHauteurCoude: toNumber(field(record, 'debout_hauteur_coude')) ?? null,
      assisHauteurAssise: toNumber(field(record, 'assis_hauteur_assise')) ?? null,
      assisProfondeurGenoux: toNumber(field(record, 'assis_profondeur_genoux')) ?? null,
      assisHauteurCoudes: toNumber(field(record, 'assis_hauteur_coudes')) ?? null,
      observations: stringValue(field(record, 'observations')),
    } : null);
  } catch (error) {
    next(error);
  }
});

app.put('/api/mesures/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierId = req.params.dossierId;
    const payload = req.body || {};
    const { accessAllowed, record: existing, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.mesuresAnthropometriques,
      fields: FIELD_SETS.mesuresAnthropometriques,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    const mapFields = (payload) => ({
      dossier_id: field(dossierRecord, 'uuid_source'),
      dossiers_id: Number(dossierRecord.id),
      debout_hauteur_coude: nullableString(payload.deboutHauteurCoude),
      assis_hauteur_assise: nullableString(payload.assisHauteurAssise),
      assis_profondeur_genoux: nullableString(payload.assisProfondeurGenoux),
      assis_hauteur_coudes: nullableString(payload.assisHauteurCoudes),
      observations: nullableString(payload.observations),
      updated_at: new Date().toISOString(),
    });
    const fields = mapFields(payload);
    if (await saveConditionalSecondary(req, res, TABLES.mesuresAnthropometriques,
      FIELD_SETS.mesuresAnthropometriques, existing, fields, mapFields)) return;

    if (recoverSecondarySync(req, res, existing, fields, {
      deboutHauteurCoude: 'debout_hauteur_coude', assisHauteurAssise: 'assis_hauteur_assise',
      assisProfondeurGenoux: 'assis_profondeur_genoux', assisHauteurCoudes: 'assis_hauteur_coudes',
      observations: 'observations',
    })) return;
    if (secondaryWriteConflict(req, res, existing)) return;
    const data = await saveSecondaryRecord(TABLES.mesuresAnthropometriques,
      FIELD_SETS.mesuresAnthropometriques, existing,
      { ...(!existing ? { created_at: new Date().toISOString() } : {}), ...fields });
    res.json({ success: true, error: null, data });
  } catch (error) {
    next(error);
  }
});

app.get('/api/observations/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const { accessAllowed, record, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: req.params.dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.observations,
      fields: FIELD_SETS.observations,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    res.json(record ? {
      ...secondaryIdentity(record, field(dossierRecord, 'uuid_source') || req.params.dossierId),
      observationEquipements: stringValue(field(record, 'observation_equipements')),
      projetSouhaitUsage: stringValue(field(record, 'projet_souhait_usage')),
      resumePreconisations: stringValue(field(record, 'resume_preconisations')),
    } : null);
  } catch (error) {
    next(error);
  }
});

app.put('/api/observations/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierId = req.params.dossierId;
    const payload = req.body || {};
    const { accessAllowed, record: existing, dossierRecord } = await readAuthorizedDossierRecord({
      appUser: req.appUser,
      requestedDossierId: dossierId,
      ensureDossierRecord,
      canAccessDossierRecord,
      queryAll,
      tableId: TABLES.observations,
      fields: FIELD_SETS.observations,
    });
    if (!accessAllowed) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }
    const mapFields = (payload) => ({
      dossier_id: field(dossierRecord, 'uuid_source'),
      dossiers_id: Number(dossierRecord.id),
      observation_equipements: nullableString(payload.observationEquipements),
      projet_souhait_usage: nullableString(payload.projetSouhaitUsage),
      resume_preconisations: nullableString(payload.resumePreconisations),
    });
    const fields = mapFields(payload);
    if (await saveConditionalSecondary(req, res, TABLES.observations,
      FIELD_SETS.observations, existing, fields, mapFields)) return;

    if (recoverSecondarySync(req, res, existing, fields, {
      observationEquipements: 'observation_equipements', projetSouhaitUsage: 'projet_souhait_usage',
      resumePreconisations: 'resume_preconisations',
    })) return;
    if (secondaryWriteConflict(req, res, existing)) return;
    const data = await saveSecondaryRecord(TABLES.observations, FIELD_SETS.observations, existing, fields);
    res.json({ success: true, error: null, data });
  } catch (error) {
    next(error);
  }
});

// Library details (title, image, tag) of each recommendation, as devices
// expect them: the stored snapshot only keeps identities and authored text.
const hydrateVisitRecommendationItems = (items, wikiLookup) => items.map((item) => {
  const matchedWikiItem = resolveRecommendationWikiItem(item, wikiLookup);
  if (!matchedWikiItem) {
    return {
      ...item,
      wikiImageUrl: absoluteUrl(item?.wikiImageUrl),
    };
  }
  return {
    ...item,
    wikiItemId: stringValue(matchedWikiItem.id),
    wikiTitle: stringValue(matchedWikiItem.title),
    wikiImageUrl: stringValue(matchedWikiItem.imageUrl),
    wikiTag: stringValue(matchedWikiItem.tags?.[0] || item?.wikiTag),
    wikiDescription: stringValue(matchedWikiItem.description),
  };
});

app.get('/api/visit-recommendations/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierRecord = await ensureDossierRecord(req.params.dossierId);
    if (!canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }

    const dossierId = field(dossierRecord, 'uuid_source');
    const snapshot = await (await getVisitRecommendationsSnapshotStore()).read(dossierId);
    let items = snapshot?.items || [];

    const wikiItems = await loadWikiLibrary();
    const wikiLookup = buildWikiRecommendationLookup(wikiItems);
    items = hydrateVisitRecommendationItems(items, wikiLookup);
    if (snapshot) {
      // A device that reads this revision may later publish from it.
      await visitRecommendationsRevisionHistory
        .record(String(dossierId), snapshot.revision, snapshot.items)
        .catch(() => {});
    }

    res.json({
      success: true,
      error: null,
      data: {
        items,
        revision: snapshot?.revision ?? null,
        snapshotExists: snapshot != null,
        updatedAt: snapshot?.updatedAt ?? null,
        serverTime: new Date().toISOString(),
      },
    });
  } catch (error) {
    next(error);
  }
});

app.put('/api/visit-recommendations/:dossierId', requireAuth, async (req, res, next) => {
  try {
    const dossierRecord = await ensureDossierRecord(req.params.dossierId);
    if (!canAccessDossierRecord(req.appUser, dossierRecord)) {
      res.status(403).json({ success: false, error: 'Accès interdit à ce dossier' });
      return;
    }

    const wikiItems = await loadWikiLibrary();
    const wikiLookup = buildWikiRecommendationLookup(wikiItems);
    const dossierId = field(dossierRecord, 'uuid_source');
    const result = await createVisitRecommendationsPublisher({
      store: await getVisitRecommendationsSnapshotStore(),
      // Builds that do not merge keep the behaviour they rely on: the list
      // that arrives replaces the stored one.
      preferLocal: true,
      // Lists edited on two devices are merged one recommendation at a time
      // for builds that apply the returned list. Off unless the flag is set.
      mergeConcurrent: VISIT_RECOMMENDATIONS_MERGE_ENABLED,
      history: visitRecommendationsRevisionHistory,
      // Every recommendation version that does not survive goes to the sync
      // archive first (no-op while AIDHABITAT_SYNC_ARCHIVE is off).
      archive: async (entries, context) => {
        await syncArchive.record(entries.map((entry) => ({
          field: `preconisation:${entry.id}`,
          previous: { reason: entry.reason, item: entry.lost },
          next: entry.kept,
          baseKnown: context.baseKnown,
        })), {
          source: 'visit_recommendations',
          tableId: VISIT_RECOMMENDATIONS_SNAPSHOT_TABLE_NAME,
          recordId: context.recordId,
          dossierId,
          beneficiaryId: field(dossierRecord, 'beneficiaire_id')
            || field(dossierRecord, 'patient_id') || null,
          writeId: context.writeId,
          actor: req.appUser?.email || req.appUser?.id || null,
        });
      },
      resolveWikiItem: async (wikiItemId) => resolveRecommendationWikiItem(
        { wikiItemId },
        wikiLookup,
      ),
    })({ dossierId, envelope: req.body });

    // Counts and ids only (no note text): enough to follow one publication.
    console.log('[visit-recommendations] publish', JSON.stringify({
      dossierId,
      from: req.body?.expectedRevision ?? null,
      to: result.snapshot?.revision ?? null,
      sent: Array.isArray(req.body?.items) ? req.body.items.length : null,
      removedIds: Array.isArray(req.body?.removedIds) ? req.body.removedIds : null,
      mergeAware: req.body?.merge === true,
      kept: result.snapshot?.items?.length ?? null,
      merged: Boolean(result.merged),
      replay: Boolean(result.replay),
    }));

    res.json({
      success: true,
      error: null,
      data: {
        ...result.snapshot,
        // A merged list can hold recommendations this device never had: it
        // gets the same library details as a read.
        ...(result.merged
          ? { items: hydrateVisitRecommendationItems(result.snapshot.items, wikiLookup) }
          : {}),
        merged: Boolean(result.merged),
        replay: result.replay,
        serverTime: new Date().toISOString(),
      },
    });
  } catch (error) {
    if (error instanceof VisitRecommendationsPublicationError) {
      res.status(error.status).json({
        success: false,
        error: error.code,
        serverTime: new Date().toISOString(),
        ...(error.observed ? { conflict: error.status === 409, remoteData: error.observed } : {}),
        ...(error.details ? { details: error.details } : {}),
      });
      return;
    }
    next(error);
  }
});

registerVisitAssistantRoutes(app, { requireAuth, ensureDossierRecord,
  canAccessDossierRecord, field, dataDir: DATA_DIR_PATH,
  applyResult: async job => appendVisitResultNotes({store:mobileSyncStore,job,
    metadata:await buildVisitRecommendationMetadata(await ensureDossierRecord(job.dossierId))}),
});

app.use(aiRouter);
app.use(dataRetentionRouter);

app.all(['/', '/openapi.json'], (req, res, next) => {
  if (!isApiOnlyPublicSurface(req)) {
    next();
    return;
  }
  res.status(404).json({
    success: false,
    error: 'Not Found',
  });
});

app.use(express.static(DIST_DIR_PATH, {
  etag: false,
  lastModified: false,
  setHeaders: (res) => {
    res.setHeader('Cache-Control', 'no-store, no-cache, must-revalidate');
    res.setHeader('Pragma', 'no-cache');
    res.setHeader('Expires', '0');
  },
}));

app.use(async (req, res, next) => {
  if (req.path.startsWith('/api') || req.path.startsWith('/uploads')) {
    res.status(404).json({
      success: false,
      error: 'Not Found',
    });
    return;
  }

  try {
    const fs = await import('node:fs/promises');
    await fs.access(DIST_INDEX_PATH);
    res.setHeader('Cache-Control', 'no-store, no-cache, must-revalidate');
    res.setHeader('Pragma', 'no-cache');
    res.setHeader('Expires', '0');
    res.sendFile(DIST_INDEX_PATH);
  } catch (error) {
    if (error?.code === 'ENOENT') {
      res.status(404).json({
        success: false,
        error: 'Not Found',
      });
      return;
    }
    next(error);
  }
});

app.use((error, _req, res, _next) => {
  if (['COLLECTION_CLIENT_UPGRADE_REQUIRED', 'DOCUMENT_IMPORT_ALREADY_EXISTS'].includes(error?.code)) {
    res.status(409).json({ success: false, error: error.code, message: error.message, fields: error.fields });
    return;
  }
  if (!res.locals?.noteRequestId) console.error('[nocodb-api]', error);
  else res.locals.noteErrorCode = safeNoteErrorCode(error?.code);
  const isMulterLimit = error?.name === 'MulterError' &&
    ['LIMIT_FILE_SIZE', 'LIMIT_FILE_COUNT', 'LIMIT_PART_COUNT'].includes(error?.code);
  const isBodyTooLarge = error?.type === 'entity.too.large';
  const statusCode = isMulterLimit || isBodyTooLarge
    ? 413
    : Number(error?.statusCode) || 500;
  const message = isMulterLimit
    ? 'Payload Too Large: trop de fichiers ou fichier trop volumineux'
    : statusCode >= 500
      ? 'Erreur serveur'
      : error instanceof Error ? error.message : 'Erreur inconnue';
  res.status(statusCode).json({
    success: false,
    error: message,
    ...(res.locals?.noteRequestId ? { requestId: res.locals.noteRequestId } : {}),
    ...(res.locals?.noteBackupReceipt ? { backupReceipt: res.locals.noteBackupReceipt } : {}),
    ...(res.locals?.noteBackupStatus ? { backupStatus: res.locals.noteBackupStatus } : {}),
  });
});

const isDirectExecution = process.argv[1]
  ? path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
  : false;

const warmupRuntime = async () => {
  try {
    await loadMemberRegistry({ forceRefresh: true });
  } catch (error) {
    console.warn('[auth] Initialisation registre échouée au démarrage, fallback local actif.', error);
  }
};

void warmupRuntime();

if (isDirectExecution) {
  // Fix 2026-05-15 : depuis Node 15+, une `unhandledRejection` ou une
  // `uncaughtException` crash le process par défaut. Pour le serveur
  // dev local, on veut au contraire la résilience : logger l'erreur et
  // garder le process up — sinon une seule promise rejection non
  // catchée dans un handler (ex: NocoDB timeout pendant un PATCH
  // logement, gzip échoué sur drawing_json, callNocoTool error) tue
  // le serveur silencieusement → l'utilisateur voit des bouquets
  // d'erreurs « Connection closed / Connection refused » côté Flutter
  // et doit manuellement relancer `node server/index.mjs`.
  //
  // En prod (Vercel Fluid), ces handlers ne s'attachent pas (le runtime
  // gère le cycle de vie ; `isDirectExecution` est false).
  process.on('unhandledRejection', (reason, promise) => {
    console.error('[FATAL] unhandledRejection — process KEPT alive');
    console.error('  Reason:', reason);
    console.error('  Promise:', promise);
  });
  process.on('uncaughtException', (error) => {
    console.error('[FATAL] uncaughtException — process KEPT alive');
    console.error('  Error:', error);
    if (error?.stack) console.error(error.stack);
  });

  const server = app.listen(port, () => {
    console.log(`[nocodb-api] listening on http://127.0.0.1:${port}`);
  });

  // Rattrapage Drive des anciens fichiers (copie seule, rien n'est effacé),
  // une minute après le démarrage pour ne pas gêner la reprise du trafic.
  if (isDriveOffloadEnabled() && isDriveBackfillEnabled()) {
    setTimeout(() => mobileSyncStore.startDriveBackfill(), 60_000).unref?.();
  }

  const shutdown = async () => {
    server.close();
    await closeMcpClient();
    process.exit(0);
  };

  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

export default app;

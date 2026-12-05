import { selectLegacyNoteAlias } from './noteLegacyAlias.mjs';
import crypto from 'node:crypto';
import { createNoteContentStore, noteContentOwner, NOTE_CONTENT_PREFIX, NOTE_CONTENT_MAX_BYTES, isNoteChunkKey } from './noteContentChunks.mjs';
import fs from 'node:fs/promises';
import process from 'node:process';
import { gzipSync, gunzipSync } from 'node:zlib';
import { createKeyedSerialExecutor } from './keyedSerialExecutor.mjs';

import { callNocoTool, requestConditionalNocodbRest } from './nocodbMcpClient.mjs';
import { createGoogleDriveClientFromEnv } from './googleDrive.mjs';
import { createDriveFolderResolver } from './driveFolders.mjs';
import { createDriveOffloader, DRIVE_DOCUMENT_FIELDS, hasDriveColumns, isDriveOffloadEnabled, summarizeOffloadResults } from './driveOffload.mjs';
import { notePageReadFields } from './notePageFields.mjs';
import { isIndependentNote, stampNoteInitialization, readNoteDrawing } from './independentNotes.mjs';

const syncRevisionField = 'app_sync_revision';
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export class NotePageMutationError extends Error {
  constructor(status, code, observed = null) {
    super(code);
    this.name = 'NotePageMutationError';
    this.status = status;
    this.statusCode = status;
    this.code = code;
    this.observed = observed;
  }
}

// ----- Compression du `drawing_json` au-delà de la limite NocoDB -----
//
// NocoDB plafonne le type `LongText` à 100 000 caractères. Les dessins
// riches (croquis « Contexte de vie → Médical », plans avant/après…)
// produisent un JSON `{strokes:[…], text:"…"}` qui dépasse 100k dès
// qu'on a beaucoup de traits → 422 ERR_INVALID_VALUE_FOR_FIELD.
//
// Stratégie : on gzip+base64 le contenu si sa longueur dépasse 80 000
// (marge), et on préfixe la chaîne stockée par `GZIP:` pour pouvoir la
// détecter à la lecture. Le préfixe est unique (un JSON valide ne
// commence pas par `GZIP:`), donc la détection est sans ambiguïté et
// rétrocompatible avec les enregistrements legacy non compressés.
//
// Côté client : zéro changement — `buildNotePagePayload` renvoie
// toujours du JSON clair (on décompresse avant d'envoyer).
const DRAWING_GZIP_PREFIX = 'GZIP:';
const DRAWING_COMPRESS_THRESHOLD = 80_000;

export const compressDrawingForStorage = (drawingJson) => {
  const raw = drawingJson == null ? '' : String(drawingJson);
  if (raw.length <= DRAWING_COMPRESS_THRESHOLD) return raw;
  try {
    const compressed = gzipSync(Buffer.from(raw, 'utf8'));
    const encoded = DRAWING_GZIP_PREFIX + compressed.toString('base64');
    if (encoded.length > 100000) {
      throw new NotePageMutationError(413, 'NOTE_PAGE_CONTENT_TOO_LARGE');
    }
    return encoded;
  } catch (err) {
    if (err instanceof NotePageMutationError) throw err;
    throw new NotePageMutationError(503, 'NOTE_PAGE_COMPRESSION_FAILED');
  }
};

export const decompressDrawingForRead = (stored) => {
  const raw = stored == null ? '' : String(stored);
  if (!raw.startsWith(DRAWING_GZIP_PREFIX)) return raw;
  try {
    const base64 = raw.slice(DRAWING_GZIP_PREFIX.length);
    return gunzipSync(Buffer.from(base64, 'base64')).toString('utf8');
  } catch (err) {
    // Never turn unreadable stored content into an empty note.
    throw new NotePageMutationError(503, 'NOTE_PAGE_DECOMPRESSION_FAILED');
  }
};

// Audit 2026-05-16 : `text_content` est un autre champ NocoDB LongText
// (limite 100k chars) qui peut déborder pour les ergos qui prennent
// des notes textuelles très longues. Même protection que `drawing_json` :
// gzip + préfixe au-delà de 80k chars. Helpers exposés en alias pour la
// clarté côté caller — l'implémentation est strictement identique.
const compressTextForStorage = compressDrawingForStorage;
const decompressTextForRead = decompressDrawingForRead;

export const assertNotePageWriteAllowed = ({ observedRevision, expectedRevision, writeId, matchesDesired }) => {
  if (observedRevision === writeId) {
    if (!matchesDesired) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_WRITE_ID_REUSED');
    }
    return 'replay';
  }
  if (observedRevision !== expectedRevision) {
    throw new NotePageMutationError(409, 'NOTE_PAGE_REVISION_CONFLICT');
  }
  return 'update';
};

export const sameNotePageIdentity = (recordFields, { patientId, scopeType, scopeId, tabKey, subTabKey, pageNumber }) =>
  stringValue(recordFields.beneficiaire_id) === stringValue(patientId)
  && stringValue(recordFields.scope_type || 'legacy') === stringValue(scopeType || 'legacy')
  && stringValue(recordFields.scope_id) === stringValue(scopeId)
  && stringValue(recordFields.tab_key) === stringValue(tabKey)
  && stringValue(recordFields.sub_tab_key) === stringValue(subTabKey)
  && Number(recordFields.page_number) === Number(pageNumber);

const DATA_DIR_URL = new URL('./data/', import.meta.url);
const DOCUMENTS_DIR_URL = new URL('./data/documents/', import.meta.url);
const DOCUMENT_STORE_URL = new URL('./data/documents-store.json', import.meta.url);
const NOTE_PAGES_STORE_URL = new URL('./data/note-pages-store.json', import.meta.url);

const asArray = (value) => Array.isArray(value) ? value : [];
const field = (record, name) => record?.fields?.[name];
const stringValue = (value) => value == null ? '' : String(value);
const forbiddenNotePageAccessError = () => Object.assign(
  new Error('Note hors bénéficiaire'),
  { statusCode: 403 },
);
const sameId = (left, right) => String(left || '') === String(right || '');
const safeParseJsonArray = (value) => {
  try {
    const parsed = JSON.parse(stringValue(value) || '[]');
    return asArray(parsed).map((entry) => String(entry));
  } catch {
    return [];
  }
};

const TABLE_NAMES = {
  documents: process.env.NOCODB_MOBILE_DOCUMENTS_TABLE_NAME || 'mobile_documents',
  documentChunks: process.env.NOCODB_MOBILE_DOCUMENT_CHUNKS_TABLE_NAME || 'mobile_document_chunks',
  notePages: process.env.NOCODB_MOBILE_NOTE_PAGES_TABLE_NAME || 'mobile_note_pages',
};
const REQUIRE_NOCODB_ON_SERVERLESS = String(
  process.env.MOBILE_SYNC_REQUIRE_NOCODB
  || (process.env.VERCEL ? '1' : '0'),
).trim() === '1';

const MAX_NOCODB_LONG_TEXT_LENGTH = 100000;
const DRIVE_OFFLOAD_DELAY_MS = 15_000;
const DOCUMENT_CONTENT_CHUNK_SIZE = 95000;

const previewDataUrlForStorage = (previewDataUrl) => {
  const raw = stringValue(previewDataUrl);
  if (raw.length <= MAX_NOCODB_LONG_TEXT_LENGTH) return raw;
  // La miniature est un cache visuel. Si elle dépasse la limite LongText
  // NocoDB, on la vide pour ne jamais faire échouer la sauvegarde réelle
  // de la note (`drawing_json` + `text_content`).
  return '';
};

// Every optional field written by upsertNotePage must be read back for its
// post-write confirmation and stable writeId replay.
export const MOBILE_SYNC_SCHEMA_SPEC = {
  documents: {
    tableName: TABLE_NAMES.documents,
    fields: [
      ['uuid_source', 'SingleLineText'],
      ['beneficiaire_id', 'SingleLineText'],
      ['dossier_id', 'SingleLineText'],
      ['beneficiaire_prenom', 'SingleLineText'],
      ['beneficiaire_nom', 'SingleLineText'],
      ['beneficiaire_nom_complet', 'SingleLineText'],
      ['dossier_libelle', 'SingleLineText'],
      ['client_document_id', 'SingleLineText'],
      ['titre', 'SingleLineText'],
      ['nom_fichier', 'SingleLineText'],
      ['mime_type', 'SingleLineText'],
      ['tags_json', 'LongText'],
      ['contenu_base64', 'LongText'],
      ['created_at', 'DateTime'],
      ['updated_at', 'DateTime'],
    ],
  },
  documentChunks: {
    tableName: TABLE_NAMES.documentChunks,
    fields: [
      ['uuid_source', 'SingleLineText'],
      ['document_uuid_source', 'SingleLineText'],
      ['beneficiaire_id', 'SingleLineText'],
      ['dossier_id', 'SingleLineText'],
      ['beneficiaire_prenom', 'SingleLineText'],
      ['beneficiaire_nom', 'SingleLineText'],
      ['beneficiaire_nom_complet', 'SingleLineText'],
      ['dossier_libelle', 'SingleLineText'],
      ['chunk_index', 'Number'],
      ['chunk_base64', 'LongText'],
      ['updated_at', 'DateTime'],
    ],
  },
  notePages: {
    tableName: TABLE_NAMES.notePages,
    fields: [
      ['uuid_source', 'SingleLineText'],
      ['beneficiaire_id', 'SingleLineText'],
      ['dossier_id', 'SingleLineText'],
      ['beneficiaire_prenom', 'SingleLineText'],
      ['beneficiaire_nom', 'SingleLineText'],
      ['beneficiaire_nom_complet', 'SingleLineText'],
      ['dossier_libelle', 'SingleLineText'],
      ['scope_type', 'SingleLineText'],
      ['scope_id', 'SingleLineText'],
      ['tab_key', 'SingleLineText'],
      ['sub_tab_key', 'SingleLineText'],
      ['page_number', 'Number'],
      ['text_content', 'LongText'],
      ['drawing_json', 'LongText'],
      ['preview_data_url', 'LongText'],
      ['preview_url', 'SingleLineText'],
      ['layout_kind', 'SingleLineText'],
      // Phase d'un dessin Plans : 'avant' ou 'apres' (null pour les
      // notes hors onglet Plans). Utilisé par le générateur de
      // rapport PDF pour décider dans quel emplacement (page 9 ou
      // page 10) le dessin est injecté.
      ['plan_phase', 'SingleLineText'],
      [syncRevisionField, 'SingleLineText'],
      ['updated_at', 'DateTime'],
    ],
  },
};

const splitBase64IntoChunks = (base64) => {
  const normalized = stringValue(base64);
  if (!normalized) return [];

  const chunks = [];
  for (let index = 0; index < normalized.length; index += DOCUMENT_CONTENT_CHUNK_SIZE) {
    chunks.push(normalized.slice(index, index + DOCUMENT_CONTENT_CHUNK_SIZE));
  }
  return chunks;
};

const normalizeBeneficiaryMetadata = (metadata = {}) => {
  const patientFirstName = stringValue(metadata.patientFirstName).trim();
  const patientLastName = stringValue(metadata.patientLastName).trim();
  const patientDisplayName = stringValue(metadata.patientDisplayName).trim()
    || [patientFirstName, patientLastName].filter(Boolean).join(' ').trim();
  const dossierLabel = stringValue(metadata.dossierLabel).trim()
    || patientDisplayName
    || stringValue(metadata.dossierId).trim();

  return {
    patientFirstName,
    patientLastName,
    patientDisplayName,
    dossierLabel,
  };
};

const applyBeneficiaryMetadataToNotePage = (notePage, metadata = {}) => {
  const beneficiary = normalizeBeneficiaryMetadata({
    patientFirstName: metadata.patientFirstName ?? notePage?.patientFirstName,
    patientLastName: metadata.patientLastName ?? notePage?.patientLastName,
    patientDisplayName: metadata.patientDisplayName ?? notePage?.patientDisplayName,
    dossierLabel: metadata.dossierLabel ?? notePage?.dossierLabel,
    dossierId: metadata.dossierId ?? notePage?.dossierId,
  });

  return {
    ...notePage,
    patientFirstName: beneficiary.patientFirstName,
    patientLastName: beneficiary.patientLastName,
    patientDisplayName: beneficiary.patientDisplayName,
    dossierLabel: beneficiary.dossierLabel,
  };
};

const latestRecord = (records) => {
  const sorted = [...records].sort((a, b) => {
    const aDate = new Date(field(a, 'updated_at') || field(a, 'created_at') || 0).getTime();
    const bDate = new Date(field(b, 'updated_at') || field(b, 'created_at') || 0).getTime();
    if (aDate !== bDate) return bDate - aDate;
    return Number(b.id) - Number(a.id);
  });
  return sorted[0];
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

const safeFileName = (value, fallback = 'document.bin') => {
  const normalized = String(value || '')
    .trim()
    .replace(/[/\\?%*:|"<>]+/g, '-')
    .replace(/\s+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '');
  return normalized || fallback;
};

const inferMimeTypeFromFileName = (fileName) => {
  const extension = String(fileName || '').trim().split('.').pop()?.toLowerCase() || '';
  return ({
    jpg: 'image/jpeg',
    jpeg: 'image/jpeg',
    png: 'image/png',
    webp: 'image/webp',
    gif: 'image/gif',
    bmp: 'image/bmp',
    svg: 'image/svg+xml',
    pdf: 'application/pdf',
  })[extension] || 'application/octet-stream';
};

const inferExtensionFromMimeType = (mimeType) => ({
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
  'image/gif': 'gif',
  'application/pdf': 'pdf',
})[String(mimeType || '').trim().toLowerCase()] || 'bin';

const normalizeMimeType = (mimeType, fileName) => {
  const normalized = String(mimeType || '').trim().toLowerCase();
  if (!normalized || normalized === 'application/octet-stream') {
    return inferMimeTypeFromFileName(fileName);
  }
  return normalized;
};

const decodeBase64FilePayload = ({ contentBase64, mimeType, fileName }) => {
  const rawValue = String(contentBase64 || '').trim();
  if (!rawValue) {
    throw new Error('Contenu fichier manquant');
  }

  const dataUrlMatch = rawValue.match(/^data:([^;]+);base64,(.+)$/);
  const resolvedMimeType = normalizeMimeType(
    dataUrlMatch?.[1]?.toLowerCase() || mimeType,
    fileName,
  );
  const base64Payload = dataUrlMatch?.[2] || rawValue;
  const buffer = Buffer.from(base64Payload, 'base64');

  if (buffer.length === 0) {
    throw new Error('Contenu fichier invalide');
  }

  return {
    mimeType: resolvedMimeType,
    buffer,
    base64: base64Payload,
  };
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

const syncLocalNotePagesBeneficiaryMetadata = async (patientId, metadata = {}) => {
  const store = await readNotePagesStore();
  let changed = false;
  store.notePages = store.notePages.map((notePage) => {
    if (String(notePage.patientId) !== String(patientId)) {
      return notePage;
    }
    const nextNotePage = applyBeneficiaryMetadataToNotePage(notePage, metadata);
    if (
      nextNotePage.patientFirstName !== notePage.patientFirstName
      || nextNotePage.patientLastName !== notePage.patientLastName
      || nextNotePage.patientDisplayName !== notePage.patientDisplayName
      || nextNotePage.dossierLabel !== notePage.dossierLabel
    ) {
      changed = true;
    }
    return nextNotePage;
  });

  if (changed) {
    await writeNotePagesStore(store);
  }
};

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

const createRecord = async (tableId, fields) => {
  const payload = await callNocoTool('createRecords', {
    tableId,
    records: [{ fields }],
  });

  return asArray(payload).at(0) || asArray(payload?.records).at(0);
};

const updateRecord = async (tableId, id, fields) => {
  await callNocoTool('updateRecords', {
    tableId,
    records: [{ id: String(id), fields }],
  });
};

const deleteRecord = async (tableId, id) => {
  await callNocoTool('deleteRecords', {
    tableId,
    records: [{ id: String(id) }],
  });
};

const discoverMobileSyncTables = async () => {
  const payload = await callNocoTool('getTablesList');
  const tables = asArray(payload);
  const documentsTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.documents.toLowerCase());
  const documentChunksTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.documentChunks.toLowerCase());
  const notePagesTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.notePages.toLowerCase());

  if (!documentsTable || !documentChunksTable || !notePagesTable) {
    return null;
  }

  return {
    documentsTableId: String(documentsTable.id),
    documentChunksTableId: String(documentChunksTable.id),
    notePagesTableId: String(notePagesTable.id),
  };
};

const discoverMobileSyncTablesDetailed = async () => {
  const payload = await callNocoTool('getTablesList');
  const tables = asArray(payload);
  const documentsTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.documents.toLowerCase()) || null;
  const documentChunksTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.documentChunks.toLowerCase()) || null;
  const notePagesTable = tables.find((table) => String(table.title).trim().toLowerCase() === TABLE_NAMES.notePages.toLowerCase()) || null;

  return {
    documentsTable,
    documentChunksTable,
    notePagesTable,
  };
};

const listDocumentChunks = async (documentChunksTableId, documentId) => {
  if (isNoteChunkKey(documentId)) throw new Error('Reserved note content namespace');
  const records = await queryAll(documentChunksTableId, {
    fields: ['document_uuid_source', 'chunk_index', 'chunk_base64', 'updated_at'],
    where: `(document_uuid_source,eq,${JSON.stringify(String(documentId))})`,
  });

  return records.sort((a, b) => Number(field(a, 'chunk_index')) - Number(field(b, 'chunk_index')));
};

const replaceDocumentChunks = async (documentChunksTableId, documentId, chunks, metadata = {}) => {
  const existingChunks = await listDocumentChunks(documentChunksTableId, documentId);
  const beneficiary = normalizeBeneficiaryMetadata(metadata);
  const now = new Date().toISOString();

  // Parallélisation deletes + creates : avant ce fix, les boucles for-await
  // séquentielles faisaient 42 round-trips × ~300ms = ~13s pour un PDF
  // de 3 MB (84 round-trips si remplacement = ~25s). Plus la génération
  // PDF + l'embed des photos visite, ça dépassait les 60s du Vercel
  // Hobby → timeout puis retry → l'utilisateur voyait sa génération
  // « tourner » 3+ minutes. Demande utilisateur 2026-04-29 : « la
  // génération de mon document met plus de 3 minutes ».
  //
  // Avec Promise.all, on a la même latence par appel mais N appels en
  // parallèle = 1 round-trip total (~300ms). Speedup ~40× pour un PDF
  // typique. NocoDB tient la charge sans soucis (testé jusqu'à 100
  // requêtes parallèles dans nos sessions de tooling).
  await Promise.all(
    existingChunks.map((chunkRecord) =>
      deleteRecord(documentChunksTableId, chunkRecord.id),
    ),
  );

  await Promise.all(
    chunks.map((chunk, index) =>
      createRecord(documentChunksTableId, {
        uuid_source: crypto.randomUUID(),
        document_uuid_source: String(documentId),
        beneficiaire_id: stringValue(metadata.patientId),
        dossier_id: stringValue(metadata.dossierId) || null,
        beneficiaire_prenom: beneficiary.patientFirstName,
        beneficiaire_nom: beneficiary.patientLastName,
        beneficiaire_nom_complet: beneficiary.patientDisplayName,
        dossier_libelle: beneficiary.dossierLabel,
        chunk_index: index,
        chunk_base64: chunk,
        updated_at: now,
      }),
    ),
  );
};

const deleteDocumentChunks = async (documentChunksTableId, documentId) => {
  const existingChunks = await listDocumentChunks(documentChunksTableId, documentId);
  await Promise.all(existingChunks.map((chunkRecord) =>
    deleteRecord(documentChunksTableId, chunkRecord.id),
  ));
};

const createDocumentChunks = async (documentChunksTableId, documentId, chunks, metadata = {}) => {
  if (isNoteChunkKey(documentId)) throw new Error('Reserved note content namespace');
  const beneficiary = normalizeBeneficiaryMetadata(metadata);
  const now = new Date().toISOString();
  await Promise.all(
    chunks.map((chunk, index) =>
      createRecord(documentChunksTableId, {
        uuid_source: crypto.randomUUID(),
        document_uuid_source: String(documentId),
        beneficiaire_id: stringValue(metadata.patientId),
        dossier_id: stringValue(metadata.dossierId) || null,
        beneficiaire_prenom: beneficiary.patientFirstName,
        beneficiaire_nom: beneficiary.patientLastName,
        beneficiaire_nom_complet: beneficiary.patientDisplayName,
        dossier_libelle: beneficiary.dossierLabel,
        chunk_index: index,
        chunk_base64: chunk,
        updated_at: now,
      }),
    ),
  );
};

const listChunkDocumentIdsForPatient = async (documentChunksTableId, patientId) => {
  const chunks = await queryAll(documentChunksTableId, {
    fields: ['document_uuid_source', 'beneficiaire_id'],
    where: `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`,
  });
  return new Set(chunks.map((chunk) => stringValue(field(chunk, 'document_uuid_source'))).filter((id) => id && !isNoteChunkKey(id)));
};

const buildDocumentPayload = (document, absoluteUrl, mode) => {
  const contentPath = mode === 'nocodb'
    ? `/api/mobile-documents/${encodeURIComponent(document.id)}/content`
    : document.relativeUrl;

  return {
    id: document.id,
    patientId: document.patientId,
    dossierId: document.dossierId || null,
    // `clientDocumentId` = the local ID Flutter assigned when creating
    // the doc offline (e.g. `doc_<timestamp>`). Flutter uses it to match
    // a remote row back to its local SQLite row on merge — without this,
    // every sync round-trip creates a duplicate row until the local copy
    // is deleted.
    clientDocumentId: stringValue(document.clientDocumentId),
    patientFirstName: stringValue(document.patientFirstName),
    patientLastName: stringValue(document.patientLastName),
    patientDisplayName: stringValue(document.patientDisplayName),
    dossierLabel: stringValue(document.dossierLabel),
    title: document.title,
    fileName: document.fileName,
    mimeType: normalizeMimeType(document.mimeType, document.fileName),
    tags: asArray(document.tags).map((tag) => String(tag)),
    createdAt: document.createdAt,
    updatedAt: document.updatedAt,
    remotePath: contentPath,
    publicUrl: absoluteUrl(contentPath),
    // Lien Google Drive une fois le fichier rangé dans le dossier du client.
    // La prévisualisation de l'app continue de passer par publicUrl.
    ...(document.driveUrl ? { driveUrl: stringValue(document.driveUrl) } : {}),
  };
};

const hasReportTag = (tags) => asArray(tags).some(
  (tag) => stringValue(tag).trim().toLowerCase() === 'rapport',
);

const buildNotePagePayload = (notePage, absoluteUrl) => ({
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
  previewUrl: stringValue(notePage.previewUrl) || absoluteUrl(`/public/note-pages/${encodeURIComponent(notePage.id)}/preview`),
  layoutKind: stringValue(notePage.layoutKind) || 'freeform',
  // 'avant' / 'apres' / null — voir notePages.fields. Côté client
  // c'est exposé tel quel ; le générateur de rapport PDF s'en sert
  // pour distinguer les emplacements page 9 vs page 10.
  planPhase: notePage.planPhase || null,
  revision: notePage.revision || null,
  updatedAt: notePage.updatedAt,
  remotePath: `note-pages/${notePage.patientId}/${notePage.scopeType || 'legacy'}/${notePage.scopeId || notePage.dossierId || notePage.patientId}/${notePage.tabKey}/${stringValue(notePage.subTabKey) || 'general'}/${Number(notePage.pageNumber) || 0}`,
  remoteUrl: absoluteUrl(`/api/note-pages/${encodeURIComponent(notePage.patientId)}?scopeType=${encodeURIComponent(notePage.scopeType || 'legacy')}&scopeId=${encodeURIComponent(notePage.scopeId || notePage.dossierId || notePage.patientId)}&tabKey=${encodeURIComponent(notePage.tabKey)}&subTabKey=${encodeURIComponent(stringValue(notePage.subTabKey) || 'general')}&pageNumber=${Number(notePage.pageNumber) || 0}`),
});

const localDocumentFileUrl = (document) => {
  const relativeUrl = stringValue(document?.relativeUrl).trim();
  if (!relativeUrl) return null;
  const relativePath = relativeUrl.replace(/^\/uploads\/documents\//, '');
  return new URL(relativePath, DOCUMENTS_DIR_URL);
};

const createLocalStoreAdapter = ({ absoluteUrl }) => ({
  mode: 'local',

  async listDocumentsByPatient(patientId, filters = {}) {
    const store = await readDocumentStore();
    return store.documents
      .filter((document) => String(document.patientId) === String(patientId))
      .filter((document) => !filters.dossierId || String(document.dossierId || '') === String(filters.dossierId))
      .sort((a, b) => new Date(b.updatedAt || b.createdAt || 0).getTime() - new Date(a.updatedAt || a.createdAt || 0).getTime())
      .map((document) => buildDocumentPayload(document, absoluteUrl, 'local'));
  },

  async getDocumentById(documentId) {
    const store = await readDocumentStore();
    const document = store.documents.find((entry) => String(entry.id) === String(documentId));
    return document ? buildDocumentPayload(document, absoluteUrl, 'local') : null;
  },

  async upsertDocument({ patientId, dossierId, documentLocalId, title, fileName, mimeType, tags, contentBase64 }) {
    const { mimeType: resolvedMimeType, buffer } = decodeBase64FilePayload({ contentBase64, mimeType, fileName });
    if (buffer.length > 15 * 1024 * 1024) {
      throw new Error('Fichier trop volumineux');
    }

    const store = await readDocumentStore();
    const existing = documentLocalId
      ? store.documents.find((document) =>
        String(document.patientId) === String(patientId)
        && String(document.clientDocumentId || '') === String(documentLocalId))
      : undefined;

    if (existing) {
      return buildDocumentPayload(existing, absoluteUrl, 'local');
    }

    const extension = inferExtensionFromMimeType(resolvedMimeType);
    let safeRequestedName = safeFileName(fileName || title, `document.${extension}`);
    if (!/\.[a-z0-9]{1,8}$/i.test(safeRequestedName)) {
      safeRequestedName = `${safeRequestedName}.${extension}`;
    }

    const patientDirName = safeSlug(patientId, 'patient');
    const patientDirUrl = new URL(`${patientDirName}/`, DOCUMENTS_DIR_URL);
    await fs.mkdir(patientDirUrl, { recursive: true });
    const storedFileName = `${Date.now()}-${safeRequestedName}`;
    const fileUrl = new URL(storedFileName, patientDirUrl);
    await fs.writeFile(fileUrl, buffer);

    const now = new Date().toISOString();
    const document = {
      id: crypto.randomUUID(),
      clientDocumentId: documentLocalId || null,
      patientId,
      dossierId: dossierId || null,
      title,
      fileName: safeRequestedName,
      mimeType: resolvedMimeType,
      tags: tags.length > 0 ? tags : ['Autre'],
      relativeUrl: `/uploads/documents/${patientDirName}/${storedFileName}`,
      createdAt: now,
      updatedAt: now,
    };

    store.documents.push(document);
    await writeDocumentStore(store);
    return buildDocumentPayload(document, absoluteUrl, 'local');
  },

  async updateDocument(documentId, updates = {}) {
    const store = await readDocumentStore();
    const existingIndex = store.documents.findIndex((document) => String(document.id) === String(documentId));
    if (existingIndex < 0) {
      return null;
    }

    const existing = store.documents[existingIndex];
    const currentFileName = stringValue(existing.fileName) || 'document.bin';
    const extension = currentFileName.includes('.')
      ? currentFileName.split('.').pop()
      : '';
    const nextTitle = stringValue(updates.title).trim() || stringValue(existing.title) || currentFileName.replace(/\.[^.]+$/, '') || 'Document';
    const nextFileName = extension
      ? `${nextTitle}.${extension}`
      : nextTitle;

    store.documents[existingIndex] = {
      ...existing,
      title: nextTitle,
      fileName: nextFileName,
      tags: asArray(updates.tags).length > 0 ? asArray(updates.tags).map((tag) => String(tag)) : asArray(existing.tags),
      updatedAt: new Date().toISOString(),
    };

    await writeDocumentStore(store);
    return buildDocumentPayload(store.documents[existingIndex], absoluteUrl, 'local');
  },

  async deleteDocument(documentId) {
    const store = await readDocumentStore();
    const existingIndex = store.documents.findIndex((document) => String(document.id) === String(documentId));
    if (existingIndex < 0) {
      return false;
    }

    const [removed] = store.documents.splice(existingIndex, 1);
    await writeDocumentStore(store);

    const fileUrl = localDocumentFileUrl(removed);
    if (fileUrl) {
      await fs.unlink(fileUrl).catch(() => undefined);
    }

    return true;
  },

  async listNotePagesByPatient(patientId, filters = {}) {
    const store = await readNotePagesStore();
    return store.notePages
      .filter((notePage) => String(notePage.patientId) === String(patientId))
      .filter((notePage) => !filters.scopeType || String(notePage.scopeType || 'legacy') === String(filters.scopeType))
      .filter((notePage) => !filters.scopeId || String(notePage.scopeId || notePage.dossierId || notePage.patientId) === String(filters.scopeId))
      .filter((notePage) => !filters.tabKey || String(notePage.tabKey) === String(filters.tabKey))
      .filter((notePage) => !filters.subTabKey || String(notePage.subTabKey || '') === String(filters.subTabKey))
      .filter((notePage) => filters.pageNumber == null || Number(notePage.pageNumber) === Number(filters.pageNumber))
      .sort((a, b) => Number(a.pageNumber) - Number(b.pageNumber))
      .map((notePage) => buildNotePagePayload(notePage, absoluteUrl));
  },

  async getNotePageById(notePageId, { metadataOnly = false } = {}) {
    const store = await readNotePagesStore();
    const notePage = store.notePages.find((entry) => String(entry.id) === String(notePageId));
    if (metadataOnly && notePage) return { id: notePage.id, patientId: notePage.patientId };
    return notePage ? buildNotePagePayload(notePage, absoluteUrl) : null;
  },

  async createNotePage({ patientId, dossierId, scopeType, scopeId, tabKey, subTabKey, layoutKind, patientFirstName, patientLastName, patientDisplayName, dossierLabel }) {
    const store = await readNotePagesStore();
    const now = new Date().toISOString();
    const beneficiary = normalizeBeneficiaryMetadata({ patientFirstName, patientLastName, patientDisplayName, dossierLabel, dossierId });
    store.notePages = store.notePages.map((existingNotePage) => (
      String(existingNotePage.patientId) === String(patientId)
        ? applyBeneficiaryMetadataToNotePage(existingNotePage, { ...beneficiary, dossierId })
        : existingNotePage
    ));
    const matchingPages = store.notePages.filter((notePage) =>
      String(notePage.patientId) === String(patientId)
      && String(notePage.scopeType || 'legacy') === String(scopeType || 'legacy')
      && String(notePage.scopeId || notePage.dossierId || notePage.patientId) === String(scopeId || dossierId || patientId)
      && String(notePage.tabKey) === String(tabKey)
      && String(notePage.subTabKey || '') === String(subTabKey || ''));
    const pageNumber = matchingPages.length === 0
      ? 0
      : Math.max(...matchingPages.map((notePage) => Number(notePage.pageNumber) || 0)) + 1;

    const notePageId = crypto.randomUUID();
    const notePage = {
      id: notePageId,
      patientId,
      dossierId: dossierId || null,
      patientFirstName: beneficiary.patientFirstName,
      patientLastName: beneficiary.patientLastName,
      patientDisplayName: beneficiary.patientDisplayName,
      dossierLabel: beneficiary.dossierLabel,
      scopeType: scopeType || 'legacy',
      scopeId: scopeId || dossierId || patientId,
      tabKey,
      subTabKey: stringValue(subTabKey),
      pageNumber,
      textContent: '',
      drawingJson: '',
      previewDataUrl: '',
      previewUrl: absoluteUrl(`/public/note-pages/${encodeURIComponent(notePageId)}/preview`),
      layoutKind: layoutKind || 'freeform',
      updatedAt: now,
    };

    store.notePages.push(notePage);
    await writeNotePagesStore(store);
    return buildNotePagePayload(notePage, absoluteUrl);
  },

  async upsertNotePage({
    notePageId,
    patientId,
    dossierId,
    patientFirstName,
    patientLastName,
    patientDisplayName,
    dossierLabel,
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
  }) {
    const store = await readNotePagesStore();
    const now = new Date().toISOString();
    const beneficiary = normalizeBeneficiaryMetadata({ patientFirstName, patientLastName, patientDisplayName, dossierLabel, dossierId });
    store.notePages = store.notePages.map((existingNotePage) => (
      String(existingNotePage.patientId) === String(patientId)
        ? applyBeneficiaryMetadataToNotePage(existingNotePage, { ...beneficiary, dossierId })
        : existingNotePage
    ));
    if (notePageId) {
      const noteWithSameId = store.notePages.find((notePage) => sameId(notePage.id, notePageId));
      if (noteWithSameId && !sameId(noteWithSameId.patientId, patientId)) {
        throw forbiddenNotePageAccessError();
      }
    }

    const existingIndex = store.notePages.findIndex((notePage) =>
      notePageId
        ? sameId(notePage.id, notePageId) && sameId(notePage.patientId, patientId)
        : (
        String(notePage.patientId) === String(patientId)
        && String(notePage.scopeType || 'legacy') === String(scopeType || 'legacy')
        && String(notePage.scopeId || notePage.dossierId || notePage.patientId) === String(scopeId || dossierId || patientId)
        && String(notePage.tabKey) === String(tabKey)
        && String(notePage.subTabKey || '') === String(subTabKey || '')
        && Number(notePage.pageNumber) === Number(pageNumber)
      ));

    const resolvedNotePageId = existingIndex >= 0
      ? store.notePages[existingIndex].id
      : (stringValue(notePageId) || crypto.randomUUID());

    drawingJson = stampNoteInitialization({ tabKey, pageNumber, drawingJson });

    const notePage = {
      id: resolvedNotePageId,
      patientId,
      dossierId: dossierId || null,
      patientFirstName: beneficiary.patientFirstName,
      patientLastName: beneficiary.patientLastName,
      patientDisplayName: beneficiary.patientDisplayName,
      dossierLabel: beneficiary.dossierLabel,
      scopeType: scopeType || 'legacy',
      scopeId: scopeId || dossierId || patientId,
      tabKey,
      subTabKey: stringValue(subTabKey),
      pageNumber,
      textContent: stringValue(textContent),
      drawingJson,
      previewDataUrl: previewDataUrlForStorage(previewDataUrl),
      previewUrl: absoluteUrl(`/public/note-pages/${encodeURIComponent(resolvedNotePageId)}/preview`),
      layoutKind: layoutKind || 'freeform',
      // 'avant' / 'apres' / null — voir mobileSyncStore.notePages.fields.
      planPhase: planPhase || null,
      updatedAt: now,
    };

    if (existingIndex >= 0) {
      store.notePages[existingIndex] = notePage;
    } else {
      store.notePages.push(notePage);
    }
    await writeNotePagesStore(store);
    return buildNotePagePayload(notePage, absoluteUrl);
  },

  async deleteNotePage(notePageId, expectedPatientId = null) {
    const store = await readNotePagesStore();
    const existingIndex = store.notePages.findIndex((notePage) => String(notePage.id) === String(notePageId));
    if (existingIndex < 0) {
      return false;
    }
    if (expectedPatientId && !sameId(store.notePages[existingIndex].patientId, expectedPatientId)) {
      throw forbiddenNotePageAccessError();
    }
    store.notePages.splice(existingIndex, 1);
    await writeNotePagesStore(store);
    return true;
  },

  async syncNotePagesBeneficiaryMetadata(patientId, metadata = {}) {
    await syncLocalNotePagesBeneficiaryMetadata(patientId, metadata);
    const store = await readNotePagesStore();
    return store.notePages
      .filter((notePage) => String(notePage.patientId) === String(patientId))
      .map((notePage) => buildNotePagePayload(notePage, absoluteUrl));
  },

  async getDocumentContent(documentId) {
    const store = await readDocumentStore();
    const document = store.documents.find((entry) => String(entry.id) === String(documentId));
    if (!document?.relativeUrl) return null;
    const relativePath = document.relativeUrl.replace(/^\/uploads\/documents\//, '');
    const fileUrl = new URL(relativePath, DOCUMENTS_DIR_URL);
    const buffer = await fs.readFile(fileUrl);
    return {
      patientId: document.patientId,
      fileName: document.fileName,
      mimeType: normalizeMimeType(document.mimeType, document.fileName),
      buffer,
    };
  },
});

const defaultStoreIO = { queryAll, createRecord, updateRecord, deleteRecord,
  callNocoTool, requestConditionalNocodbRest };
// Process-local protection only. Multiple writers need a distributed uniqueness gate.
const serializeNoteWrite = createKeyedSerialExecutor();
const serializeMandateImport = createKeyedSerialExecutor();
// Google Drive : créé à la demande depuis les variables d'environnement.
// Sans identifiants Google, `drive` vaut null et rien ne change.
let defaultDriveDeps;
export const getDefaultDriveDeps = () => {
  if (defaultDriveDeps !== undefined) return defaultDriveDeps;
  try {
    const drive = createGoogleDriveClientFromEnv(process.env);
    defaultDriveDeps = drive ? {
      drive,
      resolveFolders: process.env.AIRTABLE_TOKEN
        ? createDriveFolderResolver({ token: process.env.AIRTABLE_TOKEN })
        : async () => null,
    } : null;
  } catch (error) {
    console.error('[drive] configuration Google Drive invalide :', error?.message || error);
    defaultDriveDeps = null;
  }
  return defaultDriveDeps;
};

export const createNocodbStoreAdapter = ({ absoluteUrl, documentsTableId, documentChunksTableId,
  notePagesTableId, preferLocal = false, io = defaultStoreIO, driveDeps = getDefaultDriveDeps() }) => {
  const { queryAll, createRecord, updateRecord, deleteRecord,
    callNocoTool, requestConditionalNocodbRest } = io;
  let documentFieldNamesPromise = null;
  const getDocumentFieldNames = async () => {
    if (!documentFieldNamesPromise) {
      documentFieldNamesPromise = callNocoTool('getTableSchema', { tableId: String(documentsTableId) })
        .then((schema) => new Set(asArray(schema?.fields).map((entry) => stringValue(entry?.title)).filter(Boolean)))
        .catch(() => { documentFieldNamesPromise = null; return new Set(); });
    }
    return documentFieldNamesPromise;
  };
  const driveColumnsReady = async () => Boolean(driveDeps) && hasDriveColumns(await getDocumentFieldNames());
  // Ajoute à mobile_documents les colonnes drive_* manquantes (ajout seul,
  // aucune donnée modifiée). Appelé uniquement quand la copie Drive est
  // activée (DRIVE_OFFLOAD_ENABLED), une fois par démarrage.
  let ensureDriveColumnsPromise = null;
  const ensureDriveColumns = () => {
    if (!ensureDriveColumnsPromise) {
      ensureDriveColumnsPromise = (async () => {
        const existing = await getDocumentFieldNames();
        if (existing.size === 0) throw new Error('Schéma mobile_documents illisible');
        const missing = DRIVE_DOCUMENT_FIELDS.filter(([name]) => !existing.has(name));
        for (const [name, uidt] of missing) {
          await requestConditionalNocodbRest({
            method: 'POST',
            path: `/api/v2/meta/tables/${encodeURIComponent(String(documentsTableId))}/columns`,
            body: { title: name, column_name: name, uidt },
          });
          console.info(`[drive] colonne ${name} ajoutée à mobile_documents`);
        }
        documentFieldNamesPromise = null;
        return missing.map(([name]) => name);
      })().catch((error) => {
        ensureDriveColumnsPromise = null;
        documentFieldNamesPromise = null;
        throw error;
      });
    }
    return ensureDriveColumnsPromise;
  };
  const driveOffloader = driveDeps ? createDriveOffloader({
    queryAll, updateRecord, deleteRecord, documentsTableId, documentChunksTableId,
    drive: driveDeps.drive, resolveFolders: driveDeps.resolveFolders, getDocumentFieldNames,
  }) : null;
  const noteContent = createNoteContentStore({ tableId: documentChunksTableId,
    queryAll, createRecord, inlineEncode: compressDrawingForStorage, inlineDecode: decompressDrawingForRead });
  const readContent = (record, kind, maxBytes) => noteContent.read(field(record, kind), noteContentOwner({
    patientId: field(record, 'beneficiaire_id'), dossierId: field(record, 'dossier_id'),
    scopeType: field(record, 'scope_type'), scopeId: field(record, 'scope_id'),
    tabKey: field(record, 'tab_key'), subTabKey: field(record, 'sub_tab_key'),
    pageNumber: field(record, 'page_number'),
  }, kind), maxBytes);
  const readPageContent = async (record, remaining = NOTE_CONTENT_MAX_BYTES) => {
    const budget = Math.min(NOTE_CONTENT_MAX_BYTES, remaining);
    const textContent = await readContent(record, 'text_content', budget);
    const drawingJson = await readContent(record, 'drawing_json', budget - Buffer.byteLength(textContent));
    return { textContent, drawingJson };
  };
  let notePageFieldNamesPromise = null;

  const getNotePageFieldNames = async () => {
    if (!notePageFieldNamesPromise) {
      notePageFieldNamesPromise = callNocoTool('getTableSchema', { tableId: String(notePagesTableId) })
        .then((schema) => {
          const fieldNames = asArray(schema?.fields)
            .map((entry) => stringValue(entry?.title))
            .filter(Boolean);
          return new Set(fieldNames);
        })
        .catch(() => new Set());
    }
    return notePageFieldNamesPromise;
  };

  const supportsNotePageField = async (fieldName) => {
    const fieldNames = await getNotePageFieldNames();
    return fieldNames.has(String(fieldName));
  };

  const getNotePageFields = async () => {
    return notePageReadFields(await getNotePageFieldNames());
  };

  const notePageIdentityWhere = ({
    patientId,
    scopeType,
    scopeId,
    tabKey,
    subTabKey,
    pageNumber,
  }) => (
    `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`
    + `~and(scope_type,eq,${JSON.stringify(String(scopeType || 'legacy'))})`
    + `~and(scope_id,eq,${JSON.stringify(String(scopeId || patientId))})`
    + `~and(tab_key,eq,${JSON.stringify(String(tabKey))})`
    + `~and(sub_tab_key,eq,${JSON.stringify(String(subTabKey || ''))})`
    + `~and(page_number,eq,${Number(pageNumber) || 0})`
  );

  const dedupeNotePages = (notePages) => {
    const byIdentity = new Map();
    notePages.forEach((notePage) => {
      const identityKey = [
        stringValue(notePage.patientId),
        stringValue(notePage.scopeType || 'legacy'),
        stringValue(notePage.scopeId || notePage.dossierId || notePage.patientId),
        stringValue(notePage.tabKey),
        stringValue(notePage.subTabKey),
        Number(notePage.pageNumber) || 0,
      ].join('::');
      const existing = byIdentity.get(identityKey);
      if (!existing) {
        byIdentity.set(identityKey, notePage);
        return;
      }
      const existingUpdatedAt = new Date(existing.updatedAt || 0).getTime();
      const currentUpdatedAt = new Date(notePage.updatedAt || 0).getTime();
      if (currentUpdatedAt > existingUpdatedAt) {
        byIdentity.set(identityKey, notePage);
        return;
      }
      if (currentUpdatedAt === existingUpdatedAt && Number(notePage.id) > Number(existing.id)) {
        byIdentity.set(identityKey, notePage);
      }
    });
    return Array.from(byIdentity.values());
  };

  const cleanupRemoteNotePageDuplicates = async ({
    patientId,
    scopeType,
    scopeId,
    tabKey,
    subTabKey,
    pageNumber,
    keepRecordId,
  }) => {
    const duplicates = await queryAll(notePagesTableId, {
      fields: ['uuid_source', 'updated_at', 'created_at', 'page_number'],
      where: notePageIdentityWhere({
        patientId,
        scopeType,
        scopeId,
        tabKey,
        subTabKey,
        pageNumber,
      }),
    });

    if (duplicates.length <= 1) {
      return;
    }

    const recordToKeep = keepRecordId
      ? duplicates.find((record) => String(record.id) === String(keepRecordId)) || latestRecord(duplicates)
      : latestRecord(duplicates);

    await Promise.all(
      duplicates
        .filter((record) => String(record.id) !== String(recordToKeep?.id))
        .map((record) => deleteRecord(notePagesTableId, record.id))
    );
  };

  // Tab_keys utilisés par les versions PRÉ-migration de l'app (lowercase,
  // sans `:` ni `-`). Quand l'app a évolué vers de nouveaux noms d'onglets
  // (ex: 'beneficiaire' → 'Bénéficiaire:profile:drawing'), `upsertNotePage`
  // n'a pas trouvé l'ancienne note (clé identité différente) et a CRÉÉ une
  // nouvelle ligne au lieu de migrer — d'où la prolifération de notes
  // legacy vides dans NocoDB. Cf. cleanup 2026-05-11.
  //
  // `notes_rapides` n'est PAS dans cette liste : c'est un onglet ENCORE
  // ACTIF dans l'app courante (cf. dossier_screen.dart:169) — on doit pas
  // toucher à ses notes.
  const LEGACY_NOTE_TAB_KEYS = new Set([
    'beneficiaire',
    'contexte_de_vie',
    'accessibilite',
    'salle_de_bain',
    'wc',
    'plans',
    'general',
    'mesures',
    'sanitaires',
  ]);

  const isLegacyNoteTabKey = (tab) =>
    LEGACY_NOTE_TAB_KEYS.has(stringValue(tab).trim().toLowerCase());

  const isEmptyNotePageRecord = (record) => {
    if (['drawing_json', 'text_content'].some((key) => String(field(record, key) || '').startsWith(NOTE_CONTENT_PREFIX))) return false;
    // Décompresser si gzippé (cf. compressDrawingForStorage) avant
    // d'essayer de parser le JSON pour décider si la note est vide.
    const drawingRaw = decompressDrawingForRead(stringValue(field(record, 'drawing_json'))).trim();
    if (drawingRaw) {
      try {
        const parsed = JSON.parse(drawingRaw);
        if (parsed && typeof parsed === 'object') {
          const strokes = parsed.strokes || parsed.paths || parsed.lines || [];
          if (Array.isArray(strokes) && strokes.length > 0) return false;
          const text = stringValue(parsed.text).trim();
          if (text) return false;
        }
      } catch {
        // drawing_json non-JSON → on considère qu'il y a du contenu
        // opaque, on NE supprime PAS.
        return false;
      }
    }
    if (decompressTextForRead(stringValue(field(record, 'text_content'))).trim()) return false;
    return true;
  };

  // Cleanup self-healing : à chaque upsert, supprime les notes VIDES dont
  // le `tab_key` est dans la liste legacy ci-dessus (lowercase pré-migration)
  // et qui partagent le même (patient + scope + page) que la note courante.
  // Garantit qu'on ne perd jamais de contenu utilisateur (filter
  // isEmptyNotePageRecord). Self-healing : à mesure que les ergos
  // re-sauvegardent leurs onglets dans la nouvelle app, les reliquats
  // legacy se nettoient progressivement sans intervention manuelle.
  const cleanupLegacyEmptyNoteCrossKey = async ({
    patientId,
    scopeType,
    scopeId,
    pageNumber,
    currentTabKey,
  }) => {
    const where = `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`
      + `~and(scope_type,eq,${JSON.stringify(String(scopeType || 'legacy'))})`
      + `~and(scope_id,eq,${JSON.stringify(String(scopeId || patientId))})`
      + `~and(page_number,eq,${Number(pageNumber) || 0})`;
    const candidates = await queryAll(notePagesTableId, {
      fields: ['uuid_source', 'tab_key', 'drawing_json', 'text_content'],
      where,
    });
    const stale = candidates.filter((record) => {
      const tabKey = stringValue(field(record, 'tab_key'));
      // Ne touche jamais à la note qu'on vient d'upserter, peu importe sa
      // forme — son tab_key courant est `currentTabKey`.
      if (tabKey === currentTabKey) return false;
      if (!isLegacyNoteTabKey(tabKey)) return false;
      return isEmptyNotePageRecord(record);
    });
    if (stale.length === 0) return;
    // ignore: avoid_print
    console.log(
      `[notePage cleanup] suppression ${stale.length} note(s) vide(s) `
      + `legacy (patient=${patientId} scope=${scopeType}/${scopeId} `
      + `page=${pageNumber} currentTab=${currentTabKey})`,
    );
    await Promise.all(
      stale.map((record) => deleteRecord(notePagesTableId, record.id)),
    );
  };

  const syncRemoteNotePagesBeneficiaryMetadata = async (patientId, metadata = {}) => {
    const beneficiary = normalizeBeneficiaryMetadata(metadata);
    const records = await queryAll(notePagesTableId, {
      fields: ['beneficiaire_prenom', 'beneficiaire_nom', 'beneficiaire_nom_complet', 'dossier_libelle'],
      where: `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`,
    });

    const recordsToUpdate = records.filter((record) => (
      stringValue(field(record, 'beneficiaire_prenom')) !== beneficiary.patientFirstName
      || stringValue(field(record, 'beneficiaire_nom')) !== beneficiary.patientLastName
      || stringValue(field(record, 'beneficiaire_nom_complet')) !== beneficiary.patientDisplayName
      || stringValue(field(record, 'dossier_libelle')) !== beneficiary.dossierLabel
    ));

    await Promise.all(recordsToUpdate.map((record) => updateRecord(notePagesTableId, record.id, {
      beneficiaire_prenom: beneficiary.patientFirstName,
      beneficiaire_nom: beneficiary.patientLastName,
      beneficiaire_nom_complet: beneficiary.patientDisplayName,
      dossier_libelle: beneficiary.dossierLabel,
    })));
  };

  const findDocumentRecordByAnyId = async (documentId, fields) => {
    const id = stringValue(documentId).trim();
    if (!id || isNoteChunkKey(id)) return null;
    const byUuid = await queryAll(documentsTableId, {
      fields,
      where: `(uuid_source,eq,${JSON.stringify(id)})`,
    });
    if (byUuid.length > 0) return latestRecord(byUuid);

    const byClientId = await queryAll(documentsTableId, {
      fields,
      where: `(client_document_id,eq,${JSON.stringify(id)})`,
    });
    return latestRecord(byClientId);
  };

  const adapter = {
  mode: 'nocodb',

  async listDocumentsByPatient(patientId, filters = {}) {
    const clauses = [
      `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`,
    ];
    if (filters.dossierId) {
      clauses.push(`(dossier_id,eq,${JSON.stringify(String(filters.dossierId))})`);
    }

    const withDrive = await driveColumnsReady();
    const records = await queryAll(documentsTableId, {
      fields: ['uuid_source', 'beneficiaire_id', 'dossier_id', 'beneficiaire_prenom', 'beneficiaire_nom', 'beneficiaire_nom_complet', 'dossier_libelle', 'titre', 'nom_fichier', 'mime_type', 'tags_json', 'contenu_base64', 'created_at', 'updated_at', 'client_document_id',
        ...(withDrive ? ['drive_url'] : [])],
      where: clauses.join('~and'),
    });

    return records
      .map((record) => {
        const tags = safeParseJsonArray(field(record, 'tags_json'));
        const updatedAt = stringValue(field(record, 'updated_at')) || stringValue(field(record, 'created_at')) || new Date().toISOString();
        const createdAt = hasReportTag(tags)
          ? updatedAt
          : stringValue(field(record, 'created_at')) || updatedAt;
        return {
          id: stringValue(field(record, 'uuid_source') || record.id),
          patientId: stringValue(field(record, 'beneficiaire_id')),
          dossierId: stringValue(field(record, 'dossier_id')) || null,
          clientDocumentId: stringValue(field(record, 'client_document_id')),
          patientFirstName: stringValue(field(record, 'beneficiaire_prenom')),
          patientLastName: stringValue(field(record, 'beneficiaire_nom')),
          patientDisplayName: stringValue(field(record, 'beneficiaire_nom_complet')),
          dossierLabel: stringValue(field(record, 'dossier_libelle')),
          title: stringValue(field(record, 'titre')),
          fileName: stringValue(field(record, 'nom_fichier')),
          mimeType: normalizeMimeType(
            stringValue(field(record, 'mime_type')),
            stringValue(field(record, 'nom_fichier')),
          ),
          tags,
          createdAt,
          updatedAt,
          driveUrl: withDrive ? stringValue(field(record, 'drive_url')) : '',
        };
      })
      .sort((a, b) => new Date(b.updatedAt || b.createdAt || 0).getTime() - new Date(a.updatedAt || a.createdAt || 0).getTime())
      .map((document) => buildDocumentPayload(document, absoluteUrl, 'nocodb'));
  },

  async getDocumentById(documentId) {
    const existing = await findDocumentRecordByAnyId(documentId, [
      'uuid_source',
      'beneficiaire_id',
      'dossier_id',
      'beneficiaire_prenom',
      'beneficiaire_nom',
      'beneficiaire_nom_complet',
      'dossier_libelle',
      'titre',
      'nom_fichier',
      'mime_type',
      'tags_json',
      'created_at',
      'updated_at',
      'client_document_id',
    ]);

    if (!existing) {
      return null;
    }

    return buildDocumentPayload({
      id: stringValue(field(existing, 'uuid_source') || existing.id),
      patientId: stringValue(field(existing, 'beneficiaire_id')),
      dossierId: stringValue(field(existing, 'dossier_id')) || null,
      patientFirstName: stringValue(field(existing, 'beneficiaire_prenom')),
      patientLastName: stringValue(field(existing, 'beneficiaire_nom')),
      patientDisplayName: stringValue(field(existing, 'beneficiaire_nom_complet')),
      dossierLabel: stringValue(field(existing, 'dossier_libelle')),
      clientDocumentId: stringValue(field(existing, 'client_document_id')),
      title: stringValue(field(existing, 'titre')),
      fileName: stringValue(field(existing, 'nom_fichier')),
      mimeType: stringValue(field(existing, 'mime_type')) || 'application/octet-stream',
      tags: safeParseJsonArray(field(existing, 'tags_json')),
      createdAt: stringValue(field(existing, 'created_at')) || new Date().toISOString(),
      updatedAt: stringValue(field(existing, 'updated_at')) || stringValue(field(existing, 'created_at')) || new Date().toISOString(),
    }, absoluteUrl, 'nocodb');
  },

  async upsertDocument({ patientId, dossierId, documentLocalId, title, fileName, mimeType, tags, contentBase64, patientFirstName, patientLastName, patientDisplayName, dossierLabel }) {
    const { mimeType: resolvedMimeType, buffer, base64 } = decodeBase64FilePayload({ contentBase64, mimeType, fileName });
    // Limite 50 MB — relâchée 2026-05-11 (avant : 5 MB trop restrictif).
    // Le PDF rapport de visite peut atteindre 9-15 MB quand il contient
    // les photos visite haute résolution. Avec l'ancien 5 MB, la
    // sauvegarde directe NocoDB côté serveur (cf. /api/reports/visit
    // ~ligne 5530 server/index.mjs) échouait silencieusement → pas de
    // header X-Saved-Doc-Uuid → le client tombait sur le chemin
    // d'upload fallback qui queue une op `upload_file` → doc affiché
    // "en attente" indéfiniment. Bug rapporté 2026-05-11.
    //
    // Le système de chunks (95k chars base64 par row, cf.
    // splitBase64IntoChunks) supporte largement 50 MB → ~700 chunks
    // dans mobile_document_chunks, NocoDB tient sans difficulté.
    if (buffer.length > 50 * 1024 * 1024) {
      throw new Error('Fichier trop volumineux pour le stockage NocoDB (> 50 MB)');
    }

    const existingRecords = documentLocalId
      ? await queryAll(documentsTableId, {
        fields: ['uuid_source', 'beneficiaire_id', 'dossier_id', 'beneficiaire_prenom', 'beneficiaire_nom', 'beneficiaire_nom_complet', 'dossier_libelle', 'titre', 'nom_fichier', 'mime_type', 'tags_json', 'created_at', 'updated_at', 'client_document_id', 'contenu_base64'],
        where: `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})~and(client_document_id,eq,${JSON.stringify(String(documentLocalId))})`,
      })
      : [];

    const existing = latestRecord(existingRecords);
    if (existing && isNoteChunkKey(field(existing, 'uuid_source'))) throw new Error('Reserved note content namespace');
    if (existing && stringValue(documentLocalId).startsWith('doc_mandat_')) {
      if (stringValue(field(existing, 'dossier_id')) !== stringValue(dossierId)) {
        throw Object.assign(new Error('Mandat lié à un autre dossier'), { status: 403, statusCode: 403 });
      }
      let storedContent = stringValue(field(existing, 'contenu_base64'));
      if (!storedContent) {
        const chunks = await queryAll(documentChunksTableId, {
          fields: ['document_uuid_source', 'chunk_index', 'chunk_base64'],
          where: `(document_uuid_source,eq,${JSON.stringify(stringValue(field(existing, 'uuid_source')))})`,
        });
        chunks.sort((a,b) => Number(field(a, 'chunk_index')) - Number(field(b, 'chunk_index')));
        if (chunks.every((row,index) => Number(field(row,'chunk_index')) === index)) {
          storedContent = chunks.map(row => stringValue(field(row,'chunk_base64'))).join('');
        }
      }
      // Never replace an annotated copy or acknowledge different pending bytes.
      if (existingRecords.length !== 1 || storedContent !== base64) {
        throw Object.assign(new Error('Un mandat existe déjà. Votre copie locale est conservée pour comparaison.'), {
          status: 409, statusCode: 409, code: 'DOCUMENT_IMPORT_ALREADY_EXISTS',
        });
      }
      return buildDocumentPayload({
        id: stringValue(field(existing, 'uuid_source') || existing.id), patientId, dossierId,
        clientDocumentId: stringValue(documentLocalId),
        title: stringValue(field(existing, 'titre')), fileName: stringValue(field(existing, 'nom_fichier')),
        mimeType: stringValue(field(existing, 'mime_type')), tags: safeParseJsonArray(field(existing, 'tags_json')),
        createdAt: stringValue(field(existing, 'created_at')), updatedAt: stringValue(field(existing, 'updated_at')),
      }, absoluteUrl, 'nocodb');
    }
    const now = new Date().toISOString();
    const storedInlineContent = base64.length <= MAX_NOCODB_LONG_TEXT_LENGTH ? base64 : '';
    const beneficiary = normalizeBeneficiaryMetadata({ patientFirstName, patientLastName, patientDisplayName, dossierLabel, dossierId });
    const resolvedTags = tags.length > 0 ? tags : ['Autre'];
    const isReport = hasReportTag(resolvedTags);
    const chunkMetadata = {
      patientId,
      dossierId,
      patientFirstName,
      patientLastName,
      patientDisplayName,
      dossierLabel,
    };
    if (existing) {
      const previousDocumentId = stringValue(field(existing, 'uuid_source') || existing.id);
      // Nouvelle URL à chaque remplacement : évite de servir un ancien PDF
      // depuis le cache web, et permet de préparer les chunks avant exposition.
      const nextDocumentId = crypto.randomUUID();
      const nextChunks = storedInlineContent ? [] : splitBase64IntoChunks(base64);

      if (nextChunks.length > 0) {
        await createDocumentChunks(
          documentChunksTableId,
          nextDocumentId,
          nextChunks,
          chunkMetadata,
        );
      }

      try {
        await updateRecord(documentsTableId, existing.id, {
          uuid_source: nextDocumentId,
          dossier_id: dossierId || null,
          beneficiaire_prenom: beneficiary.patientFirstName,
          beneficiaire_nom: beneficiary.patientLastName,
          beneficiaire_nom_complet: beneficiary.patientDisplayName,
          dossier_libelle: beneficiary.dossierLabel,
          client_document_id: documentLocalId || null,
          titre: title,
          nom_fichier: fileName,
          mime_type: resolvedMimeType,
          tags_json: JSON.stringify(resolvedTags),
          contenu_base64: storedInlineContent,
          ...(isReport ? { created_at: now } : {}),
          // Nouveau contenu : l'ancien lien Drive ne correspond plus.
          ...(await driveColumnsReady()
            ? { drive_file_id: '', drive_url: '', drive_md5: '', drive_synced_at: null } : {}),
          updated_at: now,
        });
      } catch (error) {
        if (nextChunks.length > 0) {
          await deleteDocumentChunks(documentChunksTableId, nextDocumentId).catch(() => undefined);
        }
        throw error;
      }

      if (previousDocumentId && previousDocumentId !== nextDocumentId) {
        await deleteDocumentChunks(documentChunksTableId, previousDocumentId).catch((error) => {
          console.warn(
            `[documents] purge anciens chunks échouée ` +
            `(uuid=${previousDocumentId}) :`,
            error?.message || error,
          );
        });
      }

      return buildDocumentPayload({
        id: nextDocumentId,
        patientId,
        dossierId: dossierId || null,
        clientDocumentId: stringValue(documentLocalId || ''),
        patientFirstName: beneficiary.patientFirstName,
        patientLastName: beneficiary.patientLastName,
        patientDisplayName: beneficiary.patientDisplayName,
        dossierLabel: beneficiary.dossierLabel,
        title,
        fileName,
        mimeType: resolvedMimeType,
        tags: resolvedTags,
        createdAt: isReport ? now : stringValue(field(existing, 'created_at')),
        updatedAt: now,
      }, absoluteUrl, 'nocodb');
    }

    const documentId = crypto.randomUUID();
    const chunks = storedInlineContent ? [] : splitBase64IntoChunks(base64);
    if (chunks.length > 0) {
      await createDocumentChunks(
        documentChunksTableId,
        documentId,
        chunks,
        chunkMetadata,
      );
    }

    let created;
    try {
      created = await createRecord(documentsTableId, {
        uuid_source: documentId,
        beneficiaire_id: patientId,
        dossier_id: dossierId || null,
        beneficiaire_prenom: beneficiary.patientFirstName,
        beneficiaire_nom: beneficiary.patientLastName,
        beneficiaire_nom_complet: beneficiary.patientDisplayName,
        dossier_libelle: beneficiary.dossierLabel,
        client_document_id: documentLocalId || null,
        titre: title,
        nom_fichier: fileName,
        mime_type: resolvedMimeType,
        tags_json: JSON.stringify(resolvedTags),
        contenu_base64: storedInlineContent,
        created_at: now,
        updated_at: now,
      });
    } catch (error) {
      if (chunks.length > 0) {
        await deleteDocumentChunks(documentChunksTableId, documentId).catch(() => undefined);
      }
      throw error;
    }

    return buildDocumentPayload({
      id: stringValue(field(created, 'uuid_source') || documentId),
      patientId,
      dossierId: dossierId || null,
      clientDocumentId: stringValue(documentLocalId || ''),
      patientFirstName: beneficiary.patientFirstName,
      patientLastName: beneficiary.patientLastName,
      patientDisplayName: beneficiary.patientDisplayName,
      dossierLabel: beneficiary.dossierLabel,
      title,
      fileName,
      mimeType: resolvedMimeType,
      tags: resolvedTags,
      createdAt: now,
      updatedAt: now,
    }, absoluteUrl, 'nocodb');
  },

  async updateDocument(documentId, updates = {}) {
    const existing = await findDocumentRecordByAnyId(documentId, [
      'uuid_source',
      'beneficiaire_id',
      'dossier_id',
      'beneficiaire_prenom',
      'beneficiaire_nom',
      'beneficiaire_nom_complet',
      'dossier_libelle',
      'titre',
      'nom_fichier',
      'mime_type',
      'tags_json',
      'created_at',
      'updated_at',
      'client_document_id',
    ]);

    if (!existing) {
      return null;
    }

    const currentFileName = stringValue(field(existing, 'nom_fichier')) || 'document.bin';
    const extension = currentFileName.includes('.')
      ? currentFileName.split('.').pop()
      : '';
    const nextTitle = stringValue(updates.title).trim() || stringValue(field(existing, 'titre')) || currentFileName.replace(/\.[^.]+$/, '') || 'Document';
    const nextFileName = extension ? `${nextTitle}.${extension}` : nextTitle;
    const nextTags = asArray(updates.tags).length > 0
      ? asArray(updates.tags).map((tag) => String(tag))
      : safeParseJsonArray(field(existing, 'tags_json'));
    const now = new Date().toISOString();

    await updateRecord(documentsTableId, existing.id, {
      titre: nextTitle,
      nom_fichier: nextFileName,
      tags_json: JSON.stringify(nextTags),
      updated_at: now,
    });

    return buildDocumentPayload({
      id: stringValue(field(existing, 'uuid_source') || existing.id),
      patientId: stringValue(field(existing, 'beneficiaire_id')),
      dossierId: stringValue(field(existing, 'dossier_id')) || null,
      patientFirstName: stringValue(field(existing, 'beneficiaire_prenom')),
      patientLastName: stringValue(field(existing, 'beneficiaire_nom')),
      patientDisplayName: stringValue(field(existing, 'beneficiaire_nom_complet')),
      dossierLabel: stringValue(field(existing, 'dossier_libelle')),
      clientDocumentId: stringValue(field(existing, 'client_document_id')),
      title: nextTitle,
      fileName: nextFileName,
      mimeType: stringValue(field(existing, 'mime_type')) || 'application/octet-stream',
      tags: nextTags,
      createdAt: stringValue(field(existing, 'created_at')) || now,
      updatedAt: now,
    }, absoluteUrl, 'nocodb');
  },

  async deleteDocument(documentId) {
    const existing = await findDocumentRecordByAnyId(documentId, [
      'uuid_source',
      'client_document_id',
    ]);
    if (!existing) {
      return false;
    }
    const documentUuid = stringValue(field(existing, 'uuid_source') || documentId);
    await deleteDocumentChunks(documentChunksTableId, documentUuid);
    await deleteRecord(documentsTableId, existing.id);
    return true;
  },

  async listNotePagesByPatient(patientId, filters = {}) {
    const clauses = [
      `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})`,
    ];
    if (filters.scopeType) {
      clauses.push(`(scope_type,eq,${JSON.stringify(String(filters.scopeType))})`);
    }
    if (filters.scopeId) {
      clauses.push(`(scope_id,eq,${JSON.stringify(String(filters.scopeId))})`);
    }
    if (filters.tabKey) {
      clauses.push(`(tab_key,eq,${JSON.stringify(String(filters.tabKey))})`);
    }
    if (filters.subTabKey) {
      clauses.push(`(sub_tab_key,eq,${JSON.stringify(String(filters.subTabKey))})`);
    }
    if (filters.pageNumber != null) {
      clauses.push(`(page_number,eq,${Number(filters.pageNumber)})`);
    }

    const records = await queryAll(notePagesTableId, {
      fields: await getNotePageFields(),
      where: clauses.join('~and'),
    });

    const pages = [];
    let remaining = 64 * 1024 * 1024;
    for (const record of records) {
      const contents = await readPageContent(record, remaining);
      remaining -= Buffer.byteLength(contents.textContent) + Buffer.byteLength(contents.drawingJson);
      pages.push({
        id: stringValue(field(record, 'uuid_source') || record.id),
        patientId: stringValue(field(record, 'beneficiaire_id')),
        dossierId: stringValue(field(record, 'dossier_id')) || null,
        patientFirstName: stringValue(field(record, 'beneficiaire_prenom')),
        patientLastName: stringValue(field(record, 'beneficiaire_nom')),
        patientDisplayName: stringValue(field(record, 'beneficiaire_nom_complet')),
        dossierLabel: stringValue(field(record, 'dossier_libelle')),
        scopeType: stringValue(field(record, 'scope_type')) || 'legacy',
        scopeId: stringValue(field(record, 'scope_id')) || stringValue(field(record, 'dossier_id')) || stringValue(field(record, 'beneficiaire_id')),
        tabKey: stringValue(field(record, 'tab_key')),
        subTabKey: stringValue(field(record, 'sub_tab_key')),
        pageNumber: Number(field(record, 'page_number')) || 0,
        ...contents,
        previewDataUrl: stringValue(field(record, 'preview_data_url')),
        previewUrl: stringValue(field(record, 'preview_url')),
        layoutKind: stringValue(field(record, 'layout_kind')) || 'freeform',
        planPhase: stringValue(field(record, 'plan_phase')) || null,
        revision: stringValue(field(record, syncRevisionField)) || null,
        updatedAt: stringValue(field(record, 'updated_at')) || new Date().toISOString(),
      });
    }
    return pages
      .sort((a, b) => Number(a.pageNumber) - Number(b.pageNumber))
      .map((notePage) => buildNotePagePayload(notePage, absoluteUrl));
  },

  async getNotePageById(notePageId, { metadataOnly = false } = {}) {
    const existing = latestRecord(await queryAll(notePagesTableId, {
      fields: metadataOnly ? ['uuid_source', 'beneficiaire_id'] : await getNotePageFields(),
      where: `(uuid_source,eq,${JSON.stringify(String(notePageId))})`,
    }));
    if (!existing) return null;
    if (metadataOnly) return { id: notePageId, patientId: stringValue(field(existing, 'beneficiaire_id')) };
    const contents = await readPageContent(existing);

    return buildNotePagePayload({
      id: stringValue(field(existing, 'uuid_source') || existing.id),
      patientId: stringValue(field(existing, 'beneficiaire_id')),
      dossierId: stringValue(field(existing, 'dossier_id')) || null,
      patientFirstName: stringValue(field(existing, 'beneficiaire_prenom')),
      patientLastName: stringValue(field(existing, 'beneficiaire_nom')),
      patientDisplayName: stringValue(field(existing, 'beneficiaire_nom_complet')),
      dossierLabel: stringValue(field(existing, 'dossier_libelle')),
      scopeType: stringValue(field(existing, 'scope_type')) || 'legacy',
      scopeId: stringValue(field(existing, 'scope_id')) || stringValue(field(existing, 'dossier_id')) || stringValue(field(existing, 'beneficiaire_id')),
      tabKey: stringValue(field(existing, 'tab_key')),
      subTabKey: stringValue(field(existing, 'sub_tab_key')),
      pageNumber: Number(field(existing, 'page_number')) || 0,
      ...contents,
      previewDataUrl: stringValue(field(existing, 'preview_data_url')),
      previewUrl: stringValue(field(existing, 'preview_url')),
      layoutKind: stringValue(field(existing, 'layout_kind')) || 'freeform',
      planPhase: stringValue(field(existing, 'plan_phase')) || null,
      revision: stringValue(field(existing, syncRevisionField)) || null,
      updatedAt: stringValue(field(existing, 'updated_at')) || new Date().toISOString(),
    }, absoluteUrl);
  },

  async createNotePage({ patientId, dossierId, scopeType, scopeId, tabKey, subTabKey, layoutKind, patientFirstName, patientLastName, patientDisplayName, dossierLabel }) {
    const records = await queryAll(notePagesTableId, {
      fields: ['page_number'],
      where: `(beneficiaire_id,eq,${JSON.stringify(String(patientId))})~and(scope_type,eq,${JSON.stringify(String(scopeType || 'legacy'))})~and(scope_id,eq,${JSON.stringify(String(scopeId || dossierId || patientId))})~and(tab_key,eq,${JSON.stringify(String(tabKey))})~and(sub_tab_key,eq,${JSON.stringify(String(subTabKey || ''))})`,
    });
    const pageNumber = records.length === 0
      ? 0
      : Math.max(...records.map((record) => Number(field(record, 'page_number')) || 0)) + 1;
    const now = new Date().toISOString();
    const createdNotePageId = crypto.randomUUID();
    const createdRevision = crypto.randomUUID();
    const createdPreviewUrl = absoluteUrl(`/public/note-pages/${encodeURIComponent(createdNotePageId)}/preview`);
    const beneficiary = normalizeBeneficiaryMetadata({ patientFirstName, patientLastName, patientDisplayName, dossierLabel, dossierId });
    const supportsPreviewField = await supportsNotePageField('preview_data_url');
    const supportsPreviewUrlField = await supportsNotePageField('preview_url');
    const created = await createRecord(notePagesTableId, {
      uuid_source: createdNotePageId,
      beneficiaire_id: patientId,
      dossier_id: dossierId || null,
      beneficiaire_prenom: beneficiary.patientFirstName,
      beneficiaire_nom: beneficiary.patientLastName,
      beneficiaire_nom_complet: beneficiary.patientDisplayName,
      dossier_libelle: beneficiary.dossierLabel,
      scope_type: scopeType || 'legacy',
      scope_id: scopeId || dossierId || patientId,
      tab_key: tabKey,
      sub_tab_key: stringValue(subTabKey),
      page_number: Number(pageNumber) || 0,
      text_content: '',
      drawing_json: '',
      ...(supportsPreviewField ? { preview_data_url: '' } : {}),
      ...(supportsPreviewUrlField ? { preview_url: createdPreviewUrl } : {}),
      layout_kind: layoutKind || 'freeform',
      [syncRevisionField]: createdRevision,
      updated_at: now,
    });

    await syncRemoteNotePagesBeneficiaryMetadata(patientId, { ...beneficiary, dossierId });

    return buildNotePagePayload({
        id: stringValue(field(created, 'uuid_source') || createdNotePageId),
        patientId,
        dossierId: dossierId || null,
        patientFirstName: beneficiary.patientFirstName,
        patientLastName: beneficiary.patientLastName,
        patientDisplayName: beneficiary.patientDisplayName,
        dossierLabel: beneficiary.dossierLabel,
        scopeType: scopeType || 'legacy',
        scopeId: scopeId || dossierId || patientId,
        tabKey,
        subTabKey: stringValue(subTabKey),
      pageNumber,
      textContent: '',
      drawingJson: '',
      previewDataUrl: '',
      previewUrl: createdPreviewUrl,
      layoutKind: layoutKind || 'freeform',
      revision: createdRevision,
      updatedAt: now,
    }, absoluteUrl);
  },

  async upsertNotePage({
    notePageId,
    patientId,
    dossierId,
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
    patientFirstName,
    patientLastName,
    patientDisplayName,
    dossierLabel,
    expectedRevision,
    writeId,
  }) {
    if (!uuidPattern.test(stringValue(writeId))) {
      throw new NotePageMutationError(428, 'NOTE_PAGE_WRITE_ID_REQUIRED');
    }
    if (expectedRevision !== null && !uuidPattern.test(stringValue(expectedRevision))) {
      throw new NotePageMutationError(428, 'NOTE_PAGE_REVISION_REQUIRED');
    }
    const notePageFields = await getNotePageFields();
    let existing = null;
    if (notePageId) {
      existing = latestRecord(await queryAll(notePagesTableId, {
        fields: notePageFields,
        where: `(uuid_source,eq,${JSON.stringify(String(notePageId))})`,
      }));
      if (existing && !sameId(field(existing, 'beneficiaire_id'), patientId)) {
        throw forbiddenNotePageAccessError();
      }
    }
    const samePage = await queryAll(notePagesTableId, {
      fields: notePageFields,
      where: notePageIdentityWhere({ patientId, scopeType,
        scopeId: scopeId || dossierId || patientId, tabKey, subTabKey, pageNumber }),
    });
    if (samePage.length > 1 || (existing && samePage.some((row) => row.id !== existing.id))) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_DUPLICATES_REQUIRE_REVIEW', existing);
    }
    existing ??= samePage[0] ?? null;

    // Preserve the exact legacy alias already supported by the live API.
    // Revision, identity and conditional-write checks below still apply.
    if (!existing && expectedRevision !== null && scopeId === dossierId && scopeId !== patientId
      && !['Bénéficiaire-Notes', 'notes_rapides'].includes(tabKey)) {
      const candidates = await queryAll(notePagesTableId, {
        fields: notePageFields,
        where: notePageIdentityWhere({ patientId, scopeType, scopeId: patientId, tabKey, subTabKey, pageNumber }),
      });
      existing = selectLegacyNoteAlias(candidates, { patientId, dossierId, scopeType, tabKey, subTabKey, pageNumber });
      if (existing) scopeId = patientId;
    }
    if (existing && !sameNotePageIdentity(existing.fields, {
      patientId,
      scopeType,
      scopeId: scopeId || dossierId || patientId,
      tabKey,
      subTabKey,
      pageNumber,
    })) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_IDENTITY_CONFLICT', existing);
    }

    // Reject a stale version before staging content. The conditional PATCH
    // below still protects against a writer racing after this read.
    if (existing && field(existing, syncRevisionField) !== expectedRevision
      && field(existing, syncRevisionField) !== writeId) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_REVISION_CONFLICT', existing);
    }
    if (!existing && expectedRevision !== null) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_RECORD_MISSING');
    }

    // Stamp genuine saves, including build64 clears. For an acknowledged write
    // predating this rollout, compare the original bytes so replay stays idempotent.
    if (isIndependentNote(tabKey) && Number(pageNumber) === 0) {
      const isReplay = existing && stringValue(field(existing, syncRevisionField)) === writeId;
      if (!isReplay || readNoteDrawing(await readContent(existing, 'drawing_json')).noteTextInitialized === true) {
        drawingJson = stampNoteInitialization({ tabKey, pageNumber, drawingJson });
      }
    }

    const now = new Date().toISOString();
    const beneficiary = normalizeBeneficiaryMetadata({ patientFirstName, patientLastName, patientDisplayName, dossierLabel, dossierId });
    const resolvedPreviewUrl = absoluteUrl(`/public/note-pages/${encodeURIComponent(stringValue(field(existing, 'uuid_source')) || stringValue(notePageId) || crypto.randomUUID())}/preview`);
    const supportsPreviewField = await supportsNotePageField('preview_data_url');
    const supportsPreviewUrlField = await supportsNotePageField('preview_url');
    // `plan_phase` n'a été ajouté qu'avec le générateur de rapport
    // PDF — on conditionne sur la présence de la colonne pour ne pas
    // casser une instance NocoDB où la migration n'aurait pas encore
    // été appliquée.
    const supportsPlanPhaseField = await supportsNotePageField('plan_phase');
    const normalizedPlanPhase = (planPhase === 'avant' || planPhase === 'apres')
      ? planPhase
      : null;
    if (Buffer.byteLength(stringValue(textContent)) + Buffer.byteLength(stringValue(drawingJson)) > NOTE_CONTENT_MAX_BYTES) {
      throw new NotePageMutationError(413, 'NOTE_PAGE_CONTENT_TOO_LARGE');
    }
    const contentIdentity = { patientId, dossierId, scopeType, scopeId, tabKey, subTabKey, pageNumber };
    const preparedText = noteContent.prepare(stringValue(textContent), noteContentOwner(contentIdentity, 'text_content'));
    const preparedDrawing = noteContent.prepare(drawingJson, noteContentOwner(contentIdentity, 'drawing_json'));
    const persistContent = async () => {
      await noteContent.persist(preparedText);
      await noteContent.persist(preparedDrawing);
    };
    const desiredFields = {
      dossier_id: dossierId || null,
      beneficiaire_prenom: beneficiary.patientFirstName,
      beneficiaire_nom: beneficiary.patientLastName,
      beneficiaire_nom_complet: beneficiary.patientDisplayName,
      dossier_libelle: beneficiary.dossierLabel,
      scope_type: scopeType || 'legacy',
      scope_id: scopeId || dossierId || patientId,
      sub_tab_key: stringValue(subTabKey),
      text_content: preparedText.stored,
      drawing_json: preparedDrawing.stored,
      ...(supportsPreviewField ? { preview_data_url: previewDataUrlForStorage(previewDataUrl) } : {}),
      ...(supportsPreviewUrlField ? { preview_url: resolvedPreviewUrl } : {}),
      layout_kind: layoutKind || 'freeform',
      ...(supportsPlanPhaseField ? { plan_phase: normalizedPlanPhase } : {}),
    };
    const matchesDesired = (record) => Object.entries(desiredFields).every(
      ([key, value]) => stringValue(field(record, key)) === stringValue(value),
    );
    if (existing) {
      const observedRevision = stringValue(field(existing, syncRevisionField));
      let writeDecision;
      try {
        writeDecision = assertNotePageWriteAllowed({
          observedRevision,
          expectedRevision,
          writeId,
          matchesDesired: matchesDesired(existing),
        });
      } catch (error) {
        if (error instanceof NotePageMutationError) error.observed = existing;
        throw error;
      }
      await persistContent();
      if (writeDecision === 'update') {
        const params = new URLSearchParams({
          where: `(Id,eq,${Number(existing.id)})~and(${syncRevisionField},eq,${expectedRevision})`,
        });
        await requestConditionalNocodbRest({
          method: 'PATCH',
          path: `/api/v1/db/data/bulk/noco/${process.env.NOCODB_BASE_ID}/${notePagesTableId}/all?${params}`,
          body: { ...desiredFields, updated_at: now, [syncRevisionField]: writeId },
        });
        const confirmed = latestRecord(await queryAll(notePagesTableId, {
          fields: notePageFields,
          where: `(uuid_source,eq,${JSON.stringify(String(field(existing, 'uuid_source')))})`,
        }));
        if (!confirmed || field(confirmed, syncRevisionField) !== writeId || !matchesDesired(confirmed)) {
          throw new NotePageMutationError(503, 'NOTE_PAGE_WRITE_UNCONFIRMED', confirmed);
        }
        existing = confirmed;
      }

      await syncRemoteNotePagesBeneficiaryMetadata(patientId, { ...beneficiary, dossierId });

      return buildNotePagePayload({
        id: stringValue(field(existing, 'uuid_source') || existing.id),
        patientId,
        dossierId: dossierId || null,
        patientFirstName: beneficiary.patientFirstName,
        patientLastName: beneficiary.patientLastName,
        patientDisplayName: beneficiary.patientDisplayName,
        dossierLabel: beneficiary.dossierLabel,
        scopeType: scopeType || 'legacy',
        scopeId: scopeId || dossierId || patientId,
        tabKey,
        subTabKey: stringValue(subTabKey),
        pageNumber,
        textContent: stringValue(textContent),
        drawingJson,
        previewDataUrl: previewDataUrlForStorage(previewDataUrl),
        previewUrl: resolvedPreviewUrl,
        layoutKind: layoutKind || 'freeform',
        planPhase: normalizedPlanPhase,
        revision: writeId,
        updatedAt: now,
      }, absoluteUrl);
    }

    const createdNotePageId = stringValue(notePageId) || crypto.randomUUID();
    const createdPreviewUrl = absoluteUrl(`/public/note-pages/${encodeURIComponent(createdNotePageId)}/preview`);
    if (expectedRevision !== null) {
      throw new NotePageMutationError(409, 'NOTE_PAGE_RECORD_MISSING');
    }
    await persistContent();
    let created;
    try {
      created = await createRecord(notePagesTableId, {
      uuid_source: createdNotePageId,
      beneficiaire_id: patientId,
      dossier_id: dossierId || null,
      beneficiaire_prenom: beneficiary.patientFirstName,
      beneficiaire_nom: beneficiary.patientLastName,
      beneficiaire_nom_complet: beneficiary.patientDisplayName,
      dossier_libelle: beneficiary.dossierLabel,
      scope_type: scopeType || 'legacy',
      scope_id: scopeId || dossierId || patientId,
      tab_key: tabKey,
      sub_tab_key: stringValue(subTabKey),
      page_number: Number(pageNumber) || 0,
      ...desiredFields,
      preview_url: supportsPreviewUrlField ? createdPreviewUrl : undefined,
      [syncRevisionField]: writeId,
      updated_at: now,
    });
    } catch (cause) {
      const observed = latestRecord(await queryAll(notePagesTableId, {
        fields: notePageFields,
        where: `(uuid_source,eq,${JSON.stringify(String(createdNotePageId))})`,
      }));
      if (!observed || field(observed, syncRevisionField) !== writeId || !matchesDesired(observed)) {
        throw new NotePageMutationError(409, 'NOTE_PAGE_CREATE_CONFLICT', observed, { cause });
      }
      created = observed;
    }

    await syncRemoteNotePagesBeneficiaryMetadata(patientId, { ...beneficiary, dossierId });

    return buildNotePagePayload({
      id: stringValue(field(created, 'uuid_source') || createdNotePageId),
      patientId,
      dossierId: dossierId || null,
      patientFirstName: beneficiary.patientFirstName,
      patientLastName: beneficiary.patientLastName,
      patientDisplayName: beneficiary.patientDisplayName,
      dossierLabel: beneficiary.dossierLabel,
      scopeType: scopeType || 'legacy',
      scopeId: scopeId || dossierId || patientId,
      tabKey,
      subTabKey: stringValue(subTabKey),
      pageNumber,
      textContent: stringValue(textContent),
      drawingJson,
      previewDataUrl: previewDataUrlForStorage(previewDataUrl),
      previewUrl: createdPreviewUrl,
      layoutKind: layoutKind || 'freeform',
      planPhase: normalizedPlanPhase,
      revision: writeId,
      updatedAt: now,
    }, absoluteUrl);
  },

  async deleteNotePage(notePageId, expectedPatientId = null) {
    const existing = latestRecord(await queryAll(notePagesTableId, {
      fields: ['uuid_source', 'beneficiaire_id'],
      where: `(uuid_source,eq,${JSON.stringify(String(notePageId))})`,
    }));
    if (!existing) {
      return false;
    }
    if (expectedPatientId && !sameId(field(existing, 'beneficiaire_id'), expectedPatientId)) {
      throw forbiddenNotePageAccessError();
    }
    await deleteRecord(notePagesTableId, existing.id);
    return true;
  },

  async syncNotePagesBeneficiaryMetadata(patientId, metadata = {}) {
    await syncRemoteNotePagesBeneficiaryMetadata(patientId, metadata);
    return this.listNotePagesByPatient(patientId);
  },

  async getDocumentContent(documentId) {
    if (isNoteChunkKey(documentId)) return null;
    const withDrive = await driveColumnsReady();
    const record = latestRecord(await queryAll(documentsTableId, {
      fields: ['uuid_source', 'beneficiaire_id', 'nom_fichier', 'mime_type', 'contenu_base64',
        ...(withDrive ? ['drive_file_id'] : [])],
      where: `(uuid_source,eq,${JSON.stringify(String(documentId))})`,
    }));

    if (!record) {
      return null;
    }

    const inlineContent = stringValue(field(record, 'contenu_base64'));
    const chunkedContent = inlineContent
      ? inlineContent
      : (await listDocumentChunks(documentChunksTableId, stringValue(field(record, 'uuid_source') || documentId)))
        .map((chunk) => stringValue(field(chunk, 'chunk_base64')))
        .join('');
    // Plus de copie sur le serveur : le fichier est dans le Drive du dossier.
    const driveFileId = withDrive ? stringValue(field(record, 'drive_file_id')) : '';
    const buffer = !chunkedContent && driveFileId
      ? await driveDeps.drive.downloadFile(driveFileId)
      : Buffer.from(chunkedContent, 'base64');

    return {
      patientId: stringValue(field(record, 'beneficiaire_id')),
      fileName: stringValue(field(record, 'nom_fichier')) || 'document.bin',
      mimeType: normalizeMimeType(
        stringValue(field(record, 'mime_type')),
        stringValue(field(record, 'nom_fichier')),
      ),
      buffer,
    };
  },
  };
  const noteGroupKey = (payload) => JSON.stringify([
    payload.patientId, payload.scopeType || 'legacy',
    payload.scopeId || payload.dossierId || payload.patientId,
    payload.tabKey, payload.subTabKey || '',
  ]);
  // Envoi vers Drive en tâche de fond, après coup : l'enregistrement de
  // l'ergo ne dépend jamais de Google. Un échec laisse le fichier dans
  // NocoDB ; le script tools/offload-documents-to-drive.mjs reprendra.
  const driveInFlight = new Set();
  const scheduleDriveOffload = (document) => {
    const uuid = stringValue(document?.id);
    if (!driveOffloader || !isDriveOffloadEnabled() || !uuid || driveInFlight.has(uuid)) return;
    driveInFlight.add(uuid);
    setTimeout(() => {
      ensureDriveColumns()
        .then(() => driveOffloader.offloadDocument(uuid))
        .then((result) => {
          if (!['offloaded', 'copied', 'linked_existing', 'already', 'no_folder', 'skipped_mandat'].includes(result.status)) {
            console.warn(`[drive] document ${uuid} non envoyé : ${result.status}`);
          }
        })
        .catch((error) => console.warn(`[drive] envoi ${uuid} échoué, copie serveur conservée :`, error?.message || error))
        .finally(() => driveInFlight.delete(uuid));
    }, DRIVE_OFFLOAD_DELAY_MS).unref?.();
  };
  const upsertDocumentWithDrive = async (payload) => {
    const document = await adapter.upsertDocument(payload);
    scheduleDriveOffload(document);
    return document;
  };
  return { ...adapter,
    driveOffloader,
    ensureDriveColumns,
    upsertDocument: (payload) => stringValue(payload.documentLocalId).startsWith('doc_mandat_')
      ? serializeMandateImport(JSON.stringify([documentsTableId, payload.patientId, payload.documentLocalId]),
        () => adapter.upsertDocument(payload))
      : upsertDocumentWithDrive(payload),
    // Share the lock with page-number allocation, including a page created
    // between a missing-page GET and an upsert. No destructive deduplication.
    upsertNotePage: (payload) => serializeNoteWrite(noteGroupKey(payload), () => adapter.upsertNotePage(payload)),
    createNotePage: (payload) => serializeNoteWrite(noteGroupKey(payload), () => adapter.createNotePage(payload)),
  };
};

export const createMobileSyncStore = ({ absoluteUrl, preferLocal = false }) => {
  let adapterPromise;
  const driveBackfill = { running: false, startedAt: null, finishedAt: null, processed: 0,
    total: null, byStatus: {}, bytes: 0, errors: [] };

  const getAdapter = async ({ forceRefresh = false } = {}) => {
    if (!adapterPromise || forceRefresh) {
      adapterPromise = discoverMobileSyncTables()
        .then((tables) => {
          if (tables) {
            return createNocodbStoreAdapter({ absoluteUrl, preferLocal, ...tables });
          }
          if (REQUIRE_NOCODB_ON_SERVERLESS) {
            throw new Error('Tables NocoDB mobiles introuvables (mode obligatoire en production).');
          }
          return createLocalStoreAdapter({ absoluteUrl });
        })
        .catch((error) => {
          if (REQUIRE_NOCODB_ON_SERVERLESS) {
            throw error;
          }
          return createLocalStoreAdapter({ absoluteUrl });
        });
    }

    return adapterPromise;
  };

  return {
    schemaSpec: MOBILE_SYNC_SCHEMA_SPEC,

    async getMode({ forceRefresh = false } = {}) {
      const adapter = await getAdapter({ forceRefresh });
      return adapter.mode;
    },

    async getMigrationStatus() {
      const tables = await discoverMobileSyncTables().catch(() => null);
      const localDocuments = await readDocumentStore();
      const localNotePages = await readNotePagesStore();
      const remoteCounts = {
        documents: 0,
        notePages: 0,
      };

      if (tables) {
        remoteCounts.documents = (await queryAll(tables.documentsTableId, {
          fields: ['uuid_source'],
        })).length;
        remoteCounts.notePages = (await queryAll(tables.notePagesTableId, {
          fields: ['uuid_source'],
        })).length;
      }

      return {
        mode: await this.getMode({ forceRefresh: true }),
        nocodbTablesReady: Boolean(tables),
        localCounts: {
          documents: localDocuments.documents.length,
          notePages: localNotePages.notePages.length,
        },
        remoteCounts,
      };
    },

    async getSchemaCheck() {
      const discovered = await discoverMobileSyncTablesDetailed().catch(() => ({
        documentsTable: null,
        notePagesTable: null,
      }));
      const checks = {};
      let isValid = true;

      for (const [key, spec] of Object.entries(MOBILE_SYNC_SCHEMA_SPEC)) {
        const tableRef = key === 'documents'
          ? discovered.documentsTable
          : key === 'documentChunks'
            ? discovered.documentChunksTable
            : discovered.notePagesTable;

        if (!tableRef) {
          checks[key] = {
            tableName: spec.tableName,
            exists: false,
            valid: false,
            missingFields: spec.fields.map(([name, type]) => ({ name, expectedType: type })),
            mismatchedFields: [],
            extraFields: [],
          };
          isValid = false;
          continue;
        }

        const schema = await callNocoTool('getTableSchema', { tableId: String(tableRef.id) });
        const existingFields = asArray(schema?.fields)
          .map((entry) => ({
            name: stringValue(entry?.title),
            type: stringValue(entry?.type),
          }))
          .filter((entry) => entry.name !== 'Id');
        const existingByName = new Map(existingFields.map((entry) => [entry.name, entry.type]));
        const expectedByName = new Map(spec.fields);
        const missingFields = [];
        const mismatchedFields = [];
        const extraFields = [];

        for (const [fieldName, expectedType] of spec.fields) {
          if (!existingByName.has(fieldName)) {
            missingFields.push({ name: fieldName, expectedType });
            continue;
          }

          const actualType = existingByName.get(fieldName);
          if (actualType !== expectedType) {
            mismatchedFields.push({
              name: fieldName,
              expectedType,
              actualType,
            });
          }
        }

        for (const entry of existingFields) {
          if (!expectedByName.has(entry.name)) {
            extraFields.push(entry);
          }
        }

        const valid = missingFields.length === 0 && mismatchedFields.length === 0;
        if (!valid) {
          isValid = false;
        }

        checks[key] = {
          tableName: spec.tableName,
          tableId: String(tableRef.id),
          exists: true,
          valid,
          missingFields,
          mismatchedFields,
          extraFields,
        };
      }

      return {
        valid: isValid,
        checks,
      };
    },

    async migrateLocalToNocodb() {
      const tables = await discoverMobileSyncTables();
      if (!tables) {
        throw new Error('Tables NocoDB mobiles introuvables');
      }

      const nocodbAdapter = createNocodbStoreAdapter({ absoluteUrl, preferLocal, ...tables });
      const localDocuments = await readDocumentStore();
      const localNotePages = await readNotePagesStore();
      const summary = {
        modeBefore: await this.getMode({ forceRefresh: true }),
        documents: {
          total: localDocuments.documents.length,
          migrated: 0,
          failed: 0,
          failures: [],
        },
        notePages: {
          total: localNotePages.notePages.length,
          migrated: 0,
          failed: 0,
          failures: [],
        },
      };

      for (const document of localDocuments.documents) {
        try {
          const fileUrl = localDocumentFileUrl(document);
          if (!fileUrl) {
            throw new Error('Fichier local introuvable dans le store');
          }
          const buffer = await fs.readFile(fileUrl);
          await nocodbAdapter.upsertDocument({
            patientId: stringValue(document.patientId),
            dossierId: stringValue(document.dossierId) || null,
            documentLocalId: stringValue(document.clientDocumentId || document.id),
            title: stringValue(document.title) || stringValue(document.fileName) || 'Document',
            fileName: stringValue(document.fileName) || 'document.bin',
            mimeType: stringValue(document.mimeType) || 'application/octet-stream',
            tags: asArray(document.tags).map((tag) => String(tag)),
            contentBase64: buffer.toString('base64'),
          });
          summary.documents.migrated += 1;
        } catch (error) {
          summary.documents.failed += 1;
          summary.documents.failures.push({
            id: stringValue(document.id),
            error: error instanceof Error ? error.message : String(error),
          });
        }
      }

      for (const notePage of localNotePages.notePages) {
        try {
          await nocodbAdapter.upsertNotePage({
            notePageId: stringValue(notePage.id) || undefined,
            patientId: stringValue(notePage.patientId),
            dossierId: stringValue(notePage.dossierId) || null,
            patientFirstName: stringValue(notePage.patientFirstName),
            patientLastName: stringValue(notePage.patientLastName),
            patientDisplayName: stringValue(notePage.patientDisplayName),
            dossierLabel: stringValue(notePage.dossierLabel),
            scopeType: stringValue(notePage.scopeType) || 'legacy',
            scopeId: stringValue(notePage.scopeId) || stringValue(notePage.dossierId) || stringValue(notePage.patientId),
            tabKey: stringValue(notePage.tabKey),
            pageNumber: Number(notePage.pageNumber) || 0,
            textContent: stringValue(notePage.textContent),
            drawingJson: stringValue(notePage.drawingJson),
            previewDataUrl: stringValue(notePage.previewDataUrl),
            layoutKind: stringValue(notePage.layoutKind) || 'freeform',
          });
          summary.notePages.migrated += 1;
        } catch (error) {
          summary.notePages.failed += 1;
          summary.notePages.failures.push({
            id: stringValue(notePage.id),
            error: error instanceof Error ? error.message : String(error),
          });
        }
      }

      await getAdapter({ forceRefresh: true });

      return {
        ...summary,
        modeAfter: await this.getMode({ forceRefresh: true }),
      };
    },

    async listDocumentsByPatient(patientId, filters) {
      const adapter = await getAdapter();
      return adapter.listDocumentsByPatient(patientId, filters);
    },

    async getDocumentById(documentId) {
      const adapter = await getAdapter();
      return adapter.getDocumentById(documentId);
    },

    async upsertDocument(payload) {
      const adapter = await getAdapter();
      return adapter.upsertDocument(payload);
    },

    async updateDocument(documentId, updates) {
      const adapter = await getAdapter();
      return adapter.updateDocument(documentId, updates);
    },

    async deleteDocument(documentId) {
      const adapter = await getAdapter();
      return adapter.deleteDocument(documentId);
    },

    async listNotePagesByPatient(patientId, filters) {
      const adapter = await getAdapter();
      return adapter.listNotePagesByPatient(patientId, filters);
    },

    async getNotePageById(notePageId, options) {
      const adapter = await getAdapter();
      return adapter.getNotePageById(notePageId, options);
    },

    async createNotePage(payload) {
      const adapter = await getAdapter();
      return adapter.createNotePage(payload);
    },

    async upsertNotePage(payload) {
      const adapter = await getAdapter();
      return adapter.upsertNotePage(payload);
    },

    async deleteNotePage(notePageId, expectedPatientId = null) {
      const adapter = await getAdapter();
      return adapter.deleteNotePage(notePageId, expectedPatientId);
    },

    async syncNotePagesBeneficiaryMetadata(patientId, metadata) {
      const adapter = await getAdapter();
      if (typeof adapter.syncNotePagesBeneficiaryMetadata !== 'function') {
        return [];
      }
      return adapter.syncNotePagesBeneficiaryMetadata(patientId, metadata);
    },

    async getDocumentContent(documentId) {
      const adapter = await getAdapter();
      return adapter.getDocumentContent(documentId);
    },

    /** Outil de ménage (tools/offload-documents-to-drive.mjs). */
    async getDriveOffloader() {
      const adapter = await getAdapter();
      return adapter.driveOffloader || null;
    },

    /**
     * Copie en tâche de fond vers Drive des fichiers déjà présents avant
     * l'activation (phase parallèle : rien n'est effacé du serveur).
     */
    startDriveBackfill({ pauseMs = 400 } = {}) {
      if (driveBackfill.running) return driveBackfill;
      Object.assign(driveBackfill, {
        running: true, startedAt: new Date().toISOString(), finishedAt: null,
        processed: 0, total: null, byStatus: {}, bytes: 0, errors: [],
      });
      (async () => {
        const adapter = await getAdapter();
        if (!adapter.driveOffloader) throw new Error('Google Drive non configuré');
        await adapter.ensureDriveColumns();
        const report = await adapter.driveOffloader.sweep({
          dryRun: false,
          purge: false,
          pauseMs,
          onResult: (result) => {
            driveBackfill.processed += 1;
            driveBackfill.byStatus[result.status] = (driveBackfill.byStatus[result.status] || 0) + 1;
            if (result.status === 'error' && driveBackfill.errors.length < 50) {
              driveBackfill.errors.push({ uuid: result.uuid, error: result.error });
            }
          },
        });
        driveBackfill.total = report.total ?? driveBackfill.processed;
        driveBackfill.bytes = summarizeOffloadResults(report.results || []).bytes;
        console.info('[drive] rattrapage terminé', JSON.stringify(driveBackfill.byStatus));
      })()
        .catch((error) => {
          driveBackfill.errors.push({ error: String(error?.message || error) });
          console.warn('[drive] rattrapage interrompu :', error?.message || error);
        })
        .finally(() => {
          driveBackfill.running = false;
          driveBackfill.finishedAt = new Date().toISOString();
        });
      return driveBackfill;
    },

    getDriveBackfillStatus() {
      return { ...driveBackfill, byStatus: { ...driveBackfill.byStatus }, errors: [...driveBackfill.errors] };
    },
  };
};

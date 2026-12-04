// Déplace le contenu des documents/photos de l'app (stocké en base64 dans
// NocoDB : `mobile_documents.contenu_base64` + `mobile_document_chunks`) vers
// le dossier Google Drive du bénéficiaire.
//
// Règle de sûreté : la copie NocoDB n'est effacée qu'APRÈS confirmation que
// le fichier est bien dans Drive (même empreinte MD5, même taille), et
// seulement si le document n'a pas été modifié pendant l'envoi. En cas de
// doute, on ne touche à rien : le document reste lisible depuis NocoDB.
//
// La ligne `mobile_documents` reste en place (titre, tags, dossier…) : elle
// garde le lien Drive (`drive_file_id`, `drive_url`). L'app continue de lire
// le fichier via l'API, qui va le chercher dans Drive.

import { md5Hex } from './googleDrive.mjs';
import { driveCategoryForDocument, pickDriveFolder } from './driveFolders.mjs';

export const DRIVE_DOCUMENT_FIELDS = Object.freeze([
  ['drive_file_id', 'SingleLineText'],
  ['drive_url', 'SingleLineText'],
  ['drive_md5', 'SingleLineText'],
  ['drive_synced_at', 'DateTime'],
]);

export const DRIVE_APP_PROPERTY = 'aidhabitatDocumentId';

const field = (record, name) => record?.fields?.[name];
const str = (value) => (value == null ? '' : String(value));
const q = (value) => JSON.stringify(String(value));

export const hasDriveColumns = (fieldNames) =>
  DRIVE_DOCUMENT_FIELDS.every(([name]) => fieldNames.has(name));

export const isDriveOffloadEnabled = (env = process.env) =>
  /^(1|true|oui|yes)$/i.test(String(env.DRIVE_OFFLOAD_ENABLED || '').trim());

const READ_FIELDS = [
  'uuid_source', 'beneficiaire_id', 'dossier_id', 'client_document_id', 'titre',
  'nom_fichier', 'mime_type', 'tags_json', 'updated_at', 'contenu_base64',
  ...DRIVE_DOCUMENT_FIELDS.map(([name]) => name),
];

export const createDriveOffloader = ({
  queryAll,
  updateRecord,
  deleteRecord,
  documentsTableId,
  documentChunksTableId,
  drive,
  resolveFolders,
  getDocumentFieldNames,
  log = console,
  now = () => new Date().toISOString(),
}) => {
  const readDocument = async (documentUuid) => {
    const rows = await queryAll(documentsTableId, {
      fields: READ_FIELDS,
      where: `(uuid_source,eq,${q(documentUuid)})`,
    });
    return rows.length === 1 ? rows[0] : (rows.length > 1 ? 'duplicate' : null);
  };

  const listChunks = async (documentUuid) => {
    const rows = await queryAll(documentChunksTableId, {
      fields: ['document_uuid_source', 'chunk_index', 'chunk_base64'],
      where: `(document_uuid_source,eq,${q(documentUuid)})`,
    });
    return rows.sort((a, b) => Number(field(a, 'chunk_index')) - Number(field(b, 'chunk_index')));
  };

  const readLocalContent = async (record) => {
    const inline = str(field(record, 'contenu_base64'));
    const chunks = await listChunks(str(field(record, 'uuid_source')));
    if (inline) return { base64: inline, chunks };
    if (chunks.length === 0) return { base64: '', chunks };
    // Un trou dans les morceaux = fichier incomplet : on ne l'envoie pas.
    if (!chunks.every((row, index) => Number(field(row, 'chunk_index')) === index)) {
      return { base64: null, chunks };
    }
    return { base64: chunks.map((row) => str(field(row, 'chunk_base64'))).join(''), chunks };
  };

  const deleteChunks = (chunks) =>
    Promise.all(chunks.map((row) => deleteRecord(documentChunksTableId, row.id)));

  const columnsReady = async () => hasDriveColumns(await getDocumentFieldNames());

  /**
   * Envoie un document vers Drive puis libère la copie NocoDB.
   * Renvoie `{ status, ... }` sans jamais lever pour un cas « normal ».
   */
  const offloadDocument = async (documentUuid, { dryRun = false } = {}) => {
    if (!documentUuid) return { status: 'invalid' };
    if (!(await columnsReady())) return { status: 'schema_missing' };
    const record = await readDocument(documentUuid);
    if (record === 'duplicate') return { status: 'duplicate_uuid' };
    if (!record) return { status: 'not_found' };

    const fileName = str(field(record, 'nom_fichier')) || 'document.bin';
    const mimeType = str(field(record, 'mime_type')) || 'application/octet-stream';
    const existingDriveId = str(field(record, 'drive_file_id'));

    if (existingDriveId) {
      // Déjà dans Drive. S'il reste des morceaux (coupure après l'écriture
      // du lien), on les efface : l'envoi a été confirmé avant.
      const leftovers = await listChunks(documentUuid);
      if (!dryRun && leftovers.length > 0) await deleteChunks(leftovers);
      return { status: 'already', driveFileId: existingDriveId, cleanedChunks: leftovers.length };
    }
    // Les mandats comparent leur contenu en base pour éviter les doublons :
    // on les laisse dans NocoDB pour l'instant.
    if (str(field(record, 'client_document_id')).startsWith('doc_mandat_')) {
      return { status: 'skipped_mandat' };
    }

    let tags = [];
    try { tags = JSON.parse(str(field(record, 'tags_json')) || '[]'); } catch { tags = []; }
    const category = driveCategoryForDocument({ mimeType, fileName, tags });
    const folders = await resolveFolders(str(field(record, 'dossier_id')));
    const folderId = pickDriveFolder(folders, category);
    if (!folderId) return { status: 'no_folder', dossierId: str(field(record, 'dossier_id')) };

    const { base64, chunks } = await readLocalContent(record);
    if (base64 === null) return { status: 'incomplete_chunks' };
    if (!base64) return { status: 'empty' };
    const buffer = Buffer.from(base64, 'base64');
    const localMd5 = md5Hex(buffer);
    if (dryRun) return { status: 'would_offload', folderId, category, bytes: buffer.length };

    // Reprise : un envoi précédent a pu aboutir sans que le lien soit écrit.
    const previous = (await drive.findByAppProperty(DRIVE_APP_PROPERTY, documentUuid).catch(() => []))
      .find((file) => file.md5Checksum === localMd5);
    const uploaded = previous || await drive.uploadFile({
      folderId,
      name: fileName,
      mimeType,
      buffer,
      appProperties: { [DRIVE_APP_PROPERTY]: documentUuid },
    });

    // Vérification indépendante de la réponse d'envoi.
    const check = await drive.getFile(uploaded.id);
    if (check.md5Checksum !== localMd5 || Number(check.size) !== buffer.length || check.trashed) {
      log.warn?.(`[drive] vérification échouée pour ${documentUuid}, copie serveur conservée`);
      return { status: 'verify_failed', driveFileId: uploaded.id };
    }

    // Le document a-t-il changé pendant l'envoi (remplacé, supprimé) ?
    const latest = await readDocument(documentUuid);
    if (!latest || latest === 'duplicate'
      || str(field(latest, 'updated_at')) !== str(field(record, 'updated_at'))
      || str(field(latest, 'drive_file_id'))) {
      return { status: 'changed_during_upload', driveFileId: uploaded.id };
    }

    await updateRecord(documentsTableId, latest.id, {
      drive_file_id: uploaded.id,
      drive_url: str(check.webViewLink || uploaded.webViewLink),
      drive_md5: localMd5,
      drive_synced_at: now(),
      ...(str(field(latest, 'contenu_base64')) ? { contenu_base64: '' } : {}),
    });
    if (chunks.length > 0) await deleteChunks(chunks);
    return { status: 'offloaded', driveFileId: uploaded.id, folderId, category, bytes: buffer.length };
  };

  /**
   * Passe sur tous les documents encore stockés dans NocoDB.
   * `dryRun` : ne fait que compter, n'envoie ni n'efface rien.
   */
  const sweep = async ({ dryRun = true, limit = Infinity, onResult = () => {} } = {}) => {
    if (!(await columnsReady())) return { status: 'schema_missing', results: [] };
    const rows = await queryAll(documentsTableId, {
      fields: ['uuid_source', 'drive_file_id'],
      where: '(drive_file_id,blank)',
    });
    const results = [];
    for (const row of rows.slice(0, limit)) {
      const uuid = str(field(row, 'uuid_source'));
      let result;
      try {
        result = { uuid, ...(await offloadDocument(uuid, { dryRun })) };
      } catch (error) {
        result = { uuid, status: 'error', error: str(error?.message || error) };
      }
      results.push(result);
      onResult(result);
    }
    return { status: 'done', total: rows.length, results };
  };

  return { offloadDocument, sweep };
};

export const summarizeOffloadResults = (results) => {
  const byStatus = {};
  let bytes = 0;
  for (const result of results) {
    byStatus[result.status] = (byStatus[result.status] || 0) + 1;
    if (result.status === 'offloaded' || result.status === 'would_offload') bytes += Number(result.bytes) || 0;
  }
  return { byStatus, bytes };
};

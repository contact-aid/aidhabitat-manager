// Déplace le contenu des documents/photos de l'app (stocké en base64 dans
// NocoDB : `mobile_documents.contenu_base64` + `mobile_document_chunks`) vers
// le dossier Google Drive du bénéficiaire.
//
// Deux phases :
//   - parallèle (par défaut) : le fichier est COPIÉ dans Drive, la copie
//     NocoDB reste intacte et l'app continue de la lire ;
//   - bascule (DRIVE_PURGE_SERVER_COPY=true) : la copie NocoDB est effacée.
//
// Règle de sûreté : la copie NocoDB n'est effacée qu'APRÈS confirmation que
// le fichier est bien dans Drive (même empreinte MD5, même taille), et
// seulement si le document n'a pas été modifié pendant l'envoi. En cas de
// doute, on ne touche à rien : le document reste lisible depuis NocoDB.
//
// La ligne `mobile_documents` reste en place (titre, tags, dossier…) : elle
// garde le lien Drive (`drive_file_id`, `drive_url`). L'app continue de lire
// le fichier via l'API, qui va le chercher dans Drive.

import { driveSourceFileIdFromTags } from './drivePhotoPicker.mjs';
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

const truthy = (value) => /^(1|true|oui|yes)$/i.test(String(value || '').trim());

/** Copie automatique vers Drive après chaque enregistrement. */
export const isDriveOffloadEnabled = (env = process.env) => truthy(env.DRIVE_OFFLOAD_ENABLED);

/**
 * Bascule finale : effacer la copie serveur une fois le fichier vérifié dans
 * Drive. Désactivé par défaut : les deux copies coexistent (phase parallèle).
 */
/** Copie en tâche de fond des fichiers déjà présents avant l'activation. */
export const isDriveBackfillEnabled = (env = process.env) => truthy(env.DRIVE_BACKFILL_ENABLED);

export const isDriveServerPurgeEnabled = (env = process.env) => truthy(env.DRIVE_PURGE_SERVER_COPY);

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
  purgeServerCopy = () => isDriveServerPurgeEnabled(),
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
  // Contenu des dossiers Drive, gardé quelques minutes (ménage par lots).
  const folderCache = new Map();
  const listFolderCached = async (folderId) => {
    const hit = folderCache.get(folderId);
    if (hit && hit.expiresAt > Date.now()) return hit.files;
    if (typeof drive.listFolderFiles !== 'function') return [];
    const files = await drive.listFolderFiles(folderId).catch(() => []);
    folderCache.set(folderId, { files, expiresAt: Date.now() + 5 * 60 * 1000 });
    return files;
  };

  const clearLocalCopy = async (record, chunks) => {
    if (str(field(record, 'contenu_base64'))) await updateRecord(documentsTableId, record.id, { contenu_base64: '' });
    if (chunks.length > 0) await deleteChunks(chunks);
  };

  const offloadDocument = async (documentUuid, { dryRun = false, purge = purgeServerCopy() } = {}) => {
    if (!documentUuid) return { status: 'invalid' };
    if (!(await columnsReady())) return { status: 'schema_missing' };
    const record = await readDocument(documentUuid);
    if (record === 'duplicate') return { status: 'duplicate_uuid' };
    if (!record) return { status: 'not_found' };

    const fileName = str(field(record, 'nom_fichier')) || 'document.bin';
    const mimeType = str(field(record, 'mime_type')) || 'application/octet-stream';
    const existingDriveId = str(field(record, 'drive_file_id'));
    let tags = [];
    try { tags = JSON.parse(str(field(record, 'tags_json')) || '[]'); } catch { tags = []; }
    // Photo choisie dans le Drive depuis l'app : l'original y est déjà.
    const driveSourceId = driveSourceFileIdFromTags(tags);

    if (existingDriveId) {
      // Déjà copié dans Drive. En phase parallèle, on garde la copie serveur.
      if (!purge) return { status: 'already', driveFileId: existingDriveId };
      // Bascule : on revérifie que Drive a exactement le contenu serveur
      // avant d'effacer celui-ci.
      const local = await readLocalContent(record);
      if (local.base64 === null) return { status: 'incomplete_chunks', driveFileId: existingDriveId };
      if (!local.base64) return { status: 'already', driveFileId: existingDriveId };
      const localBuffer = Buffer.from(local.base64, 'base64');
      const remote = await drive.getFile(existingDriveId);
      if (!remote || remote.trashed || remote.md5Checksum !== md5Hex(localBuffer)
        || Number(remote.size) !== localBuffer.length) {
        // La copie de l'app est une version réduite de l'original Drive :
        // elle reste sur le serveur (quelques centaines de Ko).
        if (driveSourceId && driveSourceId === existingDriveId && remote && !remote.trashed) {
          return { status: 'kept_drive_source', driveFileId: existingDriveId };
        }
        return { status: 'verify_failed', driveFileId: existingDriveId };
      }
      if (dryRun) return { status: 'would_purge', driveFileId: existingDriveId, bytes: localBuffer.length };
      await clearLocalCopy(record, local.chunks);
      return { status: 'purged', driveFileId: existingDriveId, bytes: localBuffer.length };
    }
    // Les mandats comparent leur contenu en base pour éviter les doublons :
    // on les laisse dans NocoDB pour l'instant.
    if (str(field(record, 'client_document_id')).startsWith('doc_mandat_')) {
      return { status: 'skipped_mandat' };
    }

    if (driveSourceId) {
      const source = await drive.getFile(driveSourceId).catch(() => null);
      if (source && !source.trashed) {
        if (dryRun) return { status: 'would_link_source', driveFileId: source.id };
        const latest = await readDocument(documentUuid);
        if (!latest || latest === 'duplicate' || str(field(latest, 'drive_file_id'))) {
          return { status: 'changed_during_upload', driveFileId: source.id };
        }
        await updateRecord(documentsTableId, latest.id, {
          drive_file_id: source.id,
          drive_url: str(source.webViewLink),
          drive_md5: str(source.md5Checksum),
          drive_synced_at: now(),
        });
        return { status: 'linked_source', driveFileId: source.id };
      }
      // Original supprimé du Drive entre-temps : copie normale ci-dessous.
    }

    const category = driveCategoryForDocument({ mimeType, fileName, tags });
    const folders = await resolveFolders(str(field(record, 'dossier_id')));
    const folderId = pickDriveFolder(folders, category);
    if (!folderId) return { status: 'no_folder', dossierId: str(field(record, 'dossier_id')) };

    const { base64, chunks } = await readLocalContent(record);
    if (base64 === null) return { status: 'incomplete_chunks' };
    if (!base64) return { status: 'empty' };
    const buffer = Buffer.from(base64, 'base64');
    const localMd5 = md5Hex(buffer);
    if (dryRun) return { status: purge ? 'would_offload' : 'would_copy', folderId, category, bytes: buffer.length };

    // Reprise : un envoi précédent a pu aboutir sans que le lien soit écrit.
    const previous = (await drive.findByAppProperty(DRIVE_APP_PROPERTY, documentUuid).catch(() => []))
      .find((file) => file.md5Checksum === localMd5);
    // Pas de doublon : un fichier strictement identique (même MD5) déjà
    // déposé dans le dossier du client est relié au lieu d'être renvoyé.
    const identical = previous ? null : (await listFolderCached(folderId))
      .find((file) => file.md5Checksum === localMd5 && Number(file.size) === buffer.length && !file.trashed);
    const uploaded = previous || identical || await drive.uploadFile({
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
      ...(purge && str(field(latest, 'contenu_base64')) ? { contenu_base64: '' } : {}),
    });
    if (!identical) folderCache.get(folderId)?.files.push(check);
    const reused = Boolean(identical) || undefined;
    if (!purge) return { status: reused ? 'linked_existing' : 'copied', driveFileId: uploaded.id, folderId, category, bytes: buffer.length };
    if (chunks.length > 0) await deleteChunks(chunks);
    return { status: 'offloaded', driveFileId: uploaded.id, folderId, category, bytes: buffer.length };
  };

  /**
   * Passe sur tous les documents encore stockés dans NocoDB.
   * `dryRun` : ne fait que compter, n'envoie ni n'efface rien.
   */
  const sweep = async ({ dryRun = true, limit = Infinity, purge = purgeServerCopy(), pauseMs = 0, onResult = () => {} } = {}) => {
    if (!(await columnsReady())) return { status: 'schema_missing', results: [] };
    const rows = await queryAll(documentsTableId, {
      fields: ['uuid_source', 'drive_file_id'],
      where: '(drive_file_id,blank)',
    });
    // Bascule : reprendre aussi les documents déjà copiés pour libérer le serveur.
    if (purge) {
      rows.push(...await queryAll(documentsTableId, {
        fields: ['uuid_source', 'drive_file_id'],
        where: '(drive_file_id,notblank)',
      }));
    }
    const results = [];
    for (const row of rows.slice(0, limit)) {
      const uuid = str(field(row, 'uuid_source'));
      let result;
      try {
        result = { uuid, ...(await offloadDocument(uuid, { dryRun, purge })) };
      } catch (error) {
        result = { uuid, status: 'error', error: str(error?.message || error) };
      }
      results.push(result);
      onResult(result);
      if (pauseMs > 0) await new Promise((resolve) => setTimeout(resolve, pauseMs));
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
    if (['offloaded', 'would_offload', 'purged', 'would_purge', 'copied', 'would_copy', 'linked_existing'].includes(result.status)) bytes += Number(result.bytes) || 0;
  }
  return { byStatus, bytes };
};

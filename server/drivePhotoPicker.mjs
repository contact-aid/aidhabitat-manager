// Sélecteur « Depuis le Drive » de l'onglet Photos.
//
// L'ergo voit les photos du dossier « 4 - Photos » du client, en choisit
// plusieurs dans un ordre donné, et l'app les importe comme ses autres
// photos. Chaque photo importée porte le tag `drive-source:<idFichier>` :
// la copie Drive (driveOffload) relie alors le document à ce fichier
// au lieu d'en déposer un second exemplaire dans le Drive.
//
// Sécurité : on ne sert un fichier que s'il est rangé directement dans le
// dossier Photos du client que l'utilisateur a le droit de voir.

import { DRIVE_CLIENT_FIELDS } from './driveFolders.mjs';

export const DRIVE_SOURCE_TAG_PREFIX = 'drive-source:';
const DRIVE_FILE_ID_PATTERN = /^[A-Za-z0-9_-]{10,200}$/;

export const isDriveFileId = (value) => DRIVE_FILE_ID_PATTERN.test(String(value || ''));

/** `drive-source:<id>` → id, sinon null. */
export const driveSourceFileIdFromTags = (tags) => {
  for (const tag of Array.isArray(tags) ? tags : []) {
    const text = String(tag || '').trim();
    if (!text.toLowerCase().startsWith(DRIVE_SOURCE_TAG_PREFIX)) continue;
    const id = text.slice(DRIVE_SOURCE_TAG_PREFIX.length).trim();
    if (isDriveFileId(id)) return id;
  }
  return null;
};

export const driveFolderUrl = (folderId) => (
  folderId ? `https://drive.google.com/drive/folders/${encodeURIComponent(folderId)}` : null
);

const pickerError = (status, message) => Object.assign(new Error(message), { status, pickerError: true });

export const createDrivePhotoPicker = ({ drive, resolveFolders, resizeToJpeg, maxPhotos = 500 }) => {
  const photosFolderFor = async (dossierId) => {
    const folders = await resolveFolders(dossierId);
    return folders?.photos || null;
  };

  /**
   * Liste les photos du dossier « 4 - Photos » du client.
   * `available: false` + `reason` quand le Drive n'est pas utilisable.
   */
  const listPhotos = async (dossierId) => {
    if (!drive || !resolveFolders) return { available: false, reason: 'drive_not_configured', photos: [] };
    const folderId = await photosFolderFor(dossierId);
    if (!folderId) {
      return { available: false, reason: 'no_photos_folder', field: DRIVE_CLIENT_FIELDS.photos, photos: [] };
    }
    const files = await drive.listFolderImages(folderId, { max: maxPhotos });
    return {
      available: true,
      folderId,
      folderUrl: driveFolderUrl(folderId),
      photos: files
        .filter((file) => isDriveFileId(file.id))
        .map((file) => ({
          id: file.id,
          name: String(file.name || ''),
          mimeType: String(file.mimeType || ''),
          size: Number(file.size) || null,
          createdTime: file.imageMediaMetadata?.time || file.createdTime || null,
          width: file.imageMediaMetadata?.width || null,
          height: file.imageMediaMetadata?.height || null,
          webViewLink: file.webViewLink || null,
          hasThumbnail: Boolean(file.thumbnailLink),
        })),
    };
  };

  const authorizedFile = async (dossierId, fileId) => {
    if (!drive || !resolveFolders) throw pickerError(503, 'Google Drive non configuré');
    if (!isDriveFileId(fileId)) throw pickerError(400, 'Identifiant de fichier Drive invalide');
    const folderId = await photosFolderFor(dossierId);
    if (!folderId) throw pickerError(404, 'Pas de dossier Photos dans le Drive pour ce client');
    const file = await drive.getImageFile(fileId);
    if (!file || file.trashed || !(file.parents || []).includes(folderId)) {
      throw pickerError(404, 'Photo introuvable dans le dossier Photos du client');
    }
    if (!String(file.mimeType || '').startsWith('image/')) throw pickerError(415, 'Ce fichier n’est pas une image');
    return file;
  };

  /** Vignette pour la grille de choix. */
  const getThumbnail = async (dossierId, fileId, { size = 400 } = {}) => {
    const file = await authorizedFile(dossierId, fileId);
    const boundedSize = Math.min(Math.max(Number(size) || 400, 100), 1600);
    if (file.thumbnailLink) {
      try {
        return await drive.downloadThumbnail(file.thumbnailLink, boundedSize);
      } catch {
        // Vignette expirée ou absente : on réduit l'original.
      }
    }
    const original = await drive.downloadFile(fileId);
    return { buffer: await resizeToJpeg(original, { maxSide: boundedSize, quality: 75 }), mimeType: 'image/jpeg' };
  };

  /**
   * Photo à importer dans l'app : JPEG réduit (côté max 2048 px), comme une
   * photo prise avec l'iPad. Les HEIC, que le serveur ne sait pas lire,
   * passent par la grande vignette JPEG que Google calcule.
   */
  const getPhotoForImport = async (dossierId, fileId, { maxSide = 2048 } = {}) => {
    const file = await authorizedFile(dossierId, fileId);
    const mimeType = String(file.mimeType || '').toLowerCase();
    const readable = ['image/jpeg', 'image/jpg', 'image/png', 'image/webp', 'image/gif', 'image/tiff'].includes(mimeType);
    let buffer;
    if (readable) {
      buffer = await resizeToJpeg(await drive.downloadFile(fileId), { maxSide, quality: 85 });
    } else if (file.thumbnailLink) {
      const big = await drive.downloadThumbnail(file.thumbnailLink, maxSide);
      buffer = await resizeToJpeg(big.buffer, { maxSide, quality: 85 });
    } else {
      throw pickerError(415, 'Format de photo non pris en charge');
    }
    const baseName = String(file.name || 'photo').replace(/\.[^.]+$/, '') || 'photo';
    return {
      buffer,
      mimeType: 'image/jpeg',
      fileName: `${baseName}.jpg`,
      driveFileId: file.id,
      driveUrl: file.webViewLink || null,
      tag: `${DRIVE_SOURCE_TAG_PREFIX}${file.id}`,
    };
  };

  return { listPhotos, getThumbnail, getPhotoForImport };
};

/** Réduction JPEG avec sharp (chargé à la demande), rotation EXIF appliquée. */
export const sharpResizeToJpeg = async (buffer, { maxSide = 2048, quality = 85 } = {}) => {
  const { default: sharp } = await import('sharp');
  return sharp(buffer, { failOn: 'none' })
    .rotate()
    .resize({ width: maxSide, height: maxSide, fit: 'inside', withoutEnlargement: true })
    .jpeg({ quality, mozjpeg: true })
    .toBuffer();
};

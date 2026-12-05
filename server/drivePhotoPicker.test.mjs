import assert from 'node:assert/strict';
import test from 'node:test';

import sharp from 'sharp';

import { createDriveOffloader, DRIVE_DOCUMENT_FIELDS } from './driveOffload.mjs';
import {
  createDrivePhotoPicker, driveSourceFileIdFromTags, sharpResizeToJpeg,
} from './drivePhotoPicker.mjs';
import { md5Hex } from './googleDrive.mjs';

const PHOTO_ID = 'AbCdEfGhIjKlMnOp1234';
const OTHER_ID = 'ZzZzZzZzZzZzZzZz9999';

const pngBuffer = () => sharp({
  create: { width: 3000, height: 1000, channels: 3, background: { r: 200, g: 100, b: 50 } },
}).png().toBuffer();

const fakeDrive = async () => {
  const original = await pngBuffer();
  const files = {
    [PHOTO_ID]: { id: PHOTO_ID, name: 'salon.png', mimeType: 'image/png', parents: ['PHOTOS'],
      md5Checksum: md5Hex(original), size: String(original.length), webViewLink: `https://drive.google.com/file/d/${PHOTO_ID}/view`,
      thumbnailLink: 'https://lh3.googleusercontent.com/drive-storage/abc=s220' },
    [OTHER_ID]: { id: OTHER_ID, name: 'autre.jpg', mimeType: 'image/jpeg', parents: ['AUTRE_CLIENT'] },
  };
  return {
    files,
    thumbnailCalls: [],
    async listFolderImages(folderId) { return Object.values(files).filter((f) => f.parents.includes(folderId)); },
    async getImageFile(id) { return files[id] || null; },
    async getFile(id) { return files[id] || null; },
    async downloadFile(id) { if (id !== PHOTO_ID) throw new Error('interdit'); return original; },
    async downloadThumbnail(link, size) {
      this.thumbnailCalls.push([link, size]);
      return { buffer: Buffer.from('vignette'), mimeType: 'image/jpeg' };
    },
  };
};

const resolveFolders = async (dossierId) => (dossierId === 'airtable:recAAAAAAAAAAAAAA'
  ? { photos: 'PHOTOS', documents: 'DOCS', reports: 'DIAG', root: 'ROOT' }
  : dossierId === 'airtable:recBBBBBBBBBBBBBB' ? { photos: null, root: 'ROOT2' } : null);

test('tag drive-source : lecture robuste', () => {
  assert.equal(driveSourceFileIdFromTags(['Photos', `drive-source:${PHOTO_ID}`]), PHOTO_ID);
  assert.equal(driveSourceFileIdFromTags(['drive-source:../etc']), null);
  assert.equal(driveSourceFileIdFromTags(null), null);
});

test('liste les photos du dossier « 4 - Photos » avec le lien du dossier', async () => {
  const picker = createDrivePhotoPicker({ drive: await fakeDrive(), resolveFolders, resizeToJpeg: sharpResizeToJpeg });
  const listing = await picker.listPhotos('airtable:recAAAAAAAAAAAAAA');
  assert.equal(listing.available, true);
  assert.equal(listing.folderUrl, 'https://drive.google.com/drive/folders/PHOTOS');
  assert.deepEqual(listing.photos.map((p) => p.id), [PHOTO_ID]);
  assert.equal((await picker.listPhotos('airtable:recBBBBBBBBBBBBBB')).reason, 'no_photos_folder');
  const off = createDrivePhotoPicker({ drive: null, resolveFolders, resizeToJpeg: sharpResizeToJpeg });
  assert.equal((await off.listPhotos('airtable:recAAAAAAAAAAAAAA')).reason, 'drive_not_configured');
});

test('refuse une photo rangée ailleurs que dans le dossier Photos du client', async () => {
  const picker = createDrivePhotoPicker({ drive: await fakeDrive(), resolveFolders, resizeToJpeg: sharpResizeToJpeg });
  await assert.rejects(picker.getThumbnail('airtable:recAAAAAAAAAAAAAA', OTHER_ID), { status: 404 });
  await assert.rejects(picker.getPhotoForImport('airtable:recAAAAAAAAAAAAAA', 'bad/id'), { status: 400 });
  await assert.rejects(picker.getPhotoForImport('airtable:recBBBBBBBBBBBBBB', PHOTO_ID), { status: 404 });
});

test('vignette via Google, import en JPEG réduit à 2048 px avec le tag drive-source', async () => {
  const drive = await fakeDrive();
  const picker = createDrivePhotoPicker({ drive, resolveFolders, resizeToJpeg: sharpResizeToJpeg });
  const thumb = await picker.getThumbnail('airtable:recAAAAAAAAAAAAAA', PHOTO_ID, { size: 300 });
  assert.equal(thumb.buffer.toString(), 'vignette');
  assert.equal(drive.thumbnailCalls[0][1], 300);
  const photo = await picker.getPhotoForImport('airtable:recAAAAAAAAAAAAAA', PHOTO_ID);
  const meta = await sharp(photo.buffer).metadata();
  assert.equal(meta.format, 'jpeg');
  assert.equal(meta.width, 2048);
  assert.equal(photo.fileName, 'salon.jpg');
  assert.equal(photo.tag, `drive-source:${PHOTO_ID}`);
});

test('copie Drive : une photo choisie dans le Drive est reliée à l’original, jamais renvoyée ni purgée', async () => {
  const drive = await fakeDrive();
  drive.uploadFile = async () => { throw new Error('ne doit pas envoyer'); };
  drive.findByAppProperty = async () => [];
  const reduced = Buffer.from('version-reduite');
  const rows = [{ id: 1, fields: {
    uuid_source: 'doc-1', dossier_id: 'airtable:recAAAAAAAAAAAAAA', nom_fichier: 'salon.jpg', mime_type: 'image/jpeg',
    tags_json: JSON.stringify(['Photos', `drive-source:${PHOTO_ID}`]), updated_at: 'x',
    contenu_base64: reduced.toString('base64'),
  } }];
  const offloader = createDriveOffloader({
    queryAll: async (_t, { where }) => rows.filter((r) => (where.includes('eq') ? r.fields.uuid_source === 'doc-1' : true))
      .map((r) => ({ id: r.id, fields: { ...r.fields } })),
    updateRecord: async (_t, id, fields) => Object.assign(rows.find((r) => r.id === id).fields, fields),
    deleteRecord: async () => {},
    documentsTableId: 'docs', documentChunksTableId: 'chunks', drive, resolveFolders,
    getDocumentFieldNames: async () => new Set(['uuid_source', 'contenu_base64', ...DRIVE_DOCUMENT_FIELDS.map(([n]) => n)]),
    log: { warn() {} }, now: () => 'maintenant', purgeServerCopy: () => false,
  });
  assert.equal((await offloader.offloadDocument('doc-1')).status, 'linked_source');
  assert.equal(rows[0].fields.drive_file_id, PHOTO_ID);
  assert.equal((await offloader.offloadDocument('doc-1', { purge: true })).status, 'kept_drive_source');
  assert.equal(rows[0].fields.contenu_base64, reduced.toString('base64'));
});

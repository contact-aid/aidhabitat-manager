import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import test from 'node:test';

import { createDriveOffloader, DRIVE_DOCUMENT_FIELDS, summarizeOffloadResults } from './driveOffload.mjs';
import {
  airtableDossierRecordId, createDriveFolderResolver, driveCategoryForDocument, pickDriveFolder,
} from './driveFolders.mjs';
import { createGoogleDriveClient, extractDriveFolderId, md5Hex } from './googleDrive.mjs';

const ALL_FIELDS = new Set(['uuid_source', 'contenu_base64', ...DRIVE_DOCUMENT_FIELDS.map(([n]) => n)]);

// Fausse base NocoDB : assez pour `queryAll(where: (col,eq,"x") | (col,blank))`.
const fakeNoco = (documents, chunks = []) => {
  const tables = { docs: documents, chunks };
  const match = (row, where) => {
    const eq = where.match(/^\((\w+),eq,(".*")\)$/);
    if (eq) return String(row.fields[eq[1]] ?? '') === JSON.parse(eq[2]);
    const blank = where.match(/^\((\w+),blank\)$/);
    if (blank) return !row.fields[blank[1]];
    const notBlank = where.match(/^\((\w+),notblank\)$/);
    if (notBlank) return Boolean(row.fields[notBlank[1]]);
    throw new Error(`where non géré : ${where}`);
  };
  return {
    tables,
    queryAll: async (tableId, { where }) => tables[tableId]
      .filter((row) => match(row, where))
      .map((row) => ({ id: row.id, fields: { ...row.fields } })),
    updateRecord: async (tableId, id, fields) => {
      const row = tables[tableId].find((r) => r.id === id);
      Object.assign(row.fields, fields);
    },
    deleteRecord: async (tableId, id) => {
      tables[tableId] = tables[tableId].filter((r) => r.id !== id);
    },
  };
};

const fakeDrive = ({ corrupt = false } = {}) => {
  const files = new Map();
  return {
    files,
    uploads: 0,
    async uploadFile({ folderId, name, buffer, appProperties }) {
      this.uploads += 1;
      const id = `file${files.size + 1}`;
      files.set(id, { id, name, parents: [folderId], appProperties, size: String(buffer.length),
        md5Checksum: corrupt ? 'bad' : md5Hex(buffer), webViewLink: `https://drive.google.com/file/d/${id}/view` });
      return files.get(id);
    },
    async getFile(id) { return files.get(id); },
    async findByAppProperty(key, value) {
      return [...files.values()].filter((f) => f.appProperties?.[key] === value);
    },
    async downloadFile() { throw new Error('non utilisé'); },
  };
};

const photo = Buffer.from('photo-de-la-salle-de-bain');
const baseDoc = (fields = {}) => ({
  id: 1,
  fields: {
    uuid_source: 'doc-1', beneficiaire_id: 'p1', dossier_id: 'airtable:recAAAAAAAAAAAAAA',
    client_document_id: 'doc_123', nom_fichier: 'logement_1.jpg', mime_type: 'image/jpeg',
    updated_at: '2026-12-04T10:00:00Z', contenu_base64: photo.toString('base64'), ...fields,
  },
});

const FOLDERS = { photos: 'PHOTOS', documents: 'DOCS', reports: 'DIAG', root: 'ROOT' };
const makeOffloader = (noco, drive, folders = FOLDERS, { purge = true } = {}) =>
  createDriveOffloader({
    ...noco, documentsTableId: 'docs', documentChunksTableId: 'chunks', drive,
    resolveFolders: async () => folders, getDocumentFieldNames: async () => ALL_FIELDS,
    log: { warn() {} }, now: () => '2026-12-04T11:00:00Z', purgeServerCopy: () => purge,
  });

test('phase parallèle (par défaut) : copie dans Drive, la copie serveur reste intacte', async () => {
  const pdf = crypto.randomBytes(3000).toString('base64');
  const chunks = [pdf.slice(0, 1500), pdf.slice(1500)].map((chunk, index) => ({
    id: 10 + index, fields: { document_uuid_source: 'doc-1', chunk_index: index, chunk_base64: chunk },
  }));
  const noco = fakeNoco([baseDoc(), baseDoc({ uuid_source: 'doc-2', contenu_base64: '', nom_fichier: 'scan.pdf',
    mime_type: 'application/pdf' })], chunks.map((c) => ({ ...c, fields: { ...c.fields, document_uuid_source: 'doc-2' } })));
  noco.tables.docs[1].id = 2;
  const offloader = makeOffloader(noco, fakeDrive(), FOLDERS, { purge: false });
  assert.equal((await offloader.offloadDocument('doc-1')).status, 'copied');
  assert.equal((await offloader.offloadDocument('doc-2')).status, 'copied');
  assert.equal(noco.tables.docs[0].fields.contenu_base64, photo.toString('base64'));
  assert.equal(noco.tables.docs[0].fields.drive_file_id, 'file1');
  assert.equal(noco.tables.chunks.length, 2, 'morceaux conservés');
  assert.equal((await offloader.offloadDocument('doc-1')).status, 'already');
  assert.equal(noco.tables.docs[0].fields.contenu_base64, photo.toString('base64'));
});

test('bascule : un document déjà copié est revérifié puis libéré sur le serveur', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  await makeOffloader(noco, drive, FOLDERS, { purge: false }).offloadDocument('doc-1');
  const dry = await makeOffloader(noco, drive).sweep({ dryRun: true, purge: true });
  assert.deepEqual(summarizeOffloadResults(dry.results).byStatus, { would_purge: 1 });
  assert.notEqual(noco.tables.docs[0].fields.contenu_base64, '');
  const real = await makeOffloader(noco, drive).sweep({ dryRun: false, purge: true });
  assert.deepEqual(summarizeOffloadResults(real.results).byStatus, { purged: 1 });
  assert.equal(noco.tables.docs[0].fields.contenu_base64, '');
  assert.equal(drive.uploads, 1, 'pas de second envoi');
});

test('bascule : si le fichier Drive a disparu, la copie serveur est gardée', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  await makeOffloader(noco, drive, FOLDERS, { purge: false }).offloadDocument('doc-1');
  drive.files.get('file1').trashed = true;
  assert.equal((await makeOffloader(noco, drive).offloadDocument('doc-1')).status, 'verify_failed');
  assert.notEqual(noco.tables.docs[0].fields.contenu_base64, '');
});

test('une photo part dans « 4 - Photos » et la copie serveur est libérée après vérification', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  const result = await makeOffloader(noco, drive).offloadDocument('doc-1');
  assert.equal(result.status, 'offloaded');
  assert.equal(result.folderId, 'PHOTOS');
  const row = noco.tables.docs[0].fields;
  assert.equal(row.contenu_base64, '');
  assert.equal(row.drive_file_id, 'file1');
  assert.equal(row.drive_md5, md5Hex(photo));
  assert.match(row.drive_url, /drive\.google\.com/);
});

test('un document en morceaux est réassemblé, envoyé, puis ses morceaux supprimés', async () => {
  const pdf = crypto.randomBytes(3000);
  const b64 = pdf.toString('base64');
  const chunks = [b64.slice(0, 1500), b64.slice(1500)].map((chunk, index) => ({
    id: 10 + index, fields: { document_uuid_source: 'doc-1', chunk_index: index, chunk_base64: chunk },
  }));
  const noco = fakeNoco([baseDoc({ contenu_base64: '', nom_fichier: 'rapport.pdf', mime_type: 'application/pdf' })], chunks);
  const drive = fakeDrive();
  const result = await makeOffloader(noco, drive).offloadDocument('doc-1');
  assert.equal(result.status, 'offloaded');
  assert.equal(result.folderId, 'DOCS');
  assert.equal(drive.files.get('file1').md5Checksum, md5Hex(pdf));
  assert.equal(noco.tables.chunks.length, 0);
});

test('si Drive ne renvoie pas le même fichier, rien n’est effacé', async () => {
  const noco = fakeNoco([baseDoc()]);
  const result = await makeOffloader(noco, fakeDrive({ corrupt: true })).offloadDocument('doc-1');
  assert.equal(result.status, 'verify_failed');
  assert.equal(noco.tables.docs[0].fields.contenu_base64, photo.toString('base64'));
  assert.equal(noco.tables.docs[0].fields.drive_file_id, undefined);
});

test('un document modifié pendant l’envoi garde sa copie serveur', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  const original = drive.uploadFile.bind(drive);
  drive.uploadFile = async (args) => {
    noco.tables.docs[0].fields.updated_at = '2026-12-04T10:05:00Z';
    return original(args);
  };
  const result = await makeOffloader(noco, drive).offloadDocument('doc-1');
  assert.equal(result.status, 'changed_during_upload');
  assert.notEqual(noco.tables.docs[0].fields.contenu_base64, '');
});

test('le rapport généré part dans « 2 - Diag et PFs »', async () => {
  const noco = fakeNoco([baseDoc({ nom_fichier: 'rapport.pdf', mime_type: 'application/pdf', tags_json: '["Rapport"]' })]);
  const result = await makeOffloader(noco, fakeDrive()).offloadDocument('doc-1');
  assert.equal(result.status, 'offloaded');
  assert.equal(result.folderId, 'DIAG');
  assert.equal(noco.tables.docs[0].fields.drive_file_id, 'file1', 'le rapport reste listé dans l’app avec son lien');
});

test('morceaux incomplets, mandat, ou client sans Drive : on ne touche à rien', async () => {
  const gap = fakeNoco([baseDoc({ contenu_base64: '' })], [
    { id: 10, fields: { document_uuid_source: 'doc-1', chunk_index: 0, chunk_base64: 'AA' } },
    { id: 11, fields: { document_uuid_source: 'doc-1', chunk_index: 2, chunk_base64: 'AA' } },
  ]);
  assert.equal((await makeOffloader(gap, fakeDrive()).offloadDocument('doc-1')).status, 'incomplete_chunks');

  const mandat = fakeNoco([baseDoc({ client_document_id: 'doc_mandat_1' })]);
  assert.equal((await makeOffloader(mandat, fakeDrive()).offloadDocument('doc-1')).status, 'skipped_mandat');

  const noFolder = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  assert.equal((await makeOffloader(noFolder, drive, null).offloadDocument('doc-1')).status, 'no_folder');
  assert.equal(drive.uploads, 0);
});

test('sans les colonnes Drive dans NocoDB, rien ne se passe', async () => {
  const noco = fakeNoco([baseDoc()]);
  const offloader = createDriveOffloader({
    ...noco, documentsTableId: 'docs', documentChunksTableId: 'chunks', drive: fakeDrive(),
    resolveFolders: async () => ({ photos: 'P' }), getDocumentFieldNames: async () => new Set(['uuid_source']),
  });
  assert.equal((await offloader.offloadDocument('doc-1')).status, 'schema_missing');
});

test('reprise : un fichier déjà envoyé n’est pas renvoyé en double', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  await drive.uploadFile({ folderId: 'PHOTOS', name: 'x', buffer: photo, appProperties: { aidhabitatDocumentId: 'doc-1' } });
  const result = await makeOffloader(noco, drive).offloadDocument('doc-1');
  assert.equal(result.status, 'offloaded');
  assert.equal(drive.uploads, 1);
});

test('le mode simulation compte sans rien envoyer ni effacer', async () => {
  const noco = fakeNoco([baseDoc(), baseDoc({ uuid_source: 'doc-2' })]);
  noco.tables.docs[1].id = 2;
  const drive = fakeDrive();
  const report = await makeOffloader(noco, drive).sweep({ dryRun: true, purge: true });
  assert.equal(report.total, 2);
  assert.deepEqual(summarizeOffloadResults(report.results).byStatus, { would_offload: 2 });
  assert.equal(drive.uploads, 0);
  assert.notEqual(noco.tables.docs[0].fields.contenu_base64, '');
});

test('dossiers Drive : lecture des URL Airtable de la fiche Client', async () => {
  assert.equal(extractDriveFolderId('https://drive.google.com/drive/folders/1oCEvnSaBD1-p5Lgak3BqSHorXanXry9K'),
    '1oCEvnSaBD1-p5Lgak3BqSHorXanXry9K');
  assert.equal(extractDriveFolderId('https://drive.google.com/drive/u/0/folders/1abcDEFghij?usp=sharing'), '1abcDEFghij');
  assert.equal(extractDriveFolderId(''), null);
  assert.equal(airtableDossierRecordId('airtable:recAAAAAAAAAAAAAA'), 'recAAAAAAAAAAAAAA');
  assert.equal(airtableDossierRecordId('3f1c0c2e-uuid-local'), null);
  assert.equal(driveCategoryForDocument({ mimeType: 'image/heic' }), 'photos');
  assert.equal(driveCategoryForDocument({ mimeType: 'application/pdf' }), 'documents');
  assert.equal(driveCategoryForDocument({ mimeType: 'application/pdf', tags: ['Rapport'] }), 'reports');
  assert.equal(pickDriveFolder({ photos: null, documents: 'D', root: 'R' }, 'photos'), 'R');

  const calls = [];
  const fetchImpl = async (url) => {
    calls.push(String(url));
    const body = String(url).includes('/tbl7qYd2ZKgwQVNU1/')
      ? { id: 'recAAAAAAAAAAAAAA', fields: { 'No Client': ['recCCCCCCCCCCCCCC'] } }
      : { id: 'recCCCCCCCCCCCCCC', fields: {
        'URL 4 - Photos': 'https://drive.google.com/drive/folders/PHOTOS_FOLDER_1',
        'URL 1 - Documents': 'https://drive.google.com/drive/folders/DOCS_FOLDER_12',
        'URL 2 - Diag et PFs': 'https://drive.google.com/drive/folders/DIAG_FOLDER_1',
      } };
    return new Response(JSON.stringify(body), { status: 200 });
  };
  const resolve = createDriveFolderResolver({ token: 't', fetchImpl });
  const folders = await resolve('airtable:recAAAAAAAAAAAAAA');
  assert.deepEqual(folders, { airtableClientRecordId: 'recCCCCCCCCCCCCCC',
    photos: 'PHOTOS_FOLDER_1', documents: 'DOCS_FOLDER_12', reports: 'DIAG_FOLDER_1', root: null });
  await resolve('airtable:recAAAAAAAAAAAAAA');
  assert.equal(calls.length, 2, 'deuxième appel servi par le cache');
  assert.equal(await resolve('local-uuid'), null);
});

test('client Drive : jeton de compte de service signé puis envoi en deux temps', async () => {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
  const requests = [];
  const fetchImpl = async (url, init = {}) => {
    requests.push({ url: String(url), init });
    if (String(url).startsWith('https://oauth2.googleapis.com/token')) {
      const assertion = new URLSearchParams(String(init.body)).get('assertion');
      const [h, c, s] = assertion.split('.');
      assert.ok(crypto.verify('RSA-SHA256', Buffer.from(`${h}.${c}`), publicKey, Buffer.from(s, 'base64url')));
      return new Response(JSON.stringify({ access_token: 'tok', expires_in: 3600 }));
    }
    if (String(url).includes('uploadType=resumable')) {
      return new Response('', { status: 200, headers: { location: 'https://upload.example/session1' } });
    }
    if (String(url) === 'https://upload.example/session1') {
      return new Response(JSON.stringify({ id: 'F1', md5Checksum: 'x' }));
    }
    throw new Error(`inattendu ${url}`);
  };
  const drive = createGoogleDriveClient({
    serviceAccount: { client_email: 'svc@x.iam.gserviceaccount.com',
      private_key: privateKey.export({ type: 'pkcs8', format: 'pem' }) },
    fetchImpl,
  });
  const file = await drive.uploadFile({ folderId: 'FOLDER', name: 'a.jpg', mimeType: 'image/jpeg', buffer: photo });
  assert.equal(file.id, 'F1');
  const meta = JSON.parse(requests[1].init.body);
  assert.deepEqual(meta.parents, ['FOLDER']);
  assert.equal(requests[1].init.headers.Authorization, 'Bearer tok');
  assert.equal(requests.filter((r) => r.url.includes('oauth2')).length, 1);
});

test('activation : les colonnes drive_* manquantes sont ajoutées, sans rien d’autre', async () => {
  const { createNocodbStoreAdapter } = await import('./mobileSyncStore.mjs');
  let fields = ['uuid_source', 'contenu_base64', 'drive_file_id'];
  const posted = [];
  const adapter = createNocodbStoreAdapter({
    absoluteUrl: (v) => v, documentsTableId: 'tblDocs', documentChunksTableId: 'tblChunks', notePagesTableId: 'tblNotes',
    driveDeps: { drive: fakeDrive(), resolveFolders: async () => null },
    io: {
      queryAll: async () => [], createRecord: async () => ({}), updateRecord: async () => {}, deleteRecord: async () => {},
      callNocoTool: async (name) => (name === 'getTableSchema' ? { fields: fields.map((title) => ({ title })) } : null),
      requestConditionalNocodbRest: async ({ method, path, body }) => {
        posted.push({ method, path, body });
        fields = [...fields, body.title];
        return {};
      },
    },
  });
  const added = await adapter.ensureDriveColumns();
  assert.deepEqual(added, ['drive_url', 'drive_md5', 'drive_synced_at']);
  assert.ok(posted.every((p) => p.method === 'POST' && p.path === '/api/v2/meta/tables/tblDocs/columns'));
  assert.equal(posted.find((p) => p.body.title === 'drive_synced_at').body.uidt, 'DateTime');
});

test('pas de doublon : un fichier identique déjà dans le dossier Drive est relié, pas renvoyé', async () => {
  const noco = fakeNoco([baseDoc()]);
  const drive = fakeDrive();
  drive.files.set('ergo1', { id: 'ergo1', parents: ['PHOTOS'], size: String(photo.length),
    md5Checksum: md5Hex(photo), webViewLink: 'https://drive.google.com/file/d/ergo1/view' });
  drive.listFolderFiles = async (folderId) => [...drive.files.values()].filter((f) => f.parents?.includes(folderId));
  const result = await makeOffloader(noco, drive, FOLDERS, { purge: false }).offloadDocument('doc-1');
  assert.equal(result.status, 'linked_existing');
  assert.equal(drive.uploads, 0);
  assert.equal(noco.tables.docs[0].fields.drive_file_id, 'ergo1');
  assert.notEqual(noco.tables.docs[0].fields.contenu_base64, '', 'copie serveur gardée');
});

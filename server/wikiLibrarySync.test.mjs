import test from 'node:test';
import assert from 'node:assert/strict';

import {
  isWikiImageUnchanged,
  wikiImageColumns,
  wikiImagePatch,
} from './wikiLibrarySync.mjs';

const bigDataUrl = `data:image/jpeg;base64,${'A'.repeat(120_000)}`;
const smallDataUrl = 'data:image/jpeg;base64,QUJD';
const noFit = async () => { throw new Error('fitImage ne doit pas être appelé'); };

test('une data URL va dans photo_base64, jamais dans photos', () => {
  assert.deepEqual(wikiImageColumns(smallDataUrl), { photos: '', photo_base64: smallDataUrl });
  assert.deepEqual(wikiImageColumns('/uploads/wiki-library/a.jpg'), {
    photos: '/uploads/wiki-library/a.jpg',
    photo_base64: '',
  });
});

test('photo déjà en base : aucune réécriture, même au-delà de 100 000 caractères', async () => {
  const result = await wikiImagePatch({
    desiredImageUrl: bigDataUrl,
    existing: { photoBase64: bigDataUrl, photos: '', mappedImageUrl: bigDataUrl },
    fitImage: noFit,
  });
  assert.deepEqual(result, { changed: false, fields: {} });
});

test('URL relative en base, URL absolue côté magasin local : inchangée', () => {
  assert.equal(isWikiImageUnchanged({
    desiredImageUrl: 'https://api.example.test/uploads/wiki-library/a.jpg',
    photoBase64: '',
    photos: '/uploads/wiki-library/a.jpg',
    mappedImageUrl: 'https://api.example.test/uploads/wiki-library/a.jpg',
  }), true);
});

test('nouvelle photo : réduite puis écrite dans photo_base64', async () => {
  const result = await wikiImagePatch({
    desiredImageUrl: bigDataUrl,
    existing: { photoBase64: '', photos: '/old.jpg', mappedImageUrl: 'https://x/old.jpg' },
    fitImage: async () => smallDataUrl,
  });
  assert.deepEqual(result, { changed: true, fields: { photos: '', photo_base64: smallDataUrl } });
});

test('création : la photo est réduite avant envoi', async () => {
  const result = await wikiImagePatch({
    desiredImageUrl: bigDataUrl,
    existing: null,
    fitImage: async () => smallDataUrl,
  });
  assert.equal(result.fields.photo_base64, smallDataUrl);
  assert.equal(result.fields.photos, '');
});

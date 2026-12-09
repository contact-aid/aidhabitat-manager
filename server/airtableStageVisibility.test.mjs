import test from 'node:test';
import assert from 'node:assert/strict';
import { appAirtableStage, projectAirtableDossier } from './airtableAdaptation.mjs';

const now = new Date('2026-12-08T09:00:00Z');

test('étape 2 cochée le jour de la visite reste un rendez-vous pris', () => {
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-08T13:00:00.000Z', '', now),
    '1b. Rendez-vous pris');
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-10T13:00:00.000Z', '', now),
    '1b. Rendez-vous pris');
});

test('le lendemain, une date d’envoi ou une autre étape restent inchangés', () => {
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-07T13:00:00.000Z', '', now),
    '2. Envoi du dossier');
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-08T13:00:00.000Z', '2026-12-08', now),
    '2. Envoi du dossier');
  assert.equal(appAirtableStage('3. Suivi de dossier', '2026-12-08T13:00:00.000Z', '', now),
    '3. Suivi de dossier');
  assert.equal(appAirtableStage('1b. Rendez-vous pris', '2026-12-08T13:00:00.000Z', '', now),
    '1b. Rendez-vous pris');
  assert.equal(appAirtableStage('2. Envoi du dossier', '', '', now), '2. Envoi du dossier');
});

test('le jour de Paris compte, pas le jour UTC', () => {
  // 23 h 30 à Paris le 08/12 = 22 h 30 UTC : la visite du 08 n'est pas encore passée.
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-08T08:00:00.000Z', '',
    new Date('2026-12-08T22:30:00Z')), '1b. Rendez-vous pris');
  // 00 h 30 à Paris le 09/12 = 23 h 30 UTC le 08.
  assert.equal(appAirtableStage('2. Envoi du dossier', '2026-12-08T08:00:00.000Z', '',
    new Date('2026-12-08T23:30:00Z')), '2. Envoi du dossier');
});

test('la projection Airtable applique la règle, Annulé reste prioritaire', () => {
  const base = { dossier: { id: 'recSynthetic00001', fields: {
    'Date du RDV avec heure': '2026-12-08T13:00:00.000Z', Etape: '2. Envoi du dossier',
    'Annulé ?': 'NON', 'Date envoi dossier': '',
  } }, client: { id: 'recSyntheticClien', fields: { Prénom: 'A', Nom: 'B' } } };
  assert.equal(projectAirtableDossier(base, { now }).dossier.airtable_stage, '1b. Rendez-vous pris');
  base.dossier.fields['Annulé ?'] = 'OUI';
  assert.equal(projectAirtableDossier(base, { now }).dossier.airtable_stage, 'Annulé');
});

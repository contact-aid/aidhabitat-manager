import assert from 'node:assert/strict';
import test from 'node:test';
import { contextNotesForReport } from './reports/contextNotes.mjs';
import { displayedNoteText, mergeReportObservations, resolveVisitOverlayNotes } from './reports/visitOverlayNotes.mjs';

const page = (pageNumber, drawing, extra = {}) => ({
  tabKey: 'Accessibilité-Notes', pageNumber, textContent: '',
  drawingJson: JSON.stringify({ version: 1, strokes: [], ...drawing }), ...extra,
});
const resolve = (notes) => resolveVisitOverlayNotes({
  projet: [], resume: [], accessibilite: [], sanitaires: [], ...notes,
});

test('text removed in the app does not come back from a later handwritten page', () => {
  const pages = [page(0, { text: 'Texte rédigé.' }), page(1, { text: 'Ancienne note rapide' })];
  const before = structuredClone(pages);
  for (const key of ['accessibilite', 'projet', 'resume']) {
    assert.equal(resolve({ [key]: pages })[key], 'Texte rédigé.');
  }
  assert.deepEqual(pages, before);
});

test('an emptied note ignores its stale text column, other pages and older tabs', () => {
  const pages = [page(0, { text: '' }, { textContent: 'Ancien texte' }), page(1, { text: 'Ancien texte' })];
  const notes = resolve({
    projet: pages, resume: pages, accessibilite: pages,
    accessibiliteLegacy: [[page(0, { text: 'Ancien onglet' })]],
    sanitaires: [page(0, { text: '', noteTextInitialized: true }, { textContent: 'Ancien texte' })],
    sanitairesLegacy: [[page(0, { text: 'Ancien onglet' })]],
  });
  assert.deepEqual(notes, { projet: '', resume: '', accessibilite: '', sanitaires: '' });

  const merged = mergeReportObservations({
    projetSouhaitUsage: 'Ancien', resumePreconisations: 'Ancien', observationEquipements: 'Ancien',
  }, notes, 'd1');
  assert.equal(merged.projetSouhaitUsage, '');
  assert.equal(merged.resumePreconisations, '');
  assert.equal(merged.observationEquipements, '');
  assert.equal(merged.accessibiliteObservation, null);
});

test('only the most recent copy of a page is printed, whatever the storage order', () => {
  const old = page(0, { text: 'Ancienne copie' }, { scopeId: 'd1', updatedAt: '2026-12-01T10:00:00Z' });
  const recent = page(0, { text: 'Copie à jour' }, { scopeId: 'p1', updatedAt: '2026-12-23T10:00:00Z' });
  assert.equal(displayedNoteText([old, recent]), 'Copie à jour');
  assert.equal(displayedNoteText([recent, old]), 'Copie à jour');

  const habits = (note, text) => ({ ...note, tabKey: 'Contexte de vie-Habitudes',
    drawingJson: JSON.stringify({ text, contextTextV2Initialized: true }) });
  assert.equal(contextNotesForReport([habits(old, 'Ancien'), habits(recent, '')]).habitudes, '');
});

test('a deleted note stays deleted', () => {
  assert.equal(displayedNoteText([page(0, { text: 'Effacé', deleted: true }, { textContent: 'Effacé' })]), '');
});

test('historical notes never edited in the current app are still printed', () => {
  assert.equal(displayedNoteText([]), null);
  assert.equal(displayedNoteText([{ pageNumber: 0, drawingJson: '', textContent: 'Historique' }]), 'Historique');
  const notes = resolve({
    accessibiliteLegacy: [[page(0, { text: 'Général' })], [page(0, { text: 'Niveaux' })]],
    sanitairesLegacy: [[page(0, { text: 'SDB' })], [page(0, { text: 'WC' })]],
  });
  assert.equal(notes.accessibilite, 'Général\n\nNiveaux');
  assert.equal(notes.sanitaires, 'SDB\n\nWC');

  const merged = mergeReportObservations({ projetSouhaitUsage: 'Projet historique', observationEquipements: '' }, resolve({}), 'd1');
  assert.equal(merged.projetSouhaitUsage, 'Projet historique');
  assert.equal(merged.observationEquipements, null);
});

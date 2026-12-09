import test from 'node:test';
import assert from 'node:assert/strict';

import {
  VisitRecommendationsPublicationError,
  createNocodbVisitRecommendationsSnapshotStore,
  createVisitRecommendationsPublisher,
  createVisitRecommendationsRevisionHistory,
  hashVisitRecommendationsRequest,
  mergeVisitRecommendationItems,
  mergeVisitRecommendationNotes,
  visitRecommendationItemFingerprint,
} from './visitRecommendationsPublication.mjs';

const revision = '00000000-0000-4000-8000-000000000001';
const writeOne = '00000000-0000-4000-8000-000000000002';
const writeTwo = '00000000-0000-4000-8000-000000000003';

const linkedItem = (id, wikiItemId = `wiki-${id}`) => ({
  id,
  wikiItemId,
  customTitle: `Titre ${id}`,
  note: `Note ${id}`,
});

const storedItem = (id, wikiItemId = `wiki-${id}`) => ({
  id,
  wikiItemId,
  wikiTitle: `Bibliotheque ${wikiItemId}`,
  wikiImageUrl: '',
  wikiTag: 'Salle de bain',
  wikiDescription: '',
  customTitle: `Titre ${id}`,
  note: `Note ${id}`,
  createdAt: '',
  updatedAt: '',
});

const envelope = (items, { writeId = writeOne, expectedRevision = revision } = {}) => ({
  protocolVersion: 1,
  writeId,
  expectedRevision,
  items,
});

const snapshot = (items = [storedItem('old')]) => ({
  dossierId: 'dossier-1',
  revision,
  lastWriteId: revision,
  requestHash: hashVisitRecommendationsRequest({ dossierId: 'dossier-1', items }),
  items,
  updatedAt: '2026-09-10T08:00:00.000Z',
});

const clone = (value) => value == null ? null : structuredClone(value);

const memoryStore = (initial, { interrupt = null } = {}) => {
  let current = clone(initial);
  let compareAndSwapCalls = 0;
  return {
    async read() {
      return clone(current);
    },
    async compareAndSwap({ expectedRevision, next }) {
      compareAndSwapCalls += 1;
      if (interrupt === 'before') throw new Error('connection lost before write');
      if ((current?.revision ?? null) !== expectedRevision) {
        return { status: 'revision_changed', snapshot: clone(current) };
      }
      current = clone(next);
      if (interrupt === 'after') throw new Error('response lost after write');
      return { status: 'applied', snapshot: clone(current) };
    },
    get current() {
      return clone(current);
    },
    get compareAndSwapCalls() {
      return compareAndSwapCalls;
    },
  };
};

const wikiResolver = async (wikiItemId) => wikiItemId === 'wiki-missing'
  ? null
  : {
      id: wikiItemId,
      title: `Bibliotheque ${wikiItemId}`,
      tags: ['Salle de bain'],
    };

const publisherFor = (store) => createVisitRecommendationsPublisher({
  store,
  resolveWikiItem: wikiResolver,
  now: () => '2026-09-10T09:00:00.000Z',
});

const errorCode = (code, status) => (error) => {
  assert.ok(error instanceof VisitRecommendationsPublicationError);
  assert.equal(error.code, code);
  assert.equal(error.status, status);
  return true;
};

test('agent2 total deletion atomically publishes an empty snapshot', async () => {
  const store = memoryStore(snapshot());
  const result = await publisherFor(store)({
    dossierId: 'dossier-1',
    envelope: envelope([]),
  });

  assert.equal(result.applied, true);
  assert.equal(result.replay, false);
  assert.deepEqual(result.snapshot.items, []);
  assert.deepEqual(store.current.items, []);
  assert.equal(store.compareAndSwapCalls, 1);
});

test('agent2 drafts are rejected at the server boundary without a write', async () => {
  const store = memoryStore(snapshot());

  await assert.rejects(
    publisherFor(store)({
      dossierId: 'dossier-1',
      envelope: envelope([{ id: 'draft', wikiItemId: '', note: 'local' }]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_DRAFT_NOT_PUBLISHABLE', 400),
  );
  assert.equal(store.compareAndSwapCalls, 0);
  assert.deepEqual(store.current.items, snapshot().items);
});

test('agent2 temporary local wiki ids are rejected before resolution', async () => {
  const store = memoryStore(snapshot());
  let resolverCalls = 0;
  const publish = createVisitRecommendationsPublisher({
    store,
    resolveWikiItem: async () => {
      resolverCalls += 1;
      return { id: 'should-not-be-used', title: 'Unexpected' };
    },
  });

  await assert.rejects(
    publish({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('temporary', 'local_draft_42')]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_WIKI_LINK_LOCAL_DRAFT', 409),
  );
  assert.equal(resolverCalls, 0);
  assert.equal(store.compareAndSwapCalls, 0);
});

test('agent2 a missing expectedRevision cannot be treated as initial creation', async () => {
  const store = memoryStore(null);
  const incomplete = envelope([linkedItem('new')], { expectedRevision: null });
  delete incomplete.expectedRevision;

  await assert.rejects(
    publisherFor(store)({ dossierId: 'dossier-1', envelope: incomplete }),
    errorCode('VISIT_RECOMMENDATIONS_REVISION_REQUIRED', 428),
  );
  assert.equal(store.compareAndSwapCalls, 0);
});

test('agent2 stale library links reject the whole replacement before writing', async () => {
  const store = memoryStore(snapshot());

  await assert.rejects(
    publisherFor(store)({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('valid'), linkedItem('stale', 'wiki-missing')]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_WIKI_LINK_STALE', 409),
  );
  assert.equal(store.compareAndSwapCalls, 0);
  assert.deepEqual(store.current.items, snapshot().items);
});

test('agent2 a lost success response is confirmed read-only and not repeated', async () => {
  const store = memoryStore(snapshot(), { interrupt: 'after' });
  const publish = publisherFor(store);
  const mutation = {
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('new')]),
  };

  const first = await publish(mutation);
  const replay = await publish(mutation);

  assert.equal(first.applied, true);
  assert.equal(first.replay, true);
  assert.equal(replay.replay, true);
  assert.equal(store.compareAndSwapCalls, 1);
  assert.deepEqual(store.current.items, [storedItem('new')]);
});

test('agent2 interruption before application remains unconfirmed and retryable', async () => {
  const store = memoryStore(snapshot(), { interrupt: 'before' });

  await assert.rejects(
    publisherFor(store)({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('new')]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_WRITE_UNCONFIRMED', 503),
  );
  assert.equal(store.compareAndSwapCalls, 1);
  assert.deepEqual(store.current.items, snapshot().items);
});

test('agent2 replay with the same write id and payload performs no second mutation', async () => {
  const store = memoryStore(snapshot());
  const publish = publisherFor(store);
  const mutation = {
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('new')]),
  };

  const first = await publish(mutation);
  const second = await publish(mutation);

  assert.equal(first.replay, false);
  assert.equal(second.replay, true);
  assert.equal(store.compareAndSwapCalls, 1);
});

test('agent2 reusing a write id for another payload is a conflict', async () => {
  const store = memoryStore(snapshot());
  const publish = publisherFor(store);
  await publish({
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('first')]),
  });

  await assert.rejects(
    publish({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('different')]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_WRITE_ID_REUSED', 409),
  );
  assert.equal(store.compareAndSwapCalls, 1);
});

test('agent2 two devices from one revision cannot overwrite each other', async () => {
  const store = memoryStore(snapshot());
  const publish = publisherFor(store);

  await publish({
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('device-a')], { writeId: writeOne }),
  });
  await assert.rejects(
    publish({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('device-b')], { writeId: writeTwo }),
    }),
    errorCode('VISIT_RECOMMENDATIONS_REVISION_CONFLICT', 409),
  );

  assert.deepEqual(store.current.items, [storedItem('device-a')]);
  assert.equal(store.compareAndSwapCalls, 1);
});

test('local priority republishes a fictitious visit recommendation after a remote edit', async () => {
  const store = memoryStore(snapshot());
  const publish = createVisitRecommendationsPublisher({
    store,
    preferLocal: true,
    resolveWikiItem: async () => ({ id: 'wiki-one', title: 'Fixture' }),
  });
  await publish({
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('device-a')], { writeId: writeOne }),
  });
  const second = await publish({
    dossierId: 'dossier-1',
    envelope: envelope([linkedItem('device-b')], { writeId: writeTwo }),
  });
  assert.equal(second.applied, true);
  assert.equal(store.current.revision, writeTwo);
  assert.equal(store.current.items[0].id, 'device-b');
  assert.equal(store.compareAndSwapCalls, 2);
});

test('agent2 duplicate stable item ids reject the replacement', async () => {
  const store = memoryStore(snapshot());

  await assert.rejects(
    publisherFor(store)({
      dossierId: 'dossier-1',
      envelope: envelope([linkedItem('same'), linkedItem('same', 'wiki-other')]),
    }),
    errorCode('VISIT_RECOMMENDATIONS_DUPLICATE_ITEM_ID', 400),
  );
  assert.equal(store.compareAndSwapCalls, 0);
});

test('agent2 request hashing is independent of object key insertion order', () => {
  const left = hashVisitRecommendationsRequest({
    dossierId: 'dossier-1',
    items: [{ id: 'one', wikiItemId: 'wiki-one' }],
  });
  const right = hashVisitRecommendationsRequest({
    items: [{ wikiItemId: 'wiki-one', id: 'one' }],
    dossierId: 'dossier-1',
  });
  assert.equal(left, right);
});

test('agent2 NocoDB adapter uses exactly one conditional update attempt', async () => {
  const initialItems = snapshot().items;
  let row = {
    Id: 7,
    dossier_id: 'dossier-1',
    items_json: JSON.stringify(initialItems),
    request_hash: hashVisitRecommendationsRequest({
      dossierId: 'dossier-1',
      items: initialItems,
    }),
    app_sync_revision: revision,
    last_write_id: revision,
    updated_at: '2026-09-10T08:00:00.000Z',
  };
  const calls = [];
  const request = async (call) => {
    calls.push(clone(call));
    if (call.method === 'GET') return { list: [clone(row)] };
    if (call.method === 'PATCH') {
      row = { ...row, ...clone(call.body) };
      return { count: 1 };
    }
    throw new Error(`Unexpected ${call.method}`);
  };
  const store = createNocodbVisitRecommendationsSnapshotStore({
    baseId: 'base_one',
    tableId: 'table_one',
    request,
  });
  const next = {
    dossierId: 'dossier-1',
    revision: writeOne,
    lastWriteId: writeOne,
    requestHash: hashVisitRecommendationsRequest({
      dossierId: 'dossier-1',
      items: [],
    }),
    items: [],
    updatedAt: '2026-09-10T09:00:00.000Z',
  };

  const result = await store.compareAndSwap({
    dossierId: 'dossier-1',
    expectedRevision: revision,
    next,
  });

  assert.equal(result.status, 'applied');
  assert.equal(calls.filter((call) => call.method === 'PATCH').length, 1);
  assert.equal(calls.filter((call) => call.method === 'GET').length, 2);
});

test('agent2 NocoDB adapter never retries a failed write', async () => {
  const initialItems = snapshot().items;
  const row = {
    Id: 7,
    dossier_id: 'dossier-1',
    items_json: JSON.stringify(initialItems),
    request_hash: hashVisitRecommendationsRequest({
      dossierId: 'dossier-1',
      items: initialItems,
    }),
    app_sync_revision: revision,
    last_write_id: revision,
    updated_at: '2026-09-10T08:00:00.000Z',
  };
  let patchCalls = 0;
  const store = createNocodbVisitRecommendationsSnapshotStore({
    baseId: 'base_one',
    tableId: 'table_one',
    request: async ({ method }) => {
      if (method === 'GET') return { list: [clone(row)] };
      if (method === 'PATCH') {
        patchCalls += 1;
        throw new Error('network response lost');
      }
      throw new Error(`Unexpected ${method}`);
    },
  });

  await assert.rejects(
    store.compareAndSwap({
      dossierId: 'dossier-1',
      expectedRevision: revision,
      next: {
        ...snapshot([]),
        revision: writeOne,
        lastWriteId: writeOne,
        requestHash: hashVisitRecommendationsRequest({
          dossierId: 'dossier-1',
          items: [],
        }),
      },
    }),
    /network response lost/,
  );
  assert.equal(patchCalls, 1);
});

test('agent2 NocoDB read rejects a row outside the requested dossier', async () => {
  const wrongItems = [storedItem('wrong')];
  const store = createNocodbVisitRecommendationsSnapshotStore({
    baseId: 'base_one',
    tableId: 'table_one',
    request: async () => ({
      list: [{
        Id: 9,
        dossier_id: 'another-dossier',
        items_json: JSON.stringify(wrongItems),
        request_hash: hashVisitRecommendationsRequest({
          dossierId: 'another-dossier',
          items: wrongItems,
        }),
        app_sync_revision: revision,
        last_write_id: revision,
        updated_at: '2026-09-10T08:00:00.000Z',
      }],
    }),
  });

  await assert.rejects(
    store.read('dossier-1'),
    errorCode('VISIT_RECOMMENDATIONS_SNAPSHOT_SCOPE_MISMATCH', 503),
  );
});

test('agent2 NocoDB read rejects content inconsistent with its stored hash', async () => {
  const expectedItems = [storedItem('expected')];
  const store = createNocodbVisitRecommendationsSnapshotStore({
    baseId: 'base_one',
    tableId: 'table_one',
    request: async () => ({
      list: [{
        Id: 10,
        dossier_id: 'dossier-1',
        items_json: JSON.stringify([storedItem('tampered')]),
        request_hash: hashVisitRecommendationsRequest({
          dossierId: 'dossier-1',
          items: expectedItems,
        }),
        app_sync_revision: revision,
        last_write_id: revision,
        updated_at: '2026-09-10T08:00:00.000Z',
      }],
    }),
  });

  await assert.rejects(
    store.read('dossier-1'),
    errorCode('VISIT_RECOMMENDATIONS_SNAPSHOT_CORRUPT', 503),
  );
});


// ---------------------------------------------------------------------------
// Merge of lists edited on two devices, one recommendation at a time.
// ---------------------------------------------------------------------------

const writeThree = '00000000-0000-4000-8000-000000000004';
const writeFour = '00000000-0000-4000-8000-000000000005';

const timed = (id, note, updatedAt) => ({ ...linkedItem(id), note, updatedAt });

const memoryHistory = () => {
  const files = new Map();
  return createVisitRecommendationsRevisionHistory({
    read: async (dossierId) => clone(files.get(dossierId) ?? null),
    write: async (dossierId, payload) => { files.set(dossierId, clone(payload)); },
  });
};

const mergingPublisher = (store, { clock, history = memoryHistory(), archived = [], archive } = {}) => ({
  history,
  archived,
  publish: createVisitRecommendationsPublisher({
    store,
    resolveWikiItem: async (id) => ({ id, title: `Bibliotheque ${id}`, imageUrl: '', tags: ['Salle de bain'], description: '' }),
    now: () => clock.now,
    preferLocal: true,
    mergeConcurrent: true,
    history,
    archive: archive ?? (async (entries, context) => { archived.push(...entries.map((entry) => ({ ...entry, context }))); }),
  }),
});

const merging = (items, options) => ({ ...envelope(items, options), merge: true });
const notes = (store) => Object.fromEntries(store.current.items.map((item) => [item.id, item.note]));

test('merge: an addition on one device and a correction on the other are both kept', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'depart', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-03T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'corrige sur le web', '2026-12-03T11:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  clock.now = '2026-12-03T12:00:00.000Z';
  const result = await publish({ dossierId: 'dossier-1', envelope: merging([
    timed('a', 'depart', '2026-12-03T09:00:00.000Z'),
    timed('b', 'ajoutee hors ligne', '2026-12-03T10:00:00.000Z'),
  ], { writeId: writeThree, expectedRevision: writeOne }) });

  assert.equal(result.merged, true);
  assert.deepEqual(notes(store), { a: 'corrige sur le web', b: 'ajoutee hors ligne' });
  assert.deepEqual(archived, []);
  assert.equal(store.current.requestHash, hashVisitRecommendationsRequest(store.current));
});

test('merge: a passage rewritten on both sides keeps both versions in the note, newer first', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'depart', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-03T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'WEB 11h', '2026-12-03T11:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  clock.now = '2026-12-03T12:00:00.000Z';
  const first = await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'IPAD 10h', '2026-12-03T10:00:00.000Z')], { writeId: writeThree, expectedRevision: writeOne }) });

  const merged = 'WEB 11h\n\n— Autre version, modifiée le 03/12/2026 à 11:00 —\nIPAD 10h';
  assert.deepEqual(notes(store), { a: merged });
  assert.equal(first.snapshot.items[0].note, merged);
  assert.equal(first.snapshot.items[0].updatedAt, '2026-12-03T12:00:00.000Z');
  // Nothing left the note, and the older version is archived as a safety net.
  assert.equal(archived.length, 1);
  assert.equal(archived[0].reason, 'note_kept_both_versions');
  assert.equal(archived[0].lost.note, 'IPAD 10h');
  assert.equal(archived[0].kept.note, merged);

  // The device applied the answer: publishing again changes nothing.
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', merged, '2026-12-03T12:00:00.000Z')], { writeId: writeFour, expectedRevision: writeThree }) });
  assert.deepEqual(notes(store), { a: merged });
  assert.equal(archived.length, 1);
});

test('merge: text added at the same place on both sides is kept from both, in edit order', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'Barre a 80 cm.', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-03T14:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'Barre a 80 cm. [web]', '2026-12-03T14:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  clock.now = '2026-12-03T16:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'Barre a 80 cm. test iPad', '2026-12-03T13:00:00.000Z')], { writeId: writeThree, expectedRevision: writeOne }) });

  assert.deepEqual(notes(store), { a: 'Barre a 80 cm. test iPad [web]' });
  assert.equal(archived.length, 1);
  assert.equal(archived[0].reason, 'note_combined');
});

test('merge: text added at different places on both sides is all kept', () => {
  const base = new Map([['a', 'x']]);
  base.notes = new Map([['a', 'Ligne un.\nLigne deux.']]);
  const result = mergeVisitRecommendationItems({
    base,
    server: [timed('a', 'Ligne un, corrigee.\nLigne deux.', '2026-12-03T11:00:00.000Z')],
    incoming: [timed('a', 'Ligne un.\nLigne deux. Ajout iPad.', '2026-12-03T10:00:00.000Z')],
    now: '2026-12-03T12:00:00.000Z',
  });
  assert.equal(result.items[0].note, 'Ligne un, corrigee.\nLigne deux. Ajout iPad.');
  assert.equal(result.archived[0].reason, 'note_combined');
});

test('merge: note merging never drops text, with or without a known starting text', () => {
  assert.deepEqual(mergeVisitRecommendationNotes({ older: 'abc', newer: 'abc' }), { text: 'abc', mode: 'same' });
  assert.equal(mergeVisitRecommendationNotes({ older: '', newer: 'abc' }).text, 'abc');
  assert.equal(mergeVisitRecommendationNotes({ older: 'abc', newer: '   ' }).text, 'abc');
  assert.equal(mergeVisitRecommendationNotes({ older: 'debut fin', newer: 'debut milieu fin' }).text, 'debut milieu fin');
  // One side erased a sentence the other kept and extended: the text stays.
  assert.equal(mergeVisitRecommendationNotes({ base: 'A. B.', older: 'A. B. C.', newer: 'A.' }).text.includes('C.'), true);
  const both = mergeVisitRecommendationNotes({ base: 'rouge', older: 'vert', newer: 'bleu', olderItem: { updatedAt: 'pas une date' } });
  assert.equal(both.mode, 'both_versions');
  assert.equal(both.text, 'bleu\n\n— Autre version, non fusionnée —\nvert');
});

test('merge: short fields of a recommendation changed on both sides keep the later edit', () => {
  const titled = (title, at) => ({ ...timed('a', 'note', at), customTitle: title });
  const result = mergeVisitRecommendationItems({
    server: [titled('titre web', '2026-12-03T14:00:00.000Z')],
    incoming: [titled('titre iPad', '2026-12-03T15:00:00.000Z')],
    now: '2026-12-03T16:00:00.000Z',
  });
  assert.equal(result.items[0].customTitle, 'titre iPad');
  assert.equal(result.items[0].note, 'note');
  assert.equal(result.archived[0].reason, 'older_server_edit');
  assert.equal(result.archived[0].lost.customTitle, 'titre web');
});

test('merge: a removal applies only when nobody changed the recommendation meanwhile', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  const start = [timed('a', 'a', '2026-12-03T09:00:00.000Z'), timed('b', 'b', '2026-12-03T09:00:00.000Z'), timed('c', 'c', '2026-12-03T09:00:00.000Z')];
  await publish({ dossierId: 'dossier-1', envelope: merging(start, { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-03T11:00:00.000Z';
  // Web: corrects b, removes c.
  await publish({ dossierId: 'dossier-1', envelope: { ...merging([start[0], timed('b', 'b corrige', '2026-12-03T11:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }), removedIds: ['c'] } });
  archived.length = 0;
  clock.now = '2026-12-03T12:00:00.000Z';
  // iPad, from the first revision: removes a and b, leaves c untouched.
  await publish({ dossierId: 'dossier-1', envelope: { ...merging([start[2]], { writeId: writeThree, expectedRevision: writeOne }), removedIds: ['a', 'b'] } });

  // a: removed by the iPad, untouched on the web -> removed, kept in archive.
  // b: removed by the iPad but corrected on the web -> the correction stays.
  // c: removed on the web, untouched on the iPad -> stays removed.
  assert.deepEqual(notes(store), { b: 'b corrige' });
  assert.deepEqual(archived.map((entry) => [entry.id, entry.reason]), [['a', 'removed']]);
});

test('merge: a list that merely lacks recommendations never deletes them', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  const start = [timed('a', 'a', '2026-12-03T09:00:00.000Z'), timed('b', 'b', '2026-12-03T09:00:00.000Z'), timed('c', 'c', '2026-12-03T09:00:00.000Z')];
  await publish({ dossierId: 'dossier-1', envelope: merging(start, { writeId: writeOne, expectedRevision: null }) });

  // A device whose screen was empty (fresh install, list not loaded) adds one
  // recommendation and publishes from the latest revision.
  clock.now = '2026-12-03T10:00:00.000Z';
  const same = await publish({ dossierId: 'dossier-1', envelope: merging([timed('n', 'nouvelle', '2026-12-03T10:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  assert.deepEqual(notes(store), { n: 'nouvelle', a: 'a', b: 'b', c: 'c' });
  assert.equal(same.merged, true);
  assert.equal(same.snapshot.items.length, 4);

  // The same from an older revision.
  clock.now = '2026-12-03T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('m', 'autre', '2026-12-03T11:00:00.000Z')], { writeId: writeThree, expectedRevision: writeOne }) });
  assert.deepEqual(notes(store), { m: 'autre', n: 'nouvelle', a: 'a', b: 'b', c: 'c' });
  assert.deepEqual(archived, []);

  // A deletion made by hand, from the latest revision, does apply.
  clock.now = '2026-12-03T12:00:00.000Z';
  const kept = store.current.items.filter((item) => item.id !== 'b');
  const removal = await publish({ dossierId: 'dossier-1', envelope: { ...merging(kept, { writeId: writeFour, expectedRevision: writeThree }), removedIds: ['b'] } });
  assert.deepEqual(Object.keys(notes(store)).sort(), ['a', 'c', 'm', 'n']);
  assert.equal(removal.merged, false);
  assert.deepEqual(archived.map((entry) => [entry.id, entry.reason]), [['b', 'removed']]);
});

test('merge: retrying a merged write tells the device again that the list was merged', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'a', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'a', '2026-12-03T09:00:00.000Z'), timed('b', 'b', '2026-12-03T09:30:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  const stale = merging([timed('a', 'a', '2026-12-03T09:00:00.000Z'), timed('c', 'c', '2026-12-03T10:00:00.000Z')], { writeId: writeThree, expectedRevision: writeOne });
  const first = await publish({ dossierId: 'dossier-1', envelope: stale });
  const retry = await publish({ dossierId: 'dossier-1', envelope: stale });
  assert.equal(first.merged, true);
  assert.equal(retry.replay, true);
  assert.equal(retry.merged, true);
  assert.equal(retry.snapshot.items.length, 3);
  // A plain replay is not flagged.
  const plain = merging(store.current.items, { writeId: writeFour, expectedRevision: writeThree });
  await publish({ dossierId: 'dossier-1', envelope: plain });
  assert.equal((await publish({ dossierId: 'dossier-1', envelope: plain })).merged, false);
});

test('merge: a merging device never deletes by omission, even with the merge switch off', async () => {
  const store = memoryStore(null);
  const archived = [];
  const publish = createVisitRecommendationsPublisher({
    store,
    resolveWikiItem: async (id) => ({ id, title: `Bibliotheque ${id}`, imageUrl: '', tags: ['Salle de bain'], description: '' }),
    now: () => '2026-12-03T09:00:00.000Z',
    preferLocal: true,
    mergeConcurrent: false,
    archive: async (entries) => { archived.push(...entries); },
  });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'a', '2026-12-03T09:00:00.000Z'), timed('b', 'b', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  const result = await publish({ dossierId: 'dossier-1', envelope: merging([timed('n', 'n', '2026-12-03T09:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  assert.deepEqual(notes(store), { n: 'n', a: 'a', b: 'b' });
  assert.equal(result.merged, true);
  assert.deepEqual(archived, []);
  // Retrying that write is a replay, not a reused write id.
  const retry = await publish({ dossierId: 'dossier-1', envelope: merging([timed('n', 'n', '2026-12-03T09:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  assert.equal(retry.replay, true);
  assert.equal(retry.merged, true);
});

test('merge: a recommendation removed elsewhere reappears when this device changed it', async () => {
  const clock = { now: '2026-12-03T09:00:00.000Z' };
  const store = memoryStore(null);
  const { publish } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'a', '2026-12-03T09:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  await publish({ dossierId: 'dossier-1', envelope: merging([], { writeId: writeTwo, expectedRevision: writeOne }) });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'a complete hors ligne', '2026-12-03T08:30:00.000Z')], { writeId: writeThree, expectedRevision: writeOne }) });
  assert.deepEqual(notes(store), { a: 'a complete hors ligne' });
});

test('merge: without a known starting revision nothing is ever removed', async () => {
  const clock = { now: '2026-12-03T12:00:00.000Z' };
  const store = memoryStore(snapshot([{ ...storedItem('old'), updatedAt: '2026-12-03T08:00:00.000Z' }, storedItem('web-only')]));
  const { publish, archived } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('ipad-only', 'x', '2026-12-03T10:00:00.000Z')], {
    writeId: writeOne, expectedRevision: writeFour }) });
  assert.deepEqual(store.current.items.map((item) => item.id).sort(), ['ipad-only', 'old', 'web-only']);
  assert.deepEqual(archived, []);
});

test('merge: an edit time ahead of the server clock cannot beat a real later edit', () => {
  const titled = (title, at) => ({ ...timed('a', 'note', at), customTitle: title });
  const incoming = [titled('horloge en avance', '2026-12-03T18:00:00.000Z')];
  const tie = mergeVisitRecommendationItems({ server: [titled('serveur', '2026-12-03T12:00:00.000Z')], incoming, now: '2026-12-03T12:00:00.000Z' });
  assert.equal(tie.items[0].customTitle, 'serveur');
  const later = mergeVisitRecommendationItems({ server: [titled('serveur', '2026-12-03T11:59:00.000Z')], incoming, now: '2026-12-03T12:00:00.000Z' });
  assert.equal(later.items[0].customTitle, 'horloge en avance');
  assert.equal(later.archived[0].lost.customTitle, 'serveur');
});

test('merge: a build that does not merge still replaces the list, and what it had not seen is archived', async () => {
  const clock = { now: '2026-12-03T12:00:00.000Z' };
  const store = memoryStore(snapshot([storedItem('old'), storedItem('web-only')]));
  const { publish, archived } = mergingPublisher(store, { clock });
  const result = await publish({ dossierId: 'dossier-1', envelope: envelope([{ ...linkedItem('old'), note: 'ancienne app' }], {
    writeId: writeOne, expectedRevision: writeFour }) });
  assert.equal(Boolean(result.merged), false);
  assert.deepEqual(notes(store), { old: 'ancienne app' });
  assert.deepEqual(archived.map((entry) => [entry.id, entry.reason]).sort(),
    [['old', 'replaced_unseen'], ['web-only', 'removed_unseen']]);
  assert.equal(archived[0].context.baseKnown, false);
});

test('merge: nothing is written when the archive cannot be stored', async () => {
  const clock = { now: '2026-12-03T12:00:00.000Z' };
  const store = memoryStore(snapshot([{ ...storedItem('a'), note: 'serveur', updatedAt: '2026-12-03T11:00:00.000Z' }]));
  const { publish } = mergingPublisher(store, { clock, archive: async () => { throw new Error('archive down'); } });
  await assert.rejects(
    publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'ipad', '2026-12-03T10:00:00.000Z')], { writeId: writeOne, expectedRevision: writeFour }) }),
    errorCode('VISIT_RECOMMENDATIONS_ARCHIVE_FAILED', 503),
  );
  assert.equal(store.current.items[0].note, 'serveur');
  assert.equal(store.compareAndSwapCalls, 0);
});

test('merge: replaying a merged write returns the merged list without writing again', async () => {
  const clock = { now: '2026-12-03T12:00:00.000Z' };
  const store = memoryStore(snapshot([storedItem('web-only')]));
  const { publish } = mergingPublisher(store, { clock });
  const request = { dossierId: 'dossier-1', envelope: merging([timed('ipad-only', 'x', '2026-12-03T10:00:00.000Z')], { writeId: writeOne, expectedRevision: writeFour }) };
  await publish(request);
  const calls = store.compareAndSwapCalls;
  const replay = await publish(request);
  assert.equal(replay.replay, true);
  assert.deepEqual(replay.snapshot.items.map((item) => item.id).sort(), ['ipad-only', 'web-only']);
  assert.equal(store.compareAndSwapCalls, calls);
});

test('merge: the revision history keeps fingerprints and note texts of the latest revisions only', async () => {
  const files = new Map();
  const history = createVisitRecommendationsRevisionHistory({
    read: async (id) => clone(files.get(id) ?? null),
    write: async (id, payload) => { files.set(id, clone(payload)); },
    keep: 2,
  });
  await history.record('dossier-1', writeOne, [linkedItem('a')]);
  await history.record('dossier-1', writeTwo, [linkedItem('a'), linkedItem('b')]);
  await history.record('dossier-1', writeThree, []);
  assert.equal(await history.read('dossier-1', writeOne), null);
  assert.deepEqual([...(await history.read('dossier-1', writeTwo))], [
    ['a', visitRecommendationItemFingerprint(linkedItem('a'))],
    ['b', visitRecommendationItemFingerprint(linkedItem('b'))],
  ]);
  assert.equal((await history.read('dossier-1', writeTwo)).notes.get('a'), linkedItem('a').note);
  assert.equal(JSON.stringify([...files.values()]).includes(writeOne), false);
});

// A web screen that was not refreshed re-saves the list it shows while saying
// it starts from the latest revision (LEDEVIN, production, 2026-12-04).
test('merge: a screen that was not refreshed cannot bring an older text back', async () => {
  const clock = { now: '2026-12-04T10:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  const old = [timed('a', 'mesure 80 cm', '2026-12-04T10:00:00.000Z'), timed('b', 'barre', '2026-12-04T10:00:00.000Z')];
  await publish({ dossierId: 'dossier-1', envelope: merging(old, { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-04T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([
    timed('a', 'mesure 90 cm', '2026-12-04T11:00:00.000Z'), old[1],
  ], { writeId: writeTwo, expectedRevision: writeOne }) });

  // The stale screen still shows "80 cm"; the ergo edits the OTHER card.
  clock.now = '2026-12-04T12:00:00.000Z';
  const result = await publish({ dossierId: 'dossier-1', envelope: merging([
    old[0], timed('b', 'barre coudee', '2026-12-04T12:00:00.000Z'),
  ], { writeId: writeThree, expectedRevision: writeTwo }) });

  assert.deepEqual(notes(store), { a: 'mesure 90 cm', b: 'barre coudee' });
  assert.equal(result.merged, true, 'the device must apply the stored list');
  assert.equal(result.snapshot.items[0].note, 'mesure 90 cm');
  assert.deepEqual(archived.map((entry) => [entry.reason, entry.lost.note, entry.kept.note]),
    [['stale_device_copy', 'mesure 80 cm', 'mesure 90 cm']]);
});

test('merge: going back to an earlier text on purpose still applies', async () => {
  const clock = { now: '2026-12-04T10:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'mesure 80 cm', '2026-12-04T10:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-04T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'mesure 90 cm', '2026-12-04T11:00:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  clock.now = '2026-12-04T12:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'mesure 80 cm', '2026-12-04T12:00:00.000Z')], { writeId: writeThree, expectedRevision: writeTwo }) });

  assert.deepEqual(notes(store), { a: 'mesure 80 cm' });
  assert.deepEqual(archived, []);

  // And the text just left ("90 cm") is not mistaken for the current one.
  clock.now = '2026-12-04T13:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'mesure 80 cm', '2026-12-04T12:00:00.000Z')], { writeId: writeFour, expectedRevision: writeThree }) });
  assert.deepEqual(notes(store), { a: 'mesure 80 cm' });
  assert.deepEqual(archived, []);
});

test('merge: a stale copy arriving with an outdated revision is ignored too', async () => {
  const clock = { now: '2026-12-04T10:00:00.000Z' };
  const store = memoryStore(null);
  const { publish, archived } = mergingPublisher(store, { clock });
  const writeFive = '00000000-0000-4000-8000-000000000006';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'v1', '2026-12-04T10:00:00.000Z')], { writeId: writeOne, expectedRevision: null }) });
  clock.now = '2026-12-04T10:30:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'v2', '2026-12-04T10:30:00.000Z')], { writeId: writeTwo, expectedRevision: writeOne }) });
  clock.now = '2026-12-04T11:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'v3', '2026-12-04T11:00:00.000Z')], { writeId: writeThree, expectedRevision: writeTwo }) });
  // A screen showing v1 claims to start from the v2 revision.
  clock.now = '2026-12-04T12:00:00.000Z';
  await publish({ dossierId: 'dossier-1', envelope: merging([timed('a', 'v1', '2026-12-04T10:00:00.000Z')], { writeId: writeFive, expectedRevision: writeTwo }) });

  assert.deepEqual(notes(store), { a: 'v3' });
  assert.deepEqual(archived.map((entry) => entry.reason), ['stale_device_copy']);
});

test('merge: the stored hash always matches the stored list, even when the device formats edit times differently', async () => {
  // Lists saved by older builds carry edit times without a time zone; a
  // device sends the same recommendations with normalised times. The stored
  // list keeps the server's times, so its hash must be the stored list's own:
  // otherwise the row is rejected as corrupt at every later read.
  const clock = { now: '2026-12-04T10:00:00.000Z' };
  const old = (id) => ({ ...storedItem(id), createdAt: '2026-12-04T00:34:20.153993', updatedAt: '2026-12-04T00:34:45.471665' });
  const store = memoryStore(snapshot([old('a'), old('b')]));
  const { publish, history } = mergingPublisher(store, { clock });
  await history.record('dossier-1', revision, store.current.items);
  const sent = { ...linkedItem('a'), createdAt: '2026-12-03T23:34:20.153993Z', updatedAt: '2026-12-03T23:34:45.471665Z' };

  const result = await publish({
    dossierId: 'dossier-1',
    envelope: { ...merging([sent], { writeId: writeOne }), removedIds: ['b'] },
  });

  assert.equal(result.applied, true);
  assert.deepEqual(store.current.items.map((item) => item.id), ['a']);
  assert.equal(
    store.current.requestHash,
    hashVisitRecommendationsRequest({ dossierId: 'dossier-1', items: store.current.items }),
  );
});

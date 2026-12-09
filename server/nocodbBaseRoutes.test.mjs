import assert from 'node:assert/strict';
import test from 'node:test';

import { baseRoutesMode, requestOnV3Base, v2TableFromV3Table } from './nocodbBaseRoutes.mjs';

const recorder = (reply = () => ({})) => {
  const calls = [];
  const send = async (method, path, body) => { calls.push({ method, path, body }); return reply(method, path, body); };
  return { calls, send };
};

test('mode activé seulement par NOCODB_BASE_ROUTES=v3', () => {
  assert.equal(baseRoutesMode({}), '');
  assert.equal(baseRoutesMode({ NOCODB_BASE_ROUTES: 'V3' }), 'v3');
});

test('lecture : route v1 avec la base, filtres gardés', async () => {
  const { calls, send } = recorder(() => ({ list: [{ Id: 1 }], pageInfo: { isLastPage: true } }));
  const result = await requestOnV3Base({ method: 'GET', path: '/api/v2/tables/tD/records?where=(Id%2Ceq%2C1)&limit=2', baseId: 'pB', send });
  assert.deepEqual(calls, [{ method: 'GET', path: '/api/v1/db/data/noco/pB/tD?where=(Id%2Ceq%2C1)&limit=2', body: undefined }]);
  assert.deepEqual(result.list, [{ Id: 1 }]);
});

test('création : v3 par lots de 10, réponse remise au format v2', async () => {
  let next = 100;
  const { calls, send } = recorder((method, path, body) => ({ records: body.map(() => ({ id: (next += 1) })) }));
  const one = await requestOnV3Base({ method: 'POST', path: '/api/v2/tables/tD/records', body: { nom: 'a' }, baseId: 'pB', send });
  assert.deepEqual(one, { Id: 101 });
  const many = await requestOnV3Base({ method: 'POST', path: '/api/v2/tables/tD/records', body: Array.from({ length: 12 }, () => ({ nom: 'x' })), baseId: 'pB', send });
  assert.equal(many.length, 12);
  assert.deepEqual(calls.map((c) => [c.path, c.body.length]), [['/api/v3/data/pB/tD/records', 1], ['/api/v3/data/pB/tD/records', 10], ['/api/v3/data/pB/tD/records', 2]]);
  assert.deepEqual(calls[0].body, [{ fields: { nom: 'a' } }]);
});

test('mise à jour et suppression : v3 avec id', async () => {
  const { calls, send } = recorder((method, path, body) => ({ records: body.map((r) => ({ id: r.id })) }));
  const updated = await requestOnV3Base({ method: 'PATCH', path: '/api/v2/tables/tD/records', body: [{ Id: 5, nom: 'b' }], baseId: 'pB', send });
  const removed = await requestOnV3Base({ method: 'DELETE', path: '/api/v2/tables/tD/records', body: { Id: 5 }, baseId: 'pB', send });
  assert.deepEqual(calls[0], { method: 'PATCH', path: '/api/v3/data/pB/tD/records', body: [{ id: 5, fields: { nom: 'b' } }] });
  assert.deepEqual(calls[1], { method: 'DELETE', path: '/api/v3/data/pB/tD/records', body: [{ id: 5 }] });
  assert.deepEqual(updated, [{ Id: 5 }]);
  assert.deepEqual(removed, { Id: 5 });
});

test('méta de table : forme v2 avec colonne Id clé primaire et base', async () => {
  const { send } = recorder(() => ({ id: 'tD', title: 'Ergo - dossiers', fields: [
    { id: 'f1', title: 'app_sync_revision', type: 'SingleLineText' },
    { id: 'f2', title: 'beneficiaire', type: 'Links', options: { relation_type: 'mo' } },
  ] }));
  const meta = await requestOnV3Base({ method: 'GET', path: '/api/v2/meta/tables/tD', baseId: 'pB', send });
  assert.equal(meta.base_id, 'pB');
  assert.deepEqual(meta.columns.filter((c) => c.pk).map((c) => c.title), ['Id']);
  assert.equal(meta.columns.find((c) => c.title === 'app_sync_revision').uidt, 'SingleLineText');
  assert.equal(meta.columns.find((c) => c.title === 'beneficiaire').uidt, 'LinkToAnotherRecord');
  assert.equal(v2TableFromV3Table({ id: 't', fields: [{ id: 'i', title: 'Id', type: 'ID' }] }, 'pB').columns.length, 1);
});

test('liste des tables de la base ; autres routes laissées telles quelles', async () => {
  const { send } = recorder(() => ({ list: [{ id: 't1', title: 'Ergo - mobile_documents' }] }));
  const tables = await requestOnV3Base({ method: 'GET', path: '/api/v2/meta/bases/pB/tables', baseId: 'pB', send });
  assert.deepEqual(tables.list, [{ id: 't1', title: 'Ergo - mobile_documents', base_id: 'pB' }]);
  assert.equal(await requestOnV3Base({ method: 'PATCH', path: '/api/v1/db/data/bulk/noco/pB/tD/all?where=x', body: {}, baseId: 'pB', send }), undefined);
  assert.equal(await requestOnV3Base({ method: 'GET', path: '/api/v2/meta/bases/autre/tables', baseId: 'pB', send }), undefined);
});

test('NOCODB_NO_CREATE_TABLE_IDS bloque seulement la création dans les tables listées', async () => {
  const { blockedCreate, noCreateTableIds } = await import('./nocodbBaseRoutes.mjs');
  const blocked = noCreateTableIds({ NOCODB_NO_CREATE_TABLE_IDS: ' tBen , tDos ' });
  assert.equal(blocked.size, 2);
  assert.equal(blockedCreate({ method: 'POST', path: '/api/v2/tables/tBen/records', blocked })?.statusCode, 409);
  assert.equal(blockedCreate({ method: 'POST', path: '/api/v1/db/data/noco/pB/tDos', blocked })?.statusCode, 409);
  assert.equal(blockedCreate({ method: 'PATCH', path: '/api/v2/tables/tBen/records', blocked }), null);
  assert.equal(blockedCreate({ method: 'POST', path: '/api/v2/tables/tAutre/records', blocked }), null);
  assert.equal(blockedCreate({ method: 'POST', path: '/api/v2/tables/tBen/records', blocked: noCreateTableIds({}) }), null);
});

#!/usr/bin/env node
// Essai des routes que l'API ergo utiliserait sur une base NocoDB « version 3 ».
// Crée une table jetable « Ergo - zz essai API » (uuid_source, app_sync_revision,
// beneficiaires_id), y crée une ligne, la lit, la modifie (dont mise à jour conditionnelle),
// l'efface, puis supprime la table. Aucune autre table n'est touchée.
//
//   PROBE_BASE_ID=<base v3> NOCODB_URL=… NOCODB_TOKEN=… node tools/crm-mirror/probe-v3-base.mjs
//
// N'affiche que des codes, des noms de champs et des Id techniques.

import process from 'node:process';

import { createConditionalRecordWriter, validateConditionalSchema } from '../../server/nocodbConditionalWrite.mjs';
import { requestOnV3Base } from '../../server/nocodbBaseRoutes.mjs';
import { createRest } from './nocodbRest.mjs';

const env = process.env;
const baseId = env.PROBE_BASE_ID;
const title = 'Ergo - zz essai API';
if (!baseId || baseId === 'pskgbjythubfzv9') {
  console.error('PROBE_BASE_ID manquant ou interdit (jamais la base de l’app ergo).');
  process.exit(1);
}

const raw = createRest({ url: env.NOCODB_URL, token: env.NOCODB_TOKEN, retries: 0 });
const send = (method, path, body) => raw(method, path, body);
// Même chemin que l'API ergo avec NOCODB_BASE_ROUTES=v3.
const api = async ({ method, path, body }) => {
  const translated = await requestOnV3Base({ method, path, body, baseId, send });
  return translated !== undefined ? translated : send(method, path, body);
};

const results = [];
const step = async (name, fn) => {
  try {
    const detail = await fn();
    results.push({ etape: name, ok: true, ...(detail ? { detail } : {}) });
    return detail;
  } catch (error) {
    results.push({ etape: name, ok: false, erreur: String(error.message).slice(0, 300) });
    return null;
  }
};

const existing = (await api({ method: 'GET', path: `/api/v2/meta/bases/${baseId}/tables` })).list || [];
if (existing.some((t) => t.title === title)) { console.error(`La table ${title} existe déjà : à supprimer d’abord.`); process.exit(1); }
const createdTable = await send('POST', `/api/v3/meta/bases/${baseId}/tables`, { title, fields: [
  { title: 'uuid_source', type: 'SingleLineText' },
  { title: 'app_sync_revision', type: 'SingleLineText' },
  { title: 'beneficiaires_id', type: 'Number' },
] });
const T = createdTable.id;
if (!T) { console.error('Création de la table jetable impossible.'); process.exit(1); }

const meta = await step('méta v2 traduite', async () => {
  const m = await api({ method: 'GET', path: `/api/v2/meta/tables/${T}` });
  return { colonnes: m.columns.length, cle: m.columns.filter((c) => c.pk).map((c) => c.title),
    revision: m.columns.find((c) => c.title === 'app_sync_revision')?.uidt ?? 'absente',
    beneficiaires_id: m.columns.find((c) => c.title === 'beneficiaires_id')?.uidt ?? 'absente' };
});
await step('garde de schéma conditionnelle', async () => {
  const m = await api({ method: 'GET', path: `/api/v2/meta/tables/${T}` });
  validateConditionalSchema(m, { tableId: T, baseId });
  return 'acceptée';
});

const revision = '11111111-1111-4111-8111-111111111111';
const created = await step('création (v3)', async () => {
  const row = await api({ method: 'POST', path: `/api/v2/tables/${T}/records`,
    body: { uuid_source: 'essai-v3-probe', app_sync_revision: revision, beneficiaires_id: 1 } });
  return { Id: row.Id };
});
const id = created?.Id;
if (id) {
  await step('lecture par Id (v1)', async () => {
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}&limit=2` });
    return { lignes: r.list.length, champs_ok: r.list[0]?.uuid_source === 'essai-v3-probe', beneficiaires_id: r.list[0]?.beneficiaires_id };
  });
  await step('filtre sur beneficiaires_id (v1)', async () => {
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(beneficiaires_id,eq,1)~and(uuid_source,eq,essai-v3-probe)`)}&limit=5` });
    return { lignes: r.list.length };
  });
  await step('mise à jour simple (v3)', async () => {
    await api({ method: 'PATCH', path: `/api/v2/tables/${T}/records`, body: [{ Id: id, uuid_source: 'essai-v3-probe-2' }] });
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}` });
    return { relu: r.list[0]?.uuid_source };
  });
  await step('mise à jour conditionnelle v1 bulk …/all?where (garde de synchro)', async () => {
    const writeId = '22222222-2222-4222-8222-222222222222';
    const params = new URLSearchParams({ where: `(Id,eq,${id})~and(app_sync_revision,eq,${revision})` });
    const answer = await api({ method: 'PATCH', path: `/api/v1/db/data/bulk/noco/${baseId}/${T}/all?${params}`,
      body: { uuid_source: 'essai-v3-probe-3', app_sync_revision: writeId } });
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}` });
    return { reponse: answer, revision_relue: r.list[0]?.app_sync_revision === writeId ? 'nouvelle' : 'inchangée' };
  });
  await step('mise à jour conditionnelle refusée si la révision a changé', async () => {
    const params = new URLSearchParams({ where: `(Id,eq,${id})~and(app_sync_revision,eq,${revision})` });
    await api({ method: 'PATCH', path: `/api/v1/db/data/bulk/noco/${baseId}/${T}/all?${params}`, body: { uuid_source: 'NE-DOIT-PAS-PASSER' } });
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}` });
    return { protege: r.list[0]?.uuid_source !== 'NE-DOIT-PAS-PASSER' };
  });
  await step('écrivain conditionnel de l’API (bout en bout)', async () => {
    const write = createConditionalRecordWriter({ baseId, allowedTableIds: [T], request: api });
    const current = (await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}` })).list[0];
    const outcome = await write({ tableId: T, recordId: id, expectedRevision: current.app_sync_revision,
      writeId: '33333333-3333-4333-8333-333333333333', fields: { uuid_source: 'essai-v3-probe-4' } });
    return { statut: outcome.status, raison: outcome.reason };
  });
  await step('suppression (v3)', async () => {
    await api({ method: 'DELETE', path: `/api/v2/tables/${T}/records`, body: { Id: id } });
    const r = await api({ method: 'GET', path: `/api/v2/tables/${T}/records?where=${encodeURIComponent(`(Id,eq,${id})`)}` });
    return { restantes: r.list.length };
  });
}

await step('suppression de la table jetable', async () => {
  await send('DELETE', `/api/v3/meta/bases/${baseId}/tables/${T}`);
  const left = (await api({ method: 'GET', path: `/api/v2/meta/bases/${baseId}/tables` })).list || [];
  return { encore_la: left.some((t) => t.id === T) };
});

console.log(JSON.stringify({ base: baseId, table: title, meta, etapes: results }, null, 2));

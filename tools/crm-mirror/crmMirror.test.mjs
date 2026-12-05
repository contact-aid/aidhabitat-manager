import assert from 'node:assert/strict';
import test from 'node:test';

import { applySchema, buildPlan, compareBases, crmLinker, syncLinks, syncTable, tableKeysById } from './mirrorEngine.mjs';
import {
  SOURCE_UPDATED_AT, assertWritableTarget, crmDossierKey, diffRows, isScalarColumn, matchCrmDossier,
  indexCrmDossiers, matchIntervenant, mirrorRow, planTable,
} from './mirrorLib.mjs';
import { mirrorBase, readOnlyBase } from './nocodbRest.mjs';

// Base NocoDB en mémoire, avec les mêmes méthodes que nocodbRest.mjs.
function memoryBase(baseId, tables = []) {
  const state = new Map(tables.map((table) => [table.id, structuredClone(table)]));
  let nextId = 1;
  const linkStore = new Map();
  const key = (tableId, columnId, rowId) => `${tableId}:${columnId}:${rowId}`;
  return {
    baseId,
    state,
    linkStore,
    async tables() { return [...state.values()].map(({ id, title }) => ({ id, title })); },
    async table(id) { const t = state.get(id); return { id: t.id, title: t.title, columns: t.columns }; },
    async rows(id, { fields, where } = {}) {
      let rows = state.get(id).rows;
      const ids = /\(Id,in,([\d,]+)\)/.exec(where || '')?.[1]?.split(',').map(Number);
      if (ids) rows = rows.filter((row) => ids.includes(row.Id));
      return rows.map((row) => (fields ? Object.fromEntries(fields.filter((f) => f in row).map((f) => [f, row[f]])) : { ...row }));
    },
    async links(tableId, columnId, rowId) { return [...(linkStore.get(key(tableId, columnId, rowId)) || [])]; },
    async createTable(title, columns) { const id = `t${nextId++}`; state.set(id, { id, title, columns: [...columns], rows: [] }); return { id }; },
    async createColumn(tableId, column) { state.get(tableId).columns.push({ id: `c${nextId++}`, ...column }); },
    async insert(tableId, rows) { state.get(tableId).rows.push(...rows.map((row) => ({ ...row }))); return rows.map(({ Id }) => ({ Id })); },
    async update(tableId, rows) {
      const table = state.get(tableId);
      for (const row of rows) Object.assign(table.rows.find((r) => r.Id === row.Id), row);
    },
    async remove(tableId, ids) { const t = state.get(tableId); t.rows = t.rows.filter((row) => !ids.includes(row.Id)); },
    async link(tableId, columnId, rowId, ids) {
      const k = key(tableId, columnId, rowId);
      linkStore.set(k, [...(linkStore.get(k) || []), ...ids]);
    },
    async unlink(tableId, columnId, rowId, ids) {
      const k = key(tableId, columnId, rowId);
      linkStore.set(k, (linkStore.get(k) || []).filter((id) => !ids.includes(id)));
    },
  };
}

const col = (title, uidt = 'SingleLineText', extra = {}) => ({ id: `src-${title}`, title, uidt, ...extra });
const sourceTables = () => [
  {
    id: 'mBenef', title: 'Beneficiaires',
    columns: [col('Id', 'ID', { pk: true }), col('CreatedAt', 'CreatedTime', { system: true }), col('nom'), col('prenom'),
      col('dossiers', 'Links', { colOptions: { type: 'hm', fk_related_model_id: 'mDoss' } }),
      col('nb dossiers', 'Rollup', { colOptions: {} })],
    rows: [
      { Id: 4, CreatedAt: '2026-11-01', UpdatedAt: '2026-11-02', nom: 'Martin', prenom: 'Lou' },
      { Id: 9, CreatedAt: '2026-11-03', UpdatedAt: '2026-11-03', nom: 'Durand', prenom: 'Sam' },
    ],
  },
  {
    id: 'mDoss', title: '📁 dossiers',
    columns: [col('Id', 'ID', { pk: true }), col('uuid_source'), col('beneficiaires_id', 'Number'), col('status', 'SingleSelect', {
      colOptions: { options: [{ id: 'x', title: 'À visiter', color: '#fff' }] } })],
    rows: [
      { Id: 11, CreatedAt: '2026-11-01', UpdatedAt: '2026-11-05', uuid_source: 'airtable:recAAAAAAAAAAAAAA', beneficiaires_id: 4, status: 'À visiter' },
      { Id: 12, CreatedAt: '2026-11-03', UpdatedAt: '2026-11-03', uuid_source: 'crm:77', beneficiaires_id: 9, status: 'À visiter' },
      { Id: 13, CreatedAt: '2026-11-04', UpdatedAt: '2026-11-04', uuid_source: 'local-1', beneficiaires_id: 9, status: 'À visiter' },
    ],
  },
];
const crmTablesSeed = () => [{ id: 'crmDossiers', title: 'Dossiers', columns: [col('Identifiant Airtable')], rows: [] }];
const keys = tableKeysById({ beneficiaires: 'mBenef', dossiers: 'mDoss' });

test('seules les colonnes de données ordinaires sont copiées', () => {
  assert.equal(isScalarColumn(col('nom')), true);
  assert.equal(isScalarColumn(col('Id', 'ID', { pk: true })), false);
  assert.equal(isScalarColumn(col('UpdatedAt', 'LastModifiedTime')), false);
  assert.equal(isScalarColumn(col('dossiers', 'Links')), false);
  assert.equal(isScalarColumn(col('beneficiaires_id', 'ForeignKey')), false);
});

test('le plan nomme les tables « Ergo - » et ajoute les colonnes de rattachement CRM', () => {
  const plan = planTable(sourceTables()[1], null, 'dossiers');
  assert.equal(plan.targetTitle, 'Ergo - 📁 dossiers');
  const titles = plan.columnsToCreate.map((c) => c.title);
  assert.deepEqual(titles, ['uuid_source', 'beneficiaires_id', 'status', 'ergo_source_updated_at', 'ergo_source_created_at',
    'crm_dossier_id', 'crm_logement_id', 'crm_client_id']);
  assert.deepEqual(plan.columnsToCreate[2].colOptions, { options: [{ title: 'À visiter', color: '#fff' }] });
});

test('diffRows repère créations, modifications et suppressions', () => {
  const diff = diffRows(
    [{ Id: 1, UpdatedAt: 'a' }, { Id: 2, UpdatedAt: 'b2' }, { Id: 3, UpdatedAt: 'c' }],
    [{ Id: 2, [SOURCE_UPDATED_AT]: 'b' }, { Id: 3, [SOURCE_UPDATED_AT]: 'c' }, { Id: 8, [SOURCE_UPDATED_AT]: 'z' }],
  );
  assert.deepEqual(diff, { toInsert: [1], toUpdate: [2], toDelete: [8] });
});

test('mirrorRow garde l’Id de la source', () => {
  assert.deepEqual(mirrorRow({ Id: '5', UpdatedAt: 'u', CreatedAt: 'c', nom: 'X', autre: 1 }, ['nom']),
    { Id: 5, nom: 'X', ergo_source_updated_at: 'u', ergo_source_created_at: 'c' });
});

test('rattachement des dossiers au CRM par identifiant Airtable ou crm:<id>', () => {
  assert.deepEqual(crmDossierKey('crm:12'), { kind: 'crm', id: 12 });
  assert.deepEqual(crmDossierKey('airtable:recAAAAAAAAAAAAAA'), { kind: 'airtable', id: 'recAAAAAAAAAAAAAA' });
  assert.equal(crmDossierKey('temp-4'), null);
  const index = indexCrmDossiers(
    [{ Id: 1, 'Identifiant Airtable': 'recAAAAAAAAAAAAAA', Logement: [{ Id: 30 }] },
      { Id: 2, 'Identifiant Airtable': 'recBBBBBBBBBBBBBB' }, { Id: 3, 'Identifiant Airtable': 'recBBBBBBBBBBBBBB' }],
    [{ Id: 30, 'Client principal': { Id: 500 } }],
  );
  assert.deepEqual(matchCrmDossier('airtable:recAAAAAAAAAAAAAA', index).entry,
    { dossierId: 1, logementId: 30, clientId: 500, airtableId: 'recAAAAAAAAAAAAAA' });
  assert.equal(matchCrmDossier('airtable:recBBBBBBBBBBBBBB', index).status, 'ambigu');
  assert.equal(matchCrmDossier('crm:99', index).status, 'absent-du-crm');
});

test('rattachement d’un ergothérapeute : e-mail puis nom, jamais en cas de doublon', () => {
  const intervenants = [
    { Id: 1, Prénom: 'Anne', Nom: 'Ergo', 'Adresse mail': 'anne@exemple.fr' },
    { Id: 2, Prénom: 'Léa', Nom: 'Test' }, { Id: 3, Prénom: 'Lea', Nom: 'Test' },
  ];
  assert.equal(matchIntervenant({ email: 'ANNE@exemple.fr' }, intervenants), 1);
  assert.equal(matchIntervenant({ prenom: 'Léa', nom: 'Test' }, intervenants), null);
  assert.equal(matchIntervenant({ prenom: 'Anne', nom: 'Ergo' }, intervenants), 1);
});

test('garde-fous : pas d’écriture sans accord explicite ni vers la base ergo', () => {
  const ok = { sourceBaseId: 'src', targetBaseId: 'crm', expectedTargetBaseId: 'crm', allowApply: true };
  assert.doesNotThrow(() => assertWritableTarget(ok));
  assert.throws(() => assertWritableTarget({ ...ok, allowApply: false }), /CRM_MIRROR_ALLOW_APPLY/);
  assert.throws(() => assertWritableTarget({ ...ok, expectedTargetBaseId: 'autre' }), /EXPECTED/);
  assert.throws(() => assertWritableTarget({ ...ok, targetBaseId: 'pskgbjythubfzv9', expectedTargetBaseId: 'pskgbjythubfzv9' }), /app ergo/);
});

test('mirrorBase refuse d’écrire dans une table du CRM ; readOnlyBase n’a aucune écriture', async () => {
  const calls = [];
  const request = async (method, path) => {
    calls.push(`${method} ${path}`);
    if (path.endsWith('/tables')) return { list: [{ id: 'crmDossiers', title: 'Dossiers' }, { id: 'mir', title: 'Ergo - x' }] };
    return { list: [] };
  };
  const target = mirrorBase(request, 'crm');
  await target.tables();
  await assert.rejects(() => target.update('crmDossiers', [{ Id: 1 }]), /hors des tables/);
  await assert.rejects(() => target.createTable('Dossiers', []), /hors des tables/);
  await target.update('mir', [{ Id: 1 }]);
  assert.deepEqual(calls.filter((call) => !call.startsWith('GET')), ['PATCH /api/v2/tables/mir/records']);
  const source = readOnlyBase(request, 'src');
  assert.equal(source.insert, undefined);
  assert.equal(source.update, undefined);
  assert.throws(() => { source.update = () => {}; }, TypeError);
});

test('de bout en bout : schéma, copie, liens, rattachement CRM et rapport', async () => {
  const source = memoryBase('src', sourceTables());
  const target = memoryBase('crm', crmTablesSeed());
  const sourceBefore = JSON.stringify([...source.state.values()]);
  source.linkStore.set('mBenef:src-dossiers:4', [11]);
  source.linkStore.set('mBenef:src-dossiers:9', [12, 13]);

  let plan = await buildPlan({ source, target, tableKeys: keys });
  assert.equal(plan.tables.every((t) => !t.targetTableId), true);
  await applySchema({ plan, source, target });
  plan = await buildPlan({ source, target, tableKeys: keys });
  assert.equal(plan.tables.every((t) => t.targetTableId && t.columnsToCreate.length === 0), true);
  const benefTarget = plan.tables.find((t) => t.tableKey === 'beneficiaires');
  assert.ok((await target.table(benefTarget.targetTableId)).columns.some((c) => c.title === 'dossiers' && c.type === 'hm'));

  const linker = crmLinker({
    crmDossiers: [{ Id: 77, 'Identifiant Airtable': '', Logement: [{ Id: 5 }] }, { Id: 70, 'Identifiant Airtable': 'recAAAAAAAAAAAAAA' }],
    crmLogements: [{ Id: 5, 'Client principal': [{ Id: 900 }] }],
    crmIntervenants: [],
    ergoDossiers: source.state.get('mDoss').rows,
  });
  assert.deepEqual(linker.unmatched, [{ ergoDossierId: 13, uuidSource: 'local-1', raison: 'sans-identifiant' }]);

  for (const table of plan.tables) {
    const result = await syncTable({ table, source, target, crmLinksFor: linker.linksFor(table.tableKey) });
    await syncLinks({ table, rowIds: result.linkIds, source, target });
  }
  const dossiersTarget = plan.tables.find((t) => t.tableKey === 'dossiers');
  const mirrored = target.state.get(dossiersTarget.targetTableId).rows;
  assert.deepEqual(mirrored.map((r) => [r.Id, r.crm_dossier_id, r.crm_client_id]), [[11, 70, null], [12, 77, 900], [13, null, null]]);
  assert.equal(target.state.get(benefTarget.targetTableId).rows.find((r) => r.Id === 9).crm_client_id, 900);
  const benefLinkCol = (await target.table(benefTarget.targetTableId)).columns.find((c) => c.title === 'dossiers');
  assert.deepEqual(await target.links(benefTarget.targetTableId, benefLinkCol.id, 9), [12, 13]);

  let report = await compareBases({ plan, source, target });
  assert.equal(report.tables.every((t) => t.ok), true);

  // Une modification et une suppression dans la source, puis une nouvelle copie.
  source.state.get('mBenef').rows[0] = { ...source.state.get('mBenef').rows[0], nom: 'Martin-Roy', UpdatedAt: '2026-12-01' };
  source.state.get('mDoss').rows.pop();
  report = await compareBases({ plan, source, target });
  assert.equal(report.tables.find((t) => t.title === 'Beneficiaires').outdated, 1);
  assert.equal(report.tables.find((t) => t.title === '📁 dossiers').extra, 1);
  for (const table of plan.tables) await syncTable({ table, source, target, crmLinksFor: linker.linksFor(table.tableKey) });
  assert.equal(target.state.get(benefTarget.targetTableId).rows.find((r) => r.Id === 4).nom, 'Martin-Roy');
  assert.equal((await compareBases({ plan, source, target })).tables.every((t) => t.ok), true);

  // Les tables du CRM et la base source restent intactes.
  assert.deepEqual(target.state.get('crmDossiers').rows, []);
  source.state.get('mDoss').rows.push(sourceTables()[1].rows[2]);
  source.state.get('mBenef').rows[0].nom = 'Martin';
  source.state.get('mBenef').rows[0].UpdatedAt = '2026-11-02';
  assert.equal(JSON.stringify([...source.state.values()]), sourceBefore);
});

test('la copie s’arrête si NocoDB ne garde pas l’Id', async () => {
  const source = memoryBase('src', sourceTables());
  const target = memoryBase('crm', []);
  let plan = await buildPlan({ source, target, tableKeys: keys });
  await applySchema({ plan, source, target });
  plan = await buildPlan({ source, target, tableKeys: keys });
  target.insert = async (_tableId, rows) => rows.map((_, i) => ({ Id: 1000 + i }));
  await assert.rejects(() => syncTable({ table: plan.tables[0], source, target }), /Id non conservé/);
});

import assert from 'node:assert/strict';
import test from 'node:test';

import {
  FILLER_MARK, applySchema, buildPlan, compareBases, crmLinker, idKeepingInserter, keepIdsFor, syncLinks, syncTable,
  tableKeysById, targetIdMaps,
} from './mirrorEngine.mjs';
import {
  SOURCE_ID, SOURCE_UPDATED_AT, assertWritableTarget, crmDossierKey, diffRows, isScalarColumn, matchCrmDossier,
  indexCrmDossiers, matchIntervenant, mirrorRow, planTable,
} from './mirrorLib.mjs';
import { fromV3Field, mirrorBase, readOnlyBase, toV3Field } from './nocodbRest.mjs';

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
    async createColumn(tableId, column) {
      const colOptions = column.childId ? { type: column.type, fk_related_model_id: column.childId } : undefined;
      state.get(tableId).columns.push({ id: `c${nextId++}`, ...column, ...(colOptions ? { colOptions } : {}) });
    },
    async retypeColumn(tableId, columnId, uidt) { state.get(tableId).columns.find((c) => c.id === columnId).uidt = uidt; },
    async renameColumn(tableId, columnId, title) { state.get(tableId).columns.find((c) => c.id === columnId).title = title; },
    // Comme NocoDB : l'Id envoyé est ignoré, un compteur qui ne recule jamais donne le numéro.
    async insert(tableId, rows) {
      const t = state.get(tableId);
      t.seq ??= Math.max(0, ...t.rows.map((row) => row.Id));
      const created = rows.map(({ Id, ...row }) => ({ ...row, Id: (t.seq += 1) }));
      t.rows.push(...created);
      return created.map(({ Id }) => ({ Id }));
    },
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
      options: { choices: [{ id: 'x', title: 'À visiter', color: '#fff' }] } })],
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
  // Colonnes de l'app, pas du système : leurs dates viennent de l'iPad.
  assert.equal(isScalarColumn(col('created_at', 'DateTime')), true);
  assert.equal(isScalarColumn(col('updated_at', 'DateTime')), true);
  assert.equal(isScalarColumn(col('CreatedAt', 'CreatedTime', { system: true })), false);
});

test('le plan nomme les tables « Ergo - » et ajoute les colonnes de rattachement CRM', () => {
  const plan = planTable(sourceTables()[1], null, 'dossiers');
  assert.equal(plan.targetTitle, 'Ergo - 📁 dossiers');
  const titles = plan.columnsToCreate.map((c) => c.title);
  assert.deepEqual(titles, ['uuid_source', 'beneficiaires_id', 'status', 'ergo_source_updated_at', 'ergo_source_created_at',
    'ergo_source_id', 'crm_dossier_id', 'crm_logement_id', 'crm_client_id']);
  assert.deepEqual(plan.columnsToCreate[2].options, { choices: [{ title: 'À visiter', color: '#fff' }] });
});

test('diffRows repère créations, modifications et suppressions', () => {
  const diff = diffRows(
    [{ Id: 1, UpdatedAt: 'a' }, { Id: 2, UpdatedAt: 'b2' }, { Id: 3, UpdatedAt: 'c' }],
    [{ Id: 2, [SOURCE_UPDATED_AT]: 'b', [SOURCE_ID]: 2 }, { Id: 3, [SOURCE_UPDATED_AT]: 'c', [SOURCE_ID]: 3 },
      { Id: 8, [SOURCE_UPDATED_AT]: 'z', [SOURCE_ID]: 8 }],
  );
  assert.deepEqual(diff, { toInsert: [1], toUpdate: [2], toDelete: [8], targetIdOf: new Map([[2, 2], [3, 3]]) });
});

test('diffRows suit ergo_source_id quand les numéros diffèrent, et met à jour une ligne sans ce numéro', () => {
  const diff = diffRows(
    [{ Id: 40, UpdatedAt: 'a' }, { Id: 41, UpdatedAt: 'b' }, { Id: 1, UpdatedAt: 'c' }],
    [{ Id: 1, [SOURCE_UPDATED_AT]: 'c' }, { Id: 2, [SOURCE_UPDATED_AT]: 'a', [SOURCE_ID]: 40 },
      { Id: 3, [SOURCE_UPDATED_AT]: 'a', [SOURCE_ID]: 40 }],
  );
  assert.deepEqual(diff, { toInsert: [41], toUpdate: [1], toDelete: [3], targetIdOf: new Map([[1, 1], [40, 2]]) });
});

test('mirrorRow garde l’Id de la source', () => {
  assert.deepEqual(mirrorRow({ Id: '5', UpdatedAt: 'u', CreatedAt: 'c', nom: 'X', autre: 1 }, ['nom']),
    { Id: 5, nom: 'X', ergo_source_updated_at: 'u', ergo_source_created_at: 'c', ergo_source_id: 5 });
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
    return { records: [] };
  };
  const target = mirrorBase(request, 'crm');
  await target.tables();
  await assert.rejects(() => target.update('crmDossiers', [{ Id: 1 }]), /hors des tables/);
  await assert.rejects(() => target.createTable('Dossiers', []), /hors des tables/);
  await target.update('mir', [{ Id: 1 }]);
  assert.deepEqual(calls.filter((call) => !call.startsWith('GET')), ['PATCH /api/v3/data/crm/mir/records']);
  assert.equal(calls[0], 'GET /api/v3/meta/bases/crm/tables');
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

  const touched = new Map();
  for (const table of plan.tables) {
    touched.set(table, (await syncTable({ table, source, target, crmLinksFor: linker.linksFor(table.tableKey) })).linkIds);
  }
  const idMap = targetIdMaps({ plan, target });
  for (const table of plan.tables) await syncLinks({ table, rowIds: touched.get(table), source, target, idMap });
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

test('traduction des champs v3 : relations om/mo, options sans identifiants', () => {
  assert.deepEqual(fromV3Field({ id: 'f1', title: 'logements', type: 'Links', system: false,
    options: { relation_type: 'om', related_table_id: 'tL' } }).colOptions, { type: 'hm', fk_related_model_id: 'tL' });
  assert.equal(fromV3Field({ id: 'f2', title: 'beneficiaire', type: 'Links', options: { relation_type: 'mo', related_table_id: 'tB' } }).colOptions.type, 'bt');
  assert.equal(fromV3Field({ id: 'f3', title: 'Id', type: 'ID', system: true }).pk, true);
  assert.deepEqual(toV3Field({ title: 'logements', uidt: 'LinkToAnotherRecord', type: 'hm', childId: 'tL2' }),
    { title: 'logements', type: 'Links', options: { relation_type: 'om', related_table_id: 'tL2' } });
  assert.deepEqual(toV3Field({ title: 'statut', uidt: 'SingleSelect', options: { choices: [{ id: 'x', title: 'A', color: '#000' }] } }),
    { title: 'statut', type: 'SingleSelect', options: { choices: [{ title: 'A', color: '#000' }] } });
  assert.deepEqual(toV3Field({ title: 'f', uidt: 'Formula', formula_raw: '{a}' }), { title: 'f', type: 'Formula', options: { formula: '{a}' } });
});

test('les lectures v3 suivent la pagination « next » et aplatissent les enregistrements', async () => {
  const pages = {
    first: { records: [{ id: 1, fields: { nom: 'a' } }], next: 'https://n.example/api/v3/data/b/t/records?page=2' },
    second: { records: [{ id: 2, id_fields: { Id: 2 }, fields: { nom: 'b' } }], next: null },
  };
  const request = async (_method, path) => (path.includes('page=2') ? pages.second : pages.first);
  const rows = await readOnlyBase(request, 'b').rows('t', { fields: ['Id', 'nom'] });
  assert.deepEqual(rows, [{ nom: 'a', Id: 1 }, { nom: 'b', Id: 2 }]);
});

test('la copie refuse de tourner sans dates de modification lisibles', async () => {
  const tables = sourceTables();
  for (const row of tables[0].rows) { delete row.UpdatedAt; delete row.CreatedAt; }
  const source = memoryBase('src', tables);
  const target = memoryBase('crm', []);
  let plan = await buildPlan({ source, target, tableKeys: keys });
  await applySchema({ plan, source, target });
  plan = await buildPlan({ source, target, tableKeys: keys });
  await assert.rejects(() => syncTable({ table: plan.tables[0], source, target }), /dates de modification illisibles/);
});

test('les colonnes nommées par NocoDB reprennent le nom de la source', async () => {
  const { alignGeneratedColumns } = await import('./mirrorEngine.mjs');
  const source = memoryBase('src', [
    { id: 's1', title: 'logements', columns: [col('beneficiaires_id', 'ForeignKey', { system: true }),
      col('beneficiaire', 'Links', { colOptions: { type: 'bt', fk_related_model_id: 's2' } })], rows: [] },
    { id: 's2', title: 'beneficiaires', columns: [], rows: [] },
  ]);
  const target = memoryBase('crm', [
    { id: 't1', title: 'Ergo - logements', columns: [{ id: 'k1', title: 'Ergo_beneficiaires_id', uidt: 'ForeignKey' },
      { id: 'k2', title: 'Ergo - beneficiaires', uidt: 'Links', colOptions: { type: 'bt', fk_related_model_id: 't2' } }], rows: [] },
    { id: 't2', title: 'Ergo - beneficiaires', columns: [], rows: [] },
  ]);
  const plan = { tables: [{ sourceTableId: 's1', targetTableId: 't1', targetTitle: 'Ergo - logements' },
    { sourceTableId: 's2', targetTableId: 't2', targetTitle: 'Ergo - beneficiaires' }] };
  await alignGeneratedColumns({ plan, source, target, targetIdBySource: new Map([['s1', 't1'], ['s2', 't2']]) });
  assert.deepEqual((await target.table('t1')).columns.map((c) => c.title), ['beneficiaires_id', 'beneficiaire']);
});

test('une colonne UUID est créée comme texte, que l’API v3 accepte', () => {
  const plan = planTable({ id: 'e', title: 'Epci', columns: [col('uuid_source', 'UUID', { options: { default: 'x' } })] }, null, '');
  assert.deepEqual(plan.columnsToCreate[0], { title: 'uuid_source', uidt: 'SingleLineText' });
});

test('e-mail et téléphone sont copiés en texte, y compris dans une table déjà créée', async () => {
  const tables = sourceTables();
  tables[0].columns.push(col('mail', 'Email'), col('telephone', 'PhoneNumber'));
  const source = memoryBase('src', tables);
  const target = memoryBase('crm', [{ id: 'old', title: 'Ergo - Beneficiaires', rows: [],
    columns: [{ id: 'k1', title: 'mail', uidt: 'Email' }, { id: 'k2', title: 'nom', uidt: 'SingleLineText' }] }]);
  const plan = await buildPlan({ source, target, tableKeys: keys });
  const benef = plan.tables.find((t) => t.sourceTitle === 'Beneficiaires');
  assert.deepEqual(benef.columnsToCreate.find((c) => c.title === 'telephone'), { title: 'telephone', uidt: 'SingleLineText' });
  await applySchema({ plan, source, target });
  const columns = (await target.table('old')).columns;
  assert.equal(columns.find((c) => c.title === 'mail').uidt, 'SingleLineText');
});

test('le message d’erreur de NocoDB est gardé, tronqué', async () => {
  const { createRest } = await import('./nocodbRest.mjs');
  const fetchImpl = async () => ({ ok: false, status: 422, text: async () => JSON.stringify({ message: `Invalid field ${'x'.repeat(400)}` }) });
  const request = createRest({ url: 'https://n.example', token: 't', retries: 0, fetchImpl });
  await assert.rejects(() => request('POST', '/api/v3/data/b/t/records', []), (error) =>
    /^HTTP 422 POST \/api\/v3\/data\/b\/t\/records : Invalid field x+$/.test(error.message) && error.message.length < 400);
});

test('les lignes gardent leur numéro d’origine malgré les trous et une ligne déjà là', async () => {
  const target = memoryBase('crm', [{ id: 'tE', title: 'Ergo - X', columns: [], rows: [{ Id: 1, nom: 'égarée' }] }]);
  const inserter = idKeepingInserter({ target, tableId: 'tE', title: 'Ergo - X', batchSize: 3 });
  await inserter.add([{ Id: 7, nom: 'g' }, { Id: 4, nom: 'd' }]);
  await inserter.add([{ Id: 15, nom: 'o' }]);
  const rows = target.state.get('tE').rows;
  assert.deepEqual(rows.map((r) => [r.Id, r.nom]), [[1, 'égarée'], [4, 'd'], [7, 'g'], [15, 'o']]);
  assert.equal(rows.some((r) => r[SOURCE_UPDATED_AT] === FILLER_MARK), false);
});

test('une ligne dont le numéro est déjà passé arrête la copie', async () => {
  const target = memoryBase('crm', [{ id: 'tE', title: 'Ergo - X', columns: [], rows: [{ Id: 5 }] }]);
  const inserter = idKeepingInserter({ target, tableId: 'tE', title: 'Ergo - X' });
  await assert.rejects(inserter.add([{ Id: 3 }]), /Id non conservé.*recréer/);
  assert.deepEqual(target.state.get('tE').rows.map((r) => r.Id), [5]);
});

test('la copie remplace la ligne égarée et recrée les lignes à leur numéro', async () => {
  const source = memoryBase('src', [{ id: 'sB', title: 'beneficiaires', columns: [], rows: [
    { Id: 1, nom: 'un', UpdatedAt: '2026-01-01' }, { Id: 54, nom: 'cinquante-quatre', UpdatedAt: '2026-01-02' },
  ] }]);
  const target = memoryBase('crm', [{ id: 'tB', title: 'Ergo - beneficiaires', columns: [], rows: [
    { Id: 1, nom: 'cinquante-quatre', [SOURCE_UPDATED_AT]: '2026-01-02' },
  ] }]);
  const table = { sourceTableId: 'sB', targetTableId: 'tB', targetTitle: 'Ergo - beneficiaires', copiedColumns: ['nom'] };
  await syncTable({ table, source, target, full: true });
  assert.deepEqual(target.state.get('tB').rows.map((r) => [r.Id, r.nom]).sort((a, b) => a[0] - b[0]), [[1, 'un'], [54, 'cinquante-quatre']]);
});

test('une table très creuse prend de nouveaux numéros, ses liens suivent', async () => {
  assert.equal(keepIdsFor({ tableKey: 'mobile_document_chunks', targetLight: [], toInsert: [5, 90000] }), false);
  assert.equal(keepIdsFor({ tableKey: 'beneficiaires', targetLight: [], toInsert: [5, 90000] }), true);
  assert.equal(keepIdsFor({ tableKey: '', targetLight: [], toInsert: [3, 8] }), true);
  const source = memoryBase('src', [
    { id: 'sD', title: 'docs', columns: [], rows: [{ Id: 500, nom: 'd', UpdatedAt: 'u' }] },
    { id: 'sC', title: 'chunks', columns: [], rows: [{ Id: 70000, txt: 'a', UpdatedAt: 'u' }, { Id: 90000, txt: 'b', UpdatedAt: 'u' }] },
  ]);
  source.linkStore.set('sD:lien:500', [70000, 90000]);
  source.state.get('sD').columns.push({ id: 'lien', title: 'chunks' });
  const target = memoryBase('crm', [
    { id: 'tD', title: 'Ergo - docs', columns: [{ id: 'tl', title: 'chunks' }], rows: [] },
    { id: 'tC', title: 'Ergo - chunks', columns: [], rows: [] },
  ]);
  const plan = { tables: [
    { sourceTableId: 'sD', targetTableId: 'tD', targetTitle: 'Ergo - docs', tableKey: '', copiedColumns: ['nom'],
      relations: [{ title: 'chunks', type: 'hm', relatedSourceTableId: 'sC' }] },
    { sourceTableId: 'sC', targetTableId: 'tC', targetTitle: 'Ergo - chunks', tableKey: '', copiedColumns: ['txt'], relations: [] },
  ] };
  for (const table of plan.tables) await syncTable({ table, source, target, full: true });
  assert.deepEqual(target.state.get('tC').rows.map((r) => [r.Id, r[SOURCE_ID], r.txt]), [[1, 70000, 'a'], [2, 90000, 'b']]);
  assert.deepEqual(target.state.get('tD').rows.map((r) => r.Id), [500]);
  await syncLinks({ table: plan.tables[0], rowIds: [500], source, target, idMap: targetIdMaps({ plan, target }) });
  assert.deepEqual(target.linkStore.get('tD:tl:500'), [1, 2]);
  // Deuxième passage : rien à refaire.
  const again = await syncTable({ table: plan.tables[1], source, target });
  assert.deepEqual([again.toInsert, again.toUpdate, again.toDelete], [[], [], []]);
});

test('les écritures partent par lots de 10 lignes au plus', async () => {
  const sizes = [];
  const request = async (method, url, body) => {
    if (method === 'GET') return { list: [{ id: 'tE', title: 'Ergo - X' }] };
    sizes.push(body.length);
    return { records: body.map((_, i) => ({ id: i + 1, fields: {} })) };
  };
  const base = mirrorBase(request, 'b');
  await base.tables();
  const created = await base.insert('tE', Array.from({ length: 23 }, () => ({ a: 1 })));
  await base.remove('tE', Array.from({ length: 12 }, (_, i) => i + 1));
  assert.equal(created.length, 23);
  assert.deepEqual(sizes, [10, 10, 3, 10, 2]);
});

test('une colonne « utilisateur NocoDB » est copiée en texte (e-mail du compte)', () => {
  const plan = planTable({ id: 's', title: 'ergotherapeutes', columns: [{ id: 'u', title: 'User', uidt: 'User' }] }, null, 'ergotherapeutes');
  assert.deepEqual(plan.columnsToCreate[0], { title: 'User', uidt: 'SingleLineText' });
  assert.deepEqual(plan.textColumns, ['User']);
  const row = mirrorRow({ Id: 2, User: [{ id: 'usX', email: 'a@b.fr' }] }, plan.copiedColumns, {}, plan.textColumns);
  assert.equal(row.User, 'a@b.fr');
  assert.equal(mirrorRow({ Id: 3, User: null }, plan.copiedColumns, {}, plan.textColumns).User, null);
});

test('un texte de plus de 100 000 caractères est laissé vide et signalé, la copie continue', async () => {
  const source = memoryBase('src', [{ id: 'sW', title: 'wiki', columns: [], rows: [
    { Id: 1, photo: 'x'.repeat(100001), nom: 'a', UpdatedAt: 'u' }, { Id: 2, photo: 'ok', nom: 'b', UpdatedAt: 'u' },
  ] }]);
  const target = memoryBase('crm', [{ id: 'tW', title: 'Ergo - wiki', columns: [], rows: [] }]);
  const table = { sourceTableId: 'sW', targetTableId: 'tW', targetTitle: 'Ergo - wiki', tableKey: '', copiedColumns: ['photo', 'nom'] };
  const result = await syncTable({ table, source, target, full: true });
  assert.deepEqual(target.state.get('tW').rows.map((r) => [r.Id, r.photo, r.nom]), [[1, null, 'a'], [2, 'ok', 'b']]);
  assert.deepEqual(result.tooLong, [{ id: 1, colonne: 'photo', longueur: 100001 }]);
});

test('une clé étrangère (…_id) devient une colonne numérique copiée telle quelle', () => {
  const plan = planTable({ id: 's', title: 'dossiers', columns: [
    { id: 'f', title: 'beneficiaires_id', uidt: 'ForeignKey', system: true },
    { id: 'n', title: 'nom', uidt: 'SingleLineText' },
  ] }, null, '');
  assert.deepEqual(plan.columnsToCreate.find((c) => c.title === 'beneficiaires_id'), { title: 'beneficiaires_id', uidt: 'Number' });
  assert.deepEqual(mirrorRow({ Id: 4, nom: 'x', beneficiaires_id: 9 }, plan.copiedColumns).beneficiaires_id, 9);
});

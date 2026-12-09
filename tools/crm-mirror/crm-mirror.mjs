#!/usr/bin/env node
// Copie à sens unique de la base app ergo vers des tables « Ergo - … » de la base CRM.
//
//   node tools/crm-mirror/crm-mirror.mjs plan   [--out fichier.json]   lecture seule
//   node tools/crm-mirror/crm-mirror.mjs schema [--apply]              crée tables et colonnes
//   node tools/crm-mirror/crm-mirror.mjs sync   [--apply] [--full]     copie les lignes
//                                    [--avec-mots-de-passe]  copie finale de la bascule seulement
//   node tools/crm-mirror/crm-mirror.mjs report [--out fichier.json]   lecture seule
//
// Sans --apply, rien n'est écrit. Avec --apply, il faut aussi CRM_MIRROR_ALLOW_APPLY=1 et
// CRM_MIRROR_EXPECTED_TARGET_BASE_ID égal à CRM_MIRROR_TARGET_BASE_ID. La base de l'app ergo
// n'est jamais modifiée ; dans la base CRM, seules les tables « Ergo - … » le sont.
// Mode d'emploi : docs/bascule-base-crm.md

import { mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import process from 'node:process';

import dotenv from 'dotenv';

import { resolveNocodbTables } from '../../server/nocodbTables.mjs';
import {
  applySchema, buildPlan, compareBases, crmLinker, syncLinks, syncTable, tableKeysById, targetIdMaps,
} from './mirrorEngine.mjs';
import { SOURCE_ID, SOURCE_UPDATED_AT, assertWritableTarget, diffRows } from './mirrorLib.mjs';
import { createRest, mirrorBase, readOnlyBase } from './nocodbRest.mjs';

dotenv.config({ path: '.env.local', quiet: true });
dotenv.config({ quiet: true });

const env = process.env;
const [command = 'plan', ...args] = process.argv.slice(2);
const apply = args.includes('--apply');
const full = args.includes('--full');
const outIndex = args.indexOf('--out');
const outPath = outIndex >= 0 ? args[outIndex + 1] : '';
const log = (message) => console.error(`[crm-mirror] ${message}`);

const sourceConfig = {
  url: env.CRM_MIRROR_SOURCE_URL || env.NOCODB_API_URL,
  token: env.CRM_MIRROR_SOURCE_TOKEN || env.NOCODB_API_TOKEN,
  baseId: env.CRM_MIRROR_SOURCE_BASE_ID || env.NOCODB_BASE_ID,
};
const targetConfig = {
  url: env.CRM_MIRROR_TARGET_URL,
  token: env.CRM_MIRROR_TARGET_TOKEN,
  baseId: env.CRM_MIRROR_TARGET_BASE_ID,
};
const crmTables = {
  dossiers: env.CRM_MIRROR_CRM_DOSSIERS_TABLE || 'mw9pwg88azapz21',
  logements: env.CRM_MIRROR_CRM_LOGEMENTS_TABLE || 'mie10ojbja5an79',
  intervenants: env.CRM_MIRROR_CRM_INTERVENANTS_TABLE || 'mwo6j0a718yl5fi',
};

const fail = (message) => { log(`ÉCHEC : ${message}`); process.exit(1); };
for (const [name, config] of [['source', sourceConfig], ['cible', targetConfig]]) {
  if (!config.url || !config.token || !config.baseId) fail(`configuration ${name} incomplète (URL, jeton, base)`);
}
if (sourceConfig.baseId === targetConfig.baseId) fail('la base source et la base cible sont identiques');

const delayMs = Number(env.CRM_MIRROR_REQUEST_DELAY_MS) || 0;
const source = readOnlyBase(createRest({ ...sourceConfig, delayMs }), sourceConfig.baseId);
const targetRequest = createRest({ ...targetConfig, delayMs });
// Tables CRM lues pour le rattachement (Dossiers, Logements, Intervenants) : base CRM par défaut,
// autre base possible pour une copie d'essai (CRM_MIRROR_CRM_BASE_ID).
const crm = readOnlyBase(targetRequest, env.CRM_MIRROR_CRM_BASE_ID || targetConfig.baseId);
const target = mirrorBase(targetRequest, targetConfig.baseId);

if (apply) {
  try {
    assertWritableTarget({
      sourceBaseId: sourceConfig.baseId,
      targetBaseId: targetConfig.baseId,
      expectedTargetBaseId: env.CRM_MIRROR_EXPECTED_TARGET_BASE_ID,
      allowApply: env.CRM_MIRROR_ALLOW_APPLY === '1',
    });
  } catch (error) { fail(error.message); }
}

const output = async (value) => {
  const text = JSON.stringify(value, null, 2);
  if (!outPath) { console.log(text); return; }
  await mkdir(path.dirname(path.resolve(outPath)), { recursive: true });
  await writeFile(path.resolve(outPath), text);
  log(`écrit : ${path.resolve(outPath)}`);
};

const tableKeys = tableKeysById(resolveNocodbTables());
const plan = await buildPlan({ source, target, tableKeys, log });
// Les mots de passe des comptes ergo ne partent dans la base CRM qu'à la copie finale de la bascule.
const withPasswords = args.includes('--avec-mots-de-passe');
for (const table of plan.tables) {
  if (table.tableKey === 'ergotherapeutes' && !withPasswords) {
    table.copiedColumns = table.copiedColumns.filter((title) => title !== 'mot_de_passe');
  }
}
if (plan.crmTablesWithSameName.length) log(`attention, tables CRM au même nom : ${plan.crmTablesWithSameName.join(', ')}`);

const summary = () => ({
  sourceBaseId: sourceConfig.baseId,
  targetBaseId: targetConfig.baseId,
  tables: plan.tables.map((table) => ({
    source: table.sourceTitle,
    cible: table.targetTitle,
    existe: Boolean(table.targetTableId),
    colonnesACreer: table.columnsToCreate.map((column) => column.title),
    relations: table.relations.map((relation) => `${relation.title} (${relation.type})`),
    calculees: table.derived.map((column) => `${column.title} (${column.uidt})`),
  })),
});

if (command === 'plan') {
  await output({ mode: 'lecture seule', ...summary() });
} else if (command === 'schema') {
  if (!apply) { await output({ mode: 'simulation', ...summary() }); process.exit(0); }
  await applySchema({ plan, source, target, log });
  await output({ mode: 'appliqué', ...summary() });
} else if (command === 'sync') {
  const missing = plan.tables.filter((table) => !table.targetTableId).map((table) => table.targetTitle);
  if (missing.length) fail(`tables absentes de la base CRM, lancer « schema --apply » : ${missing.join(', ')}`);
  const missingCols = plan.tables.filter((table) => table.columnsToCreate.length).map((table) => table.targetTitle);
  if (missingCols.length) fail(`colonnes absentes de la copie, lancer « schema --apply » : ${missingCols.join(', ')}`);
  const dossiersTable = plan.tables.find((table) => table.tableKey === 'dossiers');
  const logementsTable = plan.tables.find((table) => table.tableKey === 'logements');
  const [crmDossiers, crmLogements, crmIntervenants, ergoDossiers, ergoLogements] = await Promise.all([
    crm.rows(crmTables.dossiers, { fields: ['Id', 'Identifiant Airtable', 'Logement'] }),
    crm.rows(crmTables.logements, { fields: ['Id', 'Client principal'] }),
    crm.rows(crmTables.intervenants, { fields: ['Id', 'Prénom', 'Nom', 'Adresse mail'] }),
    source.rows(dossiersTable.sourceTableId, { fields: ['Id', 'uuid_source', 'beneficiaires_id', 'beneficiaire'] }),
    logementsTable ? source.rows(logementsTable.sourceTableId, { fields: ['Id', 'beneficiaires_id', 'beneficiaire'] }) : [],
  ]);
  const linker = crmLinker({ crmDossiers, crmLogements, crmIntervenants, ergoDossiers, ergoLogements });
  if (!apply) {
    const result = [];
    for (const table of plan.tables) {
      const sourceLight = await source.rows(table.sourceTableId, { fields: ['Id', 'CreatedAt', 'UpdatedAt'] });
      const targetLight = await target.rows(table.targetTableId, { fields: ['Id', SOURCE_UPDATED_AT, SOURCE_ID] });
      const diff = diffRows(sourceLight, targetLight);
      result.push({ table: table.targetTitle, aCreer: diff.toInsert.length, aModifier: diff.toUpdate.length, aRetirer: diff.toDelete.length });
    }
    await output({ mode: 'simulation', tables: result, dossiersNonRelies: linker.unmatched.length });
    process.exit(0);
  }
  const touched = new Map();
  for (const table of plan.tables) {
    const result = await syncTable({ table, source, target, crmLinksFor: linker.linksFor(table.tableKey), full, log });
    touched.set(table.sourceTableId, result.linkIds);
  }
  const idMap = targetIdMaps({ plan, target });
  let linkChanges = 0;
  for (const table of plan.tables) {
    linkChanges += await syncLinks({ table, rowIds: touched.get(table.sourceTableId) || [], source, target, idMap, log });
  }
  await output({ mode: 'appliqué', liensModifies: linkChanges, dossiersNonRelies: linker.unmatched });
} else if (command === 'report') {
  const report = await compareBases({ plan, source, target });
  const ok = report.tables.every((table) => table.ok) && report.missingColumns.length === 0;
  await output({ date: new Date().toISOString(), ok, ...report });
  if (!ok) process.exitCode = 2;
} else {
  fail(`commande inconnue : ${command}`);
}

// Étapes de la copie à sens unique : plan, schéma, données, liens CRM, rapport.
// `source` est en lecture seule ; `target` n'écrit que dans les tables « Ergo - … ».

import {
  CRM_LINK_COLUMNS, SOURCE_UPDATED_AT, diffRows, indexCrmDossiers, isMirrorTitle,
  matchCrmDossier, matchIntervenant, mirrorRow, mirrorTitle, planTable,
} from './mirrorLib.mjs';

const byTitle = (tables) => new Map(tables.map((table) => [table.title, table]));
const chunk = (items, size) => Array.from({ length: Math.ceil(items.length / size) }, (_, i) => items.slice(i * size, i * size + size));

/** Clé applicative (beneficiaires, dossiers…) de chaque table source, par identifiant. */
export function tableKeysById(tableIds) {
  return new Map(Object.entries(tableIds).map(([key, id]) => [id, key]));
}

export async function buildPlan({ source, target, tableKeys, log = () => {} }) {
  const sourceTables = (await source.tables()).filter((table) => !String(table.title).startsWith('_nc_m2m'));
  const targetTables = byTitle(await target.tables());
  const plans = [];
  for (const meta of sourceTables) {
    const sourceTable = await source.table(meta.id);
    const targetMeta = targetTables.get(mirrorTitle(sourceTable.title));
    const targetTable = targetMeta ? await target.table(targetMeta.id) : null;
    plans.push(planTable(sourceTable, targetTable, tableKeys.get(meta.id) || ''));
    log(`plan ${sourceTable.title}`);
  }
  const clash = [...targetTables.keys()].filter((title) => !isMirrorTitle(title)
    && plans.some((plan) => plan.sourceTitle === title));
  return { tables: plans, crmTablesWithSameName: clash };
}

export async function applySchema({ plan, source, target, log = () => {} }) {
  // 1. Tables et colonnes ordinaires.
  for (const table of plan.tables) {
    if (!table.targetTableId) {
      const created = await target.createTable(table.targetTitle, [
        { title: 'Id', column_name: 'id', uidt: 'ID', pk: true, ai: true },
      ]);
      table.targetTableId = created.id;
      log(`table créée ${table.targetTitle}`);
    }
    for (const column of table.columnsToCreate) {
      await target.createColumn(table.targetTableId, column);
      log(`colonne ${table.targetTitle}.${column.title}`);
    }
    table.columnsToCreate = [];
  }
  const targetIdBySource = new Map(plan.tables.map((table) => [table.sourceTableId, table.targetTableId]));
  // 2. Relations entre tables copiées (le côté « appartient à » naît avec son pendant).
  for (const table of plan.tables) {
    const existing = new Set((await target.table(table.targetTableId)).columns.map((column) => column.title));
    for (const relation of table.relations) {
      if (existing.has(relation.title) || !['hm', 'mm'].includes(relation.type)) continue;
      const childId = targetIdBySource.get(relation.relatedSourceTableId);
      if (!childId) { log(`relation ignorée (table liée absente) ${table.sourceTitle}.${relation.title}`); continue; }
      await target.createColumn(table.targetTableId, {
        title: relation.title, uidt: 'LinkToAnotherRecord', parentId: table.targetTableId, childId, type: relation.type,
      });
      log(`relation ${table.targetTitle}.${relation.title}`);
    }
  }
  // 3. Lookups, formules, cumuls : mêmes titres, donc mêmes références.
  for (const table of plan.tables) {
    const sourceTable = await source.table(table.sourceTableId);
    const targetTable = await target.table(table.targetTableId);
    const targetCol = (tableMeta, title) => tableMeta.columns.find((column) => column.title === title);
    for (const derived of table.derived) {
      if (targetCol(targetTable, derived.title)) continue;
      const column = targetCol(sourceTable, derived.title);
      const options = column?.colOptions || {};
      if (derived.uidt === 'Formula') {
        await target.createColumn(table.targetTableId, { title: derived.title, uidt: 'Formula', formula_raw: options.formula_raw });
      } else {
        const relationSource = sourceTable.columns.find((col) => col.id === options.fk_relation_column_id);
        const relationTarget = relationSource && targetCol(targetTable, relationSource.title);
        const relatedSource = relationSource && await source.table(relationSource.colOptions.fk_related_model_id);
        const pickedSource = relatedSource?.columns.find((col) => col.id === (options.fk_lookup_column_id || options.fk_rollup_column_id));
        const relatedTargetId = relationSource && targetIdBySource.get(relationSource.colOptions.fk_related_model_id);
        const pickedTarget = pickedSource && relatedTargetId && targetCol(await target.table(relatedTargetId), pickedSource.title);
        if (!relationTarget || !pickedTarget) { log(`à recréer à la main : ${table.targetTitle}.${derived.title}`); continue; }
        await target.createColumn(table.targetTableId, derived.uidt === 'Lookup'
          ? { title: derived.title, uidt: 'Lookup', fk_relation_column_id: relationTarget.id, fk_lookup_column_id: pickedTarget.id }
          : { title: derived.title, uidt: 'Rollup', fk_relation_column_id: relationTarget.id,
            fk_rollup_column_id: pickedTarget.id, rollup_function: options.rollup_function });
      }
      log(`colonne calculée ${table.targetTitle}.${derived.title}`);
    }
  }
  return plan;
}

/** Copie les lignes nouvelles ou modifiées, retire celles supprimées dans la source. */
export async function syncTable({ table, source, target, crmLinksFor = () => ({}), full = false, log = () => {} }) {
  const light = ['Id', 'CreatedAt', 'UpdatedAt'];
  const [sourceLight, targetLight] = await Promise.all([
    source.rows(table.sourceTableId, { fields: light }),
    target.rows(table.targetTableId, { fields: ['Id', SOURCE_UPDATED_AT] }),
  ]);
  const diff = diffRows(sourceLight, targetLight);
  const changedIds = new Set([...diff.toInsert, ...diff.toUpdate]);
  const wanted = full ? sourceLight.map((row) => Number(row.Id)) : [...changedIds];
  const fields = ['Id', 'CreatedAt', 'UpdatedAt', ...table.copiedColumns];
  for (const ids of chunk(wanted, 100)) {
    const rows = await source.rows(table.sourceTableId, { fields, where: `(Id,in,${ids.join(',')})` });
    const inserts = rows.filter((row) => diff.toInsert.includes(Number(row.Id)))
      .map((row) => mirrorRow(row, table.copiedColumns, crmLinksFor(row)));
    const updates = rows.filter((row) => !diff.toInsert.includes(Number(row.Id)))
      .map((row) => mirrorRow(row, table.copiedColumns, crmLinksFor(row)));
    if (inserts.length) {
      const created = await target.insert(table.targetTableId, inserts);
      const lost = created.map((row, i) => [Number(row.Id), inserts[i].Id]).filter(([got, sent]) => got !== sent);
      if (lost.length) throw new Error(`${table.targetTitle} : Id non conservé (${lost[0][1]} devenu ${lost[0][0]}). Copie arrêtée.`);
    }
    if (updates.length) await target.update(table.targetTableId, updates);
  }
  for (const ids of chunk(diff.toDelete, 100)) await target.remove(table.targetTableId, ids);
  log(`${table.targetTitle} : +${diff.toInsert.length} ~${diff.toUpdate.length} -${diff.toDelete.length}`);
  return { ...diff, linkIds: full ? wanted : [...changedIds] };
}

/** Recopie les liens entre lignes pour les lignes touchées (côté « a plusieurs » uniquement). */
export async function syncLinks({ table, rowIds, source, target, log = () => {} }) {
  const relations = table.relations.filter((relation) => ['hm', 'mm'].includes(relation.type));
  if (!relations.length || !rowIds.length) return 0;
  const [sourceMeta, targetMeta] = await Promise.all([source.table(table.sourceTableId), target.table(table.targetTableId)]);
  let changes = 0;
  for (const relation of relations) {
    const sourceColumn = sourceMeta.columns.find((column) => column.title === relation.title);
    const targetColumn = targetMeta.columns.find((column) => column.title === relation.title);
    if (!sourceColumn || !targetColumn) { log(`lien absent de la copie : ${table.targetTitle}.${relation.title}`); continue; }
    for (const rowId of rowIds) {
      const [want, have] = await Promise.all([
        source.links(table.sourceTableId, sourceColumn.id, rowId),
        target.links(table.targetTableId, targetColumn.id, rowId),
      ]);
      const add = want.filter((id) => !have.includes(id));
      const drop = have.filter((id) => !want.includes(id));
      await target.unlink(table.targetTableId, targetColumn.id, rowId, drop);
      await target.link(table.targetTableId, targetColumn.id, rowId, add);
      changes += add.length + drop.length;
    }
  }
  return changes;
}

/**
 * Calcule les colonnes crm_* de chaque ligne à partir des dossiers et intervenants du CRM
 * (lus, jamais modifiés). Rend aussi la liste des dossiers non reliés pour le rapport.
 */
export function crmLinker({ crmDossiers, crmLogements, crmIntervenants, ergoDossiers }) {
  const index = indexCrmDossiers(crmDossiers, crmLogements);
  const byBeneficiary = new Map();
  const unmatched = [];
  const dossierLinks = new Map();
  for (const dossier of ergoDossiers) {
    const match = matchCrmDossier(dossier.uuid_source, index);
    if (match.entry) {
      dossierLinks.set(Number(dossier.Id), match.entry);
      const beneficiaryId = Number(dossier.beneficiaires_id);
      if (beneficiaryId && !byBeneficiary.has(beneficiaryId)) byBeneficiary.set(beneficiaryId, match.entry);
    } else {
      unmatched.push({ ergoDossierId: Number(dossier.Id), uuidSource: String(dossier.uuid_source ?? ''), raison: match.status });
    }
  }
  const linksFor = (tableKey) => (row) => {
    const empty = Object.fromEntries((CRM_LINK_COLUMNS[tableKey] || []).map((title) => [title, null]));
    if (tableKey === 'dossiers') {
      const entry = dossierLinks.get(Number(row.Id));
      return { ...empty, crm_dossier_id: entry?.dossierId ?? null, crm_logement_id: entry?.logementId ?? null,
        crm_client_id: entry?.clientId ?? null };
    }
    if (tableKey === 'beneficiaires') return { ...empty, crm_client_id: byBeneficiary.get(Number(row.Id))?.clientId ?? null };
    if (tableKey === 'logements') {
      return { ...empty, crm_logement_id: byBeneficiary.get(Number(row.beneficiaires_id))?.logementId ?? null };
    }
    if (tableKey === 'ergotherapeutes') return { ...empty, crm_intervenant_id: matchIntervenant(row, crmIntervenants) };
    return {};
  };
  return { linksFor, unmatched };
}

export async function compareBases({ plan, source, target }) {
  const tables = [];
  const missingColumns = [];
  for (const table of plan.tables) {
    const sourceRows = await source.rows(table.sourceTableId, { fields: ['Id', 'CreatedAt', 'UpdatedAt'] });
    const targetRows = table.targetTableId
      ? await target.rows(table.targetTableId, { fields: ['Id', SOURCE_UPDATED_AT] }) : null;
    const diff = targetRows ? diffRows(sourceRows, targetRows) : null;
    tables.push({
      title: table.sourceTitle,
      sourceRows: sourceRows.length,
      targetRows: targetRows ? targetRows.length : null,
      missing: diff ? diff.toInsert.length : null,
      outdated: diff ? diff.toUpdate.length : null,
      extra: diff ? diff.toDelete.length : null,
      ok: Boolean(diff) && diff.toInsert.length + diff.toUpdate.length + diff.toDelete.length === 0,
    });
    if (!table.targetTableId) continue;
    const [sourceMeta, targetMeta] = await Promise.all([source.table(table.sourceTableId), target.table(table.targetTableId)]);
    const present = new Set(targetMeta.columns.map((column) => column.title));
    for (const column of sourceMeta.columns) {
      if (!column.system && !present.has(column.title) && !String(column.title).startsWith('_nc_m2m')) {
        missingColumns.push(`${table.sourceTitle}.${column.title} (${column.uidt})`);
      }
    }
  }
  return { tables, missingColumns };
}

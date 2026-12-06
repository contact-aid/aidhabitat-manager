// Étapes de la copie à sens unique : plan, schéma, données, liens CRM, rapport.
// `source` est en lecture seule ; `target` n'écrit que dans les tables « Ergo - … ».

import {
  CREATE_AS_TEXT, CRM_LINK_COLUMNS, KEEP_ID_TABLES, SOURCE_ID, SOURCE_UPDATED_AT, diffRows, sourceKeyOf, indexCrmDossiers, isMirrorTitle,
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
      // La première colonne part avec la table : NocoDB n'ajoute alors pas de colonne « Titre ».
      const first = table.columnsToCreate.shift();
      const created = await target.createTable(table.targetTitle, [
        { title: 'Id', column_name: 'id', uidt: 'ID', pk: true, ai: true }, ...(first ? [first] : []),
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
  // 1 bis. Colonnes déjà créées avec un type qui valide les valeurs : passées en texte.
  if (typeof target.retypeColumn === 'function') {
    for (const table of plan.tables) {
      const sourceMeta = await source.table(table.sourceTableId);
      const targetMeta = await target.table(table.targetTableId);
      for (const column of sourceMeta.columns.filter((col) => CREATE_AS_TEXT.has(col.uidt))) {
        const twin = targetMeta.columns.find((col) => col.title === column.title);
        if (twin && twin.uidt !== 'SingleLineText') {
          await target.retypeColumn(table.targetTableId, twin.id, 'SingleLineText');
          log(`colonne passée en texte ${table.targetTitle}.${column.title}`);
        }
      }
    }
  }
  const targetIdBySource = new Map(plan.tables.map((table) => [table.sourceTableId, table.targetTableId]));
  // 2. Relations entre tables copiées (le côté « appartient à » naît avec son pendant ;
  //    une relation « plusieurs à plusieurs » n'est créée que d'un côté).
  const manyToMany = new Set();
  for (const table of plan.tables) {
    const existing = new Set((await target.table(table.targetTableId)).columns.map((column) => column.title));
    for (const relation of table.relations) {
      if (existing.has(relation.title) || !['hm', 'mm'].includes(relation.type)) continue;
      const childId = targetIdBySource.get(relation.relatedSourceTableId);
      if (!childId) { log(`relation ignorée (table liée absente) ${table.sourceTitle}.${relation.title}`); continue; }
      if (relation.type === 'mm') {
        const pair = [table.sourceTableId, relation.relatedSourceTableId].sort().join('|');
        if (manyToMany.has(pair)) continue;
        manyToMany.add(pair);
      }
      await target.createColumn(table.targetTableId, {
        title: relation.title, uidt: 'LinkToAnotherRecord', parentId: table.targetTableId, childId, type: relation.type,
      });
      log(`relation ${table.targetTitle}.${relation.title}`);
    }
  }
  // 3. Le côté « appartient à » des relations et les clés étrangères (ex. `beneficiaires_id`)
  //    naissent avec des noms choisis par NocoDB : on leur redonne le nom de la source,
  //    car l'API ergo les lit par leur nom.
  await alignGeneratedColumns({ plan, source, target, targetIdBySource, log });
  // 4. Lookups, formules, cumuls. Les identifiants de champs de leurs options sont traduits
  //    de la source vers la copie par le titre de la colonne.
  const sourceMetas = new Map();
  const targetMetas = new Map();
  for (const table of plan.tables) {
    sourceMetas.set(table.sourceTableId, await source.table(table.sourceTableId));
    targetMetas.set(table.targetTableId, await target.table(table.targetTableId));
  }
  const translate = new Map();
  for (const table of plan.tables) {
    const targetMeta = targetMetas.get(table.targetTableId);
    for (const column of sourceMetas.get(table.sourceTableId).columns) {
      const twin = targetMeta.columns.find((col) => col.title === column.title);
      if (twin) translate.set(column.id, twin.id);
    }
    translate.set(table.sourceTableId, table.targetTableId);
  }
  for (const table of plan.tables) {
    const sourceMeta = sourceMetas.get(table.sourceTableId);
    const targetMeta = targetMetas.get(table.targetTableId);
    for (const derived of table.derived) {
      if (targetMeta.columns.some((column) => column.title === derived.title)) continue;
      const column = sourceMeta.columns.find((col) => col.title === derived.title);
      if (derived.uidt === 'Formula') {
        await target.createColumn(table.targetTableId, { title: derived.title, uidt: 'Formula', formula_raw: column?.colOptions?.formula_raw });
        log(`formule ${table.targetTitle}.${derived.title}`);
        continue;
      }
      const options = {};
      let complete = true;
      for (const [key, value] of Object.entries(column?.options || {})) {
        if (typeof value === 'string' && /_id$/.test(key)) {
          if (translate.has(value)) options[key] = translate.get(value);
          else complete = false;
        } else {
          options[key] = value;
        }
      }
      if (!complete || !Object.keys(options).length) {
        log(`à recréer à la main : ${table.targetTitle}.${derived.title} (${derived.uidt})`);
        continue;
      }
      await target.createColumn(table.targetTableId, { title: derived.title, uidt: derived.uidt, options });
      log(`colonne calculée ${table.targetTitle}.${derived.title}`);
    }
  }
  return plan;
}

/**
 * Renomme les colonnes créées par NocoDB avec une relation (côté « appartient à », clé
 * étrangère) quand une seule colonne du même genre, vers la même table, porte un autre nom.
 */
export async function alignGeneratedColumns({ plan, source, target, targetIdBySource, log = () => {} }) {
  if (typeof target.renameColumn !== 'function') return;
  for (const table of plan.tables) {
    const sourceMeta = await source.table(table.sourceTableId);
    const targetMeta = await target.table(table.targetTableId);
    const sourceTitles = new Set(sourceMeta.columns.map((column) => column.title));
    const targetTitles = new Set(targetMeta.columns.map((column) => column.title));
    const kind = (column) => (['Links', 'LinkToAnotherRecord'].includes(column.uidt) ? 'link' : column.uidt);
    for (const wanted of sourceMeta.columns) {
      if (targetTitles.has(wanted.title)) continue;
      if (!['Links', 'LinkToAnotherRecord', 'ForeignKey'].includes(wanted.uidt)) continue;
      const relatedTarget = targetIdBySource.get(wanted.colOptions?.fk_related_model_id);
      const candidates = targetMeta.columns.filter((column) => kind(column) === kind(wanted)
        && !sourceTitles.has(column.title)
        && (kind(wanted) !== 'link' || (column.colOptions?.fk_related_model_id === relatedTarget
          && column.colOptions?.type === wanted.colOptions?.type)));
      if (candidates.length !== 1) {
        log(`nom à vérifier : ${table.targetTitle}.${wanted.title} (${candidates.length} candidats)`);
        continue;
      }
      try {
        await target.renameColumn(table.targetTableId, candidates[0].id, wanted.title);
        targetTitles.add(wanted.title);
        candidates[0].title = wanted.title;
        log(`renommée ${table.targetTitle}.${wanted.title}`);
      } catch (error) {
        log(`renommage refusé ${table.targetTitle}.${wanted.title} : ${error.message}`);
      }
    }
  }
}

/** Copie les lignes nouvelles ou modifiées, retire celles supprimées dans la source. */
/** Au-delà de ce nombre de lignes bouche-trou, une table sans besoin d'Id identiques prend de nouveaux numéros. */
export const MAX_FILLERS = 3000;

/** Le CRM refuse un texte long de plus de 100 000 caractères : la valeur est laissée vide et signalée. */
export const MAX_TEXT_LENGTH = 100000;
function dropTooLong(row, tooLong) {
  for (const [title, value] of Object.entries(row)) {
    if (typeof value === 'string' && value.length > MAX_TEXT_LENGTH) {
      tooLong.push({ id: row[SOURCE_ID] ?? row.Id, colonne: title, longueur: value.length });
      row[title] = null;
    }
  }
  return row;
}

/**
 * Faut-il garder les mêmes numéros (Id) pour cette table ?
 * Oui pour les tables dont l'app utilise les numéros ; pour les autres, seulement si la copie
 * les a déjà gardés et que cela coûte peu de lignes bouche-trou.
 */
export function keepIdsFor({ tableKey, targetLight, toInsert, maxFillers = MAX_FILLERS }) {
  if (KEEP_ID_TABLES.has(tableKey)) return true;
  if (targetLight.some((row) => sourceKeyOf(row) !== Number(row.Id))) return false;
  if (!toInsert.length) return true;
  const floor = Math.max(0, ...targetLight.map((row) => Number(row.Id)));
  const sorted = [...toInsert].sort((x, y) => x - y);
  if (sorted[0] <= floor) return false;
  return sorted[sorted.length - 1] - floor - sorted.length <= maxFillers;
}

export async function syncTable({ table, source, target, crmLinksFor = () => ({}), full = false, log = () => {} }) {
  const light = ['Id', 'CreatedAt', 'UpdatedAt'];
  const [sourceLight, targetLight] = await Promise.all([
    source.rows(table.sourceTableId, { fields: light }),
    target.rows(table.targetTableId, { fields: ['Id', SOURCE_UPDATED_AT, SOURCE_ID] }),
  ]);
  if (sourceLight.length && sourceLight.every((row) => !row.UpdatedAt && !row.CreatedAt)) {
    throw new Error(`${table.sourceTitle} : dates de modification illisibles, la copie ne saurait pas quoi mettre à jour.`);
  }
  const diff = diffRows(sourceLight, targetLight);
  // Les lignes en trop partent d'abord : une ligne égarée ne bloque pas un numéro.
  if (diff.toDelete.length) await target.remove(table.targetTableId, diff.toDelete);
  const changedIds = new Set([...diff.toInsert, ...diff.toUpdate]);
  const toInsert = new Set(diff.toInsert);
  const keepIds = keepIdsFor({ tableKey: table.tableKey, targetLight, toInsert: diff.toInsert });
  const wanted = (full ? sourceLight.map((row) => Number(row.Id)) : [...changedIds]).sort((x, y) => x - y);
  const fields = ['Id', 'CreatedAt', 'UpdatedAt', ...table.copiedColumns];
  const tooLong = [];
  const inserter = keepIds
    ? idKeepingInserter({ target, tableId: table.targetTableId, title: table.targetTitle })
    : { add: (rows) => target.insert(table.targetTableId, rows.map(({ Id, ...row }) => row)) };
  // Un premier lot d'une seule ligne : une erreur y désigne une ligne précise.
  const batches = wanted.length ? [wanted.slice(0, 1), ...chunk(wanted.slice(1), 100)] : [];
  for (const ids of batches) {
    const rows = (await source.rows(table.sourceTableId, { fields, where: `(Id,in,${ids.join(',')})` }))
      .sort((x, y) => Number(x.Id) - Number(y.Id));
    const inserts = rows.filter((row) => toInsert.has(Number(row.Id)))
      .map((row) => dropTooLong(mirrorRow(row, table.copiedColumns, crmLinksFor(row), table.textColumns), tooLong));
    const updates = rows.filter((row) => !toInsert.has(Number(row.Id)))
      .map((row) => dropTooLong({ ...mirrorRow(row, table.copiedColumns, crmLinksFor(row), table.textColumns),
        Id: diff.targetIdOf.get(Number(row.Id)) }, tooLong));
    if (inserts.length) await inserter.add(inserts);
    if (updates.length) await target.update(table.targetTableId, updates);
  }
  log(`${table.targetTitle} : +${diff.toInsert.length} ~${diff.toUpdate.length} -${diff.toDelete.length}${keepIds ? '' : ' (nouveaux numéros)'}`);
  for (const item of tooLong) {
    log(`texte trop long laissé vide : ${table.targetTitle} ligne source ${item.id}, ${item.colonne} (${item.longueur} caractères)`);
  }
  return { ...diff, keepIds, tooLong, linkIds: full ? wanted : [...changedIds] };
}

/** Correspondance numéro source → numéro de la copie, par table source (lue une fois, après la copie). */
export function targetIdMaps({ plan, target }) {
  const cache = new Map();
  return async (sourceTableId) => {
    if (!cache.has(sourceTableId)) {
      const table = plan.tables.find((t) => t.sourceTableId === sourceTableId);
      const rows = table?.targetTableId ? await target.rows(table.targetTableId, { fields: ['Id', SOURCE_ID] }) : [];
      cache.set(sourceTableId, new Map(rows.map((row) => [sourceKeyOf(row), Number(row.Id)])));
    }
    return cache.get(sourceTableId);
  };
}

/** Ligne « bouche-trou » : sert seulement à faire avancer la numérotation, effacée aussitôt. */
export const FILLER_MARK = '__reserve__';

/**
 * NocoDB choisit lui-même le numéro (Id) d'une ligne créée : le suivant de son compteur.
 * Pour que chaque ligne garde son numéro d'origine, on crée les lignes dans l'ordre croissant
 * et on comble les trous par des lignes « bouche-trou » effacées juste après.
 * Chaque numéro rendu est vérifié ; au moindre écart la copie s'arrête.
 */
export function idKeepingInserter({ target, tableId, title, batchSize = 10 }) {
  let next = null; // numéro que NocoDB donnera à la prochaine ligne créée
  let lastId = 0;
  const strip = ({ Id, ...fields }) => fields;
  const filler = () => ({ [SOURCE_UPDATED_AT]: FILLER_MARK });
  const tooLate = (id, at) => new Error(
    `${title} : Id non conservé (la ligne ${id} ne peut plus reprendre son numéro, NocoDB en est à ${at}). `
    + 'Copie arrêtée : il faut vider et recréer cette table.');

  async function probe(row) {
    const [created] = await target.insert(tableId, [strip(row)]);
    const got = Number(created?.Id);
    if (got === row.Id) { next = got + 1; return true; }
    await target.remove(tableId, [got]);
    if (!(got < row.Id)) throw tooLate(row.Id, got);
    next = got + 1;
    return false;
  }

  return {
    async add(rows) {
      const sorted = [...rows].sort((a, b) => a.Id - b.Id);
      let i = 0;
      while (i < sorted.length) {
        if (sorted[i].Id <= lastId) throw new Error(`${title} : lignes à créer hors de l'ordre croissant (${sorted[i].Id}).`);
        if (next === null) {
          if (await probe(sorted[i])) { lastId = sorted[i].Id; i += 1; }
          continue;
        }
        if (sorted[i].Id < next) throw tooLate(sorted[i].Id, next);
        const payload = [];
        const expected = [];
        for (let id = next; payload.length < batchSize && i < sorted.length; id += 1) {
          if (sorted[i].Id === id) { payload.push(strip(sorted[i])); lastId = id; i += 1; } else payload.push(filler());
          expected.push(id);
        }
        const created = await target.insert(tableId, payload);
        const got = created.map((row) => Number(row.Id));
        const fillerIds = got.filter((_, k) => payload[k][SOURCE_UPDATED_AT] === FILLER_MARK);
        if (fillerIds.length) await target.remove(tableId, fillerIds);
        const bad = expected.findIndex((id, k) => got[k] !== id);
        if (bad !== -1 || got.length !== expected.length) {
          throw new Error(`${title} : Id non conservé (${expected[bad === -1 ? got.length : bad]} devenu ${got[bad] ?? 'absent'}). Copie arrêtée.`);
        }
        next = expected[expected.length - 1] + 1;
      }
    },
  };
}

/** Recopie les liens entre lignes pour les lignes touchées (côté « a plusieurs » uniquement). */
export async function syncLinks({ table, rowIds, source, target, idMap, log = () => {} }) {
  const relations = table.relations.filter((relation) => ['hm', 'mm'].includes(relation.type));
  if (!relations.length || !rowIds.length) return 0;
  const [sourceMeta, targetMeta] = await Promise.all([source.table(table.sourceTableId), target.table(table.targetTableId)]);
  const own = await idMap(table.sourceTableId);
  let changes = 0;
  for (const relation of relations) {
    const sourceColumn = sourceMeta.columns.find((column) => column.title === relation.title);
    const targetColumn = targetMeta.columns.find((column) => column.title === relation.title);
    if (!sourceColumn || !targetColumn) { log(`lien absent de la copie : ${table.targetTitle}.${relation.title}`); continue; }
    const related = await idMap(relation.relatedSourceTableId);
    for (const rowId of rowIds) {
      const targetRowId = own.get(Number(rowId));
      if (!targetRowId) { log(`ligne absente de la copie : ${table.targetTitle} ${rowId}`); continue; }
      const [wantSource, have] = await Promise.all([
        source.links(table.sourceTableId, sourceColumn.id, rowId),
        target.links(table.targetTableId, targetColumn.id, targetRowId),
      ]);
      const want = wantSource.map((id) => related.get(Number(id))).filter(Boolean);
      if (want.length < wantSource.length) log(`liens vers des lignes absentes de la copie : ${table.targetTitle}.${relation.title} ${rowId}`);
      const add = want.filter((id) => !have.includes(id));
      const drop = have.filter((id) => !want.includes(id));
      await target.unlink(table.targetTableId, targetColumn.id, targetRowId, drop);
      await target.link(table.targetTableId, targetColumn.id, targetRowId, add);
      changes += add.length + drop.length;
    }
  }
  return changes;
}

/**
 * Calcule les colonnes crm_* de chaque ligne à partir des dossiers et intervenants du CRM
 * (lus, jamais modifiés). Rend aussi la liste des dossiers non reliés pour le rapport.
 */
const ownerId = (row) => {
  const direct = Number(row?.beneficiaires_id);
  if (direct) return direct;
  const link = Array.isArray(row?.beneficiaire) ? row.beneficiaire[0] : row?.beneficiaire;
  return Number(link?.Id ?? link?.id ?? link) || null;
};

export function crmLinker({ crmDossiers, crmLogements, crmIntervenants, ergoDossiers, ergoLogements = [] }) {
  const index = indexCrmDossiers(crmDossiers, crmLogements);
  const byBeneficiary = new Map();
  const unmatched = [];
  const dossierLinks = new Map();
  for (const dossier of ergoDossiers) {
    const match = matchCrmDossier(dossier.uuid_source, index);
    if (match.entry) {
      dossierLinks.set(Number(dossier.Id), match.entry);
      const beneficiaryId = ownerId(dossier);
      if (beneficiaryId && !byBeneficiary.has(beneficiaryId)) byBeneficiary.set(beneficiaryId, match.entry);
    } else {
      unmatched.push({ ergoDossierId: Number(dossier.Id), uuidSource: String(dossier.uuid_source ?? ''), raison: match.status });
    }
  }
  const logementOwner = new Map(ergoLogements.map((row) => [Number(row.Id), ownerId(row)]));
  const linksFor = (tableKey) => (row) => {
    const empty = Object.fromEntries((CRM_LINK_COLUMNS[tableKey] || []).map((title) => [title, null]));
    if (tableKey === 'dossiers') {
      const entry = dossierLinks.get(Number(row.Id));
      return { ...empty, crm_dossier_id: entry?.dossierId ?? null, crm_logement_id: entry?.logementId ?? null,
        crm_client_id: entry?.clientId ?? null };
    }
    if (tableKey === 'beneficiaires') return { ...empty, crm_client_id: byBeneficiary.get(Number(row.Id))?.clientId ?? null };
    if (tableKey === 'logements') {
      const owner = logementOwner.get(Number(row.Id)) ?? ownerId(row);
      return { ...empty, crm_logement_id: byBeneficiary.get(owner)?.logementId ?? null };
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
      ? await target.rows(table.targetTableId, { fields: ['Id', SOURCE_UPDATED_AT, SOURCE_ID] }) : null;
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
      // Les clés étrangères (…_id) sont remplacées dans la copie par des liens : pas attendues.
      const expected = !column.system && column.uidt !== 'ForeignKey';
      if (expected && !present.has(column.title) && !String(column.title).startsWith('_nc_m2m')) {
        missingColumns.push(`${table.sourceTitle}.${column.title} (${column.uidt})`);
      }
    }
  }
  return { tables, missingColumns };
}

// Règles pures de la copie à sens unique « base app ergo → base CRM ».
// Aucune lecture réseau ici : tout est testé dans mirrorLib.test.mjs.

export const MIRROR_PREFIX = 'Ergo - ';
export const PROD_ERGO_BASE_ID = 'pskgbjythubfzv9';

// Colonnes ajoutées à chaque table copiée.
export const SOURCE_UPDATED_AT = 'ergo_source_updated_at';
export const SOURCE_CREATED_AT = 'ergo_source_created_at';
/** Numéro (Id) de la ligne dans la base app ergo : égal à l'Id de la copie quand il a pu être gardé. */
export const SOURCE_ID = 'ergo_source_id';
/** Tables dont l'app se sert des numéros de ligne : leurs Id doivent être gardés à l'identique. */
export const KEEP_ID_TABLES = new Set(['beneficiaires', 'dossiers', 'logements', 'ergotherapeutes']);

/** Numéro source d'une ligne de la copie (les lignes sans ergo_source_id datent d'avant cette colonne). */
export const sourceKeyOf = (row) => Number(row?.[SOURCE_ID]) || Number(row?.Id);

// Colonnes de rattachement au CRM : de simples nombres, pour ne créer
// aucune colonne dans les tables du CRM pendant l'essai.
export const CRM_LINK_COLUMNS = Object.freeze({
  dossiers: ['crm_dossier_id', 'crm_logement_id', 'crm_client_id'],
  beneficiaires: ['crm_client_id'],
  logements: ['crm_logement_id'],
  ergotherapeutes: ['crm_intervenant_id'],
});

const VIRTUAL_UIDTS = new Set([
  'Links', 'LinkToAnotherRecord', 'Lookup', 'Rollup', 'Formula', 'Button',
  'QrCode', 'Barcode', 'Count',
]);
const SYSTEM_UIDTS = new Set([
  'ID', 'CreatedTime', 'LastModifiedTime', 'CreatedBy', 'LastModifiedBy', 'Order', 'ForeignKey', 'Meta', 'Deleted',
]);
// Noms réservés par NocoDB. `created_at` / `updated_at` n'en font pas partie : dans la base
// ergo, ce sont de vraies colonnes Date de l'app (dates venues de l'iPad), à copier.
const SYSTEM_TITLES = new Set(['id', 'createdat', 'updatedat', 'nc_order']);

export const mirrorTitle = (sourceTitle) => `${MIRROR_PREFIX}${String(sourceTitle || '').trim()}`;
export const isMirrorTitle = (title) => String(title || '').startsWith(MIRROR_PREFIX);

const norm = (value) => String(value ?? '').normalize('NFD').replace(/[̀-ͯ]/g, '')
  .toLowerCase().replace(/\s+/g, ' ').trim();

/** Une colonne de données ordinaire, que la copie recopie telle quelle. */
export function isScalarColumn(column) {
  if (!column || column.system || column.pk) return false;
  if (VIRTUAL_UIDTS.has(column.uidt) || SYSTEM_UIDTS.has(column.uidt)) return false;
  return !SYSTEM_TITLES.has(norm(column.title));
}

/** Définition de colonne à créer dans la table copiée : titre, type et options, sans identifiants. */
// Types que l'API v3 refuse à la création : la valeur est copiée dans un texte.
// Email, téléphone et lien aussi : la copie ne doit rien valider, une adresse mal saisie dans
// l'app ne doit pas faire refuser tout un lot.
// User : le compte NocoDB de l'app n'existe pas dans l'espace du CRM ; on garde son e-mail en texte.
export const CREATE_AS_TEXT = new Set(['UUID', 'SpecificDBType', 'Email', 'PhoneNumber', 'URL', 'User']);

/** Valeur d'une colonne copiée en texte : un compte (ou une liste de comptes) devient e-mail ou nom. */
export function asText(value) {
  if (value === null || value === undefined) return null;
  if (Array.isArray(value)) return value.map(asText).filter(Boolean).join(', ') || null;
  if (typeof value === 'object') return String(value.email ?? value.display_name ?? value.id ?? JSON.stringify(value));
  return String(value);
}

export function scalarColumnDefinition(column) {
  if (CREATE_AS_TEXT.has(column.uidt)) return { title: column.title, uidt: 'SingleLineText' };
  const definition = { title: column.title, uidt: column.uidt };
  const options = column.options && typeof column.options === 'object' ? structuredClone(column.options) : null;
  if (options?.choices) options.choices = options.choices.map(({ title, color }) => ({ title, color }));
  if (options && Object.keys(options).length) definition.options = options;
  return definition;
}

/** Les relations entre tables ergo à recréer entre les tables copiées. */
export function relationColumns(columns) {
  return (columns || []).filter((column) => ['Links', 'LinkToAnotherRecord'].includes(column.uidt)
    && !column.system && column.colOptions?.fk_related_model_id);
}

/** Lookups, formules et cumuls : recréés après les relations, ou signalés. */
export function derivedColumns(columns) {
  return (columns || []).filter((column) => ['Lookup', 'Formula', 'Rollup'].includes(column.uidt) && !column.system);
}

/**
 * Plan d'une table : colonnes à créer, relations, colonnes dérivées.
 * `sourceTable` = { id, title, columns }, `targetTable` = même forme ou null.
 */
export function planTable(sourceTable, targetTable, tableKey = '') {
  const scalars = sourceTable.columns.filter(isScalarColumn);
  // Clés étrangères (…_id) : dans une base au nouveau format, NocoDB les cache. L'app ergo les lit,
  // les filtre et les écrit : la copie en garde une vraie colonne numérique du même nom.
  const foreignKeys = sourceTable.columns.filter((column) => column.uidt === 'ForeignKey' && !column.pk);
  const extra = [
    ...foreignKeys.map((column) => ({ title: column.title, uidt: 'Number' })),
    { title: SOURCE_UPDATED_AT, uidt: 'SingleLineText' },
    { title: SOURCE_CREATED_AT, uidt: 'SingleLineText' },
    { title: SOURCE_ID, uidt: 'Number' },
    ...(CRM_LINK_COLUMNS[tableKey] || []).map((title) => ({ title, uidt: 'Number' })),
  ];
  const existing = new Set((targetTable?.columns || []).map((column) => norm(column.title)));
  const wanted = [...scalars.map(scalarColumnDefinition), ...extra];
  return {
    sourceTableId: sourceTable.id,
    sourceTitle: sourceTable.title,
    targetTitle: mirrorTitle(sourceTable.title),
    targetTableId: targetTable?.id || '',
    tableKey,
    columnsToCreate: wanted.filter((column) => !existing.has(norm(column.title))),
    copiedColumns: [...scalars, ...foreignKeys].map((column) => column.title),
    textColumns: scalars.filter((column) => CREATE_AS_TEXT.has(column.uidt)).map((column) => column.title),
    relations: relationColumns(sourceTable.columns).map((column) => ({
      title: column.title,
      type: column.colOptions.type,
      relatedSourceTableId: column.colOptions.fk_related_model_id,
    })),
    derived: derivedColumns(sourceTable.columns).map((column) => ({ title: column.title, uidt: column.uidt })),
  };
}

/** Lignes à créer, modifier ou retirer dans la copie, à partir des listes légères (Id + dates). */
export function diffRows(sourceRows, targetRows) {
  const source = new Map(sourceRows.map((row) => [Number(row.Id), row]));
  const targetIdOf = new Map();
  const mirrored = new Map();
  const toDelete = [];
  for (const row of targetRows) {
    const key = sourceKeyOf(row);
    if (source.has(key) && !mirrored.has(key)) { mirrored.set(key, row); targetIdOf.set(key, Number(row.Id)); } else toDelete.push(Number(row.Id));
  }
  const toInsert = [];
  const toUpdate = [];
  for (const [id, row] of source) {
    const copy = mirrored.get(id);
    const stamp = String(row.UpdatedAt ?? row.CreatedAt ?? '');
    if (!copy) toInsert.push(id);
    else if (String(copy[SOURCE_UPDATED_AT] ?? '') !== stamp || sourceKeyOf(copy) !== Number(copy[SOURCE_ID])) toUpdate.push(id);
  }
  // toInsert / toUpdate : numéros source ; toDelete : numéros de la copie.
  return { toInsert, toUpdate, toDelete, targetIdOf };
}

/** Ligne prête à écrire dans la copie : même Id, colonnes copiées, dates de la source. */
export function mirrorRow(sourceRow, copiedColumns, crmLinks = {}, textColumns = []) {
  const row = { Id: Number(sourceRow.Id) };
  for (const title of copiedColumns) {
    if (Object.hasOwn(sourceRow, title)) row[title] = textColumns.includes(title) ? asText(sourceRow[title]) : sourceRow[title];
  }
  row[SOURCE_UPDATED_AT] = String(sourceRow.UpdatedAt ?? sourceRow.CreatedAt ?? '');
  row[SOURCE_CREATED_AT] = String(sourceRow.CreatedAt ?? '');
  row[SOURCE_ID] = Number(sourceRow.Id);
  return { ...row, ...crmLinks };
}

/** Identifiant du dossier ergo (`uuid_source`) → clé de recherche dans le CRM. */
export function crmDossierKey(uuidSource) {
  const value = String(uuidSource ?? '').trim();
  const crm = /^crm:(\d+)$/.exec(value);
  if (crm) return { kind: 'crm', id: Number(crm[1]) };
  const airtable = /^airtable:(rec[A-Za-z0-9]{14})$/.exec(value);
  if (airtable) return { kind: 'airtable', id: airtable[1] };
  return null;
}

const linkedId = (value) => {
  const first = Array.isArray(value) ? value[0] : value;
  if (first && typeof first === 'object') return Number(first.Id ?? first.id) || null;
  return Number(first) || null;
};

/**
 * Index des dossiers CRM : par numéro et par identifiant Airtable.
 * Chaque entrée garde le logement et le client principal liés.
 */
export function indexCrmDossiers(crmDossiers, crmLogements = []) {
  const clientByLogement = new Map(crmLogements.map((row) => [Number(row.Id), linkedId(row['Client principal'])]));
  const entries = crmDossiers.map((row) => {
    const logementId = linkedId(row.Logement);
    return {
      dossierId: Number(row.Id),
      logementId,
      clientId: logementId ? clientByLogement.get(logementId) || null : null,
      airtableId: String(row['Identifiant Airtable'] ?? '').trim(),
    };
  });
  const byId = new Map(entries.map((entry) => [entry.dossierId, entry]));
  const byAirtable = new Map();
  for (const entry of entries) {
    if (!entry.airtableId) continue;
    // Un identifiant Airtable présent deux fois dans le CRM est ambigu : on ne relie pas.
    byAirtable.set(entry.airtableId, byAirtable.has(entry.airtableId) ? null : entry);
  }
  return { byId, byAirtable };
}

export function matchCrmDossier(uuidSource, index) {
  const key = crmDossierKey(uuidSource);
  if (!key) return { status: 'sans-identifiant', entry: null };
  const entry = key.kind === 'crm' ? index.byId.get(key.id) : index.byAirtable.get(key.id);
  if (entry === null) return { status: 'ambigu', entry: null };
  if (!entry) return { status: 'absent-du-crm', entry: null };
  return { status: 'relié', entry };
}

/** Rattache un ergothérapeute à un intervenant CRM : e-mail d'abord, puis prénom + nom. */
export function matchIntervenant(ergo, intervenants, { emailField = 'email', nameFields = ['prenom', 'nom'] } = {}) {
  const email = norm(ergo?.[emailField]);
  if (email) {
    const found = intervenants.filter((row) => norm(row['Adresse mail']) === email);
    if (found.length === 1) return Number(found[0].Id);
  }
  const name = norm(nameFields.map((key) => ergo?.[key]).join(' '));
  if (!name) return null;
  const found = intervenants.filter((row) => norm(`${row.Prénom ?? ''} ${row.Nom ?? ''}`) === name);
  return found.length === 1 ? Number(found[0].Id) : null;
}

/** Garde-fous communs à toute écriture. */
export function assertWritableTarget({ sourceBaseId, targetBaseId, expectedTargetBaseId, allowApply }) {
  if (!allowApply) throw new Error('écriture refusée : définir CRM_MIRROR_ALLOW_APPLY=1');
  if (!targetBaseId) throw new Error('CRM_MIRROR_TARGET_BASE_ID manquant');
  if (targetBaseId !== expectedTargetBaseId) {
    throw new Error('écriture refusée : CRM_MIRROR_EXPECTED_TARGET_BASE_ID doit répéter la base cible');
  }
  if (targetBaseId === sourceBaseId || targetBaseId === PROD_ERGO_BASE_ID) {
    throw new Error('écriture refusée : la base cible est la base de l’app ergo');
  }
}

export function assertMirrorTable(title) {
  if (!isMirrorTitle(title)) throw new Error(`écriture refusée hors des tables « ${MIRROR_PREFIX}… » : ${title}`);
}

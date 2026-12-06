// Petit client REST NocoDB pour la copie vers la base CRM.
// Il passe par l'API v3, où la base figure dans chaque chemin : sur le serveur
// d'Aid'Habitat (NocoDB 2026.11), c'est la seule famille de routes qui répond pour
// les tables de la base CRM (les routes v2 « par table seule » y répondent 404).
// `readOnlyBase` n'expose aucune écriture. `mirrorBase` n'écrit que dans les
// tables « Ergo - … » qu'il connaît : une table du CRM ne peut pas être modifiée.

import { assertMirrorTable } from './mirrorLib.mjs';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const RETRYABLE = new Set([429, 500, 502, 503, 504]);

export function createRest({ url, token, retries = 4, delayMs = 0, fetchImpl = fetch }) {
  const base = String(url || '').replace(/\/+$/, '');
  if (!base || !token) throw new Error('URL et jeton NocoDB requis');
  return async function request(method, path, body) {
    const target = /^https?:/.test(path) ? path : `${base}${path}`;
    let lastError;
    for (let attempt = 0; attempt <= retries; attempt += 1) {
      if (delayMs && method !== 'GET') await sleep(delayMs);
      const response = await fetchImpl(target, {
        method,
        headers: { Accept: 'application/json', 'Content-Type': 'application/json', 'xc-token': token },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
      const text = await response.text();
      let payload = null;
      try { payload = text ? JSON.parse(text) : null; } catch { payload = text; }
      if (response.ok) return payload;
      // Le message de NocoDB dit quelle colonne pose problème ; il est tronqué pour ne pas
      // recopier de longues valeurs dans les journaux.
      const reason = typeof payload === 'object' && payload ? (payload.message || payload.msg || payload.error || '') : '';
      lastError = new Error(`HTTP ${response.status} ${method} ${new URL(target).pathname}${reason ? ` : ${String(reason).slice(0, 300)}` : ''}`);
      lastError.status = response.status;
      if (!RETRYABLE.has(response.status) || attempt === retries) break;
      await sleep(Math.min(15_000, 750 * 2 ** attempt));
    }
    throw lastError;
  };
}

// v3 nomme les relations « om / mo / mm / oo » ; le reste de l'outil garde « hm / bt / mm / oo ».
const FROM_V3 = { om: 'hm', mo: 'bt', mm: 'mm', oo: 'oo' };
const TO_V3 = { hm: 'om', bt: 'mo', mm: 'mm', oo: 'oo' };

/** Champ v3 → forme interne { id, title, uidt, system, pk, options, colOptions }. */
export function fromV3Field(field) {
  const options = field.options || {};
  const colOptions = {};
  if (['Links', 'LinkToAnotherRecord'].includes(field.type)) {
    colOptions.type = FROM_V3[options.relation_type] || options.relation_type;
    colOptions.fk_related_model_id = options.related_table_id;
  }
  if (field.type === 'Formula') colOptions.formula_raw = options.formula;
  return {
    id: field.id,
    title: field.title,
    uidt: field.type,
    system: Boolean(field.system),
    pk: field.type === 'ID' || field.primary_key === true,
    options,
    colOptions,
  };
}

/** Forme interne → corps de création d'un champ v3. */
export function toV3Field(column) {
  if (['Links', 'LinkToAnotherRecord'].includes(column.uidt)) {
    return { title: column.title, type: 'Links',
      options: { relation_type: TO_V3[column.type] || column.type, related_table_id: column.childId } };
  }
  if (column.uidt === 'Formula') return { title: column.title, type: 'Formula', options: { formula: column.formula_raw } };
  const field = { title: column.title, type: column.uidt };
  const options = column.options ? structuredClone(column.options) : null;
  if (options?.choices) options.choices = options.choices.map(({ title, color }) => ({ title, color }));
  if (options && Object.keys(options).length) field.options = options;
  return field;
}

const flat = (record) => ({ ...(record.fields || {}), Id: Number(record.id ?? record.id_fields?.Id ?? record.fields?.Id) });

function readMethods(request, baseId) {
  const enc = encodeURIComponent;
  const B = enc(baseId);
  const pages = async (first) => {
    const out = [];
    for (let path = first; path;) {
      const payload = await request('GET', path);
      out.push(...(payload?.records || payload?.list || []));
      path = payload?.next || null;
    }
    return out;
  };
  return {
    baseId,
    async tables() {
      const payload = await request('GET', `/api/v3/meta/bases/${B}/tables`);
      return (payload?.list || []).map(({ id, title }) => ({ id, title }));
    },
    async table(tableId) {
      const payload = await request('GET', `/api/v3/meta/bases/${B}/tables/${enc(tableId)}`);
      return { id: payload.id, title: payload.title, columns: (payload.fields || []).map(fromV3Field) };
    },
    async rows(tableId, { fields, pageSize = 200, where } = {}) {
      const query = new URLSearchParams({ pageSize: String(pageSize) });
      if (fields) query.set('fields', fields.filter((title) => title !== 'Id').join(','));
      if (where) query.set('where', where);
      return (await pages(`/api/v3/data/${B}/${enc(tableId)}/records?${query}`)).map(flat);
    },
    async links(tableId, linkColumnId, rowId) {
      const records = await pages(`/api/v3/data/${B}/${enc(tableId)}/links/${enc(linkColumnId)}/${enc(rowId)}?pageSize=200&fields=Id`);
      return records.map((record) => Number(record.id ?? record.id_fields?.Id));
    },
  };
}

export function readOnlyBase(request, baseId) {
  return Object.freeze(readMethods(request, baseId));
}

// L'API v3 de ce serveur refuse plus de 10 lignes par requête d'écriture.
export const MAX_WRITE_BATCH = 10;
const tens = (items) => Array.from({ length: Math.ceil(items.length / MAX_WRITE_BATCH) },
  (_, i) => items.slice(i * MAX_WRITE_BATCH, (i + 1) * MAX_WRITE_BATCH));

export function mirrorBase(request, baseId) {
  const enc = encodeURIComponent;
  const B = enc(baseId);
  const read = readMethods(request, baseId);
  const titles = new Map();
  const remember = (tables) => { for (const table of tables) titles.set(table.id, table.title); return tables; };
  const guard = (tableId) => assertMirrorTable(titles.get(tableId) || '');
  const data = (tableId) => `/api/v3/data/${B}/${enc(tableId)}`;
  return {
    ...read,
    async tables() { return remember(await read.tables()); },
    async createTable(title, columns) {
      assertMirrorTable(title);
      const fields = columns.filter((column) => column.uidt !== 'ID').map(toV3Field);
      const created = await request('POST', `/api/v3/meta/bases/${B}/tables`,
        { title, fields: fields.length ? fields : [{ title: 'Titre', type: 'SingleLineText' }] });
      titles.set(created.id, title);
      return created;
    },
    async createColumn(tableId, column) {
      guard(tableId);
      return request('POST', `/api/v3/meta/bases/${B}/tables/${enc(tableId)}/fields`, toV3Field(column));
    },
    async renameColumn(tableId, columnId, title) {
      guard(tableId);
      return request('PATCH', `/api/v3/meta/bases/${B}/fields/${enc(columnId)}`, { title });
    },
    async retypeColumn(tableId, columnId, uidt) {
      guard(tableId);
      return request('PATCH', `/api/v3/meta/bases/${B}/fields/${enc(columnId)}`, { type: uidt });
    },
    async insert(tableId, rows) {
      guard(tableId);
      const created = [];
      for (const part of tens(rows)) {
        const payload = await request('POST', `${data(tableId)}/records`, part.map((row) => ({ fields: row })));
        created.push(...(payload?.records || payload?.list || []).map(flat));
      }
      return created;
    },
    async update(tableId, rows) {
      guard(tableId);
      for (const part of tens(rows)) {
        await request('PATCH', `${data(tableId)}/records`, part.map(({ Id, ...fields }) => ({ id: Id, fields })));
      }
    },
    async remove(tableId, ids) {
      guard(tableId);
      for (const part of tens(ids)) await request('DELETE', `${data(tableId)}/records`, part.map((id) => ({ id })));
    },
    async link(tableId, linkColumnId, rowId, ids) {
      guard(tableId);
      for (const part of tens(ids)) await request('POST', `${data(tableId)}/links/${enc(linkColumnId)}/${enc(rowId)}`, part.map((id) => ({ id })));
    },
    async unlink(tableId, linkColumnId, rowId, ids) {
      guard(tableId);
      for (const part of tens(ids)) await request('DELETE', `${data(tableId)}/links/${enc(linkColumnId)}/${enc(rowId)}`, part.map((id) => ({ id })));
    },
  };
}

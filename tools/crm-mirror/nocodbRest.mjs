// Petit client REST NocoDB (API v2) pour la copie vers la base CRM.
// `readOnlyBase` n'expose aucune écriture. `mirrorBase` n'écrit que dans les
// tables « Ergo - … » qu'il connaît : une table du CRM ne peut pas être modifiée.

import { assertMirrorTable } from './mirrorLib.mjs';

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const RETRYABLE = new Set([429, 500, 502, 503, 504]);

export function createRest({ url, token, retries = 4, delayMs = 0, fetchImpl = fetch }) {
  const base = String(url || '').replace(/\/+$/, '');
  if (!base || !token) throw new Error('URL et jeton NocoDB requis');
  return async function request(method, path, body) {
    let lastError;
    for (let attempt = 0; attempt <= retries; attempt += 1) {
      if (delayMs && method !== 'GET') await sleep(delayMs);
      const response = await fetchImpl(`${base}${path}`, {
        method,
        headers: { Accept: 'application/json', 'Content-Type': 'application/json', 'xc-token': token },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
      const text = await response.text();
      let payload = null;
      try { payload = text ? JSON.parse(text) : null; } catch { payload = text; }
      if (response.ok) return payload;
      lastError = new Error(`HTTP ${response.status} ${method} ${path.split('?')[0]}`);
      lastError.status = response.status;
      if (!RETRYABLE.has(response.status) || attempt === retries) break;
      await sleep(Math.min(15_000, 750 * 2 ** attempt));
    }
    throw lastError;
  };
}

const list = (payload) => (Array.isArray(payload) ? payload : payload?.list || []);

function readMethods(request, baseId) {
  const enc = encodeURIComponent;
  return {
    baseId,
    async tables() {
      return list(await request('GET', `/api/v2/meta/bases/${enc(baseId)}/tables`));
    },
    async table(tableId) {
      const payload = await request('GET', `/api/v2/meta/tables/${enc(tableId)}`);
      return { id: payload.id, title: payload.title, columns: payload.columns || [] };
    },
    async rows(tableId, { fields, pageSize = 500, where } = {}) {
      const out = [];
      for (let offset = 0; ; offset += pageSize) {
        const query = new URLSearchParams({ limit: String(pageSize), offset: String(offset), sort: 'Id' });
        if (fields) query.set('fields', fields.join(','));
        if (where) query.set('where', where);
        const payload = await request('GET', `/api/v2/tables/${enc(tableId)}/records?${query}`);
        const page = list(payload);
        out.push(...page);
        if (page.length < pageSize || payload?.pageInfo?.isLastPage) break;
      }
      return out;
    },
    async links(tableId, linkColumnId, rowId) {
      const out = [];
      for (let offset = 0; ; offset += 200) {
        const payload = await request('GET',
          `/api/v2/tables/${enc(tableId)}/links/${enc(linkColumnId)}/records/${enc(rowId)}?limit=200&offset=${offset}`);
        const page = list(payload);
        out.push(...page.map((row) => Number(row.Id ?? row.id)));
        if (page.length < 200) break;
      }
      return out;
    },
  };
}

export function readOnlyBase(request, baseId) {
  return Object.freeze(readMethods(request, baseId));
}

export function mirrorBase(request, baseId) {
  const enc = encodeURIComponent;
  const read = readMethods(request, baseId);
  const titles = new Map();
  const remember = (tables) => { for (const table of tables) titles.set(table.id, table.title); return tables; };
  const guard = (tableId) => assertMirrorTable(titles.get(tableId) || '');
  return {
    ...read,
    async tables() { return remember(await read.tables()); },
    async createTable(title, columns) {
      assertMirrorTable(title);
      const created = await request('POST', `/api/v2/meta/bases/${enc(baseId)}/tables`, { title, columns });
      titles.set(created.id, title);
      return created;
    },
    async createColumn(tableId, column) {
      guard(tableId);
      return request('POST', `/api/v2/meta/tables/${enc(tableId)}/columns`, column);
    },
    async insert(tableId, rows) {
      guard(tableId);
      return list(await request('POST', `/api/v2/tables/${enc(tableId)}/records`, rows));
    },
    async update(tableId, rows) {
      guard(tableId);
      return request('PATCH', `/api/v2/tables/${enc(tableId)}/records`, rows);
    },
    async remove(tableId, ids) {
      guard(tableId);
      return request('DELETE', `/api/v2/tables/${enc(tableId)}/records`, ids.map((Id) => ({ Id })));
    },
    async link(tableId, linkColumnId, rowId, ids) {
      guard(tableId);
      if (ids.length) await request('POST', `/api/v2/tables/${enc(tableId)}/links/${enc(linkColumnId)}/records/${enc(rowId)}`, ids.map((Id) => ({ Id })));
    },
    async unlink(tableId, linkColumnId, rowId, ids) {
      guard(tableId);
      if (ids.length) await request('DELETE', `/api/v2/tables/${enc(tableId)}/links/${enc(linkColumnId)}/records/${enc(rowId)}`, ids.map((Id) => ({ Id })));
    },
  };
}

// Traduction des routes NocoDB pour une base « version 3 » (ex. la base CRM).
//
// Sur NocoDB 2026.11, les tables d'une base v3 ne répondent qu'aux routes qui portent
// l'identifiant de la base : /api/v1/db/data/noco/<base>/<table> et /api/v3/…/<base>/….
// Les routes « par table seule » que l'API ergo utilise (/api/v2/tables/<table>/records,
// /api/v2/meta/tables/<table>) y répondent 404.
//
// Activé seulement si NOCODB_BASE_ROUTES=v3. Sinon rien ne change.
// Lectures : route v1 avec base (même forme de réponse que v2 : { list, pageInfo }).
// Écritures : route v3 avec base (10 lignes au plus par requête), réponses remises au format v2.
// Méta : route v3 avec base, remise au format v2 ({ id, base_id, columns: [{ title, uidt, pk }] }).
// Les mises à jour conditionnelles /api/v1/db/data/bulk/noco/<base>/<table>/all portent déjà
// la base : elles passent telles quelles.

export const V3_WRITE_BATCH = 10;

const enc = encodeURIComponent;
const split = (path) => {
  const index = path.indexOf('?');
  return index === -1 ? [path, ''] : [path.slice(0, index), path.slice(index + 1)];
};
const withQuery = (path, query) => (query ? `${path}?${query}` : path);
const chunks = (items, size) => Array.from({ length: Math.ceil(items.length / size) },
  (_, i) => items.slice(i * size, (i + 1) * size));

export function baseRoutesMode(env = process.env) {
  return String(env.NOCODB_BASE_ROUTES || '').trim().toLowerCase() === 'v3' ? 'v3' : '';
}

/**
 * Tables où l'essai sur la copie CRM interdit de créer des lignes (NOCODB_NO_CREATE_TABLE_IDS,
 * identifiants séparés par des virgules). Créer une ligne y ferait avancer le compteur d'Id
 * et la copie ne pourrait plus garder les mêmes numéros. Vide : aucune restriction.
 */
export function noCreateTableIds(env = process.env) {
  return new Set(String(env.NOCODB_NO_CREATE_TABLE_IDS || '').split(',').map((id) => id.trim()).filter(Boolean));
}

/** Erreur si la requête crée des lignes dans une table protégée, sinon null. */
export function blockedCreate({ method, path, blocked }) {
  if (method !== 'POST' || !blocked?.size) return null;
  const match = /^\/api\/v2\/tables\/([^/?]+)\/records(?:\?|$)/.exec(path)
    || /^\/api\/v1\/db\/data\/(?:bulk\/)?noco\/[^/]+\/([^/?]+)(?:\?|$)/.exec(path)
    || /^\/api\/v3\/data\/[^/]+\/([^/?]+)\/records(?:\?|$)/.exec(path);
  if (!match || !blocked.has(decodeURIComponent(match[1]))) return null;
  return Object.assign(new Error('Création de ligne désactivée pendant l’essai sur la copie CRM.'), { statusCode: 409 });
}

/** Champ v3 → colonne au format v2 (ce que lisent les gardes de schéma de l'API). */
export function v2ColumnFromV3Field(field) {
  const uidt = field.type === 'Links' ? 'LinkToAnotherRecord' : field.type;
  return {
    id: field.id,
    title: field.title,
    uidt,
    pk: field.type === 'ID' || field.primary_key === true,
    system: Boolean(field.system),
    ...(field.options ? { meta: field.options } : {}),
  };
}

export function v2TableFromV3Table(table, baseId) {
  const columns = (table?.fields || []).map(v2ColumnFromV3Field);
  if (!columns.some((column) => column.pk)) {
    columns.unshift({ id: `${table?.id || 'table'}_Id`, title: 'Id', uidt: 'ID', pk: true, system: false });
  }
  return { ...table, id: table?.id, title: table?.title, base_id: table?.base_id || baseId, columns };
}

const flatRecord = (record) => ({ ...(record?.fields || {}), Id: Number(record?.id ?? record?.Id ?? record?.fields?.Id) });

/**
 * Exécute une requête de l'API ergo sur une base v3.
 * `send(method, path, body)` envoie réellement la requête et rend la réponse JSON.
 * Rend `undefined` si la route n'a pas besoin de traduction (l'appelant l'envoie telle quelle).
 */
export async function requestOnV3Base({ method, path, body, baseId, send }) {
  const [pathname, query] = split(path);
  const B = enc(baseId);
  let match;

  // Lignes d'une table : /api/v2/tables/<T>/records[/<id>]
  if ((match = /^\/api\/v2\/tables\/([^/]+)\/records(?:\/([^/]+))?$/.exec(pathname))) {
    const table = match[1];
    const rowId = match[2] ? decodeURIComponent(match[2]) : null;
    if (method === 'GET') {
      return send('GET', withQuery(`/api/v1/db/data/noco/${B}/${table}${rowId ? `/${enc(rowId)}` : ''}`, query));
    }
    const v3 = `/api/v3/data/${B}/${table}/records`;
    if (method === 'POST') {
      const rows = Array.isArray(body) ? body : [body || {}];
      const created = [];
      for (const part of chunks(rows, V3_WRITE_BATCH)) {
        const payload = await send('POST', v3, part.map(({ Id, id, ...fields }) => ({ fields })));
        created.push(...(payload?.records || []).map(flatRecord));
      }
      return Array.isArray(body) ? created : created[0];
    }
    if (method === 'PATCH') {
      const rows = Array.isArray(body) ? body : [{ ...(body || {}), ...(rowId ? { Id: rowId } : {}) }];
      const updated = [];
      for (const part of chunks(rows, V3_WRITE_BATCH)) {
        const payload = await send('PATCH', v3, part.map(({ Id, id, ...fields }) => ({ id: Number(Id ?? id), fields })));
        updated.push(...(payload?.records || []).map((record) => ({ Id: Number(record.id) })));
      }
      return Array.isArray(body) ? updated : updated[0];
    }
    if (method === 'DELETE') {
      const rows = Array.isArray(body) ? body : [rowId ? { Id: rowId } : (body || {})];
      const removed = [];
      for (const part of chunks(rows, V3_WRITE_BATCH)) {
        const payload = await send('DELETE', v3, part.map((row) => ({ id: Number(row.Id ?? row.id) })));
        removed.push(...(payload?.records || part.map((row) => ({ id: row.Id ?? row.id })))
          .map((record) => ({ Id: Number(record.id ?? record.Id) })));
      }
      return Array.isArray(body) ? removed : removed[0];
    }
  }

  // Méta d'une table : /api/v2/meta/tables/<T>
  if (method === 'GET' && (match = /^\/api\/v2\/meta\/tables\/([^/]+)$/.exec(pathname))) {
    const table = await send('GET', `/api/v3/meta/bases/${B}/tables/${match[1]}`);
    return v2TableFromV3Table(table, baseId);
  }

  // Liste des tables et méta de la base.
  if (method === 'GET' && (match = /^\/api\/v2\/meta\/bases\/([^/]+)(\/tables)?$/.exec(pathname))) {
    if (decodeURIComponent(match[1]) !== baseId) return undefined;
    if (match[2]) {
      const payload = await send('GET', `/api/v3/meta/bases/${B}/tables`);
      const list = payload?.list || payload?.tables || (Array.isArray(payload) ? payload : []);
      return { list: list.map((table) => ({ ...table, base_id: table.base_id || baseId })) };
    }
    return send('GET', `/api/v3/meta/bases/${B}`);
  }

  return undefined;
}

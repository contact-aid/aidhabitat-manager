import process from 'node:process';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import dotenv from 'dotenv';
import {
  fetchNocodbRestWithDeadline,
  parseNocodbRestTimeoutMs,
  shouldFallbackToRestAfterMcpError,
} from './nocodbRequestDeadline.mjs';
import { baseRoutesMode, blockedCreate, noCreateTableIds, requestOnV3Base } from './nocodbBaseRoutes.mjs';

dotenv.config({ path: '.env.local' });
dotenv.config();

const MCP_URL = String(process.env.NOCODB_MCP_URL || '').trim();
const MCP_TOKEN = String(process.env.NOCODB_MCP_TOKEN || '').trim();
const API_TOKEN = String(process.env.NOCODB_API_TOKEN || '').trim();
const AUTH_TOKEN = String(process.env.NOCODB_AUTH_TOKEN || '').trim();
const BASE_ID = String(process.env.NOCODB_BASE_ID || '').trim();
const SHOULD_FORCE_REST = process.env.NOCODB_FORCE_REST === '1' || Boolean(process.env.VERCEL);
// 120 s by default: bounded, while leaving room for large chunk batches.
const REST_TIMEOUT_MS = parseNocodbRestTimeoutMs(process.env.NOCODB_REST_TIMEOUT_MS);

let clientPromise;
let transportRef;
let conditionalSyncTables = new Set();

export function configureConditionalSyncTables(tableIds) {
  conditionalSyncTables = new Set(tableIds);
}

const parseToolPayload = (result) => {
  const textItem = result?.content?.find((item) => item.type === 'text');
  if (!textItem?.text) {
    return null;
  }

  try {
    return JSON.parse(textItem.text);
  } catch {
    return textItem.text;
  }
};

const stringValue = (value) => value == null ? '' : String(value);

const normalizeApiRoot = (rawUrl) => {
  if (!rawUrl) {
    return '';
  }

  const parsed = new URL(rawUrl);
  let pathname = parsed.pathname.replace(/\/+$/, '');

  if (pathname.includes('/mcp/')) {
    pathname = pathname.slice(0, pathname.indexOf('/mcp/'));
  }

  pathname = pathname.replace(/\/api\/v[12].*$/, '');
  return `${parsed.origin}${pathname}`;
};

const API_ROOT = normalizeApiRoot(process.env.NOCODB_API_URL || MCP_URL);
const REST_AUTH_HEADER = API_TOKEN ? 'xc-token' : 'xc-auth';
const REST_AUTH_VALUE = API_TOKEN || AUTH_TOKEN;

const toMcpRecord = (row) => ({
  id: String(row?.Id ?? row?.id ?? ''),
  fields: Object.fromEntries(
    Object.entries(row || {}).filter(([key]) => key !== 'Id' && key !== 'id')
  ),
});

const parseListPayload = (payload) => {
  if (Array.isArray(payload)) {
    return payload;
  }

  if (Array.isArray(payload?.list)) {
    return payload.list;
  }

  if (Array.isArray(payload?.records)) {
    return payload.records;
  }

  if (Array.isArray(payload?.tables)) {
    return payload.tables;
  }

  return [];
};

const serializeFields = (fields) => {
  if (!Array.isArray(fields) || fields.length === 0) {
    return null;
  }

  const normalized = fields.map((value) => String(value)).filter(Boolean);
  if (!normalized.includes('Id')) {
    normalized.unshift('Id');
  }

  return normalized.join(',');
};

const serializeSort = (sort) => {
  if (!Array.isArray(sort) || sort.length === 0) {
    return null;
  }

  return sort
    .map((entry) => {
      const field = stringValue(entry?.field).trim();
      if (!field) return null;
      const direction = stringValue(entry?.description).trim().toLowerCase();
      return direction === 'desc' ? `-${field}` : field;
    })
    .filter(Boolean)
    .join(',');
};

const normalizeWhereForRest = (where) => {
  const source = stringValue(where).trim();
  if (!source) {
    return null;
  }

  return source.replace(/"((?:\\.|[^"\\])*)"/g, (_match, value) =>
    value.replace(/\\"/g, '"').replace(/\\\\/g, '\\')
  );
};

const buildRestUrl = (path, query = {}) => {
  const url = new URL(path, API_ROOT);

  Object.entries(query).forEach(([key, value]) => {
    if (value == null || value === '') return;
    url.searchParams.set(key, String(value));
  });

  return url;
};

// Base au format NocoDB v3 (base CRM) : NOCODB_BASE_ROUTES=v3 traduit les routes « par table »
// en routes qui portent la base (voir nocodbBaseRoutes.mjs). Absent : comportement inchangé.
const BASE_ROUTES_MODE = baseRoutesMode(process.env);
const NO_CREATE_TABLE_IDS = noCreateTableIds(process.env);

const restRequest = async (method, path, { query, body, expectedStatuses = [200] } = {}) => {
  const blocked = blockedCreate({ method, path, blocked: NO_CREATE_TABLE_IDS });
  if (blocked) throw blocked;
  if (BASE_ROUTES_MODE === 'v3' && BASE_ID) {
    const queryString = query
      ? new URLSearchParams(Object.entries(query).filter(([, value]) => value != null && value !== '')
        .map(([key, value]) => [key, String(value)])).toString()
      : '';
    const fullPath = queryString ? `${path}${path.includes('?') ? '&' : '?'}${queryString}` : path;
    const translated = await requestOnV3Base({
      method,
      path: fullPath,
      body,
      baseId: BASE_ID,
      send: (sendMethod, sendPath, sendBody) => rawRestRequest(sendMethod, sendPath, {
        body: sendBody,
        expectedStatuses: [200, 201],
      }),
    });
    if (translated !== undefined) return translated;
  }
  return rawRestRequest(method, path, { query, body, expectedStatuses });
};

const rawRestRequest = async (method, path, { query, body, expectedStatuses = [200] } = {}) => {
  if (!API_ROOT || !REST_AUTH_VALUE) {
    throw new Error('REST NocoDB non configuré');
  }

  const { response, text } = await fetchNocodbRestWithDeadline(buildRestUrl(path, query), {
    method,
    headers: {
      Accept: 'application/json',
      'Content-Type': 'application/json',
      [REST_AUTH_HEADER]: REST_AUTH_VALUE,
    },
    body: body == null ? undefined : JSON.stringify(body),
  }, {
    timeoutMs: REST_TIMEOUT_MS,
    method,
    path,
  });
  let payload = null;

  if (text) {
    try {
      payload = JSON.parse(text);
    } catch {
      payload = text;
    }
  }

  if (!expectedStatuses.includes(response.status)) {
    const error = new Error(`NocoDB REST ${method} ${path} failed with ${response.status}`);
    error.status = response.status;
    error.payload = payload;
    throw error;
  }

  return payload;
};

// Deliberately no MCP fallback: callers rely on an atomic REST write guard.
export const requestConditionalNocodbRest = ({ method, path, body }) =>
  restRequest(method, path, { body });

const callRestTool = async (name, args = {}) => {
  switch (name) {
    case 'getBaseInfo':
      return restRequest('GET', `/api/v2/meta/bases/${encodeURIComponent(BASE_ID)}`);
    case 'getTablesList':
      return parseListPayload(
        await restRequest('GET', `/api/v2/meta/bases/${encodeURIComponent(BASE_ID)}/tables`)
      );
    case 'getTableSchema': {
      const payload = await restRequest('GET', `/api/v2/meta/tables/${encodeURIComponent(String(args.tableId))}`);
      return {
        ...payload,
        fields: Array.isArray(payload?.columns)
          ? payload.columns.map((column) => ({
            title: column.title,
            type: column.uidt || column.type,
          }))
          : [],
      };
    }
    case 'queryRecords': {
      const page = Number(args.page) > 0 ? Number(args.page) : 1;
      const pageSize = Number(args.pageSize) > 0 ? Number(args.pageSize) : 25;
      const payload = await restRequest('GET', `/api/v2/tables/${encodeURIComponent(String(args.tableId))}/records`, {
        query: {
          page,
          limit: pageSize,
          offset: (page - 1) * pageSize,
          where: normalizeWhereForRest(args.where),
          fields: serializeFields(args.fields),
          sort: serializeSort(args.sort),
        },
      });

      const records = parseListPayload(payload).map(toMcpRecord);
      const pageInfo = payload?.pageInfo || {};
      const totalRows = Number(pageInfo.totalRows) || 0;
      const currentPage = Number(pageInfo.page) || page;
      const resolvedPageSize = Number(pageInfo.pageSize) || pageSize;
      const next = typeof pageInfo.isLastPage === 'boolean'
        ? !pageInfo.isLastPage
        : currentPage * resolvedPageSize < totalRows;

      return { records, next };
    }
    case 'createRecords': {
      const records = Array.isArray(args.records) ? args.records : [];
      if (records.length === 0) return [];

      // Bulk insert : NocoDB v2 accepte un body array pour insérer N rows
      // en 1 round-trip. Speedup ~14× sur les `putChunk` qui insèrent 14
      // sous-chunks d'un même chunk Flutter (bug rapporté 2026-05-11 :
      // upload bouclé + chunks orphelins en spirale à cause du `for await`
      // séquentiel qui dépassait le timeout client 60s).
      //
      // Un seul record → on envoie un objet (compat 100% avec l'ancien
      // comportement). Plusieurs → array.
      if (records.length === 1) {
        const payload = await restRequest('POST', `/api/v2/tables/${encodeURIComponent(String(args.tableId))}/records`, {
          body: records[0]?.fields || {},
          expectedStatuses: [200, 201],
        });
        return [toMcpRecord(payload)];
      }

      const payload = await restRequest('POST', `/api/v2/tables/${encodeURIComponent(String(args.tableId))}/records`, {
        body: records.map((r) => r?.fields || {}),
        expectedStatuses: [200, 201],
      });
      const arr = Array.isArray(payload) ? payload : [payload];
      return arr.map(toMcpRecord);
    }
    case 'updateRecords': {
      const records = Array.isArray(args.records) ? args.records : [];
      if (records.length === 0) return [];

      const payload = await restRequest('PATCH', `/api/v2/tables/${encodeURIComponent(String(args.tableId))}/records`, {
        body: records.map((record) => ({
          Id: Number(record.id),
          ...(record.fields || {}),
        })),
        expectedStatuses: [200],
      });

      return Array.isArray(payload) ? payload.map(toMcpRecord) : [toMcpRecord(payload)];
    }
    case 'deleteRecords': {
      const records = Array.isArray(args.records) ? args.records : [];
      const deleted = [];

      for (const record of records) {
        const payload = await restRequest('DELETE', `/api/v2/tables/${encodeURIComponent(String(args.tableId))}/records`, {
          body: { Id: Number(record.id) },
          expectedStatuses: [200],
        });
        deleted.push(toMcpRecord(payload));
      }

      return deleted;
    }
    default:
      throw new Error(`Fallback REST non implémenté pour ${name}`);
  }
};

const canUseRestFallback = (name) => (
  Boolean(API_ROOT && REST_AUTH_VALUE)
  && [
    'getBaseInfo',
    'getTablesList',
    'getTableSchema',
    'queryRecords',
    'createRecords',
    'updateRecords',
    'deleteRecords',
  ].includes(name)
);

const isRecoverableMcpError = (error) => {
  const message = `${error?.message || ''} ${error?.stack || ''}`.toLowerCase();
  return message.includes('connection closed')
    || message.includes('deadline has elapsed')
    || message.includes('timed out')
    || message.includes('transport closed');
};

const createClient = async () => {
  if (!MCP_URL || !MCP_TOKEN) {
    throw new Error('NocoDB MCP non configuré');
  }

  const npmCacheDir = process.env.VERCEL
    ? path.join('/tmp', '.npm-cache')
    : `${process.cwd()}/.npm-cache`;
  await fs.mkdir(npmCacheDir, { recursive: true }).catch(() => undefined);

  const transport = new StdioClientTransport({
    command: 'npx',
    args: [
      'mcp-remote',
      MCP_URL,
      '--header',
      `xc-mcp-token: ${MCP_TOKEN}`,
    ],
    cwd: process.cwd(),
    env: {
      ...process.env,
      npm_config_cache: npmCacheDir,
    },
    stderr: process.env.DEBUG_NOCODB_MCP ? 'inherit' : 'pipe',
  });

  if (!process.env.DEBUG_NOCODB_MCP && transport.stderr) {
    transport.stderr.on('data', () => {
      // Silence proxy noise during normal local development.
    });
  }

  const client = new Client(
    { name: 'aid-habitat-nocodb-proxy', version: '0.1.0' },
    { capabilities: {} }
  );

  await client.connect(transport);
  transportRef = transport;
  return client;
};

export const getMcpClient = async () => {
  if (!clientPromise) {
    clientPromise = createClient().catch((error) => {
      clientPromise = undefined;
      throw error;
    });
  }

  return clientPromise;
};

export const callNocoTool = async (name, args = {}) => {
  if (conditionalSyncTables.has(args.tableId)) {
    const validCreates = name === 'createRecords' && Array.isArray(args.records) &&
      args.records.length > 0 && args.records.every(record =>
        /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(record?.fields?.app_sync_revision ?? ''));
    if (name === 'updateRecords' || (name === 'createRecords' && !validCreates)) {
      const error = new Error('SYNC_UNGUARDED_WRITE_FORBIDDEN');
      error.status = 428;
      throw error;
    }
  }
  if (SHOULD_FORCE_REST && canUseRestFallback(name)) {
    return callRestTool(name, args);
  }

  if ((!MCP_URL || !MCP_TOKEN) && canUseRestFallback(name)) {
    return callRestTool(name, args);
  }

  let mutationMayHaveBeenSent = false;
  try {
    const client = await getMcpClient();
    // After dispatch, any error can hide a committed mutation. Do not infer
    // replay safety from transport-specific error wording.
    mutationMayHaveBeenSent = true;
    const result = await client.callTool({ name, arguments: args });
    return parseToolPayload(result);
  } catch (error) {
    if (!canUseRestFallback(name)) {
      throw error;
    }

    await closeMcpClient().catch(() => undefined);
    const recoverableTransportError = isRecoverableMcpError(error);
    if (!shouldFallbackToRestAfterMcpError({
      name,
      mutationMayHaveBeenSent,
    })) {
      throw error;
    }
    if (!recoverableTransportError) {
      console.warn(`[nocodb] MCP indisponible, bascule REST pour ${name}.`, error);
    }
    return callRestTool(name, args);
  }
};

export const closeMcpClient = async () => {
  if (transportRef) {
    await transportRef.close().catch(() => undefined);
    transportRef = undefined;
  }
  clientPromise = undefined;
};

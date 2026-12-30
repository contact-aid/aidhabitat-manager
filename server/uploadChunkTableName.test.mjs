import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

// Un fichier de 1,5 Mo ou plus est envoyé en morceaux (/api/documents/upload/chunk).
// Sur la base CRM, la table des morceaux s'appelle « Ergo - mobile_document_chunks » :
// le stockage temporaire doit la trouver par le nom réglé, comme mobileSyncStore.
if (!process.argv.includes('--runner')) {
  const run = async (env) => {
    const root = await mkdtemp(path.join(tmpdir(), 'upload-chunk-table-'));
    try {
      const { stdout } = await promisify(execFile)(process.execPath,
        [fileURLToPath(import.meta.url), '--runner'], { cwd: root, timeout: 40000, env: {
          PATH: process.env.PATH, NODE_ENV: 'test', NOCODB_API_URL: 'https://nocodb.test.invalid',
          NOCODB_API_TOKEN: 'synthetic-token', NOCODB_BASE_ID: 'crm_base', NOCODB_FORCE_REST: '1',
          NOCODB_BASE_ROUTES: 'v3', ...env } });
      return JSON.parse(stdout.trim().split('\n').pop());
    } finally { await rm(root, { recursive: true, force: true }); }
  };

  test('upload chunks reach the renamed chunk table of the CRM base', { timeout: 45000 }, async () => {
    const result = await run({ NOCODB_MOBILE_DOCUMENT_CHUNKS_TABLE_NAME: 'Ergo - mobile_document_chunks',
      TABLE_TITLE: 'Ergo - mobile_document_chunks' });
    assert.equal(result.error, null);
    assert.equal(result.bytes, 1024 * 1024 + 7);
    assert.ok(result.created > 10, 'a 1 MB chunk needs several NocoDB rows');
    assert.ok(result.posts.every((path) => path.endsWith('/chunks_table/records')));
    assert.equal(result.remaining, 0);
  });

  test('the historical table name remains the default', { timeout: 45000 }, async () => {
    const result = await run({ TABLE_TITLE: 'mobile_document_chunks' });
    assert.equal(result.error, null);
    assert.equal(result.bytes, 1024 * 1024 + 7);
  });

  test('a missing chunk table names the table that was searched', { timeout: 45000 }, async () => {
    const result = await run({ NOCODB_MOBILE_DOCUMENT_CHUNKS_TABLE_NAME: 'Ergo - mobile_document_chunks',
      TABLE_TITLE: 'mobile_document_chunks' });
    assert.match(result.error, /Ergo - mobile_document_chunks/);
  });
} else {
  const rows = [];
  const posts = [];
  let nextId = 1;
  const json = (body) => new Response(JSON.stringify(body),
    { status: 200, headers: { 'content-type': 'application/json' } });
  globalThis.fetch = async (input, init = {}) => {
    const url = new URL(input instanceof Request ? input.url : input);
    const method = init.method || 'GET';
    const body = init.body ? JSON.parse(init.body) : null;
    if (method === 'GET' && url.pathname.endsWith('/tables')) {
      return json({ list: [{ id: 'documents_table', title: 'Ergo - mobile_documents' },
        { id: 'chunks_table', title: process.env.TABLE_TITLE }] });
    }
    if (method === 'POST') {
      posts.push(url.pathname);
      assert.ok(body.length <= 10, 'the v3 base accepts 10 rows per request');
      const created = body.map(({ fields }) => { const row = { Id: nextId++, ...fields }; rows.push(row); return { id: row.Id, fields }; });
      return json({ records: created });
    }
    if (method === 'GET') {
      const where = url.searchParams.get('where') || '';
      const key = /document_uuid_source,eq,"?([^")~]+)"?\)/.exec(where)?.[1];
      assert.ok(key, `unexpected filter ${where}`);
      const offset = Number(url.searchParams.get('offset') || 0);
      const limit = Number(url.searchParams.get('limit') || 25);
      const matching = rows.filter((row) => row.document_uuid_source === key);
      const list = matching.slice(offset, offset + limit);
      return json({ list, pageInfo: { isLastPage: offset + limit >= matching.length } });
    }
    if (method === 'DELETE') {
      for (const { id } of body) rows.splice(rows.findIndex((row) => row.Id === Number(id)), 1);
      return json({ records: body });
    }
    throw new Error(`unexpected ${method} ${url.pathname}`);
  };
  const storage = await import(pathToFileURL(path.join(path.dirname(fileURLToPath(import.meta.url)), 'storage.mjs')));
  const source = Buffer.alloc(1024 * 1024 + 7, 0x5a);
  const out = { error: null, bytes: 0, created: 0, posts, remaining: 0 };
  try {
    await storage.putChunk({ uploadId: 'doc_1', chunkIndex: 0, buffer: source, ownerKey: 'owner' });
    out.created = rows.length;
    const rebuilt = await storage.reassembleChunks('doc_1', 'owner');
    assert.ok(rebuilt.equals(source));
    out.bytes = rebuilt.length;
    await storage.deleteChunks('doc_1', 'owner');
    out.remaining = rows.length;
  } catch (error) { out.error = String(error?.message || error); }
  console.log(JSON.stringify(out));
}

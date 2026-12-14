import assert from 'node:assert/strict';
import test from 'node:test';
import { randomUUID } from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { once } from 'node:events';

// La catégorie de revenus est calculée par le serveur (barèmes ANAH) : l'app
// l'envoie mais aucune colonne ne la reçoit. Une modification qui ne contenait
// QUE ce champ donnait un patch vide → 400 SYNC_MUTATION_INVALID à chaque
// essai, et la file restait bloquée (Christelle, 14/12, bénéficiaire 167).
if (!process.argv.includes('--runner')) {
  test('a patient update with only server-derived fields is acknowledged, not rejected', { timeout: 45000 }, async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'unmapped-only-'));
    try {
      const result = await promisify(execFile)(process.execPath, [fileURLToPath(import.meta.url), '--runner'], {
        cwd: root, timeout: 40000, env: { NODE_ENV: 'test', AIDHABITAT_API_ONLY: '1',
          AIDHABITAT_DATA_DIR_PATH: root, AUTH_SESSION_SECRET: 'synthetic-unmapped-secret',
          AIDHABITAT_CONDITIONAL_SYNC: '1', NOCODB_API_URL: 'https://nocodb.test.invalid',
          NOCODB_API_TOKEN: 'synthetic-conditional-http-token', NOCODB_BASE_ID: 'conditional_http_base', NOCODB_FORCE_REST: '1' },
      });
      assert.match(result.stdout, /UNMAPPED_ONLY_PASS/);
    } catch (e) { assert.fail(`${e.stdout || ''}\n${e.stderr || e.message}`); }
    finally { await rm(root, { recursive: true, force: true }); }
  });
} else {
  const { createRestMock, patientId, ownerEmail, password } = await import('./test-fixtures/conditionalRoutes.rest.mjs');
  const mock = createRestMock();
  const originalFetch = globalThis.fetch; let origin;
  globalThis.fetch = (input, init) => new URL(input instanceof Request ? input.url : input).origin === origin
    ? originalFetch(input, init) : mock.fetch(input, init);
  const { default: app } = await import('./index.mjs');
  const server = app.listen(0, '127.0.0.1'); await once(server, 'listening'); origin = `http://127.0.0.1:${server.address().port}`;
  try {
    const login = await originalFetch(origin + '/api/auth/login', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ email: ownerEmail, password }) });
    const token = (await login.json()).data.token;
    const headers = { 'content-type': 'application/json', 'x-app-session': token };
    const row = mock.row('beneficiaire');
    const before = structuredClone(row);
    const body = { incomeCategory: 'Très modeste',
      concurrency: { version: 1, writeId: randomUUID(), baseValues: { incomeCategory: '' } } };
    const saved = await originalFetch(origin + `/api/beneficiaires/${patientId}`, { method: 'PATCH', headers, body: JSON.stringify(body) });
    const text = await saved.text();
    assert.equal(saved.status, 200, text);
    assert.ok(JSON.parse(text).data.updatedAt);
    assert.deepEqual(row, before, 'aucune colonne ne doit être modifiée');
    assert.deepEqual(mock.violations, []);
    console.log('UNMAPPED_ONLY_PASS');
  } finally { await new Promise(r => server.close(r)); }
}

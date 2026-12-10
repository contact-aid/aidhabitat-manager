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

// Base CRM (NocoDB v3) : la colonne …_id est remplie mais le lien NocoDB est vide.
// L'app doit relire la valeur choisie, sinon elle la renvoie vide et la synchro boucle.
if (!process.argv.includes('--runner')) {
  test('a list choice stored only in its …_id column is read back and saved without conflict', { timeout: 45000 }, async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'relation-id-labels-'));
    try {
      const result = await promisify(execFile)(process.execPath, [fileURLToPath(import.meta.url), '--runner'], {
        cwd: root, timeout: 40000, env: { NODE_ENV: 'test', AIDHABITAT_API_ONLY: '1',
          AIDHABITAT_DATA_DIR_PATH: root, AUTH_SESSION_SECRET: 'synthetic-relation-secret',
          AIDHABITAT_CONDITIONAL_SYNC: '1', NOCODB_API_URL: 'https://nocodb.test.invalid',
          NOCODB_API_TOKEN: 'synthetic-conditional-http-token', NOCODB_BASE_ID: 'conditional_http_base', NOCODB_FORCE_REST: '1' },
      });
      assert.match(result.stdout, /RELATION_ID_PASS/);
    } catch (e) { assert.fail(`${e.stdout || ''}\n${e.stderr || e.message}`); }
    finally { await rm(root, { recursive: true, force: true }); }
  });
} else {
  const { createRestMock, patientId, dossierId, ownerEmail, password } = await import('./test-fixtures/conditionalRoutes.rest.mjs');
  const mock = createRestMock({ referenceRows: { caisses: [{ Id: 501, nom: 'CNAV' }, { Id: 502, nom: 'CNBF' }] } });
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
    row.caisses_de_retraite_id = 502; row.caisse_retraite_principale = null;
    const response = await originalFetch(origin + '/api/dossiers', { headers });
    const patient = (await response.json()).find(d => d.id === dossierId).patient;
    assert.equal(patient.caisseRetraitePrincipale, 'CNBF');
    // L'app renvoie ce qu'elle a relu : aucune effacement, aucun conflit.
    const body = { caisseRetraitePrincipale: patient.caisseRetraitePrincipale, homeHelp: true,
      concurrency: { version: 1, writeId: randomUUID(),
        baseValues: { caisseRetraitePrincipale: patient.caisseRetraitePrincipale, homeHelp: patient.homeHelp } } };
    const saved = await originalFetch(origin + `/api/beneficiaires/${patientId}`, { method: 'PATCH', headers, body: JSON.stringify(body) });
    assert.equal(saved.status, 200, await saved.text());
    assert.equal(row.caisses_de_retraite_id, 502);
    assert.deepEqual(mock.violations, []);
    console.log('RELATION_ID_PASS');
  } finally { await new Promise(r => server.close(r)); }
}

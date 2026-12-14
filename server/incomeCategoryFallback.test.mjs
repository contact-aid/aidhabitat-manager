import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { once } from 'node:events';

// Base CRM (NocoDB v3) : la formule `categorie_revenu_calculee` reste vide quand
// seul `categorie_revenu_id1` est rempli. L'API recalcule alors la catégorie
// depuis le RFR et les barèmes ANAH.
if (!process.argv.includes('--runner')) {
  test('income category is computed from the ANAH scale when the NocoDB formula is empty', { timeout: 45000 }, async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'income-category-'));
    try {
      const result = await promisify(execFile)(process.execPath, [fileURLToPath(import.meta.url), '--runner'], {
        cwd: root, timeout: 40000, env: { NODE_ENV: 'test', AIDHABITAT_API_ONLY: '1',
          AIDHABITAT_DATA_DIR_PATH: root, AUTH_SESSION_SECRET: 'synthetic-income-secret',
          AIDHABITAT_CONDITIONAL_SYNC: '1', NOCODB_API_URL: 'https://nocodb.test.invalid',
          NOCODB_API_TOKEN: 'synthetic-conditional-http-token', NOCODB_BASE_ID: 'conditional_http_base', NOCODB_FORCE_REST: '1' },
      });
      assert.match(result.stdout, /INCOME_CATEGORY_PASS/);
    } catch (e) { assert.fail(`${e.stdout || ''}\n${e.stderr || e.message}`); }
    finally { await rm(root, { recursive: true, force: true }); }
  });
} else {
  const { createRestMock, dossierId, ownerEmail, password } = await import('./test-fixtures/conditionalRoutes.rest.mjs');
  const bareme = (Id, size, year, tresModeste, modeste, intermediaire) => ({ Id, libelle: `${size} pers. ${year}`,
    nombre_personnes: size, annee_plafond: year, revenu_tres_modeste: tresModeste, revenu_modeste: modeste, revenu_intermediaire: intermediaire });
  const mock = createRestMock({ referenceRows: { baremes: [
    bareme(1, 1, 2025, 10000, 20000, 25000),
    bareme(2, 1, 2026, 17363, 22259, 31185),
    bareme(3, 2, 2026, 25393, 32553, 45842),
  ] } });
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
    const read = async () => (await (await originalFetch(origin + '/api/dossiers', { headers })).json())
      .find(d => d.id === dossierId).patient.incomeCategory;

    Object.assign(row, { revenu_fiscal_reference: 12813, nombre_personnes: 1, categorie_revenu_calculee: null,
      occupants_json: null, prenom_occupant_2: null, nom_occupant_2: null });
    assert.equal(await read(), 'Très modeste');

    row.revenu_fiscal_reference = 30000; // barème le plus récent (2026) : Intermédiaire, pas Supérieur (2025)
    assert.equal(await read(), 'Intermédiaire');

    row.nombre_personnes = 2;
    assert.equal(await read(), 'Modeste');

    row.revenu_fiscal_reference = 50000;
    assert.equal(await read(), 'Supérieur');

    row.categorie_revenu_calculee = 'Très modeste'; // la formule NocoDB, quand elle est remplie, fait foi
    assert.equal(await read(), 'Très modeste');

    row.categorie_revenu_calculee = null; row.revenu_fiscal_reference = null;
    assert.equal(await read(), '');
    console.log('INCOME_CATEGORY_PASS');
  } finally { await new Promise(r => server.close(r)); }
}

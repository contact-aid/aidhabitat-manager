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

// A stored occupants list with ONE person hides the legacy second-occupant
// columns from every client: the read contract returns the list only. A legacy
// import left Madame's birth date in its column for a single woman (same date
// as the primary column). The client then edits that one occupant. It never
// saw the hidden column, so it can neither confirm nor clear it: the edit must
// be saved and the hidden column left exactly as it was.
if (!process.argv.includes('--runner')) {
  test('a hidden legacy second-occupant date does not block a one-occupant edit', { timeout: 45000 }, async () => {
    const root = await mkdtemp(path.join(tmpdir(), 'hidden-second-occupant-'));
    try {
      const result = await promisify(execFile)(process.execPath, [fileURLToPath(import.meta.url), '--runner'], {
        cwd: root, timeout: 40000, env: { NODE_ENV: 'test', AIDHABITAT_API_ONLY: '1',
          AIDHABITAT_DATA_DIR_PATH: root, AUTH_SESSION_SECRET: 'synthetic-hidden-occupant-secret',
          AIDHABITAT_CONDITIONAL_SYNC: '1', NOCODB_API_URL: 'https://nocodb.test.invalid',
          NOCODB_API_TOKEN: 'synthetic-conditional-http-token', NOCODB_BASE_ID: 'conditional_http_base', NOCODB_FORCE_REST: '1' },
      });
      assert.match(result.stdout, /HIDDEN_SECOND_OCCUPANT_PASS/);
    } catch (e) { assert.fail(`${e.stdout || ''}\n${e.stderr || e.message}`); }
    finally { await rm(root, { recursive: true, force: true }); }
  });
} else {
  const { createRestMock, patientId, dossierId, ownerEmail, password } = await import('./test-fixtures/conditionalRoutes.rest.mjs');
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
    const stored = [{ firstName: 'Synthetic', lastName: 'ALONE', birthDate: '1940-01-01' }];
    Object.assign(row, { prenom: 'Synthetic', nom: 'ALONE',
      date_naissance_monsieur: '1940-01-01', date_naissance_madame: '1940-01-01',
      prenom_occupant_2: null, nom_occupant_2: null, occupants_json: JSON.stringify(stored) });

    const read = async () => (await (await originalFetch(origin + '/api/dossiers', { headers })).json())
      .find((d) => d.id === dossierId).patient;
    const patient = await read();
    assert.equal(patient.occupants.length, 1, 'the stored list hides the legacy column');

    const save = (occupants, base) => originalFetch(origin + `/api/beneficiaires/${patientId}`,
      { method: 'PATCH', headers, body: JSON.stringify({ occupants,
        concurrency: { version: 1, collectionContract: 'collections-v2', writeId: randomUUID(),
          baseValues: { occupants: base } } }) });

    // The ergo corrects the only occupant she can see.
    const edited = [{ ...patient.occupants[0], homeHelp: true, homeHelpTxt: 'Synthetic help' }];
    const saved = await save(edited, patient.occupants);
    assert.equal(saved.status, 200, await saved.text());
    assert.equal(JSON.parse(row.occupants_json)[0].homeHelpTxt, 'Synthetic help');
    assert.equal(row.date_naissance_madame, '1940-01-01', 'the hidden date is neither cleared nor changed');
    assert.equal(row.date_naissance_monsieur, '1940-01-01');

    // Same request shape after a "keep the server version" review: still saved.
    const again = await read();
    const second = await save([{ ...again.occupants[0], homeHelpTxt: 'Synthetic help 2' }], again.occupants);
    assert.equal(second.status, 200, await second.text());
    assert.equal(row.date_naissance_madame, '1940-01-01');

    // She adds a second occupant, first without a birth date (production: the
    // hidden date made this look like a cancelled local edit)...
    const third = await read();
    const second2 = { firstName: 'Second', lastName: 'ALONE', birthDate: '' };
    const added = await save([third.occupants[0], second2], third.occupants);
    assert.equal(added.status, 200, await added.text());
    assert.equal(JSON.parse(row.occupants_json).length, 2);
    assert.equal(row.date_naissance_madame, '1940-01-01', 'not cleared by an empty entry');

    // ...then with one: it replaces the leftover value nobody could see.
    const fourth = await read();
    assert.equal(fourth.occupants[1].birthDate, '', 'the list, not the column, is what clients read');
    const dated = await save([fourth.occupants[0], { ...fourth.occupants[1], birthDate: '1942-02-02' }],
      fourth.occupants);
    assert.equal(dated.status, 200, await dated.text());
    assert.equal(row.date_naissance_madame, '1942-02-02');
    assert.equal(JSON.parse(row.occupants_json).length, 2);
    assert.deepEqual(mock.violations, []);
    console.log('HIDDEN_SECOND_OCCUPANT_PASS');
  } finally { await new Promise((r) => server.close(r)); }
}

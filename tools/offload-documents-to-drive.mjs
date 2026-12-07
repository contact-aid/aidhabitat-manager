// Copie vers le Drive du dossier les photos et documents encore stockés
// uniquement dans NocoDB. Par défaut la copie serveur est GARDÉE (phase
// parallèle). `--purge` ne sert qu'à la bascule finale.
//
// Usage :
//   node tools/offload-documents-to-drive.mjs              # simulation (rien n'est modifié)
//   node tools/offload-documents-to-drive.mjs --apply --limit 20
//                                                          # copie réelle de 20 documents, serveur intact
//   node tools/offload-documents-to-drive.mjs --purge      # simulation de la bascule
//   node tools/offload-documents-to-drive.mjs --apply --purge --limit 20
//                                                          # bascule : libère la copie serveur de 20 documents
//
// Prérequis (.env.local ou variables d'environnement) :
//   - NocoDB : les mêmes variables que l'API
//   - AIRTABLE_TOKEN : pour lire les liens Drive des fiches Client
//   - Google : GOOGLE_DRIVE_SERVICE_ACCOUNT_JSON, ou
//     GOOGLE_DRIVE_CLIENT_ID + GOOGLE_DRIVE_CLIENT_SECRET + GOOGLE_DRIVE_REFRESH_TOKEN
//   - Colonnes drive_* dans mobile_documents : npm run nocodb:bootstrap-mobile-schema
//
// Sûreté : un document n'est effacé de NocoDB qu'après avoir vérifié dans
// Drive que le fichier est identique (MD5 + taille). Toute anomalie laisse
// le document intact. Un rapport JSON est écrit dans tmp/.

import dotenv from 'dotenv';
import fs from 'node:fs/promises';
import path from 'node:path';

dotenv.config({ path: '.env.local' });
dotenv.config();

const { createMobileSyncStore } = await import('../server/mobileSyncStore.mjs');
const { summarizeOffloadResults } = await import('../server/driveOffload.mjs');

const args = process.argv.slice(2);
const apply = args.includes('--apply');
const purge = args.includes('--purge');
const limitIndex = args.indexOf('--limit');
const limit = limitIndex >= 0 ? Number(args[limitIndex + 1]) : Infinity;
if (!Number.isFinite(limit) && limit !== Infinity) {
  console.error('--limit attend un nombre');
  process.exit(1);
}

const store = createMobileSyncStore({ absoluteUrl: (value) => value });
const offloader = await store.getDriveOffloader();
if (!offloader) {
  console.error('Google Drive non configuré (identifiants absents) ou NocoDB indisponible.');
  process.exit(1);
}

console.log([
  apply ? 'MODE RÉEL' : 'Simulation : rien n’est modifié (ajouter --apply pour exécuter)',
  purge ? '⚠️  bascule : la copie NocoDB sera effacée après vérification dans Drive'
    : 'phase parallèle : copie dans Drive, la copie NocoDB est gardée',
].join(' — '));

const report = await offloader.sweep({
  dryRun: !apply,
  purge,
  limit,
  onResult: (result) => {
    const size = result.bytes ? ` ${(result.bytes / 1024 / 1024).toFixed(2)} Mo` : '';
    console.log(`${result.status.padEnd(22)} ${result.uuid}${size}${result.error ? ` — ${result.error}` : ''}`);
  },
});

if (report.status === 'schema_missing') {
  console.error('Colonnes drive_* absentes de mobile_documents. Lancer : npm run nocodb:bootstrap-mobile-schema');
  process.exit(1);
}

const summary = summarizeOffloadResults(report.results);
console.log('\nRésumé :', summary.byStatus);
console.log(`${purge ? (apply ? 'Libéré' : 'À libérer') : 'Concerné'} : ${(summary.bytes / 1024 / 1024).toFixed(1)} Mo`
  + ` sur ${report.results.length} document(s) traités (${report.total} au total).`);

await fs.mkdir('tmp', { recursive: true });
const file = path.join('tmp', `drive-offload-${purge ? 'purge-' : ''}${apply ? 'apply' : 'dry-run'}-${new Date().toISOString().replace(/[:.]/g, '-')}.json`);
await fs.writeFile(file, JSON.stringify({ apply, purge, limit: String(limit), ...report, summary }, null, 2));
console.log(`Rapport : ${file}`);

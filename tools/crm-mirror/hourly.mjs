#!/usr/bin/env node
// Copie automatique : toutes les heures, copie des lignes modifiées puis rapport d'écarts.
// Tourne en continu dans le service Easypanel « aidhabitat-crm-mirror » (Dockerfile.crm-mirror).
// N'écrit que dans les tables « Ergo - … » de la base CRM ; la base app ergo est lue seulement.
// Les mots de passe des ergos ne sont jamais copiés ici (copie finale de la bascule seulement).
//
// Réglages : mêmes variables que crm-mirror.mjs, plus
//   CRM_MIRROR_EVERY_MINUTES   intervalle (60 par défaut)
//   CRM_MIRROR_REPORT_DIR      dossier des rapports (par défaut /data/crm-mirror)
//   CRM_MIRROR_FULL_HOUR       heure (Paris) de la copie complète de nuit, qui recopie aussi
//                              tous les liens (3 par défaut)
//   CRM_MIRROR_PAUSED=1        met la copie en pause sans arrêter le service

import { spawn } from 'node:child_process';
import { mkdir, readdir, rm } from 'node:fs/promises';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const cli = path.join(here, 'crm-mirror.mjs');
const everyMs = Math.max(5, Number(process.env.CRM_MIRROR_EVERY_MINUTES) || 60) * 60_000;
const reportDir = process.env.CRM_MIRROR_REPORT_DIR || '/data/crm-mirror';
const fullHour = Number(process.env.CRM_MIRROR_FULL_HOUR ?? 3);
const KEEP_REPORTS = 24 * 14;
const parisDay = () => new Intl.DateTimeFormat('fr-FR', { timeZone: 'Europe/Paris', dateStyle: 'short' }).format(new Date());
const parisHour = () => Number.parseInt(new Intl.DateTimeFormat('en-GB', { timeZone: 'Europe/Paris', hour: '2-digit', hourCycle: 'h23' }).format(new Date()), 10);
let lastFullDay = '';
const say = (message) => console.log(`[crm-mirror ${new Date().toISOString()}] ${message}`);

function run(args) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [cli, ...args], { stdio: ['ignore', 'inherit', 'inherit'] });
    child.on('exit', (code) => resolve(code ?? 1));
  });
}

async function prune() {
  const files = (await readdir(reportDir)).filter((name) => name.endsWith('.json')).sort();
  for (const name of files.slice(0, Math.max(0, files.length - KEEP_REPORTS))) await rm(path.join(reportDir, name));
}

async function once() {
  if (process.env.CRM_MIRROR_PAUSED === '1') { say('en pause (CRM_MIRROR_PAUSED=1)'); return; }
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  await mkdir(reportDir, { recursive: true });
  const full = parisHour() === fullHour && lastFullDay !== parisDay();
  if (full) say('copie complète de nuit (lignes et liens)');
  const syncCode = await run(['sync', '--apply', ...(full ? ['--full'] : []), '--out', path.join(reportDir, `${stamp}-sync.json`)]);
  if (full && syncCode === 0) lastFullDay = parisDay();
  if (syncCode !== 0) { say(`ÉCHEC de la copie (code ${syncCode}) : nouvel essai au prochain passage`); return; }
  const reportCode = await run(['report', '--out', path.join(reportDir, `${stamp}-rapport.json`)]);
  say(reportCode === 0 ? 'copie et rapport terminés' : `rapport en échec (code ${reportCode})`);
  await prune().catch(() => {});
}

let running = false;
async function tick() {
  if (running) { say('passage précédent encore en cours, celui-ci est sauté'); return; }
  running = true;
  try { await once(); } catch (error) { say(`erreur : ${error.message}`); } finally { running = false; }
}

say(`démarrage, une copie toutes les ${everyMs / 60_000} minutes`);
await tick();
setInterval(tick, everyMs);

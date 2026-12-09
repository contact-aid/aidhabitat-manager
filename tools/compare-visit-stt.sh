#!/usr/bin/env bash
# Essai comparatif parole → texte, sans effet sur la production.
# Rejoue des blocs audio de vraies visites, déjà transcrites par OpenAI
# (référence), avec plusieurs modèles OpenRouter, et mesure l'écart.
#
# - Conteneur TEMPORAIRE de l'image candidate ; le service API live n'est ni
#   arrêté ni modifié. Données de visite montées en LECTURE SEULE.
# - Le terminal n'affiche que des chiffres. Le texte complet (contenu
#   clinique) est écrit sur le serveur dans /root/visit-compare (0600).
# - Coût : quelques centimes de crédits OpenRouter.
#
# Depuis le Mac :
#   ssh root@157.180.20.97 'IMAGE=ghcr.io/contact-aid/aidhabitat-api:<tag> bash -s' < tools/compare-visit-stt.sh
# Options : MODELS="mistralai/voxtral-mini-transcribe-3-0 openai/whisper-large-v3-turbo …"
#           VISITS=3 (visites comparées), CHUNKS=4 (blocs de 90 s par visite), START=10 (premier bloc).
#           DIARIZE=true (demande aussi les voix, si le modèle sait le faire).

set -euo pipefail
IMAGE="${IMAGE:?IMAGE requis : image candidate du service API}"
SERVICE="${SERVICE:-aidhabitat-api-staging}"  # service Easypanel de production, malgré son nom
MODELS="${MODELS:-mistralai/voxtral-mini-transcribe-3-0 mistralai/voxtral-mini-transcribe openai/whisper-large-v3-turbo openai/whisper-large-v3 gemini}"
API="$(docker ps --format '{{.Names}}' | grep -E "^apps_${SERVICE}\.[0-9]+\." | head -1)"
[ -n "$API" ] || { echo "Conteneur API introuvable." >&2; exit 1; }
DATA_SRC="$(docker inspect "$API" --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}')"
[ -n "$DATA_SRC" ] || { echo "Volume /data du conteneur API introuvable." >&2; exit 1; }

ENVF="$(mktemp)"; chmod 600 "$ENVF"; trap 'rm -f "$ENVF"' EXIT
docker inspect "$API" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -v '^$' > "$ENVF"
grep -q '^OPENROUTER_API_KEY=.' "$ENVF" || { echo "OPENROUTER_API_KEY absente du service API." >&2; exit 1; }

OUT=/root/visit-compare; mkdir -p "$OUT"; chmod 700 "$OUT"
docker pull -q "$IMAGE" >/dev/null
docker run --rm -i --env-file "$ENVF" -e AI_PROVIDER=anthropic -e MODELS="$MODELS" -e DIARIZE="${DIARIZE:-}" \
  -e VISITS="${VISITS:-3}" -e CHUNKS="${CHUNKS:-4}" -e START="${START:-10}" \
  -v "$DATA_SRC":/data:ro -v "$OUT":/out "$IMAGE" node --input-type=module - <<'JS'
import fs from 'node:fs/promises';
import path from 'node:path';
const { createVisitProvider } = await import('/app/server/visitAssistant.mjs');
const root = path.join(process.env.AIDHABITAT_DATA_DIR_PATH || '/app/server/data', 'visit-assistant');

// Most recent complete visits whose transcript comes from OpenAI (reference).
const visits = [];
for (const d of await fs.readdir(root)) for (const id of await fs.readdir(path.join(root, d)).catch(() => [])) {
  let job; try { job = JSON.parse(await fs.readFile(path.join(root, d, id, 'job.json'), 'utf8')); } catch { continue; }
  if (job.status !== 'complete' || !String(job.transcriptVersion ?? '').startsWith('openai') || !(job.chunks?.length > 0)) continue;
  visits.push({ job, dir: path.join(root, d, id) });
}
visits.sort((a, b) => String(b.job.createdAt).localeCompare(String(a.job.createdAt)));
const chosen = visits.slice(0, Number(process.env.VISITS));
if (!chosen.length) { console.log('Aucune visite transcrite par OpenAI trouvée.'); process.exit(1); }

const samples = [];
for (const { job, dir } of chosen) {
  const n = Number(process.env.CHUNKS), start = Math.min(Number(process.env.START), Math.max(0, job.chunks.length - n));
  for (let i = start; i < Math.min(start + n, job.chunks.length); i++) {
    const reference = job.transcript.find(t => t.index === i)?.text ?? '';
    if (reference.trim()) samples.push({ visit: job.id, index: i, seconds: job.chunks[i].duration, reference, file: path.join(dir, `${i}.m4a`) });
  }
}
console.log(`${chosen.length} visites, ${samples.length} blocs (${(samples.reduce((s, x) => s + x.seconds, 0) / 60).toFixed(0)} min d'audio).\n`);

const words = t => String(t).toLowerCase().normalize('NFC').replace(/[’]/g, "'").replace(/[^\p{L}\p{N}' ]+/gu, ' ').split(/\s+/).filter(Boolean);
function wer(ref, hyp) {
  const a = words(ref), b = words(hyp); if (!a.length) return b.length ? 1 : 0;
  let prev = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    const cur = [i];
    for (let j = 1; j <= b.length; j++) cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
    prev = cur;
  }
  return prev[b.length] / a.length;
}
const numbers = t => String(t).match(/\d+(?:[.,]\d+)?/g) ?? [];
const kept = (ref, hyp) => { const r = numbers(ref); if (!r.length) return null; const h = numbers(hyp); return r.filter(x => h.includes(x)).length / r.length; };
const repeated = t => { const w = words(t), tri = w.slice(2).map((_, i) => w.slice(i, i + 3).join(' ')); return tri.length ? 1 - new Set(tri).size / tri.length : 0; };
const avg = xs => xs.length ? xs.reduce((s, x) => s + x, 0) / xs.length : null;

const results = [];
console.log('modèle | blocs réussis | écart de mots (WER) | nombres retrouvés | répétitions | $ / heure | s par bloc');
for (const model of process.env.MODELS.split(/\s+/).filter(Boolean)) {
  const usage = [];
  const env = { ...process.env, VISIT_STT_MODEL: model === 'gemini' ? 'none' : model, VISIT_STT_DIARIZE: process.env.DIARIZE || '' };
  const provider = createVisitProvider({ env, onUsage: u => usage.push(u) });
  const rows = [];
  let firstError = null;
  for (const s of samples) {
    const t0 = Date.now();
    try {
      const r = await provider.transcribe(await fs.readFile(s.file));
      rows.push({ ...s, text: r.text, turns: r.turns?.length ?? 0, wer: wer(s.reference, r.text), numbers: kept(s.reference, r.text), rep: repeated(r.text), ms: Date.now() - t0 });
    } catch (e) {
      rows.push({ ...s, error: `${e.statusCode ?? '?'} ${String(e.message).slice(0, 120)}` });
      firstError ??= rows.at(-1).error;
      if (rows.length === 1 && model !== 'gemini') {
        // The server masks provider answers; show OpenRouter's own error once
        // (status and message only, never audio content) to diagnose it.
        const { speechToTextBody, OPENROUTER_STT_URL } = await import('/app/server/ai/openrouterSpeechToText.mjs');
        const r = await fetch(OPENROUTER_STT_URL, { method: 'POST', headers: { Authorization: `Bearer ${process.env.OPENROUTER_API_KEY}`, 'Content-Type': 'application/json' },
          body: JSON.stringify(speechToTextBody({ model, bytes: await fs.readFile(s.file), diarize: process.env.DIARIZE === 'true' })) });
        const body = await r.json().catch(() => ({}));
        firstError += ` | OpenRouter HTTP ${r.status} ${String(body.error?.message ?? '').slice(0, 200)}`;
        break;
      }
    }
  }
  const ok = rows.filter(r => !r.error);
  const cost = usage.reduce((s, u) => s + (u.cost ?? 0), 0), minutes = ok.reduce((s, r) => s + r.seconds, 0) / 60;
  const pct = x => x === null ? '-' : `${(x * 100).toFixed(1)} %`;
  console.log(`${model} | ${ok.length}/${samples.length} | ${pct(avg(ok.map(r => r.wer)))} | ${pct(avg(ok.map(r => r.numbers).filter(x => x !== null)))} | ${pct(avg(ok.map(r => r.rep)))} | ${minutes ? (cost / minutes * 60).toFixed(3) : '-'} | ${ok.length ? (avg(ok.map(r => r.ms)) / 1000).toFixed(1) : '-'}`);
  if (firstError) console.log(`  échec : ${firstError}`);
  results.push({ model, rows: rows.map(({ file, ...r }) => r), cost, minutes });
}

const stamp = new Date().toISOString().replace(/[:.]/g, '-');
const md = [`# Comparatif parole → texte (${stamp.slice(0, 10)})`, '', 'Référence : transcription OpenAI déjà validée.', '',
  ...samples.flatMap(s => [`## Visite ${s.visit}, bloc ${s.index}`, '', '**OpenAI (référence)**', '', s.reference, '',
    ...results.flatMap(r => { const row = r.rows.find(x => x.visit === s.visit && x.index === s.index);
      return [`**${r.model}**${row && !row.error ? ` (écart ${(row.wer * 100).toFixed(0)} %)` : ''}`, '', row?.text ?? row?.error ?? '(non testé)', '']; })]),
].join('\n');
await fs.writeFile(`/out/stt-${stamp}.md`, md, { mode: 0o600 });
await fs.writeFile(`/out/stt-${stamp}.json`, JSON.stringify(results, null, 1), { mode: 0o600 });
console.log(`\nTexte complet (contenu clinique) : /root/visit-compare/stt-${stamp}.md`);
JS

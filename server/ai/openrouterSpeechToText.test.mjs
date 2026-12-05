import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpeechToText, chunkFromTranscription, speechToTextBody, withoutSubtitleHallucinations, OPENROUTER_STT_URL } from './openrouterSpeechToText.mjs';
import { createVisitProvider } from '../visitAssistant.mjs';

test('the request keeps French, zero data retention and no provider fallback', () => {
  const body = speechToTextBody({ model: 'mistralai/voxtral-mini-transcribe-3-0', bytes: Buffer.from('audio') });
  assert.equal(body.input_audio.format, 'm4a');
  assert.equal(body.input_audio.data, Buffer.from('audio').toString('base64'));
  assert.equal(body.language, 'fr');
  assert.equal(body.response_format, 'json');
  assert.ok(!('diarize' in body) && !('prompt' in body));
  assert.deepEqual(body.provider, { zdr: true, data_collection: 'deny', allow_fallbacks: false });
  const diarized = speechToTextBody({ model: 'm', bytes: Buffer.from('a'), diarize: true });
  assert.equal(diarized.response_format, 'verbose_json');
  assert.equal(diarized.diarize, true);
});

test('speaker segments become anonymous turns, consecutive segments of one voice are joined', () => {
  const chunk = chunkFromTranscription({ text: 'ignored', segments: [
    { speaker: 'A', text: 'La porte fait 80 cm.' }, { speaker: 'A', text: 'Le seuil aussi.' },
    { speaker: 'B', text: 'Je ne tombe pas.' }] });
  assert.deepEqual(chunk.turns, [
    { text: 'La porte fait 80 cm. Le seuil aussi.', role: 'unknown', voice: 'unknown' },
    { text: 'Je ne tombe pas.', role: 'unknown', voice: 'unknown' }]);
  assert.equal(chunk.text, 'La porte fait 80 cm. Le seuil aussi.\nJe ne tombe pas.');
  assert.deepEqual(chunkFromTranscription({ text: ' Texte seul. ', segments: [{ text: 'Texte seul.' }] }), { text: 'Texte seul.' });
  assert.deepEqual(chunkFromTranscription({ text: '' }), { text: '' });
});

test('subtitle credits invented on silence are removed, real words are kept', () => {
  assert.equal(withoutSubtitleHallucinations('Sous-titres réalisés par la communauté d’Amara.org'), '');
  assert.equal(withoutSubtitleHallucinations('La porte fait 80 cm. Merci d’avoir regardé cette vidéo !'), 'La porte fait 80 cm.');
  assert.equal(withoutSubtitleHallucinations('Il garde son abonnement.'), 'Il garde son abonnement.');
});

test('usage is recorded with the cost and audio seconds, and provider bodies never leak', async () => {
  const usage = [];
  let url;
  const transcribe = createSpeechToText({ apiKey: 'synthetic-key', model: 'openai/whisper-large-v3-turbo', onUsage: u => usage.push(u),
    usageContext: () => ({ recordingId: 'r1' }),
    fetchImpl: async (u) => { url = u; return Response.json({ text: 'Aucune chute.', usage: { seconds: 90, cost: 0.0003 } }); } });
  assert.deepEqual(await transcribe(Buffer.from('a')), { text: 'Aucune chute.' });
  assert.equal(url, OPENROUTER_STT_URL);
  assert.equal(usage[0].task, 'transcription');
  assert.equal(usage[0].recordingId, 'r1');
  assert.equal(usage[0].cost, 0.0003);
  assert.equal(usage[0].audioSeconds, 90);
  const failing = createSpeechToText({ apiKey: 'k', model: 'm',
    fetchImpl: async () => Response.json({ error: { message: 'patient said: secret' } }, { status: 404 }) });
  await assert.rejects(failing(Buffer.from('a')), e => e.statusCode === 502 && !e.message.includes('secret'));
  const broke = createSpeechToText({ apiKey: 'k', model: 'm',
    fetchImpl: async () => Response.json({ error: { code: 'insufficient_quota' } }, { status: 429 }) });
  await assert.rejects(broke(Buffer.from('a')), e => e.providerQuota === true);
  const empty = createSpeechToText({ apiKey: 'k', model: 'm',
    fetchImpl: async () => Response.json({ error: { message: 'would exceed your available credits' } }, { status: 402 }) });
  await assert.rejects(empty(Buffer.from('a')), e => e.providerQuota === true);
});

test('with Claude, audio goes to Voxtral by default, Gemini stays available as a fallback or on request', async t => {
  const calls = [];
  let sttFails = false, quota = false;
  const fetchImpl = async (u, options) => {
    calls.push({ url: u, model: JSON.parse(options.body).model });
    if (u === OPENROUTER_STT_URL) {
      if (quota) return Response.json({ error: { code: 'insufficient_quota' } }, { status: 429 });
      return sttFails ? Response.json({ error: { message: 'no ZDR endpoint' } }, { status: 404 }) : Response.json({ text: 'Voxtral.' });
    }
    return Response.json({ choices: [{ message: { content: JSON.stringify({ turns: [{ text: 'Gemini.', role: 'unknown', voice: 'unknown' }] }) }, finish_reason: 'stop' }] });
  };
  t.mock.method(console, 'warn', () => {});
  const base = { AI_PROVIDER: 'anthropic', OPENROUTER_API_KEY: 'synthetic-key', ANTHROPIC_API_KEY: 'synthetic-key' };
  const make = env => createVisitProvider({ env: { ...base, ...env }, fetchImpl, anthropicClient: {} });
  assert.equal((await make({}).transcribe(Buffer.from('a'))).text, 'Voxtral.');
  assert.equal(calls.at(-1).model, 'mistralai/voxtral-mini-transcribe-3-0');
  await make({ VISIT_STT_MODEL: 'openai/whisper-large-v3-turbo' }).transcribe(Buffer.from('a'));
  assert.equal(calls.at(-1).model, 'openai/whisper-large-v3-turbo');
  assert.equal((await make({ VISIT_STT_MODEL: 'none' }).transcribe(Buffer.from('a'))).text, 'Gemini.');
  assert.equal(calls.at(-1).url, 'https://openrouter.ai/api/v1/chat/completions');
  sttFails = true;
  assert.equal((await make({}).transcribe(Buffer.from('a'))).text, 'Gemini.', 'a failing speech-to-text endpoint falls back to Gemini');
  assert.deepEqual(calls.slice(-2).map(c => c.url), [OPENROUTER_STT_URL, 'https://openrouter.ai/api/v1/chat/completions']);
  quota = true;
  await assert.rejects(make({}).transcribe(Buffer.from('a')), e => e.providerQuota === true);
  // Plain OpenRouter mode (no Claude) is unchanged unless a model is named.
  calls.length = 0; quota = false; sttFails = false;
  await createVisitProvider({ env: { OPENROUTER_API_KEY: 'k' }, fetchImpl }).transcribe(Buffer.from('a'));
  assert.equal(calls[0].url, 'https://openrouter.ai/api/v1/chat/completions');
});

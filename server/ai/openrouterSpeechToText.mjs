// Speech to text through OpenRouter's dedicated transcription endpoint
// (Voxtral, Whisper…), as an alternative to asking a general audio model
// such as Gemini to transcribe. Opt-in with VISIT_STT_MODEL.
//
// Privacy: same rules as every other visit call. OpenRouter must route to a
// zero-data-retention endpoint that does not collect data; if none exists for
// the model, the request fails instead of falling back elsewhere. Provider
// bodies are never propagated: they can echo clinical content.
import { throwProviderFailure } from '../openaiProviderError.mjs';

export const OPENROUTER_STT_URL = 'https://openrouter.ai/api/v1/audio/transcriptions';
export const STT_PROVIDER_POLICY = Object.freeze({ zdr: true, data_collection: 'deny', allow_fallbacks: false });

// Whisper models trained on subtitles sometimes write a subtitle credit or a
// YouTube outro on silence or noise. Those words were never spoken.
const SUBTITLE_HALLUCINATIONS = [
  /sous-?titr\S*(?:\s+\S+){0,8}?\s+(?:d['’])?(?:amara(?:\.org)?|st['’]? ?\d+)\s*[.!?]?/giu,
  /merci d['’]avoir regard[ée] (?:cette|la) vid[ée]o\s*[.!?]?/giu,
  /(?:n['’]oubliez pas de )?(?:vous )?abonnez-vous(?: à la cha[iî]ne)?\s*[.!?]?/giu,
];
export function withoutSubtitleHallucinations(text) {
  const original = String(text || '').trim();
  let kept = original;
  for (const pattern of SUBTITLE_HALLUCINATIONS) kept = kept.replace(pattern, ' ');
  return kept === original ? original : kept.replace(/[ \t]+/g, ' ').trim();
}

const sttError = (statusCode, message) => Object.assign(new Error(message), { statusCode });

/** Request body for one audio chunk (m4a, about 90 s). */
export function speechToTextBody({ model, bytes, diarize = false, format = 'm4a' }) {
  return {
    model,
    input_audio: { data: bytes.toString('base64'), format },
    language: 'fr',
    temperature: 0,
    // verbose_json gives segments, and speaker labels when diarize is asked
    // and the model supports it (a model that cannot diarize answers 400).
    response_format: diarize ? 'verbose_json' : 'json',
    ...(diarize ? { diarize: true } : {}),
    provider: STT_PROVIDER_POLICY,
  };
}

/**
 * Turns a transcription response into the visit chunk shape:
 * {text, turns?}. Speaker labels only exist within this chunk; they are
 * returned as anonymous turns (role and voice unknown), like Gemini's.
 */
export function chunkFromTranscription(payload) {
  const text = typeof payload?.text === 'string' ? withoutSubtitleHallucinations(payload.text) : '';
  const segments = Array.isArray(payload?.segments) ? payload.segments : [];
  const turns = [];
  if (segments.some(s => s?.speaker != null)) {
    let current = null;
    for (const segment of segments) {
      const words = typeof segment?.text === 'string' ? withoutSubtitleHallucinations(segment.text) : '';
      if (!words) continue;
      const speaker = String(segment.speaker ?? '');
      if (current && current.speaker === speaker) current.text += ' ' + words;
      else turns.push(current = { speaker, text: words });
    }
  }
  if (!text && !turns.length) return { text: '' };
  if (turns.length < 2 || turns.length > 300) return { text: text || turns.map(t => t.text).join(' ') };
  const visitTurns = turns.map(t => ({ text: t.text, role: 'unknown', voice: 'unknown' }));
  return { text: visitTurns.map(t => t.text).join('\n'), turns: visitTurns };
}

export function createSpeechToText({ apiKey, model, diarize = false, fetchImpl = fetch, onUsage = async () => {}, usageContext = () => ({}) }) {
  return async function transcribe(bytes) {
    if (!apiKey || !model) throw sttError(503, 'Le service IA de visite n’est pas configuré.');
    const startedAt = Date.now();
    const response = await fetchImpl(OPENROUTER_STT_URL, {
      method: 'POST', signal: AbortSignal.timeout(120_000),
      headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(speechToTextBody({ model, bytes, diarize })),
    });
    if (!response.ok) await throwProviderFailure(response, () => sttError(502, 'Le service de transcription est indisponible. L’audio est conservé.'));
    const payload = await response.json();
    await Promise.resolve().then(() => onUsage({ ...usageContext(), task: 'transcription', model,
      generationId: response.headers?.get?.('x-generation-id') ?? null, servedModel: model,
      cost: payload.usage?.cost ?? null, audioSeconds: payload.usage?.seconds ?? null,
      promptTokens: payload.usage?.input_tokens ?? null, completionTokens: payload.usage?.output_tokens ?? null,
      durationMs: Date.now() - startedAt, at: new Date().toISOString(),
    })).catch(() => {});
    // An empty text is a valid answer for a silent chunk: no prompt is sent,
    // so nothing can be echoed back in its place.
    return chunkFromTranscription(payload);
  };
}

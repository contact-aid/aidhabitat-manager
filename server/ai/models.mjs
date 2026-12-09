// One text model for every OpenRouter text task. Audio/vision require their
// own compatible model; do not silently substitute a text-only model there.
export const OPENROUTER_TEXT_MODEL = 'deepseek/deepseek-v4-flash';
// Dedicated speech-to-text (AI_PROVIDER=anthropic): best price/accuracy for
// French in Dec. 2026 (AA-WER 2.2 %, 0.003 $/min, Mistral, EU company).
export const OPENROUTER_STT_MODEL = 'mistralai/voxtral-mini-transcribe-3-0';
export const OPENROUTER_TRANSCRIPTION_MODEL = 'google/gemini-3.5-flash-lite';
export const TEXT_PROVIDER_POLICY = Object.freeze({
  sort: 'price', zdr: true, data_collection: 'deny',
  allow_fallbacks: false, require_parameters: true,
});

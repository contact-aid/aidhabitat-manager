import { joinReportNotePagesText } from './noteText.mjs';

const pageNumberOf = (page) => Number(page?.pageNumber) || 0;

const readDrawing = (page) => {
  try {
    const drawing = JSON.parse(String(page?.drawingJson || '{}'));
    return drawing && typeof drawing === 'object' && !Array.isArray(drawing) ? drawing : {};
  } catch {
    return {}; // Legacy pages may store textContent without valid JSON.
  }
};

const updatedAtMillis = (page) => {
  const parsed = Date.parse(String(page?.updatedAt ?? ''));
  return Number.isFinite(parsed) ? parsed : 0;
};

/**
 * The same page can exist under the patient scope and the dossier scope. The
 * app stores one row per tab/page and keeps the most recent one: do the same,
 * so an outdated copy never reaches the report.
 */
export function latestNotePages(pages) {
  const list = (Array.isArray(pages) ? pages : []).filter(Boolean);
  const keyOf = (page) => JSON.stringify([page.tabKey ?? '', page.subTabKey ?? '', pageNumberOf(page)]);
  const latest = new Map();
  for (const page of list) {
    latest.set(keyOf(page), Math.max(latest.get(keyOf(page)) ?? 0, updatedAtMillis(page)));
  }
  return list.filter((page) => updatedAtMillis(page) === latest.get(keyOf(page)));
}

/**
 * Text of a note as the app shows it, or null when the note was never written.
 *
 * The app displays and edits the text of page zero only. Later pages and the
 * `text_content` column can still hold wording the user has since removed, so
 * they are read only for historical notes whose page zero has no text field.
 * An empty string means "cleared by the user" and must not trigger a fallback.
 */
export function displayedNoteText(pages) {
  const current = latestNotePages(pages);
  const first = current.find((page) => pageNumberOf(page) === 0);
  const drawing = readDrawing(first);
  if (drawing.deleted !== true && typeof drawing.text === 'string') return drawing.text.trim();
  const text = joinReportNotePagesText(current);
  return text || (drawing.deleted === true ? '' : null);
}

/** Shared bathroom/WC note: authoritative once stamped by an edit in the app. */
function sanitaryNoteText(pages) {
  const current = latestNotePages(pages);
  const first = current.find((page) => pageNumberOf(page) === 0);
  const text = joinReportNotePagesText(current, { canonicalPageZero: true });
  return text || (readDrawing(first).noteTextInitialized === true ? '' : null);
}

const joinLegacy = (groups) => groups
  .map((pages) => joinReportNotePagesText(latestNotePages(pages)))
  .filter(Boolean)
  .join('\n\n') || null;

/**
 * Resolves the written notes printed on pages 5 to 7. Each value is null when
 * no current note exists, '' when the user emptied it.
 */
export function resolveVisitOverlayNotes({
  projet, resume, accessibilite, accessibiliteLegacy = [], sanitaires, sanitairesLegacy = [],
}) {
  return {
    projet: displayedNoteText(projet),
    resume: displayedNoteText(resume),
    accessibilite: displayedNoteText(accessibilite) ?? joinLegacy(accessibiliteLegacy),
    sanitaires: sanitaryNoteText(sanitaires) ?? joinLegacy(sanitairesLegacy),
  };
}

/**
 * Notes win over the historical `observations_synthese` row, including when
 * they were emptied. `observationEquipements` stays null when neither source
 * exists, which lets the generator read the older per-WC field.
 */
export function mergeReportObservations(legacy, notes, dossierId) {
  const base = legacy || { id: null, dossierId };
  return {
    ...base,
    projetSouhaitUsage: notes?.projet ?? base.projetSouhaitUsage ?? '',
    resumePreconisations: notes?.resume ?? base.resumePreconisations ?? '',
    observationEquipements: notes?.sanitaires
      ?? (String(base.observationEquipements || '').trim() || null),
    accessibiliteObservation: notes?.accessibilite || null,
  };
}

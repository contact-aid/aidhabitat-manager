import { createHash } from 'node:crypto';
import { gzipSync, gunzipSync } from 'node:zlib';

export const VISIT_RECOMMENDATIONS_PROTOCOL_VERSION = 1;
export const VISIT_RECOMMENDATIONS_REVISION_FIELD = 'app_sync_revision';

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const identifierPattern = /^[A-Za-z_][A-Za-z0-9_]*$/;
const filterValuePattern = /^[A-Za-z0-9:_-]+$/;

const isPlainObject = (value) => (
  value !== null
  && typeof value === 'object'
  && Object.getPrototypeOf(value) === Object.prototype
);

const stringValue = (value) => value == null ? '' : String(value);

const cloneJson = (value) => JSON.parse(JSON.stringify(value));
const compressedItemsPrefix = 'GZIP:';

export const encodeVisitRecommendationsSnapshotItems = (items) => {
  const json = JSON.stringify(items);
  if (json.length <= 80_000) return json;
  return `${compressedItemsPrefix}${gzipSync(Buffer.from(json, 'utf8')).toString('base64')}`;
};

export class VisitRecommendationsPublicationError extends Error {
  constructor(status, code, { observed = null, details = null, cause } = {}) {
    super(code, cause ? { cause } : undefined);
    this.name = 'VisitRecommendationsPublicationError';
    this.status = status;
    this.statusCode = status;
    this.code = code;
    this.observed = observed;
    this.details = details;
  }
}

const fail = (status, code, options) => {
  throw new VisitRecommendationsPublicationError(status, code, options);
};

const canonicalize = (value) => {
  if (Array.isArray(value)) {
    return value.map(canonicalize);
  }
  if (isPlainObject(value)) {
    return Object.fromEntries(
      Object.keys(value)
        .sort()
        .map((key) => [key, canonicalize(value[key])]),
    );
  }
  return value;
};

export const hashVisitRecommendationsRequest = ({ dossierId, items }) => (
  createHash('sha256')
    .update(JSON.stringify(canonicalize({
      dossierId,
      items: items.map((item) => ({
        id: stringValue(item.id).trim(),
        wikiItemId: stringValue(item.wikiItemId).trim(),
        customTitle: stringValue(item.customTitle).trim(),
        note: stringValue(item.note),
        createdAt: stringValue(item.createdAt),
        updatedAt: stringValue(item.updatedAt),
      })),
    })))
    .digest('hex')
);

const normalizeRequestItem = (item) => {
  if (!isPlainObject(item)) {
    fail(400, 'VISIT_RECOMMENDATIONS_ITEM_INVALID');
  }

  const id = stringValue(item.id).trim();
  const wikiItemId = stringValue(item.wikiItemId).trim();
  if (!id) {
    fail(400, 'VISIT_RECOMMENDATIONS_ITEM_ID_REQUIRED');
  }
  if (!wikiItemId) {
    fail(400, 'VISIT_RECOMMENDATIONS_DRAFT_NOT_PUBLISHABLE');
  }
  if (/^local_draft_/i.test(wikiItemId)) {
    fail(409, 'VISIT_RECOMMENDATIONS_WIKI_LINK_LOCAL_DRAFT', {
      details: { wikiItemId },
    });
  }

  return {
    id,
    wikiItemId,
    wikiTitle: stringValue(item.wikiTitle).trim(),
    wikiImageUrl: stringValue(item.wikiImageUrl).trim(),
    wikiTag: stringValue(item.wikiTag).trim(),
    wikiDescription: stringValue(item.wikiDescription),
    customTitle: stringValue(item.customTitle).trim(),
    note: stringValue(item.note),
    createdAt: stringValue(item.createdAt),
    updatedAt: stringValue(item.updatedAt),
  };
};

export const validateVisitRecommendationsEnvelope = ({ dossierId, envelope }) => {
  const normalizedDossierId = stringValue(dossierId).trim();
  if (!normalizedDossierId) {
    fail(400, 'VISIT_RECOMMENDATIONS_DOSSIER_ID_REQUIRED');
  }
  if (!isPlainObject(envelope)) {
    fail(400, 'VISIT_RECOMMENDATIONS_PAYLOAD_INVALID');
  }
  if (envelope.protocolVersion !== VISIT_RECOMMENDATIONS_PROTOCOL_VERSION) {
    fail(400, 'VISIT_RECOMMENDATIONS_PROTOCOL_UNSUPPORTED');
  }

  const writeId = stringValue(envelope.writeId).trim();
  if (!uuidPattern.test(writeId)) {
    fail(428, 'VISIT_RECOMMENDATIONS_WRITE_ID_REQUIRED');
  }

  if (!Object.hasOwn(envelope, 'expectedRevision')) {
    fail(428, 'VISIT_RECOMMENDATIONS_REVISION_REQUIRED');
  }
  const expectedRevision = envelope.expectedRevision == null
    ? null
    : stringValue(envelope.expectedRevision).trim();
  if (expectedRevision !== null && !uuidPattern.test(expectedRevision)) {
    fail(428, 'VISIT_RECOMMENDATIONS_REVISION_REQUIRED');
  }
  if (expectedRevision === writeId) {
    fail(400, 'VISIT_RECOMMENDATIONS_WRITE_ID_MUST_ADVANCE');
  }
  if (!Array.isArray(envelope.items)) {
    fail(400, 'VISIT_RECOMMENDATIONS_ITEMS_REQUIRED');
  }

  const items = envelope.items.map(normalizeRequestItem);
  const ids = new Set();
  for (const item of items) {
    if (ids.has(item.id)) {
      fail(400, 'VISIT_RECOMMENDATIONS_DUPLICATE_ITEM_ID', {
        details: { itemId: item.id },
      });
    }
    ids.add(item.id);
  }

  return {
    dossierId: normalizedDossierId,
    writeId,
    expectedRevision,
    items,
    // The device applies the list returned by the server, so the server may
    // answer with a merged list instead of the exact request.
    mergeAware: envelope.merge === true,
    // Ids the user deleted by hand. A merging device never removes a
    // recommendation by merely leaving it out of its list.
    removedIds: Array.isArray(envelope.removedIds)
      ? envelope.removedIds.map((id) => stringValue(id).trim()).filter(Boolean)
      : [],
    requestHash: hashVisitRecommendationsRequest({
      dossierId: normalizedDossierId,
      items,
    }),
  };
};

const snapshotForClient = (snapshot) => snapshot == null ? null : ({
  revision: snapshot.revision,
  items: cloneJson(snapshot.items),
  updatedAt: snapshot.updatedAt,
});

const matchesAppliedWrite = (snapshot, mutation) => (
  snapshot?.lastWriteId === mutation.writeId
  && snapshot?.requestHash === mutation.requestHash
);

const matchesAppliedSnapshot = (snapshot, next) => (
  snapshot?.revision === next.revision
  && snapshot?.lastWriteId === next.lastWriteId
  && snapshot?.requestHash === next.requestHash
  && JSON.stringify(snapshot?.items) === JSON.stringify(next.items)
);

const normalizePublishedItems = async (items, resolveWikiItem) => {
  const resolved = await Promise.all(items.map(async (item) => ({
    item,
    wikiItem: await resolveWikiItem(item.wikiItemId),
  })));
  const staleWikiItemIds = resolved
    .filter(({ wikiItem }) => !wikiItem)
    .map(({ item }) => item.wikiItemId);
  if (staleWikiItemIds.length > 0) {
    fail(409, 'VISIT_RECOMMENDATIONS_WIKI_LINK_STALE', {
      details: { wikiItemIds: staleWikiItemIds },
    });
  }

  return resolved.map(({ item, wikiItem }) => ({
    ...item,
    wikiItemId: stringValue(wikiItem.id).trim(),
    wikiTitle: stringValue(wikiItem.title).trim(),
    // The snapshot stores identities and user-authored content, not embedded
    // library binaries. GET rehydrates the current authoritative image.
    wikiImageUrl: /^data:/i.test(stringValue(wikiItem.imageUrl).trim())
      ? ''
      : stringValue(wikiItem.imageUrl).trim(),
    wikiTag: stringValue(wikiItem.tags?.[0] ?? wikiItem.tag).trim(),
    wikiDescription: stringValue(wikiItem.description),
  }));
};

const itemContentKey = (item) => JSON.stringify(canonicalize({
  id: stringValue(item?.id).trim(),
  wikiItemId: stringValue(item?.wikiItemId).trim(),
  customTitle: stringValue(item?.customTitle).trim(),
  note: stringValue(item?.note),
}));

const itemId = (item) => stringValue(item?.id).trim();

/** Short fingerprint of what the user authored in one recommendation. */
export const visitRecommendationItemFingerprint = (item) => (
  createHash('sha256').update(itemContentKey(item)).digest('hex').slice(0, 16)
);

/**
 * Items of [loser] that would no longer exist after [winner] is kept: absent
 * ids always, and also changed content when [includeChanged] is set.
 */
export const lostVisitRecommendationItems = (loser, winner, { includeChanged = false } = {}) => {
  const winnerById = new Map(
    (Array.isArray(winner) ? winner : []).map((item) => [itemId(item), item]),
  );
  return (Array.isArray(loser) ? loser : []).filter((item) => {
    const match = winnerById.get(itemId(item));
    if (!match) return true;
    return includeChanged && itemContentKey(match) !== itemContentKey(item);
  });
};

const editTimeMs = (item, nowMs) => {
  const parsed = Date.parse(stringValue(item?.updatedAt));
  if (!Number.isFinite(parsed)) return NaN;
  // A device clock ahead of the server must not win every later comparison.
  return Number.isFinite(nowMs) ? Math.min(parsed, nowMs) : parsed;
};

const commonPrefixLength = (a, b) => {
  const max = Math.min(a.length, b.length);
  let index = 0;
  while (index < max && a[index] === b[index]) index += 1;
  return index;
};

const commonSuffixLength = (a, b, limit) => {
  let index = 0;
  while (index < limit && a[a.length - 1 - index] === b[b.length - 1 - index]) index += 1;
  return index;
};

/** One edit of [base] as "replace base[start, end) with [inserted]". */
const singleEdit = (base, text) => {
  const start = commonPrefixLength(base, text);
  const suffix = commonSuffixLength(base, text, Math.min(base.length, text.length) - start);
  return { start, end: base.length - suffix, inserted: text.slice(start, text.length - suffix) };
};

const joinTexts = (first, second) => (
  !first || !second || /\s$/.test(first) || /^\s/.test(second) ? `${first}${second}` : `${first} ${second}`
);

const noteVersionLabel = (item) => {
  const ms = Date.parse(stringValue(item?.updatedAt));
  if (!Number.isFinite(ms)) return 'Autre version, non fusionnée';
  const parts = Object.fromEntries(new Intl.DateTimeFormat('fr-FR', {
    timeZone: 'Europe/Paris', day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit', hour12: false,
  }).formatToParts(new Date(ms)).map((part) => [part.type, part.value]));
  return `Autre version, modifiée le ${parts.day}/${parts.month}/${parts.year} à ${parts.hour}:${parts.minute}`;
};

/**
 * Merges two versions of a free-text note so that no text leaves the note.
 *
 * [older] and [newer] are the two versions in edit order; [base] is the text
 * both started from, when it is still known.
 * - additions made at different places are both applied;
 * - two additions at the same place are kept one after the other, in edit
 *   order;
 * - a passage both sides rewrote keeps the newer note, followed by the older
 *   one under a dated heading, for the user to tidy up.
 * Returns `{ text, mode }` with mode `same`, `combined` or `both_versions`.
 */
export const mergeVisitRecommendationNotes = ({ base = null, older, newer, olderItem = null }) => {
  const first = stringValue(older);
  const second = stringValue(newer);
  if (first === second) return { text: second, mode: 'same' };
  if (!first.trim()) return { text: second, mode: 'combined' };
  if (!second.trim()) return { text: first, mode: 'combined' };

  const origin = typeof base === 'string'
    ? base
    // Without the common ancestor, what both versions share stands in for it.
    : (() => {
        const start = commonPrefixLength(first, second);
        const suffix = commonSuffixLength(first, second, Math.min(first.length, second.length) - start);
        return `${first.slice(0, start)}${first.slice(first.length - suffix)}`;
      })();
  const a = singleEdit(origin, first);
  const b = singleEdit(origin, second);
  const [left, right] = a.start <= b.start ? [a, b] : [b, a];

  if (left.end <= right.start && !(left.start === right.start && left.end === right.end)) {
    return {
      text: `${origin.slice(0, left.start)}${left.inserted}${origin.slice(left.end, right.start)}${right.inserted}${origin.slice(right.end)}`,
      mode: 'combined',
    };
  }
  if (a.start === b.start && a.end === b.end && a.start === a.end) {
    // Two additions at the very same place: both stay, in edit order.
    const inserted = a.inserted.includes(b.inserted)
      ? a.inserted
      : b.inserted.includes(a.inserted) ? b.inserted : joinTexts(a.inserted, b.inserted);
    return { text: `${origin.slice(0, a.start)}${inserted}${origin.slice(a.end)}`, mode: 'combined' };
  }
  if (second.includes(first)) return { text: second, mode: 'combined' };
  if (first.includes(second)) return { text: first, mode: 'combined' };
  return {
    text: `${second.replace(/\s+$/, '')}\n\n— ${noteVersionLabel(olderItem)} —\n${first}`,
    mode: 'both_versions',
  };
};

/**
 * Merges a list published from an older revision with the list the server
 * holds now, one recommendation at a time.
 *
 * [base] maps item id to its fingerprint in the revision the device started
 * from, or is null when that revision is no longer known. With a base:
 * - an item only one side changed takes that side's version;
 * - an item listed in [removedIds] (deleted by hand on the device) is
 *   removed, unless the other side changed it meanwhile (a modification is
 *   never destroyed by a removal); an item merely absent from the device's
 *   list is always kept;
 * - an item both sides changed keeps the later edit (item `updatedAt`) for
 *   its short fields, and merges the two notes (mergeVisitRecommendationNotes).
 * Without a base nothing is ever removed, and differing items are decided by
 * edit time. Every version that does not survive is returned in `archived`.
 */
export const mergeVisitRecommendationItems = ({
  base = null, server, incoming, now, removedIds = [], seen = null,
}) => {
  const removed = new Set(removedIds);
  // [seen] lists the earlier stored states of each item. A device copy that
  // equals one of them and carries no later edit time is a screen that was not
  // refreshed, not an edit: it must not bring the old text back.
  const isStaleCopy = (mine, theirs, nowMs) => {
    const past = seen instanceof Map ? seen.get(itemId(mine)) : null;
    if (!(past instanceof Set) || !past.has(visitRecommendationItemFingerprint(mine))) return false;
    const mineMs = editTimeMs(mine, nowMs);
    const theirsMs = editTimeMs(theirs, nowMs);
    return !(Number.isFinite(mineMs) && Number.isFinite(theirsMs) && mineMs > theirsMs);
  };
  const nowMs = Date.parse(stringValue(now));
  const serverItems = Array.isArray(server) ? server : [];
  const incomingItems = Array.isArray(incoming) ? incoming : [];
  const serverById = new Map(serverItems.map((item) => [itemId(item), item]));
  const incomingIds = new Set(incomingItems.map(itemId));
  const baseOf = (id) => (base instanceof Map ? base.get(id) : undefined);
  const items = [];
  const archived = [];

  for (const mine of incomingItems) {
    const id = itemId(mine);
    const theirs = serverById.get(id);
    const known = baseOf(id);
    const mineUnchanged = known !== undefined && visitRecommendationItemFingerprint(mine) === known;
    if (!theirs) {
      // Removed on the server while this device left it untouched: stays removed.
      if (mineUnchanged) continue;
      items.push(mine);
      continue;
    }
    if (itemContentKey(theirs) === itemContentKey(mine)) {
      // Same authored content: keep the stored edit times, with the library
      // details resolved for this request.
      items.push({
        ...theirs,
        wikiTitle: mine.wikiTitle,
        wikiImageUrl: mine.wikiImageUrl,
        wikiTag: mine.wikiTag,
        wikiDescription: mine.wikiDescription,
      });
      continue;
    }
    if (mineUnchanged) {
      items.push(theirs);
      continue;
    }
    if (isStaleCopy(mine, theirs, nowMs)) {
      items.push(theirs);
      archived.push({ id, reason: 'stale_device_copy', lost: mine, kept: theirs });
      continue;
    }
    if (known !== undefined && visitRecommendationItemFingerprint(theirs) === known) {
      items.push(mine);
      continue;
    }
    const mineMs = editTimeMs(mine, nowMs);
    const theirsMs = editTimeMs(theirs, nowMs);
    const mineWins = Number.isFinite(mineMs) && (!Number.isFinite(theirsMs) || mineMs > theirsMs);
    const [newer, older] = mineWins ? [mine, theirs] : [theirs, mine];
    // Short fields take the later edit; the free-text note is merged so that
    // neither side's text leaves the note.
    const note = mergeVisitRecommendationNotes({
      base: base?.notes instanceof Map && base.notes.has(id) ? base.notes.get(id) : null,
      older: older.note,
      newer: newer.note,
      olderItem: older,
    });
    const kept = note.text === stringValue(newer.note)
      ? newer
      : { ...newer, note: note.text, ...(Number.isFinite(nowMs) ? { updatedAt: stringValue(now) } : {}) };
    items.push(kept);
    const shortFieldsDiffer = itemContentKey({ ...older, note: '' }) !== itemContentKey({ ...newer, note: '' });
    const reason = note.mode === 'same' || shortFieldsDiffer
      ? (mineWins ? 'older_server_edit' : 'older_device_edit')
      : (note.mode === 'both_versions' ? 'note_kept_both_versions' : 'note_combined');
    archived.push({ id, reason, lost: older, kept });
  }

  for (const theirs of serverItems) {
    const id = itemId(theirs);
    if (incomingIds.has(id)) continue;
    const known = baseOf(id);
    if (removed.has(id) && known !== undefined && visitRecommendationItemFingerprint(theirs) === known) {
      // The user deleted an item nobody changed meanwhile.
      archived.push({ id, reason: 'removed', lost: theirs, kept: null });
      continue;
    }
    // Merely absent from the device's list: an empty or partial local list
    // (fresh install, list not downloaded yet) must never delete anything.
    items.push(theirs);
  }

  return { items, archived };
};

const requireStore = (store) => {
  if (!store || typeof store.read !== 'function' || typeof store.compareAndSwap !== 'function') {
    throw new TypeError('A snapshot store with read and compareAndSwap is required');
  }
};

/**
 * Publishes a complete, linked-only recommendation snapshot.
 *
 * compareAndSwap must atomically replace one row when its revision matches,
 * or atomically create it when expectedRevision is null. It must never emulate
 * this contract with a delete/create loop.
 *
 * A list built from an older revision is handled in one of three ways:
 * - [mergeConcurrent] and a device that declares `merge: true`: the two lists
 *   are merged one recommendation at a time (mergeVisitRecommendationItems).
 *   The device must apply the returned list, which can differ from its own.
 * - otherwise [preferLocal]: the incoming list replaces the stored one (the
 *   behaviour older builds rely on);
 * - otherwise a revision conflict.
 * Every recommendation version that does not survive is first handed to
 * [archive]; if archiving fails nothing is written. [history] remembers the
 * fingerprints of recent revisions so that a merge knows what each side
 * started from; it is optional and its failures never block a publication.
 */
export const createVisitRecommendationsPublisher = ({
  store,
  resolveWikiItem,
  now = () => new Date().toISOString(),
  preferLocal = false,
  mergeConcurrent = false,
  history = null,
  archive = null,
}) => {
  requireStore(store);
  if (typeof resolveWikiItem !== 'function') {
    throw new TypeError('An authoritative wiki resolver is required');
  }
  if (archive != null && typeof archive !== 'function') {
    throw new TypeError('archive must be a function');
  }

  const archiveLost = async (entries, context) => {
    if (!archive || entries.length === 0) return;
    try {
      await archive(cloneJson(entries), context);
    } catch (cause) {
      fail(503, 'VISIT_RECOMMENDATIONS_ARCHIVE_FAILED', { cause });
    }
  };

  const readBase = async (dossierId, revision) => {
    if (revision == null) return new Map();
    try {
      const known = await history?.read(dossierId, revision);
      return known instanceof Map ? known : null;
    } catch {
      return null;
    }
  };

  const readSeen = async (dossierId) => {
    try {
      const seen = await history?.seen?.(dossierId);
      return seen instanceof Map ? seen : null;
    } catch {
      return null;
    }
  };

  const remember = async (snapshot) => {
    try {
      await history?.record(snapshot.dossierId, snapshot.revision, snapshot.items);
    } catch {
      // The history only improves later merges; a missing entry falls back to
      // the merge that never removes anything.
    }
  };

  return async ({ dossierId, envelope }) => {
    const mutation = validateVisitRecommendationsEnvelope({ dossierId, envelope });
    const publishedItems = await normalizePublishedItems(
      mutation.items,
      resolveWikiItem,
    );
    const canMerge = mergeConcurrent && mutation.mergeAware;
    const attempts = canMerge || preferLocal ? 2 : 1;
    for (let attempt = 0; attempt < attempts; attempt++) {
      const requestNow = now();
      const before = await store.read(mutation.dossierId);

      if (before?.lastWriteId === mutation.writeId) {
        // A merged write stores the merged list, whose hash differs from the
        // request: the write id alone identifies the replay.
        if (!matchesAppliedWrite(before, mutation) && !mutation.mergeAware) {
          fail(409, 'VISIT_RECOMMENDATIONS_WRITE_ID_REUSED', {
            observed: snapshotForClient(before),
          });
        }
        return {
          applied: true,
          replay: true,
          // The stored list differs from the request when the first attempt
          // was merged: the device must apply it, exactly as the first time.
          merged: !matchesAppliedWrite(before, mutation),
          snapshot: snapshotForClient(before),
        };
      }

      const currentRevision = before?.revision ?? null;
      const revisionMatches = currentRevision === mutation.expectedRevision;
      let nextItems = publishedItems;
      let lost;
      let merged = false;
      // This protection does not depend on [mergeConcurrent]: a device that
      // applies the returned list never deletes by omission.
      if (revisionMatches && mutation.mergeAware && before) {
        // Same revision: the device's edits apply as they are, but only its
        // explicit deletions remove anything.
        const outcome = mergeVisitRecommendationItems({
          base: new Map(before.items.map((item) => [itemId(item), visitRecommendationItemFingerprint(item)])),
          server: before.items,
          incoming: publishedItems,
          now: requestNow,
          removedIds: mutation.removedIds,
          seen: await readSeen(mutation.dossierId),
        });
        nextItems = outcome.items;
        lost = outcome.archived;
        // The device must apply the stored list whenever it differs from what
        // it sent: kept items it lacked, or an old copy that was not applied.
        merged = nextItems.length !== publishedItems.length
          || outcome.archived.some((entry) => entry.reason === 'stale_device_copy');
      } else if (revisionMatches) {
        lost = lostVisitRecommendationItems(before?.items, publishedItems)
          .map((item) => ({ id: itemId(item), reason: 'removed', lost: item, kept: null }));
      } else if (!before) {
        // The device expected a list that no longer exists: nothing to merge.
        if (!canMerge && !preferLocal) {
          fail(409, 'VISIT_RECOMMENDATIONS_REVISION_CONFLICT', { observed: null });
        }
        lost = [];
      } else if (canMerge) {
        const outcome = mergeVisitRecommendationItems({
          base: await readBase(mutation.dossierId, mutation.expectedRevision),
          server: before.items,
          incoming: publishedItems,
          now: requestNow,
          removedIds: mutation.removedIds,
          seen: await readSeen(mutation.dossierId),
        });
        nextItems = outcome.items;
        lost = outcome.archived;
        merged = true;
      } else if (preferLocal) {
        const keptById = new Map(publishedItems.map((item) => [itemId(item), item]));
        lost = lostVisitRecommendationItems(before.items, publishedItems, { includeChanged: true })
          .map((item) => ({
            id: itemId(item),
            reason: keptById.has(itemId(item)) ? 'replaced_unseen' : 'removed_unseen',
            lost: item,
            kept: keptById.get(itemId(item)) ?? null,
          }));
      } else {
        fail(409, 'VISIT_RECOMMENDATIONS_REVISION_CONFLICT', {
          observed: snapshotForClient(before),
        });
      }

      const next = {
        dossierId: mutation.dossierId,
        revision: mutation.writeId,
        lastWriteId: mutation.writeId,
        // The hash is the stored list's own. A merge can keep the server's
        // copy of a recommendation the device sent unchanged (same text,
        // edit times written differently) without reporting a merged list:
        // the request's hash would then not match the row, which every later
        // read rejects as corrupt.
        requestHash: nextItems === publishedItems
          ? mutation.requestHash
          : hashVisitRecommendationsRequest({ dossierId: mutation.dossierId, items: nextItems }),
        items: nextItems,
        updatedAt: requestNow,
      };

      await archiveLost(lost, {
        dossierId: mutation.dossierId,
        writeId: mutation.writeId,
        recordId: before?.recordId ?? null,
        baseKnown: revisionMatches,
      });

      let outcome;
      try {
        outcome = await store.compareAndSwap({
          dossierId: mutation.dossierId,
          expectedRevision: currentRevision,
          next: cloneJson(next),
        });
      } catch (cause) {
        let observed;
        try {
          observed = await store.read(mutation.dossierId);
        } catch (readCause) {
          fail(503, 'VISIT_RECOMMENDATIONS_WRITE_UNCONFIRMED', {
            cause: new AggregateError([cause, readCause]),
          });
        }
        if (matchesAppliedSnapshot(observed, next)) {
          await remember(next);
          return {
            applied: true,
            replay: true,
            merged,
            snapshot: snapshotForClient(observed),
          };
        }
        fail(503, 'VISIT_RECOMMENDATIONS_WRITE_UNCONFIRMED', {
          observed: snapshotForClient(observed),
          cause,
        });
      }

      if (outcome?.status === 'applied') {
        const observed = outcome.snapshot ?? await store.read(mutation.dossierId);
        if (matchesAppliedSnapshot(observed, next)) {
          await remember(next);
          return {
            applied: true,
            replay: Boolean(outcome.replay),
            merged,
            snapshot: snapshotForClient(observed),
          };
        }
        fail(503, 'VISIT_RECOMMENDATIONS_WRITE_UNCONFIRMED', {
          observed: snapshotForClient(observed),
        });
      }

      if (outcome?.status === 'revision_changed') {
        const observed = outcome.snapshot ?? await store.read(mutation.dossierId);
        if (observed?.lastWriteId === mutation.writeId
            && (mutation.mergeAware || matchesAppliedWrite(observed, mutation))) {
          return {
            applied: true,
            replay: true,
            merged: !matchesAppliedWrite(observed, mutation),
            snapshot: snapshotForClient(observed),
          };
        }
        // Another write landed between our read and our swap: decide again
        // against that newer state.
        if (attempts > 1 && attempt === 0) continue;
        fail(attempts > 1 ? 503 : 409,
          attempts > 1 ? 'VISIT_RECOMMENDATIONS_COMPETING_WRITE_RETRY'
            : 'VISIT_RECOMMENDATIONS_REVISION_CONFLICT', {
            observed: snapshotForClient(observed),
          });
      }

      fail(503, 'VISIT_RECOMMENDATIONS_WRITE_UNCONFIRMED', {
        observed: snapshotForClient(outcome?.snapshot),
      });
    }
  };
};

/**
 * Remembers, per dossier, the item fingerprints and note texts of the latest
 * revisions in one small JSON file. The note texts are personal data: the
 * caller must store the file like the database itself.
 * `read` and `write` are injected so that the caller owns the storage.
 */
export const createVisitRecommendationsRevisionHistory = ({ read, write, keep = 12, keepSeen = 60 }) => {
  if (typeof read !== 'function' || typeof write !== 'function') {
    throw new TypeError('read and write are required');
  }
  const loadAll = async (dossierId) => {
    const stored = await read(String(dossierId));
    return {
      revisions: Array.isArray(stored?.revisions) ? stored.revisions : [],
      seen: isPlainObject(stored?.seen) ? stored.seen : {},
    };
  };
  const load = async (dossierId) => (await loadAll(dossierId)).revisions;
  return {
    /**
     * Earlier stored states of each item (fingerprints only, no text), the
     * current one excluded: what a screen that was not refreshed would resend.
     */
    async seen(dossierId) {
      const { revisions, seen } = await loadAll(dossierId);
      const current = revisions.at(-1)?.fingerprints ?? {};
      const past = new Map();
      const add = (id, fingerprint) => {
        if (typeof fingerprint !== 'string' || current[id] === fingerprint) return;
        if (!past.has(id)) past.set(id, new Set());
        past.get(id).add(fingerprint);
      };
      for (const [id, list] of Object.entries(seen)) {
        if (Array.isArray(list)) for (const fingerprint of list) add(id, fingerprint);
      }
      for (const entry of revisions.slice(0, -1)) {
        if (!isPlainObject(entry?.fingerprints)) continue;
        for (const [id, fingerprint] of Object.entries(entry.fingerprints)) add(id, fingerprint);
      }
      return past;
    },
    async read(dossierId, revision) {
      const entry = (await load(dossierId)).find((item) => item?.revision === revision);
      if (!entry || !isPlainObject(entry.fingerprints)) return null;
      const known = new Map(Object.entries(entry.fingerprints));
      // The note texts let a later merge tell what each side added.
      if (isPlainObject(entry.notes)) known.notes = new Map(Object.entries(entry.notes));
      return known;
    },
    async record(dossierId, revision, items) {
      if (!revision || !Array.isArray(items)) return;
      const { revisions, seen } = await loadAll(dossierId);
      if (revisions.some((item) => item?.revision === revision)) return;
      for (const item of items) {
        const id = itemId(item);
        const fingerprint = visitRecommendationItemFingerprint(item);
        const list = Array.isArray(seen[id]) ? seen[id].filter((value) => value !== fingerprint) : [];
        seen[id] = [...list, fingerprint].slice(-keepSeen);
      }
      revisions.push({
        revision,
        fingerprints: Object.fromEntries(
          items.map((item) => [itemId(item), visitRecommendationItemFingerprint(item)]),
        ),
        notes: Object.fromEntries(items.map((item) => [itemId(item), stringValue(item?.note)])),
      });
      await write(String(dossierId), { revisions: revisions.slice(-keep), seen });
    },
  };
};

const parseSnapshotItems = (value) => {
  try {
    const stored = stringValue(value);
    const json = stored.startsWith(compressedItemsPrefix)
      ? gunzipSync(Buffer.from(stored.slice(compressedItemsPrefix.length), 'base64')).toString('utf8')
      : stored;
    const parsed = JSON.parse(json);
    if (!Array.isArray(parsed)) throw new TypeError('items_json is not an array');
    return parsed;
  } catch (cause) {
    fail(503, 'VISIT_RECOMMENDATIONS_SNAPSHOT_CORRUPT', { cause });
  }
};

const mapSnapshotRow = (row) => {
  if (!row) return null;
  const revision = stringValue(row[VISIT_RECOMMENDATIONS_REVISION_FIELD]).trim();
  const lastWriteId = stringValue(row.last_write_id).trim();
  const requestHash = stringValue(row.request_hash).trim();
  if (!Number.isSafeInteger(Number(row.Id)) || !uuidPattern.test(revision)
      || !uuidPattern.test(lastWriteId) || !/^[0-9a-f]{64}$/i.test(requestHash)) {
    fail(503, 'VISIT_RECOMMENDATIONS_SNAPSHOT_CORRUPT');
  }
  const mapped = {
    recordId: Number(row.Id),
    dossierId: stringValue(row.dossier_id),
    revision,
    lastWriteId,
    requestHash,
    items: parseSnapshotItems(row.items_json),
    updatedAt: stringValue(row.updated_at),
  };
  if (!mapped.dossierId || hashVisitRecommendationsRequest(mapped) !== requestHash) {
    fail(503, 'VISIT_RECOMMENDATIONS_SNAPSHOT_CORRUPT');
  }
  return mapped;
};

const snapshotFields = (snapshot) => ({
  dossier_id: snapshot.dossierId,
  items_json: encodeVisitRecommendationsSnapshotItems(snapshot.items),
  request_hash: snapshot.requestHash,
  [VISIT_RECOMMENDATIONS_REVISION_FIELD]: snapshot.revision,
  last_write_id: snapshot.lastWriteId,
  updated_at: snapshot.updatedAt,
});

/**
 * NocoDB REST adapter for the dedicated one-row-per-dossier snapshot table.
 * The injected request function must not retry writes or fall back to MCP.
 * A database UNIQUE constraint on dossier_id is mandatory for atomic create.
 */
export const createNocodbVisitRecommendationsSnapshotStore = ({
  baseId,
  tableId,
  request,
}) => {
  if (!identifierPattern.test(baseId ?? '') || !identifierPattern.test(tableId ?? '')) {
    throw new TypeError('Valid NocoDB base and table identifiers are required');
  }
  if (typeof request !== 'function') {
    throw new TypeError('A NocoDB REST request adapter is required');
  }

  const read = async (dossierId) => {
    if (!filterValuePattern.test(String(dossierId))) {
      fail(400, 'VISIT_RECOMMENDATIONS_DOSSIER_ID_INVALID');
    }
    const params = new URLSearchParams({
      where: `(dossier_id,eq,${String(dossierId)})`,
      limit: '2',
      fields: [
        'Id',
        'dossier_id',
        'items_json',
        'request_hash',
        VISIT_RECOMMENDATIONS_REVISION_FIELD,
        'last_write_id',
        'updated_at',
      ].join(','),
    });
    const result = await request({
      method: 'GET',
      path: `/api/v2/tables/${tableId}/records?${params}`,
    });
    const rows = Array.isArray(result) ? result : result?.list;
    if (!Array.isArray(rows) || rows.length > 1) {
      fail(503, 'VISIT_RECOMMENDATIONS_SNAPSHOT_NOT_UNIQUE');
    }
    const snapshot = mapSnapshotRow(rows[0]);
    if (snapshot && snapshot.dossierId !== String(dossierId)) {
      fail(503, 'VISIT_RECOMMENDATIONS_SNAPSHOT_SCOPE_MISMATCH');
    }
    return snapshot;
  };

  const compareAndSwap = async ({ dossierId, expectedRevision, next }) => {
    const observed = await read(dossierId);
    if ((observed?.revision ?? null) !== expectedRevision) {
      return { status: 'revision_changed', snapshot: observed };
    }

    if (!observed) {
      await request({
        method: 'POST',
        path: `/api/v2/tables/${tableId}/records`,
        body: snapshotFields(next),
      });
    } else {
      const params = new URLSearchParams({
        where: `(Id,eq,${observed.recordId})~and(${VISIT_RECOMMENDATIONS_REVISION_FIELD},eq,${expectedRevision})`,
      });
      await request({
        method: 'PATCH',
        path: `/api/v1/db/data/bulk/noco/${baseId}/${tableId}/all?${params}`,
        body: snapshotFields(next),
      });
    }

    const after = await read(dossierId);
    if (after?.revision === next.revision
        && after?.lastWriteId === next.lastWriteId
        && after?.requestHash === next.requestHash
        && JSON.stringify(after?.items) === JSON.stringify(next.items)) {
      return { status: 'applied', replay: false, snapshot: after };
    }
    return { status: 'revision_changed', snapshot: after };
  };

  return { read, compareAndSwap };
};

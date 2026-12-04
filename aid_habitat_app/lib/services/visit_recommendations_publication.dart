import 'dart:async';
import 'dart:convert';

const int visitRecommendationsProtocolVersion = 1;

final RegExp _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
);

List<Map<String, dynamic>> _cloneItems(Iterable<Map<String, dynamic>> items) {
  return items
      .map(
        (item) => (jsonDecode(jsonEncode(item)) as Map).cast<String, dynamic>(),
      )
      .toList(growable: false);
}

/// Edit times are compared by the server across devices, so they must name an
/// absolute instant. `DateTime.now().toIso8601String()` writes local time with
/// no offset, which the server would read as UTC: a device in France would
/// then look one or two hours newer than it is and win every comparison.
/// Offset-less values are local times of this device and are converted here.
String visitRecommendationUtcTimestamp(Object? value) {
  final raw = value?.toString().trim() ?? '';
  if (raw.isEmpty) return raw;
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return raw;
  return parsed.toUtc().toIso8601String();
}

List<Map<String, dynamic>> _withUtcTimestamps(
  Iterable<Map<String, dynamic>> items,
) {
  return _cloneItems(items)
      .map((item) {
        for (final key in const ['createdAt', 'updatedAt']) {
          if (item[key] != null) {
            item[key] = visitRecommendationUtcTimestamp(item[key]);
          }
        }
        return item;
      })
      .toList(growable: false);
}

bool _isDraft(Map<String, dynamic> item) =>
    (item['wikiItemId']?.toString() ?? '').trim().isEmpty;

bool _hasLocalWikiDraft(Map<String, dynamic> item) =>
    (item['wikiItemId']?.toString() ?? '').trim().toLowerCase().startsWith(
      'local_draft_',
    );

bool _isLocalOnly(Map<String, dynamic> item) =>
    _isDraft(item) || _hasLocalWikiDraft(item);

class VisitRecommendationsPublicationPlan {
  const VisitRecommendationsPublicationPlan({
    required this.localItems,
    required this.drafts,
    required this.publishedItems,
    required this.shouldEnqueue,
    required this.envelope,
  });

  /// The exact local list. Drafts are never removed to prepare a publication.
  final List<Map<String, dynamic>> localItems;
  final List<Map<String, dynamic>> drafts;
  final List<Map<String, dynamic>> publishedItems;
  final bool shouldEnqueue;

  /// Null when the change is draft-only and there is no published state to
  /// withdraw. Otherwise this is the complete replacement request.
  final Map<String, dynamic>? envelope;
}

class VisitRecommendationsWikiRemap {
  const VisitRecommendationsWikiRemap({
    required this.items,
    required this.changed,
  });

  final List<Map<String, dynamic>> items;
  final bool changed;
}

/// Pure helper for the transaction that acknowledges creation of a wiki item.
/// Queue management remains the caller's responsibility: a running publication
/// must stay immutable, and a changed list gets a new publication intention.
VisitRecommendationsWikiRemap remapVisitRecommendationWikiReference({
  required List<Map<String, dynamic>> items,
  required String oldWikiItemId,
  required String newWikiItemId,
}) {
  final oldId = oldWikiItemId.trim();
  final newId = newWikiItemId.trim();
  if (oldId.isEmpty ||
      newId.isEmpty ||
      _hasLocalWikiDraft({'wikiItemId': newId})) {
    throw ArgumentError(
      'A local source id and a final remote wiki id are required',
    );
  }

  var changed = false;
  final remapped = _cloneItems(items)
      .map((item) {
        if ((item['wikiItemId']?.toString() ?? '').trim() != oldId) return item;
        changed = true;
        return <String, dynamic>{...item, 'wikiItemId': newId};
      })
      .toList(growable: false);

  return VisitRecommendationsWikiRemap(items: remapped, changed: changed);
}

/// Separates local drafts from the authoritative published snapshot.
///
/// [hadPublishedItems] must describe the last local published baseline, before
/// applying [items]. [hasPendingPublication] covers a replacement already in
/// the durable queue. A resulting empty published list is enqueued when either
/// flag is true so an intentional remote deletion is not mistaken for a no-op.
///
/// Deliberately no local wiki-cache argument is accepted: linked candidates
/// must reach the server, whose authoritative library validation decides
/// whether a link is stale.
VisitRecommendationsPublicationPlan planVisitRecommendationsPublication({
  required List<Map<String, dynamic>> items,
  required bool hadPublishedItems,
  required bool hasPendingPublication,
  required bool remoteSnapshotExists,
  required String writeId,
  String? remoteRevision,
  Set<String> removedIds = const <String>{},
}) {
  final localItems = _cloneItems(items);
  final drafts = _cloneItems(localItems.where(_isLocalOnly));
  final publishedItems = _cloneItems(
    localItems.where((item) => !_isLocalOnly(item)),
  );
  final shouldEnqueue =
      publishedItems.isNotEmpty || hadPublishedItems || hasPendingPublication;

  if (!shouldEnqueue) {
    return VisitRecommendationsPublicationPlan(
      localItems: localItems,
      drafts: drafts,
      publishedItems: publishedItems,
      shouldEnqueue: false,
      envelope: null,
    );
  }

  final normalizedWriteId = writeId.trim();
  if (!_uuidPattern.hasMatch(normalizedWriteId)) {
    throw ArgumentError.value(writeId, 'writeId', 'A stable UUID is required');
  }

  final normalizedRevision = remoteRevision?.trim();
  if (remoteSnapshotExists &&
      (normalizedRevision == null ||
          !_uuidPattern.hasMatch(normalizedRevision))) {
    throw StateError(
      'The remote recommendation revision must be pulled before publication',
    );
  }
  if (!remoteSnapshotExists && normalizedRevision != null) {
    throw StateError('A revision cannot exist without a remote snapshot');
  }
  if (normalizedRevision == normalizedWriteId) {
    throw ArgumentError.value(
      writeId,
      'writeId',
      'The write UUID must advance the remote revision',
    );
  }

  return VisitRecommendationsPublicationPlan(
    localItems: localItems,
    drafts: drafts,
    publishedItems: publishedItems,
    shouldEnqueue: true,
    envelope: <String, dynamic>{
      'protocolVersion': visitRecommendationsProtocolVersion,
      'writeId': normalizedWriteId,
      'expectedRevision': normalizedRevision,
      'items': _withUtcTimestamps(publishedItems),
      // This build applies the list returned by the server, so the server
      // may merge it with another device's edits instead of replacing.
      'merge': true,
      // Only what the user deleted by hand may be removed on the server. A
      // list that merely lacks a recommendation (empty screen, list not
      // downloaded yet) must never delete it.
      'removedIds':
          removedIds
              .map((id) => id.trim())
              .where(
                (id) =>
                    id.isNotEmpty &&
                    !publishedItems.any((item) => _itemId(item) == id),
              )
              .toSet()
              .toList()
            ..sort(),
    },
  );
}

/// Applies a pulled published snapshot without allowing it to erase drafts.
List<Map<String, dynamic>> mergePublishedRecommendationsWithLocalDrafts({
  required List<Map<String, dynamic>> remotePublishedItems,
  required List<Map<String, dynamic>> localItems,
}) {
  final invalidRemoteDraft = remotePublishedItems.any(_isDraft);
  if (invalidRemoteDraft) {
    throw const FormatException(
      'A published recommendation snapshot cannot contain drafts',
    );
  }

  return <Map<String, dynamic>>[
    ..._cloneItems(remotePublishedItems),
    ..._cloneItems(localItems.where(_isLocalOnly)),
  ];
}

String _itemId(Map<String, dynamic> item) =>
    (item['id']?.toString() ?? '').trim();

/// What the user authored in one recommendation. Library details and
/// timestamps are not part of it.
String visitRecommendationContentKey(Map<String, dynamic> item) => jsonEncode([
  _itemId(item),
  (item['wikiItemId']?.toString() ?? '').trim(),
  (item['customTitle']?.toString() ?? '').trim(),
  item['note']?.toString() ?? '',
]);

/// Brings the list merged by the server into the local list after a
/// publication. [sent] is the published list of the request, [returned] the
/// server's answer and [local] the current local list, which the user may
/// have edited while the request was in flight.
///
/// - a recommendation left untouched since the request takes the server's
///   version, or disappears when the server no longer has it;
/// - one edited or removed locally since the request stays as it is locally:
///   that change belongs to the next publication;
/// - one the server added is added; local-only drafts are always kept.
List<Map<String, dynamic>> applyMergedVisitRecommendations({
  required List<Map<String, dynamic>> sent,
  required List<Map<String, dynamic>> returned,
  required List<Map<String, dynamic>> local,
  Set<String> removedIds = const <String>{},
}) {
  if (returned.any(_isDraft)) {
    throw const FormatException(
      'A published recommendation snapshot cannot contain drafts',
    );
  }
  final sentById = {for (final item in sent) _itemId(item): item};
  final returnedById = {for (final item in returned) _itemId(item): item};
  final localIds = <String>{};
  final result = <Map<String, dynamic>>[];
  for (final item in _cloneItems(local)) {
    final id = _itemId(item);
    localIds.add(id);
    if (_isLocalOnly(item)) {
      result.add(item);
      continue;
    }
    final sentItem = sentById[id];
    final untouched =
        sentItem != null &&
        visitRecommendationContentKey(sentItem) ==
            visitRecommendationContentKey(item);
    final remote = returnedById[id];
    if (!untouched) {
      result.add(item);
    } else if (remote != null) {
      result.add(_cloneItems([remote]).single);
    }
  }
  for (final remote in _cloneItems(returned)) {
    final id = _itemId(remote);
    if (localIds.contains(id) || sentById.containsKey(id)) continue;
    // Deleted by hand since: bringing it back would silently undo the
    // deletion and cancel its publication.
    if (removedIds.contains(id)) continue;
    result.add(remote);
  }
  return result;
}

/// Remembers, per dossier, the last list the server merged, until the open
/// screen has reloaded it.
///
/// A screen keeps its own copy of the list in memory. After a merge that
/// copy is stale: saving it as it is would put back the text another device
/// corrected, or drop what another device added. Until the screen reloads,
/// every save is first rebased on the merged answer ([rebase]); [changes]
/// tells the screen to reload, and the screen calls [clear] once it shows
/// the merged list.
class VisitRecommendationsMergeTracker {
  VisitRecommendationsMergeTracker._();

  static final VisitRecommendationsMergeTracker instance =
      VisitRecommendationsMergeTracker._();

  final _pending =
      <
        String,
        ({List<Map<String, dynamic>> sent, List<Map<String, dynamic>> returned})
      >{};
  final _changes = StreamController<String>.broadcast();

  /// Emits the local dossier id whose stored list just changed from the
  /// server: a merged publication answer, or a refreshed remote list.
  Stream<String> get changes => _changes.stream;

  void record({
    required String dossierId,
    required List<Map<String, dynamic>> sent,
    required List<Map<String, dynamic>> returned,
  }) {
    _pending[dossierId] = (
      sent: _cloneItems(sent),
      returned: _cloneItems(returned),
    );
    _changes.add(dossierId);
  }

  /// The list stored on this device was just replaced by the server's: an
  /// open screen must reload it before its next save.
  void notifyRemoteList(String dossierId) => _changes.add(dossierId);

  /// [items] as they must be saved: unchanged when no merge is pending.
  List<Map<String, dynamic>> rebase(
    String dossierId,
    List<Map<String, dynamic>> items, {
    Set<String> removedIds = const <String>{},
  }) {
    final pending = _pending[dossierId];
    if (pending == null) return items;
    return applyMergedVisitRecommendations(
      sent: pending.sent,
      returned: pending.returned,
      local: items,
      removedIds: removedIds,
    );
  }

  /// Whether a merged answer is still waiting for the screen to reload.
  bool hasPending(String dossierId) => _pending.containsKey(dossierId);

  void clear(String dossierId) => _pending.remove(dossierId);

  /// Test hook.
  void reset() => _pending.clear();
}

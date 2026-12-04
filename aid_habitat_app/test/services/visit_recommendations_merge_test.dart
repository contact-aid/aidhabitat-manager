import 'package:aid_habitat_app/services/visit_recommendations_publication.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> item(
  String id,
  String note, {
  String wikiItemId = 'wiki',
  String updatedAt = '2026-12-03T09:00:00.000Z',
}) => {
  'id': id,
  'wikiItemId': wikiItemId,
  'customTitle': 'Titre $id',
  'note': note,
  'updatedAt': updatedAt,
};

Map<String, String> notes(List<Map<String, dynamic>> items) => {
  for (final entry in items) entry['id'] as String: entry['note'] as String,
};

void main() {
  test('a publication declares that this build applies a merged answer', () {
    final plan = planVisitRecommendationsPublication(
      items: [item('a', 'a')],
      hadPublishedItems: false,
      hasPendingPublication: false,
      remoteSnapshotExists: false,
      writeId: '00000000-0000-4000-8000-000000000001',
    );
    expect(plan.envelope!['merge'], isTrue);
  });

  test('a publication sends edit times as absolute UTC instants', () {
    final local = DateTime(2026, 12, 4, 12, 20, 40);
    final plan = planVisitRecommendationsPublication(
      items: [
        {
          'id': 'rec_1',
          'wikiItemId': 'wiki-1',
          'note': 'n',
          'createdAt': local.toIso8601String(),
          'updatedAt': local.toIso8601String(),
        },
        {
          'id': 'rec_2',
          'wikiItemId': 'wiki-2',
          'note': 'n',
          'updatedAt': '2026-12-04T11:21:10.342Z',
        },
      ],
      hadPublishedItems: false,
      hasPendingPublication: false,
      remoteSnapshotExists: false,
      writeId: '11111111-1111-4111-8111-111111111111',
    );
    final items = (plan.envelope!['items'] as List).cast<Map<String, dynamic>>();
    expect(items[0]['updatedAt'], local.toUtc().toIso8601String());
    expect(items[0]['createdAt'], local.toUtc().toIso8601String());
    expect(items[0]['updatedAt'], endsWith('Z'));
    expect(items[1]['updatedAt'], '2026-12-04T11:21:10.342Z');
    // The local list keeps what the screen wrote.
    expect(plan.localItems[0]['updatedAt'], local.toIso8601String());
  });

  test('a publication lists only hand-made deletions, never absent items', () {
    Map<String, dynamic> plan(Set<String> removed) =>
        planVisitRecommendationsPublication(
          items: [item('a', 'a')],
          hadPublishedItems: true,
          hasPendingPublication: false,
          remoteSnapshotExists: false,
          writeId: '00000000-0000-4000-8000-000000000002',
          removedIds: removed,
        ).envelope!;
    expect(plan(const {})['removedIds'], isEmpty);
    // A deleted id that is back in the list is not a deletion any more.
    expect(plan({'c', ' b ', 'a', ''})['removedIds'], ['b', 'c']);
  });

  test('a rebase never brings back a recommendation deleted by hand', () {
    final tracker = VisitRecommendationsMergeTracker.instance..reset();
    tracker.record(
      dossierId: 'd',
      sent: [item('a', 'a')],
      returned: [item('a', 'a'), item('b', 'du serveur')],
    );
    expect(tracker.hasPending('d'), isTrue);
    // The stale screen deletes b, which the server had added.
    expect(
      tracker.rebase('d', [item('a', 'a')], removedIds: {'b'}).map((i) => i['id']),
      ['a'],
    );
    expect(tracker.rebase('d', [item('a', 'a')]).map((i) => i['id']), ['a', 'b']);
    tracker.clear('d');
    expect(tracker.hasPending('d'), isFalse);
  });

  group('applyMergedVisitRecommendations', () {
    test('takes the web correction and the web addition', () {
      final sent = [item('a', 'a'), item('b', 'ajoutee hors ligne')];
      final merged = applyMergedVisitRecommendations(
        sent: sent,
        returned: [
          item('a', 'corrigee sur le web'),
          item('b', 'ajoutee hors ligne'),
          item('w', 'ajoutee sur le web'),
        ],
        local: sent,
      );
      expect(notes(merged), {
        'a': 'corrigee sur le web',
        'b': 'ajoutee hors ligne',
        'w': 'ajoutee sur le web',
      });
    });

    test('drops a recommendation the server removed and nobody touched', () {
      final sent = [item('a', 'a'), item('b', 'b')];
      final merged = applyMergedVisitRecommendations(
        sent: sent,
        returned: [item('a', 'a')],
        local: sent,
      );
      expect(notes(merged), {'a': 'a'});
    });

    test('keeps what was typed while the request was in flight', () {
      final sent = [item('a', 'a'), item('b', 'b'), item('c', 'c')];
      final merged = applyMergedVisitRecommendations(
        sent: sent,
        returned: [
          item('a', 'web a'),
          item('b', 'web b'),
          item('c', 'c'),
          item('w', 'web'),
        ],
        // Meanwhile: a retyped, c removed, n added locally.
        local: [item('a', 'retapee'), item('b', 'b'), item('n', 'nouvelle')],
      );
      expect(notes(merged), {
        'a': 'retapee',
        'b': 'web b',
        'n': 'nouvelle',
        'w': 'web',
      });
    });

    test('never loses a local draft', () {
      final draft = item('d', 'brouillon', wikiItemId: '');
      final pendingWiki = item('p', 'fiche locale', wikiItemId: 'local_draft_1');
      final merged = applyMergedVisitRecommendations(
        sent: [item('a', 'a')],
        returned: [item('a', 'web')],
        local: [draft, item('a', 'a'), pendingWiki],
      );
      expect(merged.map((entry) => entry['id']), ['d', 'a', 'p']);
      expect(notes(merged)['a'], 'web');
    });

    test('refuses a server answer that contains a draft', () {
      expect(
        () => applyMergedVisitRecommendations(
          sent: const [],
          returned: [item('x', 'x', wikiItemId: '')],
          local: const [],
        ),
        throwsFormatException,
      );
    });
  });

  group('VisitRecommendationsMergeTracker', () {
    final tracker = VisitRecommendationsMergeTracker.instance;
    tearDown(tracker.reset);

    test('leaves a save untouched when no merge is pending', () {
      final items = [item('a', 'a')];
      expect(tracker.rebase('dossier-1', items), same(items));
    });

    test('rebases every save of a stale screen until it has reloaded', () async {
      final announced = tracker.changes.first;
      tracker.record(
        dossierId: 'dossier-1',
        sent: [item('a', 'a')],
        returned: [item('a', 'web'), item('w', 'ajout web')],
      );
      expect(await announced, 'dossier-1');

      final stale = [item('a', 'a')];
      expect(notes(tracker.rebase('dossier-1', stale)), {
        'a': 'web',
        'w': 'ajout web',
      });
      // Another dossier is never affected.
      expect(tracker.rebase('dossier-2', stale), same(stale));

      // Once the screen shows the merged list, removing the web addition
      // is a real removal again.
      tracker.clear('dossier-1');
      final reloaded = [item('a', 'web')];
      expect(tracker.rebase('dossier-1', reloaded), same(reloaded));
    });
  });
}

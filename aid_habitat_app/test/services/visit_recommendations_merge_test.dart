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
}

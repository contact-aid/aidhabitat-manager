// Une fiche de bibliothèque créée hors ligne porte un identifiant provisoire.
// Après sa confirmation, l'écran Préconisations doit reprendre l'identifiant
// définitif sans perdre le texte en cours de saisie.
import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/screens/visit_report/recommendations_tab.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:aid_habitat_app/services/wiki_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Dossier extends Fake implements Dossier {
  @override
  String get id => 'synthetic-dossier';
}

const _draftId = 'local_draft_synthetic';

VisitRecommendationItem _item(int i, {String? wikiItemId}) =>
    VisitRecommendationItem(
      id: 'rec_$i',
      wikiItemId: wikiItemId ?? 'wiki-$i',
      wikiTitle: 'Fiche $i',
      note: 'Mesures $i',
    );

/// Imite la base locale : la fiche provisoire a été confirmée, donc chaque
/// enregistrement remplace son identifiant par l'identifiant définitif.
class _Repository extends Fake implements DossierRepository {
  List<VisitRecommendationItem> stored = [
    ...List.generate(8, _item),
    _item(8, wikiItemId: _draftId),
  ];
  final List<List<VisitRecommendationItem>> saves = [];
  bool confirmed = false;

  @override
  Future<List<VisitRecommendationItem>> fetchVisitRecommendations(
    String id,
  ) async => List.of(stored);

  @override
  Future<void> saveVisitRecommendations(
    String id,
    List<VisitRecommendationItem> value, {
    bool forceSync = false,
    Set<String> removedIds = const <String>{},
  }) async {
    saves.add(List.of(value));
    stored = value
        .map(
          (item) => confirmed && item.wikiItemId == _draftId
              ? item.copyWith(wikiItemId: 'wiki-final')
              : item,
        )
        .toList();
  }
}

class _WikiRepository extends Fake implements WikiRepository {
  @override
  Future<List<WikiItem>> fetchAllItems() async => const [];
}

Finder get _descriptions => find.byWidgetPredicate(
  (w) => w is TextField && w.maxLines == null && w.minLines == 2,
);

void main() {
  testWidgets(
    'après confirmation de la fiche, l’écran reprend l’identifiant définitif et garde la saisie',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1600, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _Repository();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecommendationsTab(
              dossier: _Dossier(),
              repository: repository,
              wikiRepository: _WikiRepository(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Le serveur confirme la fiche pendant que l'écran est ouvert.
      repository.confirmed = true;

      await tester.enterText(_descriptions.at(7), 'Hauteur 85 cm');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(repository.saves, hasLength(1));
      expect(repository.saves.single[8].wikiItemId, _draftId);

      // L'enregistrement suivant part de l'identifiant définitif.
      await tester.enterText(_descriptions.at(8), 'Texte de la 9e');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(repository.saves, hasLength(2));
      expect(repository.saves.last[8].wikiItemId, 'wiki-final');
      expect(repository.saves.last[8].note, 'Texte de la 9e');
      expect(repository.saves.last[7].note, 'Hauteur 85 cm');
    },
  );
}

// Signalement du build 117 : cas « tout saisi dans le même onglet web », côté
// écran Préconisations. Pistes 1 et 3 : ces tests passent (pistes écartées).
import 'dart:async';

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

VisitRecommendationItem _item(int i) => VisitRecommendationItem(
  id: 'rec_$i',
  wikiItemId: 'wiki-$i',
  wikiTitle: 'Fiche $i',
  note: 'Mesures $i',
);

/// Base locale simulée : chaque enregistrement peut être retenu pour imiter
/// une écriture lente du navigateur.
class _Repository extends Fake implements DossierRepository {
  List<VisitRecommendationItem> stored = List.generate(9, _item);
  final List<List<VisitRecommendationItem>> saves = [];
  int reads = 0;
  Completer<void>? gate;

  @override
  Future<List<VisitRecommendationItem>> fetchVisitRecommendations(
    String id,
  ) async {
    reads += 1;
    return List.of(stored);
  }

  @override
  Future<void> saveVisitRecommendations(
    String id,
    List<VisitRecommendationItem> value, {
    bool forceSync = false,
    Set<String> removedIds = const <String>{},
  }) async {
    final snapshot = List.of(value);
    saves.add(snapshot);
    await gate?.future;
    stored = snapshot;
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
    'piste 3 — saisies rapprochées pendant un enregistrement lent : la dernière saisie est celle qui reste',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1600, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _Repository();
      final controller = RecommendationsTabController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecommendationsTab(
              dossier: _Dossier(),
              repository: repository,
              wikiRepository: _WikiRepository(),
              controller: controller,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1re saisie : son enregistrement démarre et reste bloqué.
      repository.gate = Completer<void>();
      await tester.enterText(_descriptions.at(7), 'Hauteur 80 cm');
      await tester.pump(const Duration(milliseconds: 500));
      expect(repository.saves, hasLength(1));

      // 2e et 3e saisies pendant que la 1re s'écrit encore.
      await tester.enterText(_descriptions.at(7), 'Hauteur 85 cm');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(_descriptions.at(8), 'Texte de la 9e');
      await tester.pump(const Duration(milliseconds: 500));

      // « Générer » force l'enregistrement pendant que le 1er est en cours.
      final flushed = controller.flushPendingSave();
      repository.gate!.complete();
      repository.gate = null;
      await flushed;
      await tester.pumpAndSettle();

      expect(repository.stored, hasLength(9));
      expect(repository.stored[7].note, 'Hauteur 85 cm');
      expect(repository.stored[8].note, 'Texte de la 9e');
      // Les enregistrements se suivent, jamais deux à la fois, et le dernier
      // écrit porte la dernière saisie.
      expect(repository.saves.last[7].note, 'Hauteur 85 cm');
      expect(repository.saves.last[8].note, 'Texte de la 9e');
    },
  );

  testWidgets(
    'piste 1 — passer sur un autre onglet du relevé puis revenir : l’écran n’est pas relu et garde la saisie',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1600, 2600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _Repository();
      final controller = RecommendationsTabController();
      await tester.pumpWidget(
        MaterialApp(
          home: DefaultTabController(
            length: 2,
            child: Scaffold(
              appBar: AppBar(
                bottom: const TabBar(
                  tabs: [
                    Tab(text: 'Préconisations'),
                    Tab(text: 'Autre'),
                  ],
                ),
              ),
              body: TabBarView(
                children: [
                  RecommendationsTab(
                    dossier: _Dossier(),
                    repository: repository,
                    wikiRepository: _WikiRepository(),
                    controller: controller,
                  ),
                  const Center(child: Text('Autre onglet')),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(repository.reads, 1);

      await tester.enterText(_descriptions.at(7), 'Hauteur 85 cm');
      // Changement d'onglet immédiat, avant le délai d'enregistrement.
      await tester.tap(find.text('Autre'));
      await tester.pumpAndSettle();
      expect(find.text('Autre onglet'), findsOneWidget);
      await tester.tap(find.text('Préconisations'));
      await tester.pumpAndSettle();

      expect(repository.reads, 1, reason: 'aucune relecture de la base');
      expect(find.text('Hauteur 85 cm'), findsOneWidget);
      await controller.flushPendingSave();
      expect(repository.stored, hasLength(9));
      expect(repository.stored[7].note, 'Hauteur 85 cm');
    },
  );

  testWidgets(
    'piste 1 — quitter le dossier en pleine saisie : la saisie en attente est enregistrée à la fermeture',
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
      await tester.enterText(_descriptions.at(7), 'Hauteur 85 cm');
      // Fermeture de l'écran avant le délai d'enregistrement.
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pumpAndSettle();
      expect(repository.stored[7].note, 'Hauteur 85 cm');
      expect(repository.stored, hasLength(9));
    },
  );
}

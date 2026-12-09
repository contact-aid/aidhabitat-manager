import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/screens/visit_report/recommendations_tab.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Dossier extends Fake implements Dossier {
  @override
  String get id => 'synthetic-dossier';
}

class _Repository extends Fake implements DossierRepository {
  _Repository({this.items});

  final List<VisitRecommendationItem>? items;
  int saveCalls = 0;
  List<String> savedOrder = [];

  @override
  Future<List<VisitRecommendationItem>> fetchVisitRecommendations(
    String id,
  ) async =>
      items ??
      [
        const VisitRecommendationItem(
          id: 'one',
          wikiTitle: 'Synthetic',
          note: 'First line\nSecond line\nThird line\nFourth line',
        ),
      ];

  @override
  Future<void> saveVisitRecommendations(
    String id,
    List<VisitRecommendationItem> items, {
    bool forceSync = false,
    Set<String> removedIds = const <String>{},
  }) async {
    saveCalls += 1;
    savedOrder = items.map((item) => item.id).toList();
  }
}

void main() {
  testWidgets('opening and hydrating recommendations never saves', (
    tester,
  ) async {
    final repository = _Repository(
      items: const [
        VisitRecommendationItem(id: 'historical-empty-draft'),
        VisitRecommendationItem(id: 'visible', wikiTitle: 'Existing item'),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecommendationsTab(dossier: _Dossier(), repository: repository),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Existing item'), findsOneWidget);
    expect(repository.saveCalls, 0);
  });

  testWidgets(
    'description grows with text and drag is confined to the image and tab',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final visible = ValueNotifier(true);
      addTearDown(visible.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (context, show, child) => show
                  ? RecommendationsTab(
                      dossier: _Dossier(),
                      repository: _Repository(),
                    )
                  : const Text('Other tab'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final description = find.byWidgetPredicate(
        (w) => w is TextField && w.maxLines == null && w.minLines == 2,
      );
      expect(description, findsOneWidget);
      expect(
        find.ancestor(
          of: description,
          matching: find.byType(LongPressDraggable<String>),
        ),
        findsNothing,
      );
      final height = tester.getSize(description).height;
      await tester.enterText(
        description,
        List.filled(12, 'More text').join('\n'),
      );
      await tester.pump();
      expect(tester.getSize(description).height, greaterThan(height));
      final image = find.byType(LongPressDraggable<String>);
      expect(image, findsOneWidget);
      final gesture = await tester.startGesture(tester.getCenter(image));
      await tester.pump(const Duration(milliseconds: 600));
      await gesture.moveBy(const Offset(30, 30));
      await tester.pump();
      expect(find.byType(TextField), findsNWidgets(4));
      expect(find.byType(LongPressDraggable<String>), findsOneWidget);
      visible.value = false;
      await tester.pump();
      expect(find.text('Other tab'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'more than eight cards keep the add button and fit the tallest description',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repository = _Repository(
        items: List.generate(
          12,
          (index) => VisitRecommendationItem(
            id: 'item-$index',
            wikiTitle: 'Item $index',
            note: index == 0
                ? List.filled(20, 'Description longue').join('\n')
                : 'Description courte',
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecommendationsTab(
              dossier: _Dossier(),
              repository: repository,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Ajouter une\npréconisation'), findsOneWidget);
      final cards = find.byType(DragTarget<String>);
      expect(cards, findsNWidgets(12));
      expect(
        tester.getSize(cards.at(0)).height,
        tester.getSize(cards.at(1)).height,
      );
      expect(
        tester.getRect(cards.at(3)).top,
        greaterThan(tester.getRect(cards.at(0)).bottom),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('desktop mouse drag reorders across the full target card', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repository = _Repository(
      items: const [
        VisitRecommendationItem(id: 'one', wikiTitle: 'First item'),
        VisitRecommendationItem(id: 'two', wikiTitle: 'Second item'),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecommendationsTab(
            dossier: _Dossier(),
            repository: repository,
            immediateReorder: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final handles = find.byType(Draggable<String>);
    expect(handles, findsNWidgets(2));
    final first = tester.getCenter(handles.at(0));
    final target = find.ancestor(
      of: handles.at(1),
      matching: find.byType(DragTarget<String>),
    );
    final second = tester.getRect(target).bottomRight - const Offset(20, 20);
    final gesture = await tester.startGesture(first);
    await gesture.moveTo(second);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(2, 2));
    await tester.pump();
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(repository.savedOrder, ['two', 'one']);
  });
}

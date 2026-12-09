import 'dart:async';

import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/screens/visit_report/recommendations_tab.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:aid_habitat_app/services/visit_recommendations_publication.dart';
import 'package:aid_habitat_app/services/wiki_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Dossier extends Fake implements Dossier {
  @override
  String get id => 'synthetic-dossier';
}

class _Repository extends Fake implements DossierRepository {
  List<VisitRecommendationItem> items = List.generate(
    3,
    (i) => VisitRecommendationItem(
      id: 'original-$i',
      wikiItemId: 'wiki-$i',
      wikiTitle: 'Original $i',
      note: 'Original description $i',
    ),
  );
  Future<List<VisitRecommendationItem>>? nextRead;
  Completer<void>? saveGate;
  int readCalls = 0;
  bool failSave = false;
  int forcedSaves = 0;

  @override
  Future<List<VisitRecommendationItem>> fetchVisitRecommendations(String id) {
    readCalls++;
    final read = nextRead;
    nextRead = null;
    return read ?? Future.value(List.of(items));
  }

  @override
  Future<void> saveVisitRecommendations(
    String id,
    List<VisitRecommendationItem> value, {
    bool forceSync = false,
    Set<String> removedIds = const <String>{},
  }) async {
    if (forceSync) forcedSaves++;
    if (failSave) throw StateError("Synthetic save failure");
    final copy = List<VisitRecommendationItem>.of(value);
    if (saveGate != null) await saveGate!.future;
    items = copy;
  }
}

const _pendingImage =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1kAAAAASUVORK5CYII=';

class _WikiRepository extends Fake implements WikiRepository {
  _WikiRepository({this.pending = false});
  final bool pending;
  @override
  Future<List<WikiItem>> fetchAllItems() async => List.generate(
    4,
    (i) => WikiItem(
      id: pending ? 'local_draft_$i' : 'added-$i',
      title: 'Addition $i',
      description: 'Description $i',
      imageUrl: '',
      pendingImageDataUrl: pending ? _pendingImage : '',
      category: '',
      tags: const [],
      createdAt: '',
      updatedAt: '',
    ),
  );
}

void main() {
  testWidgets('a pending library photo is visible and copied into the report', (
    tester,
  ) async {
    final repository = _Repository()..items = [];
    final controller = RecommendationsTabController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecommendationsTab(
            dossier: _Dossier(),
            repository: repository,
            wikiRepository: _WikiRepository(pending: true),
            controller: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ajouter une\npréconisation'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsWidgets);
    await tester.tap(find.text('Addition 0'));
    await tester.pumpAndSettle();
    await controller.flushPendingSave();
    expect(repository.items.single.wikiItemId, 'local_draft_0');
    expect(repository.items.single.wikiImageUrl, _pendingImage);
    expect(find.byType(Image), findsWidgets);
  });

  testWidgets('a delayed refresh cannot remove four additions already saved', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1600, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repository = _Repository();
    final wiki = _WikiRepository();
    final refresh = ValueNotifier(0);
    addTearDown(refresh.dispose);
    final controller = RecommendationsTabController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: refresh,
            builder: (_, token, _) => RecommendationsTab(
              dossier: _Dossier(),
              repository: repository,
              wikiRepository: wiki,
              controller: controller,
              externalRefreshToken: token,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final oldItems = List<VisitRecommendationItem>.of(repository.items);
    final delayedRead = Completer<List<VisitRecommendationItem>>();
    repository.nextRead = delayedRead.future;
    refresh.value++;
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.ensureVisible(find.text('Ajouter une\npréconisation'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Ajouter une\npréconisation'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Addition $i').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Addition $i').last);
      await tester.pumpAndSettle();
    }
    await controller.flushPendingSave();
    expect(repository.items, hasLength(7));
    delayedRead.complete(oldItems);
    await tester.pumpAndSettle();
    final visibleCount = find.byType(DragTarget<String>).evaluate().length;
    // Leave for the library during the debounce window, then reopen the report.
    final description = find.byWidgetPredicate(
      (w) => w is TextField && w.maxLines == null && w.minLines == 2,
    );
    await tester.enterText(description.first, 'Edited after refresh');
    await tester.pumpWidget(const MaterialApp(home: Text('Library')));
    await tester.pumpAndSettle();
    expect(repository.items, hasLength(7));
    expect(visibleCount, 7);
    expect(repository.items.first.note, 'Edited after refresh');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RecommendationsTab(
            dossier: _Dossier(),
            repository: repository,
            wikiRepository: wiki,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DragTarget<String>), findsNWidgets(7));
    expect(find.text('Edited after refresh'), findsOneWidget);
  });

  testWidgets('the screen reloads as soon as the server list is stored, so the '
      'next edit cannot re-save the older text', (tester) async {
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
    expect(find.text('Original description 0'), findsOneWidget);

    // The dossier refresh stores the list corrected elsewhere. No
    // all-dossiers reload follows (it is slow, or it failed).
    repository.items = [
      repository.items[0].copyWith(note: 'Corrected on the server'),
      ...repository.items.skip(1),
    ];
    VisitRecommendationsMergeTracker.instance.notifyRemoteList(
      'synthetic-dossier',
    );
    await tester.pumpAndSettle();
    expect(find.text('Corrected on the server'), findsOneWidget);
    expect(find.text('Original description 0'), findsNothing);

    // The ergo then edits another card: the correction stays in the save.
    final description = find.byWidgetPredicate(
      (w) => w is TextField && w.maxLines == null && w.minLines == 2,
    );
    await tester.enterText(description.at(1), 'Edited second card');
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(repository.items[0].note, 'Corrected on the server');
    expect(repository.items[1].note, 'Edited second card');
  });

  testWidgets('refresh waits for a pending description save', (tester) async {
    final repository = _Repository();
    final refresh = ValueNotifier(0);
    addTearDown(refresh.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: refresh,
            builder: (_, token, _) => RecommendationsTab(
              dossier: _Dossier(),
              repository: repository,
              wikiRepository: _WikiRepository(),
              externalRefreshToken: token,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    repository.saveGate = Completer<void>();
    final description = find.byWidgetPredicate(
      (w) => w is TextField && w.maxLines == null && w.minLines == 2,
    );
    await tester.enterText(description.first, 'Personalized seat description');
    refresh.value++;
    await tester.pump();
    final readsWhileSavePending = repository.readCalls;
    repository.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(readsWhileSavePending, 1);
    expect(repository.items.first.note, 'Personalized seat description');
    expect(find.text('Personalized seat description'), findsOneWidget);
  });

  testWidgets('generation flush waits for edits made during an older save', (
    tester,
  ) async {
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
    final descriptions = find.byWidgetPredicate(
      (w) => w is TextField && w.maxLines == null && w.minLines == 2,
    );
    repository.saveGate = Completer<void>();
    await tester.enterText(descriptions.first, 'First edit');
    var firstFlushDone = false;
    final firstFlush = controller.flushPendingSave().then(
      (_) => firstFlushDone = true,
    );
    await tester.pump();
    await tester.enterText(descriptions.first, 'Final edit before generation');
    var reportReady = false;
    final reportFlush = controller.flushPendingSave().then(
      (_) => reportReady = true,
    );
    await tester.pump();
    expect(reportReady, isFalse);
    expect(firstFlushDone, isFalse);
    repository.saveGate!.complete();
    await tester.pumpAndSettle();
    await firstFlush;
    await reportFlush;
    expect(reportReady, isTrue);
    expect(repository.items, hasLength(3));
    expect(repository.items.first.note, 'Final edit before generation');
    expect(repository.forcedSaves, 0);
  });

  testWidgets('failed generation flush keeps edits for a successful retry', (
    tester,
  ) async {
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
    final descriptions = find.byWidgetPredicate(
      (w) => w is TextField && w.maxLines == null && w.minLines == 2,
    );
    await tester.enterText(descriptions.first, 'Keep this correction');
    repository.failSave = true;
    await expectLater(controller.flushPendingSave(), throwsStateError);
    expect(repository.items.first.note, 'Original description 0');
    expect(find.text('Keep this correction'), findsOneWidget);
    repository.failSave = false;
    await controller.flushPendingSave();
    expect(repository.items.first.note, 'Keep this correction');
    expect(repository.items, hasLength(3));
  });
}

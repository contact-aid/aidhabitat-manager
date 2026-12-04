// Fiche de bibliothèque créée hors ligne (`local_draft_*`) puis confirmée par
// le serveur pendant qu'un écran garde encore l'identifiant provisoire.
// Chaque enregistrement doit repartir de l'identifiant définitif, pour que la
// préconisation reste dans la liste envoyée et donc dans le rapport.
import 'dart:convert';

import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:aid_habitat_app/services/local_database.dart';
import 'package:aid_habitat_app/services/offline_vault.dart';
import 'package:aid_habitat_app/services/visit_recommendations_wiki_remap.dart';
import 'package:aid_habitat_app/services/wiki_repository.dart';
import 'package:aid_habitat_app/services/wiki_sync_commit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _dossier = 'dossier-1';
const _r1 = '00000000-0000-4000-8000-000000000001';

VisitRecommendationItem _item(int i, {String? note, String? wikiItemId}) =>
    VisitRecommendationItem(
      id: 'rec_$i',
      wikiItemId: wikiItemId ?? 'wiki-$i',
      wikiTitle: 'Fiche $i',
      note: note ?? 'Mesures $i',
      createdAt: '2026-12-04T11:30:00.000',
      updatedAt: '2026-12-04T11:30:00.000',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late LocalDatabase localDatabase;
  late DossierRepository repository;
  late WikiRepository wiki;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    localDatabase = LocalDatabase.forTesting(db);
    await localDatabase.createSchemaForTesting();
    repository = DossierRepository(database: localDatabase);
    wiki = WikiRepository(database: localDatabase);
    await repository.mergeRemoteVisitRecommendationsPayload(
      _dossier,
      List.generate(8, (i) => _item(i).toJson()),
      remoteRevision: _r1,
      remoteSnapshotExists: true,
    );
  });

  tearDown(() async {
    await db.close();
  });

  Future<WikiItem> createDraft() => wiki.createLocalDraft(
    title: 'Barre de relèvement',
    description: 'Pose à 85 cm',
    category: 'Sanitaires',
    tags: const ['Sanitaires'],
  );

  /// Réponse du serveur à la création de la fiche, comme en production.
  Future<void> acknowledge(WikiItem draft, String finalId) async {
    await db.update('sync_operations', {
      'status': 'running',
    }, where: "entity_type = 'wiki_item'");
    final op = (await db.query(
      'sync_operations',
      where: "entity_type = 'wiki_item'",
    )).single;
    final committed = await commitWikiSyncResponse(
      database: db,
      operation: SyncOperation(
        id: op['id'] as String,
        entityType: 'wiki_item',
        entityLocalId: draft.id,
        operationType: 'create',
        payloadJson: await OfflineVault.instance.openString(
          op['payload_json'] as String,
        ),
        status: SyncOperationStatus.running,
        attemptCount: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
      saved: WikiItem(
        id: finalId,
        title: draft.title,
        description: draft.description,
        imageUrl: '',
        tags: draft.tags,
        category: draft.category,
        createdAt: draft.createdAt,
        updatedAt: draft.updatedAt,
      ),
      remapReferences: remapVisitRecommendationReferencesInTransaction,
    );
    expect(committed, isTrue);
  }

  Future<List<Map<String, dynamic>>> lastSentItems() async {
    final ops = await db.query(
      'sync_operations',
      where: "entity_type = 'visit_recommendations' AND status = 'pending'",
      orderBy: 'updated_at ASC, id ASC',
    );
    final payload =
        jsonDecode(
              await OfflineVault.instance.openString(
                ops.last['payload_json'] as String,
              ),
            )
            as Map<String, dynamic>;
    return ((payload['envelope'] as Map)['items'] as List)
        .cast<Map<String, dynamic>>();
  }

  test('la confirmation de la fiche laisse une trace durable', () async {
    final draft = await createDraft();
    await acknowledge(draft, 'wiki-final');
    expect(await resolveWikiDraftAliases(db, [draft.id, 'wiki-3']), {
      draft.id: 'wiki-final',
    });
  });

  test(
    'carte ajoutée à l’écran mais confirmée avant son premier enregistrement : elle part avec l’identifiant définitif',
    () async {
      final draft = await createDraft();
      // La fiche est confirmée pendant les 400 ms d'attente de l'écran :
      // la base n'a encore jamais vu la 9e carte.
      await acknowledge(draft, 'wiki-final');
      await repository.saveVisitRecommendations(_dossier, [
        ...List.generate(8, _item),
        _item(8, wikiItemId: draft.id),
      ]);

      final local = await repository.fetchVisitRecommendations(_dossier);
      expect(local, hasLength(9));
      expect(local.last.wikiItemId, 'wiki-final');
      final sent = await lastSentItems();
      expect(sent, hasLength(9));
      expect(sent.last['wikiItemId'], 'wiki-final');
    },
  );

  test(
    'sans trace (confirmation faite par une ancienne version), la liste enregistrée sert de référence',
    () async {
      final draft = await createDraft();
      final screen = [
        ...List.generate(8, _item),
        _item(8, wikiItemId: draft.id),
      ];
      await repository.saveVisitRecommendations(_dossier, screen);
      await acknowledge(draft, 'wiki-final');
      await db.delete(
        'kv_store',
        where: 'key = ?',
        whereArgs: ['$wikiDraftAliasKeyPrefix${draft.id}'],
      );

      await repository.saveVisitRecommendations(_dossier, [
        ...screen.take(7),
        screen[7].copyWith(note: 'Mesures 7 corrigées'),
        screen[8],
      ]);

      final sent = await lastSentItems();
      expect(sent, hasLength(9));
      expect(sent.last['wikiItemId'], 'wiki-final');
      expect(sent[7]['note'], 'Mesures 7 corrigées');
    },
  );

  test(
    'une fiche encore provisoire reste locale et n’est pas envoyée',
    () async {
      final draft = await createDraft();
      await repository.saveVisitRecommendations(_dossier, [
        ...List.generate(8, _item),
        _item(8, wikiItemId: draft.id),
      ]);
      final local = await repository.fetchVisitRecommendations(_dossier);
      expect(local.last.wikiItemId, draft.id);
      expect(await lastSentItems(), hasLength(8));
    },
  );

  test('deux cibles possibles : rien n’est deviné', () async {
    const dangling = 'local_draft_disparu';
    final result = await canonicalizeWikiDraftReferences(
      db,
      items: [
        {'id': 'rec_a', 'wikiItemId': dangling},
        {'id': 'rec_b', 'wikiItemId': dangling},
      ],
      storedItems: [
        {'id': 'rec_a', 'wikiItemId': 'wiki-a'},
        {'id': 'rec_b', 'wikiItemId': 'wiki-b'},
      ],
    );
    expect(result.map((item) => item['wikiItemId']), [dangling, dangling]);
  });
}

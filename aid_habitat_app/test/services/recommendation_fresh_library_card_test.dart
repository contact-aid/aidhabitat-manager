// A recommendation that uses a library card created seconds earlier must stay
// in the published list after the server confirms the card, even when the
// open screen still holds the provisional card id (LEDEVIN, 2026-12-04).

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
const _r2 = '00000000-0000-4000-8000-000000000002';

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

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    localDatabase = LocalDatabase.forTesting(db);
    await localDatabase.createSchemaForTesting();
    repository = DossierRepository(database: localDatabase);
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> seedSynced(int count) =>
      repository.mergeRemoteVisitRecommendationsPayload(
        _dossier,
        List.generate(count, (i) => _item(i).toJson()),
        remoteRevision: _r1,
        remoteSnapshotExists: true,
      );

  Future<List<Map<String, Object?>>> recommendationOps() => db.query(
    'sync_operations',
    where: "entity_type = 'visit_recommendations'",
    orderBy: 'created_at ASC, id ASC',
  );

  Future<Map<String, dynamic>> envelopeOf(Map<String, Object?> op) async {
    final payload =
        jsonDecode(
              await OfflineVault.instance.openString(
                op['payload_json'] as String,
              ),
            )
            as Map<String, dynamic>;
    return (payload['envelope'] as Map).cast<String, dynamic>();
  }

  Future<void> markAllRecommendationOpsSent() async {
    await db.update('sync_operations', {
      'status': 'completed',
      // Envoi confirmé il y a 45 s : la garde des 30 s est passée.
      'updated_at': DateTime.now()
          .subtract(const Duration(seconds: 45))
          .toIso8601String(),
    }, where: "entity_type = 'visit_recommendations'");
    await db.update('visit_recommendations', {
      'remote_revision': _r2,
      'remote_snapshot_exists': 1,
      'sync_state': 'synced',
    });
  }

  group('Fiche de bibliothèque tout juste créée (même onglet web)', () {
    test(
      'retoucher une autre carte après la confirmation de la fiche ne doit pas retirer la 9e préconisation de l’envoi',
      () async {
        await seedSynced(8);

        // 1. L'ergo crée une fiche dans la Bibliothèque : elle porte un
        //    identifiant provisoire tant que le serveur n'a pas répondu.
        final wiki = WikiRepository(database: localDatabase);
        final draft = await wiki.createLocalDraft(
          title: 'Barre de relèvement',
          description: 'Pose à 85 cm',
          category: 'Sanitaires',
          tags: const ['Sanitaires'],
        );
        expect(draft.id, startsWith('local_draft_'));

        // 2. Elle revient au dossier avant la réponse du serveur et ajoute
        //    la 9e préconisation avec cette fiche. L'écran garde cette liste
        //    en mémoire.
        final screen = <VisitRecommendationItem>[
          ...await repository.fetchVisitRecommendations(_dossier),
          _item(8, wikiItemId: draft.id),
        ];
        await repository.saveVisitRecommendations(_dossier, screen);
        // Tant que la fiche est provisoire, la 9e n'est pas envoyée.
        expect(
          (await envelopeOf((await recommendationOps()).last))['items'],
          hasLength(8),
        );

        // 3. Le serveur confirme la fiche : l'app remplace l'identifiant
        //    provisoire dans la base locale et dans l'envoi en attente.
        await db.update('sync_operations', {
          'status': 'running',
        }, where: "entity_type = 'wiki_item'");
        final wikiOp = (await db.query(
          'sync_operations',
          where: "entity_type = 'wiki_item'",
        )).single;
        final committed = await commitWikiSyncResponse(
          database: db,
          operation: SyncOperation(
            id: wikiOp['id'] as String,
            entityType: 'wiki_item',
            entityLocalId: draft.id,
            operationType: 'create',
            payloadJson: await OfflineVault.instance.openString(
              wikiOp['payload_json'] as String,
            ),
            status: SyncOperationStatus.running,
            attemptCount: 0,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
          saved: WikiItem(
            id: 'wiki-final',
            title: draft.title,
            description: draft.description,
            imageUrl: '',
            tags: draft.tags,
            category: draft.category,
            createdAt: draft.createdAt,
            updatedAt: draft.updatedAt,
          ),
          remapReferences: (txn, oldId, newId) =>
              remapVisitRecommendationReferencesInTransaction(
                txn,
                oldId,
                newId,
              ),
        );
        expect(committed, isTrue);
        final afterAck = await repository.fetchVisitRecommendations(_dossier);
        expect(afterAck.last.wikiItemId, 'wiki-final');
        final pendingAfterAck = (await recommendationOps())
            .where((op) => op['status'] == 'pending')
            .toList();
        expect(pendingAfterAck, isNotEmpty);
        expect((await envelopeOf(pendingAfterAck.last))['items'], hasLength(9));
        // L'envoi part : le serveur a bien les 9.
        await markAllRecommendationOpsSent();

        // 4. L'écran, lui, n'a pas été relu : sa 9e carte porte toujours
        //    l'identifiant provisoire. L'ergo retouche la 8e carte.
        await repository.saveVisitRecommendations(_dossier, [
          ...screen.take(7),
          screen[7].copyWith(note: 'Mesures 7 corrigées : hauteur 85 cm'),
          screen[8],
        ]);

        final lastOp = (await recommendationOps()).lastWhere(
          (op) => op['status'] == 'pending',
        );
        final sent = ((await envelopeOf(lastOp))['items'] as List)
            .cast<Map<String, dynamic>>();
        final local = await repository.fetchVisitRecommendations(_dossier);
        expect(local, hasLength(9), reason: 'l’écran affiche bien 9 cartes');
        expect(
          sent,
          hasLength(9),
          reason:
              'la 9e préconisation est retirée de la liste envoyée au serveur '
              '(et donc du rapport) alors qu’elle reste affichée',
        );
        expect(
          local.last.wikiItemId,
          isNot(startsWith('local_draft_')),
          reason:
              'la 9e pointe de nouveau vers une fiche provisoire qui '
              'n’existe plus : elle ne sera plus jamais envoyée',
        );
      },
    );
  });
}

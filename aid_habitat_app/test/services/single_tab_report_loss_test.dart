// Signalement du build 117 : préconisation absente du rapport, tout ayant été
// saisi dans le même onglet web. Une piste par groupe. Les pistes écartées
// passent ; le test « fiche de bibliothèque tout juste créée » échouait sur la
// 117 (8 préconisations envoyées au lieu de 9) et passe depuis la correction
// (identifiant définitif retrouvé à l'enregistrement).
import 'dart:async';
import 'dart:convert';

import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:aid_habitat_app/services/local_database.dart';
import 'package:aid_habitat_app/services/offline_vault.dart';
import 'package:aid_habitat_app/services/sync_repository.dart';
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
    await db.update(
      'sync_operations',
      {
        'status': 'completed',
        // Envoi confirmé il y a 45 s : la garde des 30 s est passée.
        'updated_at': DateTime.now()
            .subtract(const Duration(seconds: 45))
            .toIso8601String(),
      },
      where: "entity_type = 'visit_recommendations'",
    );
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
        await db.update(
          'sync_operations',
          {'status': 'running'},
          where: "entity_type = 'wiki_item'",
        );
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

  group('Piste 2 — fusion serveur pendant la saisie (écartée)', () {
    final older = List.generate(8, (i) => _item(i).toJson());

    test('envoi en attente : la liste du serveur n’est pas appliquée', () async {
      await seedSynced(8);
      await repository.saveVisitRecommendations(_dossier, [
        ...List.generate(8, _item),
        _item(8),
      ]);
      final merged = await repository.mergeRemoteVisitRecommendationsPayload(
        _dossier,
        older,
        remoteRevision: _r1,
        remoteSnapshotExists: true,
      );
      expect(merged, isFalse);
      expect(
        await repository.fetchVisitRecommendations(_dossier),
        hasLength(9),
      );
    });

    test('envoi en cours : la liste du serveur n’est pas appliquée', () async {
      await seedSynced(8);
      await repository.saveVisitRecommendations(_dossier, [
        ...List.generate(8, _item),
        _item(8),
      ]);
      await db.update('sync_operations', {'status': 'running'});
      final merged = await repository.mergeRemoteVisitRecommendationsPayload(
        _dossier,
        older,
        remoteRevision: _r1,
        remoteSnapshotExists: true,
      );
      expect(merged, isFalse);
      expect(
        await repository.fetchVisitRecommendations(_dossier),
        hasLength(9),
      );
    });

    test(
      'envoi confirmé depuis moins de 30 s : la liste du serveur n’est pas appliquée',
      () async {
        await seedSynced(8);
        await repository.saveVisitRecommendations(_dossier, [
          ...List.generate(8, _item),
          _item(8),
        ]);
        await db.update('sync_operations', {
          'status': 'completed',
          'updated_at': DateTime.now().toIso8601String(),
        });
        final merged = await repository.mergeRemoteVisitRecommendationsPayload(
          _dossier,
          older,
          remoteRevision: _r1,
          remoteSnapshotExists: true,
        );
        expect(merged, isFalse);
        expect(
          await repository.fetchVisitRecommendations(_dossier),
          hasLength(9),
        );
      },
    );
  });

  group('Pistes 1 et 3 — ordre des enregistrements locaux (écartées)', () {
    test(
      'deux enregistrements lancés coup sur coup : le plus récent reste',
      () async {
        await seedSynced(8);
        final older = List.generate(8, _item);
        final newer = [...older, _item(8, note: 'Dernière saisie')];
        final first = repository.saveVisitRecommendations(_dossier, older);
        final second = repository.saveVisitRecommendations(_dossier, newer);
        await Future.wait([first, second]);
        final local = await repository.fetchVisitRecommendations(_dossier);
        expect(local, hasLength(9));
        expect(
          (await envelopeOf((await recommendationOps()).single))['items'],
          hasLength(9),
        );
      },
    );

    test(
      'quitter le dossier (enregistrement lancé à la fermeture) puis le rouvrir aussitôt : la relecture voit la dernière saisie',
      () async {
        await seedSynced(8);
        // Fermeture de l'écran : enregistrement lancé sans être attendu.
        unawaited(
          repository.saveVisitRecommendations(_dossier, [
            ...List.generate(8, _item),
            _item(8, note: 'Dernière saisie'),
          ]),
        );
        // Réouverture immédiate : lecture de la base locale.
        final reopened = await repository.fetchVisitRecommendations(_dossier);
        expect(reopened, hasLength(9));
      },
    );
  });

  group('Piste 4 — « Générer » pendant un envoi (écartée)', () {
    test(
      'une saisie faite pendant l’envoi n’est pas marquée envoyée et bloque le rapport',
      () async {
        await seedSynced(8);
        final sync = SyncRepository.forTesting(database: localDatabase);
        await repository.saveVisitRecommendations(_dossier, [
          ...List.generate(8, _item),
          _item(8),
        ]);
        // L'envoi de cette liste part.
        final op = (await recommendationOps()).single;
        await sync.markRunning(op['id'] as String);
        final sentPayload = await OfflineVault.instance.openString(
          op['payload_json'] as String,
        );
        // Pendant l'envoi, l'ergo corrige la 8e carte puis clique « Générer ».
        await repository.saveVisitRecommendations(_dossier, [
          ...List.generate(7, _item),
          _item(7, note: 'Mesures 7 corrigées : hauteur 85 cm'),
          _item(8),
        ]);
        // La réponse du premier envoi arrive.
        final acknowledged = await sync.markCompletedForPayload(
          SyncOperation(
            id: op['id'] as String,
            entityType: 'visit_recommendations',
            entityLocalId: _dossier,
            operationType: 'update',
            payloadJson: sentPayload,
            status: SyncOperationStatus.running,
            attemptCount: 0,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
        expect(acknowledged, isFalse);
        final after = (await recommendationOps()).single;
        expect(after['status'], 'pending');
        final items = ((await envelopeOf(after))['items'] as List)
            .cast<Map<String, dynamic>>();
        expect(items, hasLength(9));
        expect(items[7]['note'], 'Mesures 7 corrigées : hauteur 85 cm');
        // Le rapport attend : il reste une opération à envoyer.
        expect(
          await sync.countPendingReportPrerequisites(
            dossierId: _dossier,
            patientId: 'patient-1',
          ),
          greaterThan(0),
        );
      },
    );
  });

  group('Piste 5 — rechargement de la page (écartée)', () {
    test(
      'après un rechargement, la liste enregistrée et son envoi en attente sont toujours là',
      () async {
        await seedSynced(8);
        await repository.saveVisitRecommendations(_dossier, [
          ...List.generate(7, _item),
          _item(7, note: 'Mesures 7 corrigées : hauteur 85 cm'),
          _item(8),
        ]);
        // Rechargement : nouvelles instances, même base du navigateur.
        final reloaded = DossierRepository(
          database: LocalDatabase.forTesting(db),
        );
        final local = await reloaded.fetchVisitRecommendations(_dossier);
        expect(local, hasLength(9));
        expect(local[7].note, 'Mesures 7 corrigées : hauteur 85 cm');
        final op = (await recommendationOps()).single;
        expect(op['status'], 'pending');
        expect((await envelopeOf(op))['items'], hasLength(9));
        // La reprise à l'ouverture (fusion serveur) ne l'écrase pas.
        final merged = await reloaded.mergeRemoteVisitRecommendationsPayload(
          _dossier,
          List.generate(8, (i) => _item(i).toJson()),
          remoteRevision: _r1,
          remoteSnapshotExists: true,
        );
        expect(merged, isFalse);
      },
    );
  });
}

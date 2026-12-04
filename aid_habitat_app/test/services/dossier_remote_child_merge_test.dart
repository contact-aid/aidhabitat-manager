import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:aid_habitat_app/models/types.dart';
import 'package:aid_habitat_app/services/dossier_repository.dart';
import 'package:aid_habitat_app/services/local_database.dart';
import 'package:aid_habitat_app/services/offline_vault.dart';
import 'package:aid_habitat_app/services/server_clock.dart';
import 'package:aid_habitat_app/services/visit_recommendations_publication.dart';
import 'package:aid_habitat_app/services/sync_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late DossierRepository repository;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    final localDatabase = LocalDatabase.forTesting(db);
    await localDatabase.createSchemaForTesting();
    repository = DossierRepository(database: localDatabase);
  });

  tearDown(() async {
    ServerClock.instance.reset();
    await db.close();
  });

  test('le pull hydrate toutes les tables structurées du relevé', () async {
    await repository.mergeRemoteDiagnosticSanitairePayload('dossier-1', {
      'sdbInstances': [
        {'id': 'sdb-1', 'levelField': 'rdc'},
      ],
      'wcInstances': [
        {'id': 'wc-1', 'levelField': 'etage1'},
      ],
    });
    await repository.mergeRemoteMesuresPayload('dossier-1', {
      'deboutHauteurCoude': 102,
      'assisHauteurAssise': 48,
      'assisProfondeurGenoux': 54,
      'assisHauteurCoudes': 72,
      'observations': 'Mesures distantes',
    });
    await repository.mergeRemoteObservationsPayload('dossier-1', {
      'observationEquipements': 'Équipements distants',
      'projetSouhaitUsage': 'Projet distant',
      'resumePreconisations': 'Résumé distant',
    });
    await repository.mergeRemoteVisitRecommendationsPayload('dossier-1', [
      {'id': 'reco-1', 'wikiItemId': 'wiki-1', 'wikiTitle': 'Barre d’appui'},
    ]);

    expect(await db.query('diagnostic_sanitaires'), hasLength(1));
    expect(await db.query('mesures_anthropometriques'), hasLength(1));
    expect(await db.query('observations_synthese'), hasLength(1));
    expect(await db.query('visit_recommendations'), hasLength(1));

    final observations = (await db.query('observations_synthese')).single;
    expect(observations['projet_souhait_usage'], 'Projet distant');
    final recommendations =
        jsonDecode(
              (await db.query('visit_recommendations')).single['items_json']!
                  as String,
            )
            as List<dynamic>;
    expect(recommendations.single['wikiItemId'], 'wiki-1');
  });

  test('le pull ne remplace aucune modification locale en attente', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('diagnostic_sanitaires', {
      'local_id': 'diag-local',
      'dossier_local_id': 'dossier-1',
      'sdb_instances_json': '[{"id":"local"}]',
      'wc_instances_json': '[]',
      'updated_at': now,
      'sync_state': 'pendingSync',
    });
    await db.insert('mesures_anthropometriques', {
      'local_id': 'mes-local',
      'dossier_local_id': 'dossier-1',
      'observations': 'Mesures locales',
      'updated_at': now,
      'sync_state': 'pendingSync',
    });
    await db.insert('observations_synthese', {
      'local_id': 'obs-local',
      'dossier_local_id': 'dossier-1',
      'projet_souhait_usage': 'Projet local',
      'updated_at': now,
      'sync_state': 'pendingSync',
    });

    expect(
      await repository.mergeRemoteDiagnosticSanitairePayload('dossier-1', {
        'sdbInstances': [
          {'id': 'remote'},
        ],
        'wcInstances': const [],
      }),
      isFalse,
    );
    expect(
      await repository.mergeRemoteMesuresPayload('dossier-1', {
        'observations': 'Mesures distantes',
      }),
      isFalse,
    );
    expect(
      await repository.mergeRemoteObservationsPayload('dossier-1', {
        'projetSouhaitUsage': 'Projet distant',
      }),
      isFalse,
    );

    expect(
      (await db.query('mesures_anthropometriques')).single['observations'],
      'Mesures locales',
    );
    expect(
      (await db.query('observations_synthese')).single['projet_souhait_usage'],
      'Projet local',
    );
  });

  test(
    'une écriture récente protège le cache des anciennes répliques',
    () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('observations_synthese', {
        'local_id': 'obs-local',
        'dossier_local_id': 'dossier-1',
        'projet_souhait_usage': 'Valeur fraîche',
        'updated_at': now,
        'sync_state': 'synced',
      });
      await db.insert('sync_operations', {
        'id': 'observations_update_dossier-1',
        'entity_type': 'observations_synthese',
        'entity_local_id': 'dossier-1',
        'operation_type': 'update',
        'payload_json': '{}',
        'status': 'completed',
        'attempt_count': 1,
        'created_at': now,
        'updated_at': now,
      });

      final merged = await repository.mergeRemoteObservationsPayload(
        'dossier-1',
        {'projetSouhaitUsage': 'Ancienne valeur distante'},
      );

      expect(merged, isFalse);
      expect(
        (await db.query(
          'observations_synthese',
        )).single['projet_souhait_usage'],
        'Valeur fraîche',
      );
    },
  );

  test('un brouillon de préconisation survit au pull distant', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('visit_recommendations', {
      'local_id': 'reco-local',
      'dossier_local_id': 'dossier-1',
      'items_json': jsonEncode([
        {'id': 'draft-1', 'wikiItemId': '', 'customTitle': 'Brouillon'},
      ]),
      'updated_at': now,
      'sync_state': 'pendingSync',
    });

    final merged = await repository.mergeRemoteVisitRecommendationsPayload(
      'dossier-1',
      [
        {'id': 'remote-1', 'wikiItemId': 'wiki-1'},
      ],
    );

    expect(merged, isTrue);
    final row = (await db.query('visit_recommendations')).single;
    final items = jsonDecode(row['items_json']! as String) as List<dynamic>;
    expect(items, hasLength(2));
    expect(items.last['customTitle'], 'Brouillon');
    expect(row['sync_state'], 'pendingSync');
  });

  test('la liste du serveur enregistrée prévient l\'écran ouvert, une seule '
      'fois par changement', () async {
    final notified = <String>[];
    final subscription = VisitRecommendationsMergeTracker.instance.changes
        .listen(notified.add);
    addTearDown(subscription.cancel);
    final remote = [
      {'id': 'remote-1', 'wikiItemId': 'wiki-1', 'note': 'texte corrigé'},
    ];

    await repository.mergeRemoteVisitRecommendationsPayload('dossier-1', remote);
    await Future<void>.delayed(Duration.zero);
    expect(notified, ['dossier-1']);

    // Même liste relue : rien à recharger.
    await repository.mergeRemoteVisitRecommendationsPayload('dossier-1', remote);
    await Future<void>.delayed(Duration.zero);
    expect(notified, ['dossier-1']);
  });

  test('une préconisation en conflit ne peut pas être écrasée', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('visit_recommendations', {
      'local_id': 'reco-local',
      'dossier_local_id': 'dossier-1',
      'items_json': jsonEncode([
        {'id': 'local-1', 'wikiItemId': 'wiki-local'},
      ]),
      'updated_at': now,
      'sync_state': 'conflict',
    });

    final merged = await repository.mergeRemoteVisitRecommendationsPayload(
      'dossier-1',
      [
        {'id': 'remote-1', 'wikiItemId': 'wiki-remote'},
      ],
    );

    expect(merged, isFalse);
    final row = (await db.query('visit_recommendations')).single;
    final items = jsonDecode(row['items_json']! as String) as List<dynamic>;
    expect(items.single['wikiItemId'], 'wiki-local');
    expect(row['sync_state'], 'conflict');
  });

  for (final localWins in [true, false]) {
    test(
      'la préconisation la plus récente gagne (locale=$localWins)',
      () async {
        const localAt = '2026-09-10T10:00:00.000Z';
        const revision = '11111111-1111-4111-8111-111111111111';
        await db.insert('visit_recommendations', {
          'local_id': 'reco-local',
          'dossier_local_id': 'dossier-1',
          'items_json': jsonEncode([
            {'id': 'local-1', 'wikiItemId': 'wiki-local'},
            {'id': 'draft-1', 'wikiItemId': '', 'customTitle': 'Brouillon'},
          ]),
          'updated_at': localAt,
          'sync_state': 'conflict',
        });
        await db.insert('sync_operations', {
          'id': 'visitrec_update_dossier-1',
          'entity_type': 'visit_recommendations',
          'entity_local_id': 'dossier-1',
          'operation_type': 'update',
          'status': 'conflict',
          'payload_json': jsonEncode({
            'dossierId': 'dossier-1',
            'envelope': {
              'protocolVersion': 1,
              'writeId': '22222222-2222-4222-8222-222222222222',
              'expectedRevision': null,
              'items': [
                {'id': 'local-1', 'wikiItemId': 'wiki-local'},
              ],
            },
          }),
          'created_at': localAt,
          'updated_at': localAt,
        });
        final resolved = await repository
            .resolveVisitRecommendationsByLatestEdit('dossier-1', {
              'updatedAt': localWins
                  ? '2026-09-09T10:00:00.000Z'
                  : '2026-09-11T10:00:00.000Z',
              'revision': revision,
              'items': [
                {'id': 'remote-1', 'wikiItemId': 'wiki-remote'},
              ],
            });
        expect(resolved, isTrue);
        final op = (await db.query('sync_operations')).single;
        final row = (await db.query('visit_recommendations')).single;
        expect(op['status'], localWins ? 'pending' : 'completed');
        final items = jsonDecode(row['items_json'] as String) as List;
        expect(items.first['id'], localWins ? 'local-1' : 'remote-1');
        expect(items.last['id'], 'draft-1');
        if (localWins) {
          final payload = jsonDecode(op['payload_json'] as String) as Map;
          expect(payload['envelope']['expectedRevision'], revision);
          // A publication queued before edit times existed now carries the
          // real edit time of the local list.
          expect(payload['envelope']['editedAt'], localAt);
        }
      },
    );
  }

  test(
    'une préconisation liée à une fiche bibliothèque pas encore synchronisée survit au pull',
    () async {
      await db.insert('visit_recommendations', {
        'local_id': 'reco-local',
        'dossier_local_id': 'dossier-1',
        'items_json': jsonEncode([
          {'id': 'published-1', 'wikiItemId': 'wiki-1'},
          {'id': 'new-library', 'wikiItemId': 'local_draft_42'},
        ]),
        'updated_at': '2026-11-26T09:00:00.000Z',
        'sync_state': 'pendingSync',
      });

      final merged = await repository.mergeRemoteVisitRecommendationsPayload(
        'dossier-1',
        [
          {'id': 'published-1', 'wikiItemId': 'wiki-1'},
        ],
        remoteUpdatedAt: '2026-11-26T09:30:00.000Z',
      );

      expect(merged, isTrue);
      final row = (await db.query('visit_recommendations')).single;
      final items = jsonDecode(row['items_json']! as String) as List<dynamic>;
      expect(items.map((item) => item['id']), ['published-1', 'new-library']);
      expect(row['sync_state'], 'pendingSync');
      // The local copy takes the remote edit time, not the time of the pull.
      expect(row['updated_at'], '2026-11-26T09:30:00.000Z');
    },
  );

  test(
    "l'enregistrement envoie la vraie heure de modification sur l'horloge du serveur",
    () async {
      final before = DateTime.now();
      ServerClock.instance.recordSample(
        serverTimeIso: before
            .toUtc()
            .add(const Duration(minutes: 3))
            .toIso8601String(),
        requestStartedAt: before,
        responseReceivedAt: before,
      );
      await db.insert('visit_recommendations', {
        'local_id': 'reco-local',
        'dossier_local_id': 'dossier-1',
        'items_json': jsonEncode([
          {'id': 'published-1', 'wikiItemId': 'wiki-1'},
        ]),
        'updated_at': '2026-11-26T09:00:00.000Z',
        'sync_state': 'synced',
      });

      await repository.saveVisitRecommendations('dossier-1', const [
        VisitRecommendationItem(id: 'published-1', wikiItemId: 'wiki-1'),
        VisitRecommendationItem(id: 'published-2', wikiItemId: 'wiki-2'),
      ]);

      final row = (await db.query('visit_recommendations')).single;
      final op = (await db.query('sync_operations')).single;
      final payload =
          jsonDecode(
                await OfflineVault.instance.openString(
                  op['payload_json']! as String,
                ),
              )
              as Map<String, dynamic>;
      final editedAt = payload['envelope']['editedAt'] as String;
      expect(editedAt, row['updated_at']);
      final skew = DateTime.parse(
        editedAt,
      ).difference(before.toUtc().add(const Duration(minutes: 3)));
      expect(skew.inSeconds.abs(), lessThan(5));
    },
  );

  test('une suppression à la main reste dans l\'envoi en attente', () async {
    await db.insert('visit_recommendations', {
      'local_id': 'reco-local',
      'dossier_local_id': 'dossier-1',
      'items_json': jsonEncode([
        {'id': 'published-1', 'wikiItemId': 'wiki-1', 'note': 'a'},
        {'id': 'published-2', 'wikiItemId': 'wiki-2'},
      ]),
      'updated_at': '2026-11-26T09:00:00.000Z',
      'sync_state': 'synced',
    });
    Future<List<dynamic>> removedIds() async {
      final op = (await db.query('sync_operations')).single;
      final payload =
          jsonDecode(
                await OfflineVault.instance.openString(
                  op['payload_json']! as String,
                ),
              )
              as Map<String, dynamic>;
      return payload['envelope']['removedIds'] as List<dynamic>;
    }

    // Note modifiée, puis doublon supprimé à la main, puis note modifiée.
    await repository.saveVisitRecommendations('dossier-1', const [
      VisitRecommendationItem(id: 'published-1', wikiItemId: 'wiki-1', note: 'b'),
      VisitRecommendationItem(id: 'published-2', wikiItemId: 'wiki-2'),
    ]);
    expect(await removedIds(), isEmpty);
    await repository.saveVisitRecommendations(
      'dossier-1',
      const [
        VisitRecommendationItem(id: 'published-1', wikiItemId: 'wiki-1', note: 'b'),
      ],
      removedIds: const {'published-2'},
    );
    expect(await removedIds(), ['published-2']);
    await repository.saveVisitRecommendations('dossier-1', const [
      VisitRecommendationItem(id: 'published-1', wikiItemId: 'wiki-1', note: 'c'),
    ]);
    expect(await removedIds(), ['published-2']);
  });

  test("l'accusé de réception ne rajeunit pas l'heure de modification", () async {
    await db.insert('visit_recommendations', {
      'local_id': 'reco-local',
      'dossier_local_id': 'dossier-1',
      'items_json': '[]',
      'updated_at': '2026-11-26T09:00:00.000Z',
      'sync_state': 'pendingSync',
    });
    await SyncRepository(
      database: LocalDatabase.forTesting(db),
    ).storeVisitRecommendationsRemoteRevision(
      dossierId: 'dossier-1',
      revision: '33333333-3333-4333-8333-333333333333',
    );
    final row = (await db.query('visit_recommendations')).single;
    expect(row['updated_at'], '2026-11-26T09:00:00.000Z');
    expect(row['remote_revision'], '33333333-3333-4333-8333-333333333333');
  });

  test(
    "l'accusé d'une liste fusionnée par le serveur l'applique en local",
    () async {
      Map<String, dynamic> reco(String id, String note) => {
        'id': id,
        'wikiItemId': 'wiki',
        'customTitle': '',
        'note': note,
      };
      final sent = [reco('a', 'a')];
      await db.insert('visit_recommendations', {
        'local_id': 'reco-local',
        'dossier_local_id': 'dossier-1',
        'items_json': jsonEncode(sent),
        'updated_at': '2026-11-26T09:00:00.000Z',
        'sync_state': 'pendingSync',
      });
      await SyncRepository(
        database: LocalDatabase.forTesting(db),
      ).storeVisitRecommendationsRemoteRevision(
        dossierId: 'dossier-1',
        revision: '33333333-3333-4333-8333-333333333333',
        sentItems: sent,
        mergedItems: [reco('a', 'corrigée sur le web'), reco('w', 'web')],
      );
      final row = (await db.query('visit_recommendations')).single;
      final items = (jsonDecode(row['items_json'] as String) as List)
          .map((item) => '${item['id']}:${item['note']}')
          .toList();
      expect(items, ['a:corrigée sur le web', 'w:web']);
      expect(row['remote_revision'], '33333333-3333-4333-8333-333333333333');
      // The screen that sent `a` unchanged has not reloaded yet: its next
      // save must not put the old text back nor drop the web addition.
      final rebased = VisitRecommendationsMergeTracker.instance.rebase(
        'dossier-1',
        [reco('a', 'a'), reco('n', 'ajoutée ensuite')],
      );
      expect(
        rebased.map((item) => '${item['id']}:${item['note']}').toList(),
        ['a:corrigée sur le web', 'n:ajoutée ensuite', 'w:web'],
      );
      VisitRecommendationsMergeTracker.instance.reset();
    },
  );

  group('ServerClock', () {
    test("mesure l'écart avec le serveur au milieu de l'aller-retour", () {
      final start = DateTime.utc(2026, 11, 26, 10);
      ServerClock.instance.recordSample(
        serverTimeIso: '2026-11-26T10:02:00.500Z',
        requestStartedAt: start,
        responseReceivedAt: start.add(const Duration(seconds: 1)),
      );
      expect(ServerClock.instance.offset, const Duration(minutes: 2));
    });

    test('ignore une réponse trop lente pour être précise', () {
      final start = DateTime.utc(2026, 11, 26, 10);
      ServerClock.instance.recordSample(
        serverTimeIso: '2026-11-26T11:00:00.000Z',
        requestStartedAt: start,
        responseReceivedAt: start.add(const Duration(seconds: 30)),
      );
      expect(ServerClock.instance.offset, Duration.zero);
    });
  });
}

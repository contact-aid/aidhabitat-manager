import 'visit_report_preparation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../models/types.dart';
import 'app_config.dart';
import 'connectivity_service.dart';
import 'document_file_naming.dart';
import 'document_repository.dart';
import 'offline_vault.dart';
import 'document_upload_identity.dart';
import 'dossier_repository.dart';
import 'local_database.dart';
import 'document_storage_path.dart';
import 'wiki_sync_commit.dart';
import 'visit_recommendations_wiki_remap.dart';
import 'nocodb_api_client.dart';
import 'report_generation_service.dart';
import 'sync_repository.dart';
import 'sync_mutation.dart';
import 'housing_visit_handoff.dart';
import 'collection_mutation_contract.dart';

/// Vrai si l'erreur attrapée par le catch générique du sync engine est
/// en réalité un hoquet réseau (à rejouer silencieusement) plutôt qu'une
/// vraie erreur métier (à remonter à l'UI).
///
/// On capture :
///   - `http.ClientException` → "Load failed" sur Safari iOS / iPad PWA
///     quand la connexion est cancelée par le navigateur (mise en
///     veille, scroll qui interrompt le fetch, cellulaire qui flap…)
///   - `TimeoutException` → la requête a dépassé son `.timeout(...)`
///   - `SocketException` / `HttpException` → erreurs bas niveau Dart
///   - le pattern textuel "Load failed" / "fetch failed" / "Failed to
///     fetch" en fallback (au cas où une de ces exceptions remonterait
///     wrappée dans une `Exception` générique).
///
/// Demande utilisateur 2026-05-05 : « tout fonctionnait bien jusqu'à
/// la partie Accessibilité du VAD » — le PATCH /api/logements échouait
/// en "Load failed" sur iPad et le bandeau rouge bloquait l'ergo.
/// Avec ce reclassement, l'op est rejouée au cycle suivant sans aucune
/// alerte UI.
/// Regex à mot-frontière pour les patterns Safari iPad PWA. AVANT
/// 2026-05-15 17h on utilisait `s.contains('load failed')` qui
/// matchait `"upload failed"` / `"download failed"` (sous-chaîne) → un
/// 413 (Payload Too Large) sur upload photo était reclassé en transient
/// et bouclait en retry infini. Le `\b` impose une frontière de mot
/// avant `load` → exclut les composés `upload`, `download`, `reload`.
final RegExp _kIpadNetworkErrorPattern = RegExp(
  r'\bload failed\b|\bfetch failed\b|failed to fetch|clientexception',
  caseSensitive: false,
);

/// Match strict des codes HTTP 401/403 entre parenthèses. AVANT
/// 2026-05-16 on utilisait `s.contains('(401)')` qui matchait aussi
/// `(4015)`, `(4019)`, etc. — improbable en pratique (les status codes
/// Dart sortent toujours en 3 chiffres) mais fragile. La regex impose
/// la fermeture immédiate de la parenthèse.
final RegExp _kAuthFailureStatusPattern = RegExp(r'\((40[13])\)');

/// Codes HTTP **permanents** dans le sens du sync engine : retry inutile,
/// l'erreur ne se résoudra pas toute seule. Une op qui contient un de
/// ces codes dans son message d'erreur DOIT remonter en `markFailed`
/// même si une autre heuristique l'aurait classée transient. Sans ce
/// short-circuit, un payload 413 (image trop grosse) ou 422 (validation
/// NocoDB) retry silencieusement en boucle.
const Set<String> _kPermanent4xxMarkers = {
  '(400)', // Bad Request
  '(404)', // Not Found
  '(413)', // Payload Too Large
  '(422)', // Unprocessable Entity
};

/// True si une erreur capturée pendant une op sync doit être considérée
/// comme **transitoire** (rejouée silencieusement au prochain cycle)
/// plutôt que comme un échec définitif qui remonte un bandeau rouge.
///
/// Exposée publiquement car le service et le moteur de synchronisation
/// appliquent exactement la même classification. La suite de tests
/// `test/services/sync_errors_test.dart` verrouille ce contrat.
bool isTransientErrorLike(Object error) {
  if (error is TransientRemoteException) return true;
  if (error is TimeoutException) return true;
  if (error is SocketException) return true;
  if (error is HandshakeException) return true;
  if (error is HttpException) return true;
  if (error is http.ClientException) return true;
  final s = error.toString().toLowerCase();
  // Page HTML lue à la place d'une réponse JSON (portail captif d'un
  // Wi-Fi qui vient de revenir, page d'erreur d'un proxy) : le décodage
  // échoue sur le premier « < ». Ce n'est pas un refus de l'API.
  if (error is FormatException &&
      (s.contains('<!doctype html') || s.contains('<html'))) {
    return true;
  }
  // Short-circuit : si le message porte un code 4xx permanent, on
  // refuse la classification transient quoi qu'il arrive (sinon le
  // pattern `clientexception` ou autre pourrait dominer et masquer
  // un vrai bug fonctionnel — exemple : 413 sur photo trop grosse).
  for (final marker in _kPermanent4xxMarkers) {
    if (s.contains(marker)) return false;
  }
  // Refonte 2026-05-15 (audit P0 #2) : on inclut désormais 401 et 403
  // dans les erreurs transitoires. Avant, un 401 (token expiré / rejeté
  // par le serveur strict `local-auth`) faisait `markFailed` → bandeau
  // rouge spammé. Désormais l'op reste en queue silencieusement ;
  // `restoreRemoteSession` au boot (et le futur force-relogin sur 401)
  // débloque la situation sans alarmer l'utilisateur entre temps.
  return _kIpadNetworkErrorPattern.hasMatch(s) ||
      s.contains('handshakeexception') ||
      s.contains('during handshake') ||
      _kAuthFailureStatusPattern.hasMatch(s);
}

String _reportGenerationDeferredMessage(Object error) {
  final raw = error.toString();
  final lower = raw.toLowerCase();
  if (lower.contains('(413)') ||
      lower.contains('payload too large') ||
      lower.contains('content too large')) {
    return 'Rapport trop lourd pour l\'envoi direct — la sync termine '
        'les fichiers puis relance automatiquement.';
  }
  if (isTransientErrorLike(error) ||
      lower.contains('(500)') ||
      lower.contains('(502)') ||
      lower.contains('(503)') ||
      lower.contains('(504)')) {
    return 'Serveur PDF temporairement indisponible — réessai automatique '
        'en arrière-plan.';
  }
  return 'Génération différée — réessai automatique.';
}

/// Indicates that a sync operation was rejected due to a conflict (HTTP 409).
/// The engine should NOT retry these -- they require user resolution.
class SyncConflictException implements Exception {
  final String message;
  final Map<String, dynamic>? remoteData;

  SyncConflictException(this.message, {this.remoteData});

  @override
  String toString() => 'SyncConflictException: $message';
}

class NocodbSyncService {
  NocodbSyncService({
    NocodbApiClient? apiClient,
    SyncRepository? syncRepository,
    LocalDatabase? database,
  }) : _apiClient = apiClient ?? NocodbApiClient(),
       _database = database ?? LocalDatabase.instance,
       _syncRepository = syncRepository ?? SyncRepository(database: database);

  final NocodbApiClient _apiClient;
  final LocalDatabase _database;
  final SyncRepository _syncRepository;
  static Future<SyncRunResult>? _pushInFlight;
  static int? _pushEpoch;

  /// Maximum number of entities processed in parallel. Operations on the
  /// same entity (same entity_type + entity_local_id) always run sequentially
  /// to preserve ordering, but different entities can sync concurrently.
  static const int _maxConcurrency = 3;
  static const Duration _interGroupDelay = Duration(milliseconds: 150);

  /// Lit la valeur `remote_updated_at` de la ligne locale identifiée
  /// par [idColumn] = [idValue] dans [table]. Renvoie `null` si la
  /// ligne n'existe pas ou si la colonne est vide.
  ///
  /// Utilisé pour câbler le contrôle d'optimistic concurrency au push :
  /// la valeur retournée est passée au serveur dans
  /// `expectedUpdatedAt`, et `sendConflictIfStale()` (server/index.mjs)
  /// renvoie 409 si le serveur a une version plus récente.
  Future<String?> _readRemoteUpdatedAt({
    required String table,
    required String idColumn,
    required String idValue,
  }) async {
    final db = await _database.database;
    final rows = await db.query(
      table,
      columns: ['remote_updated_at'],
      where: '$idColumn = ?',
      whereArgs: [idValue],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final v = rows.first['remote_updated_at'];
    if (v == null) return null;
    final s = v.toString().trim();
    return s.isEmpty ? null : s;
  }

  // DataService and SyncEngine own separate service instances but share SQLite.
  // A manual push must join the active drain, not start a second set of workers.
  Future<SyncRunResult> pushPendingChanges() {
    final active = _pushInFlight;
    if (active != null) {
      if (_pushEpoch == AppConfig.sessionEpoch) return active;
      return active.then((_) => pushPendingChanges());
    }
    late final Future<SyncRunResult> run;
    final session = SyncSessionScope();
    _pushEpoch = session.epoch;
    run = session.run(_pushPendingChanges).whenComplete(() {
      if (identical(_pushInFlight, run)) _pushInFlight = null;
    });
    _pushInFlight = run;
    return run;
  }

  Future<SyncRunResult> _pushPendingChanges() async {
    if (ConnectivityService().isOffline) {
      return SyncRunResult(
        pushedOperations: 0,
        failedOperations: 0,
        message: 'Hors ligne — modifications conservees en attente',
      );
    }
    // Auto-guérison : réhabilite toute opération précédemment marquée
    // `failed` dont l'erreur ressemble à un 5xx / timeout / déconnexion,
    // pour qu'elle soit retentée silencieusement à ce cycle. Évite que
    // de vieux 500 serveur restent bloqués en "failed" côté iPad après
    // un correctif serveur (et empêche le bandeau rouge de persister
    // sur des ops que la prochaine tentative ferait réussir).
    try {
      await _syncRepository.recoverInterruptedVersionedWrites();
      await _syncRepository.recoverEmptyHousingRoomConflicts();
      await _syncRepository.recoverUnansweredHousingAccessConflicts();
      final rehabCount = await _syncRepository.rehabilitateTransientFailures();
      final recoveredCount = await _syncRepository
          .recoverInterruptedDocumentUploads();
      if (rehabCount > 0) {
        // ignore: avoid_print
        print('[sync] $rehabCount opération(s) réhabilitée(s) depuis failed');
      }
      if (recoveredCount > 0) {
        // ignore: avoid_print
        print(
          '[sync] $recoveredCount upload(s) document repris après interruption',
        );
      }
    } catch (_) {
      // La réhabilitation est best-effort : une erreur ne doit pas
      // empêcher la suite du cycle.
    }

    // Resume note revision conflicts retained by an earlier app version or
    // a failed remote read. Read metadata only; each note is guarded by its
    // current owner and by a snapshot of both local content and queued write.
    if (!ConnectivityService().isOffline && AppConfig.hasRemoteConfig) {
      try {
        final failures = await _syncRepository.fetchAllFailingOperations();
        for (final failure in failures) {
          SyncSessionScope.current?.check();
          if (failure['entityType'] == 'note_page' &&
              failure['status'] == 'conflict' &&
              failure['id'] != null) {
            await _resolveNoteConflictKeepingLocal(failure['id']!);
          } else if (failure['status'] == 'conflict' &&
              failure['id'] != null &&
              const {
                'patient',
                'housing',
                'dossier',
                'contexte_de_vie',
                'mesures_anthropometriques',
                'observations_synthese',
                'diagnostic_sanitaires',
              }.contains(failure['entityType'])) {
            final operation = await _syncRepository.loadOwnedConflict(
              failure['id']!,
            );
            SyncSessionScope.current?.check();
            if (operation != null &&
                canAutomaticallyResumeConflict(
                  jsonDecode(operation.payloadJson) as Map<String, dynamic>,
                )) {
              await _resolveVisitConflictKeepingLocal(operation);
            }
          }
        }
      } catch (_) {
        // Recovery is best effort; a failed metadata read must not prevent
        // the normal pending queue from being processed.
        SyncSessionScope.current?.check();
      }
    }

    final existingConflicts = await _syncRepository
        .countConflictingOperations();
    final operations = await _syncRepository.fetchRunnableOperations(
      includePayloads: false,
    );
    if (operations.isEmpty) {
      return SyncRunResult(
        pushedOperations: 0,
        failedOperations: 0,
        conflictCount: existingConflicts,
        message: existingConflicts > 0
            ? 'Synchronisation : $existingConflicts conflit(s) a resoudre'
            : 'Aucune opération à synchroniser',
      );
    }

    // Si on est offline, on ne lance AUCUN appel réseau — les opérations
    // restent en `pending` et repartiront quand la connectivité revient
    // (ConnectivityService appelle `onConnectivityBack` qui re-trigger
    // le sync). Sans ce guard, chaque op essaye un fetch → échoue en
    // TimeoutException ou SocketException → `markFailed` → bandeau
    // rouge "Synchronisation en échec" alors que c'est juste "en
    // attente de réseau".
    if (ConnectivityService().isOffline) {
      return SyncRunResult(
        pushedOperations: 0,
        failedOperations: 0,
        message:
            'Hors ligne — ${operations.length} '
            'opération${operations.length > 1 ? 's' : ''} en attente',
      );
    }

    if (!AppConfig.hasRemoteConfig) {
      // Refonte 2026-05-14 : traiter l'absence de config remote comme
      // un état TRANSITOIRE (idem offline) au lieu de marquer toutes
      // les ops `failed`. Avant, ce branch produisait un bandeau rouge
      // « Synchronisation en échec — Configuration NocoDB absente »
      // dès qu'une mutation arrivait pendant un état token-vide
      // (login en cours, session expirée temporairement, démarrage à
      // froid avant que `restoreRemoteSession` ait fini). Maintenant :
      // les ops restent en `pending`, pas de marquage `failed`, pas
      // de bandeau rouge — la prochaine tentative de sync (déclenchée
      // par le restore du token ou un nouveau login) les retentera.
      return SyncRunResult(
        pushedOperations: 0,
        failedOperations: 0,
        message:
            'Session non initialisée — ${operations.length} '
            'opération${operations.length > 1 ? 's' : ''} en attente',
      );
    }

    // Group operations by entity key so same-entity ops stay sequential
    // while different entities can proceed in parallel.
    //
    // Demande utilisateur 2026-05-06 : « la synchronisation des
    // documents est trop longue à la connexion ». Avant ce changement,
    // le for-loop itérait `operations` strictement en SÉRIE — chaque
    // upload de photo (1-3 Mo, 5-15s) attendait le précédent.
    // 10 photos en queue = ~1 minute de bandeau « sync ». Maintenant
    // on traite les groupes (= entités) en parallèle, avec un pool
    // de [_maxConcurrency] workers (constante déjà existante sur la
    // classe). Chaque groupe reste séquentiel en interne (préserve
    // l'ordre upload→merge sur la même entité, contrat conservé pour
    // `mergeRemoteDocuments`).
    final groups = <String, List<SyncOperation>>{};
    for (final op in operations) {
      final key = '${op.entityType}:${op.entityLocalId}';
      groups.putIfAbsent(key, () => []).add(op);
    }
    final groupList = groups.values.toList();

    // Pool de workers : chaque worker tire un groupe de la queue
    // partagée, le traite via `_processGroup` (qui gère markRunning /
    // markCompleted / markFailed pour chaque op), et passe au suivant.
    // Dart étant single-threaded, `removeAt(0)` est atomique entre
    // deux awaits — pas besoin de lock.
    final queue = List<List<SyncOperation>>.from(groupList);
    final results = <_GroupResult>[];
    Future<void> worker() async {
      while (queue.isNotEmpty && SyncSessionScope.current!.isCurrent) {
        final group = queue.removeAt(0);
        final r = await _processGroup(group);
        results.add(r);
        // Laisse respirer le réseau et le serveur entre deux groupes. Après
        // plusieurs heures hors ligne, cela évite qu'un worker enchaîne une
        // longue file sans laisser NocoDB libérer ses connexions/mémoire.
        if (queue.isNotEmpty) {
          await Future<void>.delayed(_interGroupDelay);
        }
      }
    }

    final workerCount = groupList.length < _maxConcurrency
        ? groupList.length
        : _maxConcurrency;
    await Future.wait(List.generate(workerCount, (_) => worker()));

    // Agrégation finale des résultats par groupe.
    var pushed = 0;
    var failed = 0;
    var deferred = 0;
    var conflicts = existingConflicts;
    final failures = <String>[];
    for (final r in results) {
      pushed += r.pushed;
      failed += r.failed;
      deferred += r.deferred;
      conflicts += r.conflicts;
      failures.addAll(r.failures);
    }

    final message = (failed == 0 && conflicts == 0)
        ? deferred > 0
              ? 'Synchronisation en attente de reprise '
                    '($deferred opération${deferred > 1 ? 's' : ''})'
              : 'Synchronisation terminée'
        : conflicts > 0
        ? 'Synchronisation : $conflicts conflit${conflicts > 1 ? 's' : ''} à résoudre'
        : 'Synchronisation partielle. Échecs: ${failures.join(', ')}';

    return SyncRunResult(
      pushedOperations: pushed,
      failedOperations: failed,
      deferredOperations: deferred,
      conflictCount: conflicts,
      message: message,
    );
  }

  Future<_GroupResult> _processGroup(List<SyncOperation> group) async {
    var conflicts = 0;
    var pushed = 0;
    var failed = 0;
    var deferred = 0;
    final failures = <String>[];

    for (final snapshot in group) {
      if (SyncSessionScope.current?.isCurrent == false) break;
      SyncOperation? operation;
      try {
        operation = await _syncRepository.loadRunnablePayload(snapshot);
        if (operation == null ||
            !await _syncRepository.tryMarkRunning(operation)) {
          deferred += 1;
          break;
        }
      } catch (_) {
        // Keep unreadable bytes untouched and isolate this entity from peers.
        if (SyncSessionScope.current?.isCurrent != false &&
            await _syncRepository.markPreparationFailure(snapshot)) {
          failed += 1;
          failures.add('Sauvegarde locale à vérifier');
        } else {
          deferred += 1;
        }
        break;
      }
      try {
        SyncSessionScope.current?.check();
        final bool acknowledged;
        if (operation.entityType == 'wiki_item') {
          acknowledged = await _processWikiItemOperation(
            operation,
            jsonDecode(operation.payloadJson) as Map<String, dynamic>,
          );
        } else if (operation.operationType == 'update' &&
            const {
              'patient',
              'housing',
              'dossier',
              'contexte_de_vie',
              'mesures_anthropometriques',
              'observations_synthese',
              'diagnostic_sanitaires',
            }.contains(operation.entityType)) {
          final payload =
              jsonDecode(operation.payloadJson) as Map<String, dynamic>;
          final sentPayload =
              (payload['retryMutation'] as Map?)?.cast<String, dynamic>() ??
              payload;
          if (operation.entityType != 'contexte_de_vie' &&
              (sentPayload['concurrency'] as Map?)?['createIfAbsent'] != true &&
              payload['retryMutation'] is Map &&
              rebaseAcknowledgedMutation(
                    sent: sentPayload,
                    pending: payload,
                    version:
                        (sentPayload['concurrency']
                                as Map?)?['expectedUpdatedAt']
                            ?.toString() ??
                        '',
                  ) ==
                  null) {
            throw ConflictException(
              'La reference de la sauvegarde precedente doit etre verifiee.',
              remoteData: {'error': 'SYNC_BASELINE_REQUIRED'},
            );
          }
          String? remoteEntityId;
          final String? version;
          if (operation.entityType == 'housing') {
            final result = await _processHousingOperation(
              operation,
              sentPayload,
            );
            version = result.updatedAt;
            remoteEntityId = result.id;
          } else {
            version = await switch (operation.entityType) {
              'patient' => _processPatientOperation(operation, sentPayload),
              'contexte_de_vie' => _processContexteDeVieOperation(
                operation,
                sentPayload,
              ),
              'mesures_anthropometriques' => _processMesuresOperation(
                operation,
                sentPayload,
              ),
              'observations_synthese' => _processObservationsOperation(
                operation,
                sentPayload,
              ),
              'diagnostic_sanitaires' => _processDiagnosticSanitairesOperation(
                operation,
                sentPayload,
              ),
              _ => _processDossierOperation(operation, sentPayload),
            };
          }
          SyncSessionScope.current?.check();
          acknowledged = await _syncRepository.acknowledgeVersionedMutation(
            operation,
            version,
            remoteEntityId: remoteEntityId,
          );
        } else if (operation.entityType == 'note_page') {
          final notePage = await _processNotePageOperation(
            operation,
            jsonDecode(operation.payloadJson) as Map<String, dynamic>,
          );
          SyncSessionScope.current?.check();
          final revision = notePage?['revision']?.toString();
          acknowledged = revision == null || revision.isEmpty
              ? await _syncRepository.markCompletedForPayload(operation)
              : await _syncRepository.acknowledgeNotePageMutation(
                  operation,
                  revision: revision,
                  remotePath: notePage?['remotePath']?.toString() ?? '',
                  remoteUrl: notePage?['remoteUrl']?.toString() ?? '',
                );
        } else {
          await _processOperation(operation);
          SyncSessionScope.current?.check();
          final ownsChildVersion = const {
            'visit_photo_order',
            'mesures_anthropometriques',
            'observations_synthese',
            'diagnostic_sanitaires',
          }.contains(operation.entityType);
          acknowledged = ownsChildVersion
              ? await _syncRepository.markCompletedForPayload(operation)
              : await _syncRepository.markCompleted(
                  operationId: operation.id,
                  entityType: operation.entityType,
                  entityLocalId: operation.entityLocalId,
                );
        }
        if (acknowledged) {
          pushed += 1;
        } else {
          deferred += 1;
          break;
        }
      } on ConflictException catch (e) {
        final retained = await _syncRepository.markConflict(
          operationId: operation.id,
          entityType: operation.entityType,
          entityLocalId: operation.entityLocalId,
          error: e.message,
          expectedPayloadJson: operation.payloadJson,
          remoteData: e.remoteData,
        );
        if (retained) {
          final resolved = await _resolveVisitConflictKeepingLocal(operation);
          if (resolved) {
            deferred += 1;
          } else {
            conflicts += 1;
          }
        } else {
          deferred += 1;
        }
        break;
      } on TransientRemoteException catch (e) {
        // ignore: avoid_print
        print(
          '[sync] transient ${operation.entityType}:'
          '${operation.operationType} id=${operation.entityLocalId} '
          'err=$e — retry au prochain cycle',
        );
        await _syncRepository.markTransientFailure(
          operationId: operation.id,
          entityType: operation.entityType,
          entityLocalId: operation.entityLocalId,
          error: e.toString(),
        );
        deferred += 1;
        // Préserve l'ordre des mutations d'une même entité. Une opération
        // plus récente ne doit jamais dépasser celle qui vient d'échouer,
        // sinon son prochain retry pourrait rétablir un état obsolète.
        break;
      } catch (error, stack) {
        // Filet de sécurité : reclasse toute erreur réseau bas niveau
        // (incluant `http.ClientException: Load failed` côté iPad PWA)
        // en transitoire — l'op reste en queue et est rejouée au
        // prochain cycle, pas de bandeau rouge. Sans ce reclassement,
        // n'importe quel endpoint d'écriture qui n'est pas wrappé dans
        // `_runWithTransientGuard` produisait un failed définitif au
        // moindre hoquet Safari iOS (rapporté 2026-05-05 sur
        // housing:update / Accessibilité). Préservé lors du passage
        // en pool de workers parallèles 2026-05-06.
        if (isTransientErrorLike(error)) {
          // ignore: avoid_print
          print(
            '[sync] reclassed-as-transient ${operation.entityType}:'
            '${operation.operationType} id=${operation.entityLocalId} '
            'err=$error — retry au prochain cycle',
          );
          await _syncRepository.markTransientFailure(
            operationId: operation.id,
            entityType: operation.entityType,
            entityLocalId: operation.entityLocalId,
            error: error.toString(),
          );
          deferred += 1;
          // Même règle d'ordre que pour TransientRemoteException : les
          // opérations suivantes restent pending jusqu'au prochain cycle.
          break;
        }
        // ignore: avoid_print
        print(
          '[sync] ÉCHEC ${operation.entityType}:${operation.operationType} '
          'id=${operation.entityLocalId} err=$error',
        );
        // ignore: avoid_print
        print(stack);
        await _syncRepository.markFailed(
          operationId: operation.id,
          entityType: operation.entityType,
          entityLocalId: operation.entityLocalId,
          error: error.toString(),
        );
        failed += 1;
        failures.add('${operation.entityType}:${operation.operationType}');
        // Don't keep pushing ops for an entity that just failed — stop this
        // group so we don't clobber remote state with stale follow-ups.
        break;
      }
    }

    return _GroupResult(
      pushed: pushed,
      failed: failed,
      deferred: deferred,
      conflicts: conflicts,
      failures: failures,
    );
  }

  /// Pending local report edits take priority after a fresh, verified review.
  /// Server timestamps describe persistence, not the freshness of an edit.
  /// Keep conditional writes and snapshot guards when rebasing the queue.
  Future<bool> _resolveVisitConflictKeepingLocal(
    SyncOperation operation,
  ) async {
    final queued = jsonDecode(operation.payloadJson) as Map<String, dynamic>;
    final updates = queued['updates'] is Map
        ? queued['updates'] as Map
        : queued;
    if (hasCollectionUpdates(operation.entityType, updates) &&
        (queued['concurrency'] as Map?)?['collectionContract'] !=
            collectionMutationContract) {
      return false;
    }
    if (operation.entityType == 'note_page') {
      return _resolveNoteConflictKeepingLocal(operation.id);
    }
    if (operation.entityType == 'visit_recommendations') {
      try {
        final remoteId = await _resolveChildDossierId(operation.entityLocalId);
        final snapshot = await _apiClient.fetchVisitRecommendationsSnapshot(
          remoteId,
        );
        final repository = DossierRepository(database: _database);
        final reviews = await repository.reviewVisitRecommendationsConflict(
          operation.entityLocalId,
          snapshot,
        );
        final matching = reviews.where(
          (review) => review.operationId == operation.id,
        );
        if (matching.length != 1) return false;
        await repository.resolveReviewedConflict(
          matching.single,
          keepLocal: true,
        );
        return true;
      } catch (_) {
        return false;
      }
    }
    const reviewableTypes = {
      'patient',
      'housing',
      'dossier',
      'contexte_de_vie',
      'mesures_anthropometriques',
      'observations_synthese',
      'diagnostic_sanitaires',
    };
    if (!reviewableTypes.contains(operation.entityType)) return false;
    try {
      final db = await _database.database;
      final repository = DossierRepository(database: _database);
      String dossierId = operation.entityLocalId;
      if (operation.entityType == 'patient' ||
          operation.entityType == 'housing') {
        final rows = await db.query(
          'dossiers',
          columns: const ['local_id'],
          where: operation.entityType == 'patient'
              ? 'patient_local_id = ?'
              : '(local_id = ? OR housing_local_id = ?)',
          whereArgs: operation.entityType == 'patient'
              ? [operation.entityLocalId]
              : [operation.entityLocalId, operation.entityLocalId],
          limit: 2,
        );
        if (rows.length != 1) return false;
        dossierId = rows.single['local_id'] as String;
      }
      final scope = await repository.conflictReviewScope(dossierId);
      final reviews = <SyncConflictReview>[];
      if (const {
        'patient',
        'housing',
        'dossier',
      }.contains(operation.entityType)) {
        final payloads = await _apiClient.fetchDossierPayloads();
        final matches = payloads
            .where((row) => row['id'] == scope.remoteDossierId)
            .toList();
        if (matches.length != 1) return false;
        reviews.addAll(
          await repository.reviewConflicts(dossierId, matches.single),
        );
      } else {
        final remoteId = scope.remoteDossierId;
        final remote = switch (operation.entityType) {
          'contexte_de_vie' => await _apiClient.fetchContext(remoteId),
          'mesures_anthropometriques' => await _apiClient.fetchMesuresPayload(
            remoteId,
          ),
          'observations_synthese' => await _apiClient.fetchObservationsPayload(
            remoteId,
          ),
          _ => await _apiClient.fetchDiagnosticSanitairePayload(remoteId),
        };
        reviews.addAll(
          await repository.reviewSecondaryConflicts(dossierId, {
            operation.entityType: remote,
          }),
        );
      }
      final matching = reviews.where(
        (review) => review.operationId == operation.id,
      );
      if (matching.length != 1) return false;
      final review = matching.single;
      final reviewedPayload = jsonDecode(review.payloadJson) as Map;
      final conflict = reviewedPayload['conflict'];
      final remoteError = conflict is Map ? conflict['remote'] : null;
      if (operation.entityType == 'housing' &&
          remoteError is Map &&
          const {
            'SYNC_HOUSING_WRITE_SUPERSEDED',
            'SYNC_WRITE_ID_MISMATCH',
          }.contains(remoteError['error'])) {
        return false;
      }
      SyncSessionScope.current?.check();
      if (operation.entityType == 'patient') {
        // Uses the original form baseline too, and rejects competing edits.
        await repository.resolveReviewedConflict(
          review,
          keepLocal: true,
          mergeLatestPatient: true,
        );
        return true;
      }
      // Rebase only when the captured baseline proves there is no competing
      // edit. A newer upload time is not evidence that its content is newer.
      final guard = queued['concurrency'];
      if (!review.remoteExists ||
          guard is! Map ||
          guard['baseValues'] is! Map) {
        return false;
      }
      final plan = planSyncMerge(
        baseValues: Map<String, dynamic>.from(guard['baseValues'] as Map),
        updates: review.localValues,
        remoteValues: review.remoteValues,
      );
      if (operation.entityType == 'housing' &&
          await HousingVisitHandoff.mayPreferVisit(db, dossierId, queued)) {
        // A definitive rejection proves that the first request did not write.
        // Archive both snapshots and consume the one-time priority atomically.
        await repository.resolveReviewedConflict(review, keepLocal: true);
        return true;
      }
      if (!plan.canApplyAutomatically) return false;
      final selective = const {
        'patient',
        'housing',
        'dossier',
      }.contains(review.entityType);
      // Secondary structured sections have their own atomic protocol. Do not
      // rewrite a server-only edit while replaying a full section payload.
      if (!selective &&
          review.localValues.keys.any(
            (key) =>
                !plan.updates.containsKey(key) &&
                !equivalentSyncField(
                  key,
                  review.localValues[key],
                  review.remoteValues[key],
                ),
          )) {
        return false;
      }
      await repository.resolveReviewedConflict(
        review,
        keepLocal: true,
        localFields: selective ? plan.updates.keys.toSet() : null,
      );
      return true;
    } catch (_) {
      // Preserve the conflict if identity or the reviewed snapshot changed.
      return false;
    }
  }

  Future<bool> _resolveNoteConflictKeepingLocal(String operationId) async {
    try {
      final session = SyncSessionScope.current;
      final details = await _syncRepository.noteConflictDetails(
        operationId,
        forExplicitResolution: true,
      );
      session?.check();
      if (details == null) return false;
      // Only revision conflicts represent competing content at a known key.
      // Identity, missing records and malformed writes still need review.
      if (details['errorCode'] != 'NOTE_PAGE_REVISION_CONFLICT') return false;
      final remote = await _apiClient.fetchNoteForExplicitLocalChoice(
        patientId: details['patientId'] as String,
        dossierId: details['dossierId']?.toString() ?? '',
        scopeType: details['scopeType'] as String,
        scopeId: details['scopeId'] as String,
        tabKey: details['tabKey'] as String,
        pageNumber: int.tryParse('${details['pageNumber']}') ?? -1,
        subTabKey: details['subTabKey']?.toString(),
      );
      session?.check();
      if (remote == null) return false;
      return _syncRepository.resolveNoteConflictKeepingLocal(
        operationId,
        observedRevision: remote['revision']?.toString(),
        explicitSnapshot: details,
        observedRemote: remote,
        checkSession: session?.check,
      );
    } catch (_) {
      return false;
    }
  }

  Future<String?> _expectedVersion(
    Map<String, dynamic> payload,
    Future<String?> Function() legacyVersion,
  ) async {
    final guard = payload['concurrency'];
    if (guard == null) return legacyVersion();
    if (guard is! Map || guard['version'] != 1) {
      throw StateError('Unsupported queued mutation version');
    }
    final expected = guard['expectedUpdatedAt'];
    if (expected == null && guard['createIfAbsent'] == true) return null;
    // The conditional API checks the durable write ID and the current row
    // revision before applying local-priority updates. A queued mutation with
    // no historical timestamp can therefore be sent only when its durable
    // identity and captured field map are intact. Never invent a timestamp.
    if (expected == null &&
        guard['baseValues'] is Map &&
        guard['writeId'] is String &&
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          caseSensitive: false,
        ).hasMatch(guard['writeId'] as String)) {
      return null;
    }
    if (expected is! String || DateTime.tryParse(expected) == null) {
      throw ConflictException('La version de reference doit etre verifiee.');
    }
    return expected;
  }

  /// Dispatches a queued mutation without bypassing its version guard.
  Future<void> _processOperation(SyncOperation operation) async {
    final payload = jsonDecode(operation.payloadJson) as Map<String, dynamic>;

    switch (operation.entityType) {
      case 'dossier':
        await _processDossierOperation(operation, payload);
        return;
      case 'patient':
        await _processPatientOperation(operation, payload);
        return;
      case 'housing':
        await _processHousingOperation(operation, payload);
        return;
      case 'visit_photo_order':
        await _processVisitPhotoOrder(operation, payload);
        return;
      case 'document':
        await _processDocumentOperation(operation, payload);
        return;
      case 'contexte_de_vie':
        await _processContexteDeVieOperation(operation, payload);
        return;
      case 'diagnostic_sanitaires':
        await _processDiagnosticSanitairesOperation(operation, payload);
        return;
      case 'mesures_anthropometriques':
        await _processMesuresOperation(operation, payload);
        return;
      case 'observations_synthese':
        await _processObservationsOperation(operation, payload);
        return;
      case 'visit_recommendations':
        await _processVisitRecommendationsOperation(operation, payload);
        return;
      case 'wiki_item':
        await _processWikiItemOperation(operation, payload);
        return;
      case 'retirement_fund':
        await _processRetirementFundOperation(operation, payload);
        return;
      case 'access_member':
        await _processAccessMemberOperation(operation, payload);
        return;
      case 'profile_photo':
        await _processProfilePhotoOperation(operation, payload);
        return;
      case 'report_generation':
        await _processReportGenerationOperation(operation, payload);
        return;
      default:
        throw Exception(
          'Type d\'operation non supporte: ${operation.entityType}',
        );
    }
  }

  /// Génération différée du rapport de visite. Enqueued par
  /// `_generateReport` côté UI quand l'ergo clique « Générer » offline
  /// (ou que la requête réseau échoue). Au tour de sync suivant — quand
  /// la connexion est de retour — le sync engine appelle cette fonction
  /// qui :
  ///   1. Demande au serveur Express le PDF du dossier
  ///      (`POST /api/reports/visit/:dossierId`).
  ///   2. Insère le résultat comme document local taggé « Rapport »
  ///      via `DocumentRepository.importDocumentBytes` — cette fonction
  ///      enqueue à son tour un `upload_file` op qui pousse le PDF vers
  ///      l'espace Documents NocoDB du dossier au cycle suivant.
  ///
  /// Idempotence : l'op est de type 'generate' avec un id unique
  /// `report_gen_<dossierId>` (ConflictAlgorithm.replace côté
  /// `enqueueReportGeneration`) — donc deux clics « Générer » offline
  /// d'affilée ne produisent qu'un seul rapport.
  ///
  /// Retry : si la requête échoue (serveur down, 5xx), le sync engine
  /// la marque transient et la retentera au cycle suivant. Si elle
  /// échoue avec une 4xx définitive (dossier hors scope), elle passe
  /// en `failed` et l'utilisateur voit l'erreur dans la pastille de
  /// sync de la sidebar.
  Future<void> _processReportGenerationOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'generate') {
      throw Exception(
        'Opération report_generation non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString() ?? '';
    final patientId = payload['patientId']?.toString() ?? '';
    if (dossierId.isEmpty || patientId.isEmpty) {
      throw Exception(
        'Payload report_generation incomplet '
        '(dossierId="$dossierId", patientId="$patientId")',
      );
    }

    // Lookup du nom patient pour pouvoir l'inclure dans la notification
    // de succès globale (bandeau vert "Rapport BALS Joris ajouté à
    // l'espace Documents…"). Si la lecture échoue (rare — patient
    // supprimé localement), on retombe sur un libellé neutre plutôt
    // que d'aborter la génération.
    String patientLabel = 'patient';
    try {
      final dossier = await DossierRepository().fetchDossierById(dossierId);
      if (dossier != null) {
        final last = dossier.patient.lastName.trim().toUpperCase();
        final first = dossier.patient.firstName.trim();
        final composed = [last, first].where((p) => p.isNotEmpty).join(' ');
        if (composed.isNotEmpty) patientLabel = composed;
      }
    } catch (e) {
      // ignore: avoid_print
      print('[sync] lookup patient label failed: $e');
    }

    // Signale à l'overlay global que la génération a démarré (badge
    // violet "Génération en cours…"). Si l'utilisateur n'avait pas
    // démarré la génération depuis l'écran courant — typiquement après
    // un retour en ligne qui draine la queue offline — il voit quand
    // même un indicateur visible que quelque chose se passe.
    ReportGenerationService.instance.notifyStart(
      dossierId: dossierId,
      patientLabel: patientLabel,
    );

    final ({
      Uint8List bytes,
      String fileName,
      Map<String, dynamic>? stats,
      String? savedDocUuid,
    })
    result;
    try {
      // ignore: avoid_print
      print('[sync] POST /api/reports/visit/$dossierId (generation différée)');
      try {
        await VisitReportEdits.flush(patientId);
      } catch (_) {
        throw TransientRemoteException(
          'Une modification locale attend encore son enregistrement avant le rapport.',
        );
      }
      if (await _syncRepository.countPendingReportPrerequisites(
                dossierId: dossierId,
                patientId: patientId,
              ) >
              0 ||
          await _syncRepository.countConflictingReportPrerequisites(
                dossierId: dossierId,
                patientId: patientId,
              ) >
              0) {
        throw TransientRemoteException(
          'Des modifications sont encore en attente avant la génération du rapport.',
        );
      }
      result = await _apiClient.downloadVisitReport(dossierId: dossierId);
    } catch (error) {
      // On notifie un failure (deferred=true → snackbar violet "rapport
      // toujours en attente") puis on rethrow pour que le sync engine
      // mette l'op en `failed` (transient) et la rejoue au cycle suivant.
      // Sans ce notify, l'overlay restait bloqué sur le badge violet
      // "Génération en cours" alors que le retry a déjà échoué.
      ReportGenerationService.instance.notifyFailure(
        ReportGenerationFailure(
          dossierId: dossierId,
          patientLabel: patientLabel,
          message: _reportGenerationDeferredMessage(error),
          deferred: true,
          occurredAt: DateTime.now(),
        ),
      );
      rethrow;
    }
    // ignore: avoid_print
    print('[sync] PDF reçu (${result.bytes.length} bytes), import local…');
    final fileName = result.fileName;
    final title = fileName.replaceAll(
      RegExp(r'\.pdf$', caseSensitive: false),
      '',
    );

    // DEUX CHEMINS selon que le serveur a sauvegardé le PDF directement
    // dans NocoDB (header X-Saved-Doc-Uuid) ou non. Bug fix 2026-05-11 :
    // avant ce changement, le path différé utilisait TOUJOURS
    // `importDocumentBytes` (qui queue un upload_file op). Pour un PDF
    // de 9 MB, cet upload échouait avec 413 Vercel (body limit 4.5 MB)
    // → le doc restait stuck "en attente" indéfiniment côté iPad. Avec
    // le savedDocUuid, on bypass le ré-upload et on insère direct comme
    // `synced` (le serveur a déjà tout sauvegardé).
    if (result.savedDocUuid != null && result.savedDocUuid!.isNotEmpty) {
      // ignore: avoid_print
      print(
        '[sync] doc déjà en NocoDB (uuid=${result.savedDocUuid}) '
        '→ import remote-only synced (pas de re-upload)',
      );
      await DocumentRepository().importDocumentRemoteOnly(
        patientId: patientId,
        dossierId: dossierId,
        bytes: result.bytes,
        fileName: fileName,
        title: title.isEmpty ? 'Rapport de visite' : title,
        tags: const ['Rapport'],
        remoteUuid: result.savedDocUuid!,
        clientDocumentId: 'doc_report_$dossierId',
      );
    } else {
      // Fallback compat (rare — server-side save échoué) : ancien chemin.
      // localId déterministe par dossier → REPLACE plutôt que créer un
      // nouveau doc à chaque retry de l'op `report_generation`. Sans
      // ça, un retry créait une nouvelle ligne `documents` à chaque
      // fois (15 documents observés pour 1 click — bug reporté
      // 2026-04-30). Cf. `importDocumentBytes` qui gère le replace +
      // la préservation des annotations.
      await DocumentRepository().importDocumentBytes(
        patientId: patientId,
        dossierId: dossierId,
        bytes: result.bytes,
        fileName: fileName,
        title: title.isEmpty ? 'Rapport de visite' : title,
        tags: const ['Rapport'],
        localId: 'doc_report_$dossierId',
      );
    }
    await DocumentRepository().hideObsoleteReportDocuments(
      patientId: patientId,
      dossierId: dossierId,
      keepLocalId: 'doc_report_$dossierId',
    );
    // ignore: avoid_print
    print(
      '[sync] document "Rapport" inséré localement (id=doc_report_$dossierId)',
    );

    // Notifie le succès — l'overlay global affiche le bandeau vert
    // "Rapport ajouté à l'espace Documents (<fileName>)", peu importe
    // l'écran où se trouve l'utilisateur. Fix 2026-05-11 : avant ce
    // changement, la voie différée drainait silencieusement et le PDF
    // apparaissait "en attente" puis "synced" dans Documents sans
    // aucune notification — l'ergo ne savait pas que c'était terminé.
    ReportGenerationService.instance.notifySuccess(
      ReportGenerationSuccess(
        dossierId: dossierId,
        patientLabel: patientLabel,
        fileName: fileName,
        byteSize: result.bytes.length,
        savedDocUuid: result.savedDocUuid,
        completedAt: DateTime.now(),
      ),
    );
  }

  /// Pushes a Contexte de vie update (medical context + autonomy
  /// checklists) with the context row's own revision, never the dossier clock.
  Future<String> _processContexteDeVieOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération contexte de vie non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString();
    final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
    if (dossierId == null || dossierId.isEmpty || updates == null) {
      throw Exception('Payload contexte de vie incomplet');
    }
    final guard = payload['concurrency'];
    if (guard is! Map || !guard.containsKey('reference')) {
      throw ConflictException(
        'La reference propre au contexte de vie doit etre verifiee.',
        remoteData: {'error': 'CONTEXT_REFERENCE_REQUIRED'},
      );
    }
    return _apiClient.updateContext(
      dossierId: await _resolveChildDossierId(dossierId),
      payload: payload,
    );
  }

  /// Push des mesures anthropométriques via `PUT /api/mesures/:dossierId`.
  /// Avant cette méthode, les saisies (taille debout, hauteur d'assise,
  /// profondeur genoux, hauteur coudes) ne quittaient JAMAIS l'iPad —
  /// `upsertMesures` n'enqueueait pas de sync_op.
  Future<String?> _processMesuresOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération mesures non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString();
    final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
    if (dossierId == null || dossierId.isEmpty || updates == null) {
      throw Exception('Payload mesures incomplet');
    }
    // ignore: avoid_print
    print(
      '[sync] PUT /api/mesures/$dossierId '
      'keys=${updates.keys.toList()}',
    );
    final expected = await _expectedVersion(payload, () async => null);
    final remoteId = await _resolveChildDossierId(dossierId);
    final newUpdatedAt = await _apiClient.updateMesures(
      dossierId: remoteId,
      updates: updates,
      expectedUpdatedAt: expected,
      concurrency: (payload['concurrency'] as Map?)?.cast<String, dynamic>(),
    );
    return newUpdatedAt;
  }

  /// Push des observations de synthèse via
  /// `PUT /api/observations/:dossierId`. Alimente les pages 6 et 7 du
  /// rapport PDF (« Projet ou souhait de l'usager », « Résumé des
  /// préconisations », « Observation sur les équipements »).
  Future<String?> _processObservationsOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération observations non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString();
    final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
    if (dossierId == null || dossierId.isEmpty || updates == null) {
      throw Exception('Payload observations incomplet');
    }
    // ignore: avoid_print
    print(
      '[sync] PUT /api/observations/$dossierId '
      'keys=${updates.keys.toList()}',
    );
    final expected = await _expectedVersion(payload, () async => null);
    final remoteId = await _resolveChildDossierId(dossierId);
    final newUpdatedAt = await _apiClient.updateObservations(
      dossierId: remoteId,
      updates: updates,
      expectedUpdatedAt: expected,
      concurrency: (payload['concurrency'] as Map?)?.cast<String, dynamic>(),
    );
    return newUpdatedAt;
  }

  /// Pushes a Diagnostic sanitaires update (salle de bain + WC instances)
  /// via `PUT /api/diagnostic-sanitaires/:dossierId`.
  Future<String?> _processDiagnosticSanitairesOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération diagnostic sanitaires non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString();
    if (dossierId == null || dossierId.isEmpty) {
      throw Exception('Payload diagnostic sanitaires incomplet');
    }
    final updates = payload['updates'] is Map
        ? (payload['updates'] as Map).cast<String, dynamic>()
        : payload;
    final sdb =
        (updates['sdbInstances'] as List?)
            ?.whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList() ??
        const <Map<String, dynamic>>[];
    final wc =
        (updates['wcInstances'] as List?)
            ?.whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList() ??
        const <Map<String, dynamic>>[];
    // ignore: avoid_print
    print(
      '[sync] PUT /api/diagnostic-sanitaires/$dossierId '
      'sdb=${sdb.length} wc=${wc.length}',
    );
    final expected = await _expectedVersion(payload, () async => null);
    final remoteId = await _resolveChildDossierId(dossierId);
    final newUpdatedAt = await _apiClient.updateDiagnosticSanitaires(
      dossierId: remoteId,
      sdbInstances: sdb,
      wcInstances: wc,
      expectedUpdatedAt: expected,
      concurrency: (payload['concurrency'] as Map?)?.cast<String, dynamic>(),
    );
    return newUpdatedAt;
  }

  Future<String> _resolveChildDossierId(String dossierId) async {
    final remoteId = await _syncRepository.resolveRemoteDossierId(dossierId);
    if (remoteId != null) return remoteId;
    if (dossierId.startsWith('local_')) {
      throw TransientRemoteException(
        'Le dossier doit etre synchronise en premier.',
      );
    }
    return dossierId;
  }

  /// Pushes the visit recommendations list (wiki-linked items + notes) via
  /// `PUT /api/visit-recommendations/:dossierId`.
  Future<void> _processVisitRecommendationsOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération visit recommendations non supportée: ${operation.operationType}',
      );
    }
    final dossierId = payload['dossierId']?.toString();
    if (dossierId == null || dossierId.isEmpty) {
      throw Exception('Payload visit recommendations incomplet');
    }
    final envelopeValue =
        payload['envelope'] ??
        (payload.containsKey('protocolVersion') ? payload : null);
    if (envelopeValue is! Map) {
      throw ConflictException(
        'Cette préconisation a été mise en attente par une ancienne version '
        'de l’application. Ouvrez le dossier pour comparer les valeurs.',
      );
    }
    final envelope = envelopeValue.cast<String, dynamic>();
    final items = (envelope['items'] as List?) ?? const [];
    // ignore: avoid_print
    print(
      '[sync] PUT /api/visit-recommendations/$dossierId '
      'count=${items.length}',
    );
    final remoteDossierId = await _resolveChildDossierId(dossierId);
    final result = await _apiClient.updateVisitRecommendations(
      dossierId: remoteDossierId,
      envelope: envelope,
    );
    final revision = result['revision']?.toString();
    if (revision == null || revision.isEmpty) {
      throw TransientRemoteException(
        'Publication des préconisations non confirmée.',
      );
    }
    List<Map<String, dynamic>>? castItems(Object? value) => value is List
        ? value
              .whereType<Map>()
              .map((item) => item.cast<String, dynamic>())
              .toList()
        : null;
    final merged = result['merged'] == true;
    await _syncRepository.storeVisitRecommendationsRemoteRevision(
      dossierId: dossierId,
      revision: revision,
      sentItems: merged ? castItems(items) : null,
      mergedItems: merged ? castItems(result['items']) : null,
    );
  }

  /// Pushes a patient update (beneficiary) to NocoDB via the Express API.
  /// The [payload]'s `patientLocalId` is used to look up the remote ID in
  /// the local `patients` table — if missing, we fall back to the local id
  /// itself since the server accepts either a synthetic id like
  /// `nocodb-beneficiaire-123` or a free-form appBeneficiaryId resolved
  /// via linked records.
  Future<String?> _processPatientOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération patient non supportée: ${operation.operationType}',
      );
    }
    final localId = payload['patientLocalId']?.toString();
    final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
    if (localId == null || localId.isEmpty || updates == null) {
      throw Exception('Payload patient incomplet');
    }
    final remoteId = await _resolveRemotePatientId(localId) ?? localId;
    // Optimistic concurrency (cf. _processContexteDeVieOperation).
    final expected = await _expectedVersion(
      payload,
      () => _readRemoteUpdatedAt(
        table: 'patients',
        idColumn: 'local_id',
        idValue: localId,
      ),
    );
    final updatesWithGuard = <String, dynamic>{
      ...updates,
      if (expected != null) 'expectedUpdatedAt': expected,
      if (payload['concurrency'] is Map) 'concurrency': payload['concurrency'],
    };
    // ignore: avoid_print
    print(
      '[sync] PATCH /api/beneficiaires/$remoteId '
      'updates=${updates.keys.toList()} '
      'expectedUpdatedAt=${expected ?? "null"}',
    );
    final newUpdatedAt = await _apiClient.updateBeneficiary(
      patientId: remoteId,
      updates: updatesWithGuard,
    );
    return newUpdatedAt;
  }

  /// Pushes a housing update to NocoDB. The housing row is resolved to a
  /// beneficiary remote ID by joining `dossiers` and `patients`.
  Future<HousingWriteResult> _processHousingOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération housing non supportée: ${operation.operationType}',
      );
    }
    final dossierLocalId = payload['dossierLocalId']?.toString();
    final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
    if (dossierLocalId == null || dossierLocalId.isEmpty || updates == null) {
      throw Exception('Payload housing incomplet');
    }
    final remoteId =
        await _resolveRemoteBeneficiaryIdFromDossier(dossierLocalId) ??
        dossierLocalId;
    // Optimistic concurrency : on s'appuie sur la `housing_local_id`
    // référencée par le dossier pour récupérer le timestamp serveur du
    // logement (le `local_id` du logement est `housing_<dossierId>`).
    final db = await _database.database;
    final dRows = await db.query(
      'dossiers',
      columns: ['housing_local_id'],
      where: 'local_id = ?',
      whereArgs: [dossierLocalId],
      limit: 1,
    );
    final housingLocalId = dRows.isEmpty
        ? null
        : dRows.first['housing_local_id'] as String?;
    final expected = await _expectedVersion(
      payload,
      () async => housingLocalId == null
          ? null
          : await _readRemoteUpdatedAt(
              table: 'housings',
              idColumn: 'local_id',
              idValue: housingLocalId,
            ),
    );
    final updatesWithGuard = <String, dynamic>{
      ...updates,
      if (expected != null) 'expectedUpdatedAt': expected,
      if (payload['concurrency'] is Map) 'concurrency': payload['concurrency'],
    };
    // ignore: avoid_print
    print(
      '[sync] PATCH /api/logements/by-beneficiary/$remoteId '
      'updates=${updates.keys.toList()} '
      'expectedUpdatedAt=${expected ?? "null"}',
    );
    final writeId = (payload['concurrency'] as Map?)?['writeId']?.toString();
    final firstAttempt =
        writeId != null &&
        await HousingVisitHandoff.claim(
          db,
          dossierLocalId,
          payload['housingVisit'],
          writeId,
        );
    try {
      return await _apiClient.updateLogement(
        beneficiaryId: remoteId,
        updates: updatesWithGuard,
      );
    } on ConflictException catch (error) {
      if (firstAttempt &&
          const {
            'SYNC_FIELD_CONFLICT',
            'SYNC_REMOTE_VALUES_REQUIRE_REVIEW',
          }.contains(error.remoteData?['error'])) {
        await HousingVisitHandoff.rejected(db, dossierLocalId, writeId);
      }
      rethrow;
    }
  }

  Future<String?> _resolveRemotePatientId(String localId) async {
    final db = await _database.database;
    final rows = await db.query(
      'patients',
      columns: ['remote_patient_id'],
      where: 'local_id = ?',
      whereArgs: [localId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final remote = rows.first['remote_patient_id'] as String?;
    if (remote == null || remote.isEmpty) return null;
    return remote;
  }

  Future<String?> _resolveRemoteBeneficiaryIdFromDossier(
    String dossierLocalId,
  ) async {
    final db = await _database.database;
    final rows = await db.rawQuery(
      '''
      SELECT p.remote_patient_id
      FROM dossiers d
      INNER JOIN patients p ON p.local_id = d.patient_local_id
      WHERE d.local_id = ?
      LIMIT 1
    ''',
      [dossierLocalId],
    );
    if (rows.isEmpty) return null;
    final remote = rows.first['remote_patient_id'] as String?;
    if (remote == null || remote.isEmpty) return null;
    return remote;
  }

  Future<String?> _processDossierOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType == 'create') {
      final firstName = payload['firstName']?.toString() ?? '';
      final lastName = payload['lastName']?.toString() ?? '';
      final ergoId = payload['ergoId']?.toString() ?? '';
      final dossierLocalId = payload['dossierLocalId']?.toString() ?? '';
      final patientLocalId = payload['patientLocalId']?.toString() ?? '';

      if (lastName.isEmpty) {
        throw Exception('Nom du bénéficiaire obligatoire');
      }

      // GARDE D'IDEMPOTENCE — si la création a déjà abouti côté serveur
      // lors d'un cycle précédent (POST réussi mais réponse perdue : Wi-Fi
      // coupé entre l'écriture NocoDB et la réception côté Flutter →
      // l'op est marquée failed/transient → réhabilitation automatique
      // → re-POST → DUPLICATE), `patients.remote_patient_id` est déjà
      // populé localement. Dans ce cas on saute le POST pour éviter de
      // créer un doublon. C'est la cause racine du bug rapporté
      // « JORIS Try → JORIS BALS enregistré 2× en JORIS ESS » :
      // l'op create rejouait, créait une 2e ligne orpheline, et l'update
      // tapait sur la 2e (la 1ère gardait l'ancien nom).
      if (patientLocalId.isNotEmpty) {
        final existingRemoteId = await _syncRepository.resolveRemotePatientId(
          patientLocalId,
        );
        if (existingRemoteId != null && existingRemoteId.isNotEmpty) {
          // ignore: avoid_print
          print(
            '[sync] dossier:create skip — déjà créé côté serveur '
            '(patientLocalId=$patientLocalId remoteId=$existingRemoteId)',
          );
          return null;
        }
      }

      // Champs admin demandés à la création (CreateBeneficiaryScreen
      // depuis 2026-04-30). Tous optionnels pour rester compat avec
      // les sync_operations héritées d'avant cette date — qui ont
      // juste firstName/lastName/ergoId.
      final natureAccompagnement =
          payload['natureAccompagnement']?.toString() ?? '';
      final numberPeopleRaw = payload['numberPeople'];
      final numberPeople = numberPeopleRaw is num
          ? numberPeopleRaw.toInt()
          : (numberPeopleRaw is String ? int.tryParse(numberPeopleRaw) : null);
      final fiscalRevenueRaw = payload['fiscalRevenue'];
      final fiscalRevenue = fiscalRevenueRaw is num
          ? fiscalRevenueRaw.toDouble()
          : (fiscalRevenueRaw is String
                ? double.tryParse(fiscalRevenueRaw)
                : null);
      final address = payload['address']?.toString() ?? '';
      final city = payload['city']?.toString() ?? '';
      final zipCode = payload['zipCode']?.toString() ?? '';

      final result = await _apiClient.createBeneficiary(
        fields: {
          'firstName': firstName,
          'lastName': lastName,
          'ergoId': ergoId,
          // Clé d'idempotence — le serveur l'utilise pour retrouver une
          // création précédente partiellement aboutie (cf. patch serveur
          // associé dans `server/index.mjs`). Sans cette clé, le serveur
          // n'a aucun moyen de distinguer un retry d'un vrai nouveau dossier.
          if (patientLocalId.isNotEmpty) 'clientLocalId': patientLocalId,
          if (natureAccompagnement.isNotEmpty)
            'natureAccompagnement': natureAccompagnement,
          if (numberPeople != null && numberPeople > 0)
            'numberPeople': numberPeople,
          if (fiscalRevenue != null) 'fiscalRevenue': fiscalRevenue,
          if (address.isNotEmpty) 'address': address,
          if (city.isNotEmpty) 'city': city,
          if (zipCode.isNotEmpty) 'zipCode': zipCode,
        },
      );

      // Store the remote IDs locally so future updates reference them.
      final remotePatientId = result['id']?.toString();
      final remoteDossierId = result['dossierId']?.toString();
      if (remotePatientId == null ||
          remotePatientId.trim().isEmpty ||
          remoteDossierId == null ||
          remoteDossierId.trim().isEmpty) {
        throw TransientRemoteException(
          'Creation response missing remote identities',
        );
      }
      await _syncRepository.storeRemoteIds(
        patientLocalId: patientLocalId,
        remotePatientId: remotePatientId,
        dossierLocalId: dossierLocalId,
        remoteDossierId: remoteDossierId,
      );
      return null;
    }

    if (operation.operationType == 'update') {
      final dossierId = payload['dossierId']?.toString();
      final updates = (payload['updates'] as Map?)?.cast<String, dynamic>();
      if (dossierId == null || dossierId.isEmpty || updates == null) {
        throw Exception('Payload dossier incomplet');
      }
      // Si le `dossierId` est un local_* (= dossier créé offline et
      // pas encore poussé côté serveur), on tente de résoudre le
      // remote_dossier_id (`uuid_source` NocoDB) depuis SQLite. Sans
      // ça, le serveur reçoit `local_…` qu'il ne reconnaît pas et
      // renvoie 404 → "Load failed" côté iPad. Si la résolution
      // échoue (= la création n'a vraiment jamais abouti), on lève
      // une exception transitoire pour que l'op soit retry au
      // prochain cycle (la création a probablement réussi entre-temps).
      String urlDossierId = dossierId;
      if (dossierId.startsWith('local_')) {
        final remote = await _syncRepository.resolveRemoteDossierId(dossierId);
        if (remote != null && remote.isNotEmpty) {
          urlDossierId = remote;
        } else {
          throw TransientRemoteException(
            'Dossier $dossierId pas encore synchronisé — retry au prochain cycle',
          );
        }
      }
      final newUpdatedAt = await _apiClient.updateDossier(
        dossierId: urlDossierId,
        updates: {
          ...updates,
          if (payload.containsKey('concurrency'))
            'expectedUpdatedAt': await _expectedVersion(
              payload,
              () async => null,
            ),
          if (payload['concurrency'] is Map)
            'concurrency': payload['concurrency'],
        },
      );
      return newUpdatedAt;
    }

    if (operation.operationType == 'seed_sync') {
      return null;
    }

    throw Exception(
      'Opération dossier non supportée: ${operation.operationType}',
    );
  }

  Future<void> _processVisitPhotoOrder(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    final patientId = payload['patientLocalId'] as String;
    final db = await _database.database;
    final ids = <String>[];
    for (final id in (payload['orderedDocumentIds'] as List).cast<String>()) {
      final rows = await db.query(
        'documents',
        columns: ['remote_file_path', 'remote_public_url'],
        where: 'local_id = ? AND patient_local_id = ?',
        whereArgs: [id, patientId],
        limit: 1,
      );
      final remoteId = _extractRemoteDocumentIdFromRow(rows.firstOrNull);
      ids.add(remoteId.isNotEmpty ? remoteId : id);
    }
    final revision = await _apiClient.saveVisitPhotoOrder(patientId, {
      ...payload,
      'orderedDocumentIds': ids,
    });
    SyncSessionScope.current?.check();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'sync_operations',
        columns: ['status', 'payload_json'],
        where: 'id = ?',
        whereArgs: [operation.id],
        limit: 1,
      );
      if (rows.isEmpty || rows.single['status'] != 'running') return;
      final current = await OfflineVault.instance.openString(
        rows.single['payload_json'] as String,
      );
      SyncSessionScope.current?.check();
      if (current != operation.payloadJson) return;
      final key =
          'visit_photo_order_revision:${jsonEncode([patientId, payload['categoryTag']])}';
      final stored = await txn.query(
        'kv_store',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [key],
        limit: 1,
      );
      final previous =
          int.tryParse(stored.firstOrNull?['value'] as String? ?? '') ?? 0;
      if (revision <= previous) return;
      await txn.insert('kv_store', {
        'key': key,
        'value': '$revision',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> _processDocumentOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    // Branche `delete_document` : enqueued par
    // `DocumentRepository.deleteDocument` quand le doc avait déjà été
    // poussé sur NocoDB. On envoie un DELETE puis on supprime
    // définitivement la ligne locale (sinon `mergeRemoteDocuments` la
    // laissait avec `pending_delete=1` indéfiniment).
    if (operation.operationType == 'delete_document') {
      final db = await _database.database;
      final uploads = await db.query(
        'sync_operations',
        columns: const ['id'],
        where:
            'entity_type = ? AND entity_local_id = ? '
            'AND operation_type = ? AND status IN (?, ?)',
        whereArgs: [
          'document',
          operation.entityLocalId,
          'upload_file',
          SyncOperationStatus.running.name,
          SyncOperationStatus.pending.name,
        ],
        limit: 1,
      );
      if (uploads.isNotEmpty) {
        throw TransientRemoteException('Document delete waiting for upload');
      }
      final remoteId = payload['remoteDocumentId']?.toString() ?? '';
      if (remoteId.isEmpty) {
        // Pas de remote id → le doc n'a jamais été poussé, on purge
        // simplement le local.
        await _purgeLocalDocument(operation.entityLocalId);
        return;
      }
      await _apiClient.deleteDocument(remoteId);
      await _purgeLocalDocument(operation.entityLocalId);
      return;
    }
    if (operation.operationType == 'update_metadata') {
      await _processDocumentMetadataOperation(operation, payload);
      return;
    }
    if (operation.operationType != 'upload_file') {
      throw Exception(
        'Opération document non supportée: ${operation.operationType}',
      );
    }

    final patientId = payload['patientLocalId']?.toString();
    final documentLocalId = payload['documentLocalId']?.toString();
    final localPath = payload['localPath']?.toString();
    final dataUrl = payload['dataUrl']?.toString();
    final title = payload['title']?.toString() ?? 'Document';
    final rawFileName = payload['fileName']?.toString() ?? 'document.bin';
    final mimeType =
        payload['mimeType']?.toString() ?? 'application/octet-stream';
    final fileName = publicDocumentFileName(
      storedName: rawFileName,
      title: title,
      mimeType: mimeType,
    );
    final tags =
        (payload['tags'] as List?)?.map((tag) => '$tag').toList() ?? [];

    if (patientId == null ||
        documentLocalId == null ||
        patientId.isEmpty ||
        documentLocalId.isEmpty) {
      throw Exception('Payload document incomplet');
    }

    final db = await _database.database;
    final deletedRows = await db.query(
      'documents',
      columns: const ['local_id'],
      where: 'local_id = ? AND pending_delete = 1',
      whereArgs: [documentLocalId],
      limit: 1,
    );
    if (deletedRows.isNotEmpty) return;

    File? file;
    List<int>? bytes;

    if (localPath != null && localPath.isNotEmpty) {
      file = File(await resolveDocumentStoragePath(localPath));
      if (!await file.exists()) {
        throw Exception('Fichier local introuvable: $localPath');
      }
    } else if (dataUrl != null && dataUrl.isNotEmpty) {
      // Web path: bytes stored as a data URL in SQLite. Decode and upload.
      final comma = dataUrl.indexOf(',');
      if (comma < 0) {
        throw Exception('dataUrl malformé (pas de séparateur)');
      }
      bytes = base64Decode(dataUrl.substring(comma + 1));
    } else {
      throw Exception('Payload document: ni localPath ni dataUrl fourni');
    }

    final identityDb = await _database.database;
    var uploadIdentity = await readDocumentUploadIdentity(
      identityDb,
      patientId,
      documentLocalId,
    );
    if (uploadIdentity == null && documentLocalId.startsWith('remote_doc_')) {
      final rows = await identityDb.query(
        'documents',
        columns: ['remote_file_path', 'remote_public_url'],
        where: 'local_id = ? AND patient_local_id = ?',
        whereArgs: [documentLocalId, patientId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('Document local introuvable');
      uploadIdentity = resolveImportedDocumentUploadIdentity(
        await _apiClient.fetchDocuments(patientId),
        rows.single.values.map((value) => value?.toString() ?? ''),
      );
      await storeDocumentUploadIdentity(
        identityDb,
        patientId,
        documentLocalId,
        uploadIdentity,
      );
    }
    final uploaded = await _apiClient.uploadDocument(
      patientId: patientId,
      documentLocalId: uploadIdentity ?? documentLocalId,
      title: title,
      fileName: fileName,
      mimeType: mimeType,
      tags: tags,
      file: file,
      bytes: bytes,
    );

    await _syncRepository.storeDocumentRemoteData(
      operationId: operation.id,
      documentLocalId: operation.entityLocalId,
      remotePath: uploaded['remotePath']?.toString() ?? '',
      publicUrl: uploaded['publicUrl']?.toString() ?? '',
    );
  }

  Future<void> _processDocumentMetadataOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    final documentLocalId =
        payload['documentLocalId']?.toString() ?? operation.entityLocalId;
    final payloadRemoteDocumentId =
        payload['remoteDocumentId']?.toString() ?? '';
    final title = payload['title']?.toString() ?? 'Document';
    final tags =
        (payload['tags'] as List?)?.map((tag) => '$tag').toList() ?? [];

    final db = await _database.database;
    final uploadRows = await db.query(
      'sync_operations',
      columns: const ['id'],
      where:
          'entity_type = ? AND entity_local_id = ? '
          'AND operation_type = ? AND status IN (?, ?, ?)',
      whereArgs: [
        'document',
        documentLocalId,
        'upload_file',
        SyncOperationStatus.pending.name,
        SyncOperationStatus.running.name,
        SyncOperationStatus.failed.name,
      ],
      limit: 1,
    );
    if (uploadRows.isNotEmpty) {
      throw TransientRemoteException(
        'Document metadata waiting for upload_file',
      );
    }

    final documentRows = await db.query(
      'documents',
      columns: const [
        'local_id',
        'local_file_path',
        'local_file_data_url',
        'remote_file_path',
        'remote_public_url',
      ],
      where: 'local_id = ? AND pending_delete = 0',
      whereArgs: [documentLocalId],
      limit: 1,
    );
    final documentRow = documentRows.isNotEmpty ? documentRows.first : null;
    final rowRemoteDocumentId = _extractRemoteDocumentIdFromRow(documentRow);
    final remoteDocumentId = _isLocalDocumentId(payloadRemoteDocumentId)
        ? rowRemoteDocumentId
        : (payloadRemoteDocumentId.isNotEmpty
              ? payloadRemoteDocumentId
              : rowRemoteDocumentId);
    final hasRemoteBinding = _documentHasRemoteBinding(
      localId: documentLocalId,
      remoteDocumentId: remoteDocumentId,
      row: documentRow,
    );
    final hasLocalBytes = _documentHasLocalBytes(documentRow);

    // Un switch "afficher le titre dans le PDF" peut viser une photo
    // encore uniquement locale. Dans ce cas le serveur ne connaît pas
    // `doc_...` et PATCH /api/documents/<doc_...> renvoie 404. La
    // donnée est déjà persistée localement et injectée au PDF avec les
    // assets inline : ne pas transformer ce cas sain en bandeau rouge.
    if (!hasRemoteBinding && hasLocalBytes) {
      return;
    }
    if (remoteDocumentId.isEmpty && _isLocalDocumentId(documentLocalId)) {
      return;
    }

    final apiDocumentId = remoteDocumentId.isNotEmpty
        ? remoteDocumentId
        : documentLocalId;
    try {
      await _apiClient.updateDocumentMetadata(
        documentId: apiDocumentId,
        title: title,
        tags: tags,
      );
    } catch (error) {
      final isRemoteNotFound = error.toString().contains('(404)');
      if (isRemoteNotFound && hasLocalBytes && !hasRemoteBinding) {
        return;
      }
      rethrow;
    }
  }

  bool _documentHasRemoteBinding({
    required String localId,
    required String remoteDocumentId,
    required Map<String, Object?>? row,
  }) {
    final remotePath = (row?['remote_file_path'] as String?)?.trim() ?? '';
    final remoteUrl = (row?['remote_public_url'] as String?)?.trim() ?? '';
    if (remotePath.isNotEmpty || remoteUrl.isNotEmpty) return true;
    if (localId.startsWith('remote_doc_')) return true;
    return remoteDocumentId.isNotEmpty && !remoteDocumentId.startsWith('doc_');
  }

  bool _isLocalDocumentId(String value) => value.startsWith('doc_');

  String _extractRemoteDocumentIdFromRow(Map<String, Object?>? row) {
    if (row == null) return '';
    final candidates = [
      (row['remote_file_path'] as String?) ?? '',
      (row['remote_public_url'] as String?) ?? '',
    ];
    for (final raw in candidates) {
      final match = RegExp(
        r'/mobile-documents/([^/]+)/content',
      ).firstMatch(raw);
      if (match != null) {
        return Uri.decodeComponent(match.group(1) ?? '');
      }
    }
    return '';
  }

  bool _documentHasLocalBytes(Map<String, Object?>? row) {
    if (row == null) return false;
    final localPath = (row['local_file_path'] as String?)?.trim() ?? '';
    final dataUrl = (row['local_file_data_url'] as String?)?.trim() ?? '';
    return localPath.isNotEmpty || dataUrl.isNotEmpty;
  }

  /// Supprime définitivement la ligne `documents` locale après que
  /// `DELETE /api/documents/<id>` a réussi côté serveur. Avant ce helper,
  /// `pending_delete=1` restait indéfiniment dans la DB et au prochain
  /// `mergeRemoteDocuments` le doc pouvait soit être ressuscité (si
  /// encore présent côté serveur faute de DELETE), soit rester en
  /// purgatoire local.
  Future<void> _purgeLocalDocument(String localId) async {
    if (localId.isEmpty) return;
    final db = await _database.database;
    await db.delete('documents', where: 'local_id = ?', whereArgs: [localId]);
  }

  /// Pushes a wiki item create/update. For `create`, the local row was
  /// inserted with a temporary `local_draft_*` id — after the remote call
  /// returns, we swap the local id for the server-assigned one so future
  /// edits go through `update` instead of `create`. The pending image data
  /// URL column is cleared on success so it's not re-uploaded.
  Future<bool> _processWikiItemOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    final db = await _database.database;
    final imageDataUrl = payload['imageDataUrl']?.toString() ?? '';

    if (operation.operationType == 'create') {
      final title = payload['title']?.toString() ?? '';
      final description = payload['description']?.toString() ?? '';
      final category = payload['category']?.toString() ?? '';
      final tags =
          (payload['tags'] as List?)?.map((t) => t.toString()).toList() ??
          const <String>[];

      if (title.isEmpty) throw Exception('Titre wiki obligatoire');

      final saved = await _apiClient.createWikiItem(
        // The operation id is persisted before network I/O and remains
        // unchanged across retries/restarts, including legacy queued drafts.
        clientMutationId: operation.id,
        title: title,
        description: description,
        category: category,
        tags: tags,
        imageUrl: payload['imageUrl']?.toString() ?? '',
        imageDataUrl: imageDataUrl,
      );
      SyncSessionScope.current?.check();
      return commitWikiSyncResponse(
        database: db,
        operation: operation,
        saved: saved,
        remapReferences: _remapWikiReferences,
        validateSession: SyncSessionScope.current?.check,
      );
    }

    if (operation.operationType == 'update') {
      final itemId = payload['itemId']?.toString() ?? operation.entityLocalId;
      final title = payload['title']?.toString() ?? '';
      final description = payload['description']?.toString() ?? '';
      final category = payload['category']?.toString() ?? '';
      final tags =
          (payload['tags'] as List?)?.map((t) => t.toString()).toList() ??
          const <String>[];

      final saved = await _apiClient.updateWikiItem(
        itemId: itemId,
        item: WikiItem(
          id: itemId,
          title: title,
          description: description,
          imageUrl: payload['imageUrl']?.toString() ?? '',
          tags: tags,
          category: category,
          createdAt: payload['createdAt']?.toString() ?? '',
          updatedAt: payload['updatedAt']?.toString() ?? '',
        ),
        imageDataUrl: imageDataUrl.isEmpty ? null : imageDataUrl,
      );
      SyncSessionScope.current?.check();
      return commitWikiSyncResponse(
        database: db,
        operation: operation,
        saved: saved,
        remapReferences: _remapWikiReferences,
        validateSession: SyncSessionScope.current?.check,
      );
    }

    if (operation.operationType == 'delete') {
      final itemId = payload['itemId']?.toString() ?? operation.entityLocalId;
      if (itemId.isEmpty) throw StateError('Missing wiki deletion identity');
      await _apiClient.deleteWikiItem(itemId);
      SyncSessionScope.current?.check();
      return commitWikiSyncResponse(
        database: db,
        operation: operation,
        remapReferences: _remapWikiReferences,
        validateSession: SyncSessionScope.current?.check,
      );
    }

    throw Exception(
      'Opération wiki_item non supportée: ${operation.operationType}',
    );
  }

  Future<void> _remapWikiReferences(
    Transaction txn,
    String oldId,
    String newId,
  ) async {
    await remapVisitRecommendationReferencesInTransaction(txn, oldId, newId);
  }

  /// Pushes a retirement fund update. The fund payload comes fully serialized
  /// from the repository.
  Future<void> _processRetirementFundOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'update') {
      throw Exception(
        'Opération retirement_fund non supportée: ${operation.operationType}',
      );
    }
    final fundId = payload['fundId']?.toString() ?? operation.entityLocalId;
    final fundMap = (payload['fund'] as Map?)?.cast<String, dynamic>();
    if (fundMap == null) throw Exception('Payload retirement_fund incomplet');

    final fund = RetirementFund(
      id: fundId,
      name: fundMap['name']?.toString() ?? '',
      phone: fundMap['phone']?.toString() ?? '',
      audience: fundMap['audience']?.toString() ?? '',
      requestMethod: fundMap['requestMethod']?.toString() ?? '',
      requestDelay: fundMap['requestDelay']?.toString() ?? '',
      aidAmount: fundMap['aidAmount']?.toString() ?? '',
      therapistNote: fundMap['therapistNote']?.toString() ?? '',
      website: fundMap['website']?.toString() ?? '',
      logoUrl: fundMap['logoUrl']?.toString() ?? '',
    );

    final saved = await _apiClient.updateRetirementFund(
      fundId: fundId,
      fund: fund,
    );

    final db = await _database.database;
    final now = DateTime.now().toIso8601String();
    await db.update(
      'retirement_funds',
      {
        'name': saved.name,
        'phone': saved.phone,
        'audience': saved.audience,
        'request_method': saved.requestMethod,
        'request_delay': saved.requestDelay,
        'aid_amount': saved.aidAmount,
        'therapist_note': saved.therapistNote,
        'website': saved.website,
        'logo_url': saved.logoUrl,
        'last_edited_at': saved.lastEditedAt,
        'last_synced_at': now,
        'pending_logo_data_url': null,
        'sync_state': SyncState.synced.name,
      },
      where: 'id = ?',
      whereArgs: [fundId],
    );
  }

  /// Admin access mutations are no longer generated by the app (the page
  /// was removed — everything is managed directly on NocoDB to avoid sync
  /// conflicts). Any leftover `access_member` operation in the queue from
  /// a previous app version is silently marked complete so the engine
  /// doesn't retry it forever.
  Future<void> _processAccessMemberOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    // Intentionally empty — treated as a successful no-op.
    return;
  }

  /// Pushes a profile photo upload. The local row keeps its SQLite-encoded
  /// data URL until the server returns the resolved public URL.
  Future<void> _processProfilePhotoOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'upload') {
      throw Exception(
        'Opération profile_photo non supportée: ${operation.operationType}',
      );
    }
    final userLocalId =
        payload['userLocalId']?.toString() ?? operation.entityLocalId;
    final dataUrl = payload['imageDataUrl']?.toString() ?? '';
    if (dataUrl.isEmpty) throw Exception('Payload profile_photo incomplet');

    final photoUrl = await _apiClient.uploadProfilePhoto(dataUrl);

    final db = await _database.database;
    await db.update(
      'app_users',
      {
        'profile_photo_url': photoUrl,
        'pending_photo_data_url': null,
        'sync_state': SyncState.synced.name,
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'local_id = ?',
      whereArgs: [userLocalId],
    );
  }

  Future<Map<String, dynamic>?> _processNotePageOperation(
    SyncOperation operation,
    Map<String, dynamic> payload,
  ) async {
    if (operation.operationType != 'upsert') {
      throw Exception(
        'Opération note non supportée: ${operation.operationType}',
      );
    }

    final patientId = payload['patientLocalId']?.toString();
    final tabKey = payload['tabKey']?.toString();
    final drawingJson = payload['drawingJson']?.toString();
    final pageNumberRaw = payload['pageNumber'];
    final pageNumber = pageNumberRaw is num
        ? pageNumberRaw.toInt()
        : int.tryParse('$pageNumberRaw');

    if (patientId == null ||
        tabKey == null ||
        drawingJson == null ||
        patientId.isEmpty ||
        tabKey.isEmpty ||
        pageNumber == null) {
      throw Exception('Payload note incomplet');
    }

    // Déduire scopeType depuis tabKey (parité React) :
    //  - tabs du relevé de visite → 'visit_report'
    //  - onglet Plans → 'visit_grid'
    //  - tout le reste (notes rapides du dossier, etc.) → 'dossier_detail'
    const visitReportTabs = {
      'Bénéficiaire',
      'Contexte de vie',
      'Mesures',
      'Accessibilité',
      'Salle de bain',
      'WC',
      'Préconisations',
    };
    final scopeTypeFromPayload = payload['scopeType']?.toString();
    final scopeIdFromPayload = payload['scopeId']?.toString();
    final scopeType = scopeTypeFromPayload?.isNotEmpty == true
        ? scopeTypeFromPayload!
        : (tabKey == 'Plans'
              ? 'visit_grid'
              : visitReportTabs.contains(tabKey)
              ? 'visit_report'
              : 'dossier_detail');
    final scopeId = scopeIdFromPayload?.isNotEmpty == true
        ? scopeIdFromPayload
        : (payload['dossierId']?.toString() ?? patientId);

    // Les bénéficiaires de seed local (mock) n'existent pas côté NocoDB —
    // on saute la sync pour éviter une boucle d'échecs 404 stériles. Les
    // patients remote ont un id de la forme "nocodb-beneficiaire-<n>" ou un
    // UUID ; les mocks locaux ont des id courts comme "p1", "p2", etc.
    final looksRemote =
        patientId.startsWith('nocodb-') ||
        patientId.contains('-') && patientId.length > 20;
    if (!looksRemote) {
      // On ne fait rien — l'opération est considérée comme traitée.
      return null;
    }

    // Phase d'un dessin Plans (avant / apres / null) — saveDrawingJson
    // et setPlanPhase la propagent dans le payload de la sync_op.
    final planPhase = payload['planPhase']?.toString();
    // Aperçu PNG rasterisé du canvas (data URL). Renseigné par
    // `_persistForKey` dans plan_canvas.dart pour alimenter les pages
    // 9/10 du rapport PDF. Optionnel — si absent, le serveur garde la
    // dernière valeur connue.
    final previewDataUrl = payload['previewDataUrl']?.toString();
    final writeId = payload['writeId']?.toString();
    if (writeId == null || writeId.isEmpty) {
      throw ConflictException(
        'Cette note a été mise en attente par une ancienne version de '
        'l’application. Ouvrez le dossier pour comparer les valeurs.',
      );
    }
    final expectedRevision = payload['expectedRevision']?.toString();
    Future<Map<String, dynamic>> send(String? targetScopeId) =>
        _apiClient.upsertNotePage(
          // Local note ids (`note_<patient>_<tab>_<page>`) are not the remote
          // `uuid_source`. Once a server revision is known, address the note by
          // its canonical composite key so an existing remote row is updated
          // instead of being reported missing on the first genuine edit.
          notePageId: expectedRevision == null ? operation.entityLocalId : '',
          patientId: patientId,
          tabKey: tabKey,
          pageNumber: pageNumber,
          drawingJson: drawingJson,
          textContent: payload['textContent']?.toString(),
          scopeType: scopeType,
          scopeId: targetScopeId,
          planPhase: (planPhase == 'avant' || planPhase == 'apres')
              ? planPhase
              : null,
          previewDataUrl: previewDataUrl,
          expectedRevision: expectedRevision,
          writeId: writeId,
        );

    try {
      return await send(scopeId);
    } on ConflictException catch (error) {
      // Older reads discarded the remote scope. Repair only the
      // observed legacy alias, with the SAME revision and write id. A real
      // revision conflict, ambiguous page or changed dossier stays blocked.
      if (error.remoteData?['error'] != 'NOTE_PAGE_RECORD_MISSING' ||
          expectedRevision == null ||
          scopeId != payload['dossierId'] ||
          scopeId == patientId ||
          (payload['subTabKey']?.toString().isNotEmpty ?? false)) {
        rethrow;
      }
      final legacy = await _apiClient.findLegacyNoteForRevision(
        patientId: patientId,
        dossierId: scopeId!,
        scopeType: scopeType,
        tabKey: tabKey,
        pageNumber: pageNumber,
        expectedRevision: expectedRevision,
        writeId: writeId,
      );
      if (legacy == null) rethrow;
      return send(patientId);
    }
  }
}

class SyncRunResult {
  final int pushedOperations;
  final int failedOperations;
  final int deferredOperations;
  final int conflictCount;
  final String message;

  const SyncRunResult({
    required this.pushedOperations,
    required this.failedOperations,
    this.deferredOperations = 0,
    this.conflictCount = 0,
    required this.message,
  });
}

class _GroupResult {
  final int pushed;
  final int failed;
  final int deferred;
  final int conflicts;
  final List<String> failures;

  const _GroupResult({
    required this.pushed,
    required this.failed,
    required this.deferred,
    this.conflicts = 0,
    required this.failures,
  });
}

import 'dart:async';
import 'note_legacy_identity.dart';
import 'dart:convert';
import 'context_sync_protocol.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show kIsWeb;

import '../models/sync_archive_entry.dart';
import '../models/types.dart';
import 'app_config.dart';
import 'server_clock.dart';
import 'document_repository.dart' show InlineDocumentBytes, InlineDocumentOrder;
import 'note_repository.dart' show InlinePlanBytes;
import 'app_error_log.dart';

class NotePageReadException implements Exception {
  const NotePageReadException(this.statusCode);
  final int statusCode;
  @override
  String toString() => 'Remote note fetch failed ($statusCode)';
}

class SyncSessionScope {
  SyncSessionScope()
    : epoch = AppConfig.sessionEpoch,
      token = AppConfig.appSessionToken;
  final int epoch;
  final String token;
  static final _key = Object();
  static SyncSessionScope? get current =>
      Zone.current[_key] as SyncSessionScope?;
  bool get isCurrent => epoch == AppConfig.sessionEpoch;
  void check() {
    if (!isCurrent) {
      throw TransientRemoteException('Session changed; queued work retained');
    }
  }

  Future<T> run<T>(Future<T> Function() action) =>
      runZoned(action, zoneValues: {_key: this});
  static String get requestToken {
    final scope = current;
    scope?.check();
    return scope?.token ?? AppConfig.appSessionToken;
  }
}

class _AuthAwareHttpClient extends http.BaseClient {
  _AuthAwareHttpClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final scope = SyncSessionScope.current ?? SyncSessionScope();
    scope.check();
    final sentToken = request.headers['X-App-Session'];
    if (sentToken != null && sentToken != scope.token) {
      throw TransientRemoteException('Session changed before request');
    }
    final response = await _inner.send(request);
    if (!scope.isCurrent) {
      await response.stream.listen((_) {}).cancel();
      scope.check();
    }
    final token = request.headers['X-App-Session']?.trim() ?? '';
    final isAuthenticatedRequest = token.isNotEmpty;
    final path = request.url.path;
    final isAuthEndpoint =
        path.endsWith('/api/auth/login') ||
        path.endsWith('/api/auth/refresh') ||
        path.endsWith('/api/auth/session');
    if (isAuthenticatedRequest &&
        !isAuthEndpoint &&
        response.statusCode == 401) {
      unawaited(AppConfig.notifyUnauthorized());
    }
    Stream<List<int>> guardedBody() async* {
      await for (final chunk in response.stream) {
        scope.check();
        yield chunk;
      }
      scope.check();
    }

    return http.StreamedResponse(
      guardedBody(),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() {
    _inner.close();
  }
}

/// Thrown when the server returns HTTP 409, indicating the remote record was
/// modified since the client last fetched it.
class ConflictException implements Exception {
  final String message;
  final Map<String, dynamic>? remoteData;

  ConflictException(this.message, {this.remoteData});

  @override
  String toString() => 'ConflictException: $message';
}

/// Erreur transitoire : timeout réseau, déconnexion, 5xx serveur, etc.
/// L'opération locale doit être retentée en silence (la sync engine la
/// repasse en "pending" sans afficher de bandeau rouge à l'utilisateur).
/// Les vraies erreurs fonctionnelles (400/401/403/404) restent des
/// Exception génériques → marquées `failed` et remontées à l'utilisateur.
class TransientRemoteException implements Exception {
  final String message;
  final int? statusCode;

  TransientRemoteException(this.message, {this.statusCode});

  @override
  String toString() => 'TransientRemoteException: $message';
}

class HousingWriteResult {
  const HousingWriteResult({required this.id, required this.updatedAt});

  final String id;
  final String updatedAt;
}

/// Résultat d'une tentative de login distant. 3 états :
///   - [success] : serveur a accepté + retourné un token JWT.
///   - [rejected] : serveur a explicitement rejeté (401/403). Le caller
///     NE doit PAS tenter le fallback local — l'admin a probablement
///     changé le password et l'ancien hash local doit être invalidé.
///   - [unreachable] : pas de réponse (timeout, 5xx, DNS error, etc.).
///     Le caller peut tomber sur le hash local pour usage offline.
class RemoteLoginResult {
  final String? token;
  final String? refreshToken;
  final bool rejected;

  const RemoteLoginResult._({
    this.token,
    this.refreshToken,
    required this.rejected,
  });
  const RemoteLoginResult.success(String token, {String? refreshToken})
    : this._(token: token, refreshToken: refreshToken, rejected: false);
  const RemoteLoginResult.rejected()
    : this._(token: null, refreshToken: null, rejected: true);
  const RemoteLoginResult.unreachable()
    : this._(token: null, refreshToken: null, rejected: false);

  bool get isSuccess => token != null && !rejected;
  bool get isUnreachable => token == null && !rejected;
}

/// Statut d'un token de session vis-à-vis du serveur. Utilisé par
/// `validateSessionToken()` pour distinguer un rejet explicite (re-login
/// nécessaire) d'une simple panne réseau (rester offline en attendant).
enum SessionTokenStatus { valid, rejected, unreachable }

/// True si l'erreur réseau sous-jacente doit être considérée comme
/// transitoire (retry silencieux plutôt qu'échec remonté à l'UI).
bool _isTransientNetworkError(Object error) =>
    error is TimeoutException ||
    error is SocketException ||
    error is HandshakeException ||
    error is HttpException ||
    error is http.ClientException;

/// Exécute [request] en convertissant les erreurs réseau bas niveau
/// (timeout, socket, http) en [TransientRemoteException]. Les 5xx sont
/// transformés avant le check de statut, les 4xx restent des Exception
/// standards.
String _noteDiagnosticSuffix(http.Response response) {
  String? requestId;
  String? code;
  try {
    final body = jsonDecode(response.body);
    if (body is Map) {
      requestId = body['requestId']?.toString();
      code = body['error']?.toString();
    }
  } catch (error, stack) {
    logSwallowedError('nocodb_api_client._noteDiagnosticSuffix', error, stack);
  }
  requestId ??= response.headers['x-request-id'];
  final safeRequest =
      requestId != null && RegExp(r'^[a-fA-F0-9-]{36}$').hasMatch(requestId);
  final safeCode =
      code != null && RegExp(r'^[A-Z][A-Z0-9_]{1,95}$').hasMatch(code);
  return '${safeCode ? ' code=$code' : ''}${safeRequest ? ' requestId=$requestId' : ''}';
}

/// True quand la réponse ne vient manifestement pas de l'API : une page
/// HTML (portail captif d'un Wi-Fi public, page d'erreur d'un proxy) ou
/// une redirection vers un autre site. L'API ne renvoie jamais de HTML
/// et ne redirige jamais ses routes.
bool isForeignNetworkResponse(http.Response response) {
  final status = response.statusCode;
  if (status >= 300 && status < 400) return true;
  final contentType = (response.headers['content-type'] ?? '').toLowerCase();
  if (contentType.contains('text/html')) return true;
  final head = response.body.trimLeft();
  final prefix = head.length > 64 ? head.substring(0, 64) : head;
  final lower = prefix.toLowerCase();
  return lower.startsWith('<!doctype html') || lower.startsWith('<html');
}

Future<http.Response> _runWithTransientGuard(
  String context,
  Future<http.Response> Function() request,
) async {
  try {
    final response = await request();
    if (isForeignNetworkResponse(response)) {
      // Réseau Wi-Fi qui vient de revenir : un portail captif (hôtel,
      // mairie, hôpital) ou un proxy répond à la place de l'API par une
      // page HTML ou une redirection. Ce n'est pas un refus du serveur :
      // l'opération reste en file et repart au prochain cycle, sans
      // bandeau rouge.
      throw TransientRemoteException(
        '$context network error: réponse hors API (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode >= 500) {
      throw TransientRemoteException(
        '$context failed (${response.statusCode})'
        '${context == 'Remote note sync' ? _noteDiagnosticSuffix(response) : ''}',
        statusCode: response.statusCode,
      );
    }
    return response;
  } on TransientRemoteException {
    rethrow;
  } catch (error) {
    if (_isTransientNetworkError(error)) {
      throw TransientRemoteException('$context network error: $error');
    }
    rethrow;
  }
}

class _QueuedJsonMutation {
  _QueuedJsonMutation({
    required this.id,
    required this.method,
    required this.path,
    required this.body,
    required this.session,
  });

  final String id;
  final String method;
  final String path;
  final Map<String, dynamic> body;
  final SyncSessionScope session;
  final Completer<http.Response> completer = Completer<http.Response>();
}

class NocodbApiClient {
  NocodbApiClient({http.Client? client, bool? enableJsonBatching})
    : _client = _AuthAwareHttpClient(client ?? http.Client()),
      // Les tests injectent un MockClient et conservent par défaut les routes
      // unitaires historiques. La production, qui ne fournit pas de client,
      // active automatiquement le regroupement des mutations JSON légères.
      _jsonBatchingEnabled = enableJsonBatching ?? client == null;

  final http.Client _client;
  final bool _jsonBatchingEnabled;
  final List<_QueuedJsonMutation> _jsonMutationQueue = [];
  Timer? _jsonBatchTimer;
  bool _jsonBatchFlushRunning = false;
  int _jsonBatchRequestSequence = 0;

  /// Default timeout for regular JSON requests. Kept short so slow networks
  /// fail fast and the sync engine can retry with backoff instead of hanging.
  static const Duration _defaultTimeout = Duration(seconds: 20);
  static const Duration _jsonBatchTimeout = Duration(seconds: 240);
  static const Duration _jsonBatchWindow = Duration(milliseconds: 30);
  static const int _maxJsonBatchSize = 3;

  /// Longer timeout for multipart uploads (documents), which can legitimately
  /// take longer on mobile networks.
  static const Duration _uploadTimeout = Duration(seconds: 60);

  /// Génération PDF de rapport : aligné sur la limite Vercel function
  /// (300 s = 5 min). Le serveur fait 5 queryAll NocoDB + embed images
  /// + flatten PDF (pdf-lib) — sur une base peuplée + cold start ça
  /// peut largement dépasser 60 s. Avant 2026-05-07 le client timeout
  /// à 60 s coupait la génération ALORS QUE le serveur était encore
  /// en train de répondre → bandeau « TimeoutException after
  /// 0:01:00 » signalé par l'utilisateur. Désormais le client attend
  /// que le serveur finisse (ou que Vercel kill la fonction à 300 s,
  /// auquel cas on récupère une 504 propre).
  static const Duration _reportGenerationTimeout = Duration(seconds: 300);

  String get _baseUrl => AppConfig.apiBaseUrl.replaceAll(RegExp(r'/$'), '');

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    'X-App-Session': SyncSessionScope.requestToken,
  };

  String _pathSegment(String value) => Uri.encodeComponent(value);

  Future<http.Response> _sendJsonMutation({
    required String method,
    required String path,
    required Map<String, dynamic> body,
  }) {
    if (!_jsonBatchingEnabled) {
      final uri = Uri.parse('$_baseUrl$path');
      switch (method) {
        case 'PATCH':
          return _client.patch(uri, headers: _headers, body: jsonEncode(body));
        case 'PUT':
          return _client.put(uri, headers: _headers, body: jsonEncode(body));
        default:
          throw ArgumentError.value(method, 'method', 'Méthode non supportée');
      }
    }

    final mutation = _QueuedJsonMutation(
      id:
          'mobile-${DateTime.now().microsecondsSinceEpoch}-'
          '${_jsonBatchRequestSequence++}',
      method: method,
      path: path,
      body: Map<String, dynamic>.from(body),
      session: SyncSessionScope.current ?? SyncSessionScope(),
    );
    _jsonMutationQueue.add(mutation);

    if (_jsonMutationQueue.length >= _maxJsonBatchSize) {
      _jsonBatchTimer?.cancel();
      _jsonBatchTimer = null;
      unawaited(_flushJsonMutationQueue());
    } else {
      _jsonBatchTimer ??= Timer(_jsonBatchWindow, () {
        _jsonBatchTimer = null;
        unawaited(_flushJsonMutationQueue());
      });
    }

    return mutation.completer.future;
  }

  Future<void> _flushJsonMutationQueue() async {
    if (_jsonBatchFlushRunning) return;
    _jsonBatchFlushRunning = true;
    _jsonBatchTimer?.cancel();
    _jsonBatchTimer = null;

    try {
      while (_jsonMutationQueue.isNotEmpty) {
        final takeCount = _jsonMutationQueue.length < _maxJsonBatchSize
            ? _jsonMutationQueue.length
            : _maxJsonBatchSize;
        final batch = _jsonMutationQueue.sublist(0, takeCount);
        _jsonMutationQueue.removeRange(0, takeCount);

        try {
          for (final mutation in batch) {
            mutation.session.check();
          }
          final outerResponse = await _client
              .post(
                Uri.parse('$_baseUrl/api/sync/batch'),
                headers: _headers,
                body: jsonEncode({
                  'operations': batch
                      .map(
                        (mutation) => {
                          'id': mutation.id,
                          'method': mutation.method,
                          'path': mutation.path,
                          'body': mutation.body,
                        },
                      )
                      .toList(),
                }),
              )
              .timeout(_jsonBatchTimeout);

          if (outerResponse.statusCode < 200 ||
              outerResponse.statusCode >= 300) {
            for (final mutation in batch) {
              if (!mutation.completer.isCompleted) {
                mutation.completer.complete(outerResponse);
              }
            }
            continue;
          }

          final decoded = jsonDecode(outerResponse.body);
          final rawResults = decoded is Map ? decoded['results'] : null;
          if (rawResults is! List) {
            throw const FormatException('Résultats du lot absents');
          }
          final resultsById = <String, Map<String, dynamic>>{};
          for (final rawResult in rawResults) {
            if (rawResult is Map) {
              final result = rawResult.cast<String, dynamic>();
              resultsById[result['id']?.toString() ?? ''] = result;
            }
          }

          for (final mutation in batch) {
            final result = resultsById[mutation.id];
            if (result == null) {
              throw FormatException(
                'Résultat absent pour l’opération ${mutation.id}',
              );
            }
            final status = (result['status'] as num?)?.toInt() ?? 503;
            final responseBody = result['body'];
            if (status == 401) {
              unawaited(AppConfig.notifyUnauthorized());
            }
            mutation.completer.complete(
              http.Response(
                responseBody == null ? '' : jsonEncode(responseBody),
                status,
                headers: {
                  if (result['retryAfter'] != null)
                    'retry-after': result['retryAfter'].toString(),
                  'content-type': 'application/json',
                },
              ),
            );
          }
        } catch (error, stackTrace) {
          for (final mutation in batch) {
            if (!mutation.completer.isCompleted) {
              mutation.completer.completeError(error, stackTrace);
            }
          }
        }

        if (_jsonMutationQueue.isNotEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 75));
        }
      }
    } finally {
      _jsonBatchFlushRunning = false;
      if (_jsonMutationQueue.isNotEmpty) {
        _jsonBatchTimer ??= Timer(_jsonBatchWindow, () {
          _jsonBatchTimer = null;
          unawaited(_flushJsonMutationQueue());
        });
      }
    }
  }

  Future<List<Dossier>> fetchDossiers() async {
    final raw = await fetchDossierPayloads();
    return raw.map(_mapRemoteDossier).toList();
  }

  /// Returns raw dossier payloads as returned by the server, untouched.
  /// Used by the sync pipeline so ALL server-provided fields (including
  /// those that have no Dart model representation — e.g. `cheminement_*`,
  /// `*_rooms_json`) can be persisted directly into SQLite without being
  /// filtered through the Dossier / Patient / Housing model shape.
  Future<List<Map<String, dynamic>>> fetchDossierPayloads() async {
    if (!AppConfig.hasRemoteConfig) throw StateError('Remote config missing');

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/dossiers'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote dossiers fetch failed (${response.statusCode})');
    }

    final payload = jsonDecode(response.body);
    if (payload is! List) {
      throw Exception('Unexpected dossiers payload');
    }
    if (payload.any((item) => item is! Map<String, dynamic>)) {
      throw Exception('Unexpected dossier entry');
    }
    return payload.cast<Map<String, dynamic>>();
  }

  /// Imports a bounded batch of the current profile's Airtable dossiers on the
  /// API server. Airtable credentials never leave the server.
  Future<Map<String, dynamic>> previewCurrentDossiersRefresh() async {
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/airtable/preview-current-dossiers'),
          headers: _headers,
          body: jsonEncode({}),
        )
        .timeout(const Duration(seconds: 120));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Prévisualisation impossible (${response.statusCode})');
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map || payload['data'] is! Map) {
      throw Exception('Prévisualisation invalide');
    }
    return Map<String, dynamic>.from(payload['data'] as Map);
  }

  Future<Map<String, dynamic>> applyCurrentDossiersRefresh(
    String previewId,
    List<String> selectedIds,
  ) async {
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/airtable/apply-current-dossiers'),
          headers: _headers,
          body: jsonEncode({
            'previewId': previewId,
            'selectedIds': selectedIds,
          }),
        )
        .timeout(const Duration(seconds: 120));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Actualisation impossible (${response.statusCode})');
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map || payload['data'] is! Map) {
      throw Exception('Réponse d’actualisation invalide');
    }
    return Map<String, dynamic>.from(payload['data'] as Map);
  }

  Future<Map<String, dynamic>> syncCurrentCoralieDossiers() async {
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/airtable/sync-current-dossiers'),
          headers: _headers,
          body: jsonEncode({'enhancedWeb': kIsWeb}),
        )
        .timeout(const Duration(seconds: 120));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Actualisation Airtable impossible (${response.statusCode})',
      );
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map || payload['data'] is! Map) {
      throw Exception('Réponse Airtable invalide');
    }
    return Map<String, dynamic>.from(payload['data'] as Map);
  }

  Future<Map<String, dynamic>> importCurrentCoralieNotes() async {
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/airtable/import-current-notes'),
          headers: _headers,
          body: jsonEncode({'enhancedWeb': kIsWeb}),
        )
        .timeout(const Duration(seconds: 120));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Import des notes Airtable impossible (${response.statusCode})',
      );
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map || payload['data'] is! Map) {
      throw Exception('Réponse des notes Airtable invalide');
    }
    return Map<String, dynamic>.from(payload['data'] as Map);
  }

  /// Create a new beneficiary on the server. The server automatically creates
  /// the associated dossier and housing records.
  /// Returns `{ id: remotePatientId, dossierId: remoteDossierId }`.
  ///
  /// Wrappé dans `_runWithTransientGuard` + `.timeout(_defaultTimeout)` :
  /// avant ce wrap, un timeout système ou une déconnexion Wi-Fi APRÈS
  /// que NocoDB ait inséré la ligne mais AVANT la réception de la
  /// réponse → l'op était marquée `failed` puis automatiquement
  /// réhabilitée par `rehabilitateTransientFailures` (le pattern
  /// `ClientException` matchait) → POST rejoué à l'aveugle → 2e ligne
  /// dans NocoDB. Maintenant : 5xx + timeout + erreur réseau remontent
  /// en `TransientRemoteException` qui passe par `markTransientFailure`
  /// (pas de bandeau rouge, retry au cycle suivant) ; la garde
  /// d'idempotence côté `_processDossierOperation` skip le 2e POST si
  /// le 1er a abouti.
  Future<Map<String, dynamic>> createBeneficiary({
    required Map<String, dynamic> fields,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _runWithTransientGuard(
      'Remote beneficiary creation',
      () => _client
          .post(
            Uri.parse('$_baseUrl/api/beneficiaires'),
            headers: _headers,
            body: jsonEncode(fields),
          )
          .timeout(_defaultTimeout),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote beneficiary creation failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return data;
  }

  /// Retourne le nouvel `updatedAt` du dossier après PATCH (renvoyé par
  /// le serveur depuis le fix 2026-05-13). Permet au caller de
  /// rafraîchir `dossiers.remote_updated_at` en local et d'éviter qu'une
  /// édition consécutive (avant le prochain pull) tombe sur un 409.
  /// Une confirmation sans version valide reste en attente de reprise.
  Future<String?> updateDossier({
    required String dossierId,
    required Map<String, dynamic> updates,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    // Wrappé dans `_runWithTransientGuard` : Safari iOS / iPad PWA
    // émet régulièrement une `http.ClientException: Load failed` sur
    // les hoquets réseau (cellulaire qui flap, mise en veille du
    // navigateur, cold start Vercel un peu long…). Sans le guard, ces
    // erreurs étaient remontées à l'UI en bandeau rouge "Synchronisation
    // en échec" alors qu'elles auraient dû être rejouées silencieusement.
    // Avec le guard, ClientException → TransientRemoteException → l'op
    // reste en queue, retry au prochain cycle (rapporté 2026-05-04 —
    // toggle « Création mandat » bloqué malgré le serveur fonctionnel).
    //
    // Timeout aussi étendu à 60s : cold start Vercel + queryAll
    // TABLES.dossiers + updateRecord peut atteindre 25-40s sur une
    // base bien peuplée.
    final response = await _runWithTransientGuard(
      'Remote dossier update',
      () => _sendJsonMutation(
        method: 'PATCH',
        path: '/api/dossiers/${_pathSegment(dossierId)}',
        body: updates,
      ).timeout(_jsonBatchTimeout),
    );

    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        final body = jsonDecode(response.body) as Map<String, dynamic>;
        remoteData = body;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateDossier', error, stack);
      }
      throw ConflictException(
        'Conflit de modification sur le dossier $dossierId',
        remoteData: remoteData,
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote dossier update failed (${response.statusCode})');
    }
    try {
      final body = jsonDecode(response.body);
      if (body is Map) {
        final data = body['data'];
        if (data is Map) {
          final v = data['updatedAt'];
          if (v is String && _isChildTimestamp(v)) return v;
        }
      }
    } catch (_) {
      // Keep the exact queued mutation until the server confirms its version.
    }
    throw TransientRemoteException(
      'Dossier write unconfirmed: missing valid updatedAt',
    );
  }

  /// PATCH /api/beneficiaires/:patientId — updates a beneficiary record.
  /// The [patientId] is the remote/app beneficiary ID (not the SQLite
  /// local_id). Payload uses camelCase keys (firstName, lastName,
  /// trustedPerson: {name, phone, email}, etc.); the server maps them to
  /// NocoDB column names.
  ///
  /// Sur 409 (conflit d'optimistic concurrency : la version distante a
  /// été modifiée depuis le dernier fetch local) on lève
  /// [ConflictException] plutôt qu'une [Exception] générique, pour que
  /// `nocodb_sync_service` route l'op vers `markConflict` au lieu de
  /// `markFailed`. Cohérence avec `updateDossier` / `updateMesures` /
  /// `updateObservations` qui font déjà ça.
  /// Retourne le nouvel `updatedAt` du bénéficiaire après PATCH (renvoyé
  /// par le serveur depuis le fix 2026-05-13). Permet au caller de
  /// rafraîchir `patients.remote_updated_at` en local et d'éviter qu'une
  /// édition consécutive (avant le prochain pull) tombe sur un 409.
  /// Une confirmation sans version valide reste en attente de reprise.
  Future<String?> updateBeneficiary({
    required String patientId,
    required Map<String, dynamic> updates,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    // Wrappé dans `_runWithTransientGuard` (cf. updateDossier) — les
    // ClientException "Load failed" iPad sont reclassées en transitoires
    // et rejouées silencieusement au prochain cycle de sync.
    //
    // Timeout 60s (vs 20s default) — l'endpoint serveur fait plusieurs
    // queryAll (références communes/EPCI/caisses/situations…) avant
    // de pouvoir mapper les updates.
    final response = await _runWithTransientGuard(
      'Remote beneficiary update',
      () => _sendJsonMutation(
        method: 'PATCH',
        path: '/api/beneficiaires/${_pathSegment(patientId)}',
        body: updates,
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateBeneficiary', error, stack);
      }
      throw ConflictException(
        'Conflit de modification sur le bénéficiaire $patientId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote beneficiary update failed (${response.statusCode}): ${response.body}',
      );
    }
    try {
      final body = jsonDecode(response.body);
      if (body is Map) {
        final data = body['data'];
        if (data is Map) {
          final v = data['updatedAt'];
          if (v is String && _isChildTimestamp(v)) return v;
        }
      }
    } catch (_) {
      // Keep the exact queued mutation until the server confirms its version.
    }
    throw TransientRemoteException(
      'Beneficiary write unconfirmed: missing valid updatedAt',
    );
  }

  /// PATCH /api/logements/by-beneficiary/:beneficiaryId — updates a housing
  /// record linked to the given beneficiary.
  ///
  /// Idem [updateBeneficiary] : sur 409 on lève [ConflictException]
  /// pour que la sync engine route vers `markConflict`.
  Future<HousingWriteResult> updateLogement({
    required String beneficiaryId,
    required Map<String, dynamic> updates,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    // Wrappé dans `_runWithTransientGuard` (cf. updateDossier) — les
    // ClientException "Load failed" iPad sont reclassées en transitoires.
    // L'endpoint serveur fait plusieurs queryAll (bénéficiaires, logements,
    // type_logement, porte_garage, portail, dossiers) avant de pouvoir
    // mapper les updates, d'où le timeout 60s comme pour les autres
    // endpoints d'écriture lourds.
    final response = await _runWithTransientGuard(
      'Remote logement update',
      () => _sendJsonMutation(
        method: 'PATCH',
        path: '/api/logements/by-beneficiary/${_pathSegment(beneficiaryId)}',
        body: updates,
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateLogement', error, stack);
      }
      throw ConflictException(
        'Conflit de modification sur le logement du bénéficiaire $beneficiaryId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote logement update failed (${response.statusCode}): ${response.body}',
      );
    }
    // Fix 2026-05-13 : extraire le nouveau `updatedAt` renvoyé par le
    // serveur pour que `_processHousingOperation` puisse l'écrire en
    // SQLite local. Sans ça, le prochain save lit l'ancien
    // `remote_updated_at` (figé) → 409 conflit garanti → retry
    // force-local bruyant à chaque save. Symptôme reporté
    // 2026-05-13 : « 4 saves Accessibilité = 8 PATCH (1 fail + 1 retry
    // chacun) ».
    try {
      final body = jsonDecode(response.body);
      if (body is Map) {
        final data = body['data'];
        if (data is Map) {
          final id = data['id'];
          final v = data['updatedAt'];
          if (id is String &&
              id.trim().isNotEmpty &&
              v is String &&
              _isChildTimestamp(v)) {
            return HousingWriteResult(id: id, updatedAt: v);
          }
        }
      }
    } catch (_) {
      // Keep the exact queued mutation until the server confirms its version.
    }
    throw TransientRemoteException(
      'Housing write unconfirmed: missing valid id or updatedAt',
    );
  }

  Future<String> updateContext({
    required String dossierId,
    required Map<String, dynamic> payload,
  }) async {
    final response = await _runWithTransientGuard(
      'Context update',
      () => _sendJsonMutation(
        method: 'PUT',
        path: '/api/contextes/${_pathSegment(dossierId)}',
        body: {
          'updates': payload['updates'],
          'concurrency': payload['concurrency'],
        },
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = (jsonDecode(response.body) as Map).cast<String, dynamic>();
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateContext', error, stack);
      }
      throw ConflictException(
        'Le contexte de vie doit etre compare.',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Context update failed (${response.statusCode})');
    }
    try {
      final reference =
          jsonDecode(response.body)['data']['serverReference'] as Map;
      return jsonEncode(
        ContextServerReference.fromJson(
          reference.cast<String, dynamic>(),
        ).toJson(),
      );
    } catch (_) {
      throw TransientRemoteException(
        'Context write unconfirmed: missing server reference',
      );
    }
  }

  Future<Map<String, dynamic>?> fetchContext(String dossierId) async {
    final response = await _runWithTransientGuard(
      'Context read',
      () => _client
          .get(
            Uri.parse('$_baseUrl/api/contextes/${_pathSegment(dossierId)}'),
            headers: _headers,
          )
          .timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 503 &&
        response.body.contains('CONTEXT_SYNC_NOT_PREPARED')) {
      throw StateError(
        'La synchronisation du contexte de vie n’est pas encore activée sur le serveur. La migration de la base doit être vérifiée avant activation.',
      );
    }
    if (response.statusCode != 200) {
      throw Exception('Context read failed (${response.statusCode})');
    }
    return (jsonDecode(response.body) as Map).cast<String, dynamic>();
  }

  /// PUT /api/mesures/:dossierId — upsert mesures anthropométriques.
  /// Body : `{deboutHauteurCoude, assisHauteurAssise, assisProfondeurGenoux,
  /// assisHauteurCoudes, observations}` — toutes en string nullable.
  Future<String?> updateMesures({
    required String dossierId,
    required Map<String, dynamic> updates,
    String? expectedUpdatedAt,
    Map<String, dynamic>? concurrency,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final response = await _runWithTransientGuard(
      'Mesures update',
      () => _sendJsonMutation(
        method: 'PUT',
        path: '/api/mesures/${_pathSegment(dossierId)}',
        body: {
          ...updates,
          if (expectedUpdatedAt != null) 'expectedUpdatedAt': expectedUpdatedAt,
          if (concurrency != null) 'concurrency': concurrency,
        },
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateMesures', error, stack);
      }
      throw ConflictException(
        'Conflit mesures pour le dossier $dossierId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote mesures update failed (${response.statusCode}): ${response.body}',
      );
    }
    return _childUpdatedAt(
      response,
      guarded:
          concurrency != null ||
          expectedUpdatedAt != null ||
          updates['concurrency'] != null ||
          updates['expectedUpdatedAt'] != null,
    );
  }

  /// PUT /api/observations/:dossierId — upsert observations de synthèse
  /// (Projet usager, Résumé préconisations, Observations équipements).
  /// Alimente les pages 6 (« Observation sur les équipements ») et 7
  /// (« Projet ou souhait de l'usager » + « Résumé des préconisations »)
  /// du rapport PDF.
  Future<String?> updateObservations({
    required String dossierId,
    required Map<String, dynamic> updates,
    String? expectedUpdatedAt,
    Map<String, dynamic>? concurrency,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final response = await _runWithTransientGuard(
      'Observations update',
      () => _sendJsonMutation(
        method: 'PUT',
        path: '/api/observations/${_pathSegment(dossierId)}',
        body: {
          ...updates,
          if (expectedUpdatedAt != null) 'expectedUpdatedAt': expectedUpdatedAt,
          if (concurrency != null) 'concurrency': concurrency,
        },
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateObservations', error, stack);
      }
      throw ConflictException(
        'Conflit observations pour le dossier $dossierId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote observations update failed (${response.statusCode}): ${response.body}',
      );
    }
    return _childUpdatedAt(
      response,
      guarded:
          concurrency != null ||
          expectedUpdatedAt != null ||
          updates['concurrency'] != null ||
          updates['expectedUpdatedAt'] != null,
    );
  }

  /// GET /api/mesures/:dossierId — returns the persisted structured
  /// anthropometric measurements, or null when the dossier has no row.
  Future<Map<String, dynamic>?> fetchMesuresPayload(String dossierId) async {
    if (!AppConfig.hasRemoteConfig) return null;

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/mesures/$dossierId'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote mesures fetch failed (${response.statusCode})');
    }
    final body = response.body.trim();
    if (body.isEmpty || body == 'null') return null;
    final decoded = jsonDecode(body);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  /// GET /api/observations/:dossierId — returns the persisted report
  /// synthesis fields, or null when the dossier has no row.
  Future<Map<String, dynamic>?> fetchObservationsPayload(
    String dossierId,
  ) async {
    if (!AppConfig.hasRemoteConfig) return null;

    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/observations/$dossierId'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote observations fetch failed (${response.statusCode})',
      );
    }
    final body = response.body.trim();
    if (body.isEmpty || body == 'null') return null;
    final decoded = jsonDecode(body);
    return decoded is Map<String, dynamic> ? decoded : null;
  }

  /// GET /api/diagnostic-sanitaires/:dossierId — returns the latest
  /// persisted SDB + WC instances for the dossier, or null if no record
  /// has ever been saved server-side.
  Future<Map<String, dynamic>?> fetchDiagnosticSanitairePayload(
    String dossierId,
  ) async {
    if (!AppConfig.hasRemoteConfig) return null;

    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/diagnostic-sanitaires/$dossierId'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote diagnostic sanitaires fetch failed (${response.statusCode})',
      );
    }
    final body = response.body.trim();
    if (body.isEmpty || body == 'null') return null;
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    return null;
  }

  /// GET /api/visit-recommendations/:dossierId — returns the list of
  /// recommendation items persisted server-side for this dossier.
  Future<Map<String, dynamic>> fetchVisitRecommendationsSnapshot(
    String dossierId,
  ) async {
    if (!AppConfig.hasRemoteConfig) {
      return const <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'revision': null,
        'snapshotExists': false,
      };
    }

    final requestStartedAt = DateTime.now();
    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/visit-recommendations/$dossierId'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    final responseReceivedAt = DateTime.now();

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote visit recommendations fetch failed (${response.statusCode})',
      );
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map<String, dynamic>) {
      throw Exception('Unexpected visit recommendations payload');
    }
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    ServerClock.instance.recordSample(
      serverTimeIso: data['serverTime']?.toString(),
      requestStartedAt: requestStartedAt,
      responseReceivedAt: responseReceivedAt,
    );
    final items = (data['items'] as List?) ?? const [];
    return <String, dynamic>{
      ...data,
      'items': items
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList(),
      'revision': data['revision']?.toString(),
      'snapshotExists': data['snapshotExists'] == true,
    };
  }

  Future<List<Map<String, dynamic>>> fetchVisitRecommendationsPayload(
    String dossierId,
  ) async {
    final snapshot = await fetchVisitRecommendationsSnapshot(dossierId);
    return (snapshot['items'] as List).cast<Map<String, dynamic>>();
  }

  /// PUT /api/diagnostic-sanitaires/:dossierId — persists bathroom + WC
  /// instances (arrays) for the given dossier. The server normalises each
  /// instance into the `diagnostic_sanitaires` NocoDB table.
  ///
  /// Idem [updateBeneficiary] : sur 409 on lève [ConflictException] (le
  /// serveur appelle `sendConflictIfStale` côté `app.put('/api/
  /// diagnostic-sanitaires/...)`).
  Future<String?> updateDiagnosticSanitaires({
    required String dossierId,
    required List<Map<String, dynamic>> sdbInstances,
    required List<Map<String, dynamic>> wcInstances,
    String? expectedUpdatedAt,
    Map<String, dynamic>? concurrency,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    // Wrappé dans `_runWithTransientGuard` (cf. updateDossier) — les
    // ClientException "Load failed" iPad sont reclassées en transitoires.
    final response = await _runWithTransientGuard(
      'Remote diagnostic sanitaires update',
      () => _sendJsonMutation(
        method: 'PUT',
        path: '/api/diagnostic-sanitaires/${_pathSegment(dossierId)}',
        body: {
          'sdbInstances': sdbInstances,
          'wcInstances': wcInstances,
          if (expectedUpdatedAt != null) 'expectedUpdatedAt': expectedUpdatedAt,
          if (concurrency != null) 'concurrency': concurrency,
        },
      ).timeout(_jsonBatchTimeout),
    );
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateDiagnosticSanitaires', error, stack);
      }
      throw ConflictException(
        'Conflit diagnostic sanitaires pour le dossier $dossierId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote diagnostic sanitaires update failed (${response.statusCode}): ${response.body}',
      );
    }
    return _childUpdatedAt(
      response,
      guarded: concurrency != null || expectedUpdatedAt != null,
    );
  }

  String? _childUpdatedAt(http.Response response, {required bool guarded}) {
    // Older servers can acknowledge a write without exposing its own version.
    try {
      final body = jsonDecode(response.body);
      final data = body is Map ? body['data'] : null;
      final value = data is Map ? data['updatedAt'] : null;
      if (value is String && _isChildTimestamp(value)) return value;
    } catch (error, stack) {
      logSwallowedError('nocodb_api_client._childUpdatedAt', error, stack);
    }
    if (guarded) {
      throw TransientRemoteException(
        'Child write unconfirmed: missing valid updatedAt in acknowledgement',
      );
    }
    return null;
  }

  bool _isChildTimestamp(String value) {
    final match = RegExp(
      r'^(\d{4})-(\d{2})-(\d{2})[T ](?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,6})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$',
    ).firstMatch(value);
    if (match == null || DateTime.tryParse(value) == null) return false;
    // DateTime.parse normalizes invalid dates instead of rejecting them.
    final year = int.parse(match[1]!);
    final month = int.parse(match[2]!);
    final day = int.parse(match[3]!);
    final date = DateTime.utc(year, month, day);
    return date.year == year && date.month == month && date.day == day;
  }

  /// PUT /api/visit-recommendations/:dossierId — replaces the full list of
  /// recommendations for the dossier. Each item must reference a valid
  /// wiki library entry (server-side validation).
  ///
  /// Idem [updateBeneficiary] : sur 409 on lève [ConflictException].
  ///
  /// Timeout étendu à 60s (vs 20s default) — l'endpoint serveur exécute
  /// N delete + N create sur NocoDB. Même parallélisé, un cold start
  /// Vercel + un NocoDB un peu lent peut atteindre 15-25s. Le 20s du
  /// default produisait un "Load failed" prématuré côté iPad PWA
  /// (rapporté 2026-05-04).
  Future<Map<String, dynamic>> updateVisitRecommendations({
    required String dossierId,
    required Map<String, dynamic> envelope,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    // Wrappé dans `_runWithTransientGuard` (cf. updateDossier) — les
    // ClientException "Load failed" iPad sont reclassées en transitoires.
    final requestStartedAt = DateTime.now();
    final response = await _runWithTransientGuard(
      'Remote visit recommendations update',
      () => _client
          .put(
            Uri.parse('$_baseUrl/api/visit-recommendations/$dossierId'),
            headers: _headers,
            body: jsonEncode(envelope),
          )
          .timeout(const Duration(seconds: 60)),
    );
    final responseReceivedAt = DateTime.now();
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map) {
        final data = decoded['data'];
        ServerClock.instance.recordSample(
          serverTimeIso: (data is Map ? data['serverTime'] : null)?.toString() ??
              decoded['serverTime']?.toString(),
          requestStartedAt: requestStartedAt,
          responseReceivedAt: responseReceivedAt,
        );
      }
    } catch (error, stack) {
      logSwallowedError('nocodb_api_client.serverClockSample', error, stack);
    }
    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.updateVisitRecommendations', error, stack);
      }
      throw ConflictException(
        'Conflit préconisations pour le dossier $dossierId',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote visit recommendations update failed (${response.statusCode}): ${response.body}',
      );
    }
    final payload = jsonDecode(response.body);
    final data = payload is Map ? payload['data'] : null;
    if (data is! Map) {
      throw TransientRemoteException(
        'Remote visit recommendations write unconfirmed',
      );
    }
    return data.cast<String, dynamic>();
  }

  /// Seuil au-delà duquel on bascule sur l'upload chunked (pour
  /// contourner le timeout 10 s de Vercel Hobby). En dessous, le POST
  /// classique multipart est plus simple et plus rapide. 1.5 MB est un
  /// bon compromis : couvre la plupart des photos compressées (<1 MB)
  /// en 1 round-trip, bascule en chunked pour les PDF rapport (~3 MB)
  /// et les photos haute déf.
  static const int _kChunkedUploadThresholdBytes = 1500 * 1024;

  /// Taille des chunks pour l'upload chunked. 1 MB → chunk POST < 2s
  /// sur 4G médiocre, et 5 chunks max pour un PDF rapport de 5 MB.
  /// Doit rester < 2 MB (limite serveur côté `/api/documents/upload/chunk`).
  static const int _kChunkSizeBytes = 1024 * 1024;

  /// Uploads a document to NocoDB. Callers pass **either** a [file] (native
  /// platforms where `dart:io` works) **or** raw [bytes] (web PWA where
  /// there's no filesystem and the picked file lives in memory only).
  ///
  /// Stratégie automatique :
  ///   - Petit fichier (<1.5 MB) → POST multipart classique en 1 appel
  ///   - Gros fichier (≥1.5 MB)  → upload chunked (1 MB par chunk +
  ///     finalize), pour rester sous le timeout 10s de Vercel Hobby.
  Future<Map<String, dynamic>> uploadDocument({
    required String patientId,
    required String documentLocalId,
    required String title,
    required String fileName,
    required String mimeType,
    required List<String> tags,
    File? file,
    List<int>? bytes,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    if (file == null && bytes == null) {
      throw Exception('uploadDocument: provide either `file` or `bytes`');
    }

    // Pour décider s'il faut chunker, on a besoin de la taille. On lit
    // les bytes une seule fois (file → bytes) pour éviter un double IO.
    final List<int> resolvedBytes = file != null
        ? await file.readAsBytes()
        : bytes!;

    if (resolvedBytes.length >= _kChunkedUploadThresholdBytes) {
      return _uploadDocumentChunked(
        patientId: patientId,
        documentLocalId: documentLocalId,
        title: title,
        fileName: fileName,
        mimeType: mimeType,
        tags: tags,
        bytes: resolvedBytes,
      );
    }

    // Path legacy — POST multipart classique pour les petits fichiers.
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$_baseUrl/api/documents'),
    );
    request.headers['X-App-Session'] = SyncSessionScope.requestToken;
    request.fields['patientId'] = patientId;
    request.fields['documentLocalId'] = documentLocalId;
    request.fields['title'] = title;
    request.fields['fileName'] = fileName;
    request.fields['mimeType'] = mimeType;
    request.fields['tags'] = jsonEncode(tags);
    request.files.add(
      http.MultipartFile.fromBytes('file', resolvedBytes, filename: fileName),
    );

    // Transient guard manuel : `MultipartRequest.send` ne passe pas par
    // `_runWithTransientGuard` (qui attend une `Future<http.Response>`),
    // donc on classifie ici les erreurs réseau / 5xx comme transitoires
    // pour que le sync engine les retry au cycle suivant au lieu de les
    // marquer définitivement failed.
    http.StreamedResponse streamed;
    String responseBody;
    try {
      streamed = await _client.send(request).timeout(_uploadTimeout);
      responseBody = await streamed.stream.bytesToString().timeout(
        _uploadTimeout,
      );
    } catch (error) {
      if (_isTransientNetworkError(error)) {
        throw TransientRemoteException('Document upload network error: $error');
      }
      rethrow;
    }

    if (streamed.statusCode >= 500) {
      // 5xx serveur → transient, retry plus tard.
      throw TransientRemoteException(
        'Remote document upload failed (${streamed.statusCode})',
        statusCode: streamed.statusCode,
      );
    }
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      // 4xx → vraie erreur fonctionnelle, on remonte.
      throw Exception(
        'Remote document upload failed (${streamed.statusCode}): $responseBody',
      );
    }

    return _confirmedUploadedDocument(responseBody);
  }

  /// Upload chunked d'un document — pour les fichiers ≥ 1.5 MB. Splitte
  /// les bytes en chunks de 1 MB et POST chaque chunk séparément sur
  /// `/api/documents/upload/chunk`, puis termine par un appel à
  /// `/api/documents/upload/finalize` qui assemble côté serveur et
  /// pousse vers NocoDB.
  ///
  /// Pourquoi : le POST monolithique de fichiers > 2-3 MB peut dépasser
  /// le timeout 10s de Vercel Hobby (encodage base64 + push NocoDB MCP),
  /// résultant en 504 Gateway Timeout sans header CORS → l'app voit
  /// « CORS missing header » alors que c'est juste un timeout.
  /// Demande utilisateur 2026-04-29.
  Future<Map<String, dynamic>> _uploadDocumentChunked({
    required String patientId,
    required String documentLocalId,
    required String title,
    required String fileName,
    required String mimeType,
    required List<String> tags,
    required List<int> bytes,
  }) async {
    // uploadId unique = local doc id + timestamp pour éviter les
    // collisions entre 2 sessions parallèles du même doc (rare mais
    // possible si l'utilisateur retry après un échec).
    final uploadId =
        '${documentLocalId}_${DateTime.now().millisecondsSinceEpoch}';

    final totalChunks =
        (bytes.length + _kChunkSizeBytes - 1) ~/ _kChunkSizeBytes;

    // 1) Upload PARALLÈLE des chunks. Chaque chunk est une requête
    //    indépendante côté serveur (juste un blob put), donc on peut
    //    les firer ensemble pour ramener le temps total à ~1 latence
    //    réseau (vs N latences en séquentiel).
    //
    //    Avant : `for` séquentiel → ~5 × 1.5s = 7.5s pour un PDF de 5 MB,
    //    voire 30s+ pour des photos visite multi-MB. Combiné avec le
    //    finalize (qui pousse les 5 MB vers NocoDB) on dépassait les
    //    60s du Vercel Hobby → timeout → retry → 3 min totales.
    //    Demande utilisateur 2026-04-29 : « la génération de mon document
    //    met plus de 3 minutes, c'est normal ? ».
    //
    //    Limit de concurrence : on laisse tout en parallèle sans cap.
    //    Pour un PDF de 10 MB → 5 requêtes simultanées, dans les marges
    //    de Vercel. Si on observe des 429 plus tard, on bornera avec
    //    un Pool/Semaphore.
    Future<void> uploadChunk(int i) async {
      final start = i * _kChunkSizeBytes;
      final end = (start + _kChunkSizeBytes < bytes.length)
          ? start + _kChunkSizeBytes
          : bytes.length;
      final chunkBytes = bytes.sublist(start, end);

      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$_baseUrl/api/documents/upload/chunk'),
      );
      request.headers['X-App-Session'] = SyncSessionScope.requestToken;
      request.fields['uploadId'] = uploadId;
      request.fields['chunkIndex'] = '$i';
      request.fields['totalChunks'] = '$totalChunks';
      request.files.add(
        http.MultipartFile.fromBytes(
          'chunk',
          chunkBytes,
          filename: 'chunk_$i.bin',
        ),
      );

      http.StreamedResponse streamed;
      String responseBody;
      try {
        streamed = await _client.send(request).timeout(_uploadTimeout);
        responseBody = await streamed.stream.bytesToString().timeout(
          _uploadTimeout,
        );
      } catch (error) {
        if (_isTransientNetworkError(error)) {
          throw TransientRemoteException(
            'Chunk $i/$totalChunks upload network error: $error',
          );
        }
        rethrow;
      }
      if (streamed.statusCode >= 500) {
        throw TransientRemoteException(
          'Chunk $i/$totalChunks upload failed (${streamed.statusCode})',
          statusCode: streamed.statusCode,
        );
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        throw Exception(
          'Chunk $i/$totalChunks upload failed (${streamed.statusCode}): $responseBody',
        );
      }
    }

    await Future.wait([
      for (var i = 0; i < totalChunks; i += 1) uploadChunk(i),
    ]);

    // 2) Finalize — assemble + push NocoDB. C'est CETTE requête qui
    //    peut être longue (pousse les ~5 MB en NocoDB), mais comme on
    //    a évité le multipart upload de 5 MB en plus, on a plus de
    //    marge dans le budget 10s.
    final finalizeResponse = await _runWithTransientGuard(
      'Document finalize',
      () => _client
          .post(
            Uri.parse('$_baseUrl/api/documents/upload/finalize'),
            headers: _headers,
            body: jsonEncode({
              'uploadId': uploadId,
              'patientId': patientId,
              'documentLocalId': documentLocalId,
              'title': title,
              'fileName': fileName,
              'mimeType': mimeType,
              'tags': tags,
            }),
          )
          .timeout(_uploadTimeout),
    );

    if (finalizeResponse.statusCode < 200 ||
        finalizeResponse.statusCode >= 300) {
      throw Exception(
        'Document finalize failed (${finalizeResponse.statusCode}): ${finalizeResponse.body}',
      );
    }

    return _confirmedUploadedDocument(finalizeResponse.body);
  }

  Map<String, dynamic> _confirmedUploadedDocument(String body) {
    dynamic payload;
    try {
      payload = jsonDecode(body);
    } on FormatException {
      throw TransientRemoteException('Document upload confirmation malformed');
    }
    final data = payload is Map ? payload['data'] : null;
    final document = data is Map ? data['document'] : null;
    if (payload is! Map ||
        payload['success'] != true ||
        document is! Map ||
        document['remotePath'] is! String ||
        (document['remotePath'] as String).trim().isEmpty ||
        document['publicUrl'] is! String ||
        (document['publicUrl'] as String).trim().isEmpty) {
      // A 2xx alone does not prove that a usable remote file was recorded.
      // Keep the same queued upload and local revision available for retry.
      throw TransientRemoteException('Document upload confirmation incomplete');
    }
    return document.cast<String, dynamic>();
  }

  /// Supprime un document côté serveur. [remoteDocumentId] est le
  /// `clientDocumentId` (= `uuid_source` côté NocoDB) que Flutter a
  /// assigné à l'upload. Renvoie `true` si la suppression a réussi (ou
  /// si le doc n'existe plus côté serveur — cas idempotent).
  Future<bool> deleteDocument(String remoteDocumentId) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    if (remoteDocumentId.isEmpty) {
      throw Exception('deleteDocument: remoteDocumentId vide');
    }
    final response = await _runWithTransientGuard(
      'Document delete',
      () => _client
          .delete(
            Uri.parse(
              '$_baseUrl/api/documents/${Uri.encodeComponent(remoteDocumentId)}',
            ),
            headers: _headers,
          )
          .timeout(_defaultTimeout),
    );

    // 404 = doc déjà supprimé côté serveur → on considère que c'est un
    // succès idempotent (on évite que la sync queue boucle indéfiniment
    // sur un doc qui n'existe plus).
    if (response.statusCode == 404) return true;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'deleteDocument failed (${response.statusCode}): ${response.body}',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map ||
        decoded['success'] != true ||
        decoded['data'] is! Map ||
        decoded['data']['deleted'] != true) {
      throw TransientRemoteException('Document delete not confirmed by server');
    }
    return true;
  }

  Future<int> saveVisitPhotoOrder(
    String patientId,
    Map<String, dynamic> order,
  ) async {
    final response = await _runWithTransientGuard(
      'Visit photo order',
      () => _client
          .put(
            Uri.parse(
              '$_baseUrl/api/visit-photo-order/${Uri.encodeComponent(patientId)}',
            ),
            headers: _headers,
            body: jsonEncode(order),
          )
          .timeout(_defaultTimeout),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Enregistrement ordre des photos (${response.statusCode})',
      );
    }
    final decoded = jsonDecode(response.body) as Map;
    final revision = decoded['data']?['order']?['revision'];
    final confirmed = decoded['data']?['order'];
    if (order['initializeOnly'] != true &&
        (confirmed is! Map ||
            confirmed['mutationId'] != order['mutationId'] ||
            jsonEncode(confirmed['orderedDocumentIds']) !=
                jsonEncode(order['orderedDocumentIds']))) {
      throw TransientRemoteException(
        'Le serveur n’a pas confirmé le nouveau classement des photos.',
      );
    }
    if (decoded['success'] != true || revision is! int || revision < 1) {
      throw TransientRemoteException('Photo order was not confirmed by server');
    }
    return revision;
  }

  Future<Map<String, dynamic>> updateDocumentMetadata({
    required String documentId,
    required String title,
    required List<String> tags,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    if (documentId.isEmpty) {
      throw Exception('updateDocumentMetadata: documentId vide');
    }

    final response = await _runWithTransientGuard(
      'Document metadata update',
      () => _client
          .patch(
            Uri.parse(
              '$_baseUrl/api/documents/${Uri.encodeComponent(documentId)}',
            ),
            headers: _headers,
            body: jsonEncode({'title': title, 'tags': tags}),
          )
          .timeout(_defaultTimeout),
    );

    if (response.statusCode >= 500) {
      throw TransientRemoteException(
        'Remote document metadata update failed (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote document metadata update failed '
        '(${response.statusCode}): ${response.body}',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final document = (data['document'] as Map?)?.cast<String, dynamic>();
    if (document == null) {
      throw Exception('Unexpected document metadata payload');
    }
    return document;
  }

  Future<Map<String, dynamic>> backupNoteSnapshot({
    required String patientId,
    required String snapshotJson,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw StateError('API de sauvegarde indisponible.');
    }
    final body = jsonEncode({
      'patientId': patientId,
      'snapshotJson': snapshotJson,
    });
    if (utf8.encode(body).length > 30 * 1024 * 1024) {
      throw StateError('La requête dépasse la capacité de sauvegarde.');
    }
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/note-backups'),
          headers: _headers,
          body: body,
        )
        .timeout(_uploadTimeout);
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw StateError(
        'Sauvegarde API indisponible (${response.statusCode}). La note locale est conservée.',
      );
    }
    final decoded = jsonDecode(response.body);
    final data = decoded is Map && decoded['success'] == true
        ? decoded['data']
        : null;
    if (data is! Map || data['receipt'] is! Map) {
      throw const FormatException('Reçu de sauvegarde invalide.');
    }
    return (data['receipt'] as Map).cast<String, dynamic>();
  }

  Future<Map<String, dynamic>> readNoteBackupContent(String backupId) async {
    if (!AppConfig.hasRemoteConfig) {
      throw StateError('API de sauvegarde indisponible.');
    }
    final response = await _client
        .get(
          Uri.parse(
            '$_baseUrl/api/note-backups/${Uri.encodeComponent(backupId)}/content',
          ),
          headers: _headers,
        )
        .timeout(_uploadTimeout);
    if (response.statusCode != 200) {
      throw StateError(
        'Relecture de sauvegarde indisponible (${response.statusCode}).',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map ||
        decoded['success'] != true ||
        decoded['data'] is! Map) {
      throw const FormatException('Relecture de sauvegarde invalide.');
    }
    return (decoded['data'] as Map).cast<String, dynamic>();
  }

  /// Read-only proof for a narrowly scoped legacy identity repair.
  Future<Map<String, dynamic>?> findLegacyNoteForRevision({
    required String patientId,
    required String dossierId,
    required String scopeType,
    required String tabKey,
    required int pageNumber,
    required String? expectedRevision,
    String? writeId,
  }) async {
    if (expectedRevision == null ||
        dossierId.isEmpty ||
        dossierId == patientId) {
      return null;
    }
    final remote = await fetchNotePage(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      scopeType: scopeType,
      scopeId: patientId,
    );
    if (remote == null ||
        !matchesLegacyNoteIdentity(
          remote: remote,
          patientId: patientId,
          dossierId: dossierId,
          scopeType: scopeType,
          tabKey: tabKey,
          pageNumber: pageNumber,
          expectedRevision: expectedRevision,
          writeId: writeId,
        )) {
      return null;
    }
    return remote;
  }

  /// Explicit "keep local" only. Never used by automatic missing-page repair.
  /// An invalid/ambiguous response throws; it must not become proof of absence.
  Future<Map<String, dynamic>?> fetchNoteForExplicitLocalChoice({
    required String patientId,
    required String dossierId,
    required String scopeType,
    required String scopeId,
    required String tabKey,
    required int pageNumber,
    String? subTabKey,
  }) async {
    if (subTabKey != null && subTabKey.isNotEmpty) {
      throw const FormatException('Subtab review is not supported');
    }
    final canonical = await fetchNotePage(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      scopeType: scopeType,
      scopeId: scopeId,
    );
    if (canonical != null) {
      if (canonical['scopeType'] != scopeType ||
          canonical['scopeId'] != scopeId ||
          (dossierId.isNotEmpty && canonical['dossierId'] != dossierId) ||
          (canonical['subTabKey'] != null && canonical['subTabKey'] != '')) {
        throw const FormatException('Remote note identity mismatch');
      }
      return canonical;
    }
    if (dossierId.isEmpty ||
        dossierId == patientId ||
        scopeId == patientId ||
        const {'Bénéficiaire-Notes', 'notes_rapides'}.contains(tabKey)) {
      return null;
    }
    if (scopeId != dossierId) {
      throw const FormatException('Unrecognized note scope');
    }
    final legacy = await fetchNotePage(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      scopeType: scopeType,
      scopeId: patientId,
    );
    if (legacy != null &&
        !matchesLegacyNoteAddress(
          remote: legacy,
          patientId: patientId,
          dossierId: dossierId,
          scopeType: scopeType,
          tabKey: tabKey,
          pageNumber: pageNumber,
        )) {
      throw const FormatException('Legacy note identity mismatch');
    }
    return legacy;
  }

  Future<Map<String, dynamic>> upsertNotePage({
    required String notePageId,
    required String patientId,
    required String tabKey,
    required int pageNumber,
    required String drawingJson,
    String? textContent,
    String scopeType = 'dossier_detail',
    String? scopeId,
    String? subTabKey,
    String layoutKind = 'freeform',
    String? planPhase,
    String? previewDataUrl,
    required String? expectedRevision,
    required String writeId,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _runWithTransientGuard(
      'Remote note sync',
      () => _client
          .put(
            Uri.parse('$_baseUrl/api/note-pages'),
            headers: _headers,
            body: jsonEncode({
              'notePageId': notePageId,
              'patientId': patientId,
              'scopeType': scopeType,
              // Fallback: patientId is a valid scopeId for dossier/visit
              // scopes when the caller doesn't know the exact dossierId.
              'scopeId': scopeId ?? patientId,
              'tabKey': tabKey,
              if (subTabKey != null) 'subTabKey': subTabKey,
              'pageNumber': pageNumber,
              'drawingJson': drawingJson,
              if (textContent != null) 'textContent': textContent,
              'layoutKind': layoutKind,
              // Phase Plans (avant / apres / null). Côté serveur :
              // ignoré si la table NocoDB n'a pas encore la colonne.
              if (planPhase != null) 'planPhase': planPhase,
              // PNG rasterisé du canvas, sous forme de data URL.
              // Persisté dans `mobile_note_pages.preview_data_url`,
              // utilisé par le générateur de rapport pour les
              // pages 9/10 (plans avant/après).
              if (previewDataUrl != null && previewDataUrl.isNotEmpty)
                'previewDataUrl': previewDataUrl,
              'expectedRevision': expectedRevision,
              'writeId': writeId,
            }),
          )
          .timeout(_uploadTimeout),
    );

    if (response.statusCode == 409 || response.statusCode == 428) {
      Map<String, dynamic>? remoteData;
      try {
        remoteData = jsonDecode(response.body) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.upsertNotePage', error, stack);
      }
      throw ConflictException(
        'Conflit de note pour $tabKey, page $pageNumber '
        '(${response.statusCode})${_noteDiagnosticSuffix(response)}',
        remoteData: remoteData,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote note sync failed (${response.statusCode})'
        '${_noteDiagnosticSuffix(response)}',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final notePage = (data['notePage'] as Map?)?.cast<String, dynamic>();
    if (notePage == null) {
      throw Exception('Unexpected note payload');
    }
    return notePage;
  }

  /// POST /api/reports/visit/:dossierId — génère le PDF du rapport
  /// de visite côté serveur (cf. server/reports/generateVisitReport.mjs)
  /// et retourne directement les bytes du PDF.
  ///
  /// Le serveur fait :
  ///   1. Vérifie l'auth via X-App-Session
  ///   2. Récupère le dossier scopé pour l'utilisateur
  ///   3. Charge le template PDF + le mapping JSON
  ///   4. Remplit les champs AcroForm avec les valeurs du dossier
  ///   5. Aplatit le formulaire (PDF non-modifiable)
  ///   6. Renvoie `application/pdf`
  ///
  /// L'header `X-Report-Stats` contient un JSON `{applied, missingField,
  /// missingValue}` utile en debug pour diagnostiquer une dérive de
  /// mapping (champ renommé côté template par exemple).
  ///
  /// **inlineDocuments / inlinePlans** : assets locaux non-encore-syncés
  /// vers NocoDB, embarqués en multipart pour que le serveur puisse
  /// générer le PDF même quand la sync NocoDB est en retard ou
  /// intermittente. Si vides, on retombe sur le POST sans body
  /// (comportement v1, lecture intégrale depuis NocoDB côté serveur).
  Future<
    ({
      Uint8List bytes,
      String fileName,
      Map<String, dynamic>? stats,
      String? savedDocUuid,
    })
  >
  downloadVisitReport({
    required String dossierId,
    List<InlineDocumentBytes> inlineDocuments = const [],
    List<InlineDocumentOrder> inlineDocumentOrder = const [],
    List<InlinePlanBytes> inlinePlans = const [],
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final hasInlineAssets =
        inlineDocuments.isNotEmpty ||
        inlineDocumentOrder.isNotEmpty ||
        inlinePlans.isNotEmpty;

    final http.Response response;
    if (hasInlineAssets) {
      // Multipart : embarque les bytes locaux. Cf. parseInlineReportAssets
      // côté serveur (server/index.mjs).
      response = await _sendReportMultipart(
        dossierId: dossierId,
        inlineDocuments: inlineDocuments,
        inlineDocumentOrder: inlineDocumentOrder,
        inlinePlans: inlinePlans,
      );
    } else {
      // POST simple sans body — le serveur lit tout depuis NocoDB.
      response = await _runWithTransientGuard(
        'Visit report generation',
        () => _client
            .post(
              Uri.parse('$_baseUrl/api/reports/visit/$dossierId'),
              headers: _headers,
            )
            .timeout(_reportGenerationTimeout),
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Génération du rapport échouée (${response.statusCode}): '
        '${response.body}',
      );
    }
    // Filename : on extrait depuis Content-Disposition si fourni,
    // sinon fallback "rapport.pdf".
    String fileName = 'rapport.pdf';
    final disposition = response.headers['content-disposition'] ?? '';
    final match = RegExp(r'filename="?([^";]+)"?').firstMatch(disposition);
    if (match != null) {
      try {
        fileName = Uri.decodeComponent(match.group(1) ?? fileName);
      } catch (_) {
        fileName = match.group(1) ?? fileName;
      }
    }
    Map<String, dynamic>? stats;
    final statsHeader = response.headers['x-report-stats'];
    if (statsHeader != null && statsHeader.isNotEmpty) {
      try {
        stats = jsonDecode(statsHeader) as Map<String, dynamic>;
      } catch (error, stack) {
        logSwallowedError('nocodb_api_client.upsertNotePage', error, stack);
      }
    }
    // Si le serveur a sauvegardé le PDF directement dans NocoDB
    // (header `X-Saved-Doc-Uuid`), on récupère son UUID. Permet à
    // `_generateReport` de skipper l'upload (qui ferait 413) et
    // d'insérer le doc en `synced` immédiatement. Cf. server fix
    // 2026-04-29 dans /api/reports/visit/:dossierId.
    final savedDocUuid = response.headers['x-saved-doc-uuid'];
    return (
      bytes: response.bodyBytes,
      fileName: fileName,
      stats: stats,
      savedDocUuid: savedDocUuid != null && savedDocUuid.isNotEmpty
          ? savedDocUuid
          : null,
    );
  }

  /// Construit et envoie la requête multipart pour la génération PDF
  /// avec assets inline. Calque le pattern de `uploadDocument` (multer
  /// memoryStorage côté serveur).
  ///
  /// Convention de fieldnames :
  ///   - `inline_doc_<localId>` : binaires des photos VAD locales
  ///   - `inline_doc_<localId>_meta` : JSON `{fileName, mimeType, tags, dossierId, title}`
  ///   - `inline_plan_<localId>` : binaire PNG des plans locaux
  ///   - `inline_plan_<localId>_meta` : JSON `{planPhase, pageNumber, scopeId, mimeType}`
  Future<http.Response> _sendReportMultipart({
    required String dossierId,
    required List<InlineDocumentBytes> inlineDocuments,
    required List<InlineDocumentOrder> inlineDocumentOrder,
    required List<InlinePlanBytes> inlinePlans,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$_baseUrl/api/reports/visit/$dossierId'),
    );
    // Pas de Content-Type ici — multipart le définit lui-même avec
    // boundary. Auth via X-App-Session uniquement.
    request.headers['X-App-Session'] = SyncSessionScope.requestToken;

    // Note : on n'attache pas de `contentType` à `MultipartFile.fromBytes`
    // (évite la dépendance directe `http_parser` juste pour MediaType).
    // Le serveur déduit le mime du champ JSON `_meta` qu'on envoie en
    // parallèle, c'est largement suffisant pour le routage inline.
    for (final doc in inlineDocuments) {
      request.files.add(
        http.MultipartFile.fromBytes(
          'inline_doc_${doc.localId}',
          doc.bytes,
          filename: doc.fileName,
        ),
      );
      request.fields['inline_doc_${doc.localId}_meta'] = jsonEncode({
        'fileName': doc.fileName,
        'mimeType': doc.mimeType,
        'tags': doc.tags,
        if (doc.dossierId != null) 'dossierId': doc.dossierId,
        'title': doc.title,
        if (doc.categoryOrder != null) 'categoryOrder': doc.categoryOrder,
      });
    }

    if (inlineDocumentOrder.isNotEmpty) {
      request.fields['inline_doc_order'] = jsonEncode(
        inlineDocumentOrder
            .map(
              (item) => {
                'id': item.localId,
                'categoryOrder': item.categoryOrder,
              },
            )
            .toList(growable: false),
      );
    }

    for (final plan in inlinePlans) {
      request.files.add(
        http.MultipartFile.fromBytes(
          'inline_plan_${plan.localId}',
          plan.bytes,
          filename: '${plan.localId}.png',
        ),
      );
      request.fields['inline_plan_${plan.localId}_meta'] = jsonEncode({
        'planPhase': plan.planPhase,
        'pageNumber': plan.pageNumber,
        if (plan.scopeId != null) 'scopeId': plan.scopeId,
        'mimeType': plan.mimeType,
      });
    }

    // Transient guard manuel : `MultipartRequest.send` ne passe pas par
    // `_runWithTransientGuard`. On reproduit la classification 5xx /
    // network → TransientRemoteException pour que le sync engine puisse
    // retry au cycle suivant au lieu de marquer définitivement failed.
    http.StreamedResponse streamed;
    try {
      streamed = await _client.send(request).timeout(_reportGenerationTimeout);
    } catch (error) {
      if (_isTransientNetworkError(error)) {
        throw TransientRemoteException('Visit report network error: $error');
      }
      rethrow;
    }
    if (streamed.statusCode >= 500) {
      throw TransientRemoteException(
        'Visit report failed (${streamed.statusCode})',
        statusCode: streamed.statusCode,
      );
    }
    return http.Response.fromStream(streamed);
  }

  Future<List<Map<String, dynamic>>> fetchDocuments(String patientId) async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final uri = Uri.parse('$_baseUrl/api/documents/$patientId').replace(
      queryParameters: {
        '_syncRead': DateTime.now().microsecondsSinceEpoch.toString(),
      },
    );
    final response = await _client
        .get(uri, headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote documents fetch failed (${response.statusCode})');
    }

    final dynamic payload = jsonDecode(response.body);
    final dynamic documents = payload is Map && payload['data'] is Map
        ? payload['data']['documents']
        : null;
    if (payload is! Map ||
        payload['success'] != true ||
        documents is! List ||
        documents.any(
          (item) =>
              item is! Map ||
              item['id'] is! String ||
              (item['id'] as String).trim().isEmpty ||
              item['remotePath'] is! String ||
              (item['remotePath'] as String).trim().isEmpty,
        )) {
      throw const FormatException('Incomplete remote documents response');
    }
    return documents
        .map<Map<String, dynamic>>(
          (item) => (item as Map).cast<String, dynamic>(),
        )
        .toList();
  }

  /// Authenticate against the Express API and return the session token.
  /// Unlike other methods, this does not require [AppConfig.hasRemoteConfig]
  /// since we're establishing it.
  /// Résultat détaillé d'un login distant — distingue **rejet explicite**
  /// (401) de **panne réseau / serveur indisponible** (timeout, 5xx,
  /// DNS error…). Avant 2026-05-06, `loginToRemote` retournait `String?`
  /// et fusionnait les deux cas en `null` — le caller `signIn` ne pouvait
  /// pas savoir si le serveur avait dit « non » ou s'il était inatteignable,
  /// et acceptait le hash local dans les deux cas. Conséquence : un
  /// changement de mot de passe côté serveur n'invalidait jamais le hash
  /// local → l'ancien mot de passe restait valide indéfiniment.
  Future<RemoteLoginResult> loginToRemote({
    required String email,
    required String password,
  }) async {
    if (AppConfig.apiBaseUrl.trim().isEmpty) {
      return const RemoteLoginResult.unreachable();
    }

    try {
      final response = await _client
          .post(
            Uri.parse('$_baseUrl/api/auth/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'email': email, 'password': password}),
          )
          .timeout(_defaultTimeout);

      if (response.statusCode == 401 || response.statusCode == 403) {
        // Serveur a explicitement rejeté l'authentification — mauvais
        // email/password. Le caller NE DOIT PAS retomber sur le hash
        // local : si l'admin a changé le password serveur, on veut que
        // l'ancien hash local devienne invalide.
        return const RemoteLoginResult.rejected();
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        // 5xx ou autre code d'erreur transient — serveur en difficulté
        // mais pas un rejet d'auth explicite. Le caller peut tenter
        // le fallback local pour permettre l'usage offline.
        return const RemoteLoginResult.unreachable();
      }

      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      if (payload['success'] != true) return const RemoteLoginResult.rejected();

      final data =
          (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
      final token = data['token']?.toString();
      if (token == null || token.isEmpty) {
        return const RemoteLoginResult.rejected();
      }
      return RemoteLoginResult.success(
        token,
        refreshToken: data['refreshToken']?.toString(),
      );
    } catch (_) {
      // Timeout / réseau / DNS / TLS — pas un rejet, le serveur est
      // peut-être hors ligne. Permettre le fallback local.
      return const RemoteLoginResult.unreachable();
    }
  }

  /// Renouvelle silencieusement un jeton d'accès expiré. Le refresh token
  /// n'est envoyé qu'à cet endpoint et ne transite jamais dans les requêtes
  /// métier ou les logs de synchronisation.
  Future<RemoteLoginResult> refreshRemoteSession(String refreshToken) async {
    if (AppConfig.apiBaseUrl.trim().isEmpty || refreshToken.trim().isEmpty) {
      return const RemoteLoginResult.rejected();
    }
    try {
      final response = await _client
          .post(
            Uri.parse('$_baseUrl/api/auth/refresh'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'refreshToken': refreshToken}),
          )
          .timeout(_defaultTimeout);
      if (response.statusCode == 401 || response.statusCode == 403) {
        return const RemoteLoginResult.rejected();
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return const RemoteLoginResult.unreachable();
      }
      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      final data =
          (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
      final token = data['token']?.toString();
      if (payload['success'] != true || token == null || token.isEmpty) {
        return const RemoteLoginResult.rejected();
      }
      return RemoteLoginResult.success(
        token,
        refreshToken: data['refreshToken']?.toString(),
      );
    } catch (_) {
      return const RemoteLoginResult.unreachable();
    }
  }

  /// Vérifie qu'un token de session est encore accepté par le serveur via
  /// `GET /api/auth/session`. Distingue 3 cas (cf. [SessionTokenStatus]) :
  ///
  ///   - `valid` → 2xx. Le serveur reconnaît le token.
  ///   - `rejected` → 401/403. Le serveur a explicitement refusé (ex.
  ///     security fix 2026-05-15 qui rejette les `local-auth:`).
  ///   - `unreachable` → timeout / 5xx / réseau / DNS / TLS. Le serveur
  ///     n'a pas pu répondre — on ne sait rien, on garde le token pour le
  ///     mode offline.
  ///
  /// Utilisé par `AuthService.restoreRemoteSession` pour détecter à
  /// l'amorçage qu'un `local-auth:` cached est obsolète après déploiement
  /// d'un serveur strict, et forcer une re-login propre (au lieu de
  /// laisser le sync engine spammer le bandeau rouge).
  Future<SessionTokenStatus> validateSessionToken({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (AppConfig.apiBaseUrl.trim().isEmpty) {
      return SessionTokenStatus.unreachable;
    }
    if (AppConfig.appSessionToken.trim().isEmpty) {
      return SessionTokenStatus.rejected;
    }
    try {
      final response = await _client
          .get(Uri.parse('$_baseUrl/api/auth/session'), headers: _headers)
          .timeout(timeout);
      if (response.statusCode == 401 || response.statusCode == 403) {
        return SessionTokenStatus.rejected;
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return SessionTokenStatus.valid;
      }
      // Autres codes (5xx surtout) → on traite comme injoignable, le
      // sync engine continuera à retenter en silencieux.
      return SessionTokenStatus.unreachable;
    } catch (_) {
      // Timeout / SocketException / ClientException → le serveur est
      // peut-être hors ligne. On garde le token en attendant.
      return SessionTokenStatus.unreachable;
    }
  }

  Future<List<Map<String, dynamic>>> fetchLocalAuthState() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/auth/local-state'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote auth state fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['users'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList();
  }

  /// Fetches reference data from `GET /api/references`.
  /// Includes communes, baremesAnah (income thresholds), and other
  /// reference lists.
  Future<ReferencesPayload> fetchReferences() async {
    if (!AppConfig.hasRemoteConfig) return const ReferencesPayload();

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/references'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote references fetch failed (${response.statusCode})',
      );
    }

    final body = jsonDecode(response.body);
    if (body is! Map<String, dynamic>) {
      throw Exception('Unexpected references payload');
    }

    final communesRaw = (body['communes'] as List?) ?? const [];
    final baremesRaw = (body['baremesAnah'] as List?) ?? const [];
    final epcisRaw = (body['epcis'] as List?) ?? const [];

    return ReferencesPayload(
      communes: communesRaw
          .whereType<Map>()
          .map((e) => CommuneRef.fromJson(e.cast<String, dynamic>()))
          .toList(),
      baremesAnah: baremesRaw
          .whereType<Map>()
          .map((e) => BaremeAnahRef.fromJson(e.cast<String, dynamic>()))
          .toList(),
      epcis: epcisRaw
          .whereType<Map>()
          .map((e) => EpciRef.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }

  Future<List<WikiItem>> fetchWikiItems() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/wiki-library'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote wiki items fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['items'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => _mapWikiItem(item.cast<String, dynamic>()))
        .toList();
  }

  Future<WikiItem> createWikiItem({
    required String clientMutationId,
    required String title,
    required String description,
    required String category,
    required List<String> tags,
    String imageDataUrl = '',
    String imageUrl = '',
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final body = <String, dynamic>{
      'clientMutationId': clientMutationId,
      'title': title,
      'description': description,
      'category': category,
      'tags': tags,
    };
    if (imageUrl.isNotEmpty) body['imageUrl'] = imageUrl;
    if (imageDataUrl.isNotEmpty) body['imageDataUrl'] = imageDataUrl;

    final response = await _runWithTransientGuard(
      'Remote wiki item create',
      () => _client
          .post(
            Uri.parse('$_baseUrl/api/wiki-library'),
            headers: _headers,
            body: jsonEncode(body),
          )
          .timeout(_defaultTimeout),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote wiki item create failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final saved = (data['item'] as Map?)?.cast<String, dynamic>();
    if (saved == null) {
      throw Exception('Unexpected wiki item payload');
    }
    return _mapWikiItem(saved);
  }

  Future<void> deleteWikiItem(String itemId) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _runWithTransientGuard(
      'Remote wiki item delete',
      () => _client
          .delete(
            Uri.parse('$_baseUrl/api/wiki-library/${_pathSegment(itemId)}'),
            headers: _headers,
          )
          .timeout(_defaultTimeout),
    );

    if (response.statusCode == 404) return;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote wiki item delete failed (${response.statusCode})',
      );
    }
  }

  /// Uploads a base64 data URL image as profile photo.
  /// Returns the resolved public photo URL.
  Future<String> uploadProfilePhoto(String imageDataUrl) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/profile/photo'),
          headers: _headers,
          body: jsonEncode({'imageDataUrl': imageDataUrl}),
        )
        .timeout(_uploadTimeout);

    // Refonte 2026-05-15 : message clair pour 413 (Content Too Large) —
    // limite Vercel 4.5 Mo body. Avant ce check, l'utilisateur voyait
    // « Profile photo upload failed (413) » en boucle (retry x7) sans
    // savoir que la photo est trop grosse. La compression côté
    // `DataService.uploadProfilePhotoBytes` (max 1024px JPEG 80) doit
    // normalement empêcher ce cas, mais on garde le message au cas où
    // une photo compressée resterait au-dessus de la limite.
    if (response.statusCode == 413) {
      // On garde "(413)" littéral dans le message pour que
      // `isTransientErrorLike` (nocodb_sync_service.dart) le short-circuit
      // sur `_kPermanent4xxMarkers` et marque l'op `failed` immédiatement
      // au lieu de retry en boucle. Sans le code dans la string, l'op
      // tomberait dans la catch-all qui essaie d'autres patterns et
      // pourrait passer transient à tort.
      throw Exception(
        'Photo trop volumineuse — limite serveur (413) (>4.5 Mo après '
        'compression). Choisis une image plus petite.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Profile photo upload failed (${response.statusCode})');
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final photoUrl = data['photoUrl']?.toString() ?? '';
    return photoUrl;
  }

  /// Fetches ANAH service status.
  /// Returns a map with `available`, `registrationUrl`, `publicUrl`, `reason`, `checkedAt`.
  Future<Map<String, dynamic>> fetchAnahStatus() async {
    if (!AppConfig.hasRemoteConfig) {
      // Fallback: assume offline, but still provide the public URLs so the
      // "Ouvrir MaPrimeAdapt'" button works without a backend.
      return {
        'available': false,
        'registrationUrl': 'https://monprojet.anah.gouv.fr/',
        'publicUrl': 'https://www.anah.gouv.fr/',
        'reason': 'Configuration distante manquante',
        'checkedAt': DateTime.now().toIso8601String(),
      };
    }

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/anah-status'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('ANAH status fetch failed (${response.statusCode})');
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final status =
        (data['status'] as Map?)?.cast<String, dynamic>() ?? const {};
    return {
      'available': status['available'] as bool? ?? false,
      'registrationUrl':
          status['registrationUrl']?.toString() ??
          'https://monprojet.anah.gouv.fr/',
      'publicUrl':
          status['publicUrl']?.toString() ?? 'https://www.anah.gouv.fr/',
      'reason': status['reason']?.toString() ?? '',
      'checkedAt':
          status['checkedAt']?.toString() ?? DateTime.now().toIso8601String(),
    };
  }

  Future<WikiItem> updateWikiItem({
    required String itemId,
    required WikiItem item,
    String? imageDataUrl,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final body = <String, dynamic>{
      'title': item.title,
      'description': item.description,
      'tags': item.tags,
      'category': item.category,
    };
    // Only include imageDataUrl when the caller provided a new one —
    // the server interprets an empty string as "clear the image", which
    // is not what we want when the user only edited the text fields.
    if (imageDataUrl != null && imageDataUrl.isNotEmpty) {
      body['imageDataUrl'] = imageDataUrl;
    }

    final response = await _runWithTransientGuard(
      'Remote wiki item update',
      () => _client
          .put(
            Uri.parse('$_baseUrl/api/wiki-library/${_pathSegment(itemId)}'),
            headers: _headers,
            body: jsonEncode(body),
          )
          .timeout(_defaultTimeout),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote wiki item update failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final saved = (data['item'] as Map?)?.cast<String, dynamic>();
    if (saved == null) {
      throw Exception('Unexpected wiki item payload');
    }
    return _mapWikiItem(saved);
  }

  Future<List<RetirementFund>> fetchRetirementFunds() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/retirement-funds').replace(
            queryParameters: {
              'refresh': DateTime.now().microsecondsSinceEpoch.toString(),
            },
          ),
          headers: _headers,
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote retirement funds fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['funds'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => _mapRetirementFund(item.cast<String, dynamic>()))
        .toList();
  }

  Future<List<String>> fetchPrincipalRetirementFundNames() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/retirement-funds-principal'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote principal retirement funds fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['funds'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => (item['name'] ?? '').toString().trim())
        .where((name) => name.isNotEmpty)
        .toList();
  }

  /// Variante qui renvoie les caisses principales complètes
  /// ({id, name, phone, logoUrl}) — utilisée par
  /// `RetirementFundsPrincipalScreen`. Le `logoUrl` est un data URI
  /// SVG généré côté serveur (initiales + dégradé couleur basé sur
  /// le hash du nom). Demande utilisateur 2026-05-12.
  Future<List<Map<String, String>>> fetchPrincipalRetirementFunds() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/retirement-funds-principal'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote principal retirement funds fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['funds'] as List?) ?? const [])
        .whereType<Map>()
        .map(
          (item) => {
            'id': (item['id'] ?? '').toString(),
            'name': (item['name'] ?? '').toString().trim(),
            'phone': (item['phone'] ?? '').toString().trim(),
            'logoUrl': (item['logoUrl'] ?? '').toString(),
          },
        )
        .where((m) => (m['name'] ?? '').isNotEmpty)
        .toList();
  }

  Future<Map<String, String>> createPrincipalRetirementFund({
    required String name,
    String phone = '',
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/retirement-funds-principal'),
          headers: _headers,
          body: jsonEncode({'name': name, 'phone': phone}),
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote principal retirement fund create failed (${response.statusCode}): '
        '${response.body}',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final savedFund = (data['fund'] as Map?)?.cast<String, dynamic>();
    if (savedFund == null) {
      throw Exception('Unexpected principal retirement fund payload (create)');
    }

    return {
      'id': (savedFund['id'] ?? '').toString(),
      'name': (savedFund['name'] ?? '').toString().trim(),
      'phone': (savedFund['phone'] ?? '').toString().trim(),
      'logoUrl': (savedFund['logoUrl'] ?? '').toString(),
    };
  }

  Future<void> updatePrincipalRetirementFund({
    required String fundId,
    required String name,
    required String phone,
  }) async {
    final response = await _client
        .put(
          Uri.parse(
            '$_baseUrl/api/retirement-funds-principal/${Uri.encodeComponent(fundId)}',
          ),
          headers: _headers,
          body: jsonEncode({'name': name, 'phone': phone}),
        )
        .timeout(_defaultTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Modification impossible (${response.statusCode})');
    }
  }

  Future<void> deletePrincipalRetirementFund(String fundId) async {
    final response = await _client
        .delete(
          Uri.parse(
            '$_baseUrl/api/retirement-funds-principal/${Uri.encodeComponent(fundId)}',
          ),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    if (response.statusCode != 204) {
      throw Exception('Suppression impossible (${response.statusCode})');
    }
  }

  /// POST /api/retirement-funds — crée une caisse de retraite
  /// complémentaire. Demande utilisateur 2026-05-12 : « Fais le même
  /// type de bouton sur la page caisse de retraite pour pouvoir
  /// ajouter une caisse de retraite ». Le serveur insère dans
  /// `caisses_de_retraite_complementaires` (NocoDB) et renvoie le
  /// fund nouvellement créé avec son id.
  Future<RetirementFund> createRetirementFund({
    required String name,
    String phone = '',
    String audience = '',
    String requestMethod = '',
    String requestDelay = '',
    String aidAmount = '',
    String therapistNote = '',
    String website = '',
    String logoUrl = '',
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/retirement-funds'),
          headers: _headers,
          body: jsonEncode({
            'name': name,
            'phone': phone,
            'audience': audience,
            'requestMethod': requestMethod,
            'requestDelay': requestDelay,
            'aidAmount': aidAmount,
            'therapistNote': therapistNote,
            'website': website,
            'logoUrl': logoUrl,
          }),
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote retirement fund create failed (${response.statusCode}): '
        '${response.body}',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final savedFund = (data['fund'] as Map?)?.cast<String, dynamic>();
    if (savedFund == null) {
      throw Exception('Unexpected retirement fund payload (create)');
    }
    return _mapRetirementFund(savedFund);
  }

  Future<RetirementFund> updateRetirementFund({
    required String fundId,
    required RetirementFund fund,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _client
        .put(
          Uri.parse('$_baseUrl/api/retirement-funds/$fundId'),
          headers: _headers,
          body: jsonEncode({
            'name': fund.name,
            'phone': fund.phone,
            'audience': fund.audience,
            'requestMethod': fund.requestMethod,
            'requestDelay': fund.requestDelay,
            'aidAmount': fund.aidAmount,
            'therapistNote': fund.therapistNote,
            'website': fund.website,
            'logoUrl': fund.logoUrl,
          }),
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote retirement fund update failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final savedFund = (data['fund'] as Map?)?.cast<String, dynamic>();
    if (savedFund == null) {
      throw Exception('Unexpected retirement fund payload');
    }
    return _mapRetirementFund(savedFund);
  }

  Future<void> deleteRetirementFund(String fundId) async {
    final response = await _client
        .delete(
          Uri.parse(
            '$_baseUrl/api/retirement-funds/${Uri.encodeComponent(fundId)}',
          ),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    // Une caisse affichée depuis le cache local peut déjà avoir été supprimée
    // sur un autre appareil. Le résultat attendu est identique : l'ôter du
    // cache local sans afficher une fausse erreur.
    if (response.statusCode != 204 && response.statusCode != 404) {
      throw Exception('Suppression impossible (${response.statusCode})');
    }
  }

  /// Valeurs archivées par le serveur avant écrasement (admin seulement).
  /// Lève une exception lisible si l'archive n'est pas encore en service.
  Future<List<SyncArchiveEntry>> fetchSyncArchive({int limit = 200}) async {
    final response = await _client
        .get(
          Uri.parse('$_baseUrl/api/admin/sync-archive?limit=$limit'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    if (response.statusCode == 503) {
      throw Exception("L'archive n'est pas encore en service sur le serveur.");
    }
    if (response.statusCode == 403) {
      throw Exception('Réservé aux administrateurs.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Archive indisponible (${response.statusCode})');
    }
    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['entries'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => SyncArchiveEntry.fromJson(item.cast<String, dynamic>()))
        .toList();
  }

  /// Remet en place une valeur archivée. Le serveur archive d'abord la
  /// valeur qu'il remplace, la restauration reste donc réversible.
  Future<void> restoreSyncArchiveEntry(String entryId) async {
    final response = await _client
        .post(
          Uri.parse(
            '$_baseUrl/api/admin/sync-archive/${_pathSegment(entryId)}/restore',
          ),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    final code = (() {
      try {
        return (jsonDecode(response.body) as Map)['error']?.toString();
      } catch (_) {
        return null;
      }
    })();
    throw Exception(switch (code) {
      'SYNC_ARCHIVE_ALREADY_RESTORED' => 'Cette valeur a déjà été restaurée.',
      'SYNC_ARCHIVE_RESTORE_RETRY' =>
        'La fiche vient de changer. Actualisez la liste puis réessayez.',
      'SYNC_ARCHIVE_DISABLED' ||
      'SYNC_ARCHIVE_UNAVAILABLE' => "L'archive n'est pas disponible pour le moment.",
      _ => 'Restauration impossible (${response.statusCode}).',
    });
  }

  Future<List<AdminAccessMember>> fetchAdminAccessMembers() async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final response = await _client
        .get(Uri.parse('$_baseUrl/api/admin/access-members'), headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote admin access fetch failed (${response.statusCode})',
      );
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['members'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => _mapAdminAccessMember(item.cast<String, dynamic>()))
        .toList();
  }

  /// Définit un mot de passe explicite pour [email]. Si [password] est
  /// null ou vide, demande au serveur une régénération aléatoire.
  /// Retourne le mot de passe effectivement en vigueur.
  Future<String?> setAccessPassword({
    required String email,
    String? password,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final body = <String, dynamic>{
      'email': email,
      if (password != null && password.isNotEmpty)
        'password': password
      else
        'forceReset': true,
    };
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/auth/provision'),
          headers: _headers,
          body: jsonEncode(body),
        )
        .timeout(_defaultTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote password set failed (${response.statusCode})');
    }
    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final generatedEntries = ((data['generated'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList();
    final generated = generatedEntries.firstWhere(
      (entry) => entry['email']?.toString() == email,
      orElse: () => const {},
    );
    return generated['password']?.toString();
  }

  Future<AdminAccessMember> createAccessMember({
    required String email,
    required String displayName,
    required LocalUserRole role,
    String? establishmentId,
    String? password,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/admin/access-members'),
          headers: _headers,
          body: jsonEncode({
            'email': email,
            'displayName': displayName,
            'role': role.apiValue,
            if (establishmentId != null && establishmentId.isNotEmpty)
              'establishmentId': establishmentId,
            if (password != null && password.isNotEmpty) 'password': password,
          }),
        )
        .timeout(_defaultTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception(
        'Remote create member failed (${response.statusCode}): ${response.body}',
      );
    }
    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final member = (data['member'] as Map?)?.cast<String, dynamic>();
    if (member == null) {
      throw Exception('Unexpected create member payload');
    }
    final oneTimePassword = data['password']?.toString() ?? '';
    return _mapAdminAccessMember({
      ...member,
      if (oneTimePassword.isNotEmpty) 'generatedPassword': oneTimePassword,
    });
  }

  Future<AdminAccessMember> updateAccessMember({
    required String email,
    String? displayName,
    String? establishmentId,
  }) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final encodedEmail = Uri.encodeComponent(email);
    final response = await _client
        .patch(
          Uri.parse('$_baseUrl/api/admin/access-members/$encodedEmail'),
          headers: _headers,
          body: jsonEncode({
            if (displayName != null) 'displayName': displayName,
            if (establishmentId != null) 'establishmentId': establishmentId,
          }),
        )
        .timeout(_defaultTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote update member failed (${response.statusCode})');
    }
    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final member = (data['member'] as Map?)?.cast<String, dynamic>();
    if (member == null) {
      throw Exception('Unexpected update member payload');
    }
    return _mapAdminAccessMember(member);
  }

  Future<void> deleteAccessMember(String email) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }
    final encodedEmail = Uri.encodeComponent(email);
    final response = await _client
        .delete(
          Uri.parse('$_baseUrl/api/admin/access-members/$encodedEmail'),
          headers: _headers,
        )
        .timeout(_defaultTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote delete member failed (${response.statusCode})');
    }
  }

  Future<String?> regenerateAccessPassword(String email) async {
    if (!AppConfig.hasRemoteConfig) {
      throw Exception('Remote config missing');
    }

    final response = await _client
        .post(
          Uri.parse('$_baseUrl/api/auth/provision'),
          headers: _headers,
          body: jsonEncode({'email': email, 'forceReset': true}),
        )
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote password reset failed (${response.statusCode})');
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    final generatedEntries = ((data['generated'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList();
    final generated = generatedEntries.firstWhere(
      (entry) => entry['email']?.toString() == email,
      orElse: () => const {},
    );
    return generated['password']?.toString();
  }

  Future<Map<String, dynamic>?> fetchNotePage({
    required String patientId,
    required String tabKey,
    required int pageNumber,
    String? scopeType,
    String? scopeId,
  }) async {
    if (!AppConfig.hasRemoteConfig) throw StateError('Remote config missing');

    final uri = Uri.parse('$_baseUrl/api/note-pages/$patientId').replace(
      queryParameters: {
        'tabKey': tabKey,
        'pageNumber': '$pageNumber',
        if (scopeType != null && scopeType.isNotEmpty) 'scopeType': scopeType,
        if (scopeId != null && scopeId.isNotEmpty) 'scopeId': scopeId,
        // A note read is a concurrency baseline, not a cacheable asset.
        // A browser-served 304 can otherwise leave SQLite on an older
        // revision and make the user's very first edit conflict with itself.
        '_syncRead': DateTime.now().microsecondsSinceEpoch.toString(),
      },
    );
    final response = await _client
        .get(uri, headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw NotePageReadException(response.statusCode);
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = payload['data'];
    if (payload['success'] != true ||
        data is! Map ||
        data['notePages'] is! List) {
      throw const FormatException('Unverified remote note response');
    }
    final pages = data['notePages'] as List;
    if (pages.isEmpty) return null;
    if (pages.length != 1 || pages.single is! Map) {
      throw const FormatException('Ambiguous remote note response');
    }
    final note = (pages.single as Map).cast<String, dynamic>();
    if (note['patientId'] != patientId ||
        note['tabKey'] != tabKey ||
        int.tryParse('${note['pageNumber']}') != pageNumber) {
      throw const FormatException('Remote note identity mismatch');
    }
    return note;
  }

  /// Fetches TOUTES les notes d'un patient en UNE seule requête HTTP.
  /// Endpoint serveur : `GET /api/note-pages/:patientId` SANS query
  /// `tabKey`/`pageNumber` → retourne toutes les pages de tous les
  /// onglets (Contexte de vie, Sanitaires-Notes, Préconisations,
  /// Plans, etc.).
  ///
  /// Utilisé au mount du VisitReportScreen pour précharger TOUTES
  /// les notes en SQLite avant que les NotesWidget se montent → la
  /// note écrite arrive en même temps que les autres infos du
  /// dossier (date naissance, cases à cocher, etc.). Demande
  /// utilisateur 2026-05-07 : « les notes écrites arrivent en même
  /// temps que les autres infos quand j'ouvre le dossier ».
  ///
  /// Retourne une liste vide si AppConfig.hasRemoteConfig=false ou
  /// si le serveur ne renvoie aucune note pour ce patient.
  Future<List<Map<String, dynamic>>> fetchAllNotePagesForPatient(
    String patientId,
  ) async {
    if (!AppConfig.hasRemoteConfig) return const [];

    final uri = Uri.parse('$_baseUrl/api/note-pages/$patientId').replace(
      queryParameters: {
        '_syncRead': DateTime.now().microsecondsSinceEpoch.toString(),
      },
    );
    final response = await _client
        .get(uri, headers: _headers)
        .timeout(_defaultTimeout);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Remote bulk note fetch failed (${response.statusCode})');
    }

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    final data = (payload['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ((data['notePages'] as List?) ?? const [])
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList();
  }

  Dossier _mapRemoteDossier(Map<String, dynamic> json) {
    final patientJson =
        (json['patient'] as Map?)?.cast<String, dynamic>() ?? const {};
    final housingJson =
        (json['housing'] as Map?)?.cast<String, dynamic>() ?? const {};
    final trustedPersonJson =
        (patientJson['trustedPerson'] as Map?)?.cast<String, dynamic>() ??
        const {};
    final occupantsList =
        (patientJson['occupants'] as List?)
            ?.whereType<Map>()
            .map((e) => Occupant.fromJson(e.cast<String, dynamic>()))
            .toList() ??
        const <Occupant>[];

    return Dossier(
      id: json['id']?.toString() ?? '',
      patient: Patient(
        id: patientJson['id']?.toString() ?? '',
        firstName: patientJson['firstName']?.toString() ?? '',
        lastName: patientJson['lastName']?.toString() ?? '',
        secondFirstName: patientJson['secondFirstName']?.toString() ?? '',
        secondLastName: patientJson['secondLastName']?.toString() ?? '',
        birthDate: patientJson['birthDate']?.toString() ?? '',
        phone: patientJson['phone']?.toString() ?? '',
        email: patientJson['email']?.toString() ?? '',
        address: patientJson['address']?.toString() ?? '',
        city: patientJson['city']?.toString() ?? '',
        cityId: patientJson['cityId']?.toString() ?? '',
        zipCode: patientJson['zipCode']?.toString() ?? '',
        familySituation: patientJson['familySituation']?.toString() ?? '',
        occupationStatus: patientJson['occupationStatus']?.toString() ?? '',
        incomeCategory: patientJson['incomeCategory']?.toString() ?? '',
        numberPeople: _parseInt(patientJson['numberPeople']),
        fiscalRevenue: _parseDouble(patientJson['fiscalRevenue']),
        occupants: occupantsList,
        apa: _parseBool(patientJson['apa']),
        invalidity: _parseBool(patientJson['invalidity']),
        invalidityTxt: patientJson['invalidityTxt']?.toString() ?? '',
        homeHelp: _parseBool(patientJson['homeHelp']),
        homeHelpTxt: patientJson['homeHelpTxt']?.toString() ?? '',
        dependenceTxt: patientJson['dependenceTxt']?.toString() ?? '',
        caisseRetraitePrincipale:
            patientJson['caisseRetraitePrincipale']?.toString() ?? '',
        caissesRetraiteComplementaires:
            patientJson['caissesRetraiteComplementaires']?.toString() ?? '',
        trustedPerson: TrustedPerson(
          name: trustedPersonJson['name']?.toString() ?? '',
          phone: trustedPersonJson['phone']?.toString() ?? '',
          email: trustedPersonJson['email']?.toString() ?? '',
        ),
      ),
      status: _mapStatus(json['status']?.toString()),
      ergoId: json['ergoId']?.toString() ?? '',
      visitDate: json['visitDate']?.toString(),
      airtableStage: json['airtableStage']?.toString(),
      airtableReportSentDate: json['airtableReportSentDate']?.toString(),
      housing: Housing(
        type: _mapHousingType(housingJson['typology']?.toString()),
        year: int.tryParse(housingJson['yearConstruction']?.toString() ?? ''),
        surface: double.tryParse(housingJson['surface']?.toString() ?? ''),
        heating: _mapHeatingMode(housingJson['heatingMode']?.toString()),
        accessibilityNotes:
            housingJson['accessibilityNotes']?.toString() ??
            housingJson['accessObservation']?.toString() ??
            '',
      ),
      autonomyNotes: json['autonomyNotes']?.toString() ?? '',
      // Extended dossier-level fields the server maps from the NocoDB row.
      compteAnah: json['compteAnah']?.toString() ?? '',
      natureAccompagnement: json['natureAccompagnement']?.toString() ?? '',
      envoiRapport: json['envoiRapport']?.toString() ?? '',
      personnesPresentesVisite:
          json['personnesPresentesVisite']?.toString() ?? '',
      beneficiaryPrepared: _parseBool(json['beneficiaryPrepared']),
      medicalContext: json['medicalContext'] is Map
          ? MedicalContext.fromJson(
              (json['medicalContext'] as Map).cast<String, dynamic>(),
            )
          : null,
      autonomy: json['autonomy'] is Map
          ? AutonomyData.fromJson(
              (json['autonomy'] as Map).cast<String, dynamic>(),
            )
          : null,
      plans: const {
        'PF1': FinancialPlan(id: 'PF1'),
        'PF2': FinancialPlan(id: 'PF2'),
        'PF3': FinancialPlan(id: 'PF3'),
      },
      createdAt:
          json['createdAt']?.toString() ?? DateTime.now().toIso8601String(),
      syncState: SyncState.synced,
    );
  }

  /// Lenient int parser — the server sometimes serialises numeric fields
  /// as strings ("3") or numbers (3 / 3.0). Returns null on any other
  /// value so callers can fall back to their own default.
  int? _parseInt(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  /// Lenient double parser (fiscalRevenue etc.).
  double? _parseDouble(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim().replaceAll(',', '.'));
    return null;
  }

  /// Lenient bool parser — server-side booleans may come as real `bool`,
  /// numeric (`0` / `1`) or stringified (`"true"` / `"oui"`).
  bool _parseBool(dynamic v) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final s = v.trim().toLowerCase();
      return s == 'true' || s == '1' || s == 'oui' || s == 'yes';
    }
    return false;
  }

  DossierStatus _mapStatus(String? status) {
    switch (status) {
      case 'Validé':
        return DossierStatus.GRANT_VALIDATED;
      case 'En cours':
        return DossierStatus.IN_PROGRESS;
      case 'Clos':
        return DossierStatus.CLOSED;
      case 'À visiter':
      default:
        return DossierStatus.TO_VISIT;
    }
  }

  HousingType _mapHousingType(String? value) {
    return value == 'Appartement' ? HousingType.APARTMENT : HousingType.HOUSE;
  }

  HeatingMode _mapHeatingMode(String? value) {
    switch ((value ?? '').toLowerCase()) {
      case 'gaz':
        return HeatingMode.GAS;
      case 'bois':
        return HeatingMode.WOOD;
      case 'fioul':
        return HeatingMode.OIL;
      default:
        return HeatingMode.ELECTRIC;
    }
  }

  WikiItem _mapWikiItem(Map<String, dynamic> json) {
    final rawTags = json['tags'];
    final tags = rawTags is List
        ? rawTags.map((tag) => tag.toString()).toList()
        : <String>[];
    return WikiItem(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      imageUrl: json['imageUrl']?.toString() ?? '',
      tags: tags,
      category: json['category']?.toString() ?? '',
      createdAt: json['createdAt']?.toString() ?? '',
      updatedAt: json['updatedAt']?.toString() ?? '',
    );
  }

  RetirementFund _mapRetirementFund(Map<String, dynamic> json) {
    return RetirementFund(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      phone: json['phone']?.toString() ?? '',
      audience: json['audience']?.toString() ?? '',
      requestMethod: json['requestMethod']?.toString() ?? '',
      requestDelay: json['requestDelay']?.toString() ?? '',
      aidAmount: json['aidAmount']?.toString() ?? '',
      therapistNote: json['therapistNote']?.toString() ?? '',
      website: json['website']?.toString() ?? '',
      logoUrl: json['logoUrl']?.toString() ?? '',
      lastEditedAt: json['lastEditedAt']?.toString(),
      createdAt:
          json['createdAt']?.toString() ??
          json['created_at']?.toString() ??
          json['updatedAt']?.toString(),
    );
  }

  AdminAccessMember _mapAdminAccessMember(Map<String, dynamic> json) {
    return AdminAccessMember(
      email: json['email']?.toString() ?? '',
      displayName: json['displayName']?.toString() ?? '',
      role: _mapRemoteRole(json['role']?.toString()),
      selectable: json['selectable'] == true,
      establishmentLabel: json['establishmentLabel']?.toString() ?? '',
      ergoLabel: json['ergoLabel']?.toString() ?? '',
      hasPassword: json['hasPassword'] == true,
      generatedPassword: json['generatedPassword']?.toString() ?? '',
      createdAt: json['createdAt']?.toString(),
    );
  }

  LocalUserRole _mapRemoteRole(String? role) {
    switch ((role ?? '').trim().toUpperCase()) {
      case 'ADMIN':
        return LocalUserRole.admin;
      case 'TECHNICIAN':
        return LocalUserRole.technician;
      case 'ERGO':
      default:
        return LocalUserRole.ergo;
    }
  }
}

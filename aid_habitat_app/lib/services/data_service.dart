import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../models/types.dart';
import '../models/dossier_refresh_phase.dart';
import '../models/visit_report_categories.dart';
import 'access_members_repository.dart';
import 'auth_service.dart';
import 'app_config.dart';
import 'connectivity_service.dart';
import 'dossier_repository.dart';
import 'document_repository.dart';
import 'note_repository.dart';
import 'nocodb_api_client.dart';
import 'nocodb_sync_service.dart';
import 'principal_retirement_fund_cache.dart';
import 'retirement_funds_repository.dart';
import 'sync_engine.dart';
import 'sync_repository.dart';
import 'wiki_repository.dart';
import 'visit_report_preparation.dart';

class DataService {
  DataService._internal()
    : _nocodbApiClient = NocodbApiClient(),
      _syncRepository = SyncRepository();

  DataService.forTesting({
    required NocodbApiClient apiClient,
    required SyncRepository syncRepository,
  }) : _nocodbApiClient = apiClient,
       _syncRepository = syncRepository;

  static final DataService _instance = DataService._internal();

  factory DataService() => _instance;

  final DossierRepository _dossierRepository = DossierRepository();
  final DocumentRepository _documentRepository = DocumentRepository();
  final NoteRepository _noteRepository = NoteRepository();
  final NocodbApiClient _nocodbApiClient;
  final SyncRepository _syncRepository;
  final NocodbSyncService _nocodbSyncService = NocodbSyncService();
  final AuthService _authService = AuthService();
  final WikiRepository _wikiRepository = WikiRepository();
  final RetirementFundsRepository _retirementFundsRepository =
      RetirementFundsRepository();
  final AccessMembersRepository _accessMembersRepository =
      AccessMembersRepository();
  final Map<String, Future<bool>> _documentRefreshInFlight =
      <String, Future<bool>>{};
  final StreamController<void> _dossierRecordsController =
      StreamController<void>.broadcast(sync: true);

  /// Émis dès que les lignes principales dossier/patient/logement sont
  /// disponibles dans SQLite. Les préchargements VAD, notes et référentiels
  /// peuvent continuer ensuite sans retarder le dashboard.
  Stream<void> get onDossierRecordsUpdated => _dossierRecordsController.stream;
  final _dossierRefreshController =
      StreamController<DossierRefreshPhase>.broadcast(sync: true);
  Stream<DossierRefreshPhase> get onDossierRefresh =>
      _dossierRefreshController.stream;

  Future<void> initialize() async {
    await _dossierRepository.initialize();
  }

  /// Réparation non destructive de la file au démarrage : réhabilite les
  /// erreurs réseau, remet en attente les opérations interrompues, puis
  /// restaure les indicateurs des conflits conservés. Aucun payload n'est supprimé
  /// automatiquement par ce passage.
  Future<void> purgeStaleSyncOperations({DateTime? interruptedBefore}) async {
    try {
      await _syncRepository.purgeStalePendingOperations(
        interruptedBefore: interruptedBefore,
      );
      // Un redémarrage ne constitue jamais un choix de résolution.
      final unstuckCount = await _syncRepository.restoreConflictedEntities();
      if (unstuckCount > 0) {
        // ignore: avoid_print
        print('[boot] $unstuckCount conflit(s) conservé(s) pour résolution');
      }
    } catch (_) {
      // ignore — cleanup is best-effort
    }
  }

  Future<bool> refreshLocalAuthStateFromRemote() async {
    try {
      final remoteUsers = await _nocodbApiClient.fetchLocalAuthState();
      if (remoteUsers.isEmpty) return false;
      return _authService.mergeRemoteUsers(remoteUsers);
    } catch (_) {
      return false;
    }
  }

  Future<List<Dossier>> fetchDossiers() async {
    return _dossierRepository.fetchAllDossiers();
  }

  /// Fetches a single dossier by its local id. Used when returning from
  /// the visit report to refresh the dossier screen's prop with the
  /// fresh patient / housing data.
  Future<Dossier?> fetchDossierById(String dossierLocalId) {
    return _dossierRepository.fetchDossierById(dossierLocalId);
  }

  /// Create a new beneficiary + dossier locally (works offline).
  /// A sync operation is automatically enqueued.
  ///
  /// Tous les champs admin (`natureAccompagnement`, `numberPeople`,
  /// `fiscalRevenue`, adresse) sont demandés à la création depuis 2026-04-30
  /// pour que le dossier ait dès le départ assez de données pour le
  /// rapport PDF.
  Future<Dossier> createDossierOffline({
    required String firstName,
    required String lastName,
    String ergoId = '',
    String natureAccompagnement = '',
    int numberPeople = 1,
    double? fiscalRevenue,
    String address = '',
    String city = '',
    String zipCode = '',
  }) async {
    return _dossierRepository.createDossierOffline(
      firstName: firstName,
      lastName: lastName,
      ergoId: ergoId,
      natureAccompagnement: natureAccompagnement,
      numberPeople: numberPeople,
      fiscalRevenue: fiscalRevenue,
      address: address,
      city: city,
      zipCode: zipCode,
    );
  }

  Future<List<WikiItem>> fetchWikiItems() async {
    return _wikiRepository.fetchAllItems();
  }

  Future<bool> refreshWikiItemsFromRemote() async {
    try {
      final remoteItems = await _nocodbApiClient.fetchWikiItems();
      if (remoteItems.isEmpty) return false;
      await _wikiRepository.mergeRemoteItems(remoteItems);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Update patient fields locally and enqueue a sync operation.
  Future<void> updatePatientLocal({
    required String patientLocalId,
    required Map<String, dynamic> updates,
  }) async {
    return _dossierRepository.updatePatientLocal(
      patientLocalId: patientLocalId,
      updates: updates,
    );
  }

  /// Met à jour le flag « bénéficiaire préparé » d'un dossier et le place
  /// dans la file de synchronisation pour les autres appareils.
  Future<void> setBeneficiaryPrepared({
    required String dossierLocalId,
    required bool prepared,
  }) {
    return _dossierRepository.setBeneficiaryPrepared(
      dossierLocalId: dossierLocalId,
      prepared: prepared,
    );
  }

  /// Creates a wiki item with an offline-first flow: the record is written
  /// to SQLite immediately (with a `local_draft_*` id) and a sync operation
  /// is enqueued. Works without network — the row is picked up by the sync
  /// engine as soon as connectivity returns.
  Future<WikiItem> createWikiItem({
    required String title,
    required String description,
    required String category,
    required List<String> tags,
    String imageDataUrl = '',
    String imageUrl = '',
  }) async {
    return _wikiRepository.createLocalDraft(
      title: title,
      description: description,
      category: category,
      tags: tags,
      imageDataUrl: imageDataUrl,
      imageUrl: imageUrl,
    );
  }

  /// Offline-first profile photo upload: encodes the file as a base64 data
  /// URL, stashes it in SQLite (`app_users.pending_photo_data_url`) so the
  /// UI can render it immediately, and enqueues a `profile_photo` sync op.
  /// Returns the data URL so the caller can display it optimistically —
  /// when the sync completes, the server-resolved URL replaces it in the
  /// `profile_photo_url` column.
  ///
  /// Refonte 2026-05-15 : on COMPRESSE la photo (max 1024px + JPEG 80)
  /// AVANT de l'enqueuer. Sans ça, une photo iPhone brut (~5-10 Mo)
  /// dépassait la limite Vercel de 4.5 Mo body → 413 Content Too Large
  /// → retry en boucle (« 7 tentatives ») sans aucune chance de
  /// succès. La compression amène la plupart des photos à <500 Ko,
  /// largement sous la limite.
  Future<String> uploadProfilePhoto(File imageFile) async {
    final rawBytes = await imageFile.readAsBytes();
    final dataUrl = _compressForUpload(rawBytes);
    await _authService.persistPendingProfilePhoto(dataUrl);
    SyncEngine().notify();
    return dataUrl;
  }

  /// Variante cross-platform : prend un data URL pré-encodé (Web-safe)
  /// et le persiste localement + enqueue le sync. Utilisée par
  /// `account_dialog._pickAndUploadPhoto` qui lit les bytes via
  /// `XFile.readAsBytes()` (fonctionne sur web où `dart:io.File` ne
  /// peut pas ouvrir un blob URL).
  ///
  /// Refonte 2026-05-15 : compression aussi appliquée ici (cf.
  /// `uploadProfilePhoto`). Le data URL passé peut contenir n'importe
  /// quel format/taille — on décode, resize, ré-encode en JPEG 80.
  Future<String> uploadProfilePhotoBytes(String dataUrl) async {
    final compressed = _compressDataUrlForUpload(dataUrl);
    await _authService.persistPendingProfilePhoto(compressed);
    SyncEngine().notify();
    return compressed;
  }

  /// Resize une image (bytes bruts) à `maxDim` pixels max sur le grand
  /// côté + ré-encode en JPEG quality 80 → renvoie un data URL prêt à
  /// être uploadé. Si le décodage échoue (format inconnu, fichier
  /// corrompu), on tombe sur l'envoi brut tel quel.
  String _compressForUpload(
    Uint8List rawBytes, {
    int maxDim = 1024,
    int quality = 80,
  }) {
    try {
      final decoded = img.decodeImage(rawBytes);
      if (decoded == null) {
        // Fallback : on n'arrive pas à décoder, on envoie tel quel.
        return 'data:image/jpeg;base64,${base64Encode(rawBytes)}';
      }
      final resized = (decoded.width > maxDim || decoded.height > maxDim)
          ? img.copyResize(
              decoded,
              width: decoded.width >= decoded.height ? maxDim : null,
              height: decoded.height > decoded.width ? maxDim : null,
              interpolation: img.Interpolation.average,
            )
          : decoded;
      final jpegBytes = img.encodeJpg(resized, quality: quality);
      return 'data:image/jpeg;base64,${base64Encode(jpegBytes)}';
    } catch (_) {
      return 'data:image/jpeg;base64,${base64Encode(rawBytes)}';
    }
  }

  /// Variante qui prend un data URL en entrée (déjà encodé) → décode
  /// le base64, applique `_compressForUpload`. Utilisé par les call
  /// sites web (XFile.readAsBytes() → data URL → ici).
  String _compressDataUrlForUpload(String dataUrl) {
    try {
      final commaIdx = dataUrl.indexOf(',');
      if (commaIdx < 0) return dataUrl;
      final base64Part = dataUrl.substring(commaIdx + 1);
      final raw = base64Decode(base64Part);
      return _compressForUpload(raw);
    } catch (_) {
      return dataUrl; // fallback : envoie le data URL tel quel.
    }
  }

  Future<Map<String, dynamic>> fetchAnahStatus() async {
    return _nocodbApiClient.fetchAnahStatus();
  }

  /// Directly fetch raw reference data from the backend. Most callers
  /// should use `ReferencesService()` which caches this in memory.
  Future<ReferencesPayload> fetchReferences() async {
    return _nocodbApiClient.fetchReferences();
  }

  Future<List<RetirementFund>> fetchRetirementFunds() async {
    return _retirementFundsRepository.fetchAllFunds();
  }

  /// Liste des noms de **caisses principales** pour le dropdown
  /// « Caisse princ. » de l'onglet Bénéficiaire > Admin.
  ///
  /// Source NocoDB : table `caisses_de_retraite` (principales),
  /// distincte de `caisses_de_retraite_complementaires`. On passe par
  /// l'endpoint serveur `/api/retirement-funds-principal` qui lit la
  /// bonne table — pas le repository local `retirement_funds` qui ne
  /// cache QUE les complémentaires (cf. `/api/retirement-funds`).
  ///
  /// Bug avant 2026-04-28 : ce getter renvoyait
  /// `_retirementFundsRepository.fetchAllNames()`, soit la liste des
  /// **complémentaires** par méprise — du coup le dropdown « Caisse
  /// princ. » et le dropdown « Caisse complém. » proposaient les
  /// mêmes options.
  ///
  Future<List<String>> fetchPrincipalRetirementFundNames() async {
    try {
      final names = await _nocodbApiClient.fetchPrincipalRetirementFundNames();
      if (names.isNotEmpty) {
        final cached = await PrincipalRetirementFundCache.instance.read();
        final byName = {
          for (final fund in cached) fund['name']!.trim().toLowerCase(): fund,
        };
        await PrincipalRetirementFundCache.instance.write(
          names
              .map(
                (name) =>
                    byName[name.trim().toLowerCase()] ??
                    {'id': '', 'name': name, 'phone': '', 'logoUrl': ''},
              )
              .toList(growable: false),
        );
        return names;
      }
    } catch (_) {
      // Le cache local reste la source de secours au démarrage offline.
    }
    return PrincipalRetirementFundCache.instance.readNames();
  }

  /// Refreshes the complete principal retirement-fund reference and stores it
  /// locally. The dedicated screen needs the phone and logo in addition to the
  /// names used by the visit-report picker.
  Future<bool> refreshPrincipalRetirementFundsFromRemote() async {
    try {
      final remoteFunds = await _nocodbApiClient
          .fetchPrincipalRetirementFunds();
      if (remoteFunds.isEmpty) return false;
      await PrincipalRetirementFundCache.instance.write(remoteFunds);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> refreshRetirementFundsFromRemote() async {
    try {
      final remoteFunds = await _nocodbApiClient.fetchRetirementFunds();
      if (remoteFunds.isEmpty) return false;
      await _retirementFundsRepository.mergeRemoteFunds(remoteFunds);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Offline-first retirement fund update: writes to SQLite immediately
  /// and enqueues a sync operation. The fund is pushed to the server when
  /// connectivity returns.
  Future<RetirementFund> updateRetirementFund(RetirementFund fund) async {
    return _retirementFundsRepository.updateLocalFund(fund);
  }

  /// Crée une nouvelle caisse de retraite côté serveur (NocoDB
  /// `caisses_de_retraite_complementaires`). Demande utilisateur
  /// 2026-05-12 : bouton « Ajouter une caisse de retraite » dans
  /// l'écran caisses. Le résultat serveur est ensuite re-pull via
  /// `refreshRetirementFundsFromRemote()` pour merger dans la liste
  /// locale.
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
    final created = await _nocodbApiClient.createRetirementFund(
      name: name,
      phone: phone,
      audience: audience,
      requestMethod: requestMethod,
      requestDelay: requestDelay,
      aidAmount: aidAmount,
      therapistNote: therapistNote,
      website: website,
      logoUrl: logoUrl,
    );
    // Re-pull la liste complète pour merger en SQLite local et que
    // l'écran appelant puisse re-fetchAll proprement.
    try {
      await refreshRetirementFundsFromRemote();
    } catch (_) {
      /* best-effort */
    }
    return created;
  }

  Future<void> deleteRetirementFund(String fundId) async {
    await _nocodbApiClient.deleteRetirementFund(fundId);
    await _retirementFundsRepository.deleteLocalFund(fundId);
  }

  /// Pulls the latest admin access list from the server and merges into
  /// SQLite + propagates to `app_users`. Used only for offline login
  /// support — the app no longer exposes any admin UI; all member
  /// management happens on NocoDB. Errors swallowed.
  Future<bool> refreshAdminAccessMembersFromRemote() async {
    try {
      final remote = await _nocodbApiClient.fetchAdminAccessMembers();
      if (remote.isEmpty) return false;
      await _accessMembersRepository.mergeRemoteMembers(remote);
      // Propagate to app_users so ergos provisioned on NocoDB can log in
      // offline after the first successful sync.
      await _authService.mergeRemoteUsers(
        remote.map(_accessMemberToAuthUserMap).toList(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Converts an [AdminAccessMember] into the shape [AuthService.mergeRemoteUsers]
  /// expects so new ergos provisioned on the server can log in offline.
  Map<String, dynamic> _accessMemberToAuthUserMap(AdminAccessMember m) {
    return {
      'email': m.email,
      'displayName': m.displayName,
      'role': m.role.apiValue,
      'establishmentId': m.establishmentLabel,
      'ergoLabel': m.ergoLabel,
      'isActive': m.selectable,
      'scopes': const <Map<String, dynamic>>[],
    };
  }

  /// Updates a wiki item offline-first: edits are persisted to SQLite and a
  /// sync operation is enqueued. If [newImageDataUrl] is provided, it is
  /// stored in `pending_image_data_url` and uploaded on next sync.
  Future<WikiItem> updateWikiItem(
    WikiItem item, {
    String? newImageDataUrl,
  }) async {
    return _wikiRepository.updateLocalItem(item, imageDataUrl: newImageDataUrl);
  }

  Future<void> deleteWikiItem(String itemId) {
    return _wikiRepository.deleteLocalItem(itemId);
  }

  Future<List<DocItem>> fetchDocuments(String patientId) async {
    return _documentRepository.fetchDocuments(patientId);
  }

  /// Réhabilite les `upload_file` ops `failed` (cf. doc dans
  /// `SyncRepository.rehabFailedDocumentUploads`). Exposé publiquement
  /// pour permettre à `_generateReport` d'auto-débloquer une vieille
  /// op échouée AVANT le runSync — sans ça la nouvelle génération
  /// retombait en `_enqueueReportForLater` à cause d'une vieille op
  /// stuck (typiquement le 403 finalize transient signalé 2026-04-29).
  Future<int> rehabFailedDocumentUploads() async {
    try {
      final n = await _syncRepository.rehabFailedDocumentUploads();
      if (n > 0) SyncEngine().notify();
      return n;
    } catch (_) {
      return 0;
    }
  }

  Future<bool> refreshDocumentsFromRemote(String patientId) {
    final key = patientId.trim();
    if (key.isEmpty) return Future.value(false);
    final existing = _documentRefreshInFlight[key];
    if (existing != null) return existing;

    final future = _refreshDocumentsFromRemoteUncoalesced(key);
    _documentRefreshInFlight[key] = future;
    future.whenComplete(() {
      if (_documentRefreshInFlight[key] == future) {
        _documentRefreshInFlight.remove(key);
      }
    });
    return future;
  }

  Future<bool> _refreshDocumentsFromRemoteUncoalesced(String patientId) async {
    // 1. Auto-débloquage : avant tout fetch, on réhabilite les
    //    `upload_file` ops bloquées en `failed` → le SyncEngine va
    //    les retenter au prochain cycle. Idempotent côté serveur (dédup
    //    par `documentLocalId`), donc retry safe.
    //
    //    Demande utilisateur 2026-04-29 : « je ne dois pas avoir à
    //    faire ces reload à chaque fois. Tu dois pouvoir anticiper
    //    cela ». Sans ce hook, un upload échoué une fois avec une
    //    erreur non-transient (4xx, parse, etc.) restait stuck à vie
    //    en local — l'utilisateur voyait son doc localement mais pas
    //    sur les autres devices.
    try {
      final rehabbed = await _syncRepository.rehabFailedDocumentUploads();
      final recovered = await _syncRepository
          .recoverInterruptedDocumentUploads();
      if (rehabbed > 0 || recovered > 0) {
        // Notifie le SyncEngine pour qu'il pousse sans attendre les
        // 60 s du timer périodique → le doc apparaît côté serveur
        // dans les secondes qui suivent.
        SyncEngine().notify();
      }
    } catch (_) {
      // Best-effort : un échec de rehab ne doit pas bloquer le fetch.
    }

    // 2. Fetch remote.
    try {
      final remoteDocuments = await _nocodbApiClient.fetchDocuments(patientId);
      // BUG fix 2026-04-29 : avant, `if (remoteDocuments.isEmpty) return false;`
      // empêchait le merge même quand l'API renvoyait correctement une
      // liste vide. Conséquence : le local cache stale n'était jamais
      // purgé. Maintenant on merge TOUJOURS, l'empty list est un état
      // valide qui doit purger les docs locaux `synced` orphelins.
      await _documentRepository.mergeRemoteDocuments(
        patientId,
        remoteDocuments,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<DocItem> importDocument({
    required String patientId,
    required String filePath,
    List<String> tags = const ['Autre'],
    String? title,
    int? categoryOrder,
  }) async {
    return _documentRepository.importDocument(
      patientId: patientId,
      sourceFile: File(filePath),
      tags: tags,
      title: title,
      categoryOrder: categoryOrder,
    );
  }

  /// Variante web : importe directement les bytes d'une photo
  /// (compressée) sans passer par un File. Utilisé par l'onglet
  /// Photos du relevé de visite quand on tourne en PWA, et par le
  /// bouton « Générer le rapport » pour pousser le PDF dans
  /// l'espace Documents du dossier.
  Future<DocItem> importDocumentBytes({
    required String patientId,
    required List<int> bytes,
    required String fileName,
    List<String> tags = const ['Autre'],
    String? title,
    int? categoryOrder,
    String? dossierId,

    /// Voir [DocumentRepository.importDocumentBytes] : id déterministe
    /// pour la dédup (cas typique : rapport PDF d'un dossier).
    String? localId,
  }) async {
    return _documentRepository.importDocumentBytes(
      patientId: patientId,
      bytes: bytes,
      fileName: fileName,
      tags: tags,
      title: title,
      categoryOrder: categoryOrder,
      dossierId: dossierId,
      localId: localId,
    );
  }

  /// Insère un doc déjà sauvegardé côté serveur — skip la queue
  /// upload (évite le 413 Vercel sur les PDFs > 4.5 MB).
  Future<DocItem> importDocumentRemoteOnly({
    required String patientId,
    required List<int> bytes,
    required String fileName,
    required String remoteUuid,
    List<String> tags = const ['Autre'],
    String? title,
    int? categoryOrder,
    String? dossierId,
    String? clientDocumentId,
  }) async {
    return _documentRepository.importDocumentRemoteOnly(
      patientId: patientId,
      bytes: bytes,
      fileName: fileName,
      remoteUuid: remoteUuid,
      tags: tags,
      title: title,
      categoryOrder: categoryOrder,
      dossierId: dossierId,
      clientDocumentId: clientDocumentId,
    );
  }

  Future<void> hideObsoleteReportDocuments({
    required String patientId,
    required String dossierId,
    String keepLocalId = '',
  }) async {
    await _documentRepository.hideObsoleteReportDocuments(
      patientId: patientId,
      dossierId: dossierId,
      keepLocalId: keepLocalId,
    );
  }

  /// Renomme un document et/ou met à jour ses tags. Utilisé par
  /// l'onglet Photos (dialog plein écran) pour permettre à l'ergo de
  /// renommer une photo et de toggle le tag `__pdf_no_label` qui
  /// contrôle l'affichage du label-overlay dans le rapport PDF.
  /// Synchronisé à NocoDB via le sync engine.
  Future<void> updateDocumentMetadata({
    required String documentId,
    required String title,
    required List<String> tags,
  }) async {
    await _documentRepository.updateDocumentMetadata(
      documentId: documentId,
      title: title,
      tags: tags,
    );
  }

  /// Met à jour les tags + l'ordre dans la catégorie visite d'un
  /// document (Logement / Accessibilité / Sanitaires / À classer).
  /// Utilisé par l'onglet Photos pour déplacer une photo entre
  /// catégories ou la sortir d'une catégorie. Voir
  /// [DocumentRepository.setVisitCategorization].
  Future<void> setDocumentVisitCategorization({
    required String documentId,
    required List<String> tags,
    int? categoryOrder,
  }) async {
    await _documentRepository.setVisitCategorization(
      documentId: documentId,
      tags: tags,
      categoryOrder: categoryOrder,
    );
  }

  /// Réordonne plusieurs documents d'une catégorie en une fois
  /// (drag-to-reorder). Voir
  /// [DocumentRepository.reorderVisitCategory].
  Future<void> reorderVisitCategoryDocuments({
    required List<String> orderedDocumentIds,
  }) async {
    await _documentRepository.reorderVisitCategory(
      orderedDocumentIds: orderedDocumentIds,
    );
  }

  /// Supprime un document. Voir [DocumentRepository.deleteDocument].
  Future<void> deleteDocument(String documentId) async {
    await _documentRepository.deleteDocument(documentId);
  }

  /// Lit les observations de synthèse d'un dossier (Projet usager,
  /// Résumé préconisations, Observations équipements). Renvoie un
  /// objet vide si aucune ligne n'existe encore.
  Future<ObservationsSynthese> fetchObservations(String dossierId) async {
    final existing = await _dossierRepository.fetchObservations(dossierId);
    return existing ?? ObservationsSynthese(dossierId: dossierId);
  }

  /// Upsert local + sync NocoDB des observations de synthèse.
  /// Voir [DossierRepository.upsertObservations].
  Future<void> upsertObservations(
    String dossierId,
    ObservationsSynthese observations,
  ) async {
    await _dossierRepository.upsertObservations(dossierId, observations);
  }

  /// Génère le rapport PDF côté serveur et renvoie ses bytes + nom
  /// de fichier proposé. Voir
  /// [NocodbApiClient.downloadVisitReport]. Le caller est responsable
  /// de l'ouverture / sauvegarde / partage des bytes — ce service ne
  /// touche pas au filesystem.
  ///
  /// Avant l'envoi, on collecte les **assets locaux non-encore-syncés**
  /// (photos VAD + plans) et on les embarque inline dans la requête
  /// multipart. Robuste face à un sync NocoDB intermittent : si l'ergo
  /// clique « Générer » pendant qu'une partie des photos vient juste
  /// d'être uploadée et l'autre pas, le serveur a quand même tous les
  /// bytes nécessaires (les inline gagnent sur la lecture NocoDB).
  Future<
    ({
      Uint8List bytes,
      String fileName,
      Map<String, dynamic>? stats,
      String? savedDocUuid,
    })
  >
  downloadVisitReport({required String dossierId}) async {
    // Résolution patientId à partir du dossierId — nécessaire pour
    // récupérer les documents et notes scopés au patient. Si le dossier
    // est introuvable localement, on tombe sur les listes vides → POST
    // simple sans body (comportement v1).
    String? patientId;
    try {
      final dossier = await _dossierRepository.fetchDossierById(dossierId);
      patientId = dossier?.patient.id;
    } catch (_) {
      // The report guard below requires a resolved patient scope.
    }

    if (patientId == null || patientId.isEmpty) {
      throw StateError(
        'Le dossier doit être chargé avant de générer le rapport.',
      );
    }
    if (await countPendingReportPrerequisites(
              dossierId: dossierId,
              patientId: patientId,
            ) >
            0 ||
        await countConflictingReportPrerequisites(
              dossierId: dossierId,
              patientId: patientId,
            ) >
            0) {
      throw StateError(
        'Des modifications attendent encore leur confirmation sur le serveur.',
      );
    }

    var inlineDocs = const <InlineDocumentBytes>[];
    var inlineDocOrder = const <InlineDocumentOrder>[];
    var inlinePlans = const <InlinePlanBytes>[];
    try {
      inlineDocs = await _documentRepository.fetchVisitReportInlineBytes(
        patientId,
      );
    } catch (e) {
      // ignore: avoid_print
      print('[report] inline docs lookup failed: $e');
    }
    try {
      inlineDocOrder = await _documentRepository.fetchVisitReportPhotoOrder(
        patientId,
      );
    } catch (e) {
      // ignore: avoid_print
      print('[report] inline doc order lookup failed: $e');
    }
    try {
      inlinePlans = await _noteRepository.fetchPlanReportInlineBytes(
        patientId,
        dossierId: dossierId,
      );
    } catch (e) {
      // ignore: avoid_print
      print('[report] inline plans lookup failed: $e');
    }

    if (inlineDocs.isNotEmpty || inlinePlans.isNotEmpty) {
      // ignore: avoid_print
      print(
        '[report] inline assets joints à la requête : '
        '${inlineDocs.length} doc(s) + ${inlinePlans.length} plan(s)',
      );
    }

    return _nocodbApiClient.downloadVisitReport(
      dossierId: dossierId,
      inlineDocuments: inlineDocs,
      inlineDocumentOrder: inlineDocOrder,
      inlinePlans: inlinePlans,
    );
  }

  Future<List<LocalNotePageSnapshot>> fetchLocalNotePages({
    required String patientId,
    required String dossierId,
    String tabKey = 'Plans',
  }) => _noteRepository.fetchLocalNotePages(
    patientId: patientId,
    dossierId: dossierId,
    tabKey: tabKey,
  );

  Future<int> duplicateLocalNotePage({
    required String patientId,
    required String dossierId,
    String tabKey = 'Plans',
    required int sourcePageNumber,
    String? previewDataUrl,
  }) => _noteRepository.duplicateLocalNotePage(
    patientId: patientId,
    dossierId: dossierId,
    tabKey: tabKey,
    sourcePageNumber: sourcePageNumber,
    previewDataUrl: previewDataUrl,
  );

  Future<String?> fetchNoteDrawingJson({
    required String patientId,
    required String tabKey,
    int pageNumber = 0,
    String? dossierId,
  }) async {
    return _noteRepository.fetchDrawingJson(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      dossierId: dossierId,
    );
  }

  /// Pass-through pour la migration des anciennes notes SDB/WC vers le
  /// tabKey partagé `Sanitaires-Notes`. Voir
  /// [NoteRepository.purgeLegacySanitairesNotes].
  Future<int> purgeLegacySanitairesNotes(String patientId) {
    return _noteRepository.purgeLegacySanitairesNotes(patientId);
  }

  /// Read-only evidence for image-only or empty historical plan pages.
  Future<LocalNotePageSnapshot?> fetchRemotePlanPage({
    required String patientId,
    required int pageNumber,
  }) async {
    final note = await _nocodbApiClient.fetchNotePage(
      patientId: patientId,
      tabKey: 'Plans',
      pageNumber: pageNumber,
    );
    if (note == null) return null;
    return LocalNotePageSnapshot(
      pageNumber: pageNumber,
      drawingJson: note['drawingJson']?.toString() ?? '',
      textContent: note['textContent']?.toString() ?? '',
      planPhase: planPhaseFromDb(note['planPhase']?.toString()),
      previewDataUrl: note['previewDataUrl']?.toString(),
      remoteUrl: note['remoteUrl']?.toString(),
    );
  }

  Future<bool> refreshNotePageFromRemote({
    required String patientId,
    required String tabKey,
    int pageNumber = 0,
    String? dossierId,
    String? scopeType,
    String? scopeId,
  }) async {
    try {
      final remoteNote = await _nocodbApiClient.fetchNotePage(
        patientId: patientId,
        tabKey: tabKey,
        pageNumber: pageNumber,
        scopeType: scopeType,
        scopeId: scopeId,
      );
      if (remoteNote == null) return false;
      return _noteRepository.mergeRemoteNotePage(
        patientId: patientId,
        tabKey: tabKey,
        pageNumber: pageNumber,
        dossierId: dossierId ?? remoteNote['dossierId']?.toString(),
        drawingJson: remoteNote['drawingJson']?.toString() ?? '',
        textContent: remoteNote.containsKey('textContent')
            ? remoteNote['textContent']?.toString() ?? ''
            : null,
        remotePath: remoteNote['remotePath']?.toString(),
        remoteUrl: remoteNote['remoteUrl']?.toString(),
        updatedAt: remoteNote['updatedAt']?.toString(),
        // Le serveur renvoie 'avant' / 'apres' / null — on transmet
        // tel quel à mergeRemoteNotePage qui se charge du fallback
        // sur la valeur locale si la clé est absente.
        planPhase: remoteNote['planPhase']?.toString(),
        revision: remoteNote['revision']?.toString(),
      );
    } catch (_) {
      return false;
    }
  }

  /// Pull bulk : récupère TOUTES les notes d'un patient en 1 seul
  /// HTTP request et les merge en SQLite. À appeler au mount du
  /// VisitReportScreen (et idéalement plus tôt, dès que le dossier
  /// devient sélectionné dans la liste) pour que les NotesWidget
  /// affichent la note instantanément à l'arrivée sur le screen.
  ///
  /// Avant 2026-05-07 : chaque NotesWidget faisait son propre fetch
  /// au mount → la note arrivait 1-2 s après les autres infos du
  /// dossier (déjà chargées via le pull workspace). Désormais le
  /// bulk pull précède le mount des widgets → tout arrive ensemble.
  ///
  /// Renvoie le nombre de notes effectivement mergées (utile pour
  /// log/debug). Best-effort, errors swallowed.
  Future<int> refreshAllNotePagesForPatient(String patientId) async {
    try {
      final remoteNotes = await _nocodbApiClient.fetchAllNotePagesForPatient(
        patientId,
      );
      if (remoteNotes.isEmpty) return 0;
      var merged = 0;
      for (final remote in remoteNotes) {
        final tabKey = remote['tabKey']?.toString() ?? '';
        if (tabKey.isEmpty) continue;
        final pageNumberRaw = remote['pageNumber'];
        final pageNumber = pageNumberRaw is int
            ? pageNumberRaw
            : int.tryParse(pageNumberRaw?.toString() ?? '') ?? 0;
        final didMerge = await _noteRepository.mergeRemoteNotePage(
          patientId: patientId,
          tabKey: tabKey,
          pageNumber: pageNumber,
          dossierId: remote['dossierId']?.toString(),
          drawingJson: remote['drawingJson']?.toString() ?? '',
          textContent: remote.containsKey('textContent')
              ? remote['textContent']?.toString() ?? ''
              : null,
          remotePath: remote['remotePath']?.toString(),
          remoteUrl: remote['remoteUrl']?.toString(),
          updatedAt: remote['updatedAt']?.toString(),
          planPhase: remote['planPhase']?.toString(),
          revision: remote['revision']?.toString(),
        );
        if (didMerge) merged += 1;
      }
      return merged;
    } catch (_) {
      return 0;
    }
  }

  Future<Map<String, dynamic>?> noteConflictDetails(String operationId) =>
      _syncRepository.noteConflictDetails(operationId);

  Future<bool> repairMissingNoteIdentity(String operationId) async {
    final details = await _syncRepository.noteConflictDetails(operationId);
    if (details == null || details['errorCode'] != 'NOTE_PAGE_RECORD_MISSING') {
      return false;
    }
    try {
      final remote = await _nocodbApiClient.findLegacyNoteForRevision(
        patientId: details['patientId']?.toString() ?? '',
        dossierId: details['dossierId']?.toString() ?? '',
        scopeType: details['scopeType']?.toString() ?? '',
        tabKey: details['tabKey']?.toString() ?? '',
        pageNumber: int.tryParse('${details['pageNumber']}') ?? -1,
        expectedRevision: details['expectedRevision']?.toString(),
        writeId: details['writeId']?.toString(),
      );
      if (remote == null) return false;
      return _syncRepository.repairMissingNoteIdentity(
        operationId,
        writeId: details['writeId']?.toString() ?? '',
        remote: remote,
      );
    } catch (_) {
      return false;
    }
  }

  String? _noteConflictResolutionFailure;
  String? get noteConflictResolutionFailure => _noteConflictResolutionFailure;

  Future<bool> resolveNoteConflictKeepingLocal(String operationId) async {
    _noteConflictResolutionFailure = null;
    final session = SyncSessionScope();
    try {
      return await session.run(() async {
        final details = await _syncRepository.noteConflictDetails(
          operationId,
          forExplicitResolution: true,
        );
        session.check();
        if (details == null) {
          _noteConflictResolutionFailure =
              'La note a changé ou son auteur doit être vérifié. Rouvrez les détails.';
          return false;
        }
        final remote = await _nocodbApiClient.fetchNoteForExplicitLocalChoice(
          patientId: details['patientId'] as String,
          dossierId: details['dossierId']?.toString() ?? '',
          scopeType: details['scopeType'] as String,
          scopeId: details['scopeId'] as String,
          tabKey: details['tabKey'] as String,
          pageNumber: int.tryParse('${details['pageNumber']}') ?? -1,
          subTabKey: details['subTabKey']?.toString(),
        );
        session.check();
        final resolved = await _syncRepository.resolveNoteConflictKeepingLocal(
          operationId,
          observedRevision: remote?['revision']?.toString(),
          verifiedRemoteMissing: remote == null,
          explicitSnapshot: details,
          observedRemote: remote,
          checkSession: session.check,
        );
        if (!resolved) {
          _noteConflictResolutionFailure =
              'La note ou son état a changé pendant la vérification. Réessayez.';
        }
        return resolved;
      });
    } catch (error) {
      _noteConflictResolutionFailure = !session.isCurrent
          ? 'Le compte connecté a changé. Rouvrez les détails avec le compte auteur.'
          : error is NotePageReadException
          ? 'Lecture de la note sur le serveur impossible (HTTP ${error.statusCode}).'
          : error is FormatException
          ? 'L’adresse de la note sur le serveur ne peut pas être vérifiée.'
          : 'Le serveur est momentanément inaccessible. Réessayez avec la connexion active.';
      return false;
    }
  }

  Future<bool> resolveNoteConflictUsingServer(String operationId) async {
    final details = await _syncRepository.noteConflictDetails(operationId);
    if (details == null) return false;
    final patientId = details['patientId']?.toString() ?? '';
    final tabKey = details['tabKey']?.toString() ?? '';
    if (patientId.isEmpty || tabKey.isEmpty) return false;
    final pageRaw = details['pageNumber'];
    final pageNumber = pageRaw is int
        ? pageRaw
        : int.tryParse(pageRaw?.toString() ?? '') ?? 0;
    final remote = await _nocodbApiClient.fetchNotePage(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      scopeType: details['scopeType']?.toString(),
      scopeId: details['scopeId']?.toString(),
    );
    if (remote == null) return false;
    return _syncRepository.resolveNoteConflictUsingServer(operationId, remote);
  }

  Future<void> saveNoteDrawingJson({
    required String patientId,
    required String tabKey,
    required String drawingJson,
    int pageNumber = 0,
    String? previewDataUrl,
    String? dossierId,
    String? scopeType,
    String? scopeId,
    required SyncMutationOrigin mutationOrigin,
  }) async {
    await _noteRepository.saveDrawingJson(
      patientId: patientId,
      tabKey: tabKey,
      drawingJson: drawingJson,
      pageNumber: pageNumber,
      previewDataUrl: previewDataUrl,
      dossierId: dossierId,
      scopeType: scopeType,
      scopeId: scopeId,
      mutationOrigin: mutationOrigin,
    );
  }

  /// Met à jour la phase (avant / après / non classé) d'un dessin de
  /// l'onglet Plans. Voir [NoteRepository.setPlanPhase].
  Future<void> setNotePlanPhase({
    required String patientId,
    required String tabKey,
    required int pageNumber,
    required PlanPhase? phase,
  }) async {
    await _noteRepository.setPlanPhase(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      phase: phase,
    );
  }

  /// Lit la phase courante d'un dessin Plans (null = non classé).
  Future<PlanPhase?> fetchNotePlanPhase({
    required String patientId,
    required String tabKey,
    int pageNumber = 0,
  }) async {
    return _noteRepository.fetchPlanPhase(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
    );
  }

  Future<void> updatePatientFields(
    String patientLocalId,
    Map<String, dynamic> fields,
  ) async {
    await _dossierRepository.updatePatientFields(patientLocalId, fields);
  }

  Future<void> updateHousingFields(
    String patientLocalId,
    Map<String, dynamic> fields,
  ) async {
    await _dossierRepository.updateHousingFields(patientLocalId, fields);
  }

  Future<void> updateDossierFields(
    String dossierLocalId,
    Map<String, dynamic> fields,
  ) async {
    await _dossierRepository.updateDossierFields(dossierLocalId, fields);
  }

  Future<Map<String, dynamic>> fetchFormData(
    String patientId,
    String formKey,
  ) async {
    return _dossierRepository.fetchFormData(patientId, formKey);
  }

  Future<void> saveFormData(
    String patientId,
    String formKey,
    Map<String, dynamic> data,
  ) async {
    await _dossierRepository.saveFormData(patientId, formKey, data);
  }

  Future<List<SyncOperation>> fetchPendingOperations() async {
    return _syncRepository.fetchRunnableOperations();
  }

  Future<bool> refreshWorkspaceFromRemote() async {
    final session = SyncSessionScope.current ?? SyncSessionScope();
    var recordsReady = false;
    if (session.isCurrent) {
      _dossierRefreshController.add(DossierRefreshPhase.loading);
    }
    try {
      // Use the raw-payload path so ALL server-returned fields (including
      // those with no Dart model representation — cheminement_*, rooms_json,
      // heating_details_json, medicalContext, autonomy, occupants, etc.)
      // are persisted to SQLite. UPDATE semantics inside
      // mergeRemoteDossierPayloads préserve aussi les colonnes réellement
      // locales que le serveur ne connaît pas.
      final rawPayloads = await _nocodbApiClient.fetchDossierPayloads();
      session.check();
      if (rawPayloads.isNotEmpty) {
        await _dossierRepository.mergeRemoteDossierPayloads(rawPayloads);
      }
      session.check();
      recordsReady = true;
      _dossierRecordsController.add(null);
      _dossierRefreshController.add(DossierRefreshPhase.ready);
      // Les données globales doivent être terminées AVANT que le
      // SyncEngine annonce la fin du pull. L'ancien fire-and-forget
      // pouvait laisser Bibliothèque et Caisses vides après une
      // resynchronisation, sans nouvel événement pour rafraîchir l'UI.
      await Future.wait([
        refreshLocalAuthStateFromRemote(),
        refreshWikiItemsFromRemote(),
        refreshRetirementFundsFromRemote(),
        refreshPrincipalRetirementFundsFromRemote(),
      ]);

      // Précharge aussi les tables structurées qui ne font pas partie du
      // payload principal `/api/dossiers`. Sans ce passage, un nouvel
      // appareil ne récupérait SDB/WC, mesures, observations et
      // préconisations qu'après avoir ouvert chaque relevé individuellement.
      // Le pool borné évite de saturer l'API lorsqu'un admin voit tous les
      // dossiers.
      await _preloadWorkspaceDossierChildren(rawPayloads);

      // Précharge toutes les notes des dossiers accessibles. Sans ce
      // warmup, seules les notes déjà ouvertes sur cet iPad existaient
      // en SQLite : après une reconnexion puis un passage hors ligne,
      // certains dossiers affichaient donc une note vide alors que son
      // contenu était bien présent sur le serveur.
      await _preloadWorkspaceNotePages(rawPayloads);
      // Warmup ANAH — la fonction Vercel `/api/anah-status` n'est appelée
      // qu'à l'ouverture de l'écran ANAH. Sans ce ping au pull workspace,
      // un cold start peut faire attendre 3-10 s la 1ère fois que
      // l'utilisateur clique sur ANAH après une période d'inactivité.
      // En la pinguant ici (fire-and-forget), elle est chaude au moment
      // où l'utilisateur navigue vers l'écran. Demande utilisateur
      // 2026-05-06 : « la première requête après inactivité doit
      // prendre moins de 3 sec ».
      // ignore: discarded_futures
      _nocodbApiClient.fetchAnahStatus().catchError((_) => <String, dynamic>{});
      return true;
    } catch (e) {
      if (!recordsReady && session.isCurrent) {
        _dossierRefreshController.add(DossierRefreshPhase.failed);
      }
      // Avant : `catch (_) { return false; }` → impossible de diagnostiquer
      // un état "pages vides" causé par 401 / 500 / timeout serveur. On
      // logue désormais l'erreur (visible dans `flutter run`) tout en
      // gardant le comportement non-bloquant (retour false → l'app reste
      // utilisable en mode offline-first sur le cache local).
      // ignore: avoid_print
      print('[refreshWorkspace] ERROR: $e');
      return false;
    }
  }

  /// Refreshes the editable dossier records without warming every global
  /// reference and every patient's notes. Used when a visit is opened so a
  /// second device sees the latest beneficiary, housing and context values
  /// immediately, without delaying the initial local render.
  Future<bool> refreshDossierRecordsFromRemote() async {
    final session = SyncSessionScope.current ?? SyncSessionScope();
    try {
      final rawPayloads = await _nocodbApiClient.fetchDossierPayloads();
      session.check();
      if (rawPayloads.isNotEmpty) {
        await _dossierRepository.mergeRemoteDossierPayloads(rawPayloads);
      }
      session.check();
      _dossierRecordsController.add(null);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> syncCurrentCoralieDossiers() =>
      _nocodbApiClient.syncCurrentCoralieDossiers();

  Future<Map<String, dynamic>> previewCurrentDossiersRefresh() =>
      _nocodbApiClient.previewCurrentDossiersRefresh();

  Future<Map<String, dynamic>> applyCurrentDossiersRefresh(
    String previewId,
    List<String> selectedIds,
  ) => _nocodbApiClient.applyCurrentDossiersRefresh(previewId, selectedIds);

  Future<Map<String, dynamic>> importCurrentCoralieNotes() =>
      _nocodbApiClient.importCurrentCoralieNotes();

  Future<void> _preloadWorkspaceNotePages(
    List<Map<String, dynamic>> rawPayloads,
  ) async {
    final patientIds = rawPayloads
        .map((raw) {
          final patient = (raw['patient'] as Map?)?.cast<String, dynamic>();
          return patient?['id']?.toString().trim() ?? '';
        })
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);

    // Petit pool borné : un compte admin peut voir tous les dossiers,
    // mais on ne veut pas lancer 20 requêtes simultanées sur l'iPad.
    const concurrency = 4;
    for (var start = 0; start < patientIds.length; start += concurrency) {
      final end = (start + concurrency).clamp(0, patientIds.length);
      await Future.wait(
        patientIds.sublist(start, end).map(refreshAllNotePagesForPatient),
      );
    }
  }

  Future<void> _preloadWorkspaceDossierChildren(
    List<Map<String, dynamic>> rawPayloads,
  ) async {
    final dossierIds = rawPayloads
        .map((raw) => raw['id']?.toString().trim() ?? '')
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);

    // Chaque dossier déclenche quatre petites lectures. Deux dossiers à la
    // fois gardent une charge réseau prévisible sur NocoDB et EasyPanel.
    const concurrency = 2;
    for (var start = 0; start < dossierIds.length; start += concurrency) {
      final end = (start + concurrency).clamp(0, dossierIds.length);
      await Future.wait(
        dossierIds.sublist(start, end).map(refreshDossierChildTablesFromRemote),
      );
    }
  }

  /// Pulls diagnostic sanitaires for [dossierId] from the server and
  /// merges into SQLite. No-op + returns false when offline or when the
  /// local row has pending unsynced edits. Errors swallowed.
  Future<bool> refreshDiagnosticSanitaireFromRemote(String dossierId) async {
    try {
      return await _dossierRepository.refreshDiagnosticSanitaireFromRemote(
        dossierId,
      );
    } catch (_) {
      return false;
    }
  }

  Future<bool> refreshMesuresFromRemote(String dossierId) async {
    try {
      return await _dossierRepository.refreshMesuresFromRemote(dossierId);
    } catch (_) {
      return false;
    }
  }

  Future<bool> refreshObservationsFromRemote(String dossierId) async {
    try {
      return await _dossierRepository.refreshObservationsFromRemote(dossierId);
    } catch (_) {
      return false;
    }
  }

  /// Pulls visit recommendations for [dossierId] from the server and
  /// merges into SQLite. Same guards/error handling as above.
  Future<bool> refreshVisitRecommendationsFromRemote(String dossierId) async {
    try {
      return await _dossierRepository.refreshVisitRecommendationsFromRemote(
        dossierId,
      );
    } catch (_) {
      return false;
    }
  }

  Future<bool> refreshDossierChildTablesFromRemote(String dossierId) async {
    final results = await Future.wait([
      refreshDiagnosticSanitaireFromRemote(dossierId),
      refreshMesuresFromRemote(dossierId),
      refreshObservationsFromRemote(dossierId),
      refreshVisitRecommendationsFromRemote(dossierId),
    ]);
    return results.any((changed) => changed);
  }

  /// Pulls every NocoDB-backed section used while editing one visit. Each
  /// operation is isolated: one unavailable child table never prevents the
  /// other sections from refreshing, and repository guards preserve offline
  /// edits plus recently completed writes.
  Future<bool> refreshDossierDetailFromRemote(String dossierId) async {
    final results = await Future.wait([
      refreshDossierRecordsFromRemote(),
      refreshDossierChildTablesFromRemote(dossierId),
    ]);
    return results.any((changed) => changed);
  }

  Future<SyncRunResult> runSync() async {
    return _nocodbSyncService.pushPendingChanges();
  }

  Future<void> synchronizeVisitPhotoOrder(String patientId) async {
    await waitForVisitReportSync(
      push: () async {
        await runSync();
      },
      pending: () =>
          _syncRepository.countUnconfirmedVisitPhotoOrders(patientId),
      conflicts: () async => 0,
    );
  }

  Future<void> synchronizeVisitReport({
    required String dossierId,
    required String patientId,
  }) async {
    await VisitReportEdits.flush(patientId);
    await waitForVisitReportSync(
      push: () async {
        await runSync();
      },
      pending: () => countPendingReportPrerequisites(
        dossierId: dossierId,
        patientId: patientId,
      ),
      conflicts: () => countConflictingReportPrerequisites(
        dossierId: dossierId,
        patientId: patientId,
      ),
    );
  }

  Future<int> countPendingSyncOperations() {
    return _syncRepository.countPendingOperations();
  }

  Future<int> countPendingReportPrerequisites({
    required String dossierId,
    required String patientId,
  }) {
    return _syncRepository.countPendingReportPrerequisites(
      dossierId: dossierId,
      patientId: patientId,
    );
  }

  Future<int> countConflictingReportPrerequisites({
    required String dossierId,
    required String patientId,
  }) {
    return _syncRepository.countConflictingReportPrerequisites(
      dossierId: dossierId,
      patientId: patientId,
    );
  }

  Future<int> cancelQueuedReportGeneration(String dossierId) {
    return _syncRepository.discardSingleOperation('report_gen_$dossierId');
  }

  Future<List<SyncConflictReview>> reviewDossierConflicts(
    String dossierId,
  ) async {
    final scope = await _dossierRepository.conflictReviewScope(dossierId);
    final reviews = <SyncConflictReview>[];
    if (scope.entityTypes.any({'patient', 'housing', 'dossier'}.contains)) {
      final payloads = await _nocodbApiClient.fetchDossierPayloads();
      final matches = payloads
          .where((row) => row['id'] == scope.remoteDossierId)
          .toList();
      if (matches.length != 1) {
        throw StateError(
          'Dossier distant indisponible. Aucune modification appliquee.',
        );
      }
      reviews.addAll(
        await _dossierRepository.reviewConflicts(dossierId, matches.single),
      );
    }
    if (scope.entityTypes.contains('visit_recommendations')) {
      if (!AppConfig.hasRemoteConfig) {
        throw StateError(
          'Connexion au serveur nécessaire pour comparer les préconisations.',
        );
      }
      final snapshot = await _nocodbApiClient.fetchVisitRecommendationsSnapshot(
        scope.remoteDossierId,
      );
      reviews.addAll(
        await _dossierRepository.reviewVisitRecommendationsConflict(
          dossierId,
          snapshot,
        ),
      );
    }
    final secondary = <String, Map<String, dynamic>?>{};
    if (scope.entityTypes.contains('contexte_de_vie')) {
      secondary['contexte_de_vie'] = await _nocodbApiClient.fetchContext(
        scope.remoteDossierId,
      );
    }
    if (scope.entityTypes.contains('mesures_anthropometriques')) {
      secondary['mesures_anthropometriques'] = await _nocodbApiClient
          .fetchMesuresPayload(scope.remoteDossierId);
    }
    if (scope.entityTypes.contains('observations_synthese')) {
      secondary['observations_synthese'] = await _nocodbApiClient
          .fetchObservationsPayload(scope.remoteDossierId);
    }
    if (scope.entityTypes.contains('diagnostic_sanitaires')) {
      secondary['diagnostic_sanitaires'] = await _nocodbApiClient
          .fetchDiagnosticSanitairePayload(scope.remoteDossierId);
    }
    reviews.addAll(
      await _dossierRepository.reviewSecondaryConflicts(dossierId, secondary),
    );
    return reviews;
  }

  /// Résumé lisible des modifications en conflit d'un dossier (type,
  /// identifiant, dernière erreur du serveur), pour le journal local
  /// quand la comparaison ne peut pas être construite.
  Future<String> describeDossierConflictOperations(String dossierId) =>
      _dossierRepository.describeConflictOperations(dossierId);

  Future<bool> retryOriginalOccupantConflict(SyncConflictReview review) async {
    final queued = await _syncRepository.retryOriginalOccupantConflict(
      operationId: review.operationId,
      expectedPayloadJson: review.payloadJson,
    );
    if (queued) SyncEngine().notify();
    return queued;
  }

  Future<void> resolveReviewedConflict(
    SyncConflictReview review, {
    required bool keepLocal,
    Set<String>? localFields,
  }) async {
    await _dossierRepository.resolveReviewedConflict(
      review,
      keepLocal: keepLocal,
      localFields: localFields,
    );
    _dossierRecordsController.add(null);
    if (localFields?.isNotEmpty ?? keepLocal) SyncEngine().requestSync();
  }

  /// Recharge l'état distant sans jamais vider le cache local.
  ///
  /// `mergeRemoteDossierPayloads` réconcilie déjà les suppressions NocoDB
  /// et préserve les brouillons locaux. Effacer SQLite avant le pull était
  /// donc inutile et pouvait laisser toute l'app vide si le réseau ou la
  /// session échouait entre les deux étapes.
  Future<void> forceResyncFromRemote() async {
    // A manual remote refresh cannot make progress in airplane mode. Return
    // before changing failed queue entries or waiting 30 seconds; the normal
    // sync engine will send them when connectivity returns.
    if (ConnectivityService().isOffline) {
      throw const ForceResyncUnavailableException();
    }
    var pending = await _syncRepository.countPendingOperations();
    if (pending > 0) {
      final engine = SyncEngine();
      await engine.retryFailedOperations();
      engine.requestSync();

      // Une synchronisation manuelle doit d'abord vider la file locale. Le
      // précédent comportement refusait immédiatement l'action et affichait
      // un bandeau rouge sans même tenter d'envoyer les écritures en attente.
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (pending > 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        pending = await _syncRepository.countPendingOperations();
      }

      if (pending > 0) {
        throw PendingSyncBeforeForceResyncException(pending);
      }
    }

    final refreshed = await refreshWorkspaceFromRemote();
    if (!refreshed) {
      throw const ForceResyncUnavailableException();
    }
  }
}

class PendingSyncBeforeForceResyncException implements Exception {
  const PendingSyncBeforeForceResyncException(this.count);

  final int count;

  @override
  String toString() =>
      '$count opération${count > 1 ? 's' : ''} encore en attente. '
      'Les modifications sont conservées sur cet appareil et seront '
      'réessayées automatiquement.';
}

class ForceResyncUnavailableException implements Exception {
  const ForceResyncUnavailableException();

  @override
  String toString() =>
      'Le serveur n’a pas pu être joint. Les données locales ont été conservées.';
}

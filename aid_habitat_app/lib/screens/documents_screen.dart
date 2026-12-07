import '../components/visit_recording_button.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image/image.dart' as img;
import 'package:lucide_icons/lucide_icons.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart' show PdfPageFormat;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfx/pdfx.dart';
import 'package:share_plus/share_plus.dart';

import '../components/beneficiary_header.dart';
import '../components/dossier_space_shortcut.dart';
import '../components/brand_colors.dart';
import '../components/confirmation_dialog.dart';
import '../components/dashed_border_painter.dart';
import '../components/doc_card.dart';
import '../components/document_page_slide.dart';
import '../components/doc_thumbnails.dart';
import '../components/file_drop_zone.dart';
import '../models/types.dart';
import '../models/visit_report_categories.dart';
import '../services/file_drop_listener.dart' show DroppedFile;
import '../services/image_compressor.dart';
import '../services/document_image_export.dart';
import '../services/web_file_picker.dart';
import '../services/web_file_saver.dart';
import '../services/app_config.dart';
import '../services/aggir_document_service.dart';
import '../services/auth_service.dart';
import '../services/data_service.dart';
import '../services/document_file_naming.dart';
import '../services/document_page_save.dart';
import '../services/document_scanner_service.dart';
import '../services/document_repository.dart';
import '../services/document_refresh_scheduler.dart';
import '../services/connectivity_service.dart';
import '../services/media_cache_service.dart';
import '../services/mandate_document_service.dart';
import '../services/native_file_protection.dart';
import '../services/pencil_interaction_service.dart';
import '../services/pdf_rotation_service.dart';
import '../services/pdf_ink_service.dart';
import '../services/pdf_ink_geometry.dart';
import '../services/web_pdf_export.dart';
import '../services/sync_engine.dart';
import '../services/app_error_log.dart';

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

/// Tags disponibles dans le picker d'import — parité React.
///
/// Volontairement **sans** les tags Visite (`Visite - Logement /
/// Accessibilité / Sanitaires`) : ces 3 catégories sont gérées
/// exclusivement depuis l'onglet Photos du relevé de visite (VAD)
/// pour éviter à l'ergo de jongler entre deux écrans pendant la
/// visite. Voir `lib/models/visit_report_categories.dart` et
/// `lib/screens/visit_report/photos_tab.dart`.
const List<String> _kAvailableTags = [
  'Mandat',
  'Rapport',
  'Facture',
  'Devis',
  'Cerfa',
  'Photo',
  'Plan',
  'Autre',
  'AGGIR',
];

/// Nombre maximum de fetches binaires en parallèle dans
/// `_warmDocumentBinaryCache`. Calé sur 4 — même valeur que le pool
/// du SyncEngine (cf. `NocodbSyncService._maxConcurrency`). Au-dessus,
/// les navigateurs commencent à empiler les requêtes et les vignettes
/// mettent paradoxalement plus de temps à apparaître.
const int _kWarmCacheConcurrency = 4;

// ---------------------------------------------------------------------------
// Main screen
// ---------------------------------------------------------------------------

class DocumentsScreen extends StatefulWidget {
  final Dossier dossier;
  final VoidCallback onBack;
  final VoidCallback? onOpenVisitReport;

  const DocumentsScreen({
    super.key,
    required this.dossier,
    required this.onBack,
    this.onOpenVisitReport,
  });

  @override
  State<DocumentsScreen> createState() => _DocumentsScreenState();
}

class _DocumentsScreenState extends State<DocumentsScreen>
    with WidgetsBindingObserver {
  final DataService _dataService = DataService();
  final DocumentRepository _documentRepository = DocumentRepository();
  final ImagePicker _imagePicker = ImagePicker();
  final FocusNode _keyboardFocus = FocusNode();

  /// Compression cible pour les photos importées dans Documents
  /// (caméra ou galerie). Identique à PhotosTab — sans ces paramètres,
  /// `pickImage` retournait des fichiers 5-15 MB qui dépassaient la
  /// limite 4,5 MB de Vercel Hobby → 413 silencieux et doc bloqué en
  /// pending sync (bug reporté 2026-05-06 sur Moreau Henri).
  ///
  /// Ne s'applique pas aux PDF / fichiers non-image importés via
  /// `FilePicker` — ces derniers ne passent pas par image_picker.
  static const double _kCompressMaxWidth = 1600;
  static const int _kCompressQuality = 80;

  final String _searchTerm = '';
  // Note : `_isLoading` retiré 2026-05-07. Plus de spinner d'attente —
  // la page s'affiche immédiatement (grille vide ou peuplée depuis
  // SQLite) et les documents apparaissent dès que `_loadDocuments`
  // met à jour `_documents`. Demande utilisateur : « pour l'espace
  // documents, ne fais pas de chargement, affiche simplement la page
  // et les documents s'affichent dès qu'ils sont chargés ». Le
  // pré-pull dans `main_screen._handleSelectDossier` hydrate SQLite
  // pendant que l'utilisateur navigue → la grille est déjà peuplée
  // à l'ouverture.
  bool _isImporting = false;
  bool _isBulkDownloading = false;
  bool _isDocumentPreviewOpen = false;

  /// True pendant qu'un picker (caméra / galerie / fichier) est ouvert.
  /// Sert de verrou contre les double-taps — sans ça, le même fichier
  /// peut être inséré 2 fois d'affilée sur iPad.
  bool _isPicking = false;
  List<DocItem> _documents = const [];
  List<String>? _documentPreviewOrderIds;
  String? _draggingDocumentId;
  String? _lastDocumentReorderTargetId;
  int _loadGeneration = 0;
  StreamSubscription<DocumentRepositoryChange>? _documentChangeSubscription;
  StreamSubscription<SyncEngineState>? _syncEngineSubscription;
  DateTime? _lastObservedSyncAt;
  int? _lastObservedPendingCount;

  // Sélection multiple
  final Set<String> _selectedIds = <String>{};
  bool _isSelectionMode = false;

  /// True pendant qu'un drag OS (Finder Mac) survole la grille — fait
  /// apparaître un overlay violet « Déposer pour importer » qui couvre
  /// toute la zone. Géré par `FileDropZone.onHighlight`.
  bool _dragHighlight = false;

  late final DocumentRefreshScheduler _remoteRefreshScheduler;

  String get _patientId => widget.dossier.patient.id;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _remoteRefreshScheduler = DocumentRefreshScheduler(
      refresh: () async {
        if (!mounted || ConnectivityService().isOffline) return;
        final refreshed = await _dataService.refreshDocumentsFromRemote(
          _patientId,
        );
        if (refreshed && mounted) await _reloadLocalDocuments();
      },
    )..start();
    _loadDocuments();
    _documentChangeSubscription = DocumentRepository.changes.listen((change) {
      if (!mounted) return;
      if (change.patientId != _patientId) return;
      final documentId = change.documentId;
      if (documentId != null && documentId.isNotEmpty) {
        unawaited(_refreshSingleDocument(documentId));
        return;
      }
      unawaited(_reloadLocalDocuments());
    });
    _syncEngineSubscription = SyncEngine().stateStream.listen(
      _handleSyncStateChanged,
    );
    // Incoming documents are read separately from the outgoing sync queue.
    // Local actions still read SQLite immediately; polling leaves previews,
    // selection and unsent edits intact and only runs on this visible screen.
  }

  void _handleSyncStateChanged(SyncEngineState state) {
    if (!mounted) return;
    var shouldRefresh = false;

    final previousPendingCount = _lastObservedPendingCount;
    _lastObservedPendingCount = state.pendingCount;
    if (previousPendingCount != null &&
        previousPendingCount != state.pendingCount) {
      shouldRefresh = true;
    }

    final at = state.lastSyncAt;
    if (at != null && at != _lastObservedSyncAt) {
      _lastObservedSyncAt = at;
      shouldRefresh = true;
    }

    if (shouldRefresh) {
      unawaited(_reloadLocalDocuments());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Refresh au retour au premier plan (iOS: willEnterForeground / Android: onResume).
    if (state == AppLifecycleState.resumed && mounted) {
      _remoteRefreshScheduler.start();
      _loadDocuments(silent: true);
    } else {
      _remoteRefreshScheduler.stop();
    }
  }

  // ----- Data loading -----

  Future<List<DocItem>> _fetchDocumentsWithAggir({
    bool createIfMissing = false,
  }) async {
    final dossier = await _dataService.fetchDossierById(widget.dossier.id);
    if (dossier == null) return _dataService.fetchDocuments(_patientId);
    try {
      final user = await AuthService().getCurrentUser();
      await MandateDocumentService(
        repository: _documentRepository,
      ).documentsFor(dossier, user, createIfMissing: createIfMissing);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Le mandat n’a pas pu être préparé. Réouvrez Documents pour réessayer.',
            ),
          ),
        );
      }
    }
    try {
      return await AggirDocumentService(
        repository: _documentRepository,
      ).documentsFor(dossier, createIfMissing: createIfMissing);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'La grille AGGIR n’a pas pu être préparée. Réouvrez Documents pour réessayer.',
            ),
          ),
        );
      }
      return _dataService.fetchDocuments(_patientId);
    }
  }

  Future<void> _loadDocuments({
    bool silent = false,
    bool refreshRemote = true,
  }) async {
    // Plus de toggle `_isLoading` — la grille reste affichée même
    // pendant le fetch (cf. commentaire sur la déclaration du champ).
    // Le `silent` param est gardé pour compat des appelants existants
    // (importDocument, deleteDocument, etc. qui passent silent:true).
    final generation = ++_loadGeneration;
    final remoteRefresh = refreshRemote
        ? _dataService.refreshDocumentsFromRemote(_patientId)
        : Future<bool>.value(false);
    final docs = await _fetchDocumentsWithAggir();
    if (!mounted) return;
    setState(() {
      _documents = docs;
    });
    // Préchauffe le cache binaire (images + PDFs) en parallèle dès
    // l'affichage de la grille — comme ça les vignettes sont prêtes à
    // s'afficher instantanément au moment où chaque card monte.
    _warmDocumentBinaryCache(docs);

    unawaited(_applyRemoteDocumentsWhenReady(remoteRefresh, generation));
  }

  Future<void> _applyRemoteDocumentsWhenReady(
    Future<bool> remoteRefresh,
    int generation,
  ) async {
    await remoteRefresh;
    if (!mounted) return;
    if (generation != _loadGeneration) return;
    // Pull existing forms before creating one (e.g. on a second iPad).
    // Offline, the bundled template is still available.
    final remoteDocs = await _fetchDocumentsWithAggir(createIfMissing: true);
    if (!mounted) return;
    if (generation != _loadGeneration) return;
    _applyDocumentsSnapshot(remoteDocs);
    _warmDocumentBinaryCache(remoteDocs);
  }

  Future<void> _reloadLocalDocuments({bool warmBinaryCache = false}) async {
    final docs = await _fetchDocumentsWithAggir();
    if (!mounted) return;
    _applyDocumentsSnapshot(docs);
    if (warmBinaryCache) _warmDocumentBinaryCache(docs);
  }

  Future<void> _refreshSingleDocument(
    String documentId, {
    bool warmBinaryCache = false,
  }) async {
    final docs = await _fetchDocumentsWithAggir();
    if (!mounted) return;

    DocItem? updated;
    for (final doc in docs) {
      if (doc.id == documentId) {
        updated = doc;
        break;
      }
    }

    if (updated == null) {
      _applyDocumentsSnapshot(docs);
      return;
    }

    setState(() {
      final index = _documents.indexWhere((doc) => doc.id == documentId);
      if (index < 0) {
        _documents = docs;
      } else {
        final next = [..._documents];
        next[index] = updated!;
        _documents = next;
      }
    });

    if (warmBinaryCache) _warmDocumentBinaryCache([updated]);
  }

  void _applyDocumentsSnapshot(List<DocItem> docs) {
    final visibleIds = docs.map((doc) => doc.id).toSet();
    setState(() {
      _documents = docs;
      _selectedIds.removeWhere((id) => !visibleIds.contains(id));
      if (_selectedIds.isEmpty) _isSelectionMode = false;
    });
  }

  /// Pré-télécharge les bytes de TOUS les documents listés (images
  /// + PDFs) via le cache SQLite `web_media_cache` (web) ou le cache
  /// filesystem (native). Sans ça, chaque vignette ferait son propre
  /// fetch en parallèle au moment du rendu de la card → flash de
  /// placeholder visible avant que l'image / le 1er rendu PDF arrive.
  ///
  /// Fire-and-forget : on n'attend pas. Les fetches échouent
  /// silencieusement individuellement. Idempotent : cache hit = no-op
  /// sub-millisecond.
  ///
  /// Concurrency limit (demande utilisateur 2026-05-06) : avant, on
  /// lançait TOUTES les fetches en parallèle sans limite. Avec 20+
  /// docs sur Wi-Fi domestique, la connexion saturait et chaque
  /// fetch ralentissait — résultat : les vignettes mettaient
  /// **plus** de temps à apparaître qu'avec une limite raisonnable.
  /// On utilise désormais un pool de [_kWarmCacheConcurrency]
  /// workers, comme le pool sync engine (4 entités en // max).
  void _warmDocumentBinaryCache(List<DocItem> docs) {
    if (docs.isEmpty) return;
    final urls = <String>{};
    for (final doc in docs) {
      // On ne précharge que les docs dont l'image / PDF est sur NocoDB
      // (URL publique signed) — les uploads en cours (dataUrl en local)
      // n'ont pas besoin de fetch.
      final url = documentPreviewUrl(doc);
      if (url.isEmpty) continue;
      // Limite aux types qu'on affiche en preview (image / pdf).
      if (doc.type != 'image' && doc.type != 'pdf') continue;
      urls.add(url);
    }
    if (urls.isEmpty) return;
    if (kIsWeb) {
      // Sur web : `webCachedFetch` lit depuis SQLite, fetch + persiste si
      // miss. Pool de workers — chaque worker prend une URL de la queue
      // partagée, fetch (~quelques 100 ms à quelques s selon la taille),
      // passe à la suivante. Borne la concurrence pour ne pas saturer
      // la connexion ni le navigateur (Safari iOS limite déjà à ~6 req
      // simultanées par origine, mais lancer 50 fetches en parallèle
      // les empile et amplifie les retards perçus).
      final queue = urls.toList();
      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final url = queue.removeAt(0);
          try {
            await MediaCacheService.instance.webCachedFetch(
              url,
              headers: {'X-App-Session': AppConfig.appSessionToken},
            );
          } catch (_) {
            /* best-effort */
          }
        }
      }

      final n = urls.length < _kWarmCacheConcurrency
          ? urls.length
          : _kWarmCacheConcurrency;
      // Fire-and-forget — pas d'await sur le Future.wait global.
      // ignore: discarded_futures
      Future.wait(List.generate(n, (_) => worker()));
    } else {
      // Native : `prefetchAll` utilise le filesystem cache.
      // ignore: discarded_futures
      MediaCacheService.instance.prefetchAll(
        urls,
        headers: MediaCacheService.authHeaders(),
      );
    }
  }

  // ----- Import flows -----

  /// Caméra — iOS/Android/web. Sur web (PWA iPad), on bypass complètement
  /// `image_picker` et on utilise `pickWebFile` qui crée un
  /// `<input type="file" accept="image/*" capture="environment">` direct.
  /// `image_picker_for_web` re-encode via canvas et certaines images
  /// ressortaient tronquées à 1 MiB sur Safari macOS (bug rapporté
  /// 2026-05-07, bloc PNG IEND manquant). En lisant le fichier brut
  /// via FileReader on préserve l'intégrité bit-pour-bit.
  Future<void> _pickFromCamera() async {
    if (_isPicking || _isImporting) return;
    _isPicking = true;
    try {
      if (kIsWeb) {
        final picked = await pickWebFile(accept: 'image/*', capture: true);
        if (picked == null) return;
        await _openUploadModalFromBytes(
          bytes: picked.bytes,
          fileName: picked.name,
          defaultTag: 'Photo',
        );
        return;
      }
      if (Platform.isIOS) {
        final path = await DocumentScannerService.instance.capturePhoto();
        if (path == null) return;
        await _openUploadModal(File(path), defaultTag: 'Photo');
        return;
      }
      if (Platform.isAndroid) {
        final xfile = await _imagePicker.pickImage(
          source: ImageSource.camera,
          maxWidth: _kCompressMaxWidth,
          imageQuality: _kCompressQuality,
        );
        if (xfile == null) return;
        await _openUploadModal(File(xfile.path), defaultTag: 'Photo');
        return;
      }
      // Desktop (macOS/Windows/Linux) → fallback galerie système.
      _showError('Caméra non dispo sur ordinateur — choisissez une image.');
      await _pickFromGallery();
    } catch (err) {
      _showError(
        err is PlatformException &&
                (err.code == 'camera_access_denied' ||
                    err.code == 'camera_access_restricted')
            ? 'Accès à la caméra refusé. Vérifiez les autorisations de caméra dans les réglages de l’appareil ou du navigateur.'
            : 'Caméra indisponible. Réessayez ou importez une photo existante.',
      );
    } finally {
      _isPicking = false;
    }
  }

  /// Import d'image ("Photothèque").
  ///  - iOS / Android natif → `image_picker` gallery
  ///  - Web PWA iPad → `<input type="file" accept="image/*">` créé
  ///    synchroniquement dans le gesture → iOS ouvre l'action-sheet
  ///    "Photothèque / Prendre une photo / Choisir un fichier". Sans ce
  ///    raccourci DOM, `FilePicker` peut perdre le user-activation en
  ///    mode standalone et ne rien ouvrir.
  ///  - Desktop → FilePicker filtré images.
  Future<void> _pickFromGallery() async {
    if (_isPicking || _isImporting) return;
    _isPicking = true;
    try {
      if (kIsWeb) {
        final picked = await pickWebFile(accept: 'image/*');
        if (picked == null) return;
        await _openUploadModalFromBytes(
          bytes: picked.bytes,
          fileName: picked.name,
          defaultTag: 'Photo',
        );
        return;
      }
      if (Platform.isIOS || Platform.isAndroid) {
        final xfile = await _imagePicker.pickImage(
          source: ImageSource.gallery,
          maxWidth: _kCompressMaxWidth,
          imageQuality: _kCompressQuality,
        );
        if (xfile == null) return;
        await _openUploadModal(File(xfile.path), defaultTag: 'Photo');
        return;
      }
      // Desktop
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        dialogTitle: 'Sélectionner une image',
      );
      final path = result?.files.single.path;
      if (path == null || path.isEmpty) return;
      await _openUploadModal(File(path), defaultTag: 'Photo');
    } catch (err) {
      _showError('Sélection d\'image impossible: $err');
    } finally {
      _isPicking = false;
    }
  }

  /// Web variant of [_openUploadModal] that reads from an [XFile]
  /// (delivered by image_picker camera on web). Delegates to the shared
  /// bytes-based flow.
  Future<void> _openUploadModalWeb(
    XFile xfile, {
    required String defaultTag,
  }) async {
    final bytes = await xfile.readAsBytes();
    final fileName = xfile.name.isNotEmpty
        ? xfile.name
        : 'photo_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await _openUploadModalFromBytes(
      bytes: bytes,
      fileName: fileName,
      defaultTag: defaultTag,
    );
  }

  /// Shared web import flow : sauvegarde directe sans demander de tag
  /// (demande utilisateur 2026-04-29 — système de tags supprimé).
  /// Le titre est dérivé automatiquement du nom de fichier (avant
  /// l'extension). Aucun tag n'est appliqué — les docs importés depuis
  /// l'espace Documents sont neutres.
  Future<void> _openUploadModalFromBytes({
    required List<int> bytes,
    required String fileName,
    required String defaultTag,
  }) async {
    if (!mounted) return;

    // Compression image si applicable (PNG/JPEG/HEIC/WebP/...) — passe
    // les autres formats (PDF, etc.) tel quel. Voir
    // `services/image_compressor.dart` pour le rationale (sync Mac→iPad
    // sous 3s, plus de canvas browser donc plus de truncation).
    final compressed = await compressImageForUpload(
      bytes: Uint8List.fromList(bytes),
      fileName: fileName,
    );
    final autoTitle = compressed.fileName.isNotEmpty
        ? compressed.fileName.split('.').first
        : 'Document';

    setState(() => _isImporting = true);
    try {
      await _documentRepository.importDocumentBytes(
        patientId: _patientId,
        bytes: compressed.bytes,
        fileName: compressed.fileName,
        tags: const [],
        title: autoTitle,
      );
      await _loadDocuments(silent: true, refreshRemote: false);
      if (!mounted) return;
      _showSnack(
        compressed.wasRecompressed
            ? 'Image enregistrée (compressée pour sync rapide).'
            : 'Document enregistré localement.',
      );
    } catch (err) {
      _showError('Import impossible: $err');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  /// "Scanner un document" :
  ///  - iPad/iPhone natif : VisionKit (`VNDocumentCameraViewController`)
  ///    avec détection automatique du contour + export PDF multipage.
  ///  - Web / Android : fallback caméra actuel.
  ///  - Desktop : fallback file picker.
  Future<void> _pickFromScanner() async {
    if (_isPicking || _isImporting) return;
    _isPicking = true;
    try {
      if (!kIsWeb && Platform.isIOS) {
        final scanned = await DocumentScannerService.instance.scanToPdf();
        if (scanned == null) return;
        await _openUploadModal(File(scanned.path), defaultTag: 'Scan');
        return;
      }
      if (kIsWeb || Platform.isAndroid) {
        final xfile = await _imagePicker.pickImage(
          source: ImageSource.camera,
          maxWidth: _kCompressMaxWidth,
          imageQuality: _kCompressQuality,
        );
        if (xfile == null) return;
        if (kIsWeb) {
          await _openUploadModalWeb(xfile, defaultTag: 'Scan');
        } else {
          await _openUploadModal(File(xfile.path), defaultTag: 'Scan');
        }
        return;
      }
      // Desktop → fallback FilePicker (pas de caméra).
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        dialogTitle: 'Scanner — choisir un fichier',
      );
      if (result == null || result.files.isEmpty) return;
      await _importPickedFile(result.files.single, defaultTag: 'Scan');
    } catch (err) {
      _showError('Scanner indisponible: $err');
    } finally {
      _isPicking = false;
    }
  }

  Future<void> _pickFromFile() async {
    if (_isPicking || _isImporting) return;
    _isPicking = true;
    try {
      if (kIsWeb) {
        final picked = await pickWebFile(accept: '*/*');
        if (picked == null) return;
        await _openUploadModalFromBytes(
          bytes: picked.bytes,
          fileName: picked.name,
          defaultTag: 'Autre',
        );
        return;
      }
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        dialogTitle: 'Importer un fichier',
      );
      if (result == null || result.files.isEmpty) return;
      await _importPickedFile(result.files.single, defaultTag: 'Autre');
    } catch (err) {
      _showError('Import impossible: $err');
    } finally {
      _isPicking = false;
    }
  }

  /// Branches a [PlatformFile] picked via FilePicker into either the native
  /// File upload flow or the web bytes flow.
  Future<void> _importPickedFile(
    PlatformFile picked, {
    required String defaultTag,
  }) async {
    if (kIsWeb) {
      final bytes = picked.bytes;
      if (bytes == null) {
        _showError('Lecture du fichier impossible (aucune donnée).');
        return;
      }
      final autoTitle = (picked.name.isNotEmpty)
          ? picked.name.split('.').first
          : 'Document';
      // Plus de modale de choix de tag (demande utilisateur 2026-04-29).
      setState(() => _isImporting = true);
      try {
        await _documentRepository.importDocumentBytes(
          patientId: _patientId,
          bytes: bytes,
          fileName: picked.name,
          tags: const [],
          title: autoTitle,
        );
        await _loadDocuments(silent: true, refreshRemote: false);
        if (!mounted) return;
        _showSnack('Document enregistré localement.');
      } catch (err) {
        _showError('Import impossible: $err');
      } finally {
        if (mounted) setState(() => _isImporting = false);
      }
      return;
    }
    // Native
    final path = picked.path;
    if (path == null || path.isEmpty) {
      _showError('Chemin du fichier indisponible.');
      return;
    }
    await _openUploadModal(File(path), defaultTag: defaultTag);
  }

  /// Native import flow : sauvegarde directe sans demander de tag
  /// (demande utilisateur 2026-04-29 — système de tags supprimé).
  /// Titre auto-déduit du nom de fichier.
  Future<void> _openUploadModal(File file, {required String defaultTag}) async {
    if (!mounted) return;
    final autoTitle = file.path.split('/').last.split('.').first;

    setState(() => _isImporting = true);
    try {
      await _documentRepository.importDocument(
        patientId: _patientId,
        sourceFile: file,
        tags: const [],
        title: autoTitle,
      );
      await _loadDocuments(silent: true, refreshRemote: false);
      if (!mounted) return;
      _showSnack('Document enregistré localement.');
    } catch (err) {
      _showError('Import impossible: $err');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  // ----- Delete flow -----

  Future<void> _deleteDocument(DocItem doc) async {
    final confirmed = await showAppDestructiveConfirmation(
      context: context,
      title: 'Supprimer le document ?',
      message:
          'Le document « ${doc.title} » sera supprimé localement et marqué pour suppression distante.',
      confirmLabel: 'Supprimer',
      icon: LucideIcons.fileX2,
    );
    if (confirmed != true || !mounted) return;
    await _documentRepository.deleteDocument(doc.id);
    await _refreshSingleDocument(doc.id);
    if (mounted) _showSnack('Document supprimé.');
  }

  Future<void> _previewDocument(DocItem doc) async {
    if (_isDocumentPreviewOpen || !mounted) return;
    _isDocumentPreviewOpen = true;

    // Tous les types passent désormais par `_PreviewScreen` (toolbar
    // d'annotation + bouton Save + bouton Download + bouton Delete).
    // Avant, le web shuntait les images vers une lightbox simple
    // `_showWebImagePreview` qui ne supportait pas l'annotation au
    // stylet — l'utilisateur signalait à juste titre qu'il ne pouvait
    // plus dessiner depuis la version Vercel.
    //
    // `_PreviewScreen._buildPreviewBody` détecte `kIsWeb` et route :
    //   - Image (data URL local OU URL distante) → `_ImageAnnotator`
    //     mode bytes (rendu via `Image.memory`, annotations en mémoire)
    //   - PDF → `_WebPdfAnnotatorWrapper` (rasterise chaque page via
    //     `pdfx.openData` + wrap dans `_ImageAnnotator` mode bytes)
    // Quick-Look style pop-up : dialog centré, fond semi-transparent, escape
    // pour fermer. On utilise une barrier colorée + une Dialog translucide
    // qui laisse voir le bureau autour.
    try {
      await showGeneralDialog<void>(
        context: context,
        // `barrierDismissible: false` — sans ça, un clic sur le fond
        // sombre ferme le dialog SANS passer par `_handleClose`, donc les
        // annotations en cours sont perdues silencieusement. La fermeture
        // doit toujours passer par le bouton X (qui propose Save / Ignorer
        // si du travail non sauvé est présent).
        barrierDismissible: false,
        barrierLabel: 'Aperçu du document',
        barrierColor: Colors.black.withValues(alpha: 0.6),
        transitionDuration: const Duration(milliseconds: 180),
        transitionBuilder: (ctx, anim, _, child) {
          return FadeTransition(
            opacity: anim,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.96, end: 1).animate(
                CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
              ),
              child: child,
            ),
          );
        },
        pageBuilder: (ctx, _, _) {
          return DocumentPreview(
            doc: doc,
            onDelete: () async {
              final nav = Navigator.of(ctx);
              await _deleteDocument(doc);
              if (nav.canPop()) nav.pop();
            },
            onDownload: () => _downloadDocument(doc),
            onSave: (newTitle) async {
              await _documentRepository.updateDocumentMetadata(
                documentId: doc.id,
                title: newTitle,
                tags: doc.tags,
              );
              await _refreshSingleDocument(doc.id);
              if (mounted) _showSnack('Document mis à jour.');
            },
          );
        },
      );
    } finally {
      // La transition dure 180 ms : ne pas accepter un nouveau toucher
      // tant que la barrière sombre précédente n'est pas retirée.
      await Future<void>.delayed(const Duration(milliseconds: 180));
      _isDocumentPreviewOpen = false;
    }
    // Refresh local à la fermeture de la modale : si l'utilisateur a sauvé
    // une annotation ou une rotation, SQLite contient déjà la nouvelle
    // version. On évite volontairement un pull distant ici pour ne pas faire
    // recharger tout l'espace document après chaque save.
    if (mounted) {
      await _refreshSingleDocument(doc.id);
    }
  }

  // ----- Selection helpers -----

  void _toggleSelection(String id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
      if (_selectedIds.isEmpty) _isSelectionMode = false;
    });
  }

  void _enterSelectionMode(String firstId) {
    // Retour haptique pour signaler l'entrée en mode sélection (comme navigator.vibrate(20) en React).
    HapticFeedback.mediumImpact();
    setState(() {
      _isSelectionMode = true;
      _selectedIds.add(firstId);
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _isSelectionMode = false;
      _selectedIds.clear();
    });
  }

  void _selectAll() {
    setState(() {
      _isSelectionMode = true;
      _selectedIds.addAll(_filteredDocuments.map((d) => d.id));
    });
  }

  // ----- Download helpers -----

  /// Copie le fichier local du document vers un emplacement choisi par
  /// l'utilisateur (Files app, Téléchargements…) via file_picker.
  Future<void> _downloadDocument(DocItem doc) async {
    try {
      doc = await _documentRepository.fetchDocument(doc.id) ?? doc;
    } catch (err) {
      _showError('Lecture du document impossible : $err');
      return;
    }
    final fileName = _publicFileNameFor(doc);
    final mime = _mimeTypeFor(doc);

    // Web : pas de filesystem accessible. On résout les bytes (data URL ou
    // cache SQLite des bytes distants) puis on déclenche un download via
    // un Blob → anchor `<a download>`. Avant ce fix, le bouton lisait
    // `doc.localPath` qui est toujours null sur web → erreur "Fichier
    // local indisponible" sur tous les docs synchronisés.
    if (kIsWeb) {
      try {
        final bytes = await _resolveDocumentBytes(doc);
        if (bytes == null) {
          _showError('Fichier indisponible (vérifiez la connexion).');
          return;
        }
        final ok = await triggerWebFileDownload(
          bytes: bytes,
          fileName: fileName,
          mimeType: mime,
        );
        if (!ok) {
          _showError('Téléchargement bloqué par le navigateur.');
          return;
        }
        _showSnack('Téléchargement lancé : $fileName');
      } catch (err) {
        _showError('Téléchargement impossible : $err');
      }
      return;
    }

    try {
      final bytes = await _resolveDocumentBytes(doc);
      if (bytes == null) {
        _showError('Fichier indisponible (vérifiez la connexion).');
        return;
      }
      final savedPath = await FilePicker.platform.saveFile(
        dialogTitle: 'Enregistrer le document',
        fileName: fileName,
        bytes: bytes,
      );
      if (savedPath == null) return;
      _showSnack('Enregistré dans : $savedPath');
    } catch (err) {
      _showError('Téléchargement impossible : $err');
    }
  }

  /// Résout les bytes d'un document. Trois sources, dans l'ordre :
  ///   1. `local_file_data_url` (upload offline avant push) — décodé depuis
  ///      le data URL stocké en SQLite.
  ///   2. fichier local natif.
  ///   3. `doc.url` distante → cache auth-aware web ou natif.
  ///   4. null si rien ne marche (déclenche le snack d'erreur côté caller).
  Future<Uint8List?> _resolveDocumentBytes(DocItem doc) async {
    if (kIsWeb &&
        _mimeTypeFor(doc) == 'application/pdf' &&
        hasLocalPdfOverlays(doc.annotationsJson)) {
      final source = await _resolveRawDocumentBytes(doc);
      if (source == null) throw StateError('PDF source indisponible');
      return exportWebPdf(
        source: source,
        pages: decodeWebPdfOverlays(doc.annotationsJson),
      );
    }
    if (_mimeTypeFor(doc) == 'application/pdf' &&
        (hasLocalPdfOverlays(doc.annotationsJson) ||
            (PdfInkService.instance.supported &&
                await PdfInkService.instance.hasLegacySidecars(
                  doc.localPath ?? '',
                )))) {
      throw StateError(
        'Ce PDF contient des annotations locales non integrees : partage interrompu.',
      );
    }
    return _resolveRawDocumentBytes(doc);
  }

  Future<Uint8List?> _resolveRawDocumentBytes(DocItem doc) async {
    final dataUrl = doc.dataUrl;
    if (dataUrl != null && dataUrl.isNotEmpty) {
      final comma = dataUrl.indexOf(',');
      if (comma > 0) {
        try {
          return base64Decode(dataUrl.substring(comma + 1));
        } catch (_) {
          // dataUrl mal formé — on tombe sur l'URL distante.
        }
      }
    }
    if (!kIsWeb) {
      final localPath = doc.localPath?.trim() ?? '';
      if (localPath.isNotEmpty) {
        final localFile = File(localPath);
        if (await localFile.exists()) {
          return localFile.readAsBytes();
        }
      }
    }
    final url = documentPreviewUrl(doc);
    if (url.isNotEmpty) {
      if (kIsWeb) {
        return MediaCacheService.instance.webCachedFetch(
          url,
          headers: MediaCacheService.authHeaders(),
        );
      }
      final cachedFile = await MediaCacheService.instance.fetch(
        url,
        headers: MediaCacheService.authHeaders(),
      );
      if (cachedFile != null && await cachedFile.exists()) {
        return cachedFile.readAsBytes();
      }
    }
    return null;
  }

  Future<void> _shareDocument(DocItem doc) async {
    try {
      doc = await _documentRepository.fetchDocument(doc.id) ?? doc;
      final fileName = _publicFileNameFor(doc);
      final mime = _mimeTypeFor(doc);
      final bytes = await _resolveDocumentBytes(doc);
      if (bytes == null) {
        _showError('Fichier indisponible (vérifiez la connexion).');
        return;
      }
      final sharedFile = await _prepareShareFile(
        bytes: bytes,
        fileName: fileName,
        mimeType: mime,
      );

      if (!mounted) return;
      final renderBox = context.findRenderObject() as RenderBox?;
      final origin = renderBox == null
          ? const Rect.fromLTWH(0, 0, 1, 1)
          : renderBox.localToGlobal(Offset.zero) & renderBox.size;
      await Share.shareXFiles(
        [sharedFile],
        subject: doc.title,
        sharePositionOrigin: origin,
        fileNameOverrides: [fileName],
      );
    } catch (err) {
      _showError('Partage impossible : $err');
    }
  }

  Future<void> _duplicateDocument(DocItem doc) async {
    if (_isImporting) return;
    setState(() => _isImporting = true);
    try {
      final bytes = await _resolveDocumentBytes(doc);
      if (bytes == null) {
        _showError('Duplication impossible : fichier indisponible.');
        return;
      }
      final duplicate = await _documentRepository.importDocumentBytes(
        patientId: _patientId,
        bytes: bytes,
        fileName: _duplicateFileName(_publicFileNameFor(doc)),
        tags: doc.tags,
        title: '${doc.title} - copie',
      );
      // Web PDF export already includes the local overlays in its bytes.
      if (!(kIsWeb && _mimeTypeFor(doc) == 'application/pdf')) {
        await _documentRepository.copyDocumentAnnotations(
          sourceDocumentId: doc.id,
          targetDocumentId: duplicate.id,
        );
      }
      await _loadDocuments(silent: true, refreshRemote: false);
      if (mounted) _showSnack('Document dupliqué.');
    } catch (err) {
      _showError('Duplication impossible : $err');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  String _publicFileNameFor(DocItem doc) {
    return publicDocumentFileName(
      storedName: doc.name,
      title: doc.title,
      type: doc.type,
    );
  }

  String _duplicateFileName(String originalName) {
    final trimmed = originalName.trim();
    if (trimmed.isEmpty) return 'document-copie.bin';
    final dot = trimmed.lastIndexOf('.');
    if (dot <= 0 || dot == trimmed.length - 1) return '$trimmed-copie';
    return '${trimmed.substring(0, dot)}-copie${trimmed.substring(dot)}';
  }

  String _mimeTypeFor(DocItem doc) {
    final ext = documentFileExtension(
      storedName: _publicFileNameFor(doc),
      type: doc.type,
    ).replaceFirst('.', '').toLowerCase();
    switch (ext) {
      case 'pdf':
        return 'application/pdf';
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      case 'svg':
        return 'image/svg+xml';
      default:
        return 'application/octet-stream';
    }
  }

  Future<XFile> _prepareShareFile({
    required Uint8List bytes,
    required String fileName,
    required String mimeType,
  }) async {
    if (kIsWeb) {
      return XFile.fromData(bytes, name: fileName, mimeType: mimeType);
    }
    final root = await getTemporaryDirectory();
    final shareDir = Directory(
      '${root.path}/aidhabitat_share_${DateTime.now().microsecondsSinceEpoch}',
    );
    await shareDir.create(recursive: true);
    final file = File('${shareDir.path}/$fileName');
    await file.writeAsBytes(bytes, flush: true);
    return XFile(file.path, name: fileName, mimeType: mimeType);
  }

  Future<void> _bulkDownload() async {
    if (_selectedIds.isEmpty) return;
    setState(() => _isBulkDownloading = true);
    try {
      if (kIsWeb) {
        for (final doc in _selectedDocuments) {
          await _downloadDocument(doc);
        }
        if (mounted) _exitSelectionMode();
        return;
      }
      final xFiles = <XFile>[];
      for (final doc in _selectedDocuments) {
        final bytes = await _resolveDocumentBytes(doc);
        if (bytes == null) continue;
        xFiles.add(
          await _prepareShareFile(
            bytes: bytes,
            fileName: _publicFileNameFor(doc),
            mimeType: _mimeTypeFor(doc),
          ),
        );
      }
      if (xFiles.isEmpty) {
        _showError('Aucun fichier disponible dans la sélection.');
        return;
      }
      // iOS/Android native share sheet: one tap, user picks destination.
      await Share.shareXFiles(xFiles, subject: '${xFiles.length} document(s)');
      _exitSelectionMode();
    } catch (err) {
      _showError('Partage impossible : $err');
    } finally {
      if (mounted) setState(() => _isBulkDownloading = false);
    }
  }

  List<DocItem> get _selectedDocuments => _documents
      .where((document) => _selectedIds.contains(document.id))
      .toList(growable: false);

  Future<void> _bulkShare() async {
    final selected = _selectedDocuments;
    if (selected.isEmpty) return;
    setState(() => _isBulkDownloading = true);
    try {
      final files = <XFile>[];
      for (final doc in selected) {
        final bytes = await _resolveDocumentBytes(doc);
        if (bytes == null) continue;
        files.add(
          await _prepareShareFile(
            bytes: bytes,
            fileName: _publicFileNameFor(doc),
            mimeType: _mimeTypeFor(doc),
          ),
        );
      }
      if (files.isEmpty) {
        _showError('Aucun fichier disponible dans la sélection.');
        return;
      }
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      final origin = box == null
          ? const Rect.fromLTWH(0, 0, 1, 1)
          : box.localToGlobal(Offset.zero) & box.size;
      await Share.shareXFiles(
        files,
        subject: '${files.length} document${files.length > 1 ? 's' : ''}',
        sharePositionOrigin: origin,
      );
      if (mounted) _exitSelectionMode();
    } catch (err) {
      _showError('Partage impossible : $err');
    } finally {
      if (mounted) setState(() => _isBulkDownloading = false);
    }
  }

  Future<void> _bulkDuplicate() async {
    final selected = _selectedDocuments;
    if (selected.isEmpty || _isImporting) return;
    setState(() => _isImporting = true);
    var duplicated = 0;
    try {
      for (final doc in selected) {
        final bytes = await _resolveDocumentBytes(doc);
        if (bytes == null) continue;
        final duplicate = await _documentRepository.importDocumentBytes(
          patientId: _patientId,
          bytes: bytes,
          fileName: _duplicateFileName(_publicFileNameFor(doc)),
          tags: doc.tags,
          title: '${doc.title} - copie',
        );
        if (!(kIsWeb && _mimeTypeFor(doc) == 'application/pdf')) {
          await _documentRepository.copyDocumentAnnotations(
            sourceDocumentId: doc.id,
            targetDocumentId: duplicate.id,
          );
        }
        duplicated++;
      }
      if (!mounted) return;
      _exitSelectionMode();
      await _loadDocuments(silent: true, refreshRemote: false);
      if (mounted) {
        _showSnack(
          '$duplicated document${duplicated > 1 ? 's dupliqués' : ' dupliqué'}.',
        );
      }
    } catch (err) {
      _showError('Duplication impossible : $err');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _handleBulkAction(String action) async {
    final selected = _selectedDocuments;
    if (selected.isEmpty) return;
    switch (action) {
      case 'download':
        await _bulkDownload();
      case 'rename':
        if (selected.length == 1) {
          await _showRenameDialog(selected.single);
          if (mounted) _exitSelectionMode();
        }
      case 'share':
        await _bulkShare();
      case 'duplicate':
        await _bulkDuplicate();
      case 'delete':
        await _bulkDelete();
    }
  }

  // ----- Rename -----

  Future<void> _showRenameDialog(DocItem doc) async {
    var editedTitle = doc.title;
    final newTitle = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Renommer le document'),
        content: TextFormField(
          initialValue: doc.title,
          autofocus: true,
          maxLines: 1,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(
            labelText: 'Nom du document',
            border: OutlineInputBorder(),
          ),
          onChanged: (value) => editedTitle = value,
          onFieldSubmitted: (value) {
            final trimmed = value.trim();
            if (trimmed.isNotEmpty) Navigator.pop(dialogContext, trimmed);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Annuler'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kBrandPurple),
            onPressed: () {
              final trimmed = editedTitle.trim();
              if (trimmed.isNotEmpty) Navigator.pop(dialogContext, trimmed);
            },
            child: const Text('Renommer'),
          ),
        ],
      ),
    );
    final trimmed = newTitle?.trim() ?? '';
    if (trimmed.isEmpty || trimmed == doc.title || !mounted) return;
    await _documentRepository.updateDocumentMetadata(
      documentId: doc.id,
      title: trimmed,
      tags: doc.tags,
    );
    await _refreshSingleDocument(doc.id);
    if (mounted) _showSnack('Document renommé.');
  }

  // ----- Helpers -----

  void _showSnack(String message) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(message), backgroundColor: Colors.red.shade700),
      );
  }

  List<DocItem> get _filteredDocuments {
    // Décorrélation avec l'onglet Photos du relevé de visite : les 6
    // tags visite (Logement, Accessibilité, Sanitaires, Plan avant,
    // Plan après, Autres) sont gérés exclusivement dans VAD > Photos
    // et NE DOIVENT PAS apparaître dans la grille générale Documents.
    // Demande utilisateur 2026-04-30 : « les photos de l'espace
    // photos ne doivent pas être mélangés avec les documents de
    // l'espace documents ».
    //
    // À terme, les photos ne devraient même plus vivre dans la table
    // `mobile_documents` mais dans une table dédiée
    // `mobile_visit_photos` (cf. plan de refactor en cours). Tant
    // qu'on partage la table, ce filtre UI reste en place.
    String norm(String s) => s
        .toLowerCase()
        .replaceAll('é', 'e')
        .replaceAll('è', 'e')
        .replaceAll('ê', 'e')
        .replaceAll('à', 'a')
        .replaceAll('â', 'a')
        .replaceAll('ô', 'o')
        .replaceAll('î', 'i')
        .replaceAll('û', 'u')
        .replaceAll('ç', 'c')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final visitTagsNormalized = kVisitPhotoTags.map(norm).toSet();
    bool isVisitTag(String tag) {
      final n = norm(tag);
      if (visitTagsNormalized.contains(n)) return true;
      return n.startsWith('visite - ') || n.startsWith('visite-');
    }

    Iterable<DocItem> docs = _documents.where(
      (doc) => !doc.tags.any(isVisitTag),
    );

    final query = _searchTerm.trim().toLowerCase();
    if (query.isNotEmpty) {
      docs = docs.where((doc) {
        return doc.title.toLowerCase().contains(query) ||
            doc.name.toLowerCase().contains(query) ||
            doc.tags.any((tag) => tag.toLowerCase().contains(query));
      });
    }
    final list = docs.toList();
    if (list.any((doc) => doc.categoryOrder != null)) {
      list.sort((a, b) {
        final ao = a.categoryOrder;
        final bo = b.categoryOrder;
        if (ao != null && bo != null && ao != bo) return ao.compareTo(bo);
        if (ao != null && bo == null) return -1;
        if (ao == null && bo != null) return 1;
        return b.date.compareTo(a.date);
      });
    }
    final previewOrderIds = _documentPreviewOrderIds;
    if (previewOrderIds != null && previewOrderIds.isNotEmpty) {
      final order = <String, int>{
        for (var i = 0; i < previewOrderIds.length; i++) previewOrderIds[i]: i,
      };
      list.sort((a, b) {
        final ao = order[a.id];
        final bo = order[b.id];
        if (ao != null && bo != null && ao != bo) return ao.compareTo(bo);
        if (ao != null && bo == null) return -1;
        if (ao == null && bo != null) return 1;
        return 0;
      });
    }
    return list;
  }

  void _startDocumentDrag(String docId) {
    if (_isSelectionMode) return;
    final docs = _filteredDocuments;
    setState(() {
      _draggingDocumentId = docId;
      _lastDocumentReorderTargetId = null;
      _documentPreviewOrderIds = docs.map((doc) => doc.id).toList();
    });
  }

  void _previewDocumentReorder({
    required String draggedId,
    required String targetId,
    required bool insertAfter,
  }) {
    if (_isSelectionMode || draggedId == targetId) return;
    if (_draggingDocumentId != draggedId) {
      _draggingDocumentId = draggedId;
      _lastDocumentReorderTargetId = null;
    }
    if (_lastDocumentReorderTargetId == targetId) return;
    final orderIds =
        _documentPreviewOrderIds ??
        _filteredDocuments.map((doc) => doc.id).toList();
    final fromIndex = orderIds.indexOf(draggedId);
    final targetIndex = orderIds.indexOf(targetId);
    if (fromIndex < 0 || targetIndex < 0) return;
    final naturalInsertAfter = fromIndex < targetIndex;
    final insertionIndex = targetIndex + (naturalInsertAfter ? 1 : 0);
    final nextIndex = insertionIndex > fromIndex
        ? insertionIndex - 1
        : insertionIndex;
    if (nextIndex == fromIndex) return;
    final reorderedIds = List<String>.from(orderIds);
    final movedId = reorderedIds.removeAt(fromIndex);
    reorderedIds.insert(nextIndex.clamp(0, reorderedIds.length), movedId);
    setState(() {
      _documentPreviewOrderIds = reorderedIds;
      _lastDocumentReorderTargetId = targetId;
    });
  }

  Future<void> _commitDocumentOrder() async {
    if (_isSelectionMode) return;
    final orderIds =
        _documentPreviewOrderIds ??
        _filteredDocuments.map((doc) => doc.id).toList();
    if (orderIds.isEmpty) return;
    setState(() {
      final byId = <String, int>{
        for (var i = 0; i < orderIds.length; i++) orderIds[i]: i,
      };
      _documents = _documents
          .map((doc) {
            final nextOrder = byId[doc.id];
            if (nextOrder == null) return doc;
            return doc.copyWith(categoryOrder: nextOrder);
          })
          .toList(growable: false);
      _documentPreviewOrderIds = null;
      _draggingDocumentId = null;
      _lastDocumentReorderTargetId = null;
    });
    await _dataService.reorderVisitCategoryDocuments(
      orderedDocumentIds: orderIds,
    );
    await _loadDocuments(silent: true, refreshRemote: false);
  }

  // ----- Build -----

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: KeyboardListener(
        focusNode: _keyboardFocus,
        autofocus: true,
        onKeyEvent: (event) {
          if (event is! KeyDownEvent) return;
          // Ctrl / Cmd + A → tout sélectionner
          if ((HardwareKeyboard.instance.isControlPressed ||
                  HardwareKeyboard.instance.isMetaPressed) &&
              event.logicalKey == LogicalKeyboardKey.keyA) {
            _selectAll();
          } else if (event.logicalKey == LogicalKeyboardKey.escape &&
              _isSelectionMode) {
            _exitSelectionMode();
          }
        },
        child: Padding(
          // Marges alignées sur le relevé de visite (`all(24)`) au lieu
          // de `fromLTRB(24, 16, 24, 24)`. Demande utilisateur 2026-04-29 :
          // l'écran Documents doit avoir le même cadre / la même entête
          // que la VAD pour garder la sensation d'être dans le même
          // dossier en passant de l'un à l'autre.
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header bénéficiaire — pattern repris de
              // `VisitReportScreen` : back button rond + NOM Prénom +
              // badges (type d'accompagnement, catégorie de revenu) +
              // pin localisation + adresse complète. Quand on bascule
              // en mode sélection, on remplace badges+pin+adresse par
              // la toolbar (le slot back+nom reste).
              _buildPatientHeader(),
              const SizedBox(height: 16),
              Expanded(child: _buildGridWithDropZone()),
            ],
          ),
        ),
      ),
    );
  }

  /// Wrap la grille des documents dans un `FileDropZone` qui accepte
  /// les drops du Finder Mac (ou Explorer Windows). Sur natif, le
  /// drop zone est un no-op et la grille s'affiche normalement.
  ///
  /// Demande utilisateur 2026-05-05 : « sur Mac, le drag and drop ne
  /// fonctionne pas quand je souhaite prendre un document ou une image
  /// et le mettre direct dans l'espace document. Cela doit être
  /// possible ».
  Widget _buildGridWithDropZone() {
    return FileDropZone(
      onDrop: _importDroppedFiles,
      onHighlight: (on) {
        if (mounted && _dragHighlight != on) {
          setState(() => _dragHighlight = on);
        }
      },
      child: Stack(
        children: [
          _buildGrid(),
          if (_dragHighlight)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    color: kBrandPurple.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: kBrandPurple,
                      width: 2,
                      style: BorderStyle.solid,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(999),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.08),
                          blurRadius: 16,
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: const [
                        Icon(
                          LucideIcons.upload,
                          size: 18,
                          color: kBrandDarkPurple,
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Déposer pour importer',
                          style: TextStyle(
                            color: kBrandDarkPurple,
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Importe les fichiers déposés via drag-and-drop (web Mac uniquement).
  /// Boucle sur chaque fichier et appelle le même chemin que l'import
  /// classique via `pickFiles` → `importDocumentBytes`.
  Future<void> _importDroppedFiles(List<DroppedFile> files) async {
    if (files.isEmpty) return;
    if (_isImporting) return;
    setState(() => _isImporting = true);
    int success = 0;
    int failed = 0;
    try {
      for (final f in files) {
        try {
          // Compression si image (cf. compressImageForUpload).
          final compressed = await compressImageForUpload(
            bytes: f.bytes,
            fileName: f.name,
            sourceMimeType: f.mimeType,
          );
          final autoTitle = compressed.fileName.isNotEmpty
              ? compressed.fileName.split('.').first
              : 'Document';
          await _documentRepository.importDocumentBytes(
            patientId: _patientId,
            bytes: compressed.bytes,
            fileName: compressed.fileName,
            tags: const [],
            title: autoTitle,
          );
          success += 1;
        } catch (_) {
          failed += 1;
        }
      }
      await _loadDocuments(silent: true, refreshRemote: false);
      if (!mounted) return;
      if (success > 0 && failed == 0) {
        _showSnack(
          success == 1 ? 'Document importé.' : '$success documents importés.',
        );
      } else if (success > 0 && failed > 0) {
        _showSnack('$success importé(s), $failed échec(s).');
      } else {
        _showError('Import impossible.');
      }
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  /// Bouton retour aligné sur celui du VAD (visit_report_screen
  /// `_buildBackButton`). Demande utilisateur 2026-05-13 : « fais la
  /// meme flèche pour les autres pages ». 44×44 transparent,
  /// chevronLeft 24px ink-700.
  Widget _buildBackButton() {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.onBack,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(999)),
          alignment: Alignment.center,
          child: const Icon(
            LucideIcons.chevronLeft,
            size: 24,
            color: Color(0xFF2B323A), // ink-700
          ),
        ),
      ),
    );
  }

  /// Entête bénéficiaire — utilise le widget partagé `BeneficiaryHeader`
  /// (refonte 2026-05-15) pour garantir une identité visuelle stricte
  /// avec `DossierScreen` et `VisitReportScreen`. Quand l'utilisateur
  /// passe en mode sélection, on affiche à la place la toolbar de
  /// sélection — mais le bouton retour + le nom restent à leur place
  /// pour ne pas désorienter l'ergo.
  Widget _buildPatientHeader() {
    if (_isSelectionMode) {
      // Mode sélection : header simplifié avec toolbar à droite.
      return SizedBox(
        height: 48,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            _buildBackButton(),
            const SizedBox(width: 16),
            Expanded(child: _buildSelectionToolbar()),
            if (widget.onOpenVisitReport != null) ...[
              const SizedBox(width: 12),
              _buildVisitShortcut(),
            ],
          ],
        ),
      );
    }
    return BeneficiaryHeader(
      dossier: widget.dossier,
      onBack: widget.onBack,
      trailing: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          VisitRecordingButton(dossier: widget.dossier),
          if (widget.onOpenVisitReport != null) _buildVisitShortcut(),
        ],
      ),
    );
  }

  Widget _buildVisitShortcut() => DossierSpaceShortcut(
    toDocuments: false,
    onPressed: _isPicking || _isImporting || _isBulkDownloading
        ? null
        : widget.onOpenVisitReport,
  );

  Widget _buildSelectionToolbar() {
    final allSelected =
        _filteredDocuments.isNotEmpty &&
        _selectedIds.length >= _filteredDocuments.length;
    // Toolbar sur la même ligne que le titre. Boutons dimensionnés plus
    // confortablement (36px) tout en restant alignés verticalement.
    return SizedBox(
      height: 48,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: kBrandPurple.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          children: [
            Text(
              '${_selectedIds.length} sélectionné${_selectedIds.length > 1 ? 's' : ''}',
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                color: kBrandDarkPurple,
                fontSize: 14,
              ),
            ),
            const Spacer(),
            _CompactToolbarButton(
              label: allSelected ? 'Tout désélectionner' : 'Tout sélectionner',
              icon: allSelected ? LucideIcons.checkSquare : LucideIcons.square,
              onTap: allSelected ? _exitSelectionMode : _selectAll,
              color: kBrandDarkPurple,
              background: Colors.transparent,
            ),
            const SizedBox(width: 6),
            PopupMenuButton<String>(
              tooltip: 'Actions sur la sélection',
              enabled: _selectedIds.isNotEmpty,
              onSelected: _handleBulkAction,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: 'download',
                  child: _SelectionActionLabel(
                    icon: LucideIcons.download,
                    label: 'Télécharger',
                  ),
                ),
                PopupMenuItem(
                  value: 'rename',
                  enabled: _selectedIds.length == 1,
                  child: const _SelectionActionLabel(
                    icon: LucideIcons.pencil,
                    label: 'Renommer',
                  ),
                ),
                const PopupMenuItem(
                  value: 'share',
                  child: _SelectionActionLabel(
                    icon: LucideIcons.share2,
                    label: 'Partager',
                  ),
                ),
                const PopupMenuItem(
                  value: 'duplicate',
                  child: _SelectionActionLabel(
                    icon: LucideIcons.copy,
                    label: 'Dupliquer',
                  ),
                ),
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: 'delete',
                  child: _SelectionActionLabel(
                    icon: LucideIcons.trash2,
                    label: 'Supprimer',
                    color: Colors.red,
                  ),
                ),
              ],
              child: Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: kBrandDarkPurple,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  LucideIcons.moreVertical,
                  size: 18,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 6),
            _CompactToolbarButton(
              label: 'Télécharger',
              icon: LucideIcons.download,
              onTap: _isBulkDownloading || _selectedIds.isEmpty
                  ? null
                  : _bulkDownload,
              color: Colors.white,
              background: kBrandPurple,
              isLoading: _isBulkDownloading,
            ),
            const SizedBox(width: 6),
            _CompactToolbarButton(
              label: 'Supprimer',
              icon: LucideIcons.trash2,
              onTap: _selectedIds.isEmpty ? null : _bulkDelete,
              color: Colors.white,
              background: const Color(0xFFDC2626),
            ),
            const SizedBox(width: 10),
            InkWell(
              onTap: _exitSelectionMode,
              borderRadius: BorderRadius.circular(999),
              child: const Padding(
                padding: EdgeInsets.all(8),
                child: Icon(LucideIcons.x, size: 20, color: kBrandDarkPurple),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Supprime tous les documents sélectionnés après une confirmation unique.
  Future<void> _bulkDelete() async {
    if (_selectedIds.isEmpty) return;
    final count = _selectedIds.length;
    final confirmed = await showAppDestructiveConfirmation(
      context: context,
      title: 'Supprimer $count document${count > 1 ? 's' : ''} ?',
      message:
          'Cette action supprimera $count document${count > 1 ? 's' : ''} '
          'localement et les marquera pour suppression distante. Elle est '
          'irréversible.',
      confirmLabel: 'Supprimer',
      icon: LucideIcons.files,
    );
    if (confirmed != true || !mounted) return;
    // Supprimer en parallèle pour aller vite.
    final ids = _selectedIds.toList();
    for (final id in ids) {
      try {
        await _documentRepository.deleteDocument(id);
      } catch (_) {
        // Continue : on ne bloque pas le bulk si un item échoue.
      }
    }
    if (!mounted) return;
    _exitSelectionMode();
    await _loadDocuments(silent: true, refreshRemote: false);
    if (mounted) {
      _showSnack('$count document${count > 1 ? 's supprimés' : ' supprimé'}.');
    }
  }

  Widget _buildGrid() {
    final docs = _filteredDocuments;
    final hasActiveFilter = _searchTerm.trim().isNotEmpty;
    // Si filtres actifs ET aucun résultat → empty state (pas de tile "+" qui
    // prêterait à confusion). Sinon, toujours afficher le tile "+" suivi des
    // documents (y compris quand la grille est totalement vide).
    if (docs.isEmpty && hasActiveFilter) {
      return _EmptyState(searchTerm: _searchTerm);
    }

    return LayoutBuilder(
      builder: (ctx, constraints) {
        const columns = 5;
        const spacing = 16.0;
        const childAspectRatio = 0.82;
        final tileWidth =
            (constraints.maxWidth - spacing * (columns - 1)) / columns;
        final tileHeight = tileWidth / childAspectRatio;
        final itemCount = docs.length + 1;
        final rows = itemCount == 0 ? 0 : ((itemCount - 1) ~/ columns) + 1;
        final gridHeight = rows * tileHeight + (rows - 1) * spacing;

        Offset offsetFor(int index) {
          return Offset(
            (index % columns) * (tileWidth + spacing),
            (index ~/ columns) * (tileHeight + spacing),
          );
        }

        return SingleChildScrollView(
          child: SizedBox(
            height: gridHeight,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedPositioned(
                  key: const ValueKey('doc_add_position'),
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  left: offsetFor(0).dx,
                  top: offsetFor(0).dy,
                  width: tileWidth,
                  height: tileHeight,
                  child: _AddDocumentTile(
                    disabled: _isImporting || _isSelectionMode,
                    onImage: _pickFromGallery,
                    onCamera: _pickFromCamera,
                    onScanner: _pickFromScanner,
                    onFile: _pickFromFile,
                  ),
                ),
                for (var docIndex = 0; docIndex < docs.length; docIndex++)
                  AnimatedPositioned(
                    key: ValueKey('doc_position_${docs[docIndex].id}'),
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    left: offsetFor(docIndex + 1).dx,
                    top: offsetFor(docIndex + 1).dy,
                    width: tileWidth,
                    height: tileHeight,
                    child: _buildDocumentGridCard(
                      docs[docIndex],
                      tileHeight: tileHeight,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildDocumentGridCard(DocItem doc, {required double tileHeight}) {
    final selected = _selectedIds.contains(doc.id);
    final card = DocCard(
      doc: doc,
      selected: selected,
      selectionMode: _isSelectionMode,
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(doc.id);
        } else {
          _previewDocument(doc);
        }
      },
      onSelect: () => _enterSelectionMode(doc.id),
      // Clic sur la checkbox (hover ou déjà sélectionné) → active
      // directement le mode sélection et toggle la card.
      onToggleSelect: () {
        if (!_isSelectionMode) {
          _enterSelectionMode(doc.id);
        } else {
          _toggleSelection(doc.id);
        }
      },
      onDelete: () => _deleteDocument(doc),
      onDownload: () => _downloadDocument(doc),
      onRename: () => _showRenameDialog(doc),
      onShare: () => _shareDocument(doc),
      onDuplicate: () => _duplicateDocument(doc),
    );
    if (_isSelectionMode) return card;
    return _DraggableDocumentSlot(
      key: ValueKey('doc_drag_${doc.id}'),
      doc: doc,
      height: tileHeight,
      isDragging: _draggingDocumentId == doc.id,
      onDragStarted: () => _startDocumentDrag(doc.id),
      onPreviewReorder: _previewDocumentReorder,
      onCommitReorder: _commitDocumentOrder,
      child: card,
    );
  }

  @override
  void dispose() {
    _remoteRefreshScheduler.stop();
    WidgetsBinding.instance.removeObserver(this);
    _documentChangeSubscription?.cancel();
    _syncEngineSubscription?.cancel();
    _keyboardFocus.dispose();
    super.dispose();
  }
}

class _DocumentDragPayload {
  const _DocumentDragPayload({required this.doc});

  final DocItem doc;
}

class _DraggableDocumentSlot extends StatefulWidget {
  const _DraggableDocumentSlot({
    super.key,
    required this.doc,
    required this.height,
    required this.isDragging,
    required this.onDragStarted,
    required this.child,
    required this.onPreviewReorder,
    required this.onCommitReorder,
  });

  final DocItem doc;
  final double height;
  final bool isDragging;
  final VoidCallback onDragStarted;
  final Widget child;
  final void Function({
    required String draggedId,
    required String targetId,
    required bool insertAfter,
  })
  onPreviewReorder;
  final Future<void> Function() onCommitReorder;

  @override
  State<_DraggableDocumentSlot> createState() => _DraggableDocumentSlotState();
}

class _DraggableDocumentSlotState extends State<_DraggableDocumentSlot> {
  bool? _insertAfter;

  bool _isAfterTarget(Offset globalOffset) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return false;
    final local = renderObject.globalToLocal(globalOffset);
    return local.dx > renderObject.size.width / 2;
  }

  bool _isCloseEnoughToTarget(Offset globalOffset) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return false;
    final centerOffset = globalOffset + renderObject.size.center(Offset.zero);
    final local = renderObject.globalToLocal(centerOffset);
    final normalizedX = local.dx / renderObject.size.width;
    final normalizedY = local.dy / renderObject.size.height;
    return normalizedX >= 0.24 &&
        normalizedX <= 0.76 &&
        normalizedY >= 0.24 &&
        normalizedY <= 0.76;
  }

  void _updateInsertionSide(Offset globalOffset) {
    final next = _isAfterTarget(globalOffset);
    if (_insertAfter == next) return;
    setState(() => _insertAfter = next);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 220.0;
        return DragTarget<_DocumentDragPayload>(
          onWillAcceptWithDetails: (details) =>
              details.data.doc.id != widget.doc.id,
          onMove: (details) {
            if (!_isCloseEnoughToTarget(details.offset)) return;
            final insertAfter = _isAfterTarget(details.offset);
            _updateInsertionSide(details.offset);
            widget.onPreviewReorder(
              draggedId: details.data.doc.id,
              targetId: widget.doc.id,
              insertAfter: insertAfter,
            );
          },
          onLeave: (_) {
            if (_insertAfter != null) {
              setState(() => _insertAfter = null);
            }
          },
          onAcceptWithDetails: (details) async {
            if (mounted && _insertAfter != null) {
              setState(() => _insertAfter = null);
            }
          },
          builder: (context, candidates, rejected) {
            final visibleChild = widget.isDragging
                ? Opacity(opacity: 0.25, child: widget.child)
                : widget.child;
            final decoratedChild = Stack(
              clipBehavior: Clip.none,
              children: [visibleChild],
            );
            return MouseRegion(
              cursor: SystemMouseCursors.grab,
              child: Draggable<_DocumentDragPayload>(
                data: _DocumentDragPayload(doc: widget.doc),
                maxSimultaneousDrags: 1,
                onDragStarted: widget.onDragStarted,
                onDragEnd: (_) => widget.onCommitReorder(),
                feedback: Material(
                  color: Colors.transparent,
                  elevation: 0,
                  shadowColor: Colors.transparent,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: IgnorePointer(
                    child: Container(
                      width: width,
                      height: widget.height,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.22),
                            blurRadius: 24,
                            offset: const Offset(0, 12),
                          ),
                        ],
                      ),
                      child: widget.child,
                    ),
                  ),
                ),
                childWhenDragging: Opacity(opacity: 0.25, child: widget.child),
                child: decoratedChild,
              ),
            );
          },
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Dashed "Add document" tile — première tuile de la grille (parity React).
// Tap → popup menu avec 4 options (Image / Caméra / Scanner / Importer).
// ---------------------------------------------------------------------------

class _AddDocumentTile extends StatefulWidget {
  final bool disabled;
  final VoidCallback onImage;
  final VoidCallback onCamera;
  final VoidCallback onScanner;
  final VoidCallback onFile;

  const _AddDocumentTile({
    required this.disabled,
    required this.onImage,
    required this.onCamera,
    required this.onScanner,
    required this.onFile,
  });

  @override
  State<_AddDocumentTile> createState() => _AddDocumentTileState();
}

class _AddDocumentTileState extends State<_AddDocumentTile> {
  bool _hovering = false;

  Future<void> _showMenu(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        box.localToGlobal(
          Offset(box.size.width / 2, box.size.height / 2),
          ancestor: overlay,
        ),
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );

    final choice = await showMenu<_AddChoice>(
      context: context,
      position: position,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: Color(0xFFE4E7EB)),
      ),
      elevation: 12,
      items: [
        _buildMenuItem(
          _AddChoice.image,
          icon: LucideIcons.image,
          label: 'Image',
          subtitle: 'Sélectionner depuis la galerie',
        ),
        _buildMenuItem(
          _AddChoice.camera,
          icon: LucideIcons.camera,
          label: 'Prendre une photo',
          subtitle: 'Avec l\'appareil photo',
        ),
        _buildMenuItem(
          _AddChoice.scanner,
          icon: LucideIcons.scanLine,
          label: 'Scanner un document',
          subtitle: 'PDF ou image',
        ),
        _buildMenuItem(
          _AddChoice.file,
          icon: LucideIcons.upload,
          label: 'Importer',
          subtitle: 'N\'importe quel fichier',
        ),
      ],
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case _AddChoice.image:
        widget.onImage();
        break;
      case _AddChoice.camera:
        widget.onCamera();
        break;
      case _AddChoice.scanner:
        widget.onScanner();
        break;
      case _AddChoice.file:
        widget.onFile();
        break;
    }
  }

  PopupMenuItem<_AddChoice> _buildMenuItem(
    _AddChoice value, {
    required IconData icon,
    required String label,
    required String subtitle,
  }) {
    return PopupMenuItem<_AddChoice>(
      value: value,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: kBrandPurple.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, size: 18, color: kBrandDarkPurple),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF0E1116),
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(fontSize: 14, color: Color(0xFF5C6670)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: widget.disabled
          ? SystemMouseCursors.forbidden
          : SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.disabled ? null : () => _showMenu(context),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          transform: Matrix4.identity(),
          decoration: BoxDecoration(
            color: kBrandPurple.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(16),
          ),
          child: CustomPaint(
            painter: DashedBorderPainter(
              color: widget.disabled
                  ? Color(0xFFB9C0C7)
                  : kBrandPurple.withValues(alpha: _hovering ? 1 : 0.8),
              strokeWidth: 2,
              radius: 16,
              dashLength: 8,
              dashGap: 5,
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: kBrandPurple.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      LucideIcons.plus,
                      size: 26,
                      color: widget.disabled ? Color(0xFF8A939D) : kBrandPurple,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Déposer un fichier\nou prendre une photo',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.nunito(
                      fontSize: 16,
                      fontWeight: FontWeight.w400,
                      height: 1.35,
                      letterSpacing: 0,
                      color: widget.disabled ? Color(0xFF8A939D) : kBrandPurple,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _AddChoice { image, camera, scanner, file }

/// Dessine une bordure pointillée autour d'un rectangle arrondi.
// `DashedBorderPainter` est désormais dans `../components/dashed_border_painter.dart`.

// ---------------------------------------------------------------------------
// Compact toolbar button — hauteur fixe ~24 px pour rentrer dans la ligne du
// titre sans agrandir le header.
// ---------------------------------------------------------------------------

class _CompactToolbarButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final Color color;
  final Color background;
  final bool isLoading;

  const _CompactToolbarButton({
    required this.label,
    required this.icon,
    required this.onTap,
    required this.color,
    required this.background,
    this.isLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 120),
        opacity: disabled ? 0.4 : 1,
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isLoading)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: color,
                  ),
                )
              else
                Icon(icon, size: 18, color: color),
              const SizedBox(width: 10),
              Text(
                label,
                style: TextStyle(
                  color: color,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SelectionActionLabel extends StatelessWidget {
  const _SelectionActionLabel({
    required this.icon,
    required this.label,
    this.color = kBrandDarkPurple,
  });

  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 10),
        Text(label, style: TextStyle(color: color)),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Empty state
// ---------------------------------------------------------------------------

class _EmptyState extends StatelessWidget {
  final String searchTerm;

  const _EmptyState({required this.searchTerm});

  @override
  Widget build(BuildContext context) {
    final hasFilter = searchTerm.trim().isNotEmpty;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            hasFilter ? LucideIcons.search : LucideIcons.folderOpen,
            size: 64,
            color: Color(0xFF8A939D),
          ),
          const SizedBox(height: 16),
          Text(
            hasFilter
                ? 'Aucun document ne correspond aux filtres.'
                : 'Aucun document pour ce dossier.',
            style: TextStyle(color: Color(0xFF2B323A), fontSize: 14),
          ),
          if (!hasFilter) ...[
            const SizedBox(height: 8),
            Text(
              'Utilisez les boutons ci-dessus pour ajouter un document.',
              style: TextStyle(color: Color(0xFF5C6670), fontSize: 14),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Upload / edit modal
// ---------------------------------------------------------------------------

class _UploadResult {
  final String title;
  final String tag;
  _UploadResult(this.title, this.tag);
}

class _UploadModal extends StatefulWidget {
  final String defaultTitle;
  final String defaultTag;

  const _UploadModal({required this.defaultTitle, required this.defaultTag});

  @override
  State<_UploadModal> createState() => _UploadModalState();
}

class _UploadModalState extends State<_UploadModal> {
  late final TextEditingController _titleCtrl;
  late String _tag;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.defaultTitle);
    _tag = _kAvailableTags.contains(widget.defaultTag)
        ? widget.defaultTag
        : 'Autre';
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Enregistrer le document'),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Titre',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: kBrandDarkPurple,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _titleCtrl,
              decoration: InputDecoration(
                hintText: 'Titre du document',
                border: InputBorder.none,
                isDense: true,
              ),
            ),
            const SizedBox(height: 20),
            const Text(
              'Catégorie',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: kBrandDarkPurple,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _kAvailableTags.map((tag) {
                final active = _tag == tag;
                return GestureDetector(
                  onTap: () => setState(() => _tag = tag),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: active ? kBrandPurple : Colors.white,
                      borderRadius: BorderRadius.circular(50),
                    ),
                    child: Text(
                      tag,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: active ? Colors.white : kBrandDarkPurple,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Annuler'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: kBrandPurple),
          onPressed: () {
            final title = _titleCtrl.text.trim();
            if (title.isEmpty) return;
            Navigator.pop(context, _UploadResult(title, _tag));
          },
          child: const Text('Enregistrer'),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Quick-Look style preview dialog :
//   * Pop-up centré (pas plein écran), coins arrondis, fond semi-transparent
//   * Titre éditable + indicateur "• Modifié" + bouton Save
//   * Preview image / PDF
//   * Annotation au stylet sur les images (pen + eraser, 3 couleurs)
//   * L'annotation est persistée en JSON à côté de l'image (.annotation.json)
//   * Le téléchargement aplatit l'annotation sur l'image (flat PNG)
// ---------------------------------------------------------------------------

class DocumentPreview extends StatefulWidget {
  final DocItem doc;
  final DocumentRepository? repository;
  final VoidCallback onDelete;
  final Future<void> Function(String newTitle) onSave;
  final VoidCallback onDownload;

  const DocumentPreview({
    super.key,
    this.repository,
    required this.doc,
    required this.onDelete,
    required this.onSave,
    required this.onDownload,
  });

  @override
  State<DocumentPreview> createState() => _PreviewScreenState();
}

class _PreviewScreenState extends State<DocumentPreview> {
  late DocItem _contentBaseline = widget.doc;
  late final DocumentRepository _repository =
      widget.repository ?? DocumentRepository();
  late TextEditingController _titleCtrl;
  late FocusNode _titleFocus;
  bool _saving = false;
  bool _closePromptOpen = false;
  PdfControllerPinch? _pdfController;
  final GlobalKey<_ImageAnnotatorState> _annotatorKey =
      GlobalKey<_ImageAnnotatorState>();
  // Clé du wrapper PDF — permet d'appeler `saveAll()` pour flusher toutes les
  // pages annotées en une fois (mode PDF multi-pages).
  final GlobalKey<_PdfAnnotatorWrapperState> _pdfWrapperKey =
      GlobalKey<_PdfAnnotatorWrapperState>();
  // Web saves publish a complete PDF; old local overlays are migrated
  // only after the replacement and its upload intent have committed.
  final GlobalKey<_WebPdfAnnotatorWrapperState> _webPdfWrapperKey =
      GlobalKey<_WebPdfAnnotatorWrapperState>();

  // Dernier titre effectivement sauvegardé (initialisé à celui passé en prop).
  // Nécessaire car `widget.doc` est immutable : après `onSave()`, le parent
  // rafraîchit sa liste en DB mais la preview garde la même référence. Sans
  // cet état local, le badge "Modifié" et le prompt unsaved-changes
  // persisteraient même après une sauvegarde réussie.
  late String _savedTitle;
  int _rotationQuarterTurns = 0;
  int _savedRotationQuarterTurns = 0;

  bool get _hasUnsavedTitle =>
      _titleCtrl.text.trim() != _savedTitle &&
      _titleCtrl.text.trim().isNotEmpty;

  bool get _hasUnsavedAnnotation {
    final pdfWrapper = _pdfWrapperKey.currentState;
    if (pdfWrapper != null) {
      // Mode PDF natif : le wrapper agrège le dirty-state de toutes
      // les pages (mémoire + live annotator de la page courante).
      return pdfWrapper.hasUnsavedChanges;
    }
    final webPdf = _webPdfWrapperKey.currentState;
    if (webPdf != null) {
      // Mode PDF web : pareil que natif, agrégat per-page côté PWA.
      return webPdf.hasUnsavedChanges;
    }
    return _annotatorKey.currentState?.hasUnsavedChanges ?? false;
  }

  int get _pendingRotationQuarterTurns =>
      (_rotationQuarterTurns - _savedRotationQuarterTurns) % 4;

  bool get _hasUnsavedRotation => _pendingRotationQuarterTurns != 0;

  bool get _hasAnyUnsaved =>
      _hasUnsavedTitle || _hasUnsavedAnnotation || _hasUnsavedRotation;

  @override
  void initState() {
    super.initState();
    _savedTitle = widget.doc.title;
    _titleCtrl = TextEditingController(text: widget.doc.title);
    _titleFocus = FocusNode();
    _titleCtrl.addListener(() => setState(() {}));
    _initPdfIfNeeded();
  }

  void _initPdfIfNeeded() {
    if (widget.doc.type == 'pdf' &&
        widget.doc.localPath != null &&
        widget.doc.localPath!.isNotEmpty &&
        File(widget.doc.localPath!).existsSync()) {
      _pdfController = PdfControllerPinch(
        document: PdfDocument.openFile(widget.doc.localPath!),
      );
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _titleFocus.dispose();
    _pdfController?.dispose();
    super.dispose();
  }

  Future<bool> _handleSave() async {
    if (_saving) return false;
    if (!_hasAnyUnsaved &&
        _pdfWrapperKey.currentState?.hasLegacyInk != true &&
        _webPdfWrapperKey.currentState?.hasLegacyOverlays != true) {
      return true;
    }
    _titleFocus.unfocus();
    setState(() => _saving = true);
    try {
      if (_hasUnsavedTitle) {
        final newTitle = _titleCtrl.text.trim();
        await widget.onSave(newTitle);
        // Synchronise la baseline locale — sinon le badge "Modifié" et le
        // prompt unsaved-changes restent actifs après un save réussi.
        _savedTitle = newTitle;
      }
      final nativePdf = _pdfWrapperKey.currentState;
      final webPdf = _webPdfWrapperKey.currentState;
      if (webPdf != null &&
          (_hasUnsavedAnnotation ||
              _hasUnsavedRotation ||
              webPdf.hasLegacyOverlays)) {
        final expected = await _repository.fetchDocument(widget.doc.id);
        if (expected == null ||
            !samePdfEditingRevision(_contentBaseline, expected) ||
            expected.annotationsJson != _contentBaseline.annotationsJson) {
          throw StateError(
            'Une autre version du PDF est disponible. Vos modifications restent ouvertes.',
          );
        }
        await webPdf.savePdfDocument(
          quarterTurns: _rotationQuarterTurns,
          publish: (bytes) async {
            _contentBaseline = await _repository.enqueueReplacementBytes(
              documentId: widget.doc.id,
              bytes: bytes,
              fileName: publicDocumentFileName(
                storedName: widget.doc.name,
                title: _savedTitle,
                mimeType: 'application/pdf',
              ),
              mimeType: 'application/pdf',
              preservePdfSidecars: false,
              expectedDocument: expected,
            );
          },
        );
        _savedRotationQuarterTurns = _rotationQuarterTurns;
      }
      if (nativePdf?.hasLegacyInk == true && nativePdf?.canSaveInk != true) {
        throw StateError(
          'PDF indisponible : annotations conservees sans modification.',
        );
      }
      if (nativePdf?.canSaveInk == true &&
          (_hasUnsavedAnnotation ||
              _hasUnsavedRotation ||
              nativePdf!.hasLegacyInk)) {
        final expected = await _repository.fetchDocument(widget.doc.id);
        if (hasLocalPdfOverlays(expected?.annotationsJson)) {
          throw StateError(
            'Ce PDF contient des annotations web historiques : conversion necessaire. Original conserve.',
          );
        }
        if (expected == null ||
            !samePdfEditingRevision(_contentBaseline, expected)) {
          throw StateError(
            'Une autre version du PDF est disponible. Vos traits restent ouverts.',
          );
        }
        await nativePdf!.savePdfDocument(
          quarterTurns: _rotationQuarterTurns,
          publish: (path) async {
            _contentBaseline = await _repository.enqueueReplacementFile(
              documentId: widget.doc.id,
              sourceFile: File(path),
              fileName: publicDocumentFileName(
                storedName: widget.doc.name,
                title: _savedTitle,
                mimeType: 'application/pdf',
              ),
              mimeType: 'application/pdf',
              preservePdfSidecars: false,
              expectedDocument: expected,
            );
          },
        );
        _savedRotationQuarterTurns = _rotationQuarterTurns;
      } else if (_hasUnsavedAnnotation && webPdf == null) {
        final pdfWrapper = _pdfWrapperKey.currentState;
        if (pdfWrapper != null) {
          // Mode PDF natif : persiste les traits page par page à côté du
          // PDF. Le fichier PDF original reste intact et multipage.
          final current = await _repository.fetchDocument(widget.doc.id);
          await pdfWrapper.saveAll(mirrorPdfPath: current?.localPath);
        } else {
          // Image simple (jpg/png) : aplat unique sans notion de page.
          await _reuploadFlattenedImage();
          _savedRotationQuarterTurns = _rotationQuarterTurns;
          await _annotatorKey.currentState?.saveAnnotation();
        }
      }
      if (_hasUnsavedRotation) {
        await _saveRotation();
        _savedRotationQuarterTurns = _rotationQuarterTurns;
      }
      if (mounted) setState(() {});
      return !_hasAnyUnsaved;
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_saveErrorMessage(err))));
      }
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _saveErrorMessage(Object error) {
    if (error is FileSystemException) {
      return 'Enregistrement impossible dans le stockage local. '
          'Vos modifications restent ouvertes. Réessayez après avoir '
          'vérifié l’espace disponible.';
    }
    return 'Enregistrement impossible : $error';
  }

  void _rotateClockwise() {
    if (_saving) return;
    setState(() {
      // Conserver une valeur croissante évite que l'animation reparte en sens
      // inverse lors du passage du quatrième quart de tour au suivant.
      _rotationQuarterTurns += 1;
    });
  }

  Future<Uint8List?> _sourceBytes() async {
    final dataUrl = widget.doc.dataUrl;
    if (dataUrl != null && dataUrl.isNotEmpty) {
      final comma = dataUrl.indexOf(',');
      if (comma > 0) return base64Decode(dataUrl.substring(comma + 1));
    }
    final path = widget.doc.localPath?.trim() ?? '';
    if (!kIsWeb && path.isNotEmpty && await File(path).exists()) {
      return File(path).readAsBytes();
    }
    final url = documentPreviewUrl(widget.doc);
    if (url.isEmpty) return null;
    if (kIsWeb) {
      return MediaCacheService.instance.webCachedFetch(
        url,
        headers: MediaCacheService.authHeaders(),
      );
    }
    final cached = await MediaCacheService.instance.fetch(
      url,
      headers: MediaCacheService.authHeaders(),
    );
    return cached?.readAsBytes();
  }

  Future<void> _saveRotation() async {
    if (!_hasUnsavedRotation) return;
    // The preview retains its opening revision. Every save is therefore
    // relative to that source, not to the last persisted rotation.
    final delta = _rotationQuarterTurns % 4;

    if (_looksLikePdf()) {
      final fileName = publicDocumentFileName(
        storedName: widget.doc.name,
        title: widget.doc.title,
        mimeType: 'application/pdf',
        type: 'pdf',
      );

      final rotationService = PdfRotationService.instance;
      var nativeSourcePath = '';
      final localPath = widget.doc.localPath?.trim() ?? '';
      if (rotationService.supportsNativeRotation) {
        if (localPath.isNotEmpty && await File(localPath).exists()) {
          nativeSourcePath = localPath;
        }
        final previewPath = _pdfWrapperKey.currentState?.pdfPath.trim() ?? '';
        if (nativeSourcePath.isEmpty &&
            previewPath.isNotEmpty &&
            await File(previewPath).exists()) {
          nativeSourcePath = previewPath;
        }
        final remoteUrl = documentPreviewUrl(widget.doc);
        if (nativeSourcePath.isEmpty && remoteUrl.isNotEmpty) {
          final cached = await MediaCacheService.instance.fetch(
            remoteUrl,
            headers: MediaCacheService.authHeaders(),
          );
          if (cached != null && await cached.exists()) {
            nativeSourcePath = cached.path;
          }
        }
      }

      if (nativeSourcePath.isNotEmpty) {
        final rotatedPath = delta == 0
            ? nativeSourcePath
            : await rotationService.rotatePdfFile(
                sourcePath: nativeSourcePath,
                quarterTurns: delta,
              );
        if (rotatedPath != null) {
          final rotatedFile = File(rotatedPath);
          try {
            if (await rotatedFile.exists()) {
              _contentBaseline = await _repository.enqueueReplacementFile(
                documentId: widget.doc.id,
                sourceFile: rotatedFile,
                fileName: fileName,
                mimeType: 'application/pdf',
                annotationSourcePath: _pdfWrapperKey.currentState?.pdfPath,
                expectedDocument: _contentBaseline,
              );
              return;
            }
          } finally {
            if (rotatedPath != nativeSourcePath) {
              try {
                await rotatedFile.delete();
              } catch (_) {
                // Temp cleanup best-effort.
              }
            }
          }
        }
      }

      if (rotationService.supportsNativeRotation) {
        throw StateError('fichier PDF local indisponible pour rotation');
      }

      final source = await _sourceBytes();
      if (source == null || source.isEmpty) {
        throw StateError('fichier indisponible');
      }
      final rotated = delta == 0 ? source : await _rotatePdf(source, delta);
      _contentBaseline = await _repository.enqueueReplacementBytes(
        documentId: widget.doc.id,
        bytes: rotated,
        fileName: fileName,
        mimeType: 'application/pdf',
        annotationSourcePath: _pdfWrapperKey.currentState?.pdfPath,
        expectedDocument: _contentBaseline,
      );
      return;
    }

    final source = await _sourceBytes();
    if (source == null || source.isEmpty) {
      throw StateError('fichier indisponible');
    }
    final annotator = _annotatorKey.currentState;
    final bytes = annotator != null
        ? await annotator.exportFlatPng(quarterTurns: delta)
        : await exportDocumentImage(
            source: source,
            viewport: const Size(1, 1),
            paintInk: (_, _) {},
            quarterTurns: delta,
          );
    if (bytes == null) throw StateError('Export image impossible');
    final originalName = publicDocumentFileName(
      storedName: widget.doc.name,
      title: widget.doc.title,
      type: widget.doc.type,
    );
    final dot = originalName.lastIndexOf('.');
    final base = dot > 0 ? originalName.substring(0, dot) : originalName;
    _contentBaseline = await _repository.enqueueReplacementBytes(
      documentId: widget.doc.id,
      bytes: bytes,
      fileName: '$base.png',
      mimeType: 'image/png',
      expectedDocument: _contentBaseline,
    );
  }

  Future<Uint8List> _rotatePdf(Uint8List source, int quarterTurns) async {
    final sourcePdf = await PdfDocument.openData(source);
    final output = pw.Document();
    try {
      for (
        var pageNumber = 1;
        pageNumber <= sourcePdf.pagesCount;
        pageNumber++
      ) {
        final page = await sourcePdf.getPage(pageNumber);
        try {
          final rendered = await page.render(
            width: page.width * 2,
            height: page.height * 2,
            format: PdfPageImageFormat.png,
          );
          if (rendered == null) continue;
          final decoded = img.decodeImage(rendered.bytes);
          if (decoded == null) continue;
          final rotated = img.copyRotate(decoded, angle: quarterTurns * 90);
          final png = Uint8List.fromList(img.encodePng(rotated));
          final format = PdfPageFormat(
            rotated.width.toDouble(),
            rotated.height.toDouble(),
            marginAll: 0,
          );
          output.addPage(
            pw.Page(
              pageFormat: format,
              build: (_) => pw.Image(
                pw.MemoryImage(png),
                width: format.width,
                height: format.height,
                fit: pw.BoxFit.fill,
              ),
            ),
          );
        } finally {
          await page.close();
        }
      }
    } finally {
      await sourcePdf.close();
    }
    return Uint8List.fromList(await output.save());
  }

  /// Produit un PNG aplati (image originale + strokes) et l'enqueue comme
  /// re-upload pour NocoDB. Sans cela les annotations restaient côté client
  /// uniquement — la version serveur affichait le fichier original pristine.
  Future<void> _reuploadFlattenedImage() async {
    final annotator = _annotatorKey.currentState;
    if (annotator == null) throw StateError('annotations indisponibles');
    final bytes = await annotator.exportFlatPng(
      quarterTurns: _rotationQuarterTurns,
    );
    if (bytes == null) throw StateError('export des annotations impossible');
    _contentBaseline = await _repository.enqueueAnnotatedReuploadBytes(
      documentId: widget.doc.id,
      bytes: bytes,
      expectedDocument: _contentBaseline,
    );
  }

  Future<void> _handleClose() async {
    if (_saving || _closePromptOpen) return;
    if (!_hasAnyUnsaved) {
      Navigator.pop(context);
      return;
    }
    _closePromptOpen = true;
    try {
      final choice = await showAppConfirmationDialog<_UnsavedChoice>(
        context: context,
        title: 'Modifications non enregistrées',
        message: 'Des modifications sont en cours. Que souhaitez-vous faire ?',
        tone: AppConfirmationTone.warning,
        showCloseButton: true,
        closeValue: _UnsavedChoice.cancel,
        actions: const [
          AppConfirmationAction(
            label: 'Quitter sans enregistrer',
            value: _UnsavedChoice.discard,
            isDestructive: true,
          ),
          AppConfirmationAction(
            label: 'Enregistrer',
            value: _UnsavedChoice.save,
            icon: LucideIcons.save,
            isPrimary: true,
          ),
        ],
      );
      if (!mounted || choice == null || choice == _UnsavedChoice.cancel) return;
      if (choice == _UnsavedChoice.save && !await _handleSave()) return;
      if (mounted) Navigator.pop(context);
    } finally {
      _closePromptOpen = false;
    }
  }

  Future<void> _handleDownloadWithAnnotation() async {
    final webPdf = _webPdfWrapperKey.currentState;
    if (webPdf != null && (_hasAnyUnsaved || webPdf.hasLegacyOverlays)) {
      if (await _handleSave()) widget.onDownload();
      return;
    }
    if (_looksLikePdf() &&
        !PdfInkService.instance.supported &&
        _hasUnsavedAnnotation) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Les annotations PDF ne sont pas encore integrees au fichier : telechargement interrompu.',
          ),
        ),
      );
      return;
    }
    if (_looksLikePdf() &&
        PdfInkService.instance.supported &&
        (_hasAnyUnsaved || _pdfWrapperKey.currentState?.hasLegacyInk == true)) {
      if (await _handleSave()) widget.onDownload();
      return;
    }
    if (!_hasAnyUnsaved) {
      widget.onDownload();
      return;
    }
    // For images with annotations : flatten the drawing on the image and let
    // the user save the merged PNG. For other types, delegate to the normal
    // download path.
    final annotator = _annotatorKey.currentState;
    if (widget.doc.type == 'image' && annotator != null) {
      final bytes = await annotator.exportFlatPng(
        quarterTurns: _rotationQuarterTurns,
      );
      if (bytes == null || !mounted) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Export impossible. Vos modifications restent ouvertes.',
              ),
            ),
          );
        }
        return;
      }
      final publicName = publicDocumentFileName(
        storedName: widget.doc.name,
        title: widget.doc.title,
        type: widget.doc.type,
      );
      final dot = publicName.lastIndexOf('.');
      final publicBaseName = dot > 0
          ? publicName.substring(0, dot)
          : publicName;
      final baseName = widget.doc.title.isNotEmpty
          ? widget.doc.title
          : publicBaseName;
      final suggested = '$baseName-annoté.png';
      final saved = await FilePicker.platform.saveFile(
        dialogTitle: 'Enregistrer le document annoté',
        fileName: suggested,
        bytes: bytes,
      );
      if (!mounted) return;
      if (saved == null) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Enregistré dans : $saved')));
      return;
    }
    widget.onDownload();
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    // Quick-Look sizing : on prend 80% de l'écran, plafonné pour desktop.
    final maxWidth = (screenSize.width * 0.82).clamp(600.0, 1200.0);
    final maxHeight = (screenSize.height * 0.85).clamp(420.0, 900.0);

    return PopScope(
      canPop: !_saving && !_hasAnyUnsaved,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleClose();
      },
      // Tap sur le fond sombre (en dehors de la card) → on route vers
      // `_handleClose` qui se charge de la logique :
      //   • Aucune modif non sauvée → ferme directement
      //   • Modifs en cours → dialog de confirmation (X / Ignorer / Save)
      // Avant : `barrierDismissible: false` bloquait la fermeture sur
      // clic extérieur, donc même APRÈS un Save l'utilisateur devait
      // cliquer le X. Maintenant, un click extérieur post-save ferme
      // immédiatement (pas de prompt, le travail est sauvé).
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _handleClose,
        child: Center(
          child: GestureDetector(
            // Absorbe le tap sur le body pour qu'il ne remonte pas au
            // GestureDetector du fond (sinon dessiner = fermer la modale).
            onTap: () {},
            child: Material(
              color: Colors.transparent,
              child: Container(
                width: maxWidth,
                height: maxHeight,
                decoration: BoxDecoration(
                  color: const Color(0xFF1E1E22),
                  borderRadius: BorderRadius.circular(18),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.5),
                      blurRadius: 40,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Column(
                    children: [
                      _buildToolbar(),
                      Expanded(
                        child: AbsorbPointer(
                          absorbing: _saving,
                          child: _buildPreviewBody(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildToolbar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF2B2B31),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: ExcludeFocus(
                    excluding: _saving,
                    child: AbsorbPointer(
                      absorbing: _saving,
                      child: TextField(
                        controller: _titleCtrl,
                        focusNode: _titleFocus,
                        // Flutter web can update readOnly after its DOM input
                        // has been detached. Focus/pointer guards lock it there.
                        readOnly: _saving && !kIsWeb,
                        maxLines: 1,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                        cursorColor: kBrandPurple,
                        decoration: const InputDecoration(
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(vertical: 6),
                          border: InputBorder.none,
                        ),
                        onSubmitted: (_) => _handleSave(),
                      ),
                    ),
                  ),
                ),
                if (_hasAnyUnsaved) ...[
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.amber.shade900.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(50),
                    ),
                    child: Text(
                      '• Modifié',
                      style: TextStyle(
                        color: Colors.amber.shade200,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          _TopbarButton(
            icon: LucideIcons.rotateCw,
            tooltip: 'Pivoter le document de 90°',
            onPressed: _saving ? null : _rotateClockwise,
          ),
          const SizedBox(width: 4),
          _TopbarButton(
            icon: LucideIcons.download,
            tooltip: 'Télécharger',
            onPressed: _saving ? null : _handleDownloadWithAnnotation,
          ),
          const SizedBox(width: 4),
          _SaveButton(
            enabled:
                (_hasAnyUnsaved ||
                    _pdfWrapperKey.currentState?.hasLegacyInk == true ||
                    _webPdfWrapperKey.currentState?.hasLegacyOverlays ==
                        true) &&
                !_saving,
            saving: _saving,
            onPressed: _handleSave,
          ),
          const SizedBox(width: 4),
          _TopbarButton(
            icon: LucideIcons.trash2,
            tooltip: 'Supprimer',
            color: Colors.red.shade300,
            onPressed: _saving ? null : widget.onDelete,
          ),
          const SizedBox(width: 4),
          _TopbarButton(
            icon: LucideIcons.x,
            tooltip: 'Fermer',
            onPressed: _saving ? null : _handleClose,
          ),
        ],
      ),
    );
  }

  /// Détection tolérante du type de fichier : on regarde doc.type MAIS
  /// AUSSI l'extension du nom/URL/path — le type en DB peut être 'doc' pour
  /// une vraie image si l'extension n'a pas été reconnue à l'import.
  bool _looksLikeImage() {
    final doc = widget.doc;
    if (doc.type == 'image') return true;
    final candidates = [
      doc.name,
      doc.localPath ?? '',
      doc.url ?? '',
    ].map((s) => s.toLowerCase()).toList();
    return candidates.any(
      (s) =>
          s.endsWith('.png') ||
          s.endsWith('.jpg') ||
          s.endsWith('.jpeg') ||
          s.endsWith('.webp') ||
          s.endsWith('.gif') ||
          s.endsWith('.heic') ||
          s.endsWith('.bmp'),
    );
  }

  bool _looksLikePdf() {
    final doc = widget.doc;
    if (doc.type == 'pdf') return true;
    final candidates = [
      doc.name,
      doc.localPath ?? '',
      doc.url ?? '',
    ].map((s) => s.toLowerCase());
    return candidates.any((s) => s.endsWith('.pdf'));
  }

  Widget _buildPreviewBody() {
    final doc = widget.doc;
    final isImage = _looksLikeImage();
    final isPdf = _looksLikePdf();

    // Image locale (natif) → annotation directe sur le fichier disque.
    if (!kIsWeb &&
        isImage &&
        doc.localPath != null &&
        doc.localPath!.isNotEmpty &&
        File(doc.localPath!).existsSync()) {
      return _ImageAnnotator(
        key: _annotatorKey,
        imagePath: doc.localPath!,
        rotationQuarterTurns: _rotationQuarterTurns,
        onChanged: () => setState(() {}),
      );
    }
    // Image avec dataUrl local (web, doc importé offline pas encore poussé)
    // → annotation directe sur les bytes décodés.
    if (kIsWeb && isImage && doc.dataUrl != null && doc.dataUrl!.isNotEmpty) {
      final dataUrl = doc.dataUrl!;
      final comma = dataUrl.indexOf(',');
      if (comma > 0) {
        try {
          final bytes = base64Decode(dataUrl.substring(comma + 1));
          return _ImageAnnotator(
            key: _annotatorKey,
            imageBytes: bytes,
            rotationQuarterTurns: _rotationQuarterTurns,
            onChanged: () => setState(() {}),
          );
        } catch (_) {
          // dataUrl mal formé → on tombe sur l'URL distante.
        }
      }
    }
    // Image distante → on télécharge via MediaCacheService (fichier sur
    // natif, bytes sur web), puis on active l'annotation dessus.
    if (isImage && doc.url != null && doc.url!.isNotEmpty) {
      return _RemoteImageAnnotatorWrapper(
        url: documentPreviewUrl(doc),
        annotatorKey: _annotatorKey,
        rotationQuarterTurns: _rotationQuarterTurns,
        onChanged: () => setState(() {}),
        fallback: _remoteOrIcon(),
      );
    }
    if (isImage) {
      return _remoteOrIcon();
    }

    // PDF local → on rend chaque page en PNG via pdfx et on permet
    // l'annotation au stylet sur chaque page (navigation précédent / suivant).
    // Native uniquement : `_PdfAnnotatorWrapper` repose sur `File` IO pour
    // persister les PNGs annotés.
    if (!kIsWeb &&
        isPdf &&
        doc.localPath != null &&
        doc.localPath!.isNotEmpty &&
        File(doc.localPath!).existsSync()) {
      return _PdfAnnotatorWrapper(
        pdfPath: doc.localPath!,
        wrapperKey: _pdfWrapperKey,
        rotationQuarterTurns: _rotationQuarterTurns,
        onChanged: () => setState(() {}),
      );
    }

    // PDF distant sur iPad/iOS/macOS : si le merge remote a affiché le
    // document avant que `local_file_path` soit hydraté, on télécharge le
    // binaire à la demande, on le met en cache disque, puis on l'ouvre avec
    // le même annotator PDF que les fichiers locaux.
    if (!kIsWeb && isPdf && doc.url != null && doc.url!.isNotEmpty) {
      return _RemotePdfAnnotatorWrapper(
        doc: doc,
        wrapperKey: _pdfWrapperKey,
        rotationQuarterTurns: _rotationQuarterTurns,
        onChanged: () => setState(() {}),
      );
    }

    // PDF distant sur web → on télécharge les bytes (cache SQLite +
    // auth-aware), on rend la page courante en PNG via `pdfx
    // .openData` puis on l'enveloppe dans `_ImageAnnotator` (mode
    // bytes) pour permettre le dessin au stylet. Le re-upload du
    // résultat flattened passe par `enqueueAnnotatedReuploadBytes`.
    if (kIsWeb && isPdf) {
      return _WebPdfAnnotatorWrapper(
        doc: doc,
        wrapperKey: _webPdfWrapperKey,
        rotationQuarterTurns: _rotationQuarterTurns,
        onChanged: () => setState(() {}),
      );
    }

    return _unsupportedPanel();
  }

  Widget _unsupportedPanel() {
    final doc = widget.doc;
    return Builder(
      builder: (ctx) {
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Container(
              padding: const EdgeInsets.all(32),
              margin: const EdgeInsets.all(32),
              decoration: BoxDecoration(
                color: Color(0xFF0E1116),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    doc.type == 'pdf' ? LucideIcons.fileText : LucideIcons.file,
                    size: 96,
                    color: doc.type == 'pdf'
                        ? Colors.red.shade300
                        : Color(0xFF8A939D),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    doc.name,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Prévisualisation non disponible pour ce format.',
                    style: TextStyle(color: Color(0xFF8A939D), fontSize: 14),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 24),
                  if (doc.localPath != null && doc.localPath!.isNotEmpty)
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () async {
                          final result = await OpenFilex.open(doc.localPath!);
                          if (result.type != ResultType.done && ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Ouverture impossible : ${result.message}',
                                ),
                              ),
                            );
                          }
                        },
                        icon: const Icon(LucideIcons.externalLink, size: 16),
                        label: const Text('Ouvrir dans une autre app'),
                        style: FilledButton.styleFrom(
                          backgroundColor: kBrandPurple,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _remoteOrIcon() {
    final doc = widget.doc;
    if (doc.url != null && doc.url!.isNotEmpty) {
      return InteractiveViewer(
        child: Center(
          child: RemoteImage(
            url: documentPreviewUrl(doc),
            cacheKey: documentVisualCacheKey(doc),
            fit: BoxFit.contain,
            fallback: const Center(
              child: Icon(
                LucideIcons.imageOff,
                size: 96,
                color: Colors.white54,
              ),
            ),
          ),
        ),
      );
    }
    return const Center(
      child: Icon(LucideIcons.imageOff, size: 96, color: Colors.white54),
    );
  }
}

enum _UnsavedChoice { cancel, discard, save }

class _SaveButton extends StatelessWidget {
  final bool enabled;
  final bool saving;
  final VoidCallback onPressed;

  const _SaveButton({
    required this.enabled,
    required this.saving,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Enregistrer',
      child: Material(
        color: enabled ? kBrandPurple : Colors.white.withValues(alpha: 0.1),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: enabled ? onPressed : null,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Center(
              child: saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      LucideIcons.save,
                      size: 18,
                      color: enabled
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.3),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TopbarButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final Color? color;
  final VoidCallback? onPressed;

  const _TopbarButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      icon: Icon(icon, color: color ?? Colors.white),
      tooltip: tooltip,
    );
  }
}

// ---------------------------------------------------------------------------
// Image annotator : image + overlay de traits au stylet.
// - Persistance : annotation JSON stockée dans `{localPath}.annotation.json`
// - Export : aplati l'annotation sur l'image et renvoie les bytes PNG
// - Toolbar : pen (3 couleurs), eraser, undo, clear
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Web PDF viewer + annotator (mode bytes)
// ---------------------------------------------------------------------------

/// Visualise + annote un PDF côté **web**. Chargement des bytes via
/// `MediaCacheService.webCachedFetch` (cache SQLite + auth
/// `X-App-Session`), rendu de chaque page en PNG via `pdfx` (PdfDocument
/// .openData), puis enveloppe la page courante dans un `_ImageAnnotator`
/// (mode bytes) pour permettre le dessin au stylet.
///
/// Le re-upload du résultat flattened (page courante annotée) passe par
/// `DocumentRepository.enqueueAnnotatedReuploadBytes` — déclenché depuis
/// le bouton Save du `_PreviewScreen` via `exportFlatPng()`.
///
/// Les nouveaux traits web sont exportes en calque transparent et integres
/// au PDF original dans un worker. Les anciens aplats locaux sont repris
/// avec toutes leurs pages. Seul le commit du PDF complet acquitte le save.
class _WebPdfAnnotatorWrapper extends StatefulWidget {
  const _WebPdfAnnotatorWrapper({
    required this.doc,
    required this.onChanged,
    required this.rotationQuarterTurns,
    this.wrapperKey,
  }) : super(key: wrapperKey);

  final DocItem doc;
  final VoidCallback onChanged;
  final int rotationQuarterTurns;
  final GlobalKey<_WebPdfAnnotatorWrapperState>? wrapperKey;

  @override
  State<_WebPdfAnnotatorWrapper> createState() =>
      _WebPdfAnnotatorWrapperState();
}

class _WebPdfAnnotatorWrapperState extends State<_WebPdfAnnotatorWrapper> {
  PdfDocument? _doc;
  Uint8List? _sourceBytes;
  Uint8List? _currentOverlay;
  final _legacyPages = <int>{};
  final _pageAspects = <int, double>{};
  bool hasLegacyOverlays = false;
  bool _changingPage = false;
  int _currentPage = 1;
  int _totalPages = 1;
  Uint8List? _currentImage;
  final Map<int, Uint8List> _pagePreviews = {};
  final Map<int, Future<Uint8List>> _pageRenderJobs = {};
  final GlobalKey<DocumentPageSlideState> _pageSlideKey = GlobalKey();
  int _renderTicket = 0;
  bool _loading = true;
  String? _error;
  // Une nouvelle clé à chaque page empêche Flutter de réutiliser les traits
  // du canvas précédent lorsque l'image de fond change.
  GlobalKey<_ImageAnnotatorState> _liveAnnotatorKey = GlobalKey();

  /// Map en mémoire des annotations par page : clé = numéro de page
  /// (1-indexé), valeur = bytes PNG aplati. Hydraté au boot depuis
  /// `widget.doc.annotationsJson` puis mis à jour quand l'ergo
  /// change de page (capture des strokes courants en aplat). Persisté
  /// integres au PDF uniquement lors de son enregistrement explicite.
  final Map<int, Uint8List> _flatPagesByPage = {};

  /// Pages modifiees depuis la derniere publication complete du PDF.
  final Set<int> _dirtyPages = {};

  /// True dès qu'une page a un dirty pending, OU si le live annotator
  /// a des strokes non encore capturés en aplat. Lu par le parent
  /// `_PreviewScreen` pour activer le bouton Save.
  bool get hasUnsavedChanges {
    if (_dirtyPages.isNotEmpty) return true;
    final live = _liveAnnotatorKey.currentState;
    return live?.hasUnsavedChanges ?? false;
  }

  @override
  void initState() {
    super.initState();
    try {
      _hydrateAnnotationsMap();
      // Warm the worker while online; subsequent saves need no server/CDN.
      unawaited(prepareWebPdfExport().catchError((Object _) {}));
      _open();
    } catch (error) {
      _loading = false;
      _error = 'Annotations illisibles : original conserve. $error';
    }
  }

  /// Décode la map persistée dans `documents.annotations_json` pour
  /// repeupler [_flatPagesByPage] avec les bytes des pages déjà
  /// annotées (visibles dès le 1er affichage de la page).
  void _hydrateAnnotationsMap() {
    final pages = decodeWebPdfOverlays(widget.doc.annotationsJson);
    for (final entry in pages.entries) {
      _flatPagesByPage[entry.key] = entry.value.bytes;
      _legacyPages.add(entry.key);
    }
    hasLegacyOverlays = pages.isNotEmpty;
  }

  @override
  void dispose() {
    // ignore: discarded_futures
    _doc?.close();
    super.dispose();
  }

  Future<void> _open() async {
    final url = documentPreviewUrl(widget.doc);
    final dataUrl = widget.doc.dataUrl;

    Uint8List? bytes;
    // 1. data URL local (upload offline non encore poussé)
    if (dataUrl != null && dataUrl.isNotEmpty) {
      final comma = dataUrl.indexOf(',');
      if (comma > 0) {
        try {
          bytes = base64Decode(dataUrl.substring(comma + 1));
        } catch (error, stack) {
          logSwallowedError('documents_screen._open', error, stack);
        }
      }
    }
    // 2. URL distante : on tente d'abord le cache (offline-friendly),
    //    PUIS si le cache renvoie des bytes invalides ou vides, on
    //    force un re-fetch réseau frais. Demande utilisateur 2026-05-05 :
    //    sur macOS web le PDF "Synchronisé" refusait de s'ouvrir parce
    //    qu'une entrée stale (HTML SPA fallback / bytes 0) traînait
    //    dans `web_media_cache` depuis les "Load failed" d'hier.

    /// Capture la dernière exception levée par `PdfDocument.openData` —
    /// utilisée pour enrichir le message d'erreur final si TOUS les
    /// fallbacks (data URL → cache → cache invalidé+refetch) échouent.
    /// Permet à l'ergo de signaler le diagnostic exact (token, 404,
    /// PDF tronqué, etc.) au lieu d'un « fichier introuvable » générique.
    Object? lastOpenError;
    int? lastBytesLength;
    bool lastBytesLookedLikePdf = false;

    Future<bool> tryOpenBytes(Uint8List? data) async {
      if (data == null || data.isEmpty) return false;
      lastBytesLength = data.length;
      // Validation magic-number PDF : un vrai PDF commence par "%PDF-".
      // Si ce n'est pas le cas (= bytes corrompus, HTML, etc.), on
      // skippe pour laisser place à un re-fetch.
      if (data.length < 5 ||
          data[0] != 0x25 ||
          data[1] != 0x50 ||
          data[2] != 0x44 ||
          data[3] != 0x46 ||
          data[4] != 0x2D) {
        lastBytesLookedLikePdf = false;
        return false;
      }
      lastBytesLookedLikePdf = true;
      try {
        // PDF.js may transfer its buffer to its worker. Keep the opening
        // source intact for repeated exports and offline retries.
        final doc = await PdfDocument.openData(Uint8List.fromList(data));
        if (!mounted) {
          // ignore: discarded_futures
          doc.close();
          return true;
        }
        if (_flatPagesByPage.keys.any((page) => page > doc.pagesCount)) {
          await doc.close();
          throw StateError('Annotation rattachee a une page absente');
        }
        _doc = doc;
        _sourceBytes = data;
        _totalPages = doc.pagesCount;
        await _renderCurrent();
        return true;
      } catch (e) {
        lastOpenError = e;
        return false;
      }
    }

    if (await tryOpenBytes(bytes)) return;

    // Cache miss / data URL absente / bytes invalides → fetch via cache.
    if (url.isNotEmpty) {
      bytes = await MediaCacheService.instance.webCachedFetch(
        url,
        headers: MediaCacheService.authHeaders(),
      );
      if (await tryOpenBytes(bytes)) return;

      // Si même le cache renvoie quelque chose qui n'ouvre pas, on
      // invalide l'entrée stale et on retente un fetch réseau direct
      // (bypass cache). Ça récupère un dossier généré sur un autre
      // device dont la 1ère fetch sur cette machine avait échoué et
      // laissé du HTML/0 byte dans le cache local.
      await MediaCacheService.instance.invalidateUrl(url);
      bytes = await MediaCacheService.instance.webCachedFetch(
        url,
        headers: MediaCacheService.authHeaders(),
      );
      if (await tryOpenBytes(bytes)) return;
    }

    if (!mounted) return;
    // Message d'erreur diagnostic : on précise pourquoi ça a échoué.
    //   - Aucun byte récupéré → URL invalide / 401 / 404 silencieux
    //   - Bytes mais pas du PDF → SPA HTML / JSON erreur / fichier
    //     corrompu côté serveur (template generation crash ?)
    //   - Bytes PDF mais openData échoue → PDF tronqué / lib pdfx
    //     incompatible avec ce PDF particulier
    String message;
    if (lastBytesLength == null) {
      message =
          'Lecture du PDF impossible — aucun fichier reçu '
          '(URL invalide, problème d\'authentification ou hors-ligne).';
    } else if (!lastBytesLookedLikePdf) {
      message =
          'Lecture du PDF impossible — le serveur a renvoyé '
          '${lastBytesLength!} octets qui ne sont pas un PDF valide '
          '(fichier corrompu côté serveur ou réponse d\'erreur).';
    } else {
      final errStr = lastOpenError?.toString() ?? 'erreur inconnue';
      message = 'Lecture du PDF impossible — $errStr';
    }
    setState(() {
      _loading = false;
      _error = message;
    });
  }

  /// Rend le PDF original et prepare son calque local separement.
  Future<void> _renderCurrent() async {
    final doc = _doc;
    if (doc == null) return;
    final pageNumber = _currentPage;
    final ticket = ++_renderTicket;
    try {
      final bytes = await _ensurePagePreview(pageNumber);
      if (!mounted || ticket != _renderTicket || pageNumber != _currentPage) {
        return;
      }
      setState(() {
        _currentImage = bytes;
        _currentOverlay = _flatPagesByPage[pageNumber];
        _loading = false;
      });
      widget.onChanged();
      unawaited(_prefetchNeighbors(pageNumber));
    } catch (e) {
      if (!mounted || ticket != _renderTicket || pageNumber != _currentPage) {
        return;
      }
      setState(() {
        _loading = false;
        _error = 'Rendu page $pageNumber impossible : $e';
      });
    }
  }

  Future<Uint8List> _ensurePagePreview(int number) async {
    final cached = _pagePreviews[number];
    if (cached != null) return cached;
    final existing = _pageRenderJobs[number];
    if (existing != null) return existing;
    final job = _renderPagePreview(number);
    _pageRenderJobs[number] = job;
    try {
      return await job;
    } finally {
      _pageRenderJobs.remove(number);
    }
  }

  Future<Uint8List> _renderPagePreview(int number) async {
    final page = await _doc!.getPage(number);
    try {
      _pageAspects[number] = page.width / page.height;
      final flat = _flatPagesByPage[number];
      if (flat != null && _legacyPages.contains(number)) {
        _flatPagesByPage[number] = await normalizeLegacyWebPdfPage(
          flat,
          _pageAspects[number]!,
        );
        _legacyPages.remove(number);
      }
      final scale = math.min(2.0, 4096 / math.max(page.width, page.height));
      final image = await page.render(
        width: page.width * scale,
        height: page.height * scale,
        format: PdfPageImageFormat.png,
      );
      if (image == null) throw StateError('Rendu PDF vide');
      if (mounted) {
        await precacheImage(MemoryImage(image.bytes), context);
        final overlay = _flatPagesByPage[number];
        if (mounted && overlay != null) {
          await precacheImage(MemoryImage(overlay), context);
        }
        if (mounted) _pagePreviews[number] = image.bytes;
      }
      return image.bytes;
    } finally {
      await page.close();
    }
  }

  Future<void> _prefetchNeighbors(int center) async {
    // Keep the displayed page and its neighbors, including their decoded image.
    _pagePreviews.removeWhere((number, _) => (number - _currentPage).abs() > 1);
    for (final number in [center - 1, center + 1]) {
      if (!mounted || center != _currentPage) return;
      if (number < 1 || number > _totalPages) continue;
      try {
        await _ensurePagePreview(number);
        if (mounted) setState(() {});
      } catch (_) {
        // The current page remains usable if a neighboring preview fails.
      }
    }
  }

  Widget? _neighborPreview(int number) {
    final bytes = _pagePreviews[number];
    if (bytes == null) return null;
    return ColoredBox(
      color: const Color(0xFF0E1116),
      child: Center(
        child: RotatedBox(
          quarterTurns: widget.rotationQuarterTurns,
          child: Image.memory(bytes, fit: BoxFit.contain),
        ),
      ),
    );
  }

  Future<void> _turnPage(int direction) async {
    final target = _currentPage + direction;
    if (_changingPage || target < 1 || target > _totalPages) return;
    if (!_pagePreviews.containsKey(target)) {
      await _prefetchNeighbors(_currentPage);
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
    }
    if (mounted) await _pageSlideKey.currentState?.turnPage(direction);
  }

  /// Capture les strokes courants en aplat PNG et les stocke en
  /// mémoire pour la page courante. Marque la page dirty si l'aplat
  /// a changé. Appelé avant chaque navigation et avant chaque save.
  Future<bool> _captureCurrentPageFlat({bool throwOnFailure = false}) async {
    final live = _liveAnnotatorKey.currentState;
    if (live == null || !live.hasUnsavedChanges) return true;
    try {
      final flat = await live.exportPdfOverlayPng();
      if (flat == null) throw StateError('export des annotations impossible');
      _flatPagesByPage[_currentPage] = flat;
      _dirtyPages.add(_currentPage);
      return true;
    } catch (_) {
      if (throwOnFailure) rethrow;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Impossible de conserver les annotations. '
              'La page reste ouverte, réessayez.',
            ),
          ),
        );
      }
      return false;
    }
  }

  /// Prepare un PDF complet depuis la source d'ouverture, puis publie
  /// atomiquement sa revision et son intention d'upload.
  Future<void> savePdfDocument({
    required int quarterTurns,
    required Future<void> Function(Uint8List) publish,
  }) async {
    if (_sourceBytes == null || _error != null || _loading || _changingPage) {
      throw StateError('PDF pas encore disponible. Modifications conservees.');
    }
    await _captureCurrentPageFlat(throwOnFailure: true);
    final bytes = await exportWebPdf(
      source: _sourceBytes!,
      pages: _flatPagesByPage.map(
        (page, bytes) => MapEntry(
          page,
          WebPdfPageSnapshot(
            bytes,
            legacyViewport: _legacyPages.contains(page),
          ),
        ),
      ),
      quarterTurns: quarterTurns,
    );
    await publish(bytes);
    _dirtyPages.clear();
    hasLegacyOverlays = false;
    // Reset le hash du live annotator pour faire disparaître le
    // badge "Modifié" même si on reste sur la même page.
    await _liveAnnotatorKey.currentState?.saveAnnotation();
    if (mounted) {
      setState(() {});
      widget.onChanged();
    }
  }

  Future<void> _goToPage(int page) async {
    if (_changingPage || _loading || page < 1 || page > _totalPages) return;
    setState(() => _changingPage = true);
    try {
      if (!await _captureCurrentPageFlat() || !mounted) return;
      // Keep the slide and outgoing canvas mounted until the target is ready.
      final bytes = await _ensurePagePreview(page);
      if (!mounted) return;
      setState(() {
        _currentPage = page;
        _currentImage = bytes;
        _currentOverlay = _flatPagesByPage[page];
        _liveAnnotatorKey = GlobalKey<_ImageAnnotatorState>();
      });
      widget.onChanged();
      unawaited(_prefetchNeighbors(page));
    } finally {
      if (mounted) setState(() => _changingPage = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            _error!,
            style: const TextStyle(color: Colors.white70, fontSize: 14),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (_loading && _currentImage == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Column(
      children: [
        Expanded(
          child: AbsorbPointer(
            absorbing: _changingPage,
            child: _currentImage == null
                ? const SizedBox.shrink()
                : DocumentPageSlide(
                    key: _pageSlideKey,
                    page: _currentPage,
                    previous: _neighborPreview(_currentPage - 1),
                    next: _neighborPreview(_currentPage + 1),
                    canSwipe: () =>
                        _liveAnnotatorKey.currentState?.canChangePage ?? true,
                    onPageChange: (direction) =>
                        _goToPage(_currentPage + direction),
                    current: _ImageAnnotator(
                      key: _liveAnnotatorKey,
                      imageBytes: _currentImage,
                      pdfOverlayBytes: _currentOverlay,
                      pageAspectRatio: _pageAspects[_currentPage],
                      rotationQuarterTurns: widget.rotationQuarterTurns,
                      onChanged: widget.onChanged,
                      onPageSwipe: (_) {},
                    ),
                  ),
          ),
        ),
        if (_totalPages > 1)
          Container(
            color: Colors.black.withValues(alpha: 0.6),
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(
                    LucideIcons.chevronLeft,
                    color: Colors.white,
                  ),
                  onPressed: !_changingPage && !_loading && _currentPage > 1
                      ? () => _turnPage(-1)
                      : null,
                  tooltip: 'Page précédente',
                ),
                const SizedBox(width: 12),
                Text(
                  '$_currentPage / $_totalPages',
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                const SizedBox(width: 12),
                IconButton(
                  icon: const Icon(
                    LucideIcons.chevronRight,
                    color: Colors.white,
                  ),
                  onPressed:
                      !_changingPage && !_loading && _currentPage < _totalPages
                      ? () => _turnPage(1)
                      : null,
                  tooltip: 'Page suivante',
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Wrapper qui télécharge une image distante via [MediaCacheService] puis
/// affiche un [_ImageAnnotator] sur le fichier local mis en cache. Permet
/// d'annoter des documents synchronisés depuis le serveur (pas de localPath).
class _RemotePdfAnnotatorWrapper extends StatefulWidget {
  final DocItem doc;
  final VoidCallback onChanged;
  final int rotationQuarterTurns;
  final GlobalKey<_PdfAnnotatorWrapperState>? wrapperKey;

  const _RemotePdfAnnotatorWrapper({
    required this.doc,
    required this.onChanged,
    required this.rotationQuarterTurns,
    this.wrapperKey,
  });

  @override
  State<_RemotePdfAnnotatorWrapper> createState() =>
      _RemotePdfAnnotatorWrapperState();
}

class _RemotePdfAnnotatorWrapperState
    extends State<_RemotePdfAnnotatorWrapper> {
  int _loadGeneration = 0;
  String? _pdfPath;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _RemotePdfAnnotatorWrapper oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (documentVisualCacheKey(oldWidget.doc) !=
        documentVisualCacheKey(widget.doc)) {
      _pdfPath = null;
      _error = null;
      _loading = true;
      _load();
    }
  }

  Future<bool> _looksLikePdfFile(File file) async {
    try {
      if (!await file.exists()) return false;
      final raf = await file.open();
      try {
        final bytes = await raf.read(5);
        return bytes.length == 5 &&
            bytes[0] == 0x25 &&
            bytes[1] == 0x50 &&
            bytes[2] == 0x44 &&
            bytes[3] == 0x46 &&
            bytes[4] == 0x2D;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  String _messageForDiagnosis(MediaFetchDiagnosis? diagnosis) {
    if (diagnosis == null) {
      return 'PDF indisponible pour le moment. Réessayez avec la connexion active.';
    }
    if (diagnosis.isAuthError) {
      return 'Accès au PDF refusé : la session semble expirée. Déconnectez-vous puis reconnectez-vous.';
    }
    if (diagnosis.isMissing) {
      return 'PDF introuvable côté serveur.';
    }
    if (diagnosis.isServerError) {
      return 'Serveur temporairement indisponible pour charger ce PDF.';
    }
    if (diagnosis.isNetworkError) {
      return 'Réseau indisponible ou instable pour charger ce PDF.';
    }
    if (diagnosis.statusCode >= 200 &&
        diagnosis.statusCode < 300 &&
        diagnosis.bodyLength == 0) {
      return 'Le fichier reçu est vide.';
    }
    if (diagnosis.statusCode > 0) {
      return 'Téléchargement du PDF impossible (HTTP ${diagnosis.statusCode}).';
    }
    return diagnosis.message ?? 'PDF indisponible pour le moment.';
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final document = widget.doc;
    final url = documentPreviewUrl(document);
    if (url.isEmpty) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'URL du PDF absente.';
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    final file = await MediaCacheService.instance.fetch(
      url,
      headers: MediaCacheService.authHeaders(),
    );
    if (!mounted || generation != _loadGeneration) return;

    if (file == null || !await file.exists()) {
      final diagnosis = await MediaCacheService.instance.diagnose(
        url,
        headers: MediaCacheService.authHeaders(),
      );
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = _messageForDiagnosis(diagnosis);
      });
      return;
    }

    final validPdf = await _looksLikePdfFile(file);
    if (!mounted || generation != _loadGeneration) return;
    if (!validPdf) {
      setState(() {
        _loading = false;
        _error = 'Le fichier reçu ne ressemble pas à un PDF valide.';
      });
      return;
    }

    unawaited(
      DocumentRepository()
          .storeLocalDocumentPath(
            expectedDocument: document,
            localFilePath: file.path,
          )
          .catchError((Object error) {
            debugPrint(
              '[docs preview] cache binding failed (${error.runtimeType})',
            );
            return false;
          }),
    );

    setState(() {
      _pdfPath = file.path;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Container(
        color: const Color(0xFF0E1116),
        alignment: Alignment.center,
        child: const CircularProgressIndicator(color: Colors.white),
      );
    }

    if (_error != null) {
      return Container(
        color: const Color(0xFF0E1116),
        alignment: Alignment.center,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(LucideIcons.fileX, size: 72, color: Colors.white54),
                const SizedBox(height: 16),
                Text(
                  _error!,
                  style: const TextStyle(color: Colors.white70, fontSize: 14),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _load,
                  icon: const Icon(LucideIcons.refreshCw, size: 16),
                  label: const Text('Réessayer'),
                  style: FilledButton.styleFrom(backgroundColor: kBrandPurple),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final pdfPath = _pdfPath;
    if (pdfPath == null || pdfPath.isEmpty) {
      return const SizedBox.shrink();
    }

    return _PdfAnnotatorWrapper(
      pdfPath: pdfPath,
      wrapperKey: widget.wrapperKey,
      rotationQuarterTurns: widget.rotationQuarterTurns,
      onChanged: widget.onChanged,
    );
  }
}

/// Wrapper qui rend les pages d'un PDF en PNG (via pdfx) et les passe au
/// [_ImageAnnotator]. Permet d'annoter chaque page avec le stylet, exactement
/// comme une image. Navigation précédent/suivant entre les pages.
class _PdfAnnotatorWrapper extends StatefulWidget {
  final String pdfPath;
  final VoidCallback onChanged;
  final int rotationQuarterTurns;

  /// Clé pour permettre au parent d'appeler `saveAll()` — écrit toutes les
  /// pages modifiées sur disque en une fois.
  final GlobalKey<_PdfAnnotatorWrapperState>? wrapperKey;

  const _PdfAnnotatorWrapper({
    required this.pdfPath,
    required this.onChanged,
    required this.rotationQuarterTurns,
    this.wrapperKey,
  }) : super(key: wrapperKey);

  @override
  State<_PdfAnnotatorWrapper> createState() => _PdfAnnotatorWrapperState();
}

class _PdfAnnotatorWrapperState extends State<_PdfAnnotatorWrapper> {
  bool hasLegacyInk = false;
  final Map<int, List<Map<String, dynamic>>> _embeddedPages = {};
  final Map<int, double> _pageAspects = {};
  Size _viewport = Size.zero;
  Size? _legacyViewport;
  bool get canSaveInk =>
      PdfInkService.instance.supported && _doc != null && _error == null;
  PdfDocument? _doc;
  int _currentPage = 1;
  int _totalPages = 1;
  final Map<int, String> _pagePngPaths = {};
  final Map<int, Future<void>> _pageRenderJobs = {};
  final GlobalKey<DocumentPageSlideState> _pageSlideKey = GlobalKey();
  bool _rendering = false;
  String? _error;
  // L'état du canvas est page-scoped; les snapshots assurent la continuité
  // lorsqu'on revient sur une page déjà visitée.
  GlobalKey<_ImageAnnotatorState> _liveAnnotatorKey = GlobalKey();

  // Snapshots en mémoire des annotations par page — préservés entre deux
  // changements de page. Non écrits sur disque tant que `saveAll()` n'est
  // pas appelé (via le bouton Save global).
  final Map<int, List<_AnnotStroke>> _memoryStrokesByPage = {};
  // Pages dont le contenu en mémoire diffère du disque — à flush au Save.
  final Set<int> _dirtyPages = {};

  String get pdfPath => widget.pdfPath;

  Future<void> _ensurePageStrokes(int number) async {
    if (_memoryStrokesByPage.containsKey(number)) return;
    var json = _embeddedPages[number];
    if (json == null) {
      final legacy = File('${widget.pdfPath}.page$number.png.annotation.json');
      if (await legacy.exists()) {
        final raw = (jsonDecode(await legacy.readAsString()) as List)
            .cast<Map<String, dynamic>>();
        json = migrateLegacyPdfInk(
          raw,
          viewport: _legacyViewport ?? _viewport,
          aspectRatio: _pageAspects[number]!,
          quarterTurns: 0,
        );
      }
    }
    final strokes = <_AnnotStroke>[];
    for (final value in json ?? <Map<String, dynamic>>[]) {
      final stroke = _AnnotStroke.fromJson(value);
      if (stroke == null) {
        throw const FormatException('Annotation PDF illisible');
      }
      strokes.add(stroke);
    }
    _memoryStrokesByPage[number] = strokes;
  }

  Future<void> savePdfDocument({
    required int quarterTurns,
    required Future<void> Function(String path) publish,
  }) async {
    if (!canSaveInk) throw StateError('PDF pas encore disponible');
    _captureCurrentPage();
    for (var number = 1; number <= _totalPages; number++) {
      if (!_pageAspects.containsKey(number)) {
        final page = await _doc!.getPage(number);
        _pageAspects[number] = page.width / page.height;
        await page.close();
      }
      await _ensurePageStrokes(number);
    }
    final output = await PdfInkService.instance.write(
      sourcePath: widget.pdfPath,
      pages: _memoryStrokesByPage.map(
        (page, strokes) =>
            MapEntry(page, strokes.map((stroke) => stroke.toJson()).toList()),
      ),
      quarterTurns: quarterTurns,
    );
    try {
      await publish(output);
    } finally {
      try {
        await File(output).delete();
      } catch (error, stack) {
        logSwallowedError('documents_screen.savePdfDocument', error, stack);
      }
    }
    _dirtyPages.clear();
    hasLegacyInk = false;
    await _liveAnnotatorKey.currentState?.saveAnnotation();
    if (mounted) widget.onChanged();
  }

  /// True dès qu'au moins une page a été modifiée depuis le dernier save.
  bool get hasUnsavedChanges {
    if (_dirtyPages.isNotEmpty) return true;
    // La page actuellement affichée peut avoir des modifs que le wrapper
    // n'a pas encore "capturées" dans la map mémoire.
    final live = _liveAnnotatorKey.currentState;
    return live?.hasUnsavedChanges ?? false;
  }

  /// Sauvegarde toutes les pages modifiées sur disque (JSON annotation par
  /// page). Appelé par _PreviewScreen._handleSave.
  Future<void> saveAll({String? mirrorPdfPath}) async {
    // 1. Capture la page courante depuis le live annotator.
    _captureCurrentPage();
    // 2. Persiste chaque page dirty sur disque.
    await persistDirtyDocumentPages(
      dirtyPages: _dirtyPages,
      persistPage: (page) async {
        final pngPath =
            _pagePngPaths[page] ?? '${widget.pdfPath}.page$page.png';
        final jsonPath = '$pngPath.annotation.json';
        final strokes = _memoryStrokesByPage[page] ?? const [];
        final paths = {
          jsonPath,
          if (mirrorPdfPath != null && mirrorPdfPath.isNotEmpty)
            '$mirrorPdfPath.page$page.png.annotation.json',
        };
        for (final path in paths) {
          final f = File(path);
          if (strokes.isEmpty) {
            if (await f.exists()) await f.delete();
          } else {
            final json = jsonEncode(strokes.map((s) => s.toJson()).toList());
            await NativeFileProtection.instance.writeProtectedString(
              path,
              json,
            );
          }
        }
      },
    );
    // Reset le hash de l'annotator courant pour que le badge "Modifié"
    // disparaisse aussi côté UI.
    await _liveAnnotatorKey.currentState?.saveAnnotation();
    if (mounted) widget.onChanged();
  }

  /// Copie les strokes live du `_ImageAnnotator` courant dans la map mémoire.
  void _captureCurrentPage() {
    final live = _liveAnnotatorKey.currentState;
    if (live == null) return;
    final strokes = live.currentStrokes;
    final previous = _memoryStrokesByPage[_currentPage];
    _memoryStrokesByPage[_currentPage] = strokes;
    // Le premier snapshot mémoire d'une page sert uniquement à préserver
    // son état pendant la navigation. Il ne doit pas compter comme une
    // modification tant que l'annotator live ne signale aucun vrai changement.
    if (live.hasUnsavedChanges ||
        (previous != null && !_strokesEqual(previous, strokes))) {
      _dirtyPages.add(_currentPage);
    }
  }

  bool _strokesEqual(List<_AnnotStroke> a, List<_AnnotStroke> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (!identical(a[index], b[index])) return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _openDoc();
  }

  @override
  void dispose() {
    _doc?.close();
    // Cleanup des PNGs temporaires créés par `_renderPage` (un par page
    // visitée) — sans ça, à chaque ouverture/fermeture du preview on
    // créait `<pdf>.page1.png`, `<pdf>.page2.png`, etc. qui restaient
    // sur disque indéfiniment. Sur iPad après 100 ouvertures, le dossier
    // offline_documents devenait énorme. Les fichiers `.annotation.json`
    // sont préservés (c'est la source de vérité des annotations).
    for (final path in _pagePngPaths.values.toList()) {
      try {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {
        // Best effort — un échec de cleanup ne doit pas faire crasher
        // la fermeture de l'aperçu.
      }
    }
    super.dispose();
  }

  Future<void> _openDoc() async {
    try {
      final doc = await PdfDocument.openFile(widget.pdfPath);
      if (!mounted) {
        await doc.close();
        return;
      }
      if (PdfInkService.instance.supported) {
        try {
          hasLegacyInk = await PdfInkService.instance.hasLegacySidecars(
            widget.pdfPath,
          );
          _embeddedPages.addAll(
            await PdfInkService.instance.read(widget.pdfPath),
          );
        } catch (_) {
          await doc.close();
          rethrow;
        }
      }
      if (!mounted) {
        await doc.close();
        return;
      }
      setState(() {
        _doc = doc;
        _totalPages = doc.pagesCount;
      });
      await _renderPage(1);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Ouverture PDF impossible : $e');
    }
  }

  Future<void> _renderPage(int pageNumber) async {
    final doc = _doc;
    if (doc == null || pageNumber < 1 || pageNumber > _totalPages) return;
    // Avant de quitter la page courante, on capture ses strokes en mémoire
    // pour ne pas les perdre lors du rebuild.
    _captureCurrentPage();
    setState(() => _rendering = true);
    try {
      await _ensurePagePng(pageNumber);
      if (!mounted) return;
      await precacheImage(FileImage(File(_pagePngPaths[pageNumber]!)), context);
      if (!mounted) return;
      setState(() {
        if (pageNumber != _currentPage) {
          _liveAnnotatorKey = GlobalKey<_ImageAnnotatorState>();
        }
        _currentPage = pageNumber;
        _rendering = false;
      });
      widget.onChanged();
      unawaited(_prefetchNeighbors(pageNumber));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Rendu de la page impossible : $e';
        _rendering = false;
      });
    }
  }

  Future<void> _ensurePagePng(int pageNumber) async {
    if (_pagePngPaths.containsKey(pageNumber)) return;
    final existing = _pageRenderJobs[pageNumber];
    if (existing != null) return existing;
    final job = _renderPagePng(pageNumber);
    _pageRenderJobs[pageNumber] = job;
    try {
      await job;
    } finally {
      _pageRenderJobs.remove(pageNumber);
    }
  }

  Future<void> _renderPagePng(int pageNumber) async {
    final doc = _doc;
    if (doc == null) return;
    String? pngPath;
    final page = await doc.getPage(pageNumber);
    _pageAspects[pageNumber] = page.width / page.height;
    try {
      if (PdfInkService.instance.supported) {
        await _ensurePageStrokes(pageNumber);
        pngPath = await PdfInkService.instance.render(
          sourcePath: widget.pdfPath,
          page: pageNumber,
          width: math.min(page.width * 2, 2048),
          omitManagedInk: true,
        );
      } else {
        final rendered = await page.render(
          width: page.width * 2,
          height: page.height * 2,
          format: PdfPageImageFormat.png,
          backgroundColor: '#FFFFFF',
        );
        if (rendered == null) throw StateError('Rendu PDF vide');
        pngPath = '${widget.pdfPath}.page$pageNumber.png';
        await NativeFileProtection.instance.writeProtectedBytes(
          pngPath,
          rendered.bytes,
        );
      }
    } finally {
      await page.close();
    }
    if (mounted) {
      await precacheImage(FileImage(File(pngPath)), context);
    }
    _pagePngPaths[pageNumber] = pngPath;
  }

  Future<void> _prefetchNeighbors(int center) async {
    for (final number in [center - 1, center + 1]) {
      if (number < 1 ||
          number > _totalPages ||
          _pagePngPaths.containsKey(number)) {
        continue;
      }
      try {
        await _ensurePagePng(number);
        if (mounted) setState(() {});
      } catch (_) {
        // Keep the displayed page available if preloading fails.
      }
    }
  }

  Widget? _neighborPreview(int number) {
    final path = _pagePngPaths[number];
    if (path == null) return null;
    return ColoredBox(
      color: const Color(0xFF0E1116),
      child: Center(
        child: RotatedBox(
          quarterTurns: widget.rotationQuarterTurns,
          child: Image.file(File(path), fit: BoxFit.contain),
        ),
      ),
    );
  }

  Future<void> _turnPage(int direction) async {
    final target = _currentPage + direction;
    if (_rendering || target < 1 || target > _totalPages) return;
    if (!_pagePngPaths.containsKey(target)) {
      await _ensurePagePng(target);
      if (!mounted) return;
      setState(() {});
      await WidgetsBinding.instance.endOfFrame;
    }
    if (mounted) await _pageSlideKey.currentState?.turnPage(direction);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      _viewport = constraints.biggest;
      _legacyViewport ??= _viewport;
      return _buildContent(context);
    },
  );

  Widget _buildContent(BuildContext context) {
    if (_error != null) {
      return Container(
        color: Color(0xFF0E1116),
        alignment: Alignment.center,
        child: Text(_error!, style: const TextStyle(color: Colors.white)),
      );
    }
    final pngPath = _pagePngPaths[_currentPage];
    if (pngPath == null) {
      return Container(
        color: Color(0xFF0E1116),
        alignment: Alignment.center,
        child: const CircularProgressIndicator(color: Colors.white),
      );
    }
    // Strokes à injecter dans l'annotator : mémoire d'abord, sinon laisser
    // charger depuis disque si JSON existant.
    final seeded = _memoryStrokesByPage[_currentPage];
    return Stack(
      children: [
        Positioned.fill(
          child: DocumentPageSlide(
            key: _pageSlideKey,
            page: _currentPage,
            previous: _neighborPreview(_currentPage - 1),
            next: _neighborPreview(_currentPage + 1),
            canSwipe: () =>
                _liveAnnotatorKey.currentState?.canChangePage ?? true,
            onPageChange: (direction) => _renderPage(_currentPage + direction),
            current: _ImageAnnotator(
              key: _liveAnnotatorKey,
              imagePath: pngPath,
              pageAspectRatio: PdfInkService.instance.supported
                  ? _pageAspects[_currentPage]
                  : null,
              rotationQuarterTurns: widget.rotationQuarterTurns,
              onChanged: widget.onChanged,
              onPageSwipe: (_) {},
              initialStrokes: seeded,
              // Le save est piloté par le wrapper (`saveAll()`), pas par
              // chaque annotator individuel.
              autoPersistToDisk: false,
            ),
          ),
        ),
        // Navigation entre pages (seulement si > 1 page).
        if (_totalPages > 1)
          Positioned(
            top: 12,
            left: 0,
            right: 0,
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.95),
                  borderRadius: BorderRadius.circular(999),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.08),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      onPressed: _currentPage > 1 ? () => _turnPage(-1) : null,
                      icon: const Icon(LucideIcons.chevronLeft, size: 18),
                      visualDensity: VisualDensity.compact,
                      tooltip: 'Page précédente',
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        '$_currentPage / $_totalPages',
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: _currentPage < _totalPages
                          ? () => _turnPage(1)
                          : null,
                      icon: const Icon(LucideIcons.chevronRight, size: 18),
                      visualDensity: VisualDensity.compact,
                      tooltip: 'Page suivante',
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (_rendering)
          const Positioned(
            top: 12,
            right: 12,
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.white,
              ),
            ),
          ),
      ],
    );
  }
}

class _RemoteImageAnnotatorWrapper extends StatefulWidget {
  final String url;
  final GlobalKey<_ImageAnnotatorState> annotatorKey;
  final VoidCallback onChanged;
  final int rotationQuarterTurns;
  final Widget fallback;

  const _RemoteImageAnnotatorWrapper({
    required this.url,
    required this.annotatorKey,
    required this.onChanged,
    required this.rotationQuarterTurns,
    required this.fallback,
  });

  @override
  State<_RemoteImageAnnotatorWrapper> createState() =>
      _RemoteImageAnnotatorWrapperState();
}

class _RemoteImageAnnotatorWrapperState
    extends State<_RemoteImageAnnotatorWrapper> {
  /// Mode natif : `File` issu du cache filesystem.
  File? _file;

  /// Mode web : bytes issus du cache SQLite (`webCachedFetch`).
  Uint8List? _bytes;

  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _RemoteImageAnnotatorWrapper oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _file = null;
      _bytes = null;
      _failed = false;
      _load();
    }
  }

  /// Vérifie qu'un buffer ressemble à une image COMPLÈTE (JPEG / PNG /
  /// GIF / WebP / BMP / HEIC). Détecte les entrées stales dans
  /// `web_media_cache` (HTML SPA fallback, 0 byte) ET les uploads
  /// tronqués (PNG sans bloc IEND, JPEG sans marqueur EOI 0xFFD9).
  ///
  /// Renforcé 2026-05-07 — bug rapporté : un PNG tronqué à exactement
  /// 1 MiB était stocké tel quel sur NocoDB, le serveur le re-servait
  /// au format complet (1 MiB), mais Safari iPad PWA refusait de
  /// rendre la moitié inférieure car bloc IEND manquant. La validation
  /// head-only laissait passer ces bytes corrompus dans le cache.
  bool _looksLikeImageBytes(Uint8List? bytes) {
    if (bytes == null || bytes.length < 8) return false;
    // JPEG: FF D8 FF en tête + FF D9 en queue
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      if (bytes.length < 4) return false;
      final last = bytes.length;
      return bytes[last - 2] == 0xFF && bytes[last - 1] == 0xD9;
    }
    // PNG: 89 50 4E 47 en tête + bloc IEND (12 bytes) en queue
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      if (bytes.length < 12) return false;
      final last = bytes.length;
      return bytes[last - 12] == 0x00 &&
          bytes[last - 11] == 0x00 &&
          bytes[last - 10] == 0x00 &&
          bytes[last - 9] == 0x00 &&
          bytes[last - 8] == 0x49 &&
          bytes[last - 7] == 0x45 &&
          bytes[last - 6] == 0x4E &&
          bytes[last - 5] == 0x44 &&
          bytes[last - 4] == 0xAE &&
          bytes[last - 3] == 0x42 &&
          bytes[last - 2] == 0x60 &&
          bytes[last - 1] == 0x82;
    }
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) return true;
    if (bytes.length >= 12 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return true;
    }
    return false;
  }

  Future<void> _load() async {
    // Web : fetch bytes via le cache SQLite (`dart:io File` n'existe pas
    // dans le navigateur). Native : fetch File via le cache filesystem.
    // Dans les deux cas on passe l'auth `X-App-Session` pour que les URLs
    // privées `/api/mobile-documents/<id>/content` ne renvoient pas 401.
    if (kIsWeb) {
      var bytes = await MediaCacheService.instance.webCachedFetch(
        widget.url,
        headers: MediaCacheService.authHeaders(),
      );
      // Si le cache renvoie quelque chose qui n'est PAS une image (HTML
      // SPA fallback, 0 byte, JSON d'erreur), on invalide l'entrée stale
      // et on retente un fetch frais. Demande utilisateur 2026-05-04 :
      // les photos importées sur iPad apparaissaient mais ne pouvaient
      // pas être prévisualisées sur Mac à cause d'un cache pourri.
      if (bytes != null && !_looksLikeImageBytes(bytes)) {
        await MediaCacheService.instance.invalidateUrl(widget.url);
        bytes = await MediaCacheService.instance.webCachedFetch(
          widget.url,
          headers: MediaCacheService.authHeaders(),
        );
      }
      if (!mounted) return;
      setState(() {
        _bytes = _looksLikeImageBytes(bytes) ? bytes : null;
        _failed = _bytes == null;
      });
      return;
    }
    final file = await MediaCacheService().fetch(
      widget.url,
      headers: MediaCacheService.authHeaders(),
    );
    if (!mounted) return;
    setState(() {
      _file = file;
      _failed = file == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return widget.fallback;
    if (_file == null && _bytes == null) {
      return Container(
        color: Color(0xFF0E1116),
        alignment: Alignment.center,
        child: const CircularProgressIndicator(color: Colors.white),
      );
    }
    return _ImageAnnotator(
      key: widget.annotatorKey,
      imagePath: _file?.path,
      imageBytes: _bytes,
      rotationQuarterTurns: widget.rotationQuarterTurns,
      onChanged: widget.onChanged,
    );
  }
}

@visibleForTesting
Widget documentViewportForTesting(
  Uint8List bytes,
  VoidCallback onChanged, {
  required bool web,
}) => _ImageAnnotator(
  imageBytes: bytes,
  onChanged: onChanged,
  rotationQuarterTurns: 0,
  webViewportControls: web,
);

class _ImageAnnotator extends StatefulWidget {
  final bool webViewportControls;
  final double? pageAspectRatio;
  final Uint8List? pdfOverlayBytes;

  /// Chemin disque de l'image — mode natif (`dart:io File`).
  final String? imagePath;

  /// Bytes de l'image — mode web (pas de filesystem accessible). Au moins
  /// l'un des deux doit être fourni, sinon le widget rend un placeholder.
  final Uint8List? imageBytes;

  final VoidCallback onChanged;
  final int rotationQuarterTurns;

  /// Swipe horizontal tactile demandé par les PDF multipages.
  /// `1` ouvre la page suivante, `-1` la page précédente.
  final ValueChanged<int>? onPageSwipe;

  /// Si fourni, ces strokes sont utilisés au démarrage au lieu de charger
  /// depuis le fichier `.annotation.json` sur disque. Utile quand un parent
  /// (ex: _PdfAnnotatorWrapper) garde les strokes en mémoire entre deux
  /// changements de page.
  final List<_AnnotStroke>? initialStrokes;

  /// Si false, [saveAnnotation] n'écrit pas sur disque — le parent s'en
  /// charge lui-même via sa propre logique (ex: flush multi-page au Save).
  /// Forcé `false` automatiquement quand `imagePath` est null (web mode).
  final bool autoPersistToDisk;

  const _ImageAnnotator({
    super.key,
    this.webViewportControls = kIsWeb,
    this.imagePath,
    this.imageBytes,
    required this.onChanged,
    required this.rotationQuarterTurns,
    this.onPageSwipe,
    this.initialStrokes,
    this.autoPersistToDisk = true,
    this.pageAspectRatio,
    this.pdfOverlayBytes,
  }) : assert(
         imagePath != null || imageBytes != null,
         '_ImageAnnotator: provide imagePath OR imageBytes',
       );

  @override
  State<_ImageAnnotator> createState() => _ImageAnnotatorState();
}

class _ImageAnnotatorState extends State<_ImageAnnotator>
    with TickerProviderStateMixin {
  // Strokes actuellement affichés.
  List<_AnnotStroke> _strokes = [];
  // Hash des strokes lors du dernier save → permet de détecter des modifs.
  int _savedHash = 0;
  // Clé du RepaintBoundary pour l'export PNG.
  final GlobalKey _boundaryKey = GlobalKey();
  final TransformationController _transformationController =
      TransformationController();
  late final AnimationController _zoomResetController;
  late final AnimationController _rotationController;
  double _rotationStartAngle = 0;
  Animation<Matrix4>? _zoomResetAnimation;
  StreamSubscription<PencilDoubleTapEvent>? _pencilDoubleTapSubscription;
  int? _activeDrawingPointer;
  bool _activeDrawingPointerIsTouch = false;
  final Set<int> _touchPointers = <int>{};
  Offset? _touchStart;
  bool _touchGestureHadMultiplePointers = false;
  List<_AnnotStroke>? _touchDrawingBaseline;
  List<List<_AnnotStroke>>? _touchRedoBaseline;
  double _zoom = 1;
  Size _viewportSize = Size.zero;
  bool _webPanMode = false;
  bool get canChangePage => _zoom <= 1.05 && !_webPanMode;

  void _stepWebZoom(int direction) {
    if (!widget.webViewportControls || _viewportSize.isEmpty) return;
    _zoomResetController.stop();
    final current = _transformationController.value;
    final scale = current.getMaxScaleOnAxis();
    final next =
        ((scale + direction * 0.1) * 1000000).round().clamp(500000, 5000000) /
        1000000;
    final center = _viewportSize.center(Offset.zero);
    final sceneCenter = _transformationController.toScene(center);
    _transformationController.value = Matrix4.identity()
      ..setEntry(0, 0, next)
      ..setEntry(1, 1, next)
      ..setEntry(2, 2, next)
      ..setEntry(0, 3, center.dx - sceneCenter.dx * next)
      ..setEntry(1, 3, center.dy - sceneCenter.dy * next);
    setState(() => _webPanMode = true);
  }

  // Outils courants. Crayon noir simple, comme les notes rapides (quick toolset).
  _AnnotTool _tool = _AnnotTool.pen;
  _AnnotTool _previousTool = _AnnotTool.eraser;
  static const Color _color = Color(0xFF111827); // noir (dark gray)
  final double _strokeWidth = 2.0;

  /// Mode natif uniquement — sur web (`imagePath == null`) on ne persiste
  /// rien sur disque (les annotations vivent en mémoire jusqu'au Save qui
  /// flatten + ré-upload).
  String get _annotationPath => '${widget.imagePath}.annotation.json';

  /// True quand on tourne en mode "bytes only" (web). Dans ce mode :
  ///   • Pas de chargement depuis le disque (`_loadAnnotation` no-op)
  ///   • Pas d'écriture sur le disque (`saveAnnotation` met juste à jour
  ///     `_savedHash` pour faire disparaître le badge "Modifié")
  ///   • Le rendu image utilise `Image.memory(bytes)` au lieu de
  ///     `Image.file`
  bool get _webMode => widget.imagePath == null;

  bool get hasUnsavedChanges => _hashStrokes(_strokes) != _savedHash;

  /// Expose les strokes actuels (copie immutable) pour permettre au parent
  /// d'en conserver un snapshot en mémoire avant de reconstruire le widget.
  List<_AnnotStroke> get currentStrokes => List.unmodifiable(_strokes);

  @override
  void initState() {
    super.initState();
    _zoomResetController =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 260),
        )..addListener(() {
          final animation = _zoomResetAnimation;
          if (animation != null) {
            _transformationController.value = animation.value;
          }
        });
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
    )..addListener(() => setState(() {}));
    _transformationController.addListener(_handleTransformationChanged);
    final seeded = widget.initialStrokes;
    if (seeded != null) {
      // Seed depuis la mémoire (changement de page PDF) — pas de disque.
      _strokes = List.of(seeded);
      _savedHash = _hashStrokes(_strokes);
    } else if (!_webMode) {
      _loadAnnotation();
    }
    // Web mode : pas de chargement depuis disque (impossible dans le
    // navigateur). Les annotations démarrent vides à chaque ouverture.
    _pencilDoubleTapSubscription = PencilInteractionService.instance.onDoubleTap
        .listen((_) {
          if (!mounted) return;
          _swapToPreviousTool();
        });
  }

  @override
  void dispose() {
    _pencilDoubleTapSubscription?.cancel();
    _pencilDoubleTapSubscription = null;
    _zoomResetController.dispose();
    _rotationController.dispose();
    _transformationController
      ..removeListener(_handleTransformationChanged)
      ..dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _ImageAnnotator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rotationQuarterTurns != widget.rotationQuarterTurns) {
      _zoomResetController.stop();
      _transformationController.value = Matrix4.identity();
      final delta =
          widget.rotationQuarterTurns - oldWidget.rotationQuarterTurns;
      _rotationStartAngle = -delta * math.pi / 2;
      _rotationController.forward(from: 0);
    }
  }

  Future<void> _loadAnnotation() async {
    if (_webMode) return; // garde-fou : appelé indirectement, ne fait rien.
    final f = File(_annotationPath);
    if (!await f.exists()) return;
    try {
      await NativeFileProtection.instance.protectPath(f.path);
      final raw = await f.readAsString();
      final list = jsonDecode(raw) as List<dynamic>;
      final loaded = list
          .whereType<Map<String, dynamic>>()
          .map(_AnnotStroke.fromJson)
          .whereType<_AnnotStroke>()
          .toList();
      // Filtre défensif : si un JSON historique contient des coordonnées en
      // pixels absolus (> 1), on ignore ces strokes car on ne peut plus les
      // dénormaliser correctement.
      final valid = loaded.where((s) {
        return s.points.every(
          (p) => p.dx >= 0 && p.dx <= 1 && p.dy >= 0 && p.dy <= 1,
        );
      }).toList();
      if (!mounted) return;
      setState(() {
        _strokes = valid;
        _savedHash = _hashStrokes(_strokes);
      });
    } catch (_) {
      // Fichier corrompu : on ignore, l'utilisateur repart de zéro.
    }
  }

  /// Sauvegarde le JSON des strokes sur disque. Appelé via GlobalKey depuis
  /// _PreviewScreen.
  Future<void> saveAnnotation() async {
    // Mode "piloté par le parent" (ex: PDF multi-pages) → ne touche pas
    // au disque, mais met juste à jour le hash pour indiquer que les
    // modifs courantes sont considérées comme sauvegardées.
    // Idem en mode web (`_webMode`) : pas de filesystem, le re-upload
    // de l'image flattenée se fait via le bouton Save du _PreviewScreen.
    if (!widget.autoPersistToDisk || _webMode) {
      if (!mounted) return;
      setState(() => _savedHash = _hashStrokes(_strokes));
      widget.onChanged();
      return;
    }
    final f = File(_annotationPath);
    if (_strokes.isEmpty) {
      if (await f.exists()) await f.delete();
    } else {
      final json = jsonEncode(_strokes.map((s) => s.toJson()).toList());
      await NativeFileProtection.instance.writeProtectedString(
        _annotationPath,
        json,
      );
    }
    if (!mounted) return;
    setState(() => _savedHash = _hashStrokes(_strokes));
    widget.onChanged();
  }

  /// Export l'image + l'annotation aplatie en PNG (bytes).
  Future<Uint8List?> exportFlatPng({int quarterTurns = 0}) async {
    try {
      final source =
          widget.imageBytes ?? await File(widget.imagePath!).readAsBytes();
      return await exportDocumentImage(
        source: source,
        viewport: _canvasSize,
        paintInk: _AnnotPainter(strokes: List.of(_strokes)).paint,
        quarterTurns: quarterTurns,
      );
    } catch (_) {
      return null;
    }
  }

  /// Export only web ink, not the rendered PDF background. This preserves
  /// vector text and avoids baking native editable ink into a second layer.
  Future<Uint8List?> exportPdfOverlayPng() async {
    if (_canvasSize.isEmpty) return null;
    final ratio = math.min(
      2.5,
      4096 / math.max(_canvasSize.width, _canvasSize.height),
    );
    final width = (_canvasSize.width * ratio).round();
    final height = (_canvasSize.height * ratio).round();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    ui.Codec? codec;
    ui.Image? previous;
    ui.Image? output;
    ui.Picture? picture;
    try {
      if (widget.pdfOverlayBytes != null) {
        codec = await ui.instantiateImageCodec(widget.pdfOverlayBytes!);
        previous = (await codec.getNextFrame()).image;
        canvas.drawImageRect(
          previous,
          Rect.fromLTWH(
            0,
            0,
            previous.width.toDouble(),
            previous.height.toDouble(),
          ),
          Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
          Paint(),
        );
      }
      canvas.scale(ratio);
      _AnnotPainter(strokes: List.of(_strokes)).paint(canvas, _canvasSize);
      picture = recorder.endRecording();
      output = await picture.toImage(width, height);
      final data = await output.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } finally {
      output?.dispose();
      picture?.dispose();
      previous?.dispose();
      codec?.dispose();
    }
  }

  // ------------------------ Dessin ------------------------
  //
  // Points stockés en coordonnées NORMALISÉES (0..1) pour que les annotations
  // s'alignent quel que soit la taille du canvas à la réouverture (le dialog
  // de preview peut avoir des dimensions différentes, ou l'image peut être
  // affichée en BoxFit.contain avec des marges).

  // Taille actuelle du canvas — mise à jour par LayoutBuilder dans build().
  Size _canvasSize = Size.zero;

  Offset _normalize(Offset local) {
    if (_canvasSize.isEmpty) return Offset.zero;
    return Offset(
      (local.dx / _canvasSize.width).clamp(0.0, 1.0),
      (local.dy / _canvasSize.height).clamp(0.0, 1.0),
    );
  }

  /// Rayon effectif de la gomme en coordonnées normalisées (0..1).
  /// La gomme ne peint PAS un trait blanc : elle supprime les traits existants
  /// dont au moins un point tombe sous le pinceau. Ainsi l'image dessous
  /// reste intacte.
  double get _eraserRadius {
    const kEraserPx = 24.0;
    final shortest = math.min(_canvasSize.width, _canvasSize.height);
    if (shortest <= 0) return 0.04;
    return kEraserPx / shortest;
  }

  /// Pile de redo : chaque entrée est un snapshot complet de [_strokes]
  /// au moment où l'utilisateur a fait undo. Refaire (`_redo`) repop
  /// le dernier snapshot. Toute nouvelle action utilisateur (nouveau
  /// stroke, gomme) clear cette pile — comportement attendu d'un
  /// historique linéaire.
  final List<List<_AnnotStroke>> _redoStack = [];

  void _eraseAt(Offset normalizedPoint) {
    final r = _eraserRadius;
    final kept = <_AnnotStroke>[];
    var touched = false;
    for (final stroke in _strokes) {
      final hit = stroke.points.any((p) => (p - normalizedPoint).distance <= r);
      if (hit) {
        touched = true;
      } else {
        kept.add(stroke);
      }
    }
    if (!touched) return;
    setState(() {
      _strokes = kept;
      _redoStack.clear();
    });
    // Notifie le parent (`_PreviewScreen`) que l'annotation a changé →
    // il rebuild, recalcule `_hasAnyUnsaved`, le bouton Save s'active.
    widget.onChanged();
  }

  void _startStroke(Offset pos) {
    final normalized = _normalize(pos);
    if (_tool == _AnnotTool.eraser) {
      _eraseAt(normalized);
      return;
    }
    setState(() {
      _strokes = [
        ..._strokes,
        _AnnotStroke(
          tool: _tool,
          color: _color,
          strokeWidth: _strokeWidth,
          widthFraction: widget.pageAspectRatio != null && _canvasSize.width > 0
              ? _strokeWidth / _canvasSize.width
              : null,
          points: [normalized],
        ),
      ];
      _redoStack.clear();
    });
    widget.onChanged();
  }

  void _appendStroke(Offset pos) {
    final normalized = _normalize(pos);
    if (_tool == _AnnotTool.eraser) {
      _eraseAt(normalized);
      return;
    }
    if (_strokes.isEmpty) return;
    setState(() {
      final last = _strokes.last;
      _strokes = [
        ..._strokes.sublist(0, _strokes.length - 1),
        last.copyWith(points: [...last.points, normalized]),
      ];
    });
    // Pas besoin de notifier ici à chaque move (très bruyant) —
    // `_startStroke` a déjà notifié au début du trait. Le parent voit
    // déjà `_hasUnsavedAnnotation = true`.
  }

  void _undo() {
    if (_strokes.isEmpty) return;
    setState(() {
      _redoStack.add(List.of(_strokes));
      _strokes = _strokes.sublist(0, _strokes.length - 1);
    });
    widget.onChanged();
  }

  void _redo() {
    if (_redoStack.isEmpty) return;
    setState(() {
      _strokes = _redoStack.removeLast();
    });
    widget.onChanged();
  }

  void _clear() {
    if (_strokes.isEmpty) return;
    setState(() {
      _redoStack.add(List.of(_strokes));
      _strokes = [];
    });
    widget.onChanged();
  }

  void _handleTransformationChanged() {
    final nextZoom = _transformationController.value.getMaxScaleOnAxis();
    if ((nextZoom - _zoom).abs() < 0.01 || !mounted) return;
    setState(() => _zoom = nextZoom);
  }

  void _animateZoomToOrigin() {
    _zoomResetController.stop();
    _zoomResetAnimation =
        Matrix4Tween(
          begin: Matrix4.copy(_transformationController.value),
          end: Matrix4.identity(),
        ).animate(
          CurvedAnimation(
            parent: _zoomResetController,
            curve: Curves.easeOutCubic,
          ),
        );
    _zoomResetController.forward(from: 0);
  }

  int get _normalizedRotationQuarterTurns => widget.rotationQuarterTurns % 4;

  bool _isDrawingDevice(PointerEvent event) {
    if (event.kind == ui.PointerDeviceKind.stylus ||
        event.kind == ui.PointerDeviceKind.invertedStylus) {
      return true;
    }
    return event.kind == ui.PointerDeviceKind.mouse &&
        (event.buttons & 0x01) != 0;
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (widget.webViewportControls && _webPanMode) return;
    if (_isDrawingDevice(event)) {
      _activeDrawingPointer = event.pointer;
      _activeDrawingPointerIsTouch = false;
      _startStroke(event.localPosition);
      return;
    }
    if (event.kind != ui.PointerDeviceKind.touch) return;
    if (_touchPointers.isEmpty) {
      _touchStart = event.position;
      _touchGestureHadMultiplePointers = false;
    }
    _touchPointers.add(event.pointer);
    if (_touchPointers.length > 1) {
      _touchGestureHadMultiplePointers = true;
      // Sur une image, le premier doigt peut avoir commencé un trait.
      // L'arrivée d'un second doigt signifie pinch : retire ce trait
      // transitoire avant de laisser InteractiveViewer gérer le zoom.
      if (_activeDrawingPointerIsTouch) {
        _activeDrawingPointer = null;
        _activeDrawingPointerIsTouch = false;
        final baseline = _touchDrawingBaseline;
        final redoBaseline = _touchRedoBaseline;
        if (baseline != null) {
          setState(() {
            _strokes = baseline;
            _redoStack
              ..clear()
              ..addAll(redoBaseline ?? const []);
          });
          widget.onChanged();
        }
        _touchDrawingBaseline = null;
        _touchRedoBaseline = null;
      }
      return;
    }
    if (widget.onPageSwipe == null) {
      _touchDrawingBaseline = List.of(_strokes);
      _touchRedoBaseline = _redoStack.map(List<_AnnotStroke>.of).toList();
      _activeDrawingPointer = event.pointer;
      _activeDrawingPointerIsTouch = true;
      _startStroke(event.localPosition);
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_activeDrawingPointer == event.pointer) {
      _appendStroke(event.localPosition);
    }
  }

  void _handlePointerEnd(PointerEvent event) {
    if (_activeDrawingPointer == event.pointer) {
      _activeDrawingPointer = null;
      final wasTouch = _activeDrawingPointerIsTouch;
      _activeDrawingPointerIsTouch = false;
      if (wasTouch) {
        _touchPointers.remove(event.pointer);
        if (_touchPointers.isEmpty) {
          _touchStart = null;
          _touchGestureHadMultiplePointers = false;
          _touchDrawingBaseline = null;
          _touchRedoBaseline = null;
        }
      }
      return;
    }
    if (event.kind != ui.PointerDeviceKind.touch) return;
    _touchPointers.remove(event.pointer);
    if (_touchPointers.isNotEmpty) return;
    _touchDrawingBaseline = null;
    _touchRedoBaseline = null;

    final start = _touchStart;
    _touchStart = null;
    if (start == null ||
        _touchGestureHadMultiplePointers ||
        _zoom > 1.05 ||
        widget.onPageSwipe == null) {
      _touchGestureHadMultiplePointers = false;
      return;
    }
    _touchGestureHadMultiplePointers = false;
    final delta = event.position - start;
    if (delta.dx.abs() < 72 || delta.dx.abs() <= delta.dy.abs() * 1.5) {
      return;
    }
    widget.onPageSwipe!(delta.dx < 0 ? 1 : -1);
  }

  // ------------------------ Build ------------------------

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        // Image + annotation overlay inside a RepaintBoundary to export flat.
        Positioned.fill(
          child: Container(
            color: Color(0xFF0E1116),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final viewportSize = Size(
                  constraints.maxWidth,
                  constraints.maxHeight,
                );
                _viewportSize = viewportSize;
                final turns = _normalizedRotationQuarterTurns;
                final surfaceSize = widget.pageAspectRatio != null
                    ? pdfInkCanvasSize(
                        viewportSize,
                        widget.pageAspectRatio!,
                        turns,
                      )
                    : turns.isOdd
                    ? Size(viewportSize.height, viewportSize.width)
                    : viewportSize;
                _canvasSize = surfaceSize;
                return InteractiveViewer(
                  transformationController: _transformationController,
                  minScale: 0.5,
                  maxScale: 5,
                  // Le déplacement à un doigt ferait bouger la page pendant
                  // un trait Pencil. Le pinch reste disponible, tandis que le
                  // swipe horizontal change de page.
                  panEnabled: widget.webViewportControls && _webPanMode,
                  boundaryMargin: const EdgeInsets.all(160),
                  trackpadScrollCausesScale: true,
                  scaleFactor: 140,
                  onInteractionStart: (_) => _zoomResetController.stop(),
                  onInteractionEnd: (_) {
                    if (!widget.webViewportControls) _animateZoomToOrigin();
                  },
                  child: SizedBox(
                    width: viewportSize.width,
                    height: viewportSize.height,
                    child: Center(
                      child: Transform.rotate(
                        angle:
                            _rotationStartAngle *
                            (1 -
                                Curves.easeInOutCubic.transform(
                                  _rotationController.value,
                                )),
                        child: RotatedBox(
                          quarterTurns: turns,
                          child: SizedBox(
                            width: surfaceSize.width,
                            height: surfaceSize.height,
                            child: RepaintBoundary(
                              key: _boundaryKey,
                              child: _buildImageWithOverlay(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        // Annotation toolbar (floating, bottom-centered).
        Positioned(
          left: 0,
          right: 0,
          bottom: 16,
          child: Center(child: _buildToolbar()),
        ),
      ],
    );
  }

  Widget _buildImageWithOverlay() {
    // Charge l'image depuis bytes (web) OU disque (natif). Avant ce switch
    // l'annotation web était impossible car `Image.file` (et `dart:io File`)
    // ne fonctionnent pas dans le navigateur — l'utilisateur tombait sur un
    // placeholder vide.
    final Image img = _webMode
        ? Image.memory(widget.imageBytes!, fit: BoxFit.contain)
        : Image.file(File(widget.imagePath!), fit: BoxFit.contain);
    // Les événements bruts permettent de distinguer le Pencil/souris
    // (dessin) des doigts (pinch, déplacement et swipe de page).
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerEnd,
      onPointerCancel: _handlePointerEnd,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(child: img),
          if (widget.pdfOverlayBytes != null)
            Positioned.fill(
              child: Image.memory(widget.pdfOverlayBytes!, fit: BoxFit.fill),
            ),
          Positioned.fill(
            child: CustomPaint(painter: _AnnotPainter(strokes: _strokes)),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar() {
    // Toolbar ronde pilule claire, identique à celle de NotesWidget
    // (toolset quick) : Crayon + Gomme + Annuler + Tout effacer.
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.webViewportControls) ...[
            _ToolButton(
              icon: LucideIcons.zoomOut,
              tooltip: 'Réduire de 10 %',
              onTap: _zoom <= 0.5 ? null : () => _stepWebZoom(-1),
            ),
            _ToolButton(
              icon: LucideIcons.zoomIn,
              tooltip: 'Agrandir de 10 %',
              onTap: _zoom >= 5 ? null : () => _stepWebZoom(1),
            ),
            _ToolButton(
              icon: LucideIcons.hand,
              tooltip: 'Déplacer l’image',
              selected: _webPanMode,
              onTap: () => setState(() => _webPanMode = true),
            ),
          ],
          _ToolButton(
            // `LucideIcons.pencil` (crayon classique) — même icône que
            // les autres notes (NotesWidget, plan_canvas) pour la
            // cohérence visuelle. Avant on utilisait `penTool` (stylo
            // plume) qui détonnait avec le reste de l'app.
            icon: LucideIcons.pencil,
            selected: _tool == _AnnotTool.pen && !_webPanMode,
            tooltip: 'Crayon',
            onTap: () => _setTool(_AnnotTool.pen),
          ),
          const SizedBox(width: 6),
          _ToolButton(
            icon: LucideIcons.eraser,
            selected: _tool == _AnnotTool.eraser && !_webPanMode,
            tooltip: 'Gomme',
            onTap: () => _setTool(_AnnotTool.eraser),
          ),
          const SizedBox(width: 6),
          Container(width: 1, height: 24, color: const Color(0xFFE5E7EB)),
          const SizedBox(width: 6),
          _ToolButton(
            icon: LucideIcons.undo2,
            tooltip: 'Annuler',
            onTap: _strokes.isEmpty ? null : _undo,
          ),
          const SizedBox(width: 6),
          _ToolButton(
            icon: LucideIcons.redo2,
            tooltip: 'Rétablir',
            onTap: _redoStack.isEmpty ? null : _redo,
          ),
          const SizedBox(width: 6),
          _ToolButton(
            icon: LucideIcons.trash2,
            tooltip: 'Tout effacer',
            onTap: _strokes.isEmpty ? null : _clear,
          ),
        ],
      ),
    );
  }

  void _swapToPreviousTool() {
    final target = _previousTool == _tool
        ? (_tool == _AnnotTool.eraser ? _AnnotTool.pen : _AnnotTool.eraser)
        : _previousTool;
    _setTool(target);
  }

  void _setTool(_AnnotTool tool) {
    if (widget.webViewportControls && _webPanMode) {
      setState(() => _webPanMode = false);
    }
    if (tool == _tool) return;
    setState(() {
      _previousTool = _tool;
      _tool = tool;
    });
  }

  static int _hashStrokes(List<_AnnotStroke> strokes) {
    if (strokes.isEmpty) return 0;
    // Strokes are replaced, never mutated. Identity detects equal-point-count
    // edits without scanning every pencil point on every parent rebuild.
    return Object.hashAll(strokes);
  }
}

enum _AnnotTool { pen, eraser }

class _AnnotStroke {
  final double? widthFraction;
  final _AnnotTool tool;
  final Color color;
  final double strokeWidth;
  final List<Offset> points;

  const _AnnotStroke({
    required this.tool,
    required this.color,
    required this.strokeWidth,
    required this.points,
    this.widthFraction,
  });

  _AnnotStroke copyWith({List<Offset>? points}) => _AnnotStroke(
    tool: tool,
    color: color,
    strokeWidth: strokeWidth,
    points: points ?? this.points,
    widthFraction: widthFraction,
  );

  Map<String, dynamic> toJson() => {
    'tool': tool.name,
    'color': color.toARGB32(),
    'strokeWidth': strokeWidth,
    if (widthFraction != null) 'widthFraction': widthFraction,
    'points': points.map((p) => [p.dx, p.dy]).toList(),
  };

  static _AnnotStroke? fromJson(Map<String, dynamic> json) {
    try {
      final toolName = json['tool']?.toString() ?? 'pen';
      final tool = _AnnotTool.values.firstWhere(
        (t) => t.name == toolName,
        orElse: () => _AnnotTool.pen,
      );
      final color = Color((json['color'] as num?)?.toInt() ?? 0xFFE11D48);
      final strokeWidth = (json['strokeWidth'] as num?)?.toDouble() ?? 3.0;
      final pts = (json['points'] as List?) ?? const [];
      final points = pts.whereType<List>().map<Offset>((p) {
        return Offset((p[0] as num).toDouble(), (p[1] as num).toDouble());
      }).toList();
      return _AnnotStroke(
        tool: tool,
        color: color,
        strokeWidth: strokeWidth,
        widthFraction: (json['widthFraction'] as num?)?.toDouble(),
        points: points,
      );
    } catch (_) {
      return null;
    }
  }
}

class _AnnotPainter extends CustomPainter {
  final List<_AnnotStroke> strokes;

  const _AnnotPainter({required this.strokes});

  /// Convertit un point normalisé (0..1) en coordonnées pixel du canvas.
  Offset _toCanvas(Offset p, Size size) =>
      Offset(p.dx * size.width, p.dy * size.height);

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      final width = stroke.widthFraction == null
          ? stroke.strokeWidth
          : stroke.widthFraction! * size.width;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = width
        ..isAntiAlias = true;

      if (stroke.tool == _AnnotTool.eraser) {
        // "Eraser" : en mode overlay persistant, on simule avec des traits
        // blancs plus larges. (Pour un vrai erase, il faudrait un
        // Canvas.saveLayer + BlendMode.clear, complexe en export.)
        paint.color = Colors.white;
      } else {
        paint.color = stroke.color;
      }

      final pts = stroke.points.map((p) => _toCanvas(p, size)).toList();

      if (pts.length < 2) {
        if (pts.isNotEmpty) {
          canvas.drawCircle(
            pts.first,
            width / 2,
            Paint()
              ..color = paint.color
              ..isAntiAlias = true,
          );
        }
        continue;
      }

      final path = Path()..moveTo(pts.first.dx, pts.first.dy);
      for (var i = 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _AnnotPainter old) => old.strokes != strokes;
}

/// Bouton circulaire style "notes rapides" : pilule claire 40×40, fond gris
/// quand inactif, violet soft (_kAccentSoft) quand actif.
class _ToolButton extends StatelessWidget {
  final IconData icon;
  final bool selected;
  final String tooltip;
  final VoidCallback? onTap;

  const _ToolButton({
    required this.icon,
    required this.tooltip,
    this.onTap,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: selected
                  ? const Color(0xFFD8D0DC) // _kAccentSoft
                  : Color(0xFFF2F4F6),
              shape: BoxShape.circle,
            ),
            child: Opacity(
              opacity: disabled ? 0.4 : 1,
              child: Icon(
                icon,
                size: 18,
                color: selected
                    ? const Color(0xFF554265) // _kActiveText
                    : Color(0xFF2B323A),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

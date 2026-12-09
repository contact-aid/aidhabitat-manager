import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../models/types.dart';
import '../../services/dossier_repository.dart';
import '../../services/save_debounce.dart';
import '../../services/url_resolver.dart';
import '../../services/wiki_repository.dart';
import '../../services/wiki_search.dart';
import '../../components/brand_colors.dart';
import '../../components/cached_remote_image.dart';
import '../../components/confirmation_dialog.dart';
import '../../components/dashed_border_painter.dart';
import '../../components/form_widgets.dart';
import '../../components/soft_transitions.dart';
import '../../services/pending_saves.dart';
import '../../services/server_clock.dart';
import '../../services/visit_recommendations_publication.dart';

@visibleForTesting
int recommendationGridColumns(double width, {required bool isWeb}) {
  if (!isWeb) return 3;
  return ((width + 12) / 192).floor().clamp(1, 5);
}

/// Préconisations tab — parité 1:1 avec `PreconisationsForm` React.
///
/// Chaque préconisation est liée à un item wiki (image + titre + tag). Un
/// "wiki picker" s'ouvre pour chaque item vide : grille d'images filtrable
/// par catégorie et recherche texte. L'utilisateur peut aussi personnaliser
/// le titre affiché (`customTitle`) et ajouter une note libre.
class RecommendationsTab extends StatefulWidget {
  final Dossier dossier;
  final DossierRepository repository;
  final WikiRepository? wikiRepository;
  final RecommendationsTabController? controller;
  final int externalRefreshToken;
  final bool immediateReorder;

  const RecommendationsTab({
    super.key,
    required this.dossier,
    required this.repository,
    this.wikiRepository,
    this.controller,
    this.externalRefreshToken = 0,
    this.immediateReorder = kIsWeb,
  });

  @override
  State<RecommendationsTab> createState() => _RecommendationsTabState();
}

/// Bridge used by the report screen before PDF generation.
///
/// Recommendations are debounced while the ergo edits titles/notes. Before
/// "Generer", the parent flushes the pending save so the forced sync sends the
/// same list the user sees on screen.
class RecommendationsTabController {
  Future<void> Function()? _flushPendingSave;

  Future<void> flushPendingSave() async {
    final flush = _flushPendingSave;
    if (flush == null) return;
    await flush();
  }

  void _attach(Future<void> Function() flush) {
    _flushPendingSave = flush;
  }

  void _detach(Future<void> Function() flush) {
    if (_flushPendingSave == flush) {
      _flushPendingSave = null;
    }
  }
}

class _RecommendationsTabState extends State<RecommendationsTab>
    with AutomaticKeepAliveClientMixin {
  static const Color _recommendationCardBackground = Color(0xFFF2ECF5);

  @override
  bool get wantKeepAlive => true;

  List<VisitRecommendationItem> _items = [];
  List<WikiItem> _wikiItems = [];
  bool _loaded = false;
  final bool _saving = false;
  Timer? _saveDebounce;
  bool _hasPendingSave = false;
  int _saveGeneration = 0;
  int _loadGeneration = 0;
  Future<void>? _saveInFlight;
  StreamSubscription<String>? _mergeSubscription;
  late final WikiRepository _wikiRepo =
      widget.wikiRepository ?? WikiRepository();
  String? _activeRecommendationDragId;
  String? _lastRecommendationReorderTargetId;

  /// Polling cross-device 2 s. Demande utilisateur 2026-05-07 :
  /// les préconisations doivent se synchroniser comme les autres
  /// onglets (avant ce fix, c'était PURE LOCAL — la liste sur
  /// l'autre device n'était mise à jour qu'au reload de l'app).
  ///
  /// Le polling est SAFE grâce aux gardes existantes côté
  /// `refreshVisitRecommendationsFromRemote` (cf. `dossier_repository.
  /// dart`) :
  ///  - skip si `existingSyncState == pendingSync` (modifs locales en
  ///    cours pas encore poussées)
  ///  - merge `[...remoteItems, ...localDrafts]` où localDrafts =
  // _refreshTimer supprimé 2026-05-12 (refactor sync à la (re)connexion).

  @override
  void initState() {
    super.initState();
    PendingSaves.register(this, _flushPendingSave);
    widget.controller?._attach(_flushPendingSave);
    // The server may answer a publication with a list merged with another
    // device's edits: reload so the screen never keeps the list it sent.
    _mergeSubscription = VisitRecommendationsMergeTracker.instance.changes
        .where((dossierId) => dossierId == widget.dossier.id)
        .listen((_) => _load());
    _load();
    // Refactor 2026-05-12 : suppression du polling 2 s. Recommandations
    // chargées au mount. Modifs distantes visibles au prochain
    // événement de (re)connexion (foreground/reconnect/login).
  }

  @override
  void didUpdateWidget(covariant RecommendationsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(_flushPendingSave);
      widget.controller?._attach(_flushPendingSave);
    }
    if (oldWidget.dossier.id != widget.dossier.id ||
        oldWidget.externalRefreshToken != widget.externalRefreshToken) {
      _load();
    }
  }

  @override
  void dispose() {
    PendingSaves.unregister(this);
    widget.controller?._detach(_flushPendingSave);
    _mergeSubscription?.cancel();
    _saveDebounce?.cancel();
    // Reuse the serial drain. A direct save here can race with an older
    // in-flight write and leave the older recommendation list in SQLite.
    if (_hasPendingSave) unawaited(_save().catchError((_) {}));
    super.dispose();
  }

  // _pollRefresh + _recommendationListsEqual supprimés 2026-05-12
  // (refactor sync à la (re)connexion). Le pull workspace se charge de
  // rafraîchir les recommandations au foreground return / reconnect /
  // login.

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    // A refresh must read the latest local edit, including text still in
    // the debounce window or an in-flight save.
    await _flushPendingSave();
    if (!mounted || generation != _loadGeneration) return;
    // Lecture locale immédiate. Le parent effectue en parallèle un pull
    // distant protégé ; `externalRefreshToken` relance ensuite cette lecture
    // sans jamais bloquer l'ouverture de l'onglet.
    final localItems = await widget.repository.fetchVisitRecommendations(
      widget.dossier.id,
    );
    // The list read here already contains any merged answer.
    VisitRecommendationsMergeTracker.instance.clear(widget.dossier.id);
    final localWiki = await _wikiRepo.fetchAllItems().catchError((_) {
      return <WikiItem>[];
    });
    final hydratedItems = _hydrateDescriptionsFromWiki(localItems, localWiki);
    final visibleItems = hydratedItems
        .where(_hasSelectedLibraryItem)
        .toList(growable: false);
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _items = visibleItems;
      _wikiItems = localWiki;
      _loaded = true;
    });
    // Hydration is read-only. Historical empty drafts remain preserved in
    // SQLite and are merely hidden from the grid. Removing them is a data
    // migration and must never be disguised as an autosave triggered by
    // opening/rebuilding the tab. A future cleanup, if needed, must be an
    // explicit user action or a separately audited migration.
  }

  bool _hasSelectedLibraryItem(VisitRecommendationItem item) {
    return item.wikiItemId.trim().isNotEmpty ||
        item.wikiTitle.trim().isNotEmpty ||
        item.wikiImageUrl.trim().isNotEmpty;
  }

  List<VisitRecommendationItem> _hydrateDescriptionsFromWiki(
    List<VisitRecommendationItem> items,
    List<WikiItem> wikiItems,
  ) {
    if (items.isEmpty || wikiItems.isEmpty) return items;
    final byId = {
      for (final item in wikiItems)
        if (item.id.trim().isNotEmpty) item.id.trim(): item,
    };
    final byTitle = {
      for (final item in wikiItems)
        if (item.title.trim().isNotEmpty) item.title.trim().toLowerCase(): item,
    };
    return items.map((item) {
      final wiki =
          byId[item.wikiItemId.trim()] ??
          byTitle[item.wikiTitle.trim().toLowerCase()];
      if (wiki == null) return item;
      final descriptions = wiki.descriptionsList;
      final description = descriptions.isNotEmpty
          ? descriptions.first
          : wiki.description.trim();
      if (description.isEmpty || description == item.wikiDescription) {
        return item;
      }
      return item.copyWith(wikiDescription: description);
    }).toList();
  }

  void _scheduleSave() {
    _saveDebounce?.cancel();
    _markPendingSave();
    // Debounce uniformisé sur kSaveDebounceText (400 ms) — élimine les
    // races offline où 2 onglets sauvent en parallèle. Le saut de 100ms
    // → 400ms reste imperceptible parce que ConflictAlgorithm.replace
    // collapse les saves successifs en une seule sync_op.
    _saveDebounce = Timer(kSaveDebounceText, _save);
  }

  void _markPendingSave() {
    _hasPendingSave = true;
    _saveGeneration += 1;
    // A read started before this edit may finish after it has been saved.
    // Checking only _hasPendingSave would still accept that stale list.
    _loadGeneration += 1;
  }

  final Set<String> _removedIds = <String>{};

  Future<void> _save() {
    final inFlight = _saveInFlight;
    if (inFlight != null) return inFlight;
    _saveDebounce?.cancel();
    _saveDebounce = null;
    _saveInFlight = _drainPendingSaves();
    return _saveInFlight!;
  }

  Future<void> _drainPendingSaves() async {
    // Pas de setState(_saving) — voir dossier_screen.dart.
    var failed = false;
    try {
      while (_hasPendingSave) {
        final generation = _saveGeneration;
        final removedIds = Set<String>.of(_removedIds);
        await widget.repository.saveVisitRecommendations(
          widget.dossier.id,
          _items,
          removedIds: removedIds,
        );
        _removedIds.removeAll(removedIds);
        if (_saveGeneration == generation) {
          _hasPendingSave = false;
        }
      }
      // Lecture de confort : un échec ne doit pas faire échouer l'enregistrement.
      await _adoptConfirmedWikiIds().catchError((_) {});
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      _saveInFlight = null;
      if (!failed && _hasPendingSave) {
        unawaited(_save());
      } else if (mounted &&
          VisitRecommendationsMergeTracker.instance.hasPending(
            widget.dossier.id,
          )) {
        // A reload asked after a server merge was cancelled by an edit made
        // meanwhile: without it the screen keeps a list the device no longer
        // has, and what the server added never shows.
        unawaited(_load());
      }
    }
  }

  /// Une fiche créée dans la Bibliothèque porte un identifiant provisoire
  /// (`local_draft_*`) jusqu'à la réponse du serveur. L'enregistrement le
  /// remplace en base par l'identifiant définitif ; on reporte ce changement
  /// sur les cartes affichées, sans toucher au texte en cours de saisie.
  Future<void> _adoptConfirmedWikiIds() async {
    bool isProvisional(VisitRecommendationItem item) =>
        item.wikiItemId.trim().toLowerCase().startsWith('local_draft_');
    if (!_items.any(isProvisional)) return;
    final generation = _saveGeneration;
    final stored = await widget.repository.fetchVisitRecommendations(
      widget.dossier.id,
    );
    if (!mounted || generation != _saveGeneration) return;
    final storedWikiIds = {
      for (final item in stored) item.id: item.wikiItemId.trim(),
    };
    var changed = false;
    final next = _items.map((item) {
      if (!isProvisional(item)) return item;
      final confirmed = storedWikiIds[item.id] ?? '';
      if (confirmed.isEmpty ||
          confirmed == item.wikiItemId.trim() ||
          confirmed.toLowerCase().startsWith('local_draft_')) {
        return item;
      }
      changed = true;
      return item.copyWith(wikiItemId: confirmed);
    }).toList();
    if (!changed) return;
    setState(() => _items = next);
  }

  Future<void> _flushPendingSave() async {
    if (!_hasPendingSave) return;
    await _save();
  }

  // ---------------------------------------------------------------------------
  // Mutations
  // ---------------------------------------------------------------------------

  Future<void> _addItem() async {
    final now = ServerClock.instance.nowIso();
    final id = 'rec_${DateTime.now().millisecondsSinceEpoch}_${_items.length}';
    final draft = VisitRecommendationItem(
      id: id,
      createdAt: now,
      updatedAt: now,
    );
    final selected = await _pickLibraryItemFor(draft);
    if (!mounted || selected == null) return;
    setState(() {
      _items = [..._items, selected];
    });
    _scheduleSave();
  }

  void _updateItem(int index, VisitRecommendationItem updated) {
    if (index < 0 || index >= _items.length) return;
    final nextItem = updated.copyWith(updatedAt: ServerClock.instance.nowIso());
    setState(() {
      final next = List<VisitRecommendationItem>.from(_items);
      next[index] = nextItem;
      _items = next;
    });
    _scheduleSave();
  }

  void _removeItem(int index) {
    if (index < 0 || index >= _items.length) return;
    // Only a deletion made here, by hand, may remove the recommendation on
    // the server: a list that merely lacks it never does.
    _removedIds.add(_items[index].id);
    setState(() {
      _items = List.of(_items)..removeAt(index);
    });
    _scheduleSave();
  }

  Future<void> _confirmRemoveItem(int index) async {
    if (index < 0 || index >= _items.length) return;
    final item = _items[index];
    final title = item.customTitle.trim().isNotEmpty
        ? item.customTitle.trim()
        : item.wikiTitle.trim();
    final confirm = await showAppDestructiveConfirmation(
      context: context,
      title: 'Supprimer cette préconisation ?',
      message: title.isEmpty
          ? 'Cette préconisation sera supprimée définitivement.'
          : 'La préconisation "$title" sera supprimée définitivement.',
      confirmLabel: 'Supprimer',
      icon: Icons.delete_outline,
    );
    if (!mounted || !confirm) return;
    final nextIndex = _items.indexWhere((candidate) => candidate.id == item.id);
    if (nextIndex < 0) return;
    _removeItem(nextIndex);
  }

  void _previewReorderItem(String draggedId, String targetId) {
    if (draggedId == targetId) return;
    if (_activeRecommendationDragId != draggedId) {
      _activeRecommendationDragId = draggedId;
      _lastRecommendationReorderTargetId = null;
    }
    if (_lastRecommendationReorderTargetId == targetId) return;
    final fromIndex = _items.indexWhere((item) => item.id == draggedId);
    final targetIndex = _items.indexWhere((item) => item.id == targetId);
    if (fromIndex < 0 || targetIndex < 0) return;
    final insertionIndex = targetIndex + (fromIndex < targetIndex ? 1 : 0);
    final nextIndex = insertionIndex > fromIndex
        ? insertionIndex - 1
        : insertionIndex;
    if (nextIndex == fromIndex) return;
    setState(() {
      final next = List<VisitRecommendationItem>.from(_items);
      final moved = next.removeAt(fromIndex);
      next.insert(nextIndex.clamp(0, next.length), moved);
      _items = next;
      _lastRecommendationReorderTargetId = targetId;
    });
  }

  void _startReorderPreview(String draggedId) {
    _activeRecommendationDragId = draggedId;
    _lastRecommendationReorderTargetId = null;
  }

  void _commitReorderPreview() {
    _activeRecommendationDragId = null;
    _lastRecommendationReorderTargetId = null;
    _scheduleSave();
  }

  Future<void> _openPicker(int index) async {
    if (index < 0 || index >= _items.length) return;
    final selected = await _pickLibraryItemFor(_items[index]);
    if (selected == null) return;
    _updateItem(index, selected);
  }

  Future<VisitRecommendationItem?> _pickLibraryItemFor(
    VisitRecommendationItem current,
  ) async {
    final picked = await showSoftDialog<WikiItem>(
      context: context,
      builder: (_) => WikiPickerDialog(items: _wikiItems),
    );
    if (picked == null) return null;

    // Si la fiche wiki a plusieurs descriptions, ouvrir une 2e popup
    // pour choisir exactement celle qui s'applique à cette visite. La
    // première est sélectionnée par défaut.
    final descriptions = picked.descriptionsList;
    String prefillNote = '';
    String wikiDescription = picked.description;
    if (descriptions.length <= 1) {
      wikiDescription = descriptions.isEmpty
          ? picked.description
          : descriptions.first;
    } else {
      if (!mounted) return null;
      final selected = await showSoftDialog<String>(
        context: context,
        builder: (_) => _DescriptionsPickerDialog(
          title: picked.title,
          descriptions: descriptions,
        ),
      );
      if (selected == null) return null;
      prefillNote = selected;
      wikiDescription = selected;
    }

    return current.copyWith(
      wikiItemId: picked.id,
      wikiTitle: picked.title,
      wikiImageUrl: picked.pendingImageDataUrl.isNotEmpty
          ? picked.pendingImageDataUrl
          : picked.imageUrl,
      wikiTag: picked.tags.isNotEmpty ? picked.tags.first : picked.category,
      wikiDescription: wikiDescription,
      // Pré-remplit le titre personnalisé avec le titre wiki uniquement
      // si l'utilisateur n'a encore rien tapé (ne pas écraser une
      // saisie manuelle).
      customTitle: current.customTitle.isNotEmpty
          ? current.customTitle
          : picked.title,
      // Pour une description simple, on garde la bibliothèque comme
      // source vivante via wikiDescription. Les choix multi-description
      // restent une note dossier, car ils sont spécifiques à la visite.
      note: current.note.isNotEmpty ? current.note : prefillNote,
      updatedAt: ServerClock.instance.nowIso(),
    );
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin
    if (!_loaded) {
      return const Center(child: CircularProgressIndicator());
    }
    // Layout — depuis 2026-05-04, l'onglet a été allégé : les 2 cadres
    // notes (Projet de l'usager + Résumé des préconisations) ont
    // déménagé dans le nouvel onglet « Résumé » (cf. summary_tab.dart).
    // Cet onglet ne contient plus que la grille de préconisations avec
    // la card d'ajout intégrée en fin de grille. Les tabKeys
    // 'Préconisations-Projet' et
    // 'Préconisations-Résumé' restent intacts et continuent d'alimenter
    // les pages 7 du PDF — ils sont juste affichés ailleurs maintenant.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Zone scrollable : liste des préconisations + bouton d'ajout.
        Expanded(
          // Keep drag previews inside this tab, including while it is offstage.
          child: Overlay.wrap(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_saving)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: SaveStatusIndicator(saving: true),
                      ),
                    ),
                  // La card "Ajouter" reste toujours visible en fin de
                  // grille, même après l'ajout d'une préconisation.
                  _buildRecommendationsGrid(),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Reorder from the image; text fields keep their editing gestures.
  Widget _buildRecommendationsGrid() {
    const double gap = 12.0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        final columns = recommendationGridColumns(available, isWeb: kIsWeb);
        final cardWidth = (available - gap * (columns - 1)) / columns;
        final slots = <Widget>[
          for (int i = 0; i < _items.length; i++)
            SizedBox(
              key: ValueKey('slot-${_items[i].id}'),
              width: cardWidth,
              child: _DraggableRecoSlot(
                key: ValueKey('drag-${_items[i].id}'),
                itemId: _items[i].id,
                cardWidth: cardWidth,
                immediateDrag: widget.immediateReorder,
                onDragStarted: _startReorderPreview,
                onPreviewReorder: _previewReorderItem,
                onCommitReorder: _commitReorderPreview,
                feedback: _RecommendationCard(
                  item: _items[i],
                  index: i,
                  reorderable: false,
                  onChange: (updated) => _updateItem(i, updated),
                  onRemove: () => unawaited(_confirmRemoveItem(i)),
                  onPickWiki: () => _openPicker(i),
                ),
                builder: (dragImage) => _RecommendationCard(
                  key: ValueKey(_items[i].id),
                  item: _items[i],
                  index: i,
                  reorderable: false,
                  imageDragBuilder: dragImage,
                  onChange: (updated) => _updateItem(i, updated),
                  onRemove: () => unawaited(_confirmRemoveItem(i)),
                  onPickWiki: () => _openPicker(i),
                ),
              ),
            ),
          SizedBox(
            width: cardWidth,
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox.square(
                dimension: cardWidth,
                child: _buildAddRecommendationCard(),
              ),
            ),
          ),
        ];
        return Column(
          children: [
            for (int start = 0; start < slots.length; start += columns)
              Padding(
                padding: EdgeInsets.only(bottom: gap),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (
                        int j = start;
                        j < slots.length && j < start + columns;
                        j++
                      ) ...[
                        if (j > start) const SizedBox(width: gap),
                        slots[j],
                      ],
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildAddRecommendationCard() {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: _addItem,
        borderRadius: BorderRadius.circular(16),
        child: Ink(
          decoration: BoxDecoration(
            color: _RecommendationsTabState._recommendationCardBackground,
            borderRadius: BorderRadius.circular(16),
          ),
          child: CustomPaint(
            painter: DashedBorderPainter(
              color: kBrandPurple.withValues(alpha: 0.8),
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
                    child: const Icon(Icons.add, size: 28, color: kBrandPurple),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Ajouter une\npréconisation',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.nunito(
                      fontSize: 16,
                      fontWeight: FontWeight.w400,
                      height: 1.35,
                      letterSpacing: 0,
                      color: kBrandPurple,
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

// =============================================================================
// Recommendation card
// =============================================================================

class _RecommendationCard extends StatelessWidget {
  final Widget Function(Widget)? imageDragBuilder;
  final VisitRecommendationItem item;
  final int index;
  final bool reorderable;
  final ValueChanged<VisitRecommendationItem> onChange;
  final VoidCallback onRemove;
  final VoidCallback onPickWiki;

  const _RecommendationCard({
    super.key,
    this.imageDragBuilder,
    required this.item,
    required this.index,
    required this.reorderable,
    required this.onChange,
    required this.onRemove,
    required this.onPickWiki,
  });

  @override
  Widget build(BuildContext context) {
    final hasWiki = item.wikiItemId.isNotEmpty || item.wikiImageUrl.isNotEmpty;
    // Titre affiché : customTitle si renseigné, sinon le titre de l'item
    // bibliothèque wiki ajouté. Si aucun des deux → titre vide (le TextField
    // "Titre personnalisé" en-dessous reste là pour saisir manuellement).
    final title = item.customTitle.trim().isNotEmpty
        ? item.customTitle.trim()
        : item.wikiTitle.trim();
    final descriptionValue = item.note.trim().isNotEmpty
        ? item.note
        : item.wikiDescription;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _RecommendationsTabState._recommendationCardBackground,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 12,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ----------------------------------------------------------
          // Image en haut, pleine largeur de la carte, sans fond gris
          // de remplissage (l'image elle-même couvre tout). Aspect
          // ratio 1.5 = compact, gain de hauteur vs carrée.
          // 2 boutons flottants violet clair en haut-droite : modifier
          // la fiche wiki (↻) + supprimer (✕).
          // ----------------------------------------------------------
          Stack(
            children: [
              (imageDragBuilder ?? (Widget child) => child)(
                GestureDetector(
                  onTap: onPickWiki,
                  child: AspectRatio(
                    aspectRatio: 1.5,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      // Avant 2026-05-04 : Image.network direct → ne gérait
                      // pas correctement le cache local des médias ni les
                      // URLs `data:`. Symptôme rapporté : « les images
                      // s'affichent dans la bibliothèque mais pas dans la
                      // VAD partie préconisations ». CachedRemoteImage est
                      // le même composant que la bibliothèque (cf.
                      // _WikiItemDialogState image side), garantit la parité
                      // de rendu entre les deux écrans + survit au mode
                      // offline grâce au cache MediaCacheService.
                      child: hasWiki && item.wikiImageUrl.isNotEmpty
                          ? CachedRemoteImage(
                              url: resolveMediaUrl(item.wikiImageUrl),
                              fit: BoxFit.cover,
                              errorWidget: const Center(
                                child: Icon(
                                  Icons.image_outlined,
                                  color: Color(0xFF8A939D),
                                ),
                              ),
                            )
                          : const Center(
                              child: Icon(
                                Icons.add_photo_alternate_outlined,
                                color: kBrandPurple,
                                size: 40,
                              ),
                            ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 6,
                left: 6,
                child: Container(
                  width: 30,
                  height: 30,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: const Color(0xFFF2ECF5),
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '${index + 1}',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w900,
                      color: kBrandPurple,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Material(
                      color: const Color(0xFFF2ECF5),
                      shape: const CircleBorder(),
                      child: InkWell(
                        onTap: onPickWiki,
                        customBorder: const CircleBorder(),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(
                            Icons.cached,
                            size: 20,
                            color: kBrandPurple,
                            semanticLabel: hasWiki
                                ? 'Changer la fiche wiki'
                                : 'Choisir une fiche wiki',
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Material(
                      color: const Color(0xFFFFE4E6),
                      shape: const CircleBorder(),
                      child: InkWell(
                        onTap: onRemove,
                        customBorder: const CircleBorder(),
                        child: const Padding(
                          padding: EdgeInsets.all(8),
                          child: Icon(
                            Icons.close,
                            size: 20,
                            color: Color(0xFFB4232F),
                            semanticLabel: 'Supprimer',
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Titre éditable. Marge réduite avec la description (4 px)
          // pour resserrer le bloc texte (demande utilisateur).
          _InlineRecommendationField(
            value: title,
            hint: 'Titre…',
            isTitle: true,
            onChanged: (v) => onChange(item.copyWith(customTitle: v)),
          ),
          const SizedBox(height: 4),
          // Le champ grandit avec le texte et détermine la hauteur de la ligne.
          _InlineRecommendationField(
            value: descriptionValue,
            hint: 'Description…',
            onChanged: (v) => onChange(item.copyWith(note: v)),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// Wiki picker dialog
// =============================================================================

class WikiPickerDialog extends StatefulWidget {
  final List<WikiItem> items;
  const WikiPickerDialog({super.key, required this.items});

  @override
  State<WikiPickerDialog> createState() => _WikiPickerDialogState();
}

class _WikiPickerDialogState extends State<WikiPickerDialog> {
  String _search = '';
  String? _selectedTag;

  List<WikiItem> get _filtered {
    return widget.items
        .where(
          (item) => _selectedTag == null || item.tags.contains(_selectedTag),
        )
        .where((item) => matchesWikiSearch(item, _search))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filtered;
    final tags = {for (final item in widget.items) ...item.tags}.toList()
      ..sort();
    return Dialog(
      insetPadding: const EdgeInsets.all(24),
      backgroundColor: Colors.white,
      // `shape` explicite + `clipBehavior` antiAlias : le `Material`
      // opaque du header (ligne suivante, elevation 1) peignait un
      // rectangle aux angles vifs qui masquait les coins supérieurs
      // arrondis du Dialog, alors que le bas restait correctement
      // arrondi (rien n'y empiète). Sans le clip, on ne pouvait pas
      // forcer le radius côté Material child. Avec le clip, le Dialog
      // découpe lui-même son contenu au shape — radius uniforme sur
      // les 4 coins (demande utilisateur 2026-05-04).
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 800,
        height: 600,
        child: Column(
          children: [
            // Header + barre de recherche : conteneur opaque pour masquer les
            // images qui scrollent en dessous.
            Material(
              color: Colors.white,
              elevation: 1,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 14, 10, 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Bibliothèque wiki',
                            // Refonte 2026-05-13 : Nunito w700.
                            style: GoogleFonts.nunito(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.25,
                              color: const Color(0xFF2B323A),
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
                    child: TextField(
                      stylusHandwritingEnabled: true,
                      decoration: InputDecoration(
                        hintText: 'Rechercher (titre, description)',
                        prefixIcon: const Icon(Icons.search),
                        filled: true,
                        fillColor: Colors.white,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: Color(0xFFB9C0C7)),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide(color: Color(0xFFB9C0C7)),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(
                            color: kBrandPurple,
                            width: 1.5,
                          ),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                      ),
                      onChanged: (v) => setState(() => _search = v),
                    ),
                  ),
                  SizedBox(
                    height: 52,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                      child: Row(
                        children: [
                          _tagChip('Tous', null),
                          for (final tag in tags) ...[
                            const SizedBox(width: 8),
                            _tagChip(tag, tag),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Grid
            Expanded(
              child: filtered.isEmpty
                  ? const Center(
                      child: Text(
                        'Aucun résultat.',
                        style: TextStyle(color: Color(0xFF8A939D)),
                      ),
                    )
                  : GridView.builder(
                      padding: const EdgeInsets.all(16),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            crossAxisSpacing: 12,
                            mainAxisSpacing: 12,
                            childAspectRatio: 0.85,
                          ),
                      itemCount: filtered.length,
                      itemBuilder: (context, i) => _buildTile(filtered[i]),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tagChip(String label, String? tag) {
    final selected = _selectedTag == tag;
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      selectedColor: kBrandPurple,
      backgroundColor: const Color(0xFFFAF7FB),
      side: BorderSide(
        color: selected ? kBrandPurple : const Color(0xFFE4E7EB),
      ),
      shape: const StadiumBorder(),
      labelStyle: GoogleFonts.nunito(
        color: selected ? Colors.white : const Color(0xFF5C6670),
        fontWeight: FontWeight.w600,
      ),
      onSelected: (_) => setState(() => _selectedTag = selected ? null : tag),
    );
  }

  Widget _buildTile(WikiItem it) {
    return InkWell(
      onTap: () => Navigator.pop(context, it),
      borderRadius: BorderRadius.circular(16),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.06),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Container(
                width: double.infinity,
                color: const Color(0xFFF2F4F6),
                child:
                    (it.imageUrl.isNotEmpty ||
                        it.pendingImageDataUrl.isNotEmpty)
                    ? CachedRemoteImage(
                        url: resolveMediaUrl(it.imageUrl),
                        pendingDataUrl: it.pendingImageDataUrl,
                        fit: BoxFit.cover,
                        errorWidget: const Center(
                          child: Icon(
                            Icons.image_outlined,
                            color: Color(0xFF8A939D),
                          ),
                        ),
                      )
                    : const Center(
                        child: Icon(
                          Icons.image_outlined,
                          color: Color(0xFF8A939D),
                        ),
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Text(
                it.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF2B323A),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// =============================================================================
// Champs de préconisation directement sur le fond de la carte.
// Le survol et le focus signalent l'édition sans réduire la largeur du texte.
// La saisie reste intacte pendant les sauvegardes asynchrones.
// =============================================================================

class _InlineRecommendationField extends StatefulWidget {
  final String value;
  final String hint;
  final bool isTitle;
  final ValueChanged<String> onChanged;

  const _InlineRecommendationField({
    required this.value,
    required this.hint,
    this.isTitle = false,
    required this.onChanged,
  });

  @override
  State<_InlineRecommendationField> createState() =>
      _InlineRecommendationFieldState();
}

class _InlineRecommendationFieldState
    extends State<_InlineRecommendationField> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.value);
    _focusNode = FocusNode()..addListener(_handleFocusChange);
  }

  void _handleFocusChange() => setState(() {});

  @override
  void didUpdateWidget(covariant _InlineRecommendationField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_focusNode.hasFocus) return;
    if (oldWidget.value != widget.value && _controller.text != widget.value) {
      _controller.text = widget.value;
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_handleFocusChange)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = _hovered || _focusNode.hasFocus;
    final style = TextStyle(
      fontSize: widget.isTitle ? 16 : 14,
      fontWeight: widget.isTitle ? FontWeight.w700 : FontWeight.w400,
      color: widget.isTitle ? Colors.black : const Color(0xFF5C6670),
      height: 1.4,
    );
    return MouseRegion(
      cursor: SystemMouseCursors.text,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Semantics(
        label: widget.isTitle ? 'Modifier le titre' : 'Modifier la description',
        child: TextField(
          controller: _controller,
          focusNode: _focusNode,
          maxLines: widget.isTitle ? 2 : null,
          minLines: widget.isTitle ? 1 : 2,
          keyboardType: TextInputType.multiline,
          stylusHandwritingEnabled: true,
          style: style,
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: active && !widget.isTitle
                ? Colors.white.withValues(alpha: 0.55)
                : Colors.transparent,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 2,
              vertical: 6,
            ),
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: const UnderlineInputBorder(
              borderSide: BorderSide(color: Colors.white, width: 2),
            ),
            hintText: widget.hint,
            hintStyle: style.copyWith(color: const Color(0xFF8A939D)),
          ),
          onChanged: widget.onChanged,
        ),
      ),
    );
  }
}

// =============================================================================
// Draggable wrapper around a recommendation card.
// =============================================================================

/// The whole card accepts drops; the image starts the drag.
class _DraggableRecoSlot extends StatefulWidget {
  const _DraggableRecoSlot({
    super.key,
    required this.itemId,
    required this.cardWidth,
    required this.immediateDrag,
    required this.onDragStarted,
    required this.onPreviewReorder,
    required this.onCommitReorder,
    required this.feedback,
    required this.builder,
  });

  final String itemId;
  final double cardWidth;
  final bool immediateDrag;
  final void Function(String draggedId) onDragStarted;
  final void Function(String draggedId, String targetId) onPreviewReorder;
  final VoidCallback onCommitReorder;
  final Widget feedback;
  final Widget Function(Widget Function(Widget)) builder;

  @override
  State<_DraggableRecoSlot> createState() => _DraggableRecoSlotState();
}

class _DraggableRecoSlotState extends State<_DraggableRecoSlot> {
  @override
  Widget build(BuildContext context) {
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) {
        // On accepte tout sauf un drop sur soi-même.
        return details.data != widget.itemId;
      },
      onMove: (details) {
        widget.onPreviewReorder(details.data, widget.itemId);
      },
      onAcceptWithDetails: (details) {
        widget.onPreviewReorder(details.data, widget.itemId);
      },
      builder: (context, candidates, rejected) {
        return widget.builder(
          (image) => MouseRegion(
            cursor: SystemMouseCursors.grab,
            child: Tooltip(
              message: widget.immediateDrag
                  ? 'Glisser pour réordonner'
                  : 'Maintenir et glisser pour réordonner',
              child: _buildDragHandle(image),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDragHandle(Widget image) {
    final feedback = Material(
      color: Colors.transparent,
      elevation: 0,
      shadowColor: Colors.transparent,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: Container(
        width: widget.cardWidth,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.22),
              blurRadius: 28,
              offset: const Offset(0, 14),
            ),
          ],
        ),
        child: widget.feedback,
      ),
    );
    // Sur ordinateur, un simple déplacement de souris suffit. Sur iPad,
    // l'appui long évite de déclencher un drag pendant le défilement tactile.
    if (widget.immediateDrag) {
      return Draggable<String>(
        data: widget.itemId,
        hitTestBehavior: HitTestBehavior.opaque,
        maxSimultaneousDrags: 1,
        onDragStarted: () => widget.onDragStarted(widget.itemId),
        onDragEnd: (_) => widget.onCommitReorder(),
        feedback: feedback,
        childWhenDragging: image,
        child: image,
      );
    }
    return LongPressDraggable<String>(
      data: widget.itemId,
      hitTestBehavior: HitTestBehavior.opaque,
      maxSimultaneousDrags: 1,
      onDragStarted: () => widget.onDragStarted(widget.itemId),
      onDragEnd: (_) => widget.onCommitReorder(),
      feedback: feedback,
      childWhenDragging: image,
      child: image,
    );
  }
}

// =============================================================================
// Descriptions picker dialog — apparaît APRÈS le wiki picker quand la
// fiche choisie contient plusieurs descriptions (cf.
// WikiItem.descriptionsList). L'ergo en choisit une seule pour
// pré-remplir la note de la préconisation. La première est sélectionnée
// par défaut, puis chaque nouveau choix remplace le précédent.
// =============================================================================

class _DescriptionsPickerDialog extends StatefulWidget {
  final String title;
  final List<String> descriptions;
  const _DescriptionsPickerDialog({
    required this.title,
    required this.descriptions,
  });

  @override
  State<_DescriptionsPickerDialog> createState() =>
      _DescriptionsPickerDialogState();
}

class _DescriptionsPickerDialogState extends State<_DescriptionsPickerDialog> {
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    _selectedIndex = widget.descriptions.isEmpty ? -1 : 0;
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.white,
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 600),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      'Choisir les descriptions',
                      // Refonte 2026-05-13 : Nunito w700.
                      style: GoogleFonts.nunito(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.25,
                        color: const Color(0xFF0E1116),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                widget.title,
                style: const TextStyle(fontSize: 14, color: Color(0xFF5C6670)),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: widget.descriptions.length,
                  separatorBuilder: (context, index) =>
                      const SizedBox(height: 8),
                  itemBuilder: (context, i) {
                    final selected = _selectedIndex == i;
                    return InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        setState(() => _selectedIndex = i);
                      },
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: selected
                              ? const Color(0xFFF5F0FA)
                              : Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: selected ? kBrandPurple : Color(0xFFB9C0C7),
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 20,
                              height: 20,
                              margin: const EdgeInsets.only(top: 1),
                              decoration: BoxDecoration(
                                color: selected ? kBrandPurple : Colors.white,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected
                                      ? kBrandPurple
                                      : Color(0xFF8A939D),
                                  width: 1.5,
                                ),
                              ),
                              child: selected
                                  ? const Icon(
                                      Icons.circle,
                                      size: 8,
                                      color: Colors.white,
                                    )
                                  : null,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                widget.descriptions[i],
                                style: const TextStyle(
                                  fontSize: 14,
                                  color: Color(0xFF2B323A),
                                  height: 1.4,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Annuler'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: kBrandPurple,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: () {
                      if (_selectedIndex < 0 ||
                          _selectedIndex >= widget.descriptions.length) {
                        Navigator.pop(context);
                        return;
                      }
                      Navigator.pop(
                        context,
                        widget.descriptions[_selectedIndex],
                      );
                    },
                    child: const Text('Valider'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

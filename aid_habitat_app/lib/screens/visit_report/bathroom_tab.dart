import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import '../../models/types.dart';
import '../../models/housing_rooms.dart';
import 'sanitary_room_links.dart';
import '../../services/dossier_repository.dart';
import '../../services/save_debounce.dart';
import '../../components/brand_colors.dart';
import '../../components/cta_text_style.dart';
import '../../components/form_widgets.dart';
import '../../components/soft_transitions.dart';
import '../../services/pending_saves.dart';

/// Ordered level catalog — must match accessibility_tab `_kLevelConfigs`.
/// Used to read which levels have the given "target" room (Salle de bain /
/// WC) selected in the housing record, so the SDB and WC tabs can auto-
/// derive their instances from Intérieur instead of letting the user add
/// them manually.
const List<SanitaryLevel> _kSanitaryLevels = [
  SanitaryLevel(
    field: 'basement',
    roomsField: 'basement_rooms_json',
    label: 'Sous-sol',
  ),
  SanitaryLevel(field: 'rdc', roomsField: 'rdc_rooms_json', label: 'RDC'),
  SanitaryLevel(
    field: 'floor',
    roomsField: 'floor_rooms_json',
    label: '1er étage',
  ),
  SanitaryLevel(
    field: 'second_floor',
    roomsField: 'second_floor_rooms_json',
    label: '2e étage',
  ),
  SanitaryLevel(
    field: 'third_floor',
    roomsField: 'third_floor_rooms_json',
    label: '3e étage',
  ),
];

class SanitaryLevel {
  final String field;
  final String roomsField;
  final String label;
  const SanitaryLevel({
    required this.field,
    required this.roomsField,
    required this.label,
  });
}

class SanitaryLevelIcon extends StatelessWidget {
  const SanitaryLevelIcon({
    super.key,
    required this.activeIndexFromBottom,
    required this.layerCount,
    this.size = 22,
    this.activeColor = const Color(0xFF0E1116),
    this.inactiveColor = const Color(0xFFD8D0DC),
  });

  final int activeIndexFromBottom;
  final int layerCount;
  final double size;
  final Color activeColor;
  final Color inactiveColor;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _SanitaryLevelIconPainter(
          activeIndexFromBottom: activeIndexFromBottom,
          layerCount: layerCount,
          activeColor: activeColor,
          inactiveColor: inactiveColor,
        ),
      ),
    );
  }
}

int sanitaryLevelIconIndexFromLabel(String label) {
  final normalized = label.toLowerCase().trim();
  if (normalized.contains('sous-sol')) return 0;
  if (normalized == 'rdc') return 1;
  if (normalized.contains('1er') || normalized.contains('1e ')) return 2;
  if (normalized.contains('2e')) return 3;
  if (normalized.contains('3e')) return 4;
  return 1;
}

int sanitaryLevelIconLayerCount(int activeIndexFromBottom) {
  final index = activeIndexFromBottom.clamp(0, 4);
  return index < 3 ? 3 : index + 1;
}

class _SanitaryLevelIconPainter extends CustomPainter {
  const _SanitaryLevelIconPainter({
    required this.activeIndexFromBottom,
    required this.layerCount,
    required this.activeColor,
    required this.inactiveColor,
  });

  final int activeIndexFromBottom;
  final int layerCount;
  final Color activeColor;
  final Color inactiveColor;

  @override
  void paint(Canvas canvas, Size size) {
    final count = layerCount.clamp(3, 5);
    final activeIndex = activeIndexFromBottom.clamp(0, count - 1);
    final top = size.height * (count == 1 ? 0.5 : 0.24);
    final bottom = size.height * (count == 1 ? 0.5 : 0.76);
    final spacing = count == 1 ? 0.0 : (bottom - top) / (count - 1);
    final centerX = size.width / 2;
    final baseWidth = size.width * 0.62;
    final angleHeight = size.height * 0.18;

    for (var bottomIndex = 0; bottomIndex < count; bottomIndex++) {
      final isActive = bottomIndex == activeIndex;
      final y = bottom - bottomIndex * spacing;
      final paint = Paint()
        ..isAntiAlias = true
        ..color = isActive ? activeColor : inactiveColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = isActive ? 2.4 : 2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      final width = isActive ? baseWidth + size.width * 0.12 : baseWidth;
      final path = Path()
        ..moveTo(centerX - width / 2, y - angleHeight / 2)
        ..lineTo(centerX, y + angleHeight / 2)
        ..lineTo(centerX + width / 2, y - angleHeight / 2);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _SanitaryLevelIconPainter oldDelegate) {
    return oldDelegate.activeIndexFromBottom != activeIndexFromBottom ||
        oldDelegate.layerCount != layerCount ||
        oldDelegate.activeColor != activeColor ||
        oldDelegate.inactiveColor != inactiveColor;
  }
}

/// Returns the subset of [_kSanitaryLevels] where [targetRoom] is present in
/// the level's `<prefix>_rooms_json`.
List<SanitaryLevel> buildSanitaryLevelSelections(
  Map<String, dynamic>? housingRow,
  String targetRoom,
) {
  if (housingRow == null) return const [];
  final result = <SanitaryLevel>[];
  for (final lvl in _kSanitaryLevels) {
    final raw = housingRow[lvl.roomsField] as String? ?? '[]';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List &&
          decoded.any(
            (r) =>
                (r is Map ? r['label'] : r).toString().toLowerCase() ==
                targetRoom.toLowerCase(),
          )) {
        result.add(lvl);
      }
    } catch (_) {
      // Ignore invalid JSON.
    }
  }
  return result;
}

/// Salle de bain tab — parité 1:1 avec `SalleDeBainForm` React.
///
/// UI :
/// - Pills de niveau (salle de bain 1, 2, …) + bouton "+" pour en ajouter
/// - QuickNav 2 tabs : Équipements / Porte
/// - Équipements : toggles Douche/Baignoire, puis 2 cartes :
///   * Zone douche/baignoire (items filtrés selon les zones actives)
///   * Équipements complémentaires (toujours affichés)
///   + bouton "Sol glissant" (amber)
/// - Porte : Largeur (Suffisante/À revoir) + Dimension (cm) + Sens d'ouverture.
class BathroomTab extends StatefulWidget {
  final Dossier dossier;
  final DossierRepository repository;
  final BathroomTabController? controller;
  final VoidCallback? onAddRoomRequested;

  /// Incremented by the parent each time the housing (Accessibilité >
  /// Intérieur) changes, so the tab can re-derive its instances from the
  /// latest room selections.
  final int housingRefreshToken;

  const BathroomTab({
    super.key,
    required this.dossier,
    required this.repository,
    this.controller,
    this.onAddRoomRequested,
    this.housingRefreshToken = 0,
  });

  @override
  State<BathroomTab> createState() => _BathroomTabState();
}

class BathroomTabController {
  Future<void> Function()? _flushPendingSave;
  void Function(String levelField)? _selectLevelField;
  String? _pendingLevelField;

  Future<void> flushPendingSave() async {
    final flush = _flushPendingSave;
    if (flush == null) return;
    await flush();
  }

  void selectLevelField(String levelField) {
    final select = _selectLevelField;
    if (select == null) {
      _pendingLevelField = levelField;
      return;
    }
    select(levelField);
  }

  void _attach(
    Future<void> Function() flush,
    void Function(String levelField) selectLevelField,
  ) {
    _flushPendingSave = flush;
    _selectLevelField = selectLevelField;
    final pending = _pendingLevelField;
    if (pending != null) {
      _pendingLevelField = null;
      selectLevelField(pending);
    }
  }

  void _detach(Future<void> Function() flush) {
    if (_flushPendingSave == flush) {
      _flushPendingSave = null;
      _selectLevelField = null;
    }
  }
}

// =============================================================================
// Equipment catalog (parity with React BATHROOM_MEASURED_EQUIPMENT)
// =============================================================================

enum _EquipRequires { always, bath, shower }

class _EquipDef {
  final String enabledField;
  final String label;
  final _EquipRequires requires;
  const _EquipDef(this.enabledField, this.label, this.requires);
}

const List<_EquipDef> _kEquipment = [
  _EquipDef('sdbBaignoire', 'Baignoire', _EquipRequires.bath),
  _EquipDef('sdbBacDouche', 'Bac à douche', _EquipRequires.shower),
  _EquipDef('sdbParoiDouche', 'Paroi de douche', _EquipRequires.always),
  _EquipDef('sdbVasqueSuspendue', 'Vasque suspendue', _EquipRequires.always),
  _EquipDef('sdbVasqueColonne', 'Vasque sur colonne', _EquipRequires.always),
  _EquipDef('sdbMeubleVasque', 'Meuble vasque', _EquipRequires.always),
  _EquipDef('sdbBidet', 'Bidet', _EquipRequires.always),
  _EquipDef('sdbMachineALaver', 'Machine à laver', _EquipRequires.always),
];

class _BathroomTabState extends State<BathroomTab>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  DiagnosticSanitaire? _diagnostic;
  bool _loaded = false;
  Timer? _saveTimer;
  Future<void>? _saveFuture;
  int _loadGeneration = 0;
  int _editGeneration = 0;
  bool _roomIdentityError = false;
  List<BathroomInstance> _displayInstances = [];
  Map<String, String> _roomLinks = {};
  int _activeLevelIndex = 0;
  String? _pendingLevelField;
  // (Anciens Sets d'édition/repli retirés : les toggles et listes
  // d'équipements restent maintenant toujours visibles.)

  // _refreshTimer supprimé 2026-05-12 (refactor sync à la (re)connexion).

  @override
  void initState() {
    super.initState();
    PendingSaves.register(this, _flushPendingSave);
    widget.controller?._attach(_flushPendingSave, _selectLevelField);
    _load();
    // Refactor 2026-05-12 : suppression du polling 2 s. Sanitaires
    // charge au mount + à chaque changement d'onglet. Modifs distantes
    // visibles au prochain événement de (re)connexion.
  }

  @override
  void dispose() {
    PendingSaves.unregister(this);
    widget.controller?._detach(_flushPendingSave);
    final hadPendingSave = _saveTimer?.isActive ?? false;
    _saveTimer?.cancel();
    if (hadPendingSave) unawaited(_save());
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant BathroomTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(_flushPendingSave);
      widget.controller?._attach(_flushPendingSave, _selectLevelField);
    }
    if (oldWidget.dossier.id != widget.dossier.id ||
        oldWidget.housingRefreshToken != widget.housingRefreshToken) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    // Phase 1 — rendu immédiat à partir des données locales (SQLite).
    // La partie réseau (NocoDB) tournera en arrière-plan dans la
    // phase 2 ci-dessous. Permet d'afficher les pills de niveaux et
    // d'éditer les équipements sans attendre l'aller-retour serveur,
    // surtout sur la PWA iPad via Vercel où la latence est visible.
    await _hydrateFromLocal(generation);
    if (!mounted || generation != _loadGeneration) return;
    // Phase 2 — refresh depuis le serveur en arrière-plan. Si des
    // données plus récentes arrivent, on rehydrate silencieusement.
    try {
      await widget.repository.refreshDiagnosticSanitaireFromRemote(
        widget.dossier.id,
      );
    } catch (_) {
      return; // offline : le cache local suffit
    }
    if (!mounted) return;
    await _hydrateFromLocal(generation);
  }

  Future<void> _hydrateFromLocal(int generation) async {
    if ((_saveTimer?.isActive ?? false) || _saveFuture != null) return;
    final editGeneration = _editGeneration;
    final activeId = _active?.id;
    final result = await widget.repository.fetchDiagnosticSanitaire(
      widget.dossier.id,
    );
    final housingRow = await widget.repository.fetchHousingRaw(
      widget.dossier.id,
    );
    if (!mounted ||
        generation != _loadGeneration ||
        editGeneration != _editGeneration) {
      return;
    }
    final previous = result?.sdbInstances ?? const <BathroomInstance>[];
    final rooms = <String, List<HousingRoom>>{};
    _roomIdentityError = false;
    try {
      rooms.addAll(sanitaryHousingRooms(housingRow));
    } catch (_) {
      _roomIdentityError = true;
    }
    final links = sanitaryRoomLinks(
      roomsByLevel: rooms,
      target: 'Salle de bain',
      diagnostics: previous.map((instance) => instance.toJson()),
    );
    // Saved records remain intact, including records absent from the housing list.
    final nextInstances = List<BathroomInstance>.from(previous);
    final used = links.values.toSet();
    final ambiguousLevels = previous
        .where((room) => !links.containsKey(room.id))
        .map((room) => canonicalSanitaryLevel(room.levelField))
        .toSet();
    _roomIdentityError = _roomIdentityError || ambiguousLevels.isNotEmpty;
    final ids = previous.map((instance) => instance.id).toSet();
    for (final entry in rooms.entries) {
      if (ambiguousLevels.contains(canonicalSanitaryLevel(entry.key))) continue;
      for (final room in entry.value) {
        if (room.label.toLowerCase() != 'Salle de bain'.toLowerCase() ||
            used.contains(room.id)) {
          continue;
        }
        var id = 'sdb_room_${room.id}';
        while (ids.contains(id)) {
          id = '${id}_new';
        }
        ids.add(id);
        links[id] = room.id;
        // An unsaved form slot is materialized only by a deliberate field edit.
        nextInstances.add(
          BathroomInstance(
            id: id,
            housingRoomId: room.id,
            levelField: entry.key,
            levelLabel: sanitaryLevelLabel(entry.key),
          ),
        );
      }
    }
    _roomLinks = links;
    _displayInstances = nextInstances;

    final pendingLevelField = _pendingLevelField;
    var nextActiveLevelIndex = activeId == null
        ? _activeLevelIndex
        : nextInstances.indexWhere((instance) => instance.id == activeId);
    if (nextActiveLevelIndex < 0) nextActiveLevelIndex = 0;
    if (pendingLevelField != null) {
      final idx = nextInstances.indexWhere(
        (instance) => instance.levelField == pendingLevelField,
      );
      if (idx >= 0) {
        nextActiveLevelIndex = idx;
        _pendingLevelField = null;
      }
    }

    setState(() {
      _diagnostic = DiagnosticSanitaire(
        dossierId: widget.dossier.id,
        sdbInstances: previous,
        wcInstances: result?.wcInstances ?? const [],
      );
      // Keep activeLevelIndex in range.
      _activeLevelIndex = nextActiveLevelIndex;
      if (_activeLevelIndex >= nextInstances.length) {
        _activeLevelIndex = 0;
      }
      _loaded = true;
    });
  }

  /// Called when the parent pushes a refreshed dossier (e.g. after the user
  /// toggled a bathroom in Accessibilité > Intérieur). Re-derives instances.
  List<BathroomInstance> get _instances => _displayInstances;

  BathroomInstance? get _active {
    if (_instances.isEmpty) return null;
    final idx = _activeLevelIndex.clamp(0, _instances.length - 1).toInt();
    return _instances[idx];
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(kSaveDebouncePills, _save);
  }

  Future<void> _save() async {
    final inFlight = _saveFuture;
    if (inFlight != null) await inFlight;
    final diagnostic = _diagnostic;
    if (diagnostic == null) return;
    // Pas de setState(_saving) — voir dossier_screen.dart.
    final saveFuture = _saveMergedDiagnostic(diagnostic);
    _saveFuture = saveFuture;
    try {
      await saveFuture;
    } finally {
      if (_saveFuture == saveFuture) {
        _saveFuture = null;
      }
    }
  }

  Future<void> _saveMergedDiagnostic(DiagnosticSanitaire diagnostic) async {
    final current = await widget.repository.fetchDiagnosticSanitaire(
      widget.dossier.id,
    );
    await widget.repository.upsertDiagnosticSanitaire(
      widget.dossier.id,
      DiagnosticSanitaire(
        dossierId: widget.dossier.id,
        sdbInstances: diagnostic.sdbInstances,
        wcInstances: current?.wcInstances ?? diagnostic.wcInstances,
      ),
    );
  }

  Future<void> _flushPendingSave() async {
    final hadPendingSave = _saveTimer?.isActive ?? false;
    _saveTimer?.cancel();
    final inFlight = _saveFuture;
    if (inFlight != null) await inFlight;
    if (hadPendingSave) await _save();
  }

  void _selectLevelField(String levelField) {
    final idx = _instances.indexWhere((i) => i.levelField == levelField);
    if (idx < 0) {
      _pendingLevelField = levelField;
      return;
    }
    if (_activeLevelIndex == idx) return;
    if (!mounted) {
      _activeLevelIndex = idx;
      return;
    }
    setState(() {
      _activeLevelIndex = idx;
    });
  }

  void _updateActive(BathroomInstance updated) {
    final idx = _instances.indexWhere((instance) => instance.id == updated.id);
    if (idx < 0) return;
    updated = BathroomInstance.fromJson({
      ...updated.toJson(),
      'housingRoomId': _roomLinks[updated.id] ?? updated.housingRoomId,
    });
    _editGeneration++;
    _displayInstances = List<BathroomInstance>.from(_instances)
      ..[idx] = updated;
    final next = List<BathroomInstance>.from(_diagnostic?.sdbInstances ?? []);
    final storedIndex = next.indexWhere(
      (instance) => instance.id == updated.id,
    );
    if (storedIndex < 0) {
      next.add(updated);
    } else {
      next[storedIndex] = updated;
    }
    setState(() {
      _diagnostic = DiagnosticSanitaire(
        dossierId: widget.dossier.id,
        sdbInstances: next,
        wcInstances: _diagnostic?.wcInstances ?? [],
      );
    });
    _scheduleSave();
  }

  // Note: instances are auto-derived from Accessibilité > Intérieur >
  // Niveaux & pièces (see `_load`). Manual +/- add/remove was removed to
  // enforce the single source of truth.

  // ---------------------------------------------------------------------------
  // Mutations on the active instance
  // ---------------------------------------------------------------------------

  void _toggleShower() {
    final a = _active;
    if (a == null) return;
    final next = !a.sdbBacDouche;
    _updateActive(
      _copy(
        a,
        sdbBacDouche: next,
        sdbBacDoucheHauteur: next ? a.sdbBacDoucheHauteur : null,
        sdbParoiDouche: next ? a.sdbParoiDouche : false,
        sdbParoiDoucheHauteur: next ? a.sdbParoiDoucheHauteur : null,
      ),
    );
  }

  void _toggleBath() {
    final a = _active;
    if (a == null) return;
    final next = !a.sdbBaignoire;
    _updateActive(
      _copy(
        a,
        sdbBaignoire: next,
        sdbBaignoireHauteur: next ? a.sdbBaignoireHauteur : null,
      ),
    );
  }

  /// Applies a multi-select delta for the complementary-equipment dropdown:
  /// enables every field whose label is in [nextLabels] and disables the
  /// rest (clearing any stored height, since height isn't asked for the
  /// complementary items).
  void _applyCommonSelection(List<_EquipDef> items, Set<String> nextLabels) {
    final start = _active;
    if (start == null) return;
    var a = start;
    for (final def in items) {
      final shouldBeOn = nextLabels.contains(def.label);
      final isOn = _getEquipmentEnabled(a, def.enabledField);
      if (shouldBeOn == isOn) continue;
      a = _setEquipmentOnInstance(
        a,
        def.enabledField,
        enabled: shouldBeOn,
        clearHeight: !shouldBeOn,
      );
    }
    _updateActive(a);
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildLevelPills(),
        if (_roomIdentityError)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text(
              'Certaines pièces anciennes sont à vérifier. Leurs données sont conservées sans association automatique.',
            ),
          ),
        Expanded(
          child: HorizontalSlideSwitcher(
            index: _instances.isEmpty ? -1 : _activeLevelIndex,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_instances.isEmpty)
                    _buildEmptyState()
                  else ...[
                    _buildEquipment(),
                    const SizedBox(height: 14),
                    _buildDoor(),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyState() {
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Center(
        child: SizedBox(
          width: 260,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => widget.onAddRoomRequested?.call(),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFF2ECF5),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: const Color(0xFFD8D0DC), width: 1.5),
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.add, size: 16, color: Color(0xFF554265)),
                  SizedBox(width: 8),
                  Text(
                    'Ajouter une salle de bain',
                    style: TextStyle(
                      color: Color(0xFF554265),
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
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

  Widget _buildLevelPills() {
    final labels = _instances.isEmpty
        ? const ['Salle de bain']
        : [
            for (var i = 0; i < _instances.length; i++)
              _instances
                          .where(
                            (room) =>
                                room.levelField == _instances[i].levelField,
                          )
                          .length >
                      1
                  ? '${_instances[i].levelLabel} · Salle de bain ${i + 1}'
                  : _instances[i].levelLabel,
          ];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 8),
      color: const Color(0xFFF2ECF5),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: _buildLevelNavItem(
                label: labels[i],
                index: i,
                total: labels.length,
                active: _instances.isEmpty || _activeLevelIndex == i,
                onTap: _instances.isEmpty
                    ? () {}
                    : () => setState(() => _activeLevelIndex = i),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLevelNavItem({
    required String label,
    required int index,
    required int total,
    required bool active,
    required VoidCallback onTap,
  }) {
    final labelColor = active
        ? const Color(0xFF0E1116)
        : const Color(0xFF8A939D);
    final iconIndex = sanitaryLevelIconIndexFromLabel(label);
    return SoftTapScale(
      onTap: onTap,
      child: Container(
        color: Colors.transparent,
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SanitaryLevelIcon(
              activeIndexFromBottom: iconIndex,
              layerCount: sanitaryLevelIconLayerCount(iconIndex),
              activeColor: labelColor,
              inactiveColor: active
                  ? const Color(0xFFD8D0DC)
                  : const Color(0xFFE4E7EB),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: labelColor,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              height: 1.5,
              width: 28,
              decoration: BoxDecoration(
                color: active ? kBrandPurple : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Equipment sub-section
  // ---------------------------------------------------------------------------

  Widget _buildEquipment() {
    final a = _active!;
    final hasShower = a.sdbBacDouche;
    final hasBath = a.sdbBaignoire;
    final commonItems = _kEquipment
        .where((e) => e.requires == _EquipRequires.always)
        .toList();
    final selectedCommon = <String>{
      for (final it in commonItems)
        if (_getEquipmentEnabled(a, it.enabledField)) it.label,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Titre "Équipements Salle de Bain — …" retiré.
        // Wet zone toggles
        Row(
          children: [
            Expanded(
              child: _WetZoneButton(
                label: 'Douche',
                active: hasShower,
                onTap: _toggleShower,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _WetZoneButton(
                label: 'Baignoire',
                active: hasBath,
                onTap: _toggleBath,
              ),
            ),
          ],
        ),
        // Hauteur douche / baignoire : sur UNE MÊME ligne quand les
        // deux sont cochées (une colonne chacune), sinon l'unique
        // champ visible occupe toute la largeur.
        //
        // Refonte 2026-05-15 (demande user) : animation d'entrée fluide
        // type « menu déroulant » quand le champ apparaît après un
        // clic sur Douche/Baignoire. `AnimatedSize` interpole la
        // hauteur (slide vertical de 0 à la hauteur finale) +
        // `AnimatedOpacity` interpole l'opacité (fade-in). Quand on
        // décoche, animation inverse (slide-up + fade-out).
        AnimatedSize(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedOpacity(
            opacity: (hasShower || hasBath) ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            child: (hasShower || hasBath)
                ? Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (hasShower)
                          Expanded(
                            child: FormNumberField(
                              label: 'Hauteur douche',
                              value: a.sdbBacDoucheHauteur,
                              unit: 'cm',
                              onChanged: (v) => _updateActive(
                                _setEquipmentOnInstance(
                                  a,
                                  'sdbBacDouche',
                                  height: v,
                                  clearHeight: v == null,
                                ),
                              ),
                            ),
                          ),
                        if (hasShower && hasBath) const SizedBox(width: 10),
                        if (hasBath)
                          Expanded(
                            child: FormNumberField(
                              label: 'Hauteur baignoire',
                              value: a.sdbBaignoireHauteur,
                              unit: 'cm',
                              onChanged: (v) => _updateActive(
                                _setEquipmentOnInstance(
                                  a,
                                  'sdbBaignoire',
                                  height: v,
                                  clearHeight: v == null,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
        const SizedBox(height: 16),
        _buildEquipmentChecklistOrCollapsed(
          instance: a,
          commonItems: commonItems,
          selectedCommon: selectedCommon,
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Door sub-section
  // ---------------------------------------------------------------------------

  Widget _buildDoor() {
    final a = _active!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _collapsibleToggle(
          instanceId: a.id,
          fieldName: 'porteSdbLargeur',
          label: 'Largeur de porte',
          options: const ['Suffisante', 'À revoir'],
          // Tri-state : null → '' (pas de pill highlight), true → 'Suffisante',
          // false → 'À revoir'. Permet le décochage par reclic (refonte
          // 2026-05-16, pattern aligné sur accessibility_tab `_easyAccess`).
          selected: _boolPillValue(
            a.porteSdbLargeurSuffisante,
            trueLabel: 'Suffisante',
            falseLabel: 'À revoir',
          ),
          onChanged: (v) => _updateActive(
            _copy(
              a,
              porteSdbLargeurSuffisante: v.isEmpty ? null : v == 'Suffisante',
              porteSdbLargeurSuffisanteNull: v.isEmpty,
            ),
          ),
        ),
        const SizedBox(height: 14),
        FormNumberField(
          label: 'Dimension de porte',
          value: a.porteSdbDimension,
          unit: 'cm',
          onChanged: (v) => _updateActive(
            _copy(a, porteSdbDimension: v, porteSdbDimensionNull: v == null),
          ),
        ),
        const SizedBox(height: 14),
        _collapsibleToggle(
          instanceId: a.id,
          fieldName: 'porteSdbSens',
          label: "Sens d'ouverture",
          options: const ['Intérieur', 'Extérieur'],
          selected: _boolPillValue(
            a.porteSdbSensAdapte,
            trueLabel: 'Intérieur',
            falseLabel: 'Extérieur',
          ),
          onChanged: (v) => _updateActive(
            _copy(
              a,
              porteSdbSensAdapte: v.isEmpty ? null : v == 'Intérieur',
              porteSdbSensAdapteNull: v.isEmpty,
            ),
          ),
        ),
        // Espace augmenté (18 → 32) pour bien dégager le pill warning
        // « Sol glissant » des contrôles de porte au-dessus. Demande
        // utilisateur 2026-05-13 : « espace le de sens d'ouverture ».
        const SizedBox(height: 32),
        // Sol glissant — déplacé tout en bas de l'onglet Salle de bain à
        // la demande de l'utilisateur (après la section Porte).
        // Refonte 2026-05-13 : pill basé sur FormToggleGroup.buildPill
        // (220ms ease-out cubic, padding h:14) MAIS avec palette
        // « warning » quand sélectionné — alignée sur le bouton « Aide
        // à domicile » jaune (`_ActionButton.humanHelp`) : bg amber-100
        // #FEF3C7, texte + icône amber-800 #B45309. Inactif : mauve-50
        // + ink-700 (look standard). Une icône ⚠ (alertTriangle) est
        // ajoutée à gauche du libellé pour souligner le risque.
        // Height bumpée de 32 → 40 pour donner plus de présence à ce
        // pill warning (demande utilisateur 2026-05-13 : « ajoute
        // légèrement de la hauteur »).
        GestureDetector(
          onTap: () =>
              _updateActive(_copy(a, sdbSolGlissant: !a.sdbSolGlissant)),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: a.sdbSolGlissant
                  ? const Color(0xFFFEF3C7) // amber-100 (idem Aide à domicile)
                  : const Color(0xFFFAF7FB), // mauve-50 (repos standard)
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: a.sdbSolGlissant
                    ? const Color(0xFFFEF3C7)
                    : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  LucideIcons.alertTriangle,
                  size: 14,
                  color: a.sdbSolGlissant
                      ? const Color(0xFFB45309) // amber-800 (orange foncé)
                      : const Color(0xFF2B323A), // ink-700 au repos
                ),
                const SizedBox(width: 6),
                Text(
                  'Sol glissant',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: a.sdbSolGlissant
                        ? FontWeight.w600
                        : FontWeight.w400,
                    color: a.sdbSolGlissant
                        ? const Color(0xFFB45309) // amber-800
                        : const Color(0xFF2B323A), // ink-700
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  /// Liste 2 colonnes de pills pour les équipements complémentaires,
  /// toujours visibles (plus de repli "Équipements (…) + crayon").
  Widget _buildEquipmentChecklistOrCollapsed({
    required BathroomInstance instance,
    required List<_EquipDef> commonItems,
    required Set<String> selectedCommon,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Équipements complémentaires',
          // Uniformisé 2026-05-13 : w700 14px ink-900 noir.
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: 14,
            color: Color(0xFF0E1116),
          ),
        ),
        const SizedBox(height: 5),
        _EquipPillGrid(
          items: commonItems,
          selected: selectedCommon,
          columns: 2,
          onToggle: (label) {
            final next = Set<String>.from(selectedCommon);
            if (next.contains(label)) {
              next.remove(label);
            } else {
              next.add(label);
            }
            _applyCommonSelection(commonItems, next);
          },
        ),
      ],
    );
  }

  /// Toggle toujours visible (ancien « repli en CollapsedValueRow »
  /// retiré à la demande utilisateur — aucun format ne change dans le
  /// relevé de visite, sauf les niveaux Accessibilité).
  Widget _collapsibleToggle({
    required String instanceId,
    required String fieldName,
    required String label,
    required List<String> options,
    required String selected,
    required ValueChanged<String> onChanged,
  }) {
    return FormToggleGroup(
      label: label,
      options: options,
      selected: selected,
      // expand: false → pills dimensionnés au contenu, alignés à
      // GAUCHE via le Wrap interne.
      expand: false,
      onChanged: onChanged,
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers — read/write per-equipment fields on a BathroomInstance.
  // ---------------------------------------------------------------------------

  bool _getEquipmentEnabled(BathroomInstance i, String field) {
    switch (field) {
      case 'sdbBaignoire':
        return i.sdbBaignoire;
      case 'sdbBacDouche':
        return i.sdbBacDouche;
      case 'sdbParoiDouche':
        return i.sdbParoiDouche;
      case 'sdbVasqueSuspendue':
        return i.sdbVasqueSuspendue;
      case 'sdbVasqueColonne':
        return i.sdbVasqueColonne;
      case 'sdbMeubleVasque':
        return i.sdbMeubleVasque;
      case 'sdbBidet':
        return i.sdbBidet;
      case 'sdbMachineALaver':
        return i.sdbMachineALaver;
    }
    return false;
  }

  BathroomInstance _setEquipmentOnInstance(
    BathroomInstance i,
    String field, {
    bool? enabled,
    double? height,
    bool clearHeight = false,
  }) {
    switch (field) {
      case 'sdbBaignoire':
        return _copy(
          i,
          sdbBaignoire: enabled ?? i.sdbBaignoire,
          sdbBaignoireHauteur: clearHeight
              ? null
              : (height ?? i.sdbBaignoireHauteur),
          sdbBaignoireHauteurNull: clearHeight,
        );
      case 'sdbBacDouche':
        return _copy(
          i,
          sdbBacDouche: enabled ?? i.sdbBacDouche,
          sdbBacDoucheHauteur: clearHeight
              ? null
              : (height ?? i.sdbBacDoucheHauteur),
          sdbBacDoucheHauteurNull: clearHeight,
        );
      case 'sdbParoiDouche':
        return _copy(
          i,
          sdbParoiDouche: enabled ?? i.sdbParoiDouche,
          sdbParoiDoucheHauteur: clearHeight
              ? null
              : (height ?? i.sdbParoiDoucheHauteur),
          sdbParoiDoucheHauteurNull: clearHeight,
        );
      case 'sdbVasqueSuspendue':
        return _copy(
          i,
          sdbVasqueSuspendue: enabled ?? i.sdbVasqueSuspendue,
          sdbVasqueSuspendueHauteur: clearHeight
              ? null
              : (height ?? i.sdbVasqueSuspendueHauteur),
          sdbVasqueSuspendueHauteurNull: clearHeight,
        );
      case 'sdbVasqueColonne':
        return _copy(
          i,
          sdbVasqueColonne: enabled ?? i.sdbVasqueColonne,
          sdbVasqueColonneHauteur: clearHeight
              ? null
              : (height ?? i.sdbVasqueColonneHauteur),
          sdbVasqueColonneHauteurNull: clearHeight,
        );
      case 'sdbMeubleVasque':
        return _copy(
          i,
          sdbMeubleVasque: enabled ?? i.sdbMeubleVasque,
          sdbMeubleVasqueHauteur: clearHeight
              ? null
              : (height ?? i.sdbMeubleVasqueHauteur),
          sdbMeubleVasqueHauteurNull: clearHeight,
        );
      case 'sdbBidet':
        return _copy(
          i,
          sdbBidet: enabled ?? i.sdbBidet,
          sdbBidetHauteur: clearHeight ? null : (height ?? i.sdbBidetHauteur),
          sdbBidetHauteurNull: clearHeight,
        );
      case 'sdbMachineALaver':
        return _copy(
          i,
          sdbMachineALaver: enabled ?? i.sdbMachineALaver,
          sdbMachineALaverHauteur: clearHeight
              ? null
              : (height ?? i.sdbMachineALaverHauteur),
          sdbMachineALaverHauteurNull: clearHeight,
        );
    }
    return i;
  }

  /// Lightweight "copyWith" replacement for BathroomInstance (which doesn't
  /// expose one). Nullable height fields use explicit `<field>Null` booleans
  /// to distinguish "unchanged" from "set to null".
  BathroomInstance _copy(
    BathroomInstance i, {
    bool? sdbBaignoire,
    double? sdbBaignoireHauteur,
    bool sdbBaignoireHauteurNull = false,
    bool? sdbBacDouche,
    double? sdbBacDoucheHauteur,
    bool sdbBacDoucheHauteurNull = false,
    bool? sdbVasqueSuspendue,
    double? sdbVasqueSuspendueHauteur,
    bool sdbVasqueSuspendueHauteurNull = false,
    bool? sdbVasqueColonne,
    double? sdbVasqueColonneHauteur,
    bool sdbVasqueColonneHauteurNull = false,
    bool? sdbMeubleVasque,
    double? sdbMeubleVasqueHauteur,
    bool sdbMeubleVasqueHauteurNull = false,
    bool? sdbBidet,
    double? sdbBidetHauteur,
    bool sdbBidetHauteurNull = false,
    bool? sdbParoiDouche,
    double? sdbParoiDoucheHauteur,
    bool sdbParoiDoucheHauteurNull = false,
    bool? sdbSolGlissant,
    bool? sdbMachineALaver,
    double? sdbMachineALaverHauteur,
    bool sdbMachineALaverHauteurNull = false,
    bool? porteSdbLargeurSuffisante,
    // Flags `Null` (cf. ceux pour `*Hauteur`) — quand `true`, le helper
    // sait qu'on veut explicitement set à `null` (et non « ne pas changer »).
    // Indispensable depuis que `porteSdbLargeurSuffisante` est passé en
    // `bool?` (refonte 2026-05-16) : sans ce flag, passer `null` au
    // helper signifierait « inchangé », empêchant le décochage.
    bool porteSdbLargeurSuffisanteNull = false,
    double? porteSdbDimension,
    bool porteSdbDimensionNull = false,
    bool? porteSdbSensAdapte,
    bool porteSdbSensAdapteNull = false,
  }) {
    return BathroomInstance(
      id: i.id,
      levelField: i.levelField,
      levelLabel: i.levelLabel,
      sdbBaignoire: sdbBaignoire ?? i.sdbBaignoire,
      sdbBaignoireHauteur: sdbBaignoireHauteurNull
          ? null
          : (sdbBaignoireHauteur ?? i.sdbBaignoireHauteur),
      sdbBacDouche: sdbBacDouche ?? i.sdbBacDouche,
      sdbBacDoucheHauteur: sdbBacDoucheHauteurNull
          ? null
          : (sdbBacDoucheHauteur ?? i.sdbBacDoucheHauteur),
      sdbVasqueSuspendue: sdbVasqueSuspendue ?? i.sdbVasqueSuspendue,
      sdbVasqueSuspendueHauteur: sdbVasqueSuspendueHauteurNull
          ? null
          : (sdbVasqueSuspendueHauteur ?? i.sdbVasqueSuspendueHauteur),
      sdbVasqueColonne: sdbVasqueColonne ?? i.sdbVasqueColonne,
      sdbVasqueColonneHauteur: sdbVasqueColonneHauteurNull
          ? null
          : (sdbVasqueColonneHauteur ?? i.sdbVasqueColonneHauteur),
      sdbMeubleVasque: sdbMeubleVasque ?? i.sdbMeubleVasque,
      sdbMeubleVasqueHauteur: sdbMeubleVasqueHauteurNull
          ? null
          : (sdbMeubleVasqueHauteur ?? i.sdbMeubleVasqueHauteur),
      sdbBidet: sdbBidet ?? i.sdbBidet,
      sdbBidetHauteur: sdbBidetHauteurNull
          ? null
          : (sdbBidetHauteur ?? i.sdbBidetHauteur),
      sdbParoiDouche: sdbParoiDouche ?? i.sdbParoiDouche,
      sdbParoiDoucheHauteur: sdbParoiDoucheHauteurNull
          ? null
          : (sdbParoiDoucheHauteur ?? i.sdbParoiDoucheHauteur),
      sdbSolGlissant: sdbSolGlissant ?? i.sdbSolGlissant,
      sdbMachineALaver: sdbMachineALaver ?? i.sdbMachineALaver,
      sdbMachineALaverHauteur: sdbMachineALaverHauteurNull
          ? null
          : (sdbMachineALaverHauteur ?? i.sdbMachineALaverHauteur),
      porteSdbLargeurSuffisante: porteSdbLargeurSuffisanteNull
          ? null
          : (porteSdbLargeurSuffisante ?? i.porteSdbLargeurSuffisante),
      porteSdbDimension: porteSdbDimensionNull
          ? null
          : (porteSdbDimension ?? i.porteSdbDimension),
      porteSdbSensAdapte: porteSdbSensAdapteNull
          ? null
          : (porteSdbSensAdapte ?? i.porteSdbSensAdapte),
    );
  }

  /// Convertit un `bool?` en label de pill pour `FormToggleGroup` :
  /// `null` → '' (aucune pill highlight), `true` → [trueLabel], `false`
  /// → [falseLabel]. Pattern aligné sur `accessibility_tab._easyAccess`
  /// — permet à l'ergo de décocher en recliquant la pill active.
  String _boolPillValue(
    bool? value, {
    required String trueLabel,
    required String falseLabel,
  }) {
    if (value == null) return '';
    return value ? trueLabel : falseLabel;
  }
}

// =============================================================================
// Sub-widgets
// =============================================================================

class _WetZoneButton extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;
  const _WetZoneButton({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // Refonte 2026-05-13 : aligné sur FormToggleGroup.buildPill
    // (Occupation) — AnimatedContainer 220ms, height 32, padding h:14,
    // bg mauve-50 → mauve-500. Demande utilisateur :
    // « conceptionne ... vraiment pareil que les autres boutons, avec
    // fond de couleur de base, animation de remplissage » → Douche
    // et Baignoire.
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? kBrandPurple // mauve-500
              : const Color(0xFFFAF7FB), // mauve-50
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: active ? kBrandPurple : Colors.transparent),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: kCtaTextStyle.copyWith(
            color: active ? Colors.white : const Color(0xFF2B323A),
          ),
        ),
      ),
    );
  }
}

/// Grille de pills multi-toggle pour les équipements complémentaires de
/// la salle de bain. Même visuel que les pills "Niveaux" de l'onglet
/// Accessibilité : bordure grise quand non sélectionné, fond violet
/// plein quand sélectionné, texte blanc.
class _EquipPillGrid extends StatelessWidget {
  const _EquipPillGrid({
    required this.items,
    required this.selected,
    required this.onToggle,
    this.columns = 2,
  });

  final List<_EquipDef> items;
  final Set<String> selected;
  final ValueChanged<String> onToggle;
  final int columns;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var r = 0; r < items.length; r += columns) {
      final rowChildren = <Widget>[];
      for (var c = 0; c < columns; c++) {
        if (c > 0) rowChildren.add(const SizedBox(width: 8));
        final idx = r + c;
        rowChildren.add(
          Expanded(
            child: idx < items.length
                ? _Pill(
                    label: items[idx].label,
                    isSelected: selected.contains(items[idx].label),
                    onTap: () => onToggle(items[idx].label),
                  )
                : const SizedBox.shrink(),
          ),
        );
      }
      if (rows.isNotEmpty) rows.add(const SizedBox(height: 8));
      rows.add(Row(children: rowChildren));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({
    required this.label,
    required this.isSelected,
    required this.onTap,
  });
  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // Refonte 2026-05-13 : aligné sur FormToggleGroup.buildPill (pill 32px
    // mauve-50 → mauve-500).
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: isSelected
              ? kBrandPurple // mauve-500
              : const Color(0xFFFAF7FB), // mauve-50
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: isSelected ? kBrandPurple : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: isSelected
                ? Colors.white
                : const Color(0xFF2B323A), // ink-700
            fontSize: 14,
            fontWeight: isSelected ? FontWeight.w500 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

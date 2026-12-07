import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/types.dart';
import '../services/data_service.dart';
import '../services/pencil_interaction_service.dart';
import 'confirmation_dialog.dart';
import 'plan_viewport.dart';
import '../services/pending_saves.dart';

// ---------------------------------------------------------------------------
// Grid constants — 1 cell = 20cm in real world, major line every 5 cells
// ---------------------------------------------------------------------------

const Color _kToolbarActiveBg = Color(0xFFF2ECF5);
const Color _kToolbarActiveText = Color(0xFF554265);
const Color _kToolbarIcon = Color(0xFF2B323A);
const Color _kToolbarHoverBg = Color(0xFFF2F4F6);
const double _kDefaultEraserSize = 18.0;
const List<double> _kEraserSizePresets = <double>[8.0, 18.0, 44.0];
const int _kDefaultHighlighterColor = 0xFFFDE047;
const double _kDefaultHighlighterSize = 10.0;
const List<double> _kHighlighterSizePresets = <double>[10.0, 16.0, 24.0];
const double _kSymbolTapTolerance = 10.0;
const double _kSymbolHitPadding = 8.0;

// ---------------------------------------------------------------------------
// Stroke model
// ---------------------------------------------------------------------------

enum PlanTool {
  hand,
  pen,
  highlighter,
  line,
  rect,
  // Symboles architecturaux — placés par glisser-déposer (P0→P1 définit
  // la position, la taille et l'orientation).
  wall,
  window,
  windowDouble,
  freeElement,
  door,
  toilet,
  shower,
  bath,
  sink,
  eraser,
}

/// Reject a whole page if the reader would discard or reinterpret any part of
/// a stroke. Top-level metadata is preserved separately during ordinary edits.
bool isEditablePlanDrawing(String? raw) {
  bool finiteNumber(Object? value) => value is num && value.isFinite;
  bool optionalNumber(Map value, String key) =>
      !value.containsKey(key) || finiteNumber(value[key]);
  bool points(Object? value) =>
      value is List &&
      value.isNotEmpty &&
      value.every(
        (point) =>
            point is List && point.length == 2 && point.every(finiteNumber),
      );
  bool erasure(Object? value) =>
      value is Map &&
      value.keys.every(
        const {
          'size',
          'points',
          'localToSymbol',
          'symbolWidth',
          'symbolHeight',
        }.contains,
      ) &&
      points(value['points']) &&
      optionalNumber(value, 'size') &&
      optionalNumber(value, 'symbolWidth') &&
      optionalNumber(value, 'symbolHeight') &&
      (!value.containsKey('localToSymbol') || value['localToSymbol'] is bool);
  try {
    final decoded = jsonDecode(raw ?? '');
    if (decoded is! Map ||
        decoded['format'] != 'plan_canvas_v1' ||
        decoded['strokes'] is! List) {
      return false;
    }
    for (final stroke in decoded['strokes'] as List) {
      if (stroke is! Map ||
          !stroke.keys.every(
            const {
              'tool',
              'color',
              'size',
              'points',
              'rotation',
              'flipX',
              'flipY',
              'erasures',
            }.contains,
          )) {
        return false;
      }
      final tool = stroke['tool'];
      if (tool is! String ||
          tool == 'hand' ||
          !PlanTool.values.any((value) => value.name == tool)) {
        return false;
      }
      if (!points(stroke['points'])) return false;
      if (!const {'pen', 'highlighter', 'eraser'}.contains(tool) &&
          (stroke['points'] as List).length != 2) {
        return false;
      }
      if (!optionalNumber(stroke, 'size') ||
          !optionalNumber(stroke, 'rotation')) {
        return false;
      }
      if (stroke.containsKey('color') &&
          (stroke['color'] is! int ||
              (stroke['color'] as int) < 0 ||
              (stroke['color'] as int) > 0xffffffff)) {
        return false;
      }
      if (stroke.containsKey('flipX') && stroke['flipX'] is! bool) return false;
      if (stroke.containsKey('flipY') && stroke['flipY'] is! bool) return false;
      if (stroke.containsKey('erasures') &&
          (stroke['erasures'] is! List ||
              !(stroke['erasures'] as List).every(erasure))) {
        return false;
      }
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Ensemble des outils qui produisent un SYMBOLE placé (pas un stroke de
/// tracé libre). Ces symboles sont sélectionnables et manipulables avec
/// des poignées (4 coins pour la taille + 1 flèche pour la rotation).
const Set<PlanTool> _symbolTools = {
  PlanTool.window,
  PlanTool.windowDouble,
  PlanTool.freeElement,
  PlanTool.door,
  PlanTool.toilet,
  PlanTool.shower,
  PlanTool.bath,
  PlanTool.sink,
};

/// Les équipements restent sélectionnables via [_symbolTools], mais le
/// carré libre est une exception métier : ses traits doivent pouvoir être
/// effacés par la gomme comme un dessin.
bool _isEraserProtectedSymbol(PlanTool tool) {
  return _symbolTools.contains(tool) && tool != PlanTool.freeElement;
}

/// Trace de gomme rattachée au contenu qu'elle a réellement touché.
/// Les points sont exprimés dans le canvas pour les annotations fixes, et
/// dans le repère local du symbole pour un élément déplaçable.
class _PlanErasure {
  final double size;
  final List<Offset> points;
  final bool localToSymbol;
  final double? symbolWidth;
  final double? symbolHeight;

  _PlanErasure({
    required this.size,
    required this.points,
    this.localToSymbol = false,
    this.symbolWidth,
    this.symbolHeight,
  });

  Map<String, dynamic> toJson() => {
    'size': size,
    'points': points.map((p) => [p.dx, p.dy]).toList(),
    if (localToSymbol) 'localToSymbol': true,
    if (symbolWidth != null) 'symbolWidth': symbolWidth,
    if (symbolHeight != null) 'symbolHeight': symbolHeight,
  };

  static _PlanErasure? fromJson(Map<String, dynamic> json) {
    try {
      final rawPoints = (json['points'] as List?) ?? const [];
      final points = rawPoints.whereType<List>().map<Offset>((point) {
        return Offset(
          (point[0] as num).toDouble(),
          (point[1] as num).toDouble(),
        );
      }).toList();
      if (points.isEmpty) return null;
      return _PlanErasure(
        size: (json['size'] as num?)?.toDouble() ?? _kDefaultEraserSize,
        points: points,
        localToSymbol: json['localToSymbol'] == true,
        symbolWidth: (json['symbolWidth'] as num?)?.toDouble(),
        symbolHeight: (json['symbolHeight'] as num?)?.toDouble(),
      );
    } catch (_) {
      return null;
    }
  }
}

class _PlanStroke {
  final PlanTool tool;
  final int color; // ARGB
  final double size;

  /// pen/highlighter/eraser : liste de points.
  /// line/rect/wall : [start, end].
  /// Symboles (window/door/toilet/shower/bath) : [centerPoint, cornerPoint]
  /// où le rectangle englobant (non tourné) est centré sur centerPoint
  /// et va jusqu'à cornerPoint en coordonnées LOCALES (avant rotation).
  final List<Offset> points;

  /// Rotation (radians, horaire). N'a de sens que pour les symboles
  /// architecturaux. Par défaut 0 (pas de rotation).
  double rotation;

  /// Flip visuel sur l'axe X (mirror gauche↔droite). Ne change pas la
  /// bounding box — juste le rendu. Utilisé pour inverser le sens d'une
  /// porte, d'un lavabo, etc.
  bool flipX;

  /// Flip visuel sur l'axe Y (mirror haut↔bas).
  bool flipY;

  /// Effacements propres à ce trait ou à ce symbole. Ils ne peuvent donc
  /// plus masquer un autre élément qui serait déplacé au même endroit.
  final List<_PlanErasure> erasures;

  _PlanStroke({
    required this.tool,
    required this.color,
    required this.size,
    required this.points,
    this.rotation = 0,
    this.flipX = false,
    this.flipY = false,
    List<_PlanErasure>? erasures,
  }) : erasures = erasures ?? <_PlanErasure>[];

  Map<String, dynamic> toJson() => {
    'tool': tool.name,
    'color': color,
    'size': size,
    'points': points.map((p) => [p.dx, p.dy]).toList(),
    if (rotation != 0) 'rotation': rotation,
    if (flipX) 'flipX': true,
    if (flipY) 'flipY': true,
    if (erasures.isNotEmpty)
      'erasures': erasures.map((erasure) => erasure.toJson()).toList(),
  };

  static _PlanStroke? fromJson(Map<String, dynamic> json) {
    try {
      final toolName = json['tool']?.toString() ?? 'pen';
      final tool = PlanTool.values.firstWhere(
        (t) => t.name == toolName,
        orElse: () => PlanTool.pen,
      );
      final color = (json['color'] as num?)?.toInt() ?? 0xFF1A1A1A;
      final size = (json['size'] as num?)?.toDouble() ?? 2.0;
      final pts = (json['points'] as List?) ?? const [];
      final points = pts.whereType<List>().map<Offset>((pt) {
        return Offset((pt[0] as num).toDouble(), (pt[1] as num).toDouble());
      }).toList();
      final rotation = (json['rotation'] as num?)?.toDouble() ?? 0.0;
      final flipX = json['flipX'] == true;
      final flipY = json['flipY'] == true;
      final erasures = ((json['erasures'] as List?) ?? const [])
          .whereType<Map>()
          .map((item) => _PlanErasure.fromJson(item.cast<String, dynamic>()))
          .whereType<_PlanErasure>()
          .toList();
      return _PlanStroke(
        tool: tool,
        color: color,
        size: size,
        points: points,
        rotation: rotation,
        flipX: flipX,
        flipY: flipY,
        erasures: erasures,
      );
    } catch (_) {
      return null;
    }
  }

  /// Rectangle englobant LOCAL (sans rotation) du symbole. [center] est
  /// au milieu, les dimensions proviennent de la différence avec
  /// cornerPoint. Utilisé pour rendre + hit-test.
  Rect? get symbolLocalBounds {
    if (!_symbolTools.contains(tool) || points.length < 2) return null;
    final c = points[0];
    final corner = points[1];
    final halfW = (corner.dx - c.dx).abs();
    final halfH = (corner.dy - c.dy).abs();
    return Rect.fromCenter(
      center: c,
      width: (halfW * 2).clamp(16, 4000),
      height: (halfH * 2).clamp(16, 4000),
    );
  }
}

class _PendingPlanErasure {
  final _PlanStroke stroke;
  final _PlanErasure erasure;

  const _PendingPlanErasure({required this.stroke, required this.erasure});
}

// ---------------------------------------------------------------------------
// PlanCanvas widget
// ---------------------------------------------------------------------------

class PlanCanvasController {
  _PlanCanvasState? _state;
  final Map<String, Matrix4> _viewports = {};

  Future<String?> previewDataUrl({
    String? patientId,
    String? tabKey,
    int? pageNumber,
  }) async {
    final state = _state;
    if (state == null ||
        !state.mounted ||
        !state._loaded ||
        !state._editableDrawing ||
        (patientId != null && state.widget.patientId != patientId) ||
        (tabKey != null && state.widget.tabKey != tabKey) ||
        (pageNumber != null && state.widget.pageNumber != pageNumber)) {
      return null;
    }
    return state.widget.previewDataUrlBuilder?.call() ??
        state._rasterizeCanvasDataUrl();
  }

  Future<void> flush() async {
    await _state?._flushPendingSave();
  }
}

class PlanCanvas extends StatefulWidget {
  final String patientId;
  final String tabKey;
  final PlanCanvasController? controller;

  /// Page number (0-based). Each page stores its own set of strokes.
  final int pageNumber;
  final bool independentPage;

  /// Regenerates the PNG preview once after loading existing strokes.
  /// Useful when a page has just been seeded from another drawing.
  final bool refreshPreviewOnLoad;
  final DataService? dataService;
  final Future<String?> Function()? previewDataUrlBuilder;

  /// Optional pagination info rendered inline dans la toolbar.
  final int? currentPage;
  final int? totalPages;
  final VoidCallback? onPrevPage;
  final VoidCallback? onNextPage;

  /// Ajoute une nouvelle page VIERGE après la page courante.
  final VoidCallback? onAddPage;

  /// Duplique la page courante (clone des strokes + symboles) — demande
  /// utilisateur 2026-05-04 : « possibilité d'ajouter une page (vierge)
  /// ou de dupliquer la page actuelle ». Si null, l'option n'apparaît
  /// pas dans le menu trois points.
  final VoidCallback? onDuplicatePage;
  final VoidCallback? onDeletePage;
  final String? deletionUnavailableReason;

  const PlanCanvas({
    super.key,
    required this.patientId,
    this.controller,
    this.tabKey = 'Plans',
    this.pageNumber = 0,
    this.independentPage = false,
    this.refreshPreviewOnLoad = false,
    this.dataService,
    this.previewDataUrlBuilder,
    this.currentPage,
    this.totalPages,
    this.onPrevPage,
    this.onNextPage,
    this.onAddPage,
    this.onDuplicatePage,
    this.onDeletePage,
    this.deletionUnavailableReason,
  });

  @override
  State<PlanCanvas> createState() => _PlanCanvasState();
}

class _PlanCanvasState extends State<PlanCanvas> {
  late final DataService _dataService = widget.dataService ?? DataService();
  final GlobalKey _drawAreaKey = GlobalKey();
  final GlobalKey _webViewportKey = GlobalKey();
  String get _viewportKey =>
      '${widget.patientId}/${widget.tabKey}/${widget.pageNumber}';

  void _rememberViewport() {
    if (kIsWeb && _viewportCentered) {
      widget.controller?._viewports[_viewportKey] = _viewportController.value
          .clone();
    }
  }

  final TransformationController _viewportController =
      TransformationController();
  bool _viewportCentered = false;
  Size _viewportSize = Size.zero;
  Size _canvasSize = Size.zero;
  final Set<int> _touchPointers = <int>{};
  bool _pinching = false;
  StreamSubscription<PencilDoubleTapEvent>? _pencilDoubleTapSubscription;

  PlanTool _tool = PlanTool.pen;
  PlanTool _previousTool = PlanTool.eraser;
  int _penColor = 0xFF1A1A1A;
  int _highlighterColor = _kDefaultHighlighterColor;
  double _eraserSize = _kDefaultEraserSize;
  double _highlighterSize = _kDefaultHighlighterSize;
  bool _showEraserSizeGauge = false;
  bool _showHighlighterSizeGauge = false;
  bool _showColorPalette = false;
  final Object _eraserSizeTapRegion = Object();
  final Object _highlighterSizeTapRegion = Object();
  final Object _colorPaletteTapRegion = Object();
  bool _showWindowTypeBundle = false;
  final Object _windowTypeTapRegion = Object();
  double get _penSize {
    if (_tool == PlanTool.eraser) return _eraserSize;
    if (_tool == PlanTool.highlighter) return _highlighterSize;
    return _defaultStrokeSizeFor(_tool);
  }

  // Sélection d'un symbole architectural placé — -1 = rien de sélectionné.
  int _selectedIndex = -1;
  // Mode édition : quand true, poignées + boutons flottants (flip,
  // supprimer) sont visibles et actifs. Déclenché par un TAP sur le
  // symbole (finger down + up sans drag). Sans ce premier clic, les
  // gestes restent dédiés au dessin afin de pouvoir écrire/surligner
  // directement par-dessus un équipement.
  bool _editingMode = false;
  // Action en cours sur le symbole sélectionné (drag d'une poignée, du
  // corps, rotation). `null` entre les gestures.
  _SymbolHandle? _activeHandle;
  // Backup pour les drags (valeurs initiales du symbole au début du geste).
  Offset? _dragAnchor;
  Offset? _dragInitialCenter;
  Offset? _dragInitialCorner;
  double? _dragInitialRotation;

  // Committed strokes
  final List<_PlanStroke> _strokes = [];
  // In-progress stroke (pen/eraser) or shape preview (line/rect)
  _PlanStroke? _current;
  int? _activeCanvasPointer;
  PointerDeviceKind? _activeCanvasPointerKind;
  Offset? _canvasPointerDown;
  bool _canvasPointerMoved = false;
  int _canvasPointerDownSymbolIndex = -1;
  double _canvasPointerMaxDistanceSquared = 0;

  // Undo / redo — snapshots deep-copiés des traits à chaque mutation
  // (trait terminé, symbole placé/déplacé/supprimé, effacer tout…).
  // Limité à 50 entrées pour éviter la dérive mémoire.
  final List<List<_PlanStroke>> _undoStack = [];
  final List<List<_PlanStroke>> _redoStack = [];

  Timer? _saveTimer;
  bool _loaded = false;
  bool _editableDrawing = true;
  int _loadGeneration = 0;
  Map<String, dynamic> _drawingMetadata = {};

  static const List<int> _colorPresets = [
    0xFF111827,
    0xFFDC2626,
    0xFFEA580C,
    0xFFCA8A04,
    0xFF16A34A,
    0xFF2563EB,
    0xFF7C3AED,
    0xFFEC4899,
  ];

  static double _defaultStrokeSizeFor(PlanTool tool) {
    switch (tool) {
      case PlanTool.hand:
        return 2.0;
      case PlanTool.highlighter:
        return _kDefaultHighlighterSize;
      case PlanTool.eraser:
        return _kDefaultEraserSize;
      case PlanTool.pen:
      case PlanTool.line:
      case PlanTool.rect:
      case PlanTool.wall:
      case PlanTool.window:
      case PlanTool.windowDouble:
      case PlanTool.freeElement:
      case PlanTool.door:
      case PlanTool.toilet:
      case PlanTool.shower:
      case PlanTool.bath:
      case PlanTool.sink:
        return 2.0;
    }
  }

  @override
  void initState() {
    super.initState();
    PendingSaves.register(this, _flushPendingSave);
    widget.controller?._state = this;
    _viewportController.addListener(_rememberViewport);
    _loadStrokes();
    _pencilDoubleTapSubscription = PencilInteractionService.instance.onDoubleTap
        .listen((_) {
          if (!mounted) return;
          _swapToPreviousTool();
        });
  }

  @override
  void didUpdateWidget(covariant PlanCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller?._state == this) {
        oldWidget.controller?._state = null;
      }
      widget.controller?._state = this;
    }
    if (oldWidget.pageNumber != widget.pageNumber ||
        oldWidget.patientId != widget.patientId ||
        oldWidget.tabKey != widget.tabKey) {
      // Flush any pending save for the previous page before we switch.
      final hadPendingSave = _saveTimer?.isActive ?? false;
      _saveTimer?.cancel();
      if (hadPendingSave) {
        // Persist synchronously-ish; small best-effort. Important même si
        // `_strokes` est vide : un "effacer tout" doit aussi être sauvé.
        _persistForKey(
          oldWidget.patientId,
          oldWidget.tabKey,
          oldWidget.pageNumber,
          independentPage: oldWidget.independentPage,
        );
      }
      setState(() {
        _loaded = false;
        if (kIsWeb) _viewportCentered = false;
        _strokes.clear();
        _current = null;
        _undoStack.clear();
        _redoStack.clear();
        _selectedIndex = -1;
        _editingMode = false;
      });
      _loadStrokes();
    }
  }

  @override
  void dispose() {
    PendingSaves.unregister(this);
    if (widget.controller?._state == this) {
      widget.controller?._state = null;
    }
    final hadPendingSave = _saveTimer?.isActive ?? false;
    _saveTimer?.cancel();
    if (hadPendingSave) {
      unawaited(_persist());
    }
    _pencilDoubleTapSubscription?.cancel();
    _pencilDoubleTapSubscription = null;
    _viewportController.removeListener(_rememberViewport);
    _viewportController.dispose();
    super.dispose();
  }

  // ----- Undo / redo -----

  /// Clone profond de la liste courante des strokes via un round-trip
  /// JSON (les `_PlanStroke` ont des champs mutables : `points`,
  /// `rotation`, donc une copie de référence ne suffit pas).
  List<_PlanStroke> _cloneStrokes() {
    final encoded = jsonEncode(_strokes.map((s) => s.toJson()).toList());
    final decoded = jsonDecode(encoded) as List;
    return decoded
        .map((m) => _PlanStroke.fromJson((m as Map).cast<String, dynamic>()))
        .whereType<_PlanStroke>()
        .toList();
  }

  /// Snapshot l'état courant AVANT une mutation, vide la pile redo.
  void _pushUndo() {
    _undoStack.add(_cloneStrokes());
    if (_undoStack.length > 50) _undoStack.removeAt(0);
    _redoStack.clear();
  }

  void _undo() {
    if (_undoStack.isEmpty) return;
    setState(() {
      _redoStack.add(_cloneStrokes());
      final prev = _undoStack.removeLast();
      _strokes
        ..clear()
        ..addAll(prev);
      _selectedIndex = -1;
      _activeHandle = null;
      _current = null;
    });
    _scheduleSave();
  }

  void _redo() {
    if (_redoStack.isEmpty) return;
    setState(() {
      _undoStack.add(_cloneStrokes());
      final next = _redoStack.removeLast();
      _strokes
        ..clear()
        ..addAll(next);
      _selectedIndex = -1;
      _activeHandle = null;
      _current = null;
    });
    _scheduleSave();
  }

  // ----- Persistence -----

  Rect? _pointsBounds(List<Offset> points) {
    if (points.isEmpty) return null;
    var left = points.first.dx;
    var right = left;
    var top = points.first.dy;
    var bottom = top;
    for (final point in points.skip(1)) {
      left = math.min(left, point.dx);
      right = math.max(right, point.dx);
      top = math.min(top, point.dy);
      bottom = math.max(bottom, point.dy);
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  double _distanceToSegment(Offset point, Offset start, Offset end) {
    final segment = end - start;
    final lengthSquared = segment.distanceSquared;
    if (lengthSquared == 0) return (point - start).distance;
    final projection =
        ((point - start).dx * segment.dx + (point - start).dy * segment.dy) /
        lengthSquared;
    final closest = start + segment * projection.clamp(0.0, 1.0);
    return (point - closest).distance;
  }

  bool _polylinesTouch(
    List<Offset> first,
    List<Offset> second,
    double tolerance,
  ) {
    if (first.isEmpty || second.isEmpty) return false;
    if (first.length == 1 && second.length == 1) {
      return (first.first - second.first).distance <= tolerance;
    }

    bool segmentsIntersect(Offset a, Offset b, Offset c, Offset d) {
      double cross(Offset p, Offset q, Offset r) {
        return (q.dx - p.dx) * (r.dy - p.dy) - (q.dy - p.dy) * (r.dx - p.dx);
      }

      final abC = cross(a, b, c);
      final abD = cross(a, b, d);
      final cdA = cross(c, d, a);
      final cdB = cross(c, d, b);
      final boundsOverlap =
          math.max(math.min(a.dx, b.dx), math.min(c.dx, d.dx)) <=
              math.min(math.max(a.dx, b.dx), math.max(c.dx, d.dx)) &&
          math.max(math.min(a.dy, b.dy), math.min(c.dy, d.dy)) <=
              math.min(math.max(a.dy, b.dy), math.max(c.dy, d.dy));
      if (!boundsOverlap) return false;
      return ((abC <= 0 && abD >= 0) || (abC >= 0 && abD <= 0)) &&
          ((cdA <= 0 && cdB >= 0) || (cdA >= 0 && cdB <= 0));
    }

    final firstLine = first.length == 1 ? [first.first, first.first] : first;
    final secondLine = second.length == 1
        ? [second.first, second.first]
        : second;
    for (var i = 1; i < firstLine.length; i++) {
      final a = firstLine[i - 1];
      final b = firstLine[i];
      for (var j = 1; j < secondLine.length; j++) {
        final c = secondLine[j - 1];
        final d = secondLine[j];
        if (segmentsIntersect(a, b, c, d) ||
            _distanceToSegment(a, c, d) <= tolerance ||
            _distanceToSegment(b, c, d) <= tolerance ||
            _distanceToSegment(c, a, b) <= tolerance ||
            _distanceToSegment(d, a, b) <= tolerance) {
          return true;
        }
      }
    }
    return false;
  }

  List<Offset> _rectPerimeter(Rect rect) => [
    rect.topLeft,
    rect.topRight,
    rect.bottomRight,
    rect.bottomLeft,
    rect.topLeft,
  ];

  Offset _pointInSymbolDrawingSpace(_PlanStroke symbol, Offset point) {
    final center = symbol.points.first;
    final vector = point - center;
    final cos = math.cos(-symbol.rotation);
    final sin = math.sin(-symbol.rotation);
    var local = Offset(
      vector.dx * cos - vector.dy * sin,
      vector.dx * sin + vector.dy * cos,
    );
    if (symbol.flipX) local = Offset(-local.dx, local.dy);
    if (symbol.flipY) local = Offset(local.dx, -local.dy);
    return local;
  }

  _PlanErasure? _erasureForStroke(_PlanStroke stroke, _PlanStroke eraser) {
    if (stroke.tool == PlanTool.eraser ||
        _isEraserProtectedSymbol(stroke.tool) ||
        stroke.points.isEmpty ||
        eraser.points.isEmpty) {
      return null;
    }

    if (_symbolTools.contains(stroke.tool)) {
      final bounds = stroke.symbolLocalBounds;
      if (bounds == null) return null;
      final localPoints = eraser.points
          .map((point) => _pointInSymbolDrawingSpace(stroke, point))
          .toList();
      final eraserBounds = _pointsBounds(localPoints);
      final localSymbolBounds = Rect.fromCenter(
        center: Offset.zero,
        width: bounds.width,
        height: bounds.height,
      );
      if (eraserBounds == null ||
          !eraserBounds
              .inflate(eraser.size / 2 + stroke.size)
              .overlaps(localSymbolBounds)) {
        return null;
      }
      if (!_polylinesTouch(
        localPoints,
        _rectPerimeter(localSymbolBounds),
        (eraser.size + stroke.size) / 2,
      )) {
        return null;
      }
      return _PlanErasure(
        size: eraser.size,
        points: localPoints,
        localToSymbol: true,
        symbolWidth: bounds.width,
        symbolHeight: bounds.height,
      );
    }

    final strokeBounds = _pointsBounds(stroke.points);
    final eraserBounds = _pointsBounds(eraser.points);
    if (strokeBounds == null || eraserBounds == null) return null;
    final tolerance = (eraser.size + stroke.size) / 2;
    if (!strokeBounds.inflate(tolerance).overlaps(eraserBounds)) return null;
    final targetPath = stroke.tool == PlanTool.rect && stroke.points.length >= 2
        ? _rectPerimeter(Rect.fromPoints(stroke.points[0], stroke.points[1]))
        : stroke.points;
    if (!_polylinesTouch(targetPath, eraser.points, tolerance)) return null;
    return _PlanErasure(
      size: eraser.size,
      points: List<Offset>.of(eraser.points),
    );
  }

  List<_PendingPlanErasure> _erasuresForTargets(
    List<_PlanStroke> strokes,
    _PlanStroke eraser,
  ) {
    final pending = <_PendingPlanErasure>[];
    for (final stroke in strokes) {
      final erasure = _erasureForStroke(stroke, eraser);
      if (erasure != null) {
        pending.add(_PendingPlanErasure(stroke: stroke, erasure: erasure));
      }
    }
    return pending;
  }

  int _applyEraserToTargets(List<_PlanStroke> strokes, _PlanStroke eraser) {
    final pending = _erasuresForTargets(strokes, eraser);
    for (final item in pending) {
      item.stroke.erasures.add(item.erasure);
    }
    return pending.length;
  }

  List<_PlanStroke> _decodeStrokesJson(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      if (decoded['format'] != 'plan_canvas_v1') return const [];
      final strokes = (decoded['strokes'] as List?) ?? const [];
      final parsed = strokes
          .whereType<Map>()
          .map((m) => _PlanStroke.fromJson(m.cast<String, dynamic>()))
          .whereType<_PlanStroke>()
          .toList();

      // Les anciennes gommes étaient des masques absolus du canvas. On les
      // rattache une fois aux traits déjà présents, puis on ne conserve plus
      // leur zone globale. Le prochain autosave persiste cette migration.
      final migrated = <_PlanStroke>[];
      for (final stroke in parsed) {
        if (stroke.tool == PlanTool.eraser) {
          _applyEraserToTargets(migrated, stroke);
        } else {
          migrated.add(stroke);
        }
      }
      return migrated;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _loadStrokes() async {
    final generation = ++_loadGeneration;
    final json = await _dataService.fetchNoteDrawingJson(
      patientId: widget.patientId,
      tabKey: widget.tabKey,
      pageNumber: widget.pageNumber,
    );
    if (!mounted || generation != _loadGeneration) return;
    _editableDrawing =
        json == null || json.trim().isEmpty || isEditablePlanDrawing(json);
    _drawingMetadata = {};
    try {
      final decoded = jsonDecode(json ?? '{}');
      if (decoded is Map<String, dynamic>) {
        _drawingMetadata = Map.of(decoded)..remove('strokes');
      }
    } catch (_) {
      /* Invalid historical pages are protected by PlansTab. */
    }
    _strokes
      ..clear()
      ..addAll(_decodeStrokesJson(json));
    if (!mounted) return;
    setState(() => _loaded = true);
    if (widget.refreshPreviewOnLoad && _strokes.isNotEmpty) {
      // Only a scenario just created by an explicit user action may generate
      // its missing preview. Loading an existing page must stay read-only.
      _scheduleSave();
    }
  }

  Future<void> _persistForKey(
    String patientId,
    String tabKey,
    int pageNumber, {
    required bool independentPage,
  }) async {
    if (!_editableDrawing) return;
    final payload = jsonEncode({
      ..._drawingMetadata,
      'format': 'plan_canvas_v1',
      if (independentPage) 'pageKind': 'blank',
      'strokes': _strokes.map((s) => s.toJson()).toList(),
    });
    // Rasterisation du dessin → data URL PNG. Indispensable pour
    // alimenter les pages 9 (avant) et 10 (après) du rapport PDF :
    // pdf-lib n'a aucun moyen de re-rendre les strokes vectoriels
    // côté serveur, on doit lui livrer une image prête.
    //
    // Échec gracieux : si la rasterisation foire (canvas démonté,
    // `toImage` indisponible — rare), on save quand même les
    // strokes JSON. Le rapport aura juste page 9/10 vide pour cette
    // visite.
    final previewDataUrl =
        await (widget.previewDataUrlBuilder?.call() ??
            _rasterizeCanvasDataUrl());
    await _dataService.saveNoteDrawingJson(
      patientId: patientId,
      tabKey: tabKey,
      pageNumber: pageNumber,
      drawingJson: payload,
      previewDataUrl: previewDataUrl,
      mutationOrigin: SyncMutationOrigin.userEdit,
    );
  }

  /// Rasterise le contenu actuel du canvas (fond blanc + grille +
  /// strokes) en PNG encodé en data URL. Utilise un PictureRecorder
  /// indépendant — comme `_downloadPng()` — plutôt qu'un
  /// RepaintBoundary, pour éviter d'avoir à wrapper la zone de dessin
  /// dans un nouveau widget tree.
  ///
  /// Retourne `null` si le canvas n'est pas encore monté ou si le
  /// rendu échoue. Le caller garde alors `drawingJson` seul — le
  /// rapport aura juste un slot vide.
  Future<String?> _rasterizeCanvasDataUrl() async {
    try {
      final box = _drawAreaKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null) return null;
      final exportBounds = kIsWeb
          ? (_planContentBounds() ?? (Offset.zero & _canvasSize)).inflate(24)
          : Offset.zero & box.size;
      final rasterScale = math.min(1.0, 4096 / exportBounds.longestSide);
      final size = exportBounds.size * rasterScale;
      if (size.width < 1 || size.height < 1) return null;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, size.height),
        Paint()..color = Colors.white,
      );
      canvas.scale(rasterScale);
      _GridPainter().paint(canvas, exportBounds.size);
      canvas.translate(-exportBounds.left, -exportBounds.top);
      _DrawPainter.paintStrokes(canvas, _strokes, null);
      final picture = recorder.endRecording();
      final img = await picture.toImage(
        size.width.toInt(),
        size.height.toInt(),
      );
      final byteData = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      picture.dispose();
      if (byteData == null) return null;
      final base64 = base64Encode(byteData.buffer.asUint8List());
      return 'data:image/png;base64,$base64';
    } catch (_) {
      return null;
    }
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 800), _persist);
  }

  Future<void> _flushPendingSave() async {
    final hadPendingSave = _saveTimer?.isActive ?? false;
    _saveTimer?.cancel();
    if (!hadPendingSave) return;
    await _persist();
  }

  Future<void> _persist() async {
    await _persistForKey(
      widget.patientId,
      widget.tabKey,
      widget.pageNumber,
      independentPage: widget.independentPage,
    );
  }

  // ----- Gesture handlers -----

  Offset _localPoint(Offset global) {
    final box =
        (kIsWeb ? _webViewportKey : _drawAreaKey).currentContext
                ?.findRenderObject()
            as RenderBox?;
    if (box == null) return global;
    final local = box.globalToLocal(global);
    return kIsWeb ? _viewportController.toScene(local) : local;
  }

  void _startStrokeAt(Offset pt) {
    // Couleur et taille dépendent de l'outil.
    int colorForStroke;
    double sizeForStroke;
    switch (_tool) {
      case PlanTool.eraser:
        colorForStroke = 0x00000000;
        // Épaisseur propre à la gomme (modifiable via son popover).
        sizeForStroke = _penSize;
        break;
      case PlanTool.highlighter:
        // 35% d'opacité → effet fluo par-dessus le contenu existant.
        // Épaisseur propre au surligneur, pas de multiplicateur : la
        // valeur par défaut est plus élevée que le crayon.
        colorForStroke = (_highlighterColor & 0x00FFFFFF) | 0x59000000;
        sizeForStroke = _penSize;
        break;
      case PlanTool.wall:
        // Mur (legacy) : épaisseur multipliée, noir plein. L'outil
        // mur a été retiré de la toolbar mais le case reste pour
        // compat avec les plans anciens.
        colorForStroke = 0xFF0F172A;
        sizeForStroke = (_penSize * 3).clamp(6, 24);
        break;
      default:
        colorForStroke = _penColor;
        sizeForStroke = _penSize;
    }
    final stroke = _PlanStroke(
      tool: _tool,
      color: colorForStroke,
      size: sizeForStroke,
      points: [pt],
    );
    setState(() => _current = stroke);
  }

  /// Outils "tracé libre" qui accumulent des points pendant le drag.
  /// Tous les autres (line/rect/symboles architecturaux) conservent un
  /// couple [start, current] pour dessiner la forme dynamiquement.
  static const _freehandTools = {
    PlanTool.pen,
    PlanTool.highlighter,
    PlanTool.eraser,
  };

  void _updateStrokeAt(Offset pt) {
    final cur = _current;
    if (cur == null) return;
    setState(() {
      if (_freehandTools.contains(cur.tool)) {
        final previous = cur.points.last;
        if ((pt - previous).distanceSquared >= 0.16) {
          cur.points.add(pt);
        }
      } else {
        // Shape/symbole : toujours [start, current]
        if (cur.points.length < 2) {
          cur.points.add(pt);
        } else {
          cur.points[1] = pt;
        }
      }
    });
  }

  void _finishCurrentStroke() {
    final cur = _current;
    if (cur == null) return;
    if (!_freehandTools.contains(cur.tool) &&
        (cur.points.length < 2 ||
            (cur.points[1] - cur.points[0]).distance < 8)) {
      setState(() => _current = null);
      return;
    }
    if (_freehandTools.contains(cur.tool) && cur.points.length < 2) {
      // Ensure a dot renders by duplicating the point
      cur.points.add(cur.points.first.translate(0.1, 0));
    }
    if (_symbolTools.contains(cur.tool)) {
      final bounds = Rect.fromPoints(cur.points[0], cur.points[1]);
      cur.points[0] = bounds.center;
      cur.points[1] = bounds.bottomRight;
    }

    if (cur.tool == PlanTool.eraser) {
      final pending = _erasuresForTargets(_strokes, cur);
      if (pending.isEmpty) {
        setState(() => _current = null);
        return;
      }
      _pushUndo();
      setState(() {
        for (final item in pending) {
          item.stroke.erasures.add(item.erasure);
        }
        _current = null;
        _selectedIndex = -1;
        _editingMode = false;
      });
      _scheduleSave();
      return;
    }

    _pushUndo();
    setState(() {
      _strokes.add(cur);
      _current = null;
      _selectedIndex = -1;
      _editingMode = false;
    });
    _scheduleSave();
  }

  // ----- Actions -----

  void _clearAll() async {
    final confirmed = await showAppDestructiveConfirmation(
      context: context,
      title: 'Effacer le plan ?',
      message: 'Toutes les annotations seront supprimées définitivement.',
      confirmLabel: 'Effacer',
      icon: LucideIcons.eraser,
    );
    if (confirmed != true) return;
    _pushUndo();
    setState(() {
      _strokes.clear();
      _current = null;
    });
    _scheduleSave();
  }

  Future<void> _downloadPng() async {
    final box = _drawAreaKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final exportBounds = kIsWeb
        ? (_planContentBounds() ?? (Offset.zero & _canvasSize)).inflate(24)
        : Offset.zero & box.size;
    final rasterScale = math.min(1.0, 4096 / exportBounds.longestSide);
    final size = exportBounds.size * rasterScale;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);

    // Background white
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white,
    );

    // Quadrillage simple + strokes.
    canvas.scale(rasterScale);
    _GridPainter().paint(canvas, exportBounds.size);
    canvas.translate(-exportBounds.left, -exportBounds.top);
    _DrawPainter.paintStrokes(canvas, _strokes, null);

    final picture = recorder.endRecording();
    final img = await picture.toImage(size.width.toInt(), size.height.toInt());
    final byteData = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    picture.dispose();
    if (byteData == null) return;
    final bytes = byteData.buffer.asUint8List();

    try {
      final dir = await getApplicationDocumentsDirectory();
      final outPath = p.join(
        dir.path,
        'plan-visite-${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await File(outPath).writeAsBytes(bytes);
      if (!mounted) return;

      // Let user pick an export location (on web this triggers download)
      try {
        final savedPath = await FilePicker.platform.saveFile(
          dialogTitle: 'Enregistrer le plan',
          fileName: p.basename(outPath),
          bytes: bytes,
        );
        if (savedPath == null) {
          _showSnack('Plan exporté dans ${p.basename(outPath)}');
        } else {
          _showSnack('Plan exporté.');
        }
      } catch (_) {
        _showSnack('Plan exporté dans ${p.basename(outPath)}');
      }
    } catch (err) {
      _showSnack('Export impossible: $err');
    }
  }

  // ---------------------------------------------------------------------
  // Hit testing & handles autour du symbole sélectionné.
  // ---------------------------------------------------------------------

  /// Convertit un point local canvas en coordonnée LOCALE du symbole
  /// (pré-rotation) — utile pour tester l'intersection avec le bounds
  /// non tourné ou les poignées.
  Offset _toSymbolLocal(_PlanStroke s, Offset p) {
    final c = s.points.first;
    final v = p - c;
    final cos = math.cos(-s.rotation);
    final sin = math.sin(-s.rotation);
    return Offset(v.dx * cos - v.dy * sin, v.dx * sin + v.dy * cos) + c;
  }

  Offset _rotateVector(Offset v, double angle) {
    final cos = math.cos(angle);
    final sin = math.sin(angle);
    return Offset(v.dx * cos - v.dy * sin, v.dx * sin + v.dy * cos);
  }

  _SymbolHandle? _handleAt(_PlanStroke s, Offset globalCanvasPoint) {
    final local = _toSymbolLocal(s, globalCanvasPoint);
    final bounds = s.symbolLocalBounds;
    if (bounds == null) return null;
    // Déplacer est l'action PRIMAIRE : si le doigt est clairement dans
    // l'intérieur du symbole, on court-circuite tout test de poignée et
    // on prend direct le body drag. Évite que les poignées ne mangent
    // la zone centrale et rendent le déplacement impossible.
    final innerMargin = math.min(
      16.0,
      math.min(bounds.width, bounds.height) / 3.0,
    );
    final inner = bounds.deflate(innerMargin);
    if (!inner.isEmpty && inner.contains(local)) {
      return _SymbolHandle.body;
    }
    // Hitbox resserrée : les poignées sont plus petites (visuellement
    // et tactilement) pour ne pas concurrencer le body drag près des
    // bords.
    const cornerHit = 18.0;
    const midHit = 14.0;
    const rotateHit = 20.0;
    // Les coins ont priorité sur les milieux d'arête (le coin couvre
    // géométriquement la fin de l'arête → on teste les coins d'abord).
    if ((local - bounds.topLeft).distance < cornerHit) {
      return _SymbolHandle.topLeft;
    }
    if ((local - bounds.topRight).distance < cornerHit) {
      return _SymbolHandle.topRight;
    }
    if ((local - bounds.bottomLeft).distance < cornerHit) {
      return _SymbolHandle.bottomLeft;
    }
    if ((local - bounds.bottomRight).distance < cornerHit) {
      return _SymbolHandle.bottomRight;
    }
    // Milieux d'arête (resize 1D).
    final topMid = Offset(bounds.center.dx, bounds.top);
    final bottomMid = Offset(bounds.center.dx, bounds.bottom);
    final leftMid = Offset(bounds.left, bounds.center.dy);
    final rightMid = Offset(bounds.right, bounds.center.dy);
    if ((local - topMid).distance < midHit) return _SymbolHandle.topMid;
    if ((local - bottomMid).distance < midHit) {
      return _SymbolHandle.bottomMid;
    }
    if ((local - leftMid).distance < midHit) return _SymbolHandle.leftMid;
    if ((local - rightMid).distance < midHit) {
      return _SymbolHandle.rightMid;
    }
    // Flèche de rotation au-dessus du bord haut, à `rotateOffset` px.
    const rotateOffset = 52.0;
    final rotateLocal = Offset(bounds.center.dx, bounds.top - rotateOffset);
    if ((local - rotateLocal).distance < rotateHit) {
      return _SymbolHandle.rotate;
    }
    if (bounds.contains(local)) return _SymbolHandle.body;
    return null;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  // ----- Build -----

  @override
  Widget build(BuildContext context) {
    // Le canvas prend toute la place. Les outils génériques restent dans
    // le dock bas, les symboles flottent en haut-gauche et la pagination
    // en haut-droite.
    return Stack(
      children: [
        Positioned.fill(child: _buildCanvas()),
        Positioned(top: 16, left: 16, child: _buildSymbolOverlayTools()),
        if (_showWindowTypeBundle)
          Positioned(
            top: 86,
            left: 16,
            child: TapRegion(
              groupId: _windowTypeTapRegion,
              child: _buildWindowTypeBundle(),
            ),
          ),
        Positioned(top: 16, right: 16, child: _buildPaginationOverlayTools()),
        if (_showEraserSizeGauge)
          Positioned(
            left: 0,
            right: 0,
            bottom: 80,
            child: Center(
              child: TapRegion(
                groupId: _eraserSizeTapRegion,
                child: _buildEraserSizePopover(),
              ),
            ),
          ),
        if (_showHighlighterSizeGauge)
          Positioned(
            left: 0,
            right: 0,
            bottom: 80,
            child: Center(
              child: TapRegion(
                groupId: _highlighterSizeTapRegion,
                child: _buildHighlighterSizePopover(),
              ),
            ),
          ),
        if (_showColorPalette)
          Positioned(
            left: 0,
            right: 0,
            bottom: 92,
            child: Center(
              child: TapRegion(
                groupId: _colorPaletteTapRegion,
                onTapOutside: (_) => _hideColorPalette(),
                child: _buildColorPalettePopover(),
              ),
            ),
          ),
        Positioned(left: 0, right: 0, bottom: 16, child: _buildToolbarDock()),
      ],
    );
  }

  Widget _buildToolbarDock() {
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(999),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.06),
              blurRadius: 14,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: _buildPlanToolbar(),
        ),
      ),
    );
  }

  /// Toolbar principale. Ordre :
  ///   [Crayon][Gomme][Surligneur][Ligne] [Couleur]
  ///   [Undo][Redo][Effacer tout]
  /// Style volontairement aligné sur la barre Mesures (NotesWidget) :
  /// pill blanc, boutons 36×36, actif violet clair, icônes ink-700.
  Widget _buildPlanToolbar() {
    final buttons = <Widget>[
      _toolBtn(PlanTool.hand, LucideIcons.hand, 'Déplacer le plan'),
      if (kIsWeb)
        _iconBtn(
          icon: LucideIcons.maximize,
          tooltip: 'Recentrer le plan',
          onTap: _loaded ? _fitPlanToViewport : null,
        ),
      _toolBtn(PlanTool.pen, LucideIcons.pencil, 'Crayon'),
      _eraserToolBtn(),
      _highlighterToolBtn(),
      _toolBtn(PlanTool.line, LucideIcons.minus, 'Ligne'),
      _buildActiveColorDot(),
      _iconBtn(
        icon: LucideIcons.undo2,
        tooltip: 'Annuler',
        onTap: _undoStack.isEmpty ? null : _undo,
      ),
      _iconBtn(
        icon: LucideIcons.redo2,
        tooltip: 'Rétablir',
        onTap: _redoStack.isEmpty ? null : _redo,
      ),
      _iconBtn(
        icon: LucideIcons.x,
        tooltip: 'Effacer tout le plan',
        onTap: _strokes.isEmpty ? null : _clearAll,
        activeColor: const Color(0xFFB4232F),
        backgroundColor: const Color(0xFFFFE4E6),
      ),
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < buttons.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          buttons[i],
        ],
      ],
    );
  }

  Widget _buildSymbolOverlayTools() {
    // Espacement légèrement resserré pour que le dernier équipement
    // (Lavabo) reste entièrement hors de la barre des scénarios.
    return _buildOverlayDock(_symbolButtons(), gap: 12);
  }

  Widget _buildPaginationOverlayTools() {
    if (widget.currentPage == null || widget.totalPages == null) {
      return const SizedBox.shrink();
    }
    return _buildOverlayDock([
      _iconBtn(
        icon: LucideIcons.chevronLeft,
        tooltip: 'Page précédente',
        onTap: (widget.currentPage! > 0) ? widget.onPrevPage : null,
      ),
      _buildPageCounter(),
      _iconBtn(
        icon: LucideIcons.chevronRight,
        tooltip: 'Page suivante',
        onTap: (widget.currentPage! < widget.totalPages! - 1)
            ? widget.onNextPage
            : null,
      ),
      _buildMoreMenu(),
    ]);
  }

  Widget _buildOverlayDock(List<Widget> buttons, {double gap = 18}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < buttons.length; i++) ...[
              if (i > 0) SizedBox(width: gap),
              buttons[i],
            ],
          ],
        ),
      ),
    );
  }

  List<Widget> _symbolButtons() {
    return [
      _windowBundleButton(),
      _symbolInsertBtn(
        PlanTool.rect,
        const Icon(Icons.crop_square, size: 20, color: _kToolbarIcon),
        'Rectangle',
      ),
      _symbolInsertBtn(
        PlanTool.door,
        Icon(LucideIcons.doorClosed, size: 18, color: _kToolbarIcon),
        'Porte',
      ),
      _symbolInsertBtn(
        PlanTool.toilet,
        ToiletPictogram(size: 18, color: _kToolbarIcon),
        'WC',
      ),
      _symbolInsertBtn(
        PlanTool.shower,
        Icon(LucideIcons.showerHead, size: 18, color: _kToolbarIcon),
        'Douche',
      ),
      _symbolInsertBtn(
        PlanTool.bath,
        Icon(LucideIcons.bath, size: 18, color: _kToolbarIcon),
        'Baignoire',
      ),
      _symbolInsertBtn(
        PlanTool.sink,
        Icon(LucideIcons.droplets, size: 18, color: _kToolbarIcon),
        'Lavabo',
      ),
    ];
  }

  Widget _buildPageCounter() {
    return SizedBox(
      height: 36,
      child: Center(
        child: Text(
          '${widget.currentPage! + 1}/${widget.totalPages}',
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
            color: _kToolbarIcon,
          ),
        ),
      ),
    );
  }

  Widget _windowBundleButton() {
    return TapRegion(
      groupId: _windowTypeTapRegion,
      onTapOutside: (_) => _hideWindowTypeBundle(),
      child: _symbolButtonShell(
        iconChild: Icon(LucideIcons.columns, size: 18, color: _kToolbarIcon),
        tooltip: 'Choisir une fenêtre',
        active:
            _tool == PlanTool.window ||
            _tool == PlanTool.windowDouble ||
            _showWindowTypeBundle,
        onTap: () {
          setState(() {
            _showWindowTypeBundle = !_showWindowTypeBundle;
            _showEraserSizeGauge = false;
            _showHighlighterSizeGauge = false;
            _showColorPalette = false;
          });
        },
      ),
    );
  }

  void _hideWindowTypeBundle() {
    if (!_showWindowTypeBundle || !mounted) return;
    setState(() => _showWindowTypeBundle = false);
  }

  Widget _buildWindowTypeBundle() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 14,
            offset: const Offset(0, 4),
            spreadRadius: -4,
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _windowTypeChoice(
            tool: PlanTool.window,
            label: 'Simple',
            icon: Icons.looks_one,
          ),
          const SizedBox(width: 8),
          _windowTypeChoice(
            tool: PlanTool.windowDouble,
            label: 'Double',
            icon: Icons.looks_two,
          ),
        ],
      ),
    );
  }

  Widget _windowTypeChoice({
    required PlanTool tool,
    required String label,
    required IconData icon,
  }) {
    return Tooltip(
      message: 'Tracer : fenêtre $label',
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () {
          _setTool(tool);
          _hideWindowTypeBundle();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: _kToolbarActiveBg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: _kToolbarActiveText),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: _kToolbarActiveText,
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

  /// Menu "trois points verticaux" avec téléchargement, ajout/
  /// suppression de page et effacement complet du plan.
  Widget _buildMoreMenu() {
    return SizedBox(
      width: 36,
      height: 36,
      child: PopupMenuButton<String>(
        tooltip: 'Plus d\'actions',
        padding: EdgeInsets.zero,
        icon: const Icon(LucideIcons.moreVertical, size: 18),
        color: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        constraints: const BoxConstraints(minWidth: 320, maxWidth: 360),
        onSelected: (v) {
          switch (v) {
            case 'download':
              _downloadPng();
              break;
            case 'addPage':
              widget.onAddPage?.call();
              break;
            case 'duplicatePage':
              widget.onDuplicatePage?.call();
              break;
            case 'deletePage':
              widget.onDeletePage?.call();
              break;
          }
        },
        itemBuilder: (ctx) => [
          const PopupMenuItem(
            value: 'download',
            child: Row(
              children: [
                Icon(LucideIcons.download, size: 16, color: Color(0xFF2B323A)),
                SizedBox(width: 10),
                Text('Télécharger le plan'),
              ],
            ),
          ),
          if (widget.onAddPage != null)
            const PopupMenuItem(
              value: 'addPage',
              child: Row(
                children: [
                  Icon(
                    LucideIcons.filePlus,
                    size: 16,
                    color: Color(0xFF2B323A),
                  ),
                  SizedBox(width: 10),
                  Text('Ajouter une page vide'),
                ],
              ),
            ),
          if (widget.onDuplicatePage != null)
            const PopupMenuItem(
              value: 'duplicatePage',
              child: Row(
                children: [
                  Icon(LucideIcons.copy, size: 16, color: Color(0xFF2B323A)),
                  SizedBox(width: 10),
                  Text('Dupliquer cette page'),
                ],
              ),
            ),
          if (widget.onDeletePage == null &&
              widget.deletionUnavailableReason != null)
            PopupMenuItem(
              enabled: false,
              child: Text(widget.deletionUnavailableReason!),
            ),
          if (widget.onDeletePage != null && (widget.totalPages ?? 1) > 1)
            const PopupMenuItem(
              value: 'deletePage',
              child: Row(
                children: [
                  Icon(LucideIcons.fileX, size: 16, color: Color(0xFFB91C1C)),
                  SizedBox(width: 10),
                  Text(
                    'Supprimer cette page',
                    style: TextStyle(color: Color(0xFFB91C1C)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Cercle coloré unique affichant la couleur courante. Tap ouvre le
  /// popover au-dessus de la toolbar, comme dans la note Mesures.
  final GlobalKey _colorDotKey = GlobalKey();
  Widget _buildActiveColorDot() {
    final disabled = _tool == PlanTool.eraser;
    final activeColor = _tool == PlanTool.highlighter
        ? _highlighterColor
        : _penColor;
    return TapRegion(
      groupId: _colorPaletteTapRegion,
      child: Tooltip(
        message: 'Changer la couleur',
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          child: InkWell(
            key: _colorDotKey,
            onTap: _openColorPresetMenu,
            borderRadius: BorderRadius.circular(999),
            hoverColor: disabled ? Colors.transparent : _kToolbarHoverBg,
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: _showColorPalette && !disabled
                    ? _kToolbarActiveBg
                    : Colors.transparent,
                shape: BoxShape.circle,
              ),
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  Icon(
                    LucideIcons.palette,
                    size: 18,
                    color: disabled
                        ? const Color(0xFFB9C0C7)
                        : (_showColorPalette
                              ? _kToolbarActiveText
                              : _kToolbarIcon),
                  ),
                  Positioned(
                    top: 3,
                    right: 3,
                    child: Opacity(
                      opacity: disabled ? 0.35 : 1,
                      child: Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          color: Color(activeColor),
                          shape: BoxShape.circle,
                        ),
                      ),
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

  Future<void> _openColorPresetMenu() async {
    if (_tool == PlanTool.eraser) return;
    setState(() {
      _showColorPalette = !_showColorPalette;
      _showEraserSizeGauge = false;
      _showHighlighterSizeGauge = false;
      _showWindowTypeBundle = false;
    });
  }

  void _hideColorPalette() {
    if (!_showColorPalette || !mounted) return;
    setState(() => _showColorPalette = false);
  }

  Widget _buildColorPalettePopover() {
    final activeColor = _tool == PlanTool.highlighter
        ? _highlighterColor
        : _penColor;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 14,
            offset: const Offset(0, 4),
            spreadRadius: -4,
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final preset in _colorPresets)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: _PlanPaletteSwatch(
                color: Color(preset),
                isActive: preset == activeColor,
                onTap: () => setState(() {
                  if (_tool == PlanTool.highlighter) {
                    _highlighterColor = preset;
                  } else {
                    _penColor = preset;
                  }
                  _showColorPalette = false;
                }),
              ),
            ),
        ],
      ),
    );
  }

  /// Bouton icône compact (tooltip inline). [activeColor] permet
  /// d'afficher un accent couleur (ex: corbeille rouge).
  Widget _iconBtn({
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    Color? activeColor,
    Color? backgroundColor,
  }) {
    final enabled = onTap != null;
    final enabledColor = activeColor ?? _kToolbarIcon;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          hoverColor: backgroundColor == null
              ? _kToolbarHoverBg
              : Colors.transparent,
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: backgroundColor ?? Colors.transparent,
              shape: BoxShape.circle,
            ),
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              child: Icon(icon, size: 18, color: enabledColor),
            ),
          ),
        ),
      ),
    );
  }

  Widget _toolBtn(PlanTool tool, IconData icon, String label) {
    // Bouton rond (cercle plein quand l'outil est actif), tooltip au
    // survol. Les tailles de tracé sont fixes pour rester cohérentes
    // avec les autres barres d'outils.
    final active = _tool == tool;
    return Tooltip(
      message: label,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          onTap: () => _setTool(tool),
          customBorder: const CircleBorder(),
          hoverColor: active ? Colors.transparent : _kToolbarHoverBg,
          splashColor: Colors.transparent,
          highlightColor: Colors.transparent,
          focusColor: Colors.transparent,
          child: Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? _kToolbarActiveBg : Colors.transparent,
              shape: BoxShape.circle,
            ),
            child: Icon(
              icon,
              size: 18,
              color: active ? _kToolbarActiveText : _kToolbarIcon,
            ),
          ),
        ),
      ),
    );
  }

  Widget _eraserToolBtn() {
    return TapRegion(
      groupId: _eraserSizeTapRegion,
      onTapOutside: (_) => _hideEraserSizeGauge(),
      child: _toolBtn(PlanTool.eraser, LucideIcons.eraser, 'Gomme'),
    );
  }

  PlanTool _defaultPreviousToolFor(PlanTool current) {
    if (current == PlanTool.eraser) return PlanTool.pen;
    if (current == PlanTool.pen) return PlanTool.eraser;
    return PlanTool.pen;
  }

  void _swapToPreviousTool() {
    final target = _previousTool == _tool
        ? _defaultPreviousToolFor(_tool)
        : _previousTool;
    _setTool(target);
  }

  void _setTool(PlanTool tool, {bool trackPrevious = true}) {
    if (tool == _tool) {
      setState(() {
        _showEraserSizeGauge = tool == PlanTool.eraser;
        _showHighlighterSizeGauge = tool == PlanTool.highlighter;
        _showColorPalette = false;
        _showWindowTypeBundle = false;
      });
      return;
    }
    setState(() {
      if (trackPrevious) _previousTool = _tool;
      _tool = tool;
      _selectedIndex = -1;
      _editingMode = false;
      _activeHandle = null;
      _showEraserSizeGauge = tool == PlanTool.eraser;
      _showHighlighterSizeGauge = tool == PlanTool.highlighter;
      _showColorPalette = false;
      _showWindowTypeBundle = false;
    });
  }

  Widget _highlighterToolBtn() {
    return TapRegion(
      groupId: _highlighterSizeTapRegion,
      onTapOutside: (_) => _hideHighlighterSizeGauge(),
      child: _toolBtn(
        PlanTool.highlighter,
        LucideIcons.highlighter,
        'Surligneur',
      ),
    );
  }

  void _hideEraserSizeGauge() {
    if (!_showEraserSizeGauge || !mounted) return;
    setState(() => _showEraserSizeGauge = false);
  }

  void _hideHighlighterSizeGauge() {
    if (!_showHighlighterSizeGauge || !mounted) return;
    setState(() => _showHighlighterSizeGauge = false);
  }

  Widget _buildEraserSizePopover() {
    return _buildSizePopover(
      presets: _kEraserSizePresets,
      selectedSize: _eraserSize,
      onSelected: (size) => setState(() => _eraserSize = size),
      toolLabel: 'Gomme',
    );
  }

  Widget _buildHighlighterSizePopover() {
    return _buildSizePopover(
      presets: _kHighlighterSizePresets,
      selectedSize: _highlighterSize,
      onSelected: (size) => setState(() => _highlighterSize = size),
      toolLabel: 'Surligneur',
    );
  }

  Widget _buildSizePopover({
    required List<double> presets,
    required double selectedSize,
    required ValueChanged<double> onSelected,
    required String toolLabel,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 14,
            offset: const Offset(0, 4),
            spreadRadius: -4,
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < presets.length; i++) ...[
            if (i > 0) const SizedBox(width: 10),
            _sizeDot(
              size: presets[i],
              selectedSize: selectedSize,
              onSelected: onSelected,
              toolLabel: toolLabel,
              visualDiameter: switch (i) {
                0 => 8.0,
                1 => 12.0,
                _ => 16.0,
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _sizeDot({
    required double size,
    required double selectedSize,
    required ValueChanged<double> onSelected,
    required String toolLabel,
    required double visualDiameter,
  }) {
    final selected = (selectedSize - size).abs() < 0.1;
    return Tooltip(
      message: switch (visualDiameter.round()) {
        8 => '$toolLabel fin',
        12 => '$toolLabel moyen',
        _ => '$toolLabel large',
      },
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: () => onSelected(size),
          child: SizedBox(
            width: 30,
            height: 30,
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOut,
                width: selected ? visualDiameter + 8 : visualDiameter,
                height: selected ? visualDiameter + 8 : visualDiameter,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected ? _kToolbarActiveBg : Colors.transparent,
                  border: selected
                      ? Border.all(color: _kToolbarActiveText, width: 1.5)
                      : null,
                ),
                child: Center(
                  child: Container(
                    width: visualDiameter,
                    height: visualDiameter,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: _kToolbarActiveText,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Sélectionne un outil ; l'équipement apparaît après un tracé.
  Widget _symbolInsertBtn(PlanTool tool, Widget iconChild, String label) {
    return _symbolButtonShell(
      iconChild: iconChild,
      tooltip: 'Tracer : $label',
      onTap: () => _setTool(tool),
      active: _tool == tool,
    );
  }

  Widget _symbolButtonShell({
    required Widget iconChild,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active ? _kToolbarActiveBg : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          hoverColor: _kToolbarHoverBg,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Center(child: iconChild),
          ),
        ),
      ),
    );
  }

  Rect? _planContentBounds() {
    Rect? content;
    for (final stroke in _strokes) {
      if (stroke.points.isEmpty || stroke.tool == PlanTool.eraser) continue;
      Rect bounds;
      final symbol = stroke.symbolLocalBounds;
      if (symbol != null) {
        final cos = math.cos(stroke.rotation).abs();
        final sin = math.sin(stroke.rotation).abs();
        bounds = Rect.fromCenter(
          center: symbol.center,
          width: symbol.width * cos + symbol.height * sin,
          height: symbol.width * sin + symbol.height * cos,
        );
      } else {
        bounds = Rect.fromPoints(stroke.points.first, stroke.points.first);
        for (final point in stroke.points.skip(1)) {
          bounds = bounds.expandToInclude(Rect.fromPoints(point, point));
        }
      }
      bounds = bounds.inflate(stroke.size / 2 + 8);
      content = content == null ? bounds : content.expandToInclude(bounds);
    }
    return content;
  }

  void _fitPlanToViewport() {
    if (!kIsWeb || !_loaded || _viewportSize.isEmpty) return;
    _viewportController.value = fitPlanViewport(
      viewport: _viewportSize,
      canvas: _canvasSize,
      contentBounds: _planContentBounds(),
    );
  }

  Widget _buildCanvas() {
    if (_loaded && !_editableDrawing) {
      return const Center(child: Text('Plan ancien conservé en lecture seule'));
    }
    if (!_loaded) {
      return const Center(child: CircularProgressIndicator());
    }
    return Container(
      decoration: const BoxDecoration(color: Colors.white),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          // A plan drawn on a larger screen must remain fully reachable/exportable.
          var contentRight = 0.0;
          var contentBottom = 0.0;
          for (final stroke in _strokes) {
            for (final point in stroke.points) {
              contentRight = math.max(contentRight, point.dx + 100);
              contentBottom = math.max(contentBottom, point.dy + 100);
            }
            final bounds = stroke.symbolLocalBounds;
            if (bounds != null) {
              final radius =
                  math.sqrt(
                    bounds.width * bounds.width + bounds.height * bounds.height,
                  ) /
                  2;
              contentRight = math.max(
                contentRight,
                bounds.center.dx + radius + 100,
              );
              contentBottom = math.max(
                contentBottom,
                bounds.center.dy + radius + 100,
              );
            }
          }
          final width = math.max(
            contentRight,
            math.max(1600.0, constraints.maxWidth + 600),
          );
          final height = math.max(
            contentBottom,
            math.max(1200.0, constraints.maxHeight + 600),
          );
          // Keep the whole viewport on the gridded canvas, including at
          // maximum zoom-out. A boundary margin exposes blank space around it.
          final minScale = math.max(
            constraints.maxWidth / width,
            constraints.maxHeight / height,
          );
          final viewportSize = Size(
            constraints.maxWidth,
            constraints.maxHeight,
          );
          _canvasSize = Size(width, height);
          if (kIsWeb && (!_viewportCentered || _viewportSize != viewportSize)) {
            final previousSize = _viewportSize;
            final saved = widget.controller?._viewports[_viewportKey]?.clone();
            final initial = !_viewportCentered;
            _viewportCentered = true;
            _viewportSize = viewportSize;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || _viewportSize != viewportSize) return;
              if (initial) {
                if (saved != null) {
                  _viewportController.value = saved;
                } else {
                  _fitPlanToViewport();
                }
              } else {
                final matrix = _viewportController.value.clone();
                matrix.setEntry(
                  0,
                  3,
                  matrix.entry(0, 3) +
                      (viewportSize.width - previousSize.width) / 2,
                );
                matrix.setEntry(
                  1,
                  3,
                  matrix.entry(1, 3) +
                      (viewportSize.height - previousSize.height) / 2,
                );
                _viewportController.value = matrix;
              }
            });
          }
          if (kIsWeb) return _buildInfiniteWebCanvas(viewportSize);
          if (!kIsWeb && !_viewportCentered) {
            _viewportCentered = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _viewportController.value = Matrix4.identity()
                ..setTranslationRaw(
                  -(width - constraints.maxWidth) / 2,
                  -(height - constraints.maxHeight) / 2,
                  0,
                );
            });
          }
          return InteractiveViewer(
            transformationController: _viewportController,
            constrained: false,
            panEnabled: _tool == PlanTool.hand,
            scaleEnabled:
                _activeCanvasPointerKind == null ||
                !_isStylusPointer(_activeCanvasPointerKind!),
            minScale: kIsWeb
                ? math.min(
                    0.01,
                    fitPlanViewport(
                      viewport: viewportSize,
                      canvas: _canvasSize,
                      contentBounds: _planContentBounds(),
                    ).getMaxScaleOnAxis(),
                  )
                : minScale,
            maxScale: 4,
            boundaryMargin: kIsWeb
                ? const EdgeInsets.all(double.infinity)
                : EdgeInsets.zero,
            child: SizedBox(
              width: width,
              height: height,
              child: Stack(
                children: [
                  // Grid + ruler overlay (non-interactive)
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _GridPainter(),
                      child: const SizedBox.expand(),
                    ),
                  ),
                  // Draw area — remplit tout le canvas.
                  Positioned.fill(
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: _onCanvasPointerDown,
                      onPointerMove: _onCanvasPointerMove,
                      onPointerUp: _onCanvasPointerUp,
                      onPointerCancel: _onCanvasPointerCancel,
                      child: MouseRegion(
                        cursor: _tool == PlanTool.hand
                            ? SystemMouseCursors.grab
                            : _tool == PlanTool.eraser
                            ? SystemMouseCursors.cell
                            : SystemMouseCursors.precise,
                        child: CustomPaint(
                          key: _drawAreaKey,
                          painter: _DrawPainter(
                            strokes: _strokes,
                            currentStroke: _current,
                          ),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                  // Overlay des poignées + boutons flottants : UNIQUEMENT
                  // en mode édition (après un tap explicite sur l'élément).
                  // Un drag direct sur un symbole reste un tracé normal :
                  // on peut écrire/surligner sur les équipements sans les
                  // déplacer par accident.
                  if (_editingMode &&
                      _selectedIndex >= 0 &&
                      _selectedIndex < _strokes.length)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: _HandlesPainter(
                            stroke: _strokes[_selectedIndex],
                          ),
                        ),
                      ),
                    ),
                  if (_editingMode &&
                      _selectedIndex >= 0 &&
                      _selectedIndex < _strokes.length &&
                      _symbolTools.contains(_strokes[_selectedIndex].tool))
                    _buildSelectedSymbolActions(),
                  // (Bouton "Supprimer la page" FAB retiré : l'option vit
                  // maintenant dans le menu "trois points" de la toolbar.)
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildInfiniteWebCanvas(Size size) {
    final selected =
        _editingMode && _selectedIndex >= 0 && _selectedIndex < _strokes.length
        ? _strokes[_selectedIndex]
        : null;
    return AnimatedBuilder(
      animation: _viewportController,
      builder: (context, _) => Stack(
        key: _webViewportKey,
        children: [
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _onCanvasPointerDown,
              onPointerMove: _onCanvasPointerMove,
              onPointerUp: _onCanvasPointerUp,
              onPointerCancel: _onCanvasPointerCancel,
              child: MouseRegion(
                cursor: _tool == PlanTool.hand
                    ? SystemMouseCursors.grab
                    : SystemMouseCursors.precise,
                child: InteractiveViewer(
                  transformationController: _viewportController,
                  constrained: false,
                  panEnabled: _tool == PlanTool.hand,
                  scaleEnabled:
                      _activeCanvasPointerKind == null ||
                      !_isStylusPointer(_activeCanvasPointerKind!),
                  minScale: .01,
                  maxScale: 4,
                  boundaryMargin: const EdgeInsets.all(double.infinity),
                  child: SizedBox(width: size.width, height: size.height),
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(
                key: _drawAreaKey,
                painter: _InfinitePlanPainter(
                  transform: _viewportController.value,
                  strokes: _strokes,
                  current: _current,
                  selected: selected,
                ),
              ),
            ),
          ),
          if (selected != null && _symbolTools.contains(selected.tool))
            _buildSelectedSymbolActions(),
        ],
      ),
    );
  }

  /// Place une petite barre d'actions (flip H / flip V / supprimer)
  /// au-dessus du coin haut-droit du symbole sélectionné. Suit la
  /// rotation du symbole pour rester "collé" à son coin visuel.
  Widget _buildSelectedSymbolActions() {
    final sel = _strokes[_selectedIndex];
    final bounds = sel.symbolLocalBounds;
    if (bounds == null) return const SizedBox.shrink();
    final center = sel.points.first;
    final localTR = Offset(bounds.right, bounds.top);
    final relative = localTR - center;
    final cos = math.cos(sel.rotation);
    final sin = math.sin(sel.rotation);
    final rotated = Offset(
      relative.dx * cos - relative.dy * sin,
      relative.dx * sin + relative.dy * cos,
    );
    final canvasPoint = kIsWeb
        ? MatrixUtils.transformPoint(
            _viewportController.value,
            center + rotated,
          )
        : center + rotated;
    // Barre horizontale : ~3 boutons de 30px + 2 gaps de 6px = ~106px,
    // on la place centrée au-dessus du coin.
    const barWidth = 108.0;
    final btnLeft = canvasPoint.dx - barWidth + 10;
    final btnTop = canvasPoint.dy - 42;
    return Positioned(
      left: btnLeft,
      top: btnTop,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _floatingAction(
            icon: LucideIcons.moveHorizontal,
            tooltip: 'Inverser gauche / droite',
            color: const Color(0xFF2B323A),
            bg: Colors.white,
            onTap: () {
              _pushUndo();
              setState(() => sel.flipX = !sel.flipX);
              _scheduleSave();
            },
          ),
          const SizedBox(width: 6),
          _floatingAction(
            icon: LucideIcons.moveVertical,
            tooltip: 'Inverser haut / bas',
            color: const Color(0xFF2B323A),
            bg: Colors.white,
            onTap: () {
              _pushUndo();
              setState(() => sel.flipY = !sel.flipY);
              _scheduleSave();
            },
          ),
          const SizedBox(width: 6),
          _floatingAction(
            icon: LucideIcons.trash2,
            tooltip: 'Supprimer',
            color: Colors.white,
            bg: Colors.red.shade600,
            onTap: _deleteSelectedSymbol,
          ),
        ],
      ),
    );
  }

  Widget _floatingAction({
    required IconData icon,
    required String tooltip,
    required Color color,
    required Color bg,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        shape: const CircleBorder(),
        elevation: 4,
        shadowColor: Colors.black26,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(icon, color: color, size: 16),
          ),
        ),
      ),
    );
  }

  void _deleteSelectedSymbol() {
    if (_selectedIndex < 0 || _selectedIndex >= _strokes.length) return;
    _pushUndo();
    setState(() {
      _strokes.removeAt(_selectedIndex);
      _selectedIndex = -1;
      _activeHandle = null;
    });
    _scheduleSave();
  }

  // ---------------------------------------------------------------------
  // Gestures routing — distingue tracé libre vs manipulation de symbole.
  // ---------------------------------------------------------------------

  /// Tap sur un symbole = entrée en MODE ÉDITION (poignées + boutons
  /// flottants visibles). Tap sur du vide = désélection. Un drag sur
  /// un symbole non sélectionné reste un tracé normal : la manipulation
  /// demande toujours ce premier clic explicite.
  int _symbolIndexAt(Offset pt, {double hitPadding = 0}) {
    // Si déjà en mode édition : tester si le tap est sur une poignée
    // (ne rien faire, le pan va gérer) ou dans le body → on garde
    // le mode édition. Tap ailleurs sur le même symbole → idem.
    for (var i = _strokes.length - 1; i >= 0; i--) {
      final s = _strokes[i];
      if (!_symbolTools.contains(s.tool)) continue;
      final bounds = s.symbolLocalBounds;
      if (bounds == null) continue;
      final local = _toSymbolLocal(s, pt);
      if (bounds.inflate(hitPadding).contains(local)) {
        return i;
      }
    }
    return -1;
  }

  bool _isSupportedCanvasPointer(PointerEvent event) {
    return event.kind == PointerDeviceKind.mouse ||
        event.kind == PointerDeviceKind.touch ||
        event.kind == PointerDeviceKind.stylus ||
        event.kind == PointerDeviceKind.invertedStylus;
  }

  bool _isStylusPointer(PointerDeviceKind kind) {
    return kind == PointerDeviceKind.stylus ||
        kind == PointerDeviceKind.invertedStylus;
  }

  void _onCanvasPointerDown(PointerDownEvent event) {
    if (!_editableDrawing || !_isSupportedCanvasPointer(event)) return;
    if (event.kind == PointerDeviceKind.touch) {
      if (_activeCanvasPointerKind != null &&
          _isStylusPointer(_activeCanvasPointerKind!)) {
        return;
      }
      _touchPointers.add(event.pointer);
      if (_touchPointers.length > 1) {
        _pinching = true;
        setState(_discardActiveCanvasGesture);
        return;
      }
    }
    if (_tool == PlanTool.hand || _pinching) return;
    if (_activeCanvasPointer != null) {
      // Le Pencil prend la priorité sur un contact tactile parasite
      // (paume/doigt) afin de ne jamais donner l'impression d'un stylet mort.
      if (!_isStylusPointer(event.kind) ||
          _isStylusPointer(_activeCanvasPointerKind!)) {
        return;
      }
      _discardActiveCanvasGesture();
    }

    final pt = _localPoint(event.position);
    _activeCanvasPointer = event.pointer;
    _activeCanvasPointerKind = event.kind;
    _canvasPointerDown = pt;
    _canvasPointerMoved = false;
    _canvasPointerDownSymbolIndex = _tool == PlanTool.eraser
        ? -1
        : _symbolIndexAt(pt, hitPadding: _kSymbolHitPadding);
    _canvasPointerMaxDistanceSquared = 0;

    // Mode édition : les poignées ont priorité (resize / rotation /
    // déplacement depuis le body).
    if (_tool != PlanTool.eraser && _selectedIndex >= 0 && _editingMode) {
      final sel = _strokes[_selectedIndex];
      final h = _handleAt(sel, pt);
      if (h != null) {
        _pushUndo();
        _activeHandle = h;
        _dragAnchor = pt;
        _dragInitialCenter = sel.points[0];
        _dragInitialCorner = sel.points[1];
        _dragInitialRotation = sel.rotation;
        return;
      }
    }
    _startStrokeAt(pt);
  }

  void _onCanvasPointerMove(PointerMoveEvent event) {
    if (_tool == PlanTool.hand || _pinching) return;
    if (_activeCanvasPointer != event.pointer) return;
    final down = _canvasPointerDown;
    if (down != null) {
      final distanceSquared =
          (_localPoint(event.position) - down).distanceSquared;
      if (distanceSquared > _canvasPointerMaxDistanceSquared) {
        _canvasPointerMaxDistanceSquared = distanceSquared;
      }
      if (distanceSquared >= 4) {
        _canvasPointerMoved = true;
      }
    }
    if (_activeHandle != null) {
      _updateSelectedSymbol(event.position);
      return;
    }
    _updateStrokeAt(_localPoint(event.position));
  }

  void _onCanvasPointerUp(PointerUpEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _touchPointers.remove(event.pointer);
    }
    if (_pinching) {
      if (_touchPointers.isEmpty) _pinching = false;
      return;
    }
    if (_tool == PlanTool.hand) return;
    if (_activeCanvasPointer != event.pointer) return;
    if (_activeHandle != null) {
      _finishSymbolGesture();
      _scheduleSave();
      _resetCanvasPointer();
      return;
    }

    // La gomme a toujours priorité sur la sélection/manipulation des
    // symboles. Un simple tap produit aussi un point de gomme.
    if (_tool == PlanTool.eraser) {
      _updateStrokeAt(_localPoint(event.position));
      _finishCurrentStroke();
      _resetCanvasPointer();
      return;
    }

    final down = _canvasPointerDown;
    if (down != null) {
      final distanceSquared =
          (_localPoint(event.position) - down).distanceSquared;
      if (distanceSquared > _canvasPointerMaxDistanceSquared) {
        _canvasPointerMaxDistanceSquared = distanceSquared;
      }
    }
    final isStableSymbolTap =
        _canvasPointerDownSymbolIndex >= 0 &&
        _canvasPointerMaxDistanceSquared <=
            _kSymbolTapTolerance * _kSymbolTapTolerance;
    final symbolIndex = isStableSymbolTap
        ? _canvasPointerDownSymbolIndex
        : _symbolIndexAt(_localPoint(event.position));
    if ((isStableSymbolTap || !_canvasPointerMoved) && symbolIndex >= 0) {
      setState(() {
        _current = null;
        _selectedIndex = symbolIndex;
        _editingMode = true;
      });
    } else if (!_canvasPointerMoved && _editingMode) {
      // Un tap hors du symbole quitte l'édition, comme auparavant.
      setState(() {
        _current = null;
        _selectedIndex = -1;
        _editingMode = false;
      });
    } else {
      _updateStrokeAt(_localPoint(event.position));
      _finishCurrentStroke();
    }
    _resetCanvasPointer();
  }

  void _onCanvasPointerCancel(PointerCancelEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      _touchPointers.remove(event.pointer);
    }
    if (_pinching) {
      if (_touchPointers.isEmpty) _pinching = false;
      return;
    }
    if (_tool == PlanTool.hand) return;
    if (_activeCanvasPointer != event.pointer) return;
    if (_activeHandle != null) {
      _finishSymbolGesture();
      _scheduleSave();
    } else if (_current != null) {
      _finishCurrentStroke();
    }
    _resetCanvasPointer();
  }

  void _finishSymbolGesture() {
    setState(() {
      _activeHandle = null;
      _dragAnchor = null;
      _dragInitialCenter = null;
      _dragInitialCorner = null;
      _dragInitialRotation = null;
    });
  }

  void _resetCanvasPointer() {
    _activeCanvasPointer = null;
    _activeCanvasPointerKind = null;
    _canvasPointerDown = null;
    _canvasPointerMoved = false;
    _canvasPointerDownSymbolIndex = -1;
    _canvasPointerMaxDistanceSquared = 0;
  }

  void _discardActiveCanvasGesture() {
    _current = null;
    _activeHandle = null;
    _dragAnchor = null;
    _dragInitialCenter = null;
    _dragInitialCorner = null;
    _dragInitialRotation = null;
    _resetCanvasPointer();
  }

  void _updateSelectedSymbol(Offset globalPoint) {
    final handle = _activeHandle;
    if (handle == null || _selectedIndex < 0) return;
    final sel = _strokes[_selectedIndex];
    final pt = _localPoint(globalPoint);
    final initCenter = _dragInitialCenter!;
    final initCorner = _dragInitialCorner!;
    final initRotation = _dragInitialRotation!;
    final anchor = _dragAnchor!;

    switch (handle) {
      case _SymbolHandle.body:
        // Déplacement : delta appliqué au centre ET au corner (pour
        // garder la taille constante).
        final delta = pt - anchor;
        setState(() {
          sel.points[0] = initCenter + delta;
          sel.points[1] = initCorner + delta;
        });
        break;
      case _SymbolHandle.rotate:
        // Nouvel angle = angle entre le centre et le curseur.
        final vec = pt - initCenter;
        // Décaler de 90° car la poignée rotation est au-dessus.
        var newAngle = math.atan2(vec.dy, vec.dx) + math.pi / 2;
        // Snap magnétique sur les multiples de 90° (0°, 90°, 180°, 270°).
        // Seuil 10° : à moins de 10° d'un angle droit, on "colle" dessus
        // pour que les murs/portes/fenêtres s'alignent parfaitement.
        const quarter = math.pi / 2;
        const snapTolerance = math.pi / 18; // 10°
        final nearestQuarter = (newAngle / quarter).round() * quarter;
        if ((newAngle - nearestQuarter).abs() < snapTolerance) {
          newAngle = nearestQuarter;
        }
        setState(() => sel.rotation = newAngle);
        break;
      case _SymbolHandle.topMid:
      case _SymbolHandle.bottomMid:
      case _SymbolHandle.leftMid:
      case _SymbolHandle.rightMid:
      case _SymbolHandle.topLeft:
      case _SymbolHandle.topRight:
      case _SymbolHandle.bottomLeft:
      case _SymbolHandle.bottomRight:
        _resizeSelectedSymbolFromHandle(
          sel: sel,
          handle: handle,
          pointer: pt,
          initCenter: initCenter,
          initCorner: initCorner,
          initRotation: initRotation,
        );
        break;
    }
  }

  void _resizeSelectedSymbolFromHandle({
    required _PlanStroke sel,
    required _SymbolHandle handle,
    required Offset pointer,
    required Offset initCenter,
    required Offset initCorner,
    required double initRotation,
  }) {
    const minSize = 16.0;
    final initHalfW = (initCorner.dx - initCenter.dx).abs().clamp(
      minSize / 2,
      2000.0,
    );
    final initHalfH = (initCorner.dy - initCenter.dy).abs().clamp(
      minSize / 2,
      2000.0,
    );

    // Repère local initial du symbole : les côtés/coins opposés restent
    // fixes dans ce repère, puis le nouveau centre est reconverti dans
    // le canvas. Ça garde l'ancrage visuel correct même si l'objet est
    // tourné.
    final pointerLocal = _rotateVector(pointer - initCenter, -initRotation);

    var left = -initHalfW;
    var right = initHalfW;
    var top = -initHalfH;
    var bottom = initHalfH;

    switch (handle) {
      case _SymbolHandle.leftMid:
        left = math.min(pointerLocal.dx, right - minSize);
        break;
      case _SymbolHandle.rightMid:
        right = math.max(pointerLocal.dx, left + minSize);
        break;
      case _SymbolHandle.topMid:
        top = math.min(pointerLocal.dy, bottom - minSize);
        break;
      case _SymbolHandle.bottomMid:
        bottom = math.max(pointerLocal.dy, top + minSize);
        break;
      case _SymbolHandle.topLeft:
        left = math.min(pointerLocal.dx, right - minSize);
        top = math.min(pointerLocal.dy, bottom - minSize);
        break;
      case _SymbolHandle.topRight:
        right = math.max(pointerLocal.dx, left + minSize);
        top = math.min(pointerLocal.dy, bottom - minSize);
        break;
      case _SymbolHandle.bottomLeft:
        left = math.min(pointerLocal.dx, right - minSize);
        bottom = math.max(pointerLocal.dy, top + minSize);
        break;
      case _SymbolHandle.bottomRight:
        right = math.max(pointerLocal.dx, left + minSize);
        bottom = math.max(pointerLocal.dy, top + minSize);
        break;
      case _SymbolHandle.body:
      case _SymbolHandle.rotate:
        return;
    }

    final localCenter = Offset((left + right) / 2, (top + bottom) / 2);
    final nextCenter = initCenter + _rotateVector(localCenter, initRotation);
    final nextHalfW = ((right - left) / 2).clamp(minSize / 2, 2000.0);
    final nextHalfH = ((bottom - top) / 2).clamp(minSize / 2, 2000.0);

    setState(() {
      sel.points[0] = nextCenter;
      sel.points[1] = nextCenter + Offset(nextHalfW, nextHalfH);
      sel.rotation = initRotation;
    });
  }
}

/// Identifie quelle poignée est active durant un drag (ou le corps).
/// - corners : redimensionnement ancré sur le coin opposé
/// - midpoints (topMid / …) : redimensionnement 1D sur un seul axe
/// - rotate : rotation libre (snap 90°)
/// - body : drag déplacement
enum _SymbolHandle {
  topLeft,
  topRight,
  bottomLeft,
  bottomRight,
  topMid,
  bottomMid,
  leftMid,
  rightMid,
  rotate,
  body,
}

/// Painter overlay qui dessine les 4 poignées de coin + la flèche de
/// rotation autour du symbole sélectionné.
class _HandlesPainter extends CustomPainter {
  _HandlesPainter({required this.stroke});
  final _PlanStroke stroke;

  // Taille visuelle des poignées. Réduite à 8px pour ne pas empiéter
  // sur la zone de drag du symbole — le déplacement est l'action
  // primaire, les poignées restent discrètes mais visibles.
  static const double _handleRadius = 8.0;
  static const double _rotateOffset = 52.0;
  static const Color _accent = Color(0xFF597E8D);

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = stroke.symbolLocalBounds;
    if (bounds == null) return;
    final center = stroke.points.first;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(stroke.rotation);
    canvas.translate(-center.dx, -center.dy);

    // Cadre fin en pointillés.
    final frame = Paint()
      ..color = _accent.withValues(alpha: 0.6)
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;
    canvas.drawRect(bounds, frame);

    // Ligne vers la poignée rotation.
    final rotateTop = Offset(bounds.center.dx, bounds.top - _rotateOffset);
    canvas.drawLine(Offset(bounds.center.dx, bounds.top), rotateTop, frame);

    // 4 coins (redimensionnement proportionnel).
    final handleFill = Paint()..color = _accent;
    final handleBorder = Paint()
      ..color = Colors.white
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    for (final pt in [
      bounds.topLeft,
      bounds.topRight,
      bounds.bottomLeft,
      bounds.bottomRight,
    ]) {
      canvas.drawCircle(pt, _handleRadius, handleFill);
      canvas.drawCircle(pt, _handleRadius, handleBorder);
    }
    // 4 milieux d'arête (redimensionnement 1D uniquement) : petits
    // rectangles discrets, plus petits que les coins pour marquer la
    // différence d'usage sans empiéter sur le body drag.
    final midHandles = <Offset>[
      Offset(bounds.center.dx, bounds.top), // topMid
      Offset(bounds.center.dx, bounds.bottom), // bottomMid
      Offset(bounds.left, bounds.center.dy), // leftMid
      Offset(bounds.right, bounds.center.dy), // rightMid
    ];
    for (final pt in midHandles) {
      final rect = Rect.fromCenter(center: pt, width: 11, height: 11);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(2)),
        handleFill,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(2)),
        handleBorder,
      );
    }

    // Poignée rotation : cercle + icône flèche simplifiée.
    canvas.drawCircle(rotateTop, _handleRadius + 2, handleFill);
    canvas.drawCircle(rotateTop, _handleRadius + 2, handleBorder);
    // Mini "↻" en dessinant un arc. Taille alignée sur la poignée élargie.
    final arcPaint = Paint()
      ..color = Colors.white
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCircle(center: rotateTop, radius: 6),
      -math.pi / 2,
      math.pi * 1.5,
      false,
      arcPaint,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _HandlesPainter oldDelegate) =>
      oldDelegate.stroke != stroke;
}

// ---------------------------------------------------------------------------
// Grid + ruler painter
// ---------------------------------------------------------------------------

/// Paint only the visible region; neither panning nor zooming allocates a larger canvas.
class _InfinitePlanPainter extends CustomPainter {
  final Matrix4 transform;
  final List<_PlanStroke> strokes;
  final _PlanStroke? current;
  final _PlanStroke? selected;
  _InfinitePlanPainter({
    required this.transform,
    required this.strokes,
    this.current,
    this.selected,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final scale = transform.getMaxScaleOnAxis();
    // Thin out the grid at distant zoom levels to keep it readable and bounded.
    var step = 24.0 * scale;
    while (step < 12) {
      step *= 5;
    }
    final paint = Paint()
      ..color = const Color(0xFF8A939D).withValues(alpha: .22)
      ..strokeWidth = 1;
    for (var x = transform.entry(0, 3) % step; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = transform.entry(1, 3) % step; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
    canvas.save();
    canvas.transform(transform.storage);
    _DrawPainter.paintStrokes(canvas, strokes, current);
    if (selected != null) {
      _HandlesPainter(stroke: selected!).paint(canvas, size);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _InfinitePlanPainter oldDelegate) => true;
}

class _GridPainter extends CustomPainter {
  static const double _cellPx = 24;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFF8A939D).withValues(alpha: 0.22)
      ..strokeWidth = 1;
    // Lignes verticales
    for (double x = _cellPx; x < size.width; x += _cellPx) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    // Lignes horizontales
    for (double y = _cellPx; y < size.height; y += _cellPx) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_GridPainter oldDelegate) => false;
}

// ---------------------------------------------------------------------------
// Stroke painter
// ---------------------------------------------------------------------------

class _DrawPainter extends CustomPainter {
  final List<_PlanStroke> strokes;
  final _PlanStroke? currentStroke;

  _DrawPainter({required this.strokes, this.currentStroke});

  @override
  void paint(Canvas canvas, Size size) {
    paintStrokes(canvas, strokes, currentStroke);
  }

  /// Peint les traits en 2 couches :
  ///  1. Symboles architecturaux (fenêtre / porte / WC / …), protégés
  ///     de la gomme. Exception : le carré libre reste sélectionnable,
  ///     mais ses traits sont gommables comme un dessin.
  ///  2. Traits libres + annotations PAR-DESSUS les équipements dans une
  ///     couche isolée où la gomme opère (dstOut). Cela permet d'écrire
  ///     ou surligner sur un équipement, puis d'effacer uniquement cette
  ///     annotation sans supprimer l'équipement.
  static void paintStrokes(
    Canvas canvas,
    List<_PlanStroke> strokes,
    _PlanStroke? current,
  ) {
    final preview =
        current != null &&
            _symbolTools.contains(current.tool) &&
            current.points.length >= 2
        ? _PlanStroke(
            tool: current.tool,
            color: current.color,
            size: current.size,
            points: [
              Rect.fromPoints(current.points[0], current.points[1]).center,
              Rect.fromPoints(current.points[0], current.points[1]).bottomRight,
            ],
          )
        : current;
    final drawBounds = Rect.fromLTWH(-100000, -100000, 200000, 200000);
    // Couche 1 : équipements protégés.
    for (final s in strokes) {
      if (!_isEraserProtectedSymbol(s.tool)) continue;
      _paintOneWithErasures(canvas, s, drawBounds);
    }
    if (preview != null && _isEraserProtectedSymbol(preview.tool)) {
      _paintOne(canvas, preview);
    }

    // Couche 2 : traits/annotations effaçables au-dessus, y compris le
    // carré libre.
    canvas.saveLayer(drawBounds, Paint());
    for (final s in strokes) {
      if (_isEraserProtectedSymbol(s.tool)) continue;
      _paintOneWithErasures(canvas, s, drawBounds);
    }
    if (preview != null && !_isEraserProtectedSymbol(preview.tool)) {
      _paintOne(canvas, preview);
    }
    canvas.restore();
  }

  static void _paintOneWithErasures(
    Canvas canvas,
    _PlanStroke stroke,
    Rect drawBounds,
  ) {
    if (stroke.erasures.isEmpty) {
      _paintOne(canvas, stroke);
      return;
    }

    // Chaque trait est isolé dans sa propre couche. Une gomme rattachée à
    // ce trait ne peut donc jamais masquer les autres objets du plan.
    canvas.saveLayer(drawBounds, Paint());
    _paintOne(canvas, stroke);
    for (final erasure in stroke.erasures) {
      if (erasure.localToSymbol && _symbolTools.contains(stroke.tool)) {
        final center = stroke.points.first;
        final bounds = stroke.symbolLocalBounds;
        canvas.save();
        canvas.translate(center.dx, center.dy);
        canvas.rotate(stroke.rotation);
        if (stroke.flipX || stroke.flipY) {
          canvas.scale(stroke.flipX ? -1.0 : 1.0, stroke.flipY ? -1.0 : 1.0);
        }
        if (bounds != null &&
            erasure.symbolWidth != null &&
            erasure.symbolHeight != null &&
            erasure.symbolWidth! > 0 &&
            erasure.symbolHeight! > 0) {
          canvas.scale(
            bounds.width / erasure.symbolWidth!,
            bounds.height / erasure.symbolHeight!,
          );
        }
        _paintErasure(canvas, erasure.points, erasure.size);
        canvas.restore();
      } else {
        _paintErasure(canvas, erasure.points, erasure.size);
      }
    }
    canvas.restore();
  }

  static void _paintErasure(Canvas canvas, List<Offset> points, double size) {
    if (points.isEmpty) return;
    final paint = Paint()
      ..blendMode = BlendMode.dstOut
      ..color = Colors.black
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke
      ..strokeWidth = size;
    if (points.length == 1) {
      canvas.drawCircle(
        points.first,
        size / 2,
        paint..style = PaintingStyle.fill,
      );
      return;
    }
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 1; i < points.length; i++) {
      final previous = points[i - 1];
      final point = points[i];
      final middle = Offset(
        (previous.dx + point.dx) / 2,
        (previous.dy + point.dy) / 2,
      );
      path.quadraticBezierTo(previous.dx, previous.dy, middle.dx, middle.dy);
    }
    path.lineTo(points.last.dx, points.last.dy);
    canvas.drawPath(path, paint);
  }

  static void _paintOne(Canvas canvas, _PlanStroke s) {
    if (s.points.isEmpty) return;

    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke
      ..strokeWidth = s.size;

    if (s.tool == PlanTool.eraser) {
      paint.blendMode = BlendMode.dstOut;
      paint.color = Colors.black;
    } else {
      paint.color = Color(s.color);
    }

    switch (s.tool) {
      case PlanTool.hand:
        break;
      case PlanTool.pen:
      case PlanTool.eraser:
      case PlanTool.highlighter:
        if (s.points.length == 1) {
          canvas.drawCircle(
            s.points.first,
            s.size / 2,
            paint..style = PaintingStyle.fill,
          );
          return;
        }
        final path = Path()..moveTo(s.points.first.dx, s.points.first.dy);
        for (var i = 1; i < s.points.length; i++) {
          final p0 = s.points[i - 1];
          final p1 = s.points[i];
          final mid = Offset((p0.dx + p1.dx) / 2, (p0.dy + p1.dy) / 2);
          path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
        }
        path.lineTo(s.points.last.dx, s.points.last.dy);
        canvas.drawPath(path, paint);
        break;
      case PlanTool.line:
        if (s.points.length < 2) return;
        canvas.drawLine(s.points[0], s.points[1], paint);
        break;
      case PlanTool.rect:
        if (s.points.length < 2) return;
        final r = Rect.fromPoints(s.points[0], s.points[1]);
        canvas.drawRect(r, paint);
        break;
      case PlanTool.wall:
        if (s.points.length < 2) return;
        // Mur = ligne épaisse noire entre deux points.
        canvas.drawLine(s.points[0], s.points[1], paint);
        break;
      case PlanTool.window:
      case PlanTool.windowDouble:
      case PlanTool.freeElement:
      case PlanTool.door:
      case PlanTool.toilet:
      case PlanTool.shower:
      case PlanTool.bath:
      case PlanTool.sink:
        if (s.points.length < 2) return;
        _paintSymbol(canvas, s);
        break;
    }
  }

  // --- Symboles architecturaux ------------------------------------------

  /// Rend un symbole architectural en appliquant la rotation autour du
  /// centre. Chaque dessin est fait dans le repère local où la bounding
  /// box est centrée sur l'origine — lisible et rotation-aware.
  static void _paintSymbol(Canvas canvas, _PlanStroke s) {
    final bounds = s.symbolLocalBounds;
    if (bounds == null) return;
    final center = s.points.first;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(s.rotation);
    // Flip : mirror le repère selon X et/ou Y pour inverser le visuel
    // du symbole (ex : porte qui s'ouvre à droite au lieu de gauche).
    if (s.flipX || s.flipY) {
      canvas.scale(s.flipX ? -1.0 : 1.0, s.flipY ? -1.0 : 1.0);
    }
    // À ce stade, le repère est centré sur le centre du symbole et
    // tourné selon rotation. On dessine relativement à (0,0).
    final w = bounds.width;
    final h = bounds.height;
    final rect = Rect.fromCenter(center: Offset.zero, width: w, height: h);
    final color = Color(s.color);
    final stroke = Paint()
      ..color = color
      ..strokeWidth = 1.8
      ..style = PaintingStyle.stroke;
    switch (s.tool) {
      case PlanTool.window:
        _paintWindowLocal(canvas, rect, stroke);
        break;
      case PlanTool.windowDouble:
        _paintDoubleWindowLocal(canvas, rect, stroke);
        break;
      case PlanTool.freeElement:
        _paintFreeElementLocal(canvas, rect, stroke);
        break;
      case PlanTool.door:
        _paintDoorLocal(canvas, rect, stroke);
        break;
      case PlanTool.toilet:
        _paintToiletLocal(canvas, rect, stroke);
        break;
      case PlanTool.shower:
        _paintShowerLocal(canvas, rect, stroke);
        break;
      case PlanTool.bath:
        _paintBathLocal(canvas, rect, stroke);
        break;
      case PlanTool.sink:
        _paintSinkLocal(canvas, rect, stroke);
        break;
      default:
        break;
    }
    canvas.restore();
  }

  /// Fenêtre : simple battant (comme la porte) entouré d'un encadré
  /// matérialisant le dormant. Demande utilisateur 2026-05-04 :
  /// « fenêtre à mettre en simple battant mais pas en double comme la
  /// porte mais avec un encadré ».
  ///
  /// Composition :
  ///   - Mur (ligne bas du bounds) — porte/fenêtre se posent dessus
  ///   - Encadré (rectangle fin) délimitant le dormant de la fenêtre
  ///   - Vantail simple (charnière bas-gauche, battant vertical)
  ///   - Arc d'ouverture 90° vers l'intérieur (dashed)
  static void _paintWindowLocal(Canvas canvas, Rect r, Paint stroke) {
    final framePaint = Paint()
      ..color = stroke.color.withValues(alpha: 0.55)
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;
    canvas.drawRect(r, framePaint);

    // Le vantail et l'arc utilisent toute la boîte de sélection. Avant,
    // la fenêtre se recalait dans un carré centré, ce qui créait du vide
    // quand l'utilisateur élargissait ou réduisait l'élément.
    final hinge = r.bottomLeft;
    final closedEnd = r.topLeft;
    canvas.drawLine(hinge, closedEnd, stroke);

    final dashed = Paint()
      ..color = stroke.color.withValues(alpha: 0.6)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    final arcRect = Rect.fromCenter(
      center: hinge,
      width: r.width * 2,
      height: r.height * 2,
    );
    // Arc de -90° (vers le haut) à 0° (vers la droite).
    canvas.drawArc(arcRect, -math.pi / 2, math.pi / 2, false, dashed);
  }

  /// Fenêtre double : deux battants symétriques, avec un arc de chaque
  /// côté pour représenter la double ouverture.
  static void _paintDoubleWindowLocal(Canvas canvas, Rect r, Paint stroke) {
    final left = Rect.fromLTWH(r.left, r.top, r.width / 2, r.height);
    final right = Rect.fromLTWH(r.center.dx, r.top, r.width / 2, r.height);

    final framePaint = Paint()
      ..color = stroke.color.withValues(alpha: 0.55)
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;
    canvas.drawRect(r, framePaint);
    canvas.drawLine(
      Offset(r.center.dx, r.top),
      Offset(r.center.dx, r.bottom),
      framePaint,
    );

    final dashed = Paint()
      ..color = stroke.color.withValues(alpha: 0.6)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;

    final leftHinge = left.bottomLeft;
    canvas.drawLine(leftHinge, left.topLeft, stroke);
    canvas.drawArc(
      Rect.fromCenter(
        center: leftHinge,
        width: left.width * 2,
        height: left.height * 2,
      ),
      -math.pi / 2,
      math.pi / 2,
      false,
      dashed,
    );

    final rightHinge = right.bottomRight;
    canvas.drawLine(rightHinge, right.topRight, stroke);
    canvas.drawArc(
      Rect.fromCenter(
        center: rightHinge,
        width: right.width * 2,
        height: right.height * 2,
      ),
      math.pi,
      math.pi / 2,
      false,
      dashed,
    );
  }

  /// Élément libre : rectangle manipulable comme les autres équipements.
  static void _paintFreeElementLocal(Canvas canvas, Rect r, Paint stroke) {
    canvas.drawRect(r, stroke);
  }

  /// Porte : segment fixe du côté gauche + arc 90° indiquant l'ouverture.
  static void _paintDoorLocal(Canvas canvas, Rect r, Paint stroke) {
    // Charnière en bas-gauche, battant fermé va vers le haut-gauche.
    // L'arc prend toute la boîte : pas d'espace vide quand la porte est
    // étirée en largeur ou hauteur.
    final hinge = r.bottomLeft;
    final closedEnd = r.topLeft;
    canvas.drawLine(hinge, closedEnd, stroke);
    final arcRect = Rect.fromCenter(
      center: hinge,
      width: r.width * 2,
      height: r.height * 2,
    );
    final dashed = Paint()
      ..color = stroke.color.withValues(alpha: 0.6)
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke;
    // Arc de -90° (vers le haut) à 0° (vers la droite).
    canvas.drawArc(arcRect, -math.pi / 2, math.pi / 2, false, dashed);
  }

  /// Toilettes : réservoir (rectangle) + cuvette (ovale), alignées sur
  /// l'axe horizontal du bounds (réservoir à gauche, cuvette à droite).
  static void _paintToiletLocal(Canvas canvas, Rect r, Paint stroke) {
    // Cuvette (ovale) — occupe les 2/3 droits du bounds
    final bowl = Rect.fromLTWH(
      r.left + r.width * 0.28,
      r.top + r.height * 0.08,
      r.width * 0.70,
      r.height * 0.84,
    );
    canvas.drawOval(bowl, stroke);
    // Réservoir — 30% gauche
    final tank = Rect.fromLTWH(
      r.left,
      r.top + r.height * 0.20,
      r.width * 0.27,
      r.height * 0.60,
    );
    canvas.drawRect(tank, stroke);
  }

  /// Douche : rectangle + croix en pointillés + bonde centrale.
  static void _paintShowerLocal(Canvas canvas, Rect r, Paint stroke) {
    canvas.drawRect(r, stroke);
    final dashed = Paint()
      ..color = stroke.color.withValues(alpha: 0.6)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    canvas.drawLine(r.topLeft, r.bottomRight, dashed);
    canvas.drawLine(r.topRight, r.bottomLeft, dashed);
    canvas.drawCircle(r.center, 3, Paint()..color = stroke.color);
  }

  /// Lavabo : rectangle arrondi englobant (meuble), vasque ovale
  /// centrée légèrement décalée vers l'avant, et 1 point (robinet) au
  /// fond. Axe long = largeur horizontale dans le repère local.
  static void _paintSinkLocal(Canvas canvas, Rect r, Paint stroke) {
    // Meuble / plan de travail = rectangle arrondi.
    final furniture = RRect.fromRectAndRadius(r, const Radius.circular(6));
    canvas.drawRRect(furniture, stroke);
    // Vasque = ovale centré, 70% largeur / 60% hauteur.
    final basin = Rect.fromCenter(
      center: Offset(r.center.dx, r.center.dy + r.height * 0.05),
      width: r.width * 0.72,
      height: r.height * 0.60,
    );
    canvas.drawOval(basin, stroke);
    // Robinet : petit cercle plein en arrière (haut) du meuble.
    final tapCenter = Offset(r.center.dx, r.top + r.height * 0.18);
    canvas.drawCircle(
      tapCenter,
      (r.height * 0.08).clamp(2, 6),
      Paint()..color = stroke.color,
    );
  }

  /// Baignoire : rectangle arrondi + bonde à gauche.
  static void _paintBathLocal(Canvas canvas, Rect r, Paint stroke) {
    final rr = RRect.fromRectAndRadius(r, const Radius.circular(14));
    canvas.drawRRect(rr, stroke);
    final side = r.width < r.height ? r.width : r.height;
    final drainCenter = Offset(
      r.left + r.width * 0.20,
      r.top + r.height * 0.50,
    );
    canvas.drawCircle(drainCenter, side * 0.06, stroke);
  }

  @override
  bool shouldRepaint(_DrawPainter oldDelegate) => true;
}

// Suppress unused import warning (Uint8List reserved for future export needs)
// ignore: unused_element
Uint8List _unusedTypedData() => Uint8List(0);

// ---------------------------------------------------------------------------
// Pastille couleur — même rendu que la palette de la prise de note Mesures.
// ---------------------------------------------------------------------------
class _PlanPaletteSwatch extends StatefulWidget {
  const _PlanPaletteSwatch({
    required this.color,
    required this.isActive,
    required this.onTap,
  });

  final Color color;
  final bool isActive;
  final VoidCallback onTap;

  @override
  State<_PlanPaletteSwatch> createState() => _PlanPaletteSwatchState();
}

class _PlanPaletteSwatchState extends State<_PlanPaletteSwatch> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final scale = _hovering ? 1.12 : 1.0;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: scale,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: Container(
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              color: widget.color,
              shape: BoxShape.circle,
              boxShadow: widget.isActive
                  ? [
                      BoxShadow(
                        color: widget.color,
                        blurRadius: 0,
                        spreadRadius: 4,
                      ),
                      const BoxShadow(
                        color: Colors.white,
                        blurRadius: 0,
                        spreadRadius: 2,
                      ),
                    ]
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pictogramme WC — petit dessin vectoriel "vue de dessus" identique au
// symbole tracé sur le canvas (réservoir + cuvette ovale). Utilisé dans
// la palette d'insertion à la place de l'icône lettre `Icons.wc` qui ne
// montrait pas l'élément. Cohérent avec `LucideIcons.bath` pour la
// baignoire : on voit immédiatement de quel équipement il s'agit.
// ---------------------------------------------------------------------------
class ToiletPictogram extends StatelessWidget {
  const ToiletPictogram({
    super.key,
    this.size = 22,
    this.color = const Color(0xFF2B323A),
  });
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    // Ratio 2:1 (réservoir + cuvette horizontale) — même proportion que
    // le symbole dessiné sur le plan (`_kSymbolDefaultSize.toilet`).
    return SizedBox(
      width: size,
      height: size * 0.62,
      child: CustomPaint(painter: _ToiletIconPainter(color: color)),
    );
  }
}

class _ToiletIconPainter extends CustomPainter {
  _ToiletIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final r = Offset.zero & size;
    // Cuvette (ovale) — 2/3 droits.
    final bowl = Rect.fromLTWH(
      r.left + r.width * 0.28,
      r.top + r.height * 0.08,
      r.width * 0.70,
      r.height * 0.84,
    );
    canvas.drawOval(bowl, stroke);
    // Réservoir — 30 % gauche.
    final tank = Rect.fromLTWH(
      r.left,
      r.top + r.height * 0.20,
      r.width * 0.27,
      r.height * 0.60,
    );
    canvas.drawRect(tank, stroke);
  }

  @override
  bool shouldRepaint(_ToiletIconPainter oldDelegate) =>
      oldDelegate.color != color;
}

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../components/brand_colors.dart';
import '../components/cta_text_style.dart';
import '../components/cached_remote_image.dart';
import '../components/retirement_fund_action_menu.dart';
import '../components/soft_transitions.dart';
import '../models/types.dart';
import '../services/data_service.dart';
import '../services/image_compressor.dart';
import '../services/media_cache_service.dart';
import '../services/retirement_funds_repository.dart';
import '../services/sync_engine.dart';
import '../services/web_file_picker.dart';
import '../services/app_error_log.dart';

class RetirementFundsScreen extends StatefulWidget {
  /// Cache le header (titre + barre de recherche) — utilisé quand l'écran
  /// est embarqué dans `RetirementFundsCombinedScreen` qui fournit son
  /// propre header avec un switch « Principales / Complémentaires ».
  /// Demande utilisateur 2026-05-12.
  final bool showHeader;

  const RetirementFundsScreen({super.key, this.showHeader = true});

  @override
  State<RetirementFundsScreen> createState() => _RetirementFundsScreenState();
}

class _RetirementFundsScreenState extends State<RetirementFundsScreen> {
  final RetirementFundsRepository _repository = RetirementFundsRepository();
  final DataService _dataService = DataService();
  final TextEditingController _searchController = TextEditingController();

  List<RetirementFund> _funds = const [];
  bool _isLoading = true;
  String? _error;

  /// Subscription au sync engine — re-fetch les caisses depuis SQLite
  /// à chaque pull workspace réussi (Mac↔iPad sync).
  StreamSubscription<SyncEngineState>? _syncSubscription;
  DateTime? _lastObservedSyncAt;

  @override
  void initState() {
    super.initState();
    _loadFunds();
    _syncSubscription = SyncEngine().stateStream.listen((state) {
      if (!mounted) return;
      final at = state.lastSyncAt;
      if (at == null) return;
      if (_lastObservedSyncAt != null && at == _lastObservedSyncAt) return;
      _lastObservedSyncAt = at;
      // ignore: discarded_futures
      _refetchFromCacheAfterPull();
    });
  }

  Future<void> _refetchFromCacheAfterPull() async {
    try {
      final refreshed = await _repository.fetchAllFunds();
      if (!mounted) return;
      setState(() {
        _funds = refreshed;
        _isLoading = false;
      });
    } catch (error, stack) {
      logSwallowedError('retirement_funds_screen._refetchFromCacheAfterPull', error, stack);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _syncSubscription?.cancel();
    _syncSubscription = null;
    super.dispose();
  }

  Future<void> _loadFunds() async {
    try {
      // Load from local SQLite cache immediately.
      final cached = await _repository.fetchAllFunds();
      if (mounted) {
        setState(() {
          _funds = cached;
          _isLoading = false;
          _error = null;
        });
      }

      // Refresh from remote in background.
      final didRefresh = await _dataService.refreshRetirementFundsFromRemote();
      if (!didRefresh || !mounted) return;

      final refreshed = await _repository.fetchAllFunds();
      if (!mounted) return;
      setState(() => _funds = refreshed);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = _funds.isEmpty ? 'Chargement impossible' : null;
      });
    }
  }

  Future<void> _refreshFromRemote() async {
    final updated = await _dataService.refreshRetirementFundsFromRemote();
    if (!updated || !mounted) return;
    final funds = await _dataService.fetchRetirementFunds();
    if (!mounted) return;
    setState(() {
      _funds = funds;
    });
    // Warm the logo cache so caisses stay visible offline.
    MediaCacheService.instance.prefetchAll(
      funds.map((f) => f.logoUrl).where((u) => u.trim().isNotEmpty),
    );
  }

  Future<void> _openFund(RetirementFund fund, {bool edit = false}) async {
    await showSoftDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.5),
      builder: (context) => _RetirementFundDialog(
        fund: fund,
        startEditing: edit,
        onSaved: (saved) {
          if (!mounted) return;
          setState(() {
            _funds = _funds
                .map((entry) => entry.id == saved.id ? saved : entry)
                .toList(growable: false);
          });
        },
      ),
    );
  }

  Future<void> _duplicateFund(RetirementFund fund) async {
    try {
      final created = await _dataService.createRetirementFund(
        name: '${fund.name} (copie)',
        phone: fund.phone,
        audience: fund.audience,
        requestMethod: fund.requestMethod,
        requestDelay: fund.requestDelay,
        aidAmount: fund.aidAmount,
        therapistNote: fund.therapistNote,
        website: fund.website,
        logoUrl: fund.logoUrl,
      );
      if (mounted) setState(() => _funds = [..._funds, created]);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Duplication impossible : $error')),
        );
      }
    }
  }

  Future<void> _deleteFund(RetirementFund fund) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Supprimer cette caisse ?'),
        content: Text(fund.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Annuler'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Supprimer'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _dataService.deleteRetirementFund(fund.id);
      if (mounted) {
        setState(() => _funds = _funds.where((f) => f.id != fund.id).toList());
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Suppression impossible : $error')),
        );
      }
    }
  }

  Future<void> _shareFund(RetirementFund fund) async {
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? const Rect.fromLTWH(0, 0, 1, 1)
        : box.localToGlobal(Offset.zero) & box.size;
    try {
      await Share.share(
        '${fund.name}\n${fund.phone}\n${fund.website}'.trim(),
        sharePositionOrigin: origin,
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Partage impossible : $error')));
      }
    }
  }

  /// Ouvre un dialog de création d'une nouvelle caisse de retraite.
  /// Demande utilisateur 2026-05-12 : bouton « Ajouter une caisse de
  /// retraite » sur la page Caisses. Le dialog accepte juste les
  /// champs essentiels (nom obligatoire + tel + audience + note) ;
  /// l'ergo peut compléter les autres champs après création via le
  /// dialog d'édition complet.
  Future<void> _createFund() async {
    final created = await showSoftDialog<RetirementFund>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.5),
      builder: (context) => const _NewRetirementFundDialog(),
    );
    if (created == null || !mounted) return;
    // Refresh : on re-pull la liste et on l'affiche. La nouvelle caisse
    // est en haut (le serveur tri par CreatedAt DESC).
    await _refreshFromRemote();
  }

  List<RetirementFund> get _filteredFunds {
    final query = _searchController.text.trim().toLowerCase();
    if (query.isEmpty) return _funds;
    return _funds
        .where((fund) {
          final haystack =
              '${fund.name} ${fund.audience} ${fund.requestMethod} ${fund.therapistNote}'
                  .toLowerCase();
          return haystack.contains(query);
        })
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        _buildContent(),
        // Bouton « + Ajouter une caisse de retraite » — demande
        // utilisateur 2026-05-12 : parité avec la bibliothèque
        // (extended FAB, StadiumBorder, icône + texte).
        Positioned(
          right: widget.showHeader ? 32 : 0,
          bottom: 24,
          child: SizedBox(
            height: 40,
            child: Material(
              color: kBrandPurple,
              borderRadius: BorderRadius.circular(999),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _createFund,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        LucideIcons.plus,
                        size: 17,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 7),
                      Text(
                        'Ajouter une caisse de retraite',
                        style: GoogleFonts.nunito(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContent() {
    // Quand embarqué (showHeader=false) dans `RetirementFundsCombinedScreen`,
    // le parent fournit déjà son padding horizontal de 32 — on met 0 ici
    // pour que la grid s'aligne sur le bundle du switch en haut à droite
    // (demande user 2026-05-13). En standalone, padding 32 conservé.
    final double hPad = widget.showHeader ? 32 : 0;
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, widget.showHeader ? 32 : 0, hPad, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // En-tête : titre + sous-titre directs (pas de carte blanche),
          // champ de recherche en pill blanc à droite — parité 1:1 avec
          // l'en-tête Bibliothèque.
          if (widget.showHeader)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text(
                    'Caisses de retraite complémentaires',
                    // Refonte 2026-05-13 : Nunito w600.
                    style: GoogleFonts.nunito(
                      fontSize: 32,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.5,
                      color: const Color(0xFF0E1116),
                    ),
                  ),
                ),
                const SizedBox(width: 24),
                // Style aligné avec la barre de recherche de
                // "Mes dossiers" : pastille pill (radius 999), fond blanc,
                // contour gris #E2E8F0, icône search + champ sans
                // bordures internes.
                SizedBox(
                  width: 320,
                  child: Container(
                    height: 52,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: const Color(0xFFE4E7EB)),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          LucideIcons.search,
                          size: 18,
                          color: Color(0xFF8A939D),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: _searchController,
                            onChanged: (_) => setState(() {}),
                            decoration: const InputDecoration(
                              hintText: 'Klésia, AG2R, Pro BTP...',
                              hintStyle: TextStyle(color: Color(0xFF8A939D)),
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              isCollapsed: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          if (widget.showHeader) const SizedBox(height: 24),
          if (_isLoading)
            const Expanded(child: Center(child: CircularProgressIndicator()))
          else if (_error != null)
            Expanded(
              child: Center(
                child: Text(_error!, style: const TextStyle(color: Colors.red)),
              ),
            )
          else if (_filteredFunds.isEmpty)
            const Expanded(child: Center(child: Text('Aucun organisme trouvé')))
          else
            Expanded(
              child: GridView.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 280,
                  mainAxisSpacing: 16,
                  crossAxisSpacing: 16,
                  // Laisser la place à la date, la pastille et au bouton
                  // d'actions sans les comprimer en bas de carte.
                  mainAxisExtent: 240,
                ),
                itemCount: _filteredFunds.length,
                itemBuilder: (context, index) {
                  final fund = _filteredFunds[index];
                  return _FundCard(
                    fund: fund,
                    dateLabel: _buildDateLabel(fund),
                    onTap: () => _openFund(fund),
                    onEdit: () => _openFund(fund, edit: true),
                    onShare: () => _shareFund(fund),
                    onDuplicate: () => _duplicateFund(fund),
                    onDelete: () => _deleteFund(fund),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  /// Returns a date label preferring `lastEditedAt` ("Modifié le…"), falling
  /// back to `createdAt` ("Ajoutée le…"). If neither is available, returns
  /// "Nouvelle caisse".
  String _buildDateLabel(RetirementFund fund) {
    final edited = fund.lastEditedAt;
    if (edited != null && edited.isNotEmpty) {
      final formatted = _formatDate(edited);
      if (formatted != null) return 'Modifiée le $formatted';
    }
    final created = fund.createdAt;
    if (created != null && created.isNotEmpty) {
      final formatted = _formatDate(created);
      if (formatted != null) return 'Ajoutée le $formatted';
    }
    return 'Nouvelle caisse';
  }

  String? _formatDate(String iso) {
    final date = DateTime.tryParse(iso);
    if (date == null) return null;
    final day = date.day.toString().padLeft(2, '0');
    final month = date.month.toString().padLeft(2, '0');
    return '$day/$month/${date.year}';
  }
}

// ---------------------------------------------------------------------------
// Helpers shared between list + dialog
// ---------------------------------------------------------------------------

String _formatLastEditedAtHeader(String? value) {
  if (value == null || value.isEmpty) return 'Jamais modifié';
  final date = DateTime.tryParse(value);
  if (date == null) return 'Jamais modifié';
  final day = date.day.toString().padLeft(2, '0');
  final month = date.month.toString().padLeft(2, '0');
  final hour = date.hour.toString().padLeft(2, '0');
  final minute = date.minute.toString().padLeft(2, '0');
  return 'Mis à jour le $day/$month/${date.year} à $hour:$minute';
}

enum _SaveState { idle, saving, saved, error }

// ---------------------------------------------------------------------------
// Grid card — logo-first, modern hero layout
// ---------------------------------------------------------------------------

class _FundCard extends StatefulWidget {
  final RetirementFund fund;
  final String dateLabel;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback onShare;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;

  const _FundCard({
    required this.fund,
    required this.dateLabel,
    required this.onTap,
    required this.onEdit,
    required this.onShare,
    required this.onDuplicate,
    required this.onDelete,
  });

  @override
  State<_FundCard> createState() => _FundCardState();
}

class _FundCardState extends State<_FundCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final fund = widget.fund;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        transform: _hover
            ? (Matrix4.identity()..translateByDouble(0.0, -3.0, 0.0, 1.0))
            : Matrix4.identity(),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          boxShadow: _hover
              ? [
                  BoxShadow(
                    color: kBrandPurple.withValues(alpha: 0.18),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ]
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          splashColor: Colors.transparent,
          highlightColor: Colors.transparent,
          hoverColor: Colors.transparent,
          focusColor: Colors.transparent,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ---------- Hero logo ----------
              // Fond blanc uni — pas d'overlay. Le numéro de téléphone
              // est désormais affiché en pastille SOUS la date (demande
              // utilisateur), comme un widget propre dans la zone texte.
              Container(
                height: 120,
                width: double.infinity,
                color: Colors.white,
                padding: const EdgeInsets.all(14),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: _FundLogoImage(fund: fund),
                  ),
                ),
              ),

              // ---------- Text content ----------
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        fund.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0E1116),
                          letterSpacing: -0.3,
                        ),
                      ),
                      const SizedBox(height: 6),
                      // Info : date discrète en minuscules, « modifiée le » si
                      // une édition existe, "Ajoutée le …" sinon.
                      Text(
                        widget.dateLabel.toLowerCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w400,
                          color: Color(0xFF9CA3AF),
                        ),
                      ),
                      const Spacer(),
                      // Widget : pastille téléphone SOUS la date — fond
                      // gris très clair, icône + numéro en slate-700.
                      Row(
                        children: [
                          if (fund.phone.isNotEmpty)
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF2F4F6),
                                    borderRadius: BorderRadius.circular(50),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        LucideIcons.phone,
                                        size: 12,
                                        color: Color(0xFF5C6670),
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          fund.phone,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF5C6670),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          else
                            const Spacer(),
                          const SizedBox(width: 8),
                          RetirementFundActionMenu(
                            onEdit: widget.onEdit,
                            onShare: widget.onShare,
                            onDuplicate: widget.onDuplicate,
                            onDelete: widget.onDelete,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// _HeroChip retiré : remplacé par une pastille noire semi-transparente
// superposée sur le hero (parité visuelle avec les cartes Bibliothèque).

class _RetirementFundDialog extends StatefulWidget {
  const _RetirementFundDialog({
    required this.fund,
    required this.onSaved,
    this.startEditing = false,
  });

  final RetirementFund fund;
  final ValueChanged<RetirementFund> onSaved;
  final bool startEditing;

  @override
  State<_RetirementFundDialog> createState() => _RetirementFundDialogState();
}

class _RetirementFundDialogState extends State<_RetirementFundDialog> {
  final DataService _dataService = DataService();

  late final TextEditingController _nameController;
  late final TextEditingController _audienceController;
  late final TextEditingController _requestDelayController;
  late final TextEditingController _aidAmountController;
  late final TextEditingController _requestMethodController;
  late final TextEditingController _therapistNoteController;
  late final TextEditingController _websiteController;
  late final TextEditingController _phoneController;

  late RetirementFund _currentFund;
  late String _draftLogoUrl;
  bool _pickingLogo = false;
  _SaveState _saveState = _SaveState.idle;
  bool _isEditing = false;

  bool get _isModified =>
      _nameController.text.trim() != _currentFund.name ||
      _audienceController.text != _currentFund.audience ||
      _requestDelayController.text != _currentFund.requestDelay ||
      _aidAmountController.text != _currentFund.aidAmount ||
      _requestMethodController.text != _currentFund.requestMethod ||
      _therapistNoteController.text != _currentFund.therapistNote ||
      _websiteController.text.trim() != _currentFund.website ||
      _phoneController.text.trim() != _currentFund.phone ||
      _draftLogoUrl != _currentFund.logoUrl;

  @override
  void initState() {
    super.initState();
    _currentFund = widget.fund;
    _draftLogoUrl = widget.fund.logoUrl;
    _isEditing = widget.startEditing;
    _nameController = TextEditingController(text: widget.fund.name);
    _audienceController = TextEditingController(text: widget.fund.audience);
    _requestDelayController = TextEditingController(
      text: widget.fund.requestDelay,
    );
    _aidAmountController = TextEditingController(text: widget.fund.aidAmount);
    _requestMethodController = TextEditingController(
      text: widget.fund.requestMethod,
    );
    _therapistNoteController = TextEditingController(
      text: widget.fund.therapistNote,
    );
    _websiteController = TextEditingController(text: widget.fund.website);
    _phoneController = TextEditingController(text: widget.fund.phone);

    for (final c in [
      _nameController,
      _audienceController,
      _requestDelayController,
      _aidAmountController,
      _requestMethodController,
      _therapistNoteController,
      _websiteController,
      _phoneController,
    ]) {
      c.addListener(_markDirty);
    }
  }

  @override
  void dispose() {
    for (final c in [
      _nameController,
      _audienceController,
      _requestDelayController,
      _aidAmountController,
      _requestMethodController,
      _therapistNoteController,
      _websiteController,
      _phoneController,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _markDirty() {
    if (_saveState != _SaveState.idle) {
      setState(() => _saveState = _SaveState.idle);
    } else {
      // still rebuild so "Appeler" / "Ouvrir le site" links update with value
      setState(() {});
    }
  }

  Future<void> _save() async {
    if (_saveState == _SaveState.saving || !_isModified) return;
    setState(() => _saveState = _SaveState.saving);
    final draft = _currentFund.copyWith(
      name: _nameController.text.trim(),
      audience: _audienceController.text,
      requestDelay: _requestDelayController.text,
      aidAmount: _aidAmountController.text,
      requestMethod: _requestMethodController.text,
      therapistNote: _therapistNoteController.text,
      website: _websiteController.text.trim(),
      phone: _phoneController.text.trim(),
      logoUrl: _draftLogoUrl,
    );
    try {
      final saved = await _dataService.updateRetirementFund(draft);
      if (!mounted) return;
      setState(() {
        _currentFund = saved;
        _draftLogoUrl = saved.logoUrl;
        _saveState = _SaveState.saved;
      });
      widget.onSaved(saved);
    } catch (_) {
      if (!mounted) return;
      setState(() => _saveState = _SaveState.error);
    }
  }

  /// Renders a textarea (edit mode) or a read-only text block (view mode).
  Widget _buildTextField(TextEditingController controller) {
    if (_isEditing) return _Textarea(controller: controller);
    final text = controller.text.trim();
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        text.isEmpty ? '—' : text,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w500,
          color: text.isEmpty ? Color(0xFF8A939D) : const Color(0xFF0E1116),
          height: 1.45,
        ),
      ),
    );
  }

  void _cancelEdit() {
    // Reset controllers to the current persisted values
    _nameController.text = _currentFund.name;
    _audienceController.text = _currentFund.audience;
    _requestDelayController.text = _currentFund.requestDelay;
    _aidAmountController.text = _currentFund.aidAmount;
    _requestMethodController.text = _currentFund.requestMethod;
    _therapistNoteController.text = _currentFund.therapistNote;
    _websiteController.text = _currentFund.website;
    _phoneController.text = _currentFund.phone;
    setState(() {
      _draftLogoUrl = _currentFund.logoUrl;
      _isEditing = false;
      _saveState = _SaveState.idle;
    });
  }

  Future<void> _pickLogo() async {
    if (_pickingLogo) return;
    setState(() => _pickingLogo = true);
    try {
      late Uint8List bytes;
      late String fileName;
      String? mimeType;
      if (kIsWeb) {
        final picked = await pickWebFile(accept: 'image/*');
        if (picked == null) return;
        bytes = Uint8List.fromList(picked.bytes);
        fileName = picked.name;
      } else {
        final picked = await ImagePicker().pickImage(
          source: ImageSource.gallery,
        );
        if (picked == null) return;
        bytes = await picked.readAsBytes();
        fileName = picked.name;
        mimeType = picked.mimeType;
      }
      final compressed = await compressImageForUpload(
        bytes: bytes,
        fileName: fileName,
        sourceMimeType: mimeType,
        maxWidthPx: 360,
        jpegQuality: 70,
        skipThresholdBytes: 0,
      );
      if (!compressed.mimeType.startsWith('image/') ||
          compressed.bytes.length > 45 * 1024) {
        throw const FormatException(
          'Choisissez une image de moins de 45 Ko après compression.',
        );
      }
      if (!mounted) return;
      setState(() {
        _draftLogoUrl =
            'data:${compressed.mimeType};base64,${base64Encode(compressed.bytes)}';
        _saveState = _SaveState.idle;
      });
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Logo indisponible : $error')));
    } finally {
      if (mounted) setState(() => _pickingLogo = false);
    }
  }

  Future<void> _launchTel() async {
    final raw = _phoneController.text.trim();
    if (raw.isEmpty) return;
    final normalized = raw.replaceAll(RegExp(r'[^\d+]'), '');
    final uri = Uri.parse('tel:$normalized');
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }

  Future<void> _launchWebsite() async {
    final raw = _websiteController.text.trim();
    if (raw.isEmpty) return;
    final href = raw.startsWith('http://') || raw.startsWith('https://')
        ? raw
        : 'https://$raw';
    final uri = Uri.parse(href);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Layout 2026-04-29 :
    //  • `maxHeight` réduit (820 → 680) pour tenir sur iPad paysage
    //    (~736 pt utilisable après insetPadding) sans être coupée en haut.
    //  • `insetPadding` symétrique vertical (24 pt) → la popup respire et
    //    reste centrée verticalement à coup sûr.
    //  • `mainAxisSize: MainAxisSize.min` + `Flexible(loose)` (au lieu de
    //    `Expanded`) → la Column se rétrécit à la hauteur intrinsèque de
    //    son contenu. Avant, Expanded forçait le SingleChildScrollView à
    //    remplir toute la hauteur disponible, d'où le grand espace blanc
    //    sous les boutons quand le contenu était plus court que 820 pt.
    //    Si le contenu dépasse `maxHeight`, le SingleChildScrollView
    //    scrolle normalement (clamp implicite par la ConstrainedBox).
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      // Sans clipBehavior, le dégradé du header (Container plein) déborde
      // en rectangle par-dessus les coins arrondis en haut. `antiAlias`
      // applique la `shape` à TOUS les enfants → le header reprend la
      // courbure des coins du bas (demande utilisateur 2026-04-29).
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 960, maxHeight: 680),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(),
            Flexible(child: _buildBody()),
          ],
        ),
      ),
    );
  }

  // ---- HEADER -----------------------------------------------------------

  Widget _buildHeader() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF8F4FB), Color(0xFFFDFCFE)],
        ),
      ),
      // Padding du header (demande utilisateur 2026-04-29 : « ajoute
      // du padding entre le contenu et le bord du haut » → top relevé
      // de 10 → 20 pt pour décoller le logo/texte du bord supérieur de
      // la popup). Bottom 12 conservé : pas de gap avec le body
      // (le body a son propre padding de 28 pt).
      padding: const EdgeInsets.fromLTRB(16, 20, 12, 12),
      // UNE SEULE Row : logo + nom/date + boutons d'action — tous
      // alignés au centre vertical de la rangée pour respecter la
      // demande « met les boutons editer et croix à la même hauteur
      // que les autres éléments de la partie haute ».
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Logo carré 56×84 pt (60 plus tôt → encore -8 pt pour
          // raccourcir la rangée). Toujours lisible — l'image
          // intérieure a son propre BoxFit.contain qui s'adapte.
          SizedBox(
            height: 56,
            width: 84,
            child: Stack(
              children: [
                Container(
                  width: 84,
                  height: 56,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.04),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: _FundLogoImage(
                    fund: _currentFund.copyWith(logoUrl: _draftLogoUrl),
                  ),
                ),
                if (_isEditing)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Tooltip(
                      message: 'Changer le logo',
                      child: InkWell(
                        onTap: _pickingLogo ? null : _pickLogo,
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          width: 26,
                          height: 26,
                          decoration: const BoxDecoration(
                            color: kBrandPurple,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            LucideIcons.camera,
                            size: 14,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          // Bloc texte : nom au-dessus, date en dessous.
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Nom — fontSize 22 (lisible, 1-2 lignes possibles).
                // TextField conservé en mode édition.
                _isEditing
                    ? TextField(
                        controller: _nameController,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0E1116),
                          letterSpacing: -0.3,
                        ),
                        decoration: const InputDecoration(
                          isCollapsed: true,
                          border: InputBorder.none,
                          focusedBorder: UnderlineInputBorder(
                            borderSide: BorderSide(
                              color: kBrandPurple,
                              width: 2,
                            ),
                          ),
                          enabledBorder: UnderlineInputBorder(
                            borderSide: BorderSide(color: Colors.transparent),
                          ),
                        ),
                      )
                    : Text(
                        _currentFund.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0E1116),
                          letterSpacing: -0.3,
                        ),
                      ),
                if (_isEditing && _isModified) ...[
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF3E8D0),
                        borderRadius: BorderRadius.circular(50),
                      ),
                      child: const Text(
                        '• Modifié',
                        style: TextStyle(
                          color: Color(0xFF92400E),
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                // Last edited chip — aligné à gauche.
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(50),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        LucideIcons.clock3,
                        size: 11,
                        color: Color(0xFF5C6670),
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          _formatLastEditedAtHeader(_currentFund.lastEditedAt),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF2B323A),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // Boutons d'action — fusionnés dans la même Row que le logo
          // et le texte, vertically centered (demande utilisateur
          // 2026-04-29). En vue lecture : crayon. En édition : annuler
          // + sauvegarder. Toujours suivis du bouton fermer.
          if (_isEditing) ...[
            _IconCircleButton(
              icon: LucideIcons.undo2,
              onPressed: _saveState == _SaveState.saving ? null : _cancelEdit,
              tooltip: 'Annuler',
            ),
            const SizedBox(width: 6),
            _SaveStateIndicator(
              state: _saveState,
              enabled: _isModified,
              onSave: _save,
            ),
          ] else
            _IconCircleButton(
              icon: LucideIcons.pencil,
              onPressed: () => setState(() => _isEditing = true),
              tooltip: 'Modifier',
              filled: true,
            ),
          const SizedBox(width: 6),
          _IconCircleButton(
            icon: LucideIcons.x,
            onPressed: () => Navigator.of(context).pop(),
            tooltip: 'Fermer',
          ),
        ],
      ),
    );
  }

  // ---- BODY -------------------------------------------------------------

  Widget _buildBody() {
    return SingleChildScrollView(
      // Padding symétrique haut/bas (28 pt partout) — demande utilisateur
      // 2026-04-29 : « ajoute du padding en haut à la même distance que
      // en bas ». Avant : top=20, bottom=28 → la 1ère section collait
      // visuellement au header.
      padding: const EdgeInsets.all(28),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final twoColumns = constraints.maxWidth > 680;
          final cardWidth = twoColumns
              ? (constraints.maxWidth - 24) / 2
              : constraints.maxWidth;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ---- Section: À propos ----
              _SectionTitle(icon: LucideIcons.info, label: 'À propos'),
              const SizedBox(height: 14),
              Wrap(
                spacing: 24,
                runSpacing: 18,
                children: [
                  SizedBox(
                    width: cardWidth,
                    child: _FieldRow(
                      icon: LucideIcons.users,
                      label: 'Profils éligibles',
                      child: _buildTextField(_audienceController),
                    ),
                  ),
                  SizedBox(
                    width: cardWidth,
                    child: _FieldRow(
                      icon: LucideIcons.clock3,
                      label: 'Délai de traitement',
                      child: _buildTextField(_requestDelayController),
                    ),
                  ),
                  SizedBox(
                    width: cardWidth,
                    child: _FieldRow(
                      icon: LucideIcons.wallet,
                      label: 'Montant possible',
                      child: _buildTextField(_aidAmountController),
                    ),
                  ),
                  SizedBox(
                    width: cardWidth,
                    child: _FieldRow(
                      icon: LucideIcons.fileText,
                      label: 'Format de demande',
                      child: _buildTextField(_requestMethodController),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 28),

              // ---- Section: Note ergothérapeute ----
              _TherapistNoteCard(
                controller: _therapistNoteController,
                readOnly: !_isEditing,
              ),
              const SizedBox(height: 28),

              // ---- Section: Contact ----
              _SectionTitle(icon: LucideIcons.phoneCall, label: 'Contact'),
              const SizedBox(height: 14),
              if (_isEditing)
                // Edit mode: inline inputs so the user can change phone/website
                Wrap(
                  spacing: 24,
                  runSpacing: 18,
                  children: [
                    SizedBox(
                      width: cardWidth,
                      child: _FieldRow(
                        icon: LucideIcons.phone,
                        label: 'Téléphone',
                        child: _Input(controller: _phoneController),
                      ),
                    ),
                    SizedBox(
                      width: cardWidth,
                      child: _FieldRow(
                        icon: LucideIcons.globe,
                        label: 'Site officiel',
                        child: _Input(controller: _websiteController),
                      ),
                    ),
                  ],
                )
              else
                // View mode: two big action buttons, nothing else
                Row(
                  children: [
                    Expanded(
                      child: _ContactActionButton(
                        icon: LucideIcons.phone,
                        label: 'Appeler',
                        subtitle: _phoneController.text.trim().isEmpty
                            ? 'Aucun numéro renseigné'
                            : _phoneController.text.trim(),
                        enabled: _phoneController.text.trim().isNotEmpty,
                        onTap: _launchTel,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: _ContactActionButton(
                        icon: LucideIcons.globe,
                        label: 'Ouvrir le site',
                        subtitle: _websiteController.text.trim().isEmpty
                            ? 'Aucun site renseigné'
                            : _websiteController.text.trim(),
                        enabled: _websiteController.text.trim().isNotEmpty,
                        onTap: _launchWebsite,
                      ),
                    ),
                  ],
                ),
              if (_saveState == _SaveState.error) ...[
                const SizedBox(height: 20),
                _buildSaveStatus(),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildSaveStatus() {
    return const Text(
      "ERREUR D'ENREGISTREMENT",
      style: TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w700,
        letterSpacing: 1,
        color: Color(0xFFDC2626),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Section title — used to group fields inside the modernized dialog
// ---------------------------------------------------------------------------

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: const Color(0xFFEDE8F5),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 15, color: kBrandPurple),
        ),
        const SizedBox(width: 10),
        Text(
          label,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: Color(0xFF0E1116),
            letterSpacing: -0.2,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(child: Container(height: 1, color: const Color(0xFFE4E7EB))),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Field row — inline label + field (no card wrapper, used in redesigned dialog)
// ---------------------------------------------------------------------------

class _FieldRow extends StatelessWidget {
  const _FieldRow({
    required this.icon,
    required this.label,
    required this.child,
  });

  final IconData icon;
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 12, color: const Color(0xFF8A939D)),
            const SizedBox(width: 6),
            Text(
              label.toUpperCase(),
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.9,
                color: Color(0xFF8A939D),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        child,
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Therapist note full-width yellow card
// ---------------------------------------------------------------------------

class _TherapistNoteCard extends StatelessWidget {
  const _TherapistNoteCard({required this.controller, this.readOnly = false});
  final TextEditingController controller;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final text = controller.text.trim();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF7D6),
        border: Border.all(color: const Color(0xFFE6D7A8)),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(LucideIcons.stickyNote, size: 12, color: Color(0xFF8A6A00)),
              SizedBox(width: 6),
              Text(
                'NOTE ERGOTHÉRAPEUTE',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: Color(0xFF8A6A00),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          if (readOnly)
            Text(
              text.isEmpty ? 'Aucune note pour cette caisse.' : text,
              style: TextStyle(
                fontSize: 14,
                color: text.isEmpty
                    ? const Color(0xFFA88A3F)
                    : const Color(0xFF5C4300),
                fontWeight: FontWeight.w600,
                fontStyle: text.isEmpty ? FontStyle.italic : FontStyle.normal,
                height: 1.35,
              ),
            )
          else
            TextField(
              controller: controller,
              maxLines: null,
              minLines: 2,
              style: const TextStyle(
                fontSize: 14,
                color: Color(0xFF5C4300),
                fontWeight: FontWeight.w600,
                height: 1.35,
              ),
              decoration: const InputDecoration(
                border: InputBorder.none,
                isCollapsed: true,
                hintText: 'Consignes internes, astuces, points de vigilance…',
                hintStyle: TextStyle(color: Color(0xFFA88A3F), fontSize: 14),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Text inputs — styled like React with slate-50 fill + bold text
// ---------------------------------------------------------------------------

class _Textarea extends StatelessWidget {
  const _Textarea({required this.controller});
  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      maxLines: null,
      minLines: 2,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: Color(0xFF0E1116),
        height: 1.35,
      ),
      decoration: InputDecoration(
        filled: true,
        fillColor: const Color(0xFFF7F7FA),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }
}

class _Input extends StatelessWidget {
  const _Input({required this.controller});
  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: Color(0xFF0E1116),
      ),
      decoration: InputDecoration(
        filled: true,
        fillColor: const Color(0xFFF7F7FA),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Save state indicator — idle (purple save button), saving/saved/error
// ---------------------------------------------------------------------------

class _SaveStateIndicator extends StatelessWidget {
  const _SaveStateIndicator({
    required this.state,
    required this.enabled,
    required this.onSave,
  });

  final _SaveState state;
  final bool enabled;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    if (state != _SaveState.saving && enabled) {
      return Tooltip(
        message: 'Enregistrer',
        child: Material(
          color: kBrandPurple,
          shape: const CircleBorder(),
          child: InkWell(
            onTap: onSave,
            customBorder: const CircleBorder(),
            child: const SizedBox(
              width: 44,
              height: 44,
              child: Icon(LucideIcons.save, size: 18, color: Colors.white),
            ),
          ),
        ),
      );
    }

    final config = switch (state) {
      _SaveState.saving => const _IndicatorConfig(
        bg: Color(0xFFFFFBEB),
        border: Color(0xFFFDE68A),
        fg: Color(0xFFB45309),
        label: 'Enregistrement en cours',
      ),
      _SaveState.saved => const _IndicatorConfig(
        bg: Color(0xFFE4E7EB),
        border: Color(0xFFE4E7EB),
        fg: Color(0xFF8A939D),
        label: 'Aucune modification à enregistrer',
      ),
      _SaveState.error => const _IndicatorConfig(
        bg: Color(0xFFFEF2F2),
        border: Color(0xFFFCA5A5),
        fg: Color(0xFFB91C1C),
        label: 'Erreur de sauvegarde',
      ),
      _ => const _IndicatorConfig(
        bg: Colors.white,
        border: Color(0xFFE4E7EB),
        fg: Color(0xFF8A939D),
        label: '',
      ),
    };

    Widget icon;
    switch (state) {
      case _SaveState.saving:
        icon = SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2, color: config.fg),
        );
        break;
      case _SaveState.saved:
        icon = Icon(LucideIcons.save, size: 18, color: config.fg);
        break;
      case _SaveState.error:
        icon = Icon(LucideIcons.x, size: 18, color: config.fg);
        break;
      case _SaveState.idle:
        icon = const SizedBox.shrink();
    }

    return Tooltip(
      message: config.label,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: config.bg,
          shape: BoxShape.circle,
          border: Border.all(color: config.border),
        ),
        child: Center(child: icon),
      ),
    );
  }
}

class _IndicatorConfig {
  const _IndicatorConfig({
    required this.bg,
    required this.border,
    required this.fg,
    required this.label,
  });
  final Color bg;
  final Color border;
  final Color fg;
  final String label;
}

/// Large tap target shown in view mode for Phone / Website — replaces the
/// inline inputs so the dialog reads as a fiche, not a form.
class _ContactActionButton extends StatelessWidget {
  const _ContactActionButton({
    required this.icon,
    required this.label,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String subtitle;
  final bool enabled;
  final Future<void> Function() onTap;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Material(
        color: enabled ? kBrandPurple : const Color(0xFFE4E7EB),
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: enabled ? onTap : null,
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.2),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: Colors.white, size: 18),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        label,
                        style: kCtaTextStyle.copyWith(color: Colors.white),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Colors.white.withValues(alpha: 0.85),
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  LucideIcons.arrowUpRight,
                  size: 16,
                  color: Colors.white.withValues(alpha: 0.9),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _IconCircleButton extends StatelessWidget {
  const _IconCircleButton({
    required this.icon,
    required this.onPressed,
    required this.tooltip,
    this.filled = false,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String tooltip;

  /// When true, uses the primary purple brand color (used for primary actions
  /// like entering edit mode).
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final disabled = onPressed == null;
    final Color bg;
    final Color fg;
    if (filled) {
      bg = kBrandPurple;
      fg = Colors.white;
    } else {
      bg = const Color(0xFFF2F4F6);
      fg = const Color(0xFF5C6670);
    }
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: disabled ? 0.45 : 1,
        child: Material(
          color: bg,
          shape: const CircleBorder(),
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(icon, size: 18, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders official catalog logos from bundled assets and custom logos from
/// the media cache. Falls back to the fund's initials on failure.
class _FundLogoImage extends StatelessWidget {
  const _FundLogoImage({required this.fund});
  final RetirementFund fund;

  @override
  Widget build(BuildContext context) {
    final fallback = _FundInitials(name: fund.name);
    final suppliedLogo = fund.logoUrl.trim();
    // Bundle the official catalog logos so local previews and offline builds
    // use the same images, without relying on static routes on the API.
    const officialLogos = {
      '/retirement-logos/ag2r.svg': 'ag2r.svg',
      '/retirement-logos/agirc-arrco.svg': 'agirc-arrco.png',
      '/retirement-logos/agirc-arrco.jpg': 'agirc-arrco.png',
      '/retirement-logos/agirc-arrco.png': 'agirc-arrco.png',
      '/retirement-logos/cipav.svg': 'cipav.svg',
      '/retirement-logos/cipav.png': 'cipav.svg',
      '/retirement-logos/carpimko.svg': 'carpimko.svg',
    };
    const officialNames = {
      'ag2r': 'ag2r.svg',
      'ag2r la mondiale': 'ag2r.svg',
      'agirc-arrco': 'agirc-arrco.png',
      'agirc arrco': 'agirc-arrco.png',
      'cipav': 'cipav.svg',
      'la cipav': 'cipav.svg',
      'carpimko': 'carpimko.svg',
    };
    final officialLogo = suppliedLogo.isEmpty
        ? officialNames[fund.name.trim().toLowerCase()]
        : officialLogos[Uri.tryParse(suppliedLogo)?.path];
    final logoUrl = officialLogo != null
        ? 'asset:web-assets/retirement-logos/$officialLogo'
        : suppliedLogo.isEmpty
        ? _generatedFundLogoUrl(fund.name)
        : suppliedLogo;
    final image = CachedRemoteImage(
      key: ValueKey(logoUrl),
      url: logoUrl,
      fit: BoxFit.contain,
      placeholder: fallback,
      errorWidget: fallback,
    );
    // The official Cipav wordmark is white and needs a contrasting background.
    if (officialLogo == 'cipav.svg') {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFF65234C),
          borderRadius: BorderRadius.circular(8),
        ),
        child: image,
      );
    }
    return image;
  }
}

/// Même logo SVG que l'API pour une caisse sans image personnalisée.
/// Il s'affiche immédiatement, avant la prochaine synchronisation.
String _generatedFundLogoUrl(String name) {
  final label = name.trim().isEmpty ? 'Caisse' : name.trim();
  final initials = label
      .split(RegExp(r'\s+'))
      .where((part) => part.isNotEmpty)
      .take(2)
      .map((part) => part[0].toUpperCase())
      .join();
  final svg =
      '''
<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160" viewBox="0 0 240 160" role="img" aria-label="$label">
  <defs>
    <linearGradient id="g" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#907CA1" />
      <stop offset="100%" stop-color="#554A63" />
    </linearGradient>
  </defs>
  <rect width="240" height="160" rx="28" fill="url(#g)" />
  <circle cx="198" cy="40" r="16" fill="rgba(255,255,255,0.18)" />
  <circle cx="42" cy="124" r="18" fill="rgba(255,255,255,0.12)" />
  <text x="120" y="96" text-anchor="middle" font-family="Arial, sans-serif" font-size="52" font-weight="700" fill="#ffffff">${initials.isEmpty ? 'CR' : initials}</text>
</svg>
'''
          .trim();
  return 'data:image/svg+xml;charset=UTF-8,${Uri.encodeComponent(svg)}';
}

class _FundInitials extends StatelessWidget {
  const _FundInitials({required this.name});
  final String name;

  @override
  Widget build(BuildContext context) {
    final parts = name.trim().split(RegExp(r'\s+'));
    final initials = parts.isEmpty
        ? '?'
        : parts.length == 1
        ? parts.first.substring(0, 1).toUpperCase()
        : '${parts.first[0]}${parts.last[0]}'.toUpperCase();
    return Container(
      width: 54,
      height: 54,
      decoration: BoxDecoration(
        color: const Color(0xFFEEE7F2),
        borderRadius: BorderRadius.circular(18),
      ),
      alignment: Alignment.center,
      child: Text(
        initials,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          color: Color(0xFF554265),
        ),
      ),
    );
  }
}

/// Dialog simple de création d'une caisse de retraite. Demande
/// utilisateur 2026-05-12 : « Fais le même type de bouton sur la page
/// caisse de retraite pour pouvoir ajouter une caisse de retraite ».
///
/// Champs : nom (obligatoire) + téléphone + audience + note ergo.
/// Les autres champs (méthode demande, délai, montant aide, site web)
/// peuvent être complétés ensuite via le dialog d'édition `_RetirementFundDialog`.
class _NewRetirementFundDialog extends StatefulWidget {
  const _NewRetirementFundDialog();

  @override
  State<_NewRetirementFundDialog> createState() =>
      _NewRetirementFundDialogState();
}

class _NewRetirementFundDialogState extends State<_NewRetirementFundDialog> {
  final DataService _dataService = DataService();
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _phoneController = TextEditingController();
  final TextEditingController _audienceController = TextEditingController();
  final TextEditingController _therapistNoteController =
      TextEditingController();

  bool _isSubmitting = false;
  String? _errorMessage;

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    _audienceController.dispose();
    _therapistNoteController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _errorMessage = 'Le nom est obligatoire');
      return;
    }
    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });
    try {
      final created = await _dataService.createRetirementFund(
        name: name,
        phone: _phoneController.text.trim(),
        audience: _audienceController.text.trim(),
        therapistNote: _therapistNoteController.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _errorMessage = 'Création impossible : $error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(28, 24, 28, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: kBrandPurple.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      LucideIcons.plus,
                      color: kBrandPurple,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'Nouvelle caisse de retraite',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF0E1116),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(LucideIcons.x, size: 20),
                    onPressed: _isSubmitting
                        ? null
                        : () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _LabeledField(
                label: 'Nom *',
                controller: _nameController,
                hint: 'ex. Klésia, AG2R, Pro BTP…',
                autofocus: true,
                enabled: !_isSubmitting,
              ),
              const SizedBox(height: 12),
              _LabeledField(
                label: 'Téléphone',
                controller: _phoneController,
                hint: 'ex. 01 23 45 67 89',
                enabled: !_isSubmitting,
              ),
              const SizedBox(height: 12),
              _LabeledField(
                label: 'Public concerné',
                controller: _audienceController,
                hint: 'ex. Salariés du BTP, fonction publique…',
                enabled: !_isSubmitting,
              ),
              const SizedBox(height: 12),
              _LabeledField(
                label: 'Note ergo (commentaire libre)',
                controller: _therapistNoteController,
                hint: 'optionnel',
                maxLines: 3,
                enabled: !_isSubmitting,
              ),
              if (_errorMessage != null) ...[
                const SizedBox(height: 12),
                Text(
                  _errorMessage!,
                  style: const TextStyle(
                    color: Color(0xFFB91C1C),
                    fontSize: 14,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _isSubmitting
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('Annuler'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: kBrandPurple,
                    ),
                    onPressed: _isSubmitting ? null : _submit,
                    child: _isSubmitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text('Créer'),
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

class _LabeledField extends StatelessWidget {
  const _LabeledField({
    required this.label,
    required this.controller,
    this.hint,
    this.maxLines = 1,
    this.autofocus = false,
    this.enabled = true,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final int maxLines;
  final bool autofocus;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: kBrandPurple,
          ),
        ),
        const SizedBox(height: 4),
        TextField(
          controller: controller,
          autofocus: autofocus,
          enabled: enabled,
          maxLines: maxLines,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: const TextStyle(color: Color(0xFF8A939D)),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFFE4E7EB)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFFE4E7EB)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: kBrandPurple, width: 1.4),
            ),
          ),
        ),
      ],
    );
  }
}

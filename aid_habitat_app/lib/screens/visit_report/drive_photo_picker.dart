import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';

import '../../components/brand_colors.dart';
import '../../services/drive_photos_service.dart';
import '../../services/external_launcher.dart';

/// Ordre de sélection : toucher une photo lui donne le numéro suivant
/// (1 pour la première), la retoucher la retire et renumérote les autres.
class DrivePhotoSelection {
  final List<String> _ids = [];

  List<String> get ids => List.unmodifiable(_ids);
  int get length => _ids.length;
  bool get isEmpty => _ids.isEmpty;

  /// Numéro affiché (1, 2, 3…) ou null si la photo n'est pas choisie.
  int? numberOf(String id) {
    final index = _ids.indexOf(id);
    return index < 0 ? null : index + 1;
  }

  void toggle(String id) {
    if (!_ids.remove(id)) _ids.add(id);
  }
}

/// Ouvre le sélecteur « Depuis le Drive ». Renvoie les photos téléchargées,
/// dans l'ordre où l'ergo les a touchées, ou null si annulé.
Future<List<DrivePhotoDownload>?> showDrivePhotoPicker({
  required BuildContext context,
  required String patientId,
  required String sectionLabel,
  DrivePhotosService? service,
  bool asDialog = false,
  String? deviceImportLabel,
  VoidCallback? onImportFromDevice,
}) {
  Widget buildScreen() => DrivePhotoPickerScreen(
    patientId: patientId,
    sectionLabel: sectionLabel,
    service: service ?? DrivePhotosService(),
    deviceImportLabel: deviceImportLabel,
    onImportFromDevice: onImportFromDevice,
  );
  if (!asDialog) {
    return Navigator.of(context).push<List<DrivePhotoDownload>>(
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => buildScreen()),
    );
  }
  // Webapp : fenêtre qui occupe environ 80 % de la page.
  return showDialog<List<DrivePhotoDownload>>(
    context: context,
    builder: (dialogContext) {
      final size = MediaQuery.of(dialogContext).size;
      return Dialog(
        insetPadding: EdgeInsets.symmetric(
          horizontal: size.width * 0.1,
          vertical: size.height * 0.1,
        ),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: SizedBox(
          width: size.width * 0.8,
          height: size.height * 0.8,
          child: buildScreen(),
        ),
      );
    },
  );
}

class DrivePhotoPickerScreen extends StatefulWidget {
  const DrivePhotoPickerScreen({
    super.key,
    required this.patientId,
    required this.sectionLabel,
    required this.service,
    this.deviceImportLabel,
    this.onImportFromDevice,
  });

  final String patientId;
  final String sectionLabel;
  final DrivePhotosService service;

  /// Petit lien de recours (photo absente du Drive) : ferme la fenêtre
  /// puis appelle [onImportFromDevice].
  final String? deviceImportLabel;
  final VoidCallback? onImportFromDevice;

  @override
  State<DrivePhotoPickerScreen> createState() => _DrivePhotoPickerScreenState();
}

class _DrivePhotoPickerScreenState extends State<DrivePhotoPickerScreen> {
  final DrivePhotoSelection _selection = DrivePhotoSelection();
  DrivePhotoListing? _listing;
  String? _error;
  bool _downloading = false;
  int _downloaded = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _listing = null;
    });
    try {
      final listing = await widget.service.listPhotos(widget.patientId);
      if (mounted) setState(() => _listing = listing);
    } catch (error) {
      if (mounted) setState(() => _error = 'Impossible de lire le Drive : $error');
    }
  }

  Future<void> _confirm() async {
    final listing = _listing;
    if (listing == null || _selection.isEmpty) return;
    final byId = {for (final photo in listing.photos) photo.id: photo};
    setState(() {
      _downloading = true;
      _downloaded = 0;
    });
    final results = <DrivePhotoDownload>[];
    try {
      for (final id in _selection.ids) {
        final photo = byId[id];
        if (photo == null) continue;
        results.add(await widget.service.downloadForImport(widget.patientId, photo));
        if (mounted) setState(() => _downloaded = results.length);
      }
      if (mounted) Navigator.of(context).pop(results);
    } catch (error) {
      if (!mounted) return;
      setState(() => _downloading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Téléchargement impossible : $error')),
      );
    }
  }

  Widget? _deviceImportLink() {
    final callback = widget.onImportFromDevice;
    if (callback == null) return null;
    return TextButton.icon(
      onPressed: _downloading
          ? null
          : () {
              Navigator.of(context).pop();
              callback();
            },
      icon: const Icon(LucideIcons.upload, size: 16),
      label: Text(widget.deviceImportLabel ?? 'Importer depuis l’appareil'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final listing = _listing;
    final count = _selection.length;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: IconButton(
          tooltip: 'Fermer',
          icon: const Icon(LucideIcons.x),
          onPressed: _downloading ? null : () => Navigator.of(context).pop(),
        ),
        title: Text('Photos du Drive · ${widget.sectionLabel}'),
        actions: [
          if (listing?.folderUrl != null)
            TextButton.icon(
              onPressed: () => openExternalUrl(listing!.folderUrl!),
              icon: const Icon(LucideIcons.externalLink, size: 18),
              label: const Text('Ouvrir dans le Drive'),
            ),
          const SizedBox(width: 8),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              style: FilledButton.styleFrom(backgroundColor: kBrandPurple),
              onPressed: count == 0 || _downloading ? null : _confirm,
              child: Text(count == 0 ? 'Ajouter' : 'Ajouter ($count)'),
            ),
          ),
        ],
      ),
      body: _buildBody(listing),
    );
  }

  Widget _buildBody(DrivePhotoListing? listing) {
    if (_downloading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('Téléchargement ${_downloaded + 1 > _selection.length ? _selection.length : _downloaded + 1} / ${_selection.length}…'),
          ],
        ),
      );
    }
    if (_error != null) {
      return _Message(
        icon: LucideIcons.cloudOff,
        text: _error!,
        action: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(onPressed: _load, child: const Text('Réessayer')),
            ?_deviceImportLink(),
          ],
        ),
      );
    }
    if (listing == null) return const Center(child: CircularProgressIndicator());
    if (!listing.available) {
      return _Message(icon: LucideIcons.folderX, text: listing.unavailableMessage, action: _deviceImportLink());
    }
    if (listing.photos.isEmpty) {
      return _Message(
        icon: LucideIcons.imageOff,
        text: 'Aucune photo dans le dossier « 4 - Photos » de ce client.',
        action: _deviceImportLink(),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Sélectionnez les photos dans l’ordre voulu : la première porte le numéro 1. '
                  'Vous pourrez encore les déplacer ensuite dans l’onglet Photos.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              ?_deviceImportLink(),
            ],
          ),
        ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 200,
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
            ),
            itemCount: listing.photos.length,
            itemBuilder: (context, index) {
              final photo = listing.photos[index];
              return _DrivePhotoTile(
                key: ValueKey(photo.id),
                photo: photo,
                number: _selection.numberOf(photo.id),
                loadThumbnail: () => widget.service.thumbnail(widget.patientId, photo.id),
                onTap: () => setState(() => _selection.toggle(photo.id)),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _DrivePhotoTile extends StatefulWidget {
  const _DrivePhotoTile({
    super.key,
    required this.photo,
    required this.number,
    required this.loadThumbnail,
    required this.onTap,
  });

  final DrivePhoto photo;
  final int? number;
  final Future<Uint8List> Function() loadThumbnail;
  final VoidCallback onTap;

  @override
  State<_DrivePhotoTile> createState() => _DrivePhotoTileState();
}

class _DrivePhotoTileState extends State<_DrivePhotoTile> {
  late final Future<Uint8List> _thumbnail = widget.loadThumbnail();

  @override
  Widget build(BuildContext context) {
    final selected = widget.number != null;
    return Semantics(
      button: true,
      selected: selected,
      label: selected ? '${widget.photo.name}, photo ${widget.number}' : widget.photo.name,
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? kBrandPurple : Colors.black12,
              width: selected ? 4 : 1,
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(selected ? 8 : 11),
            child: Stack(
              fit: StackFit.expand,
              children: [
                FutureBuilder<Uint8List>(
                  future: _thumbnail,
                  builder: (context, snapshot) {
                    if (snapshot.hasData) {
                      return Image.memory(snapshot.data!, fit: BoxFit.cover, gaplessPlayback: true);
                    }
                    if (snapshot.hasError) {
                      return const ColoredBox(
                        color: Color(0xFFF1F1F4),
                        child: Icon(LucideIcons.imageOff, color: Colors.black38),
                      );
                    }
                    return const ColoredBox(color: Color(0xFFF1F1F4));
                  },
                ),
                if (selected)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: const BoxDecoration(color: kBrandPurple, shape: BoxShape.circle),
                      child: Text(
                        '${widget.number}',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 16),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.text, this.action});

  final IconData icon;
  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: Colors.black38),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 12), action!],
          ],
        ),
      ),
    );
  }
}

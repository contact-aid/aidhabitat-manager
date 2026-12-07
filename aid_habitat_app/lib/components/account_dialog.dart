import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lucide_icons/lucide_icons.dart';

import '../models/types.dart';
import '../screens/sync_archive_screen.dart';
import '../services/connectivity_service.dart';
import '../services/data_service.dart';
import '../services/sync_repository.dart';
import '../services/sync_engine.dart';
import '../services/web_file_picker.dart';
import '../services/profile_photo_image.dart';
import 'brand_colors.dart';
import 'sync_operation_diagnostic_dialog.dart';
import 'app_error_log_dialog.dart';
import 'cached_remote_image.dart';
import 'confirmation_dialog.dart';

class AccountDialog extends StatefulWidget {
  const AccountDialog({
    super.key,
    required this.currentUser,
    this.onLogout,
    this.onReviewSync,
  });

  final Future<void> Function()? onReviewSync;

  final LocalAppUser currentUser;

  /// Called when the user taps "Se déconnecter". The dialog pops itself
  /// first, then invokes the callback so navigation can happen safely.
  final Future<void> Function()? onLogout;

  @override
  State<AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends State<AccountDialog> {
  final DataService _dataService = DataService();
  final ImagePicker _imagePicker = ImagePicker();

  bool _isUploadingPhoto = false;
  String? _photoError;
  late String _photoUrl;

  /// True quand le bouton « Forcer la sync » est en cours d'exécution.
  /// Affiche un spinner + désactive les actions pour éviter les
  /// double-taps.
  bool _isResyncing = false;

  @override
  void initState() {
    super.initState();
    // Priorité au data URL pending (= photo fraîchement uploadée pas
    // encore confirmée par le serveur, mais déjà visible localement).
    // Sans ça, après un upload depuis ce dialog, on ferme/rouvre et le
    // dialog réaffiche l'ancienne photo persistée tant que le sync
    // engine n'a pas pushé la nouvelle vers NocoDB. Demande utilisateur
    // 2026-05-07. Mêmes priorités que la sidebar (cf. sidebar.dart).
    _photoUrl = widget.currentUser.pendingProfilePhotoDataUrl.isNotEmpty
        ? widget.currentUser.pendingProfilePhotoDataUrl
        : widget.currentUser.profilePhotoUrl;
  }

  @override
  void didUpdateWidget(covariant AccountDialog old) {
    super.didUpdateWidget(old);
    // Si le parent met à jour `currentUser` (ex. AuthRoot listener
    // sync stream remplace _currentUser après un pull workspace), on
    // resynchronise `_photoUrl` pour refléter la photo courante.
    final next = widget.currentUser.pendingProfilePhotoDataUrl.isNotEmpty
        ? widget.currentUser.pendingProfilePhotoDataUrl
        : widget.currentUser.profilePhotoUrl;
    if (next != _photoUrl) {
      setState(() => _photoUrl = next);
    }
  }

  /// Recharge les données depuis NocoDB sans effacer le cache local.
  /// L'opération est bloquée si des modifications sont encore en attente,
  /// afin de ne jamais perdre une saisie ou une génération PDF différée.
  Future<void> _handleForceResync() async {
    if (_isResyncing) return;
    if (ConnectivityService().isOffline) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Hors ligne : les sauvegardes locales seront envoyées au retour '
            'de la connexion. La relecture du serveur attendra ensuite.',
          ),
        ),
      );
      return;
    }
    final confirm = await showAppConfirmationDialog<bool>(
      context: context,
      title: 'Forcer la synchronisation ?',
      message:
          'Les données seront relues depuis le serveur sans supprimer les '
          'notes ni les documents conservés sur cet appareil. Si une '
          'modification est encore en attente, elle sera préservée et la '
          'synchronisation forcée sera reportée.',
      tone: AppConfirmationTone.warning,
      icon: LucideIcons.refreshCw,
      actions: const [
        AppConfirmationAction(label: 'Annuler', value: false),
        AppConfirmationAction(
          label: 'Synchroniser',
          value: true,
          icon: LucideIcons.refreshCw,
          isPrimary: true,
        ),
      ],
    );
    if (confirm != true || !mounted) return;
    setState(() => _isResyncing = true);
    try {
      await _dataService.forceResyncFromRemote();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Synchronisation terminée — données à jour.'),
          backgroundColor: kBrandPurple,
          duration: Duration(seconds: 4),
        ),
      );
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      if (e is PendingSyncBeforeForceResyncException) {
        await _showPendingSyncDetails(total: e.count);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Synchronisation impossible : $e'),
          backgroundColor: const Color(0xFFB91C1C),
        ),
      );
    } finally {
      if (mounted) setState(() => _isResyncing = false);
    }
  }

  Future<void> _showPendingSyncDetails({int? total}) async {
    try {
      final repository = SyncRepository();
      final operations = await repository.fetchPendingDiagnostics();
      final count = total ?? await repository.countPendingOperations();
      if (!mounted) return;
      final reviewRequested = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            '$count sauvegarde${count > 1 ? 's' : ''} locale${count > 1 ? 's' : ''} en attente',
          ),
          content: SizedBox(
            width: 520,
            height: operations.isEmpty ? 110 : 320,
            child: operations.isEmpty
                ? const Text('Aucune opération en attente sur cet appareil.')
                : ListView.separated(
                    itemCount: operations.length,
                    separatorBuilder: (_, _) => const Divider(),
                    itemBuilder: (_, index) {
                      final operation = operations[index];
                      final owner = switch (operation.ownerState) {
                        'current' => 'Compte actuel',
                        'other' =>
                          (operation.ownerDisplayName?.trim().isNotEmpty ??
                                  false)
                              ? 'Autre compte : ${operation.ownerDisplayName!.trim()}'
                              : 'Autre compte',
                        'review' => 'Auteur à confirmer',
                        _ => 'Auteur non identifié',
                      };
                      final status = switch (operation.status) {
                        'pending' => 'En attente',
                        'running' => 'Envoi en cours',
                        'failed' => 'Échec',
                        'conflict' => 'Conflit',
                        _ => operation.status,
                      };
                      final error = operation.lastError?.trim();
                      return ListTile(
                        onTap: operation.ownerState == 'current'
                            ? () => showSyncOperationDiagnostic(
                                context,
                                operation.operationId,
                              )
                            : null,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '${operation.entityType} · ${operation.operationType}',
                        ),
                        subtitle: Text(
                          '$status · $owner · ${operation.attemptCount} tentative(s)'
                          '\nOpération : ${operation.operationId}\n${operation.updatedAt}'
                          '${operation.ownerState == 'current' ? '\nToucher pour le diagnostic' : ''}'
                          '${error == null || error.isEmpty ? '' : '\n$error'}',
                        ),
                        trailing: operation.canResume
                            ? TextButton(
                                onPressed: () => _resumeStaleOperation(
                                  operation,
                                  dialogContext,
                                ),
                                child: const Text('Reprendre'),
                              )
                            : operation.ownerState == 'current' &&
                                  operation.status == 'pending' &&
                                  operation.attemptCount > 0
                            ? TextButton(
                                onPressed: () => _retryPendingOperation(
                                  operation,
                                  dialogContext,
                                ),
                                child: const Text('Relancer'),
                              )
                            : null,
                      );
                    },
                  ),
          ),
          actions: [
            if (widget.onReviewSync != null)
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Résoudre les blocages'),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Fermer'),
            ),
          ],
        ),
      );
      if (reviewRequested == true && mounted) {
        final review = widget.onReviewSync;
        Navigator.of(context).pop();
        await review?.call();
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Détails indisponibles. Les sauvegardes locales sont conservées.',
          ),
          backgroundColor: Color(0xFFB91C1C),
        ),
      );
    }
  }

  Future<void> _resumeStaleOperation(
    PendingSyncDiagnostic operation,
    BuildContext detailsContext,
  ) async {
    final confirm = await showAppConfirmationDialog<bool>(
      context: detailsContext,
      title: 'Reprendre cet envoi ?',
      message:
          'Fermez les autres onglets de l’application avant de reprendre. '
          'La sauvegarde sera conservée et envoyée de nouveau avec son '
          'identifiant initial.',
      tone: AppConfirmationTone.warning,
      icon: LucideIcons.refreshCw,
      actions: const [
        AppConfirmationAction(label: 'Annuler', value: false),
        AppConfirmationAction(
          label: 'Reprendre',
          value: true,
          icon: LucideIcons.refreshCw,
          isPrimary: true,
        ),
      ],
    );
    if (confirm != true || !mounted) return;
    final resumed = await SyncRepository().resumeStaleRunningOperation(
      operationId: operation.operationId,
      observedUpdatedAt: operation.updatedAt,
    );
    if (!mounted) return;
    if (detailsContext.mounted) Navigator.of(detailsContext).pop();
    if (resumed) SyncEngine().requestSync();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          resumed
              ? 'Envoi repris. Les sauvegardes sont conservées.'
              : 'L’état a changé. Rouvrez les sauvegardes en attente.',
        ),
      ),
    );
  }

  Future<void> _retryPendingOperation(
    PendingSyncDiagnostic operation,
    BuildContext detailsContext,
  ) async {
    final retried = await SyncRepository().retryPendingOperationNow(
      operation.operationId,
    );
    if (!mounted) return;
    if (detailsContext.mounted) Navigator.of(detailsContext).pop();
    if (retried) SyncEngine().requestSync();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          retried
              ? 'Nouvel envoi lancé. La sauvegarde est conservée.'
              : 'L’état a changé. Rouvrez les sauvegardes en attente.',
        ),
      ),
    );
  }

  Future<void> _pickAndUploadPhoto() async {
    setState(() {
      _photoError = null;
      _isUploadingPhoto = true;
    });

    try {
      Uint8List? sourceBytes;
      if (kIsWeb) {
        // Copy the File directly; temporary image_picker Blob URLs can expire.
        final picked = await pickWebFile(accept: 'image/*');
        if (picked != null) sourceBytes = Uint8List.fromList(picked.bytes);
      } else {
        final picked = await _imagePicker.pickImage(
          source: ImageSource.gallery,
          maxWidth: 400,
          maxHeight: 400,
          imageQuality: 70,
        );
        if (picked != null) sourceBytes = await picked.readAsBytes();
      }
      if (sourceBytes == null) {
        if (mounted) setState(() => _isUploadingPhoto = false);
        return;
      }
      final bytes = await prepareProfilePhoto(sourceBytes);
      final dataUrl = 'data:image/jpeg;base64,${base64Encode(bytes)}';

      // Offline-first : `uploadProfilePhotoBytes` stocke le data URL
      // localement (`app_users.pending_photo_data_url`) et enqueue un
      // sync op `profile_photo`. Renvoie le data URL pour repaint
      // immédiat. Le sync engine pousse vers `/api/profile/photo` qui
      // sauvegarde dans NocoDB ergotherapeutes.
      final photoDataUrl = await _dataService.uploadProfilePhotoBytes(dataUrl);
      if (!mounted) return;
      setState(() {
        _photoUrl = photoDataUrl;
        _isUploadingPhoto = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _photoError = 'Envoi impossible : $err';
        _isUploadingPhoto = false;
      });
    }
  }

  String _initials() {
    final name = widget.currentUser.displayName.trim();
    if (name.isEmpty) return '?';
    final parts = name.split(RegExp(r'\s+'));
    if (parts.length == 1) return parts.first[0].toUpperCase();
    return (parts.first[0] + parts.last[0]).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      // Titre "Compte local" + pill offline aligné à droite sur la même
      // ligne. Le pill n'apparaît que quand ConnectivityService détecte
      // une perte de réseau — nulle part ailleurs dans l'app.
      title: Row(
        children: [
          const Expanded(
            child: Text(
              'Compte local',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          StreamBuilder<bool>(
            stream: ConnectivityService().offlineStream,
            initialData: ConnectivityService().isOffline,
            builder: (ctx, snapshot) {
              if (snapshot.data != true) return const SizedBox.shrink();
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF7ED),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.wifi_off_rounded,
                      size: 13,
                      color: Color(0xFFC2410C),
                    ),
                    SizedBox(width: 5),
                    Text(
                      'Mode hors-ligne',
                      style: TextStyle(
                        color: Color(0xFFC2410C),
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ---- Photo de profil (centrée en haut) ----
              Center(
                child: Column(
                  children: [
                    Stack(
                      // Le badge appareil photo (Positioned right=-4,
                      // bottom=-4) déborde du Stack pour donner
                      // l'effet « pastille collée au bord ». Sans
                      // `Clip.none`, le badge était coupé en bas et
                      // à droite (signalé 2026-04-29).
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: 88,
                          height: 88,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xFFEDE8F5),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: _photoUrl.isNotEmpty
                              ? CachedRemoteImage(
                                  url: _photoUrl.startsWith('data:')
                                      ? ''
                                      : _photoUrl,
                                  pendingDataUrl: _photoUrl.startsWith('data:')
                                      ? _photoUrl
                                      : null,
                                  fit: BoxFit.cover,
                                  width: 88,
                                  height: 88,
                                  errorWidget: Center(
                                    child: Text(
                                      _initials(),
                                      style: const TextStyle(
                                        fontSize: 28,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF554265),
                                      ),
                                    ),
                                  ),
                                )
                              : Center(
                                  child: Text(
                                    _initials(),
                                    style: const TextStyle(
                                      fontSize: 28,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFF554265),
                                    ),
                                  ),
                                ),
                        ),
                        Positioned(
                          right: -4,
                          bottom: -4,
                          child: Material(
                            color: kBrandPurple,
                            shape: const CircleBorder(),
                            elevation: 2,
                            child: InkWell(
                              onTap: _isUploadingPhoto
                                  ? null
                                  : _pickAndUploadPhoto,
                              customBorder: const CircleBorder(),
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: _isUploadingPhoto
                                    ? const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(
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
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _isUploadingPhoto ? null : _pickAndUploadPhoto,
                      child: Text(
                        _photoUrl.isEmpty
                            ? 'Ajouter une photo'
                            : 'Changer la photo',
                        style: const TextStyle(
                          color: kBrandPurple,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (_photoError != null)
                      Text(
                        _photoError!,
                        style: const TextStyle(
                          color: Color(0xFFB91C1C),
                          fontSize: 14,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Text(
                widget.currentUser.shortDisplayName,
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                widget.currentUser.email,
                style: TextStyle(color: Color(0xFF2B323A)),
              ),
              const SizedBox(height: 6),
              Text(
                // Demande utilisateur 2026-04-29 : « au lieu de
                // mettre 'Ergo' met 'Ergothérapeute chez +
                // nom d'entreprise (Aid'habitat) ».
                //
                // L'établissement est aujourd'hui hardcodé sur
                // « Aid'Habitat » côté Flutter (la base NocoDB n'a
                // qu'un seul établissement actif). Pour rendre ça
                // dynamique plus tard : ajouter `establishmentLabel`
                // à `LocalAppUser` (le serveur l'envoie déjà via
                // `establishmentLabel` dans `mapErgoToMember`),
                // puis remplacer la chaîne ci-dessous.
                widget.currentUser.role == LocalUserRole.ergo
                    ? "Ergothérapeute chez Aid'Habitat"
                    : widget.currentUser.role.label,
                style: TextStyle(color: Color(0xFF2B323A)),
              ),
              const SizedBox(height: 18),
              // Quick actions :
              //   • Forcer la sync — re-pull NocoDB sans effacer le cache.
              //     Refus automatique si des opérations locales attendent.
              //   • Se déconnecter — retire la session sans effacer le
              //     cache local ni les sauvegardes en attente.
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  StreamBuilder<bool>(
                    stream: ConnectivityService().offlineStream,
                    initialData: ConnectivityService().isOffline,
                    builder: (context, snapshot) {
                      final offline = snapshot.data ?? true;
                      return Tooltip(
                        message: offline
                            ? 'Connexion Internet requise'
                            : 'Relire les données du serveur',
                        child: OutlinedButton.icon(
                          onPressed:
                              offline || _isUploadingPhoto || _isResyncing
                              ? null
                              : _handleForceResync,
                          icon: _isResyncing
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                      kBrandPurple,
                                    ),
                                  ),
                                )
                              : const Icon(LucideIcons.refreshCcw, size: 16),
                          label: Text(
                            _isResyncing
                                ? 'Synchronisation…'
                                : 'Forcer la sync',
                          ),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: kBrandPurple,
                            disabledForegroundColor: const Color(0xFF6B7280),
                            disabledBackgroundColor: const Color(0xFFF3F4F6),
                            side: BorderSide(
                              color: offline
                                  ? const Color(0xFFD1D5DB)
                                  : const Color(0xFFD8CFE0),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  OutlinedButton.icon(
                    onPressed: _isUploadingPhoto || _isResyncing
                        ? null
                        : _showPendingSyncDetails,
                    icon: const Icon(LucideIcons.list, size: 16),
                    label: const Text('Sauvegardes en attente'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('open-app-error-log'),
                    onPressed: () => showAppErrorLogDialog(context),
                    icon: const Icon(LucideIcons.alertTriangle, size: 16),
                    label: const Text('Journal des erreurs'),
                  ),
                  if (widget.currentUser.role == LocalUserRole.admin)
                    OutlinedButton.icon(
                      key: const ValueKey('open-sync-archive'),
                      onPressed: _isUploadingPhoto || _isResyncing
                          ? null
                          : () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => const SyncArchiveScreen(),
                              ),
                            ),
                      icon: const Icon(LucideIcons.archive, size: 16),
                      label: const Text('Valeurs archivées'),
                    ),
                  if (widget.onLogout != null)
                    OutlinedButton.icon(
                      onPressed: _isUploadingPhoto || _isResyncing
                          ? null
                          : () async {
                              Navigator.of(context).pop();
                              await widget.onLogout!();
                            },
                      icon: const Icon(LucideIcons.logOut, size: 16),
                      label: const Text('Se déconnecter'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFB91C1C),
                        side: const BorderSide(color: Color(0xFFFCA5A5)),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Fermer'),
        ),
      ],
    );
  }
}

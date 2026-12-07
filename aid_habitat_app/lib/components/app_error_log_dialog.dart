import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_error_log.dart';

/// Affiche le journal local des erreurs (Mon compte > Journal des erreurs),
/// avec copie dans le presse-papiers pour l'envoyer au support.
Future<void> showAppErrorLogDialog(BuildContext context) async {
  var text = await AppErrorLog.instance.readAll();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) {
        final lines = text.trim().isEmpty
            ? const <String>[]
            : text.trim().split('\n');
        // Plus récent en haut : on inverse les blocs (une entrée commence
        // par une date ISO, les lignes suivantes sont sa pile d'appels).
        final blocks = <String>[];
        for (final line in lines) {
          if (blocks.isEmpty || RegExp(r'^\d{4}-\d{2}-\d{2}T').hasMatch(line)) {
            blocks.add(line);
          } else {
            blocks[blocks.length - 1] = '${blocks.last}\n$line';
          }
        }
        final display = blocks.reversed.join('\n\n');
        return AlertDialog(
          title: Text('Journal des erreurs (${blocks.length})'),
          content: SizedBox(
            width: 640,
            height: 420,
            child: blocks.isEmpty
                ? const Text('Aucune erreur enregistrée sur cet appareil.')
                : SingleChildScrollView(
                    child: SelectableText(
                      display,
                      style: const TextStyle(
                        fontFamily: 'Menlo',
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ),
          ),
          actions: [
            if (blocks.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await AppErrorLog.instance.clear();
                  text = '';
                  setDialogState(() {});
                },
                child: const Text('Effacer'),
              ),
            if (blocks.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: display));
                  if (!dialogContext.mounted) return;
                  ScaffoldMessenger.maybeOf(dialogContext)?.showSnackBar(
                    const SnackBar(content: Text('Journal copié.')),
                  );
                },
                child: const Text('Copier'),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Fermer'),
            ),
          ],
        );
      },
    ),
  );
}

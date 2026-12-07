import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

/// Saisies encore en attente d'écriture (debounce de 300 à 800 ms) à
/// enregistrer avant que iOS suspende l'app.
///
/// Quand l'ergo quitte l'app (bouton d'accueil, appel, verrouillage), iOS
/// peut la suspendre puis la fermer pour libérer de la mémoire. Un timer de
/// sauvegarde encore armé à ce moment-là ne se déclenche jamais : la dernière
/// frappe est perdue. Chaque écran qui retarde ses écritures s'inscrit ici,
/// et `MainScreen` appelle [flushAll] dès que l'app quitte le premier plan.
///
/// Le callback inscrit n'écrit que s'il reste une sauvegarde en attente :
/// l'appeler sans rien à enregistrer ne doit rien coûter.
class PendingSaves {
  PendingSaves._();

  static final _owners = <Object, Future<void> Function()>{};
  static Future<void>? _running;

  static void register(Object owner, Future<void> Function() flushIfPending) {
    _owners[owner] = flushIfPending;
  }

  static void unregister(Object owner) => _owners.remove(owner);

  /// Écrit toutes les saisies en attente. Un appel pendant qu'un autre
  /// tourne rejoint le premier. Une erreur sur un écran n'empêche pas les
  /// autres d'enregistrer.
  static Future<void> flushAll() {
    return _running ??= _flushAll().whenComplete(() => _running = null);
  }

  static Future<void> _flushAll() async {
    for (final flush in List.of(_owners.values)) {
      try {
        await flush();
      } catch (error) {
        debugPrint('[pending-saves] sauvegarde en attente non écrite : $error');
      }
    }
  }

  @visibleForTesting
  static int get registeredCount => _owners.length;
}

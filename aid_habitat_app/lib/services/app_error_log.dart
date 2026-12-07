import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:path_provider/path_provider.dart';

/// Une erreur journalisée localement.
class AppErrorEntry {
  AppErrorEntry({
    required this.at,
    required this.where,
    required this.message,
    this.stack,
    this.count = 1,
  });

  final DateTime at;
  final String where;
  final String message;
  final String? stack;

  /// Nombre d'occurrences identiques consécutives regroupées.
  int count;

  String format() {
    final buffer = StringBuffer()
      ..write(at.toIso8601String())
      ..write(' [')
      ..write(where)
      ..write('] ')
      ..write(message);
    if (count > 1) buffer.write(' (×$count)');
    if (stack != null && stack!.isNotEmpty) {
      buffer
        ..write('\n')
        ..write(stack);
    }
    return buffer.toString();
  }
}

/// Journal local des erreurs de l'app.
///
/// Avant (déc. 2026) : une quarantaine de `catch (_) {}` avalaient les
/// erreurs sans aucune trace, ce qui rendait inexplicables certaines
/// pertes de rapports de visite. Désormais chaque erreur rattrapée passe
/// par [logSwallowedError] : elle reste sans effet pour l'utilisateur
/// (même comportement qu'avant) mais elle est :
///  - affichée dans la console (`debugPrint`) ;
///  - gardée en mémoire (les [maxEntries] dernières) ;
///  - écrite dans `app_errors.log` (dossier Application Support, iOS et
///    desktop ; pas sur le web), limité à [maxFileBytes].
///
/// Le journal se consulte et se copie depuis Mon compte > Journal des
/// erreurs. Rien n'est envoyé à un service externe.
class AppErrorLog {
  AppErrorLog._();

  static final AppErrorLog instance = AppErrorLog._();

  static const int maxEntries = 300;
  static const int maxFileBytes = 512 * 1024;
  static const int _maxMessageChars = 600;
  static const int _maxStackLines = 8;
  static const String fileName = 'app_errors.log';

  final List<AppErrorEntry> _entries = <AppErrorEntry>[];
  Future<void> _writeChain = Future<void>.value();
  File? _file;
  bool _fileDisabled = kIsWeb;

  /// Les entrées en mémoire, de la plus ancienne à la plus récente.
  List<AppErrorEntry> get entries => List.unmodifiable(_entries);

  void record(String where, Object error, [StackTrace? stack]) {
    try {
      var message = error.toString().replaceAll('\n', ' ');
      if (message.length > _maxMessageChars) {
        message = '${message.substring(0, _maxMessageChars)}…';
      }
      final stackText = stack
          ?.toString()
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .take(_maxStackLines)
          .join('\n');

      final last = _entries.isEmpty ? null : _entries.last;
      if (last != null && last.where == where && last.message == message) {
        // Même erreur en rafale (boucle, listener) : on compte au lieu
        // de remplir le journal.
        last.count++;
        if (last.count == 10 || last.count == 100 || last.count == 1000) {
          _append(
            '${DateTime.now().toIso8601String()} [$where] '
            'répétée ×${last.count}',
          );
        }
        return;
      }

      final entry = AppErrorEntry(
        at: DateTime.now(),
        where: where,
        message: message,
        stack: stackText,
      );
      _entries.add(entry);
      if (_entries.length > maxEntries) {
        _entries.removeRange(0, _entries.length - maxEntries);
      }
      debugPrint('[app-error] [$where] $message');
      _append(entry.format());
    } catch (_) {
      // Le journal ne doit jamais faire planter l'app. Seul catch vide
      // volontaire : on ne peut pas journaliser l'échec du journal.
    }
  }

  /// Texte complet du journal (fichier si disponible, sinon mémoire),
  /// de la plus récente à la plus ancienne entrée de session.
  Future<String> readAll() async {
    await _writeChain;
    final file = await _resolveFile();
    if (file != null) {
      try {
        if (await file.exists()) return await file.readAsString();
      } catch (_) {
        // Lecture impossible : on retombe sur la mémoire.
      }
    }
    return _entries.map((e) => e.format()).join('\n');
  }

  Future<void> clear() async {
    _entries.clear();
    await _writeChain;
    final file = await _resolveFile();
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('[app-error] effacement du journal impossible : $error');
    }
  }

  void _append(String text) {
    if (_fileDisabled) return;
    _writeChain = _writeChain.then((_) async {
      try {
        final file = await _resolveFile();
        if (file == null) return;
        await file.writeAsString('$text\n', mode: FileMode.append, flush: true);
        final length = await file.length();
        if (length > maxFileBytes) {
          // On garde la seconde moitié (les erreurs les plus récentes).
          final content = await file.readAsString();
          final cut = content.indexOf('\n', content.length ~/ 2);
          await file.writeAsString(
            cut < 0 ? '' : content.substring(cut + 1),
            flush: true,
          );
        }
      } catch (error) {
        _fileDisabled = true;
        debugPrint('[app-error] écriture du journal désactivée : $error');
      }
    });
  }

  Future<File?> _resolveFile() async {
    if (_fileDisabled) return null;
    if (_file != null) return _file;
    try {
      final dir = await getApplicationSupportDirectory();
      if (!await dir.exists()) await dir.create(recursive: true);
      _file = File('${dir.path}/$fileName');
      return _file;
    } catch (error) {
      _fileDisabled = true;
      debugPrint('[app-error] journal fichier indisponible : $error');
      return null;
    }
  }

  @visibleForTesting
  void resetForTest({File? file}) {
    _entries.clear();
    _file = file;
    _fileDisabled = file == null;
    _writeChain = Future<void>.value();
  }

  @visibleForTesting
  Future<void> flushForTest() => _writeChain;
}

/// À appeler dans un `catch` qui ignore volontairement une erreur :
/// le comportement reste le même, mais l'erreur laisse une trace.
void logSwallowedError(String where, Object error, [StackTrace? stack]) {
  AppErrorLog.instance.record(where, error, stack);
}

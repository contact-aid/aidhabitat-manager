import 'dart:io';

import 'package:aid_habitat_app/services/app_error_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  final log = AppErrorLog.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('app_error_log_test');
  });

  tearDown(() {
    log.resetForTest();
    dir.deleteSync(recursive: true);
  });

  test('journalise une erreur avalée en mémoire et dans le fichier', () async {
    final file = File('${dir.path}/${AppErrorLog.fileName}');
    log.resetForTest(file: file);

    try {
      throw const FormatException('json invalide');
    } catch (error, stack) {
      logSwallowedError('test.parse', error, stack);
    }
    await log.flushForTest();

    expect(log.entries, hasLength(1));
    expect(log.entries.single.where, 'test.parse');
    expect(log.entries.single.message, contains('json invalide'));
    expect(file.readAsStringSync(), contains('[test.parse]'));
    expect(await log.readAll(), contains('json invalide'));
  });

  test('regroupe les erreurs identiques consécutives', () {
    log.resetForTest();
    for (var i = 0; i < 5; i++) {
      logSwallowedError('test.loop', StateError('boom'));
    }
    expect(log.entries, hasLength(1));
    expect(log.entries.single.count, 5);
  });

  test('borne le nombre d\'entrées en mémoire', () {
    log.resetForTest();
    for (var i = 0; i < AppErrorLog.maxEntries + 20; i++) {
      logSwallowedError('test.$i', StateError('e$i'));
    }
    expect(log.entries, hasLength(AppErrorLog.maxEntries));
    expect(log.entries.first.where, 'test.20');
  });

  test('effacer vide la mémoire et le fichier', () async {
    final file = File('${dir.path}/${AppErrorLog.fileName}');
    log.resetForTest(file: file);
    logSwallowedError('test.clear', StateError('x'));
    await log.flushForTest();
    await log.clear();
    expect(log.entries, isEmpty);
    expect(file.existsSync(), isFalse);
  });
}

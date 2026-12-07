import 'package:aid_habitat_app/services/pending_saves.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('écrit chaque saisie en attente, même si un écran échoue', () async {
    final written = <String>[];
    final a = Object();
    final b = Object();
    final c = Object();
    PendingSaves.register(a, () async => written.add('a'));
    PendingSaves.register(b, () async => throw StateError('dessin en cours'));
    PendingSaves.register(c, () async => written.add('c'));

    await PendingSaves.flushAll();

    expect(written, ['a', 'c']);
    PendingSaves.unregister(a);
    PendingSaves.unregister(b);
    PendingSaves.unregister(c);
    expect(PendingSaves.registeredCount, 0);
  });

  test('deux appels rapprochés partagent la même écriture', () async {
    var calls = 0;
    final owner = Object();
    PendingSaves.register(owner, () async {
      calls++;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });

    await Future.wait([PendingSaves.flushAll(), PendingSaves.flushAll()]);

    expect(calls, 1);
    PendingSaves.unregister(owner);
  });
}

import 'dart:async';
import 'dart:typed_data';

import 'package:aid_habitat_app/main.dart'
    show describeLocalStoreError, localStoreOpenTimeout;
import 'package:aid_habitat_app/services/media_cache_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE web_media_cache (
        url_hash TEXT PRIMARY KEY,
        url TEXT NOT NULL,
        bytes BLOB NOT NULL,
        fetched_at TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE TABLE note_pages (local_id TEXT, text TEXT)');
    await db.insert('note_pages', {'local_id': 'n1', 'text': 'saisie'});
  });

  tearDown(() => db.close());

  Future<void> insert(String id, int size, String fetchedAt) =>
      db.insert('web_media_cache', {
        'url_hash': id,
        'url': 'https://example.test/$id',
        'bytes': Uint8List(size),
        'fetched_at': fetchedAt,
      });

  test('le cache web garde les entrées récentes sous le plafond', () async {
    await insert('old', 400, '2026-11-01T10:00:00.000Z');
    await insert('mid', 400, '2026-12-01T10:00:00.000Z');
    await insert('new', 400, '2026-12-10T10:00:00.000Z');

    final removed = await MediaCacheService().pruneWebMediaCache(
      maxBytes: 900,
      database: db,
    );

    expect(removed, 1);
    final left = await db.query('web_media_cache', columns: ['url_hash']);
    expect(left.map((r) => r['url_hash']).toSet(), {'mid', 'new'});
    // Les saisies locales ne sont jamais touchées.
    expect(await db.query('note_pages'), hasLength(1));
  });

  test('sous le plafond, rien n\'est supprimé', () async {
    await insert('a', 10, '2026-12-01T10:00:00.000Z');
    expect(
      await MediaCacheService().pruneWebMediaCache(maxBytes: 100, database: db),
      0,
    );
    expect(await db.query('web_media_cache'), hasLength(1));
  });

  test('le web laisse plus de temps à l\'ouverture que l\'iPad', () {
    expect(localStoreOpenTimeout(web: true), const Duration(seconds: 60));
    expect(localStoreOpenTimeout(web: false), const Duration(seconds: 8));
    expect(
      describeLocalStoreError(TimeoutException('x')),
      contains('Délai dépassé'),
    );
    expect(
      describeLocalStoreError(StateError('QuotaExceededError')),
      contains('QuotaExceededError'),
    );
  });
}

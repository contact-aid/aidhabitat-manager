import 'dart:typed_data';

import 'package:aid_habitat_app/services/byte_lru_cache.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _bytes(int length) => Uint8List(length);

void main() {
  test('reste sous le plafond en sortant les entrées les plus anciennes', () {
    final cache = ByteLruCache(maxBytes: 100);
    cache['a'] = _bytes(40);
    cache['b'] = _bytes(40);
    cache['c'] = _bytes(40);

    expect(cache.totalBytes, 80);
    expect(cache['a'], isNull);
    expect(cache['b'], isNotNull);
    expect(cache['c'], isNotNull);
  });

  test('une lecture rend l’entrée la plus récente', () {
    final cache = ByteLruCache(maxBytes: 100);
    cache['a'] = _bytes(40);
    cache['b'] = _bytes(40);
    expect(cache['a'], isNotNull);
    cache['c'] = _bytes(40);

    expect(cache['a'], isNotNull);
    expect(cache['b'], isNull);
  });

  test('remplacer ou retirer une entrée garde le total juste', () {
    final cache = ByteLruCache(maxBytes: 100);
    cache['a'] = _bytes(40);
    cache['a'] = _bytes(10);
    expect(cache.totalBytes, 10);
    expect(cache.remove('a')?.length, 10);
    expect(cache.totalBytes, 0);
    expect(cache.length, 0);
  });

  test('une entrée plus grosse que le plafond n’est pas gardée', () {
    final cache = ByteLruCache(maxBytes: 100);
    cache['a'] = _bytes(20);
    final big = _bytes(200);
    expect(cache['big'] = big, same(big));
    expect(cache['big'], isNull);
    expect(cache['a'], isNotNull);
  });
}

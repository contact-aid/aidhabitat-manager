import 'dart:collection';
import 'dart:typed_data';

/// Cache mémoire d'octets plafonné en taille totale.
///
/// Remplace les `Map<String, Uint8List>` statiques des vignettes, qui
/// gardaient toutes les images vues depuis l'ouverture de l'app : sur une
/// journée de visites, la mémoire montait jusqu'à ce que iOS ferme l'app.
/// Ici, au-delà de [maxBytes], les entrées les moins récemment lues sortent
/// en premier. Une entrée sortie n'est pas perdue : l'appelant la relit
/// depuis le disque, la base locale ou le cache média.
class ByteLruCache {
  ByteLruCache({required this.maxBytes});

  final int maxBytes;
  final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();
  int _totalBytes = 0;

  int get totalBytes => _totalBytes;
  int get length => _entries.length;

  Uint8List? operator [](String key) {
    final value = _entries.remove(key);
    if (value == null) return null;
    _entries[key] = value; // devient la plus récente
    return value;
  }

  void operator []=(String key, Uint8List value) {
    remove(key);
    // Une seule entrée plus grosse que tout le budget n'est pas gardée.
    if (value.lengthInBytes > maxBytes) return;
    _entries[key] = value;
    _totalBytes += value.lengthInBytes;
    while (_totalBytes > maxBytes && _entries.isNotEmpty) {
      final oldest = _entries.keys.first;
      remove(oldest);
    }
  }

  Uint8List? remove(String key) {
    final value = _entries.remove(key);
    if (value != null) _totalBytes -= value.lengthInBytes;
    return value;
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
  }
}

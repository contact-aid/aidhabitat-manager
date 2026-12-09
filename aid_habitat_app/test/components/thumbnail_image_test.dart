import 'package:aid_habitat_app/components/thumbnail_image.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('décode à la taille affichée, par paliers de 128 px', () {
    expect(thumbnailDecodeWidth(150, 2), 384);
    expect(thumbnailDecodeWidth(64, 1), 128);
    expect(thumbnailDecodeWidth(300, 2), 640);
  });

  test('reste borné quand la largeur est inconnue ou immense', () {
    expect(thumbnailDecodeWidth(double.infinity, 2), 1024);
    expect(thumbnailDecodeWidth(0, 2), 1024);
    expect(thumbnailDecodeWidth(5000, 2), 2048);
  });
}

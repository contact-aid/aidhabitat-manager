import 'package:flutter/widgets.dart';

/// Largeur en pixels à laquelle décoder une vignette affichée sur
/// [logicalWidth] points d'écran.
///
/// Arrondie au palier de 128 px supérieur : les petits changements de
/// taille (rotation, ouverture d'un panneau) réutilisent la même image
/// décodée au lieu d'en créer une nouvelle.
int thumbnailDecodeWidth(double logicalWidth, double devicePixelRatio) {
  if (!logicalWidth.isFinite || logicalWidth <= 0) return 1024;
  final pixels = (logicalWidth * devicePixelRatio).ceil();
  final stepped = ((pixels + 127) ~/ 128) * 128;
  return stepped.clamp(128, 2048);
}

/// Image de vignette décodée à sa taille d'affichage, pas en pleine
/// résolution.
///
/// Sans ça, une vignette de 150 points décodait la photo entière (environ
/// 48 Mo en mémoire pour 12 mégapixels) et une grille de photos suffisait à
/// faire fermer l'app par iOS. L'image n'est jamais agrandie au-delà de sa
/// taille d'origine. À réserver aux vignettes : une vue qu'on peut zoomer
/// doit garder la pleine résolution.
class ThumbnailImage extends StatelessWidget {
  const ThumbnailImage({
    super.key,
    required this.image,
    this.fit = BoxFit.contain,
    this.gaplessPlayback = true,
    this.errorBuilder,
  });

  final ImageProvider image;
  final BoxFit fit;
  final bool gaplessPlayback;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final ratio = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
        return Image(
          image: ResizeImage(
            image,
            width: thumbnailDecodeWidth(constraints.maxWidth, ratio),
            policy: ResizeImagePolicy.fit,
          ),
          fit: fit,
          gaplessPlayback: gaplessPlayback,
          errorBuilder: errorBuilder,
        );
      },
    );
  }
}

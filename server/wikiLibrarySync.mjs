// Synchro Bibliothèque (wiki) magasin local → NocoDB.
//
// Une image en data URL va dans `photo_base64`, une URL dans `photos`
// (colonne historique). Avant ce module, la synchro périodique recopiait
// la data URL lue dans `photo_base64` vers `photos` : NocoDB refusait
// (> 100 000 caractères), la ligne n'était jamais considérée à jour et la
// synchro échouait à chaque chargement de la Bibliothèque.

const text = (value) => (value == null ? '' : String(value)).trim();

export const isDataImageUrl = (value) => text(value).startsWith('data:');

/** Colonnes NocoDB à écrire pour une image donnée. */
export const wikiImageColumns = (imageUrl) => {
  const url = text(imageUrl);
  return isDataImageUrl(url)
    ? { photos: '', photo_base64: url }
    : { photos: url, photo_base64: '' };
};

/**
 * Vrai quand l'image de l'élément local est déjà celle de la ligne NocoDB.
 * `mappedImageUrl` est l'URL telle que la lecture NocoDB la présente
 * (data URL telle quelle, sinon URL rendue absolue) : le magasin local est
 * construit à partir de cette lecture, on compare donc aux deux formes.
 * Dans ce cas les colonnes image ne sont pas réécrites du tout, ce qui
 * évite de recompresser (donc dégrader) une photo déjà stockée.
 */
export const isWikiImageUnchanged = ({
  desiredImageUrl,
  photoBase64,
  photos,
  mappedImageUrl,
}) => {
  const desired = text(desiredImageUrl);
  const stored = text(photoBase64) || text(photos);
  return desired === stored || (Boolean(desired) && desired === text(mappedImageUrl));
};

/**
 * Champs image à envoyer pour une ligne : `{}` si rien ne change, sinon
 * les deux colonnes, la data URL étant ramenée sous la limite NocoDB.
 */
export const wikiImagePatch = async ({ desiredImageUrl, existing, fitImage }) => {
  if (existing && isWikiImageUnchanged({ desiredImageUrl, ...existing })) {
    return { changed: false, fields: {} };
  }
  const fitted = await fitImage(text(desiredImageUrl));
  return { changed: true, fields: wikiImageColumns(fitted) };
};

// Retrouve le dossier Google Drive d'un dossier de l'app.
//
// Les dossiers importés d'Airtable ont `dossier_id = "airtable:<recDossier>"`.
// Le dossier Airtable pointe vers sa fiche Client (« No Client »), et la fiche
// Client porte les liens Drive créés par le CRM :
//   - « URL 4 - Photos »    → photos de l'app
//   - « URL 1 - Documents » → documents scannés sur place et autres fichiers
//   - « URL 2 - Diag et PFs » → rapport de visite généré par l'app
//   - « URL Drive »         → dossier racine du client (repli)
//
// Airtable reste en lecture seule ici : on ne fait que des GET.

import { AIRTABLE_ADAPTATION } from './airtableAdaptation.mjs';
import { extractDriveFolderId } from './googleDrive.mjs';

export const DRIVE_CLIENT_FIELDS = Object.freeze({
  photos: 'URL 4 - Photos',
  documents: 'URL 1 - Documents',
  reports: 'URL 2 - Diag et PFs',
  root: 'URL Drive',
});

const AIRTABLE_DOSSIER_PATTERN = /^airtable:(rec[A-Za-z0-9]{14})$/;

export const airtableDossierRecordId = (dossierId) => {
  const match = String(dossierId || '').trim().match(AIRTABLE_DOSSIER_PATTERN);
  return match ? match[1] : null;
};

/**
 * Rapport (tag « Rapport ») → « 2 - Diag et PFs » ; photo (JPG, PNG, HEIC…)
 * → « 4 - Photos » ; le reste (scans…) → « 1 - Documents ».
 */
export const driveCategoryForDocument = ({ mimeType = '', fileName = '', tags = [] } = {}) => {
  if ((Array.isArray(tags) ? tags : []).some((tag) => String(tag).trim().toLowerCase() === 'rapport')) {
    return 'reports';
  }
  if (String(mimeType).toLowerCase().startsWith('image/')) return 'photos';
  if (/\.(jpe?g|png|heic|heif|webp|gif)$/i.test(String(fileName))) return 'photos';
  return 'documents';
};

export const pickDriveFolder = (folders, category) => {
  if (!folders) return null;
  return folders[category] || folders.root || null;
};

export const createDriveFolderResolver = ({
  token,
  fetchImpl = globalThis.fetch,
  baseId = AIRTABLE_ADAPTATION.baseId,
  dossiersTableId = AIRTABLE_ADAPTATION.dossiersTableId,
  clientsTableId = AIRTABLE_ADAPTATION.clientsTableId,
  cacheTtlMs = 10 * 60 * 1000,
  now = () => Date.now(),
} = {}) => {
  if (!token) throw new TypeError('AIRTABLE_TOKEN absent');
  const cache = new Map();

  const getRecord = async (tableId, recordId) => {
    const url = `https://api.airtable.com/v0/${baseId}/${tableId}/${recordId}`;
    for (let attempt = 0; attempt < 4; attempt++) {
      const response = await fetchImpl(url, {
        headers: { Authorization: `Bearer ${token}` },
        redirect: 'error',
        signal: AbortSignal.timeout(15000),
      });
      if (response.status === 404) return null;
      if (response.status === 429 && attempt < 3) {
        await new Promise((resolve) => setTimeout(resolve, 1000 * (attempt + 1)));
        continue;
      }
      if (!response.ok) throw new Error(`Airtable HTTP ${response.status}`);
      return response.json();
    }
    return null;
  };

  /**
   * Renvoie `{ photos, documents, reports, root, airtableClientRecordId }` (IDs de
   * dossiers Drive, null si absents) ou null si le dossier n'est pas relié
   * à une fiche Client Airtable.
   */
  return async (dossierId) => {
    const dossierRecordId = airtableDossierRecordId(dossierId);
    if (!dossierRecordId) return null;
    const hit = cache.get(dossierRecordId);
    if (hit && hit.expiresAt > now()) return hit.value;

    const dossier = await getRecord(dossiersTableId, dossierRecordId);
    const clientId = (dossier?.fields?.['No Client'] || [])
      .find((id) => /^rec[A-Za-z0-9]{14}$/.test(String(id)));
    let value = null;
    if (clientId) {
      const client = await getRecord(clientsTableId, clientId);
      const fields = client?.fields || {};
      value = {
        airtableClientRecordId: clientId,
        photos: extractDriveFolderId(fields[DRIVE_CLIENT_FIELDS.photos]),
        documents: extractDriveFolderId(fields[DRIVE_CLIENT_FIELDS.documents]),
        reports: extractDriveFolderId(fields[DRIVE_CLIENT_FIELDS.reports]),
        root: extractDriveFolderId(fields[DRIVE_CLIENT_FIELDS.root]),
      };
    }
    // Un client sans dossier Drive aujourd'hui peut en avoir un demain :
    // on ne garde l'absence en cache que peu de temps.
    const hasFolder = Boolean(value && (value.photos || value.documents || value.reports || value.root));
    cache.set(dossierRecordId, { value, expiresAt: now() + (hasFolder ? cacheTtlMs : 60_000) });
    return value;
  };
};

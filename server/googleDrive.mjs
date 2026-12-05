// Client Google Drive minimal (sans dépendance) pour ranger les photos et
// documents de l'app dans le dossier Drive du bénéficiaire.
//
// Deux façons de s'authentifier, au choix (variables d'environnement) :
//   1. Compte de service Google :
//        GOOGLE_DRIVE_SERVICE_ACCOUNT_JSON = contenu JSON de la clé
//        (texte brut ou encodé en base64). Le compte de service doit être
//        ajouté en « Éditeur » sur le Drive partagé ou les dossiers clients.
//   2. OAuth d'un compte Google existant :
//        GOOGLE_DRIVE_CLIENT_ID, GOOGLE_DRIVE_CLIENT_SECRET,
//        GOOGLE_DRIVE_REFRESH_TOKEN (scope https://www.googleapis.com/auth/drive)
//
// Sans ces variables, `createGoogleDriveClientFromEnv` renvoie null et
// l'app continue de tout garder dans NocoDB, comme avant.

import crypto from 'node:crypto';

const TOKEN_URL = 'https://oauth2.googleapis.com/token';
const DRIVE_SCOPE = 'https://www.googleapis.com/auth/drive';
const API = 'https://www.googleapis.com/drive/v3';
const UPLOAD_API = 'https://www.googleapis.com/upload/drive/v3';

const base64Url = (value) => Buffer.from(value).toString('base64url');

export const parseServiceAccountJson = (raw) => {
  const text = String(raw || '').trim();
  if (!text) return null;
  const json = text.startsWith('{') ? text : Buffer.from(text, 'base64').toString('utf8');
  const parsed = JSON.parse(json);
  if (!parsed.client_email || !parsed.private_key) {
    throw new Error('Clé de compte de service Google incomplète (client_email / private_key)');
  }
  return parsed;
};

/** Extrait l'ID d'un dossier Drive depuis une URL « drive/folders/<id> » ou un ID nu. */
export const extractDriveFolderId = (value) => {
  const text = String(value || '').trim();
  if (!text) return null;
  const fromUrl = text.match(/\/folders\/([A-Za-z0-9_-]{10,})/);
  if (fromUrl) return fromUrl[1];
  const fromQuery = text.match(/[?&]id=([A-Za-z0-9_-]{10,})/);
  if (fromQuery) return fromQuery[1];
  return /^[A-Za-z0-9_-]{10,}$/.test(text) ? text : null;
};

export const md5Hex = (buffer) => crypto.createHash('md5').update(buffer).digest('hex');

export const createGoogleDriveClient = ({
  serviceAccount = null,
  oauth = null,
  fetchImpl = globalThis.fetch,
  now = () => Date.now(),
  timeoutMs = 120_000,
} = {}) => {
  if (!serviceAccount && !oauth) throw new Error('Aucun identifiant Google Drive');
  let cached = null;

  const fetchToken = async () => {
    let body;
    if (serviceAccount) {
      const iat = Math.floor(now() / 1000);
      const header = base64Url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
      const claims = base64Url(JSON.stringify({
        iss: serviceAccount.client_email,
        scope: DRIVE_SCOPE,
        aud: TOKEN_URL,
        iat,
        exp: iat + 3600,
        ...(serviceAccount.subject ? { sub: serviceAccount.subject } : {}),
      }));
      const signature = crypto.createSign('RSA-SHA256')
        .update(`${header}.${claims}`)
        .sign(serviceAccount.private_key)
        .toString('base64url');
      body = new URLSearchParams({
        grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        assertion: `${header}.${claims}.${signature}`,
      });
    } else {
      body = new URLSearchParams({
        grant_type: 'refresh_token',
        client_id: oauth.clientId,
        client_secret: oauth.clientSecret,
        refresh_token: oauth.refreshToken,
      });
    }
    const response = await fetchImpl(TOKEN_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body,
      signal: AbortSignal.timeout(20_000),
    });
    if (!response.ok) throw new Error(`Google OAuth HTTP ${response.status}`);
    const payload = await response.json();
    if (!payload.access_token) throw new Error('Google OAuth : jeton absent');
    cached = {
      token: payload.access_token,
      expiresAt: now() + Math.max(60, Number(payload.expires_in) || 3600) * 1000 - 60_000,
    };
    return cached.token;
  };

  const accessToken = async () => (cached && cached.expiresAt > now() ? cached.token : fetchToken());

  const request = async (url, init = {}) => {
    const response = await fetchImpl(url, {
      ...init,
      headers: { Authorization: `Bearer ${await accessToken()}`, ...(init.headers || {}) },
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (!response.ok) {
      const detail = await response.text().catch(() => '');
      const error = new Error(`Google Drive HTTP ${response.status}${detail ? ` : ${detail.slice(0, 300)}` : ''}`);
      error.status = response.status;
      throw error;
    }
    return response;
  };

  const FILE_FIELDS = 'id,name,md5Checksum,size,webViewLink,parents,trashed';

  return {
    /**
     * Envoi « resumable » en deux temps : fonctionne pour toutes les tailles
     * (photos de quelques Mo comme rapports PDF de 15 Mo).
     */
    async uploadFile({ folderId, name, mimeType, buffer, appProperties = {} }) {
      if (!folderId) throw new Error('Dossier Drive manquant');
      const init = await request(
        `${UPLOAD_API}/files?uploadType=resumable&supportsAllDrives=true&fields=${FILE_FIELDS}`,
        {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json; charset=UTF-8',
            'X-Upload-Content-Type': mimeType || 'application/octet-stream',
            'X-Upload-Content-Length': String(buffer.length),
          },
          body: JSON.stringify({ name, parents: [folderId], appProperties }),
        },
      );
      const location = init.headers.get('location');
      if (!location) throw new Error('Google Drive : URL d’envoi absente');
      const done = await request(location, {
        method: 'PUT',
        headers: { 'Content-Type': mimeType || 'application/octet-stream' },
        body: buffer,
      });
      return done.json();
    },

    async getFile(fileId) {
      const response = await request(
        `${API}/files/${encodeURIComponent(fileId)}?supportsAllDrives=true&fields=${FILE_FIELDS}`,
      );
      return response.json();
    },

    /** Retrouve un fichier déjà envoyé (reprise après coupure) par sa propriété app. */
    async findByAppProperty(key, value) {
      const q = `appProperties has { key='${key}' and value='${String(value).replace(/'/g, "\\'")}' } and trashed=false`;
      const response = await request(
        `${API}/files?q=${encodeURIComponent(q)}&supportsAllDrives=true&includeItemsFromAllDrives=true&corpora=allDrives&fields=files(${FILE_FIELDS})&pageSize=10`,
      );
      const payload = await response.json();
      return Array.isArray(payload.files) ? payload.files : [];
    },

    /** Fichiers (non supprimés) directement dans un dossier, avec leur MD5. */
    async listFolderFiles(folderId, { max = 2000 } = {}) {
      const q = `'${String(folderId).replace(/'/g, "\\'")}' in parents and trashed=false`;
      const files = [];
      let pageToken = '';
      do {
        const response = await request(
          `${API}/files?q=${encodeURIComponent(q)}&supportsAllDrives=true&includeItemsFromAllDrives=true`
          + `&fields=nextPageToken,files(${FILE_FIELDS})&pageSize=1000${pageToken ? `&pageToken=${encodeURIComponent(pageToken)}` : ''}`,
        );
        const payload = await response.json();
        files.push(...(Array.isArray(payload.files) ? payload.files : []));
        pageToken = payload.nextPageToken || '';
      } while (pageToken && files.length < max);
      return files;
    },

    /** Images directement dans un dossier (sélecteur « Depuis le Drive »). */
    async listFolderImages(folderId, { max = 500 } = {}) {
      const q = `'${String(folderId).replace(/'/g, "\\'")}' in parents and trashed=false and mimeType contains 'image/'`;
      const fields = 'nextPageToken,files(id,name,mimeType,size,md5Checksum,createdTime,modifiedTime,thumbnailLink,webViewLink,parents,imageMediaMetadata(width,height,time,rotation))';
      const files = [];
      let pageToken = '';
      do {
        const response = await request(
          `${API}/files?q=${encodeURIComponent(q)}&supportsAllDrives=true&includeItemsFromAllDrives=true`
          + `&orderBy=createdTime desc&fields=${encodeURIComponent(fields)}&pageSize=200${pageToken ? `&pageToken=${encodeURIComponent(pageToken)}` : ''}`,
        );
        const payload = await response.json();
        files.push(...(Array.isArray(payload.files) ? payload.files : []));
        pageToken = payload.nextPageToken || '';
      } while (pageToken && files.length < max);
      return files.slice(0, max);
    },

    /** Métadonnées d'une image, avec son dossier parent et sa vignette. */
    async getImageFile(fileId) {
      const response = await request(
        `${API}/files/${encodeURIComponent(fileId)}?supportsAllDrives=true`
        + '&fields=id,name,mimeType,size,md5Checksum,parents,trashed,thumbnailLink,webViewLink',
      );
      return response.json();
    },

    /** Télécharge une vignette Google (lien thumbnailLink) avec le jeton Drive. */
    async downloadThumbnail(thumbnailLink, size = 400) {
      const url = String(thumbnailLink || '').replace(/=s\d+(-[a-z0-9-]+)?$/i, `=s${size}`);
      if (!/^https:\/\/[a-z0-9.-]+\.(googleusercontent|google)\.com\//i.test(url)) {
        throw new Error('Lien de vignette Drive inattendu');
      }
      const response = await request(url, { redirect: 'follow' });
      return {
        buffer: Buffer.from(await response.arrayBuffer()),
        mimeType: response.headers.get('content-type') || 'image/jpeg',
      };
    },

    async downloadFile(fileId) {
      const response = await request(
        `${API}/files/${encodeURIComponent(fileId)}?alt=media&supportsAllDrives=true`,
      );
      return Buffer.from(await response.arrayBuffer());
    },
  };
};

export const createGoogleDriveClientFromEnv = (env = process.env, options = {}) => {
  const serviceAccount = parseServiceAccountJson(env.GOOGLE_DRIVE_SERVICE_ACCOUNT_JSON);
  if (serviceAccount) {
    // Option : agir au nom d'un utilisateur Workspace (délégation de domaine).
    if (env.GOOGLE_DRIVE_IMPERSONATE) serviceAccount.subject = env.GOOGLE_DRIVE_IMPERSONATE;
    return createGoogleDriveClient({ serviceAccount, ...options });
  }
  if (env.GOOGLE_DRIVE_CLIENT_ID && env.GOOGLE_DRIVE_CLIENT_SECRET && env.GOOGLE_DRIVE_REFRESH_TOKEN) {
    return createGoogleDriveClient({
      oauth: {
        clientId: env.GOOGLE_DRIVE_CLIENT_ID,
        clientSecret: env.GOOGLE_DRIVE_CLIENT_SECRET,
        refreshToken: env.GOOGLE_DRIVE_REFRESH_TOKEN,
      },
      ...options,
    });
  }
  return null;
};

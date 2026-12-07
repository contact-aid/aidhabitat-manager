import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'app_config.dart';
import 'nocodb_api_client.dart' show SyncSessionScope;
import 'byte_lru_cache.dart';
import 'app_error_log.dart';

/// Photo rangée dans le dossier « 4 - Photos » du client sur Google Drive.
class DrivePhoto {
  const DrivePhoto({
    required this.id,
    required this.name,
    this.createdTime,
    this.width,
    this.height,
  });

  final String id;
  final String name;
  final String? createdTime;
  final int? width;
  final int? height;

  factory DrivePhoto.fromJson(Map<String, dynamic> json) => DrivePhoto(
    id: '${json['id'] ?? ''}',
    name: '${json['name'] ?? ''}',
    createdTime: json['createdTime'] as String?,
    width: (json['width'] as num?)?.toInt(),
    height: (json['height'] as num?)?.toInt(),
  );
}

class DrivePhotoListing {
  const DrivePhotoListing({
    required this.available,
    required this.photos,
    this.reason,
    this.folderUrl,
  });

  final bool available;
  final List<DrivePhoto> photos;

  /// `drive_not_configured` ou `no_photos_folder` quand [available] est faux.
  final String? reason;

  /// Lien du dossier « 4 - Photos » (bouton « Ouvrir dans le Drive »).
  final String? folderUrl;

  String get unavailableMessage {
    switch (reason) {
      case 'no_photos_folder':
        return 'Ce client n’a pas encore de dossier « 4 - Photos » dans le Drive.';
      case 'drive_not_configured':
        return 'Le Drive n’est pas encore relié à l’application.';
      default:
        return 'Photos du Drive indisponibles pour ce dossier.';
    }
  }
}

/// Photo du Drive prête à importer : JPEG réduit par le serveur et tag
/// `drive-source:<id>` pour que le serveur relie la photo à l'original
/// au lieu d'en déposer une seconde copie dans le Drive.
class DrivePhotoDownload {
  const DrivePhotoDownload({
    required this.bytes,
    required this.fileName,
    required this.sourceTag,
  });

  final Uint8List bytes;
  final String fileName;
  final String sourceTag;
}

class DrivePhotosService {
  DrivePhotosService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;
  final ByteLruCache _thumbnailCache = ByteLruCache(maxBytes: 16 * 1024 * 1024);

  static const _listTimeout = Duration(seconds: 30);
  static const _fileTimeout = Duration(seconds: 90);

  String get _baseUrl => AppConfig.apiBaseUrl.replaceAll(RegExp(r'/$'), '');

  Map<String, String> get _headers => {
    'X-App-Session': SyncSessionScope.requestToken,
  };

  Uri _uri(String patientId, [String? fileId, String? suffix, Map<String, String>? query]) {
    final segments = [
      'api',
      'drive-photos',
      patientId,
      if (fileId != null) fileId,
      if (suffix != null) suffix,
    ];
    return Uri.parse(
      '$_baseUrl/${segments.map(Uri.encodeComponent).join('/')}',
    ).replace(queryParameters: query);
  }

  String _errorMessage(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['error'] is String) return decoded['error'] as String;
    } catch (error, stack) {
      logSwallowedError('drive_photos_service._errorMessage', error, stack);
    }
    return 'Erreur serveur (${response.statusCode})';
  }

  Future<DrivePhotoListing> listPhotos(String patientId) async {
    final response = await _client
        .get(_uri(patientId), headers: _headers)
        .timeout(_listTimeout);
    if (response.statusCode != 200) throw Exception(_errorMessage(response));
    final data = (jsonDecode(response.body) as Map)['data'] as Map? ?? const {};
    final photos = (data['photos'] as List? ?? const [])
        .whereType<Map>()
        .map((p) => DrivePhoto.fromJson(Map<String, dynamic>.from(p)))
        .where((p) => p.id.isNotEmpty)
        .toList(growable: false);
    return DrivePhotoListing(
      available: data['available'] == true,
      reason: data['reason'] as String?,
      folderUrl: data['folderUrl'] as String?,
      photos: photos,
    );
  }

  Future<Uint8List> thumbnail(String patientId, String fileId, {int size = 400}) async {
    final key = '$patientId/$fileId/$size';
    final cached = _thumbnailCache[key];
    if (cached != null) return cached;
    final response = await _client
        .get(_uri(patientId, fileId, 'thumbnail', {'size': '$size'}), headers: _headers)
        .timeout(_fileTimeout);
    if (response.statusCode != 200) throw Exception(_errorMessage(response));
    return _thumbnailCache[key] = response.bodyBytes;
  }

  Future<DrivePhotoDownload> downloadForImport(String patientId, DrivePhoto photo) async {
    final response = await _client
        .get(_uri(patientId, photo.id, 'content'), headers: _headers)
        .timeout(_fileTimeout);
    if (response.statusCode != 200) throw Exception(_errorMessage(response));
    final headerName = response.headers['x-drive-file-name'];
    final fileName = headerName != null && headerName.isNotEmpty
        ? Uri.decodeComponent(headerName)
        : '${photo.name.replaceAll(RegExp(r'\.[^.]+$'), '')}.jpg';
    return DrivePhotoDownload(
      bytes: response.bodyBytes,
      fileName: fileName,
      sourceTag: response.headers['x-drive-source-tag'] ?? '$kDriveSourceTagPrefix${photo.id}',
    );
  }
}

/// Préfixe du tag qui relie une photo de l'app à son original Drive.
const String kDriveSourceTagPrefix = 'drive-source:';

bool isDriveSourceTag(String tag) => tag.startsWith(kDriveSourceTagPrefix);

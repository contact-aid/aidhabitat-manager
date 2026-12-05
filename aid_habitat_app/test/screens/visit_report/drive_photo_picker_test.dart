import 'dart:convert';
import 'dart:typed_data';

import 'package:aid_habitat_app/screens/visit_report/drive_photo_picker.dart';
import 'package:aid_habitat_app/services/drive_photos_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// PNG 1×1 transparent.
final Uint8List _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

MockClient _mockDrive({List<String> ids = const ['photoA000001', 'photoB000002', 'photoC000003']}) {
  return MockClient((request) async {
    final path = request.url.path;
    if (path.endsWith('/thumbnail')) return http.Response.bytes(_png, 200);
    if (path.endsWith('/content')) {
      final id = request.url.pathSegments[request.url.pathSegments.length - 2];
      return http.Response.bytes(utf8.encode('jpeg-$id'), 200, headers: {
        'x-drive-file-name': Uri.encodeComponent('$id.jpg'),
        'x-drive-source-tag': 'drive-source:$id',
      });
    }
    return http.Response(
      jsonEncode({
        'success': true,
        'data': {
          'available': true,
          'folderUrl': 'https://drive.google.com/drive/folders/PHOTOS',
          'photos': [for (final id in ids) {'id': id, 'name': '$id.heic'}],
        },
      }),
      200,
    );
  });
}

void main() {
  test('numérotation : 1 sur la première touchée, renumérote après retrait', () {
    final selection = DrivePhotoSelection();
    selection.toggle('b');
    selection.toggle('a');
    selection.toggle('c');
    expect(selection.numberOf('b'), 1);
    expect(selection.numberOf('a'), 2);
    expect(selection.numberOf('c'), 3);
    selection.toggle('b');
    expect(selection.numberOf('b'), isNull);
    expect(selection.ids, ['a', 'c']);
    expect(selection.numberOf('c'), 2);
  });

  test('service : dossier sans « 4 - Photos » → message clair', () async {
    final service = DrivePhotosService(
      client: MockClient((_) async => http.Response(
        jsonEncode({'success': true, 'data': {'available': false, 'reason': 'no_photos_folder', 'photos': []}}),
        200,
      )),
    );
    final listing = await service.listPhotos('p1');
    expect(listing.available, isFalse);
    expect(listing.unavailableMessage, contains('4 - Photos'));
  });

  testWidgets('sélecteur : renvoie les photos dans l’ordre des touches', (tester) async {
    final service = DrivePhotosService(client: _mockDrive());
    List<DrivePhotoDownload>? result;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            result = await showDrivePhotoPicker(
              context: context,
              patientId: 'p1',
              sectionLabel: 'Logement',
              service: service,
            );
          },
          child: const Text('ouvrir'),
        ),
      ),
    ));
    await tester.tap(find.text('ouvrir'));
    await tester.pumpAndSettle();

    expect(find.text('Ouvrir dans le Drive'), findsOneWidget);
    final tiles = find.byWidgetPredicate((w) => w is GestureDetector && w.child is AnimatedContainer);
    expect(tiles, findsNWidgets(3));

    await tester.tap(tiles.at(2));
    await tester.pump();
    await tester.tap(tiles.at(0));
    await tester.pump();
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('Ajouter (2)'), findsOneWidget);

    await tester.tap(find.text('Ajouter (2)'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.map((d) => d.sourceTag), ['drive-source:photoC000003', 'drive-source:photoA000001']);
    expect(result!.first.fileName, 'photoC000003.jpg');
  });

  testWidgets('webapp : fenêtre 80 % et lien « Importer depuis l’ordinateur »', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var deviceImport = 0;
    List<DrivePhotoDownload>? result = const [];
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            result = await showDrivePhotoPicker(
              context: context,
              patientId: 'p1',
              sectionLabel: 'Logement',
              service: DrivePhotosService(client: _mockDrive()),
              asDialog: true,
              deviceImportLabel: 'Importer depuis l’ordinateur',
              onImportFromDevice: () => deviceImport++,
            );
          },
          child: const Text('ouvrir'),
        ),
      ),
    ));
    await tester.tap(find.text('ouvrir'));
    await tester.pumpAndSettle();
    final dialogSize = tester.getSize(find.byType(DrivePhotoPickerScreen));
    expect(dialogSize.width, closeTo(1280, 1));
    expect(dialogSize.height, closeTo(800, 1));
    await tester.tap(find.text('Importer depuis l’ordinateur'));
    await tester.pumpAndSettle();
    expect(deviceImport, 1);
    expect(result, isNull);
    expect(find.byType(DrivePhotoPickerScreen), findsNothing);
  });
}

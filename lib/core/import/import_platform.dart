// Platform boundary for imports (Module 7): file picking, the camera,
// PDF text / OCR, shares from other apps, and app-private staging. Each
// part is an interface so tests never touch plugins or channels.
//
// Privacy: everything runs on the device. There is no upload path here.
// PDF passwords are passed through in memory only.

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

/// A file to import. [deleteSource] is true when [path] is a temporary
/// copy (picker cache, share inbox) that must be removed after staging.
class IncomingFile {
  const IncomingFile({
    required this.path,
    required this.name,
    required this.mimeType,
    this.deleteSource = true,
  });

  final String path;
  final String name;
  final String mimeType;
  final bool deleteSource;
}

/// One shared item: a file or plain text.
class SharedItem {
  const SharedItem.file(IncomingFile this.file) : text = null;
  const SharedItem.text(String this.text) : file = null;

  final IncomingFile? file;
  final String? text;
}

String formatForFile(String name, String mimeType) {
  final lower = name.toLowerCase();
  if (mimeType == 'application/pdf' || lower.endsWith('.pdf')) {
    return 'pdf';
  }
  if (mimeType.contains('csv') ||
      lower.endsWith('.csv') ||
      lower.endsWith('.txt') && mimeType.contains('comma')) {
    return 'csv';
  }
  if (mimeType.startsWith('image/') ||
      RegExp(r'\.(jpe?g|png|webp|heic|bmp)$').hasMatch(lower)) {
    return 'image';
  }
  if (mimeType.startsWith('text/') || lower.endsWith('.txt')) {
    return 'text';
  }
  return 'other';
}

// -----------------------------------------------------------------
// Reading documents.
// -----------------------------------------------------------------

class PdfPasswordRequiredException implements Exception {
  const PdfPasswordRequiredException({required this.wrongPassword});

  final bool wrongPassword;
}

class DocumentReadException implements Exception {
  const DocumentReadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Text of a document, page by page.
class DocumentText {
  const DocumentText(this.pages, {this.usedOcr = false});

  final List<String> pages;
  final bool usedOcr;

  String get text => pages.join('\n');
}

abstract class DocumentReader {
  /// PDF text; scanned pages (no text layer) go through OCR. Throws
  /// [PdfPasswordRequiredException] for protected PDFs without (or with
  /// a wrong) [password].
  Future<DocumentText> readPdf(String path, {String? password});

  /// On-device OCR of an image.
  Future<DocumentText> readImage(String path);
}

class PlatformDocumentReader implements DocumentReader {
  PlatformDocumentReader();

  static const _channel = MethodChannel('expense_tracker/import');

  Future<String> _ocr(String path) async {
    final recognizer = TextRecognizer();
    try {
      final result = await recognizer.processImage(
        InputImage.fromFilePath(path),
      );
      return result.text;
    } finally {
      await recognizer.close();
    }
  }

  @override
  Future<DocumentText> readImage(String path) async {
    try {
      return DocumentText([await _ocr(path)], usedOcr: true);
    } catch (_) {
      throw const DocumentReadException('The image could not be read.');
    }
  }

  @override
  Future<DocumentText> readPdf(String path, {String? password}) async {
    final Map<Object?, Object?> result;
    try {
      result =
          await _channel.invokeMethod<Map<Object?, Object?>>('pdfText', {
            'path': path,
            'password': password,
          }) ??
          const {};
    } on PlatformException catch (e) {
      if (e.code == 'password_required' || e.code == 'wrong_password') {
        throw PdfPasswordRequiredException(
          wrongPassword: e.code == 'wrong_password',
        );
      }
      throw const DocumentReadException('The PDF could not be read.');
    }
    final pages = [
      for (final p in (result['pages'] as List<Object?>? ?? const []))
        '${p ?? ''}',
    ];
    var usedOcr = false;
    final tempDir = await getTemporaryDirectory();
    for (var i = 0; i < pages.length; i++) {
      if (pages[i].trim().length >= 20) {
        continue;
      }
      // Scanned page: render it and run OCR. The image is a temporary
      // file deleted in `finally` (blueprint section 9.7).
      final out =
          '${tempDir.path}/ocr_page_${DateTime.now().microsecondsSinceEpoch}.png';
      try {
        await _channel.invokeMethod<String>('renderPdfPage', {
          'path': path,
          'password': password,
          'page': i,
          'out': out,
        });
        pages[i] = await _ocr(out);
        usedOcr = true;
      } catch (_) {
        // A failed page does not discard the good pages.
      } finally {
        final file = File(out);
        if (await file.exists()) {
          await file.delete();
        }
      }
    }
    return DocumentText(pages, usedOcr: usedOcr);
  }
}

// -----------------------------------------------------------------
// Picking files and the camera.
// -----------------------------------------------------------------

abstract class ImportPicker {
  Future<List<IncomingFile>> takePhoto();

  Future<List<IncomingFile>> pickImages();

  Future<List<IncomingFile>> pickPdfs();

  Future<List<IncomingFile>> pickCsv();
}

class PlatformImportPicker implements ImportPicker {
  const PlatformImportPicker();

  IncomingFile _fromXFile(XFile file) => IncomingFile(
    path: file.path,
    name: file.name,
    mimeType: file.mimeType ?? 'image/jpeg',
  );

  @override
  Future<List<IncomingFile>> takePhoto() async {
    final photo = await ImagePicker().pickImage(
      source: ImageSource.camera,
      maxWidth: 2400,
      maxHeight: 2400,
    );
    return photo == null ? const [] : [_fromXFile(photo)];
  }

  @override
  Future<List<IncomingFile>> pickImages() async {
    final photos = await ImagePicker().pickMultiImage(limit: 20);
    return photos.map(_fromXFile).toList();
  }

  Future<List<IncomingFile>> _pickFiles(
    List<String> extensions,
    String mimeType,
  ) async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
    );
    final dir = await getTemporaryDirectory();
    final result = <IncomingFile>[];
    for (final file in picked) {
      // Content URIs have no path: copy the bytes to a temporary file
      // that staging moves into app-private storage.
      final path =
          '${dir.path}/pick_${DateTime.now().microsecondsSinceEpoch}_${result.length}';
      await File(path).writeAsBytes(await file.readAsBytes(), flush: true);
      result.add(IncomingFile(path: path, name: file.name, mimeType: mimeType));
    }
    return result;
  }

  @override
  Future<List<IncomingFile>> pickPdfs() =>
      _pickFiles(const ['pdf'], 'application/pdf');

  @override
  Future<List<IncomingFile>> pickCsv() =>
      _pickFiles(const ['csv', 'txt'], 'text/csv');
}

// -----------------------------------------------------------------
// Shares from other apps.
// -----------------------------------------------------------------

abstract class ShareIntake {
  /// Items shared while the app was closed (cold start), once.
  Future<List<SharedItem>> takeInitial();

  /// Items shared while the app is running (warm).
  Stream<List<SharedItem>> get shares;
}

class NoShareIntake implements ShareIntake {
  const NoShareIntake();

  @override
  Future<List<SharedItem>> takeInitial() async => const [];

  @override
  Stream<List<SharedItem>> get shares => const Stream.empty();
}

class PlatformShareIntake implements ShareIntake {
  PlatformShareIntake() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'shareReceived') {
        _controller.add(_decode(call.arguments));
      }
    });
  }

  static const _channel = MethodChannel('expense_tracker/share');
  final _controller = StreamController<List<SharedItem>>.broadcast();

  static List<SharedItem> _decode(Object? raw) {
    final items = <SharedItem>[];
    for (final item in (raw as List<Object?>? ?? const [])) {
      final map = (item as Map<Object?, Object?>?) ?? const {};
      if (map['kind'] == 'text') {
        final text = '${map['text'] ?? ''}';
        if (text.trim().isNotEmpty) {
          items.add(SharedItem.text(text));
        }
      } else if (map['path'] != null) {
        items.add(
          SharedItem.file(
            IncomingFile(
              path: '${map['path']}',
              name: '${map['name'] ?? 'shared file'}',
              mimeType: '${map['mime'] ?? 'application/octet-stream'}',
            ),
          ),
        );
      }
    }
    return items;
  }

  @override
  Future<List<SharedItem>> takeInitial() async {
    try {
      return _decode(await _channel.invokeMethod<Object?>('takeShare'));
    } on MissingPluginException {
      return const [];
    }
  }

  @override
  Stream<List<SharedItem>> get shares => _controller.stream;
}

// -----------------------------------------------------------------
// App-private staging.
// -----------------------------------------------------------------

/// Where import originals live: app-private storage only.
abstract class ImportStorage {
  Future<Directory> root();
}

class PlatformImportStorage implements ImportStorage {
  const PlatformImportStorage();

  @override
  Future<Directory> root() async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/import_staging').create(recursive: true);
  }
}

/// A fixed directory (tests).
class DirectoryImportStorage implements ImportStorage {
  const DirectoryImportStorage(this.directory);

  final Directory directory;

  @override
  Future<Directory> root() => directory.create(recursive: true);
}

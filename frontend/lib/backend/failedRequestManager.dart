import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:MBG_Inspektionen/classes/requestData.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'package:MBG_Inspektionen/backend/api.dart';
import 'package:MBG_Inspektionen/backend/image_naming.dart';
import 'package:MBG_Inspektionen/backend/inspection_download_warnings.dart';
import 'package:MBG_Inspektionen/backend/offlineProvider.dart'
    as OfflineProvider;
import 'package:MBG_Inspektionen/backend/progressManagerStateNotifier.dart';
import 'package:MBG_Inspektionen/backend/sync_events.dart';
import 'package:MBG_Inspektionen/backend/download_progress.dart';
import 'package:MBG_Inspektionen/backend/inspection_visibility.dart';

import 'package:MBG_Inspektionen/helpers/background.dart' as BG;
import 'package:MBG_Inspektionen/helpers/toast.dart';
import 'package:MBG_Inspektionen/backend/helpers.dart' as Helper;
import 'package:flutter/services.dart';

import '../notifications/controller.dart';
import 'package:MBG_Inspektionen/classes/dropdownClasses.dart';
import 'package:MBG_Inspektionen/classes/data/checkcategory.dart';
import 'package:MBG_Inspektionen/classes/data/checkpoint.dart';
import 'package:MBG_Inspektionen/classes/data/checkpointdefect.dart';
import 'package:MBG_Inspektionen/classes/data/inspection_location.dart';
import 'package:MBG_Inspektionen/classes/documentData.dart';
import 'package:MBG_Inspektionen/classes/imageData.dart';
import 'package:MBG_Inspektionen/classes/exceptions.dart';

import 'package:MBG_Inspektionen/options.dart';
import 'package:http/http.dart' as http;

// Diese drei Konstanten nur hier zentral definieren.
// Von hier aus werden sie dann auch in anderen Dateien importiert.
final sync_progress_str = 'sync progress';
final sync_in_progress_str = 'sync in progress';
final sync_success_str = 'sync success';
const _localImagePrefix = '__loc__';
final _inspectionVisibility = InspectionVisibility();

InspectionLocation? selectRefreshedInspectionForDownload(
  InspectionLocation current,
  List<InspectionLocation> refreshed,
) {
  for (final inspection in refreshed) {
    if (inspection.id == current.id) return inspection;
  }
  for (final inspection in refreshed) {
    if (inspection.pjNr == current.pjNr && inspection.stONr == current.stONr) {
      return inspection;
    }
  }
  return null;
}

@visibleForTesting
void preserveExistingDocumentsForDownload(
  InspectionLocation current,
  InspectionLocation refreshed,
) {
  if ((refreshed.dokuspaths == null || refreshed.dokuspaths!.isEmpty) &&
      current.dokuspaths != null &&
      current.dokuspaths!.isNotEmpty) {
    refreshed.dokuspaths = current.dokuspaths;
  }
}

typedef DocumentCacheLookup = Future<File?> Function(
  String path,
  String scope,
);
typedef DocumentDownloadLookup = Future<File?> Function(
  String path,
  InspectionLocation owner,
  String scope,
);
typedef ImageCacheLookup = Future<ImageData?> Function(
  String hash,
  Data owner,
);
typedef ImageDownloadLookup = Future<ImageData?> Function(
  String hash,
  Data owner,
);

String _downloadPathForDocument(DocumentData document) {
  final path = document.docupath.trim();
  final filename = document.filename.trim();
  if (path.isEmpty || filename.isEmpty) return path;
  final normalized = path.replaceAll('\\', '/');
  final parts = normalized.split('/').where((part) => part.isNotEmpty).toList();
  final basename = parts.isEmpty ? '' : parts.last;
  if (basename == 'Dokus' || !basename.contains('.')) {
    return '$normalized/$filename';
  }
  return path;
}

List<String> _imageHashesForData(Data data) {
  return <String>{
    if (data.mainhash != null &&
        data.mainhash != Options().no_image_placeholder_name)
      data.mainhash!,
    ...?data.imagehashes,
  }.where((value) => value.isNotEmpty).toList();
}

String _imageDownloadLocation(Data data, List<Data> assets) {
  final coordinates = data.toSmallJson();
  final labels = <String>[];
  if (data is CheckPoint || data is CheckPointDefect) {
    for (final category in assets.whereType<CheckCategory>()) {
      if (category.pjNr == coordinates['PjNr'] &&
          category.index == coordinates['E1']) {
        labels.add(category.title);
        break;
      }
    }
  }
  if (data is CheckPointDefect) {
    for (final checkpoint in assets.whereType<CheckPoint>()) {
      if (checkpoint.pjNr == data.pjNr &&
          checkpoint.category_index == data.category_index &&
          checkpoint.index == data.check_index) {
        labels.add(checkpoint.title);
        break;
      }
    }
  }
  return [...labels, data.title].join(' / ');
}

@visibleForTesting
void removeInvalidServerImageReference(Data data, String hash) {
  final remaining = <String>[
    ...?data.imagehashes,
  ]..removeWhere((candidate) => candidate == hash);

  if (data.mainhash == hash) {
    data.mainhash = remaining.isEmpty ? null : remaining.removeAt(0);
  }
  data.imagehashes = remaining;
}

Future<void> _discardInvalidServerImageArtifact(
  Data data,
  InvalidServerImageArtifactException artifact,
) async {
  removeInvalidServerImageReference(data, artifact.hash);

  final scope = API().local.scopeFor(data);
  final artifactBase = artifact.filename
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .last;
  final storedNames = <String>{artifactBase, artifact.hash};
  if (scope.isNotEmpty) {
    storedNames.add('$scope/$artifactBase');
    storedNames.add('$scope/${artifact.hash}');
  }
  try {
    final indexed = await OfflineProvider.lookupImageNameForHash(
      artifact.hash,
      scope: scope,
    );
    if (indexed != null && indexed.isNotEmpty) storedNames.add(indexed);
  } catch (_) {}

  for (final storedName in storedNames) {
    try {
      final file = await OfflineProvider.localFile(storedName);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
  try {
    await OfflineProvider.unindexImageHash(
      hash: artifact.hash,
      scope: scope,
    );
  } catch (_) {}
}

@visibleForTesting
Future<bool> cacheInspectionImagesForDownload(
  List<Data> assets, {
  DownloadProgressSession? progressSession,
  ImageCacheLookup? readCachedImage,
  ImageDownloadLookup? downloadImage,
  void Function(InspectionDownloadWarning)? onWarning,
}) async {
  final readCached = readCachedImage ??
      (String hash, Data owner) => API().local.getImageByHash(
            hash,
            owner: owner,
          );
  final download = downloadImage ??
      (String hash, Data owner) => API().getImageByHash(
            hash,
            owner: owner,
          );

  final jobs = <({Data data, String hash})>[];
  final seen = <String>{};
  for (final data in assets) {
    for (final hash in _imageHashesForData(data)) {
      final key = '${data.id}|$hash';
      if (!seen.add(key)) continue;
      jobs.add((data: data, hash: hash));
    }
  }

  progressSession?.setStep(
    InspectionDownloadSteps.photos,
    label: jobs.isEmpty
        ? InspectionDownloadSteps.noPhotosLabel
        : InspectionDownloadSteps.photosLabel,
  );

  if (jobs.isEmpty) return true;

  for (final job in jobs) {
    progressSession?.reserveTask(
      '/image/get|${job.hash}',
      step: InspectionDownloadSteps.photos,
    );
  }

  var allSucceeded = true;
  for (var index = 0; index < jobs.length; index++) {
    final job = jobs[index];
    final current = index + 1;
    final total = jobs.length;
    final key = '/image/get|${job.hash}';
    final token = progressSession?.beginTask(
      'Fotos prüfen ($current/$total)',
      key: key,
      step: InspectionDownloadSteps.photos,
    );

    var isCached = false;
    try {
      final image = await readCached(job.hash, job.data);
      isCached = image != null;
    } catch (_) {}
    if (isCached) {
      if (token != null) progressSession?.endTask(token, success: true);
      continue;
    }

    progressSession?.setStep(
      InspectionDownloadSteps.photos,
      label: 'Fotos speichern ($current/$total)',
    );
    try {
      final image = await download(job.hash, job.data);
      final succeeded = image != null;
      if (!succeeded) {
        allSucceeded = false;
        debugPrint(
          'Bild ${job.hash} konnte nicht offline gespeichert werden',
        );
      }
      if (token != null) progressSession?.endTask(token, success: succeeded);
    } on EmptyServerImageException catch (empty) {
      onWarning?.call(InspectionDownloadWarning(
        hash: empty.hash,
        filename: empty.filename,
        locations: [_imageDownloadLocation(job.data, assets)],
      ));
      if (token != null) progressSession?.endTask(token, success: true);
      debugPrint('Serverbild "${empty.filename}" (${empty.hash}) ist leer '
          '(0 Byte); Download wird mit Hinweis fortgesetzt');
    } on InvalidServerImageArtifactException catch (artifact) {
      await _discardInvalidServerImageArtifact(job.data, artifact);
      if (token != null) progressSession?.endTask(token, success: true);
      debugPrint(
        'Ungültige Server-Bildaltlast "${artifact.filename}" '
        '(${artifact.hash}) wurde übersprungen',
      );
    } catch (_) {
      allSucceeded = false;
      if (token != null) progressSession?.endTask(token, success: false);
      debugPrint(
        'Bild ${job.hash} konnte nicht offline gespeichert werden',
      );
    }
  }

  return allSucceeded;
}

@visibleForTesting
Future<bool> cacheInspectionDocumentsForDownload(
  InspectionLocation location, {
  DownloadProgressSession? progressSession,
  String? scope,
  DocumentCacheLookup? readCachedDocument,
  DocumentDownloadLookup? downloadDocument,
}) async {
  final documents = (location.dokuspaths ?? const <DocumentData>[])
      .where((document) =>
          !isKnownServerArtifactFilename(document.filename) &&
          !isKnownServerArtifactFilename(document.docupath))
      .toList();

  final effectiveScope = scope ?? API().local.scopeFor(location);
  final readCached = readCachedDocument ??
      (String path, String scope) =>
          API().local.getDocument(path, scope: scope);
  final download = downloadDocument ??
      (String path, InspectionLocation owner, String scope) =>
          API().getDocument(path, owner: owner, scope: scope);

  var allSucceeded = true;
  progressSession?.setStep(
    InspectionDownloadSteps.documents,
    label: InspectionDownloadSteps.documentsPrepareLabel,
  );
  if (documents.isEmpty) {
    progressSession?.setStep(
      InspectionDownloadSteps.documents,
      label: InspectionDownloadSteps.noDocumentsLabel,
    );
    return true;
  }

  final validDocuments = <DocumentData>[];
  for (final document in documents) {
    final path = _downloadPathForDocument(document);
    if (path.isEmpty) {
      debugPrint('Dokument ohne gültigen Pfad gefunden');
      allSucceeded = false;
      continue;
    }
    validDocuments.add(document);
    progressSession?.reserveTask(
      '/doc/get|$path',
      step: InspectionDownloadSteps.documents,
    );
  }

  for (var index = 0; index < validDocuments.length; index++) {
    final total = validDocuments.length;
    final document = validDocuments[index];
    final path = _downloadPathForDocument(document);
    final current = index + 1;
    DownloadTaskToken? token;

    progressSession?.setStep(
      InspectionDownloadSteps.documents,
      label: InspectionDownloadSteps.documentCheckLabel(
        current,
        total,
      ),
    );
    token = progressSession?.beginTask(
      InspectionDownloadSteps.documentCheckLabel(current, total),
      key: '/doc/get|$path',
      step: InspectionDownloadSteps.documents,
    );

    var isCached = false;
    try {
      final localFile = await readCached(path, effectiveScope);
      isCached = localFile != null && await localFile.exists();
    } catch (_) {}
    if (isCached) {
      if (token != null) progressSession?.endTask(token, success: true);
      continue;
    }

    progressSession?.setStep(
      InspectionDownloadSteps.documents,
      label: InspectionDownloadSteps.documentLabel(
        current,
        total,
      ),
    );
    try {
      final file = await download(path, location, effectiveScope);
      final succeeded = file != null && await file.exists();
      if (!succeeded) {
        allSucceeded = false;
        debugPrint(
          'Dokument "${document.filename}" konnte nicht gespeichert werden',
        );
      }
      if (token != null) progressSession?.endTask(token, success: succeeded);
    } catch (error) {
      allSucceeded = false;
      if (token != null) progressSession?.endTask(token, success: false);
      debugPrint(
        'Dokument "${document.filename}" konnte nicht gespeichert werden: '
        '$error',
      );
    }
  }

  return allSucceeded;
}

/// Hilfsklasse, um globale und Inspektions-spezifische Upload-Fortschritte
/// samt ETA zu verwalten.
class SyncProgress {
  final int totalRequests;
  int doneRequests = 0;

  // Aktuelle Inspektion
  String currentInspectionId = '';
  int currentInspectionTotal = 0;
  int currentInspectionDone = 0;

  // Für ETA
  DateTime startTime = DateTime.now();
  double averageTimePerRequest = 0;
  int _accumulatedDurationMs = 0;
  int _requestCount = 0;

  SyncProgress(this.totalRequests) {
    // debugPrint('SyncProgress initialisiert mit $totalRequests Requests');
  }

  double get overallProgress {
    if (totalRequests == 0) return 1.0;
    final progress = doneRequests / totalRequests;
    // debugPrint('Fortschritt: $doneRequests von $totalRequests Requests = ${(progress * 100).toStringAsFixed(1)}%');
    return progress;
  }

  double get currentInspectionProgress {
    if (currentInspectionTotal == 0) return 1.0;
    return currentInspectionDone / currentInspectionTotal;
  }

  Duration get estimatedTimeRemaining {
    final remaining = totalRequests - doneRequests;
    if (remaining <= 0 || averageTimePerRequest <= 0) {
      return Duration.zero;
    }
    return Duration(milliseconds: (averageTimePerRequest * remaining).round());
  }

  void updateTiming(Duration singleRequest) {
    _accumulatedDurationMs += singleRequest.inMilliseconds;
    _requestCount++;
    averageTimePerRequest = _accumulatedDurationMs / _requestCount;
  }
}

/// Aus dem JSON String in rd.json['data'] wird die local_id (oder PjNr) geholt.
String _extractInspectionIdFromRequest(RequestData rd) {
  try {
    final fromVisibility = _inspectionVisibility.extractPjNrFromRequest(rd);
    if (fromVisibility != null) return fromVisibility;

    final dataField = rd.json?['data'];
    if (dataField == null) return 'unknown';

    Map<String, dynamic> parsedData;
    if (dataField is String) {
      parsedData = Map<String, dynamic>.from(json.decode(dataField));
    } else if (dataField is Map<String, dynamic>) {
      parsedData = dataField;
    } else {
      return 'unknown';
    }

    // Versuche zuerst die PjNr zu extrahieren
    final pjNr = parsedData['PjNr']?.toString();
    if (pjNr != null && pjNr.isNotEmpty) {
      return pjNr;
    }

    // Fallback: local_id
    final localId = parsedData['local_id']?.toString();
    if (localId != null && localId.isNotEmpty) {
      return localId;
    }
  } catch (e) {
    // debugPrint('Could not parse inspectionId: $e');
  }
  return 'unknown';
}

String _extractScopeFromRequest(RequestData rd) {
  try {
    final dataField = rd.json?['data'];
    Map<String, dynamic>? data;
    if (dataField is String) {
      final decoded = json.decode(dataField);
      if (decoded is Map) data = Map<String, dynamic>.from(decoded);
    } else if (dataField is Map) {
      data = Map<String, dynamic>.from(dataField);
    }
    if (data == null) return '';

    final parent = data['parent_local_id']?.toString().trim();
    if (parent != null && parent.isNotEmpty) return parent;

    final pjNr = data['PjNr']?.toString().trim();
    if (pjNr == null || pjNr.isEmpty || pjNr == 'null' || pjNr == 'undefined') {
      return '';
    }

    String norm(dynamic v) {
      final s = v?.toString().trim() ?? '';
      if (s.isEmpty || s == 'undefined') return 'null';
      return s;
    }

    return [pjNr, norm(data['E1']), norm(data['E2']), norm(data['E3'])]
        .join('-');
  } catch (_) {
    return '';
  }
}

String _pathBasename(String raw) {
  final normalized = raw.replaceAll('\\', '/');
  final parts = normalized.split('/');
  return parts.isEmpty ? raw : parts.last;
}

String _pathDirname(String raw) {
  final normalized = raw.replaceAll('\\', '/');
  final idx = normalized.lastIndexOf('/');
  if (idx <= 0) return '';
  return normalized.substring(0, idx);
}

Map<String, dynamic>? _requestDataMap(RequestData request) {
  final dataField = request.json?['data'];
  if (dataField is String) {
    try {
      final decoded = json.decode(dataField);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
  } else if (dataField is Map) {
    return Map<String, dynamic>.from(dataField);
  }
  return null;
}

String _numericScopeFromData(Map<String, dynamic>? data) {
  if (data == null) return '';
  final pjNr = data['PjNr']?.toString().trim() ?? '';
  if (pjNr.isEmpty || pjNr == 'null' || pjNr == 'undefined') return '';

  String segment(dynamic value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty || text == 'undefined' ? 'null' : text;
  }

  return [
    pjNr,
    segment(data['E1']),
    segment(data['E2']),
    segment(data['E3']),
  ].join('-');
}

/// All locations in which older app versions may have persisted a queued
/// image. Both the unresolved child scope (E3=-1) and its parent scope are
/// retained because either may contain the only recoverable copy.
@visibleForTesting
List<String> multipartFileCandidates(RequestData request, String raw) {
  final cleaned = raw.trim().replaceAll('\\', '/');
  final base = _pathBasename(cleaned);
  final baseWithoutLocalPrefix = base.startsWith(_localImagePrefix)
      ? base.substring(_localImagePrefix.length)
      : base;
  final data = _requestDataMap(request);
  final directories = <String>{
    if (_pathDirname(cleaned).isNotEmpty) _pathDirname(cleaned),
    if (_numericScopeFromData(data).isNotEmpty) _numericScopeFromData(data),
    if (_extractScopeFromRequest(request).isNotEmpty)
      _extractScopeFromRequest(request),
  };

  final references = <dynamic>[data?['mainhash']];
  final images = data?['images'];
  if (images is List) references.addAll(images);
  for (final reference in references) {
    if (reference is! String) continue;
    final directory = _pathDirname(reference);
    if (directory.isNotEmpty) directories.add(directory);
  }

  final candidates = <String>{cleaned};
  for (final directory in directories) {
    candidates.add('$directory/$base');
    candidates.add('$directory/$baseWithoutLocalPrefix');
  }
  candidates.add(base);
  candidates.add(baseWithoutLocalPrefix);
  return candidates.where((candidate) => candidate.trim().isNotEmpty).toList();
}

/// Resolves the queued files of an image upload and returns those that no longer
/// exist. They are dropped from the request, so that the remaining photos are
/// still uploaded. Throws if none of the photos is left.
@visibleForTesting
Future<List<String>> canonicalizeImageMultipartFilenames(
    RequestData req) async {
  if (req.route != '/image/set') return const [];
  final names = req.multipartFileNames;
  if (names == null || names.isEmpty) return const [];

  final scope = _extractScopeFromRequest(req);
  final updated = <String>[];
  final used = <String>{};
  final missing = <String>[];
  MultipartFileUnavailableException? firstMissing;

  for (final raw in names) {
    final cleaned = raw.trim();
    final base = _pathBasename(cleaned);
    final baseNoLocalPrefix = base.startsWith(_localImagePrefix)
        ? base.substring(_localImagePrefix.length)
        : base;
    final candidates = multipartFileCandidates(req, cleaned);
    String? sourceName;
    File? sourceFile;
    String? lookupError;
    for (final candidate in candidates) {
      try {
        final file = await OfflineProvider.localFile(candidate);
        if (file.existsSync() && file.lengthSync() >= 5) {
          sourceName = candidate;
          sourceFile = file;
          break;
        }
      } on FileSystemException catch (e) {
        lookupError = e.message;
      }
    }

    if (sourceName == null || sourceFile == null) {
      final unavailable = MultipartFileUnavailableException(
        cleaned,
        reason: lookupError ??
            'queued upload file was not found in any known scope',
        candidates: candidates,
      );
      // An unreadable file may still exist, so the request has to be kept.
      if (lookupError != null) throw unavailable;
      missing.add(cleaned);
      firstMissing ??= unavailable;
      continue;
    }

    DateTime ts;
    try {
      ts = parseTimestampImageFilename(baseNoLocalPrefix) ??
          sourceFile.statSync().changed;
    } on FileSystemException catch (e) {
      throw MultipartFileUnavailableException(
        sourceName,
        reason: e.message,
        candidates: candidates,
      );
    }

    String canonicalBase = formatTimestampImageFilename(ts);
    while (used.contains(canonicalBase)) {
      ts = ts.add(const Duration(seconds: 1));
      canonicalBase = formatTimestampImageFilename(ts);
    }
    used.add(canonicalBase);

    final sourceDirectory = _pathDirname(sourceName);
    final targetDirectory =
        sourceDirectory.isNotEmpty ? sourceDirectory : scope;
    final canonicalName = targetDirectory.isNotEmpty
        ? '$targetDirectory/$canonicalBase'
        : canonicalBase;

    if (canonicalName != sourceName) {
      try {
        final dst = await OfflineProvider.localFile(canonicalName);
        if (!dst.existsSync() || dst.lengthSync() < 5) {
          await dst.parent.create(recursive: true);
          await sourceFile.copy(dst.path);
        }
        if (!dst.existsSync() || dst.lengthSync() < 5) {
          throw MultipartFileUnavailableException(
            canonicalName,
            reason: 'canonical upload copy is missing or truncated',
            candidates: candidates,
          );
        }
      } on MultipartFileUnavailableException {
        rethrow;
      } on FileSystemException catch (e) {
        throw MultipartFileUnavailableException(
          canonicalName,
          reason: e.message,
          candidates: candidates,
        );
      }
    }

    updated.add(canonicalName);
  }

  if (updated.isEmpty && firstMissing != null) throw firstMissing;

  req.multipartFileNames = updated;
  return missing;
}

int _syncDependencyRank(RequestData? request) {
  if (request == null) return 999;
  final route = request.route;
  if (route == '/set') {
    switch (request.json?['type']?.toString()) {
      case 'category':
        return 10;
      case 'checkpoint':
        return 20;
      case 'defect':
        return 30;
      default:
        return 35;
    }
  }
  if (route == '/pruefer/touch') return 5;
  // An upload carries a snapshot of its entry, and the backend may write that
  // snapshot back with the first photo. Later changes have to follow it.
  if (route == '/image/set') return 40;
  if (route == '/update') return 50;
  if (route == '/setMainImgH') return 60;
  if (route == '/deleteImgH') return 70;
  if (route == '/delete') return 80;
  return 45;
}

/// Creation requests must establish server ids before dependent image uploads
/// are patched and sent, and updates are sent after the uploads. The original chronological order is retained within
/// each dependency level.
@visibleForTesting
List<(String, RequestData?)> sortSyncRequestsForDependencies(
  List<(String, RequestData?)> requests,
) {
  final sorted = List<(String, RequestData?)>.from(requests);
  sorted.sort((left, right) {
    final rankComparison =
        _syncDependencyRank(left.$2).compareTo(_syncDependencyRank(right.$2));
    if (rankComparison != 0) return rankComparison;
    try {
      return int.parse(left.$1, radix: 36)
          .compareTo(int.parse(right.$1, radix: 36));
    } catch (_) {
      return left.$1.compareTo(right.$1);
    }
  });
  return sorted;
}

/// An image for a locally created record must wait until its `/set` request
/// supplied the real server id. Sending it earlier would resolve the parent
/// folder and attach the image to the wrong record.
@visibleForTesting
bool imageUploadNeedsServerId(RequestData request) {
  if (request.route != '/image/set') return false;
  final data = _requestDataMap(request);
  final localId = data?['local_id']?.toString() ?? '';
  if (!localId.startsWith('__loc')) return false;

  bool hasPositiveId(dynamic value) {
    final parsed = value is num ? value : num.tryParse(value?.toString() ?? '');
    return parsed != null && parsed > 0;
  }

  switch (request.json?['type']?.toString()) {
    case 'category':
      return !hasPositiveId(data?['E1']);
    case 'checkpoint':
      return !hasPositiveId(data?['E2']);
    case 'defect':
      return !hasPositiveId(data?['E3']);
    default:
      return true;
  }
}

/// Gruppiert die Requests nach extrahierter Inspection-ID, anschließend sortiert.
Map<String, List<(String docID, RequestData?)>> _groupRequestsByInspection(
  List<(String, RequestData?)> failedReqs,
) {
  final Map<String, List<(String, RequestData?)>> grouped = {};

  for (final (docID, rd) in failedReqs) {
    if (rd == null) continue;
    final inspId = _extractInspectionIdFromRequest(rd);
    grouped.putIfAbsent(inspId, () => []);
    grouped[inspId]!.add((docID, rd));
  }

  // Sortiere Keys alphabetisch
  final sortedKeys = grouped.keys.toList()..sort();
  final sortedMap = <String, List<(String, RequestData?)>>{};
  for (final k in sortedKeys) {
    sortedMap[k] = sortSyncRequestsForDependencies(grouped[k]!);
  }
  return sortedMap;
}

/// Formatiert Duration zu einem kurzen String.
String _formatDuration(Duration d) {
  if (d.inMinutes >= 1) {
    return '${d.inMinutes} min';
  }
  return '${d.inSeconds} s';
}

/// Prüft, ob Benachrichtigungen erlaubt sind und fragt bei Bedarf
Future<bool> _ensureNotificationsAllowed() async {
  try {
    // Prüfe, ob Benachrichtigungen erlaubt sind
    final isAllowed = await AwesomeNotifications().isNotificationAllowed();
    if (!isAllowed) {
      // debugPrint('Benachrichtigungen sind nicht erlaubt, fordere an...');

      // Fordere Benachrichtigungsberechtigung an
      final requestResult =
          await AwesomeNotifications().requestPermissionToSendNotifications();

      if (requestResult) {
        // debugPrint('Benachrichtigungen wurden erlaubt!');
        return true;
      } else {
        // debugPrint('Benachrichtigungen wurden abgelehnt!');
        return false;
      }
    }
    return true;
  } catch (e) {
    // debugPrint('Fehler bei Benachrichtigungsprüfung: $e');
    return false;
  }
}

/// Aktualisiert die laufende Sync-Notification (immer selbe ID => fortlaufendes Update).
Future<void> _updateSyncNotification({
  required SyncProgress progress,
  required bool successSoFar,
  String? pjNr,
}) async {
  // Prüfe zuerst, ob Benachrichtigungen erlaubt sind
  if (!await _ensureNotificationsAllowed()) {
    // debugPrint('Benachrichtigungen sind nicht erlaubt, überspringe Notification');
    return;
  }

  final overallPct = (progress.overallProgress * 100).round().toDouble();
  final inspPct = (progress.currentInspectionProgress * 100).round();
  final etaStr = _formatDuration(progress.estimatedTimeRemaining);

  final title = successSoFar ? 'Upload Sync läuft...' : 'Upload Sync (Fehler)';

  // Verwende explizite Trennlinien für bessere visuelle Trennung
  final body = 'Inspektion: ${pjNr ?? progress.currentInspectionId}\n'
      '------------------------\n'
      'Inspektions-Fortschritt: $inspPct%\n'
      '------------------------\n'
      'Gesamt-Fortschritt: $overallPct%\n'
      '------------------------\n'
      'Verbleibende Zeit: ~ $etaStr';

  // debugPrint('Sende Benachrichtigung: Gesamtfortschritt: $overallPct%, Inspektionsfortschritt: $inspPct%, BenutzeKanal: PROGRESS');

  try {
    // Verwende immer den 'progress' Kanal für Zwischenmeldungen (lautlos)
    await AwesomeNotifications().createNotification(
      content: NotificationContent(
        id: 888, // Verwende eine andere ID als die abschließenden Benachrichtigungen
        channelKey:
            'mbg_all_notifications', // GEÄNDERT: Neuer gemeinsamer Kanal
        title: title,
        body: body,
        category: NotificationCategory.Progress,
        notificationLayout: NotificationLayout
            .BigText, // Verwende BigText für bessere Textdarstellung
        progress: overallPct,
        locked: false, // Nicht mehr sperren
        displayOnForeground: true,
        displayOnBackground: true,
        autoDismissible: true, // Automatisch schließen
      ),
      actionButtons: [
        NotificationActionButton(
          key: 'OPEN_APP',
          label: 'Öffnen',
          autoDismissible: true,
        ),
      ],
    );
  } catch (e) {
    // debugPrint('Fehler beim Senden der Benachrichtigung: $e');
  }
}

/// [success] ist nur bei der abschließenden Meldung gesetzt.
typedef SyncProgressCallback = void Function(
  double overallProgress,
  bool? success,
  String? currentInspId,
  double currentInspProgress,
  String etaString,
);

/// Führt [sync] aus und liefert dessen Ergebnis. Endet immer, auch wenn [sync]
/// eine Ausnahme wirft oder kein Ergebnis meldet, und meldet zum Schluss genau
/// einmal das Ergebnis an [onProgress].
@visibleForTesting
Future<bool> runSyncWithProgress({
  required Future<void> Function(SyncProgressCallback report) sync,
  SyncProgressCallback? onProgress,
}) async {
  bool? result;

  // Ein Fehler in der Anzeige darf den Upload nicht abbrechen.
  void notify(double overall, bool? success, String? inspId, double inspProg,
      String etaStr) {
    try {
      onProgress?.call(overall, success, inspId, inspProg, etaStr);
    } catch (e) {
      debugPrint('Fehler in der Sync-Fortschrittsanzeige: $e');
    }
  }

  try {
    await sync((overall, success, inspId, inspProg, etaStr) {
      if (result != null) return;
      if (success != null) {
        result = success;
      } else {
        notify(overall, null, inspId, inspProg, etaStr);
      }
    });
  } catch (e, stackTrace) {
    debugPrint('Upload-Sync abgebrochen: $e\n$stackTrace');
    result ??= false;
  }

  final success = result ?? false;
  notify(1.0, success, null, 1.0, '');
  return success;
}

/// Ruft [ping] regelmäßig auf, solange [body] läuft, auch wenn [body] eine
/// Ausnahme wirft.
@visibleForTesting
Future<T> withSyncKeepAlive<T>({
  required Future<void> Function() ping,
  required Future<T> Function() body,
  Duration interval = const Duration(seconds: 30),
}) async {
  final timer = Timer.periodic(interval, (_) async {
    try {
      await ping();
    } catch (e) {
      debugPrint('Keepalive-Signal fehlgeschlagen, ignoriere: $e');
    }
  });
  try {
    return await body();
  } finally {
    timer.cancel();
  }
}

/// Struktur, die wir an den Upload übergeben (RootIsolateToken, Callback usw.).
class _RetryFailedRequestsIsolateInput {
  final RootIsolateToken rootIsolateToken;
  final SyncProgressCallback report;
  final bool notificationsAllowed;

  const _RetryFailedRequestsIsolateInput({
    required this.rootIsolateToken,
    required this.report,
    required this.notificationsAllowed,
  });
}

/// Diese Klasse bietet verbesserte HTTP-Verbindungen mit höheren Timeouts
class _ExtendedTimeoutHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);

    // Konfiguriere den Client für robuste Verbindungen im Hintergrund
    client.connectionTimeout = Duration(minutes: 2);
    client.idleTimeout = Duration(minutes: 5);
    client.maxConnectionsPerHost = 8;
    client.autoUncompress = true;

    return client;
  }
}

/// Pausiert kurz und versucht dann die Operation erneut
Future<T> _retryWithBackoff<T>({
  required Future<T> Function() operation,
  int maxRetries = 3,
  Duration initialDelay = const Duration(seconds: 1),
}) async {
  int retryCount = 0;
  Duration delay = initialDelay;

  while (true) {
    try {
      return await operation();
    } on MultipartFileUnavailableException {
      // No amount of backoff can restore a file that is no longer on disk.
      rethrow;
    } catch (e) {
      retryCount++;
      if (retryCount >= maxRetries) {
        // debugPrint('Max Retry-Versuche überschritten ($maxRetries): $e');
        rethrow;
      }

      // debugPrint('Fehler aufgetreten, versuche erneut in ${delay.inSeconds}s: $e');
      await Future.delayed(delay);

      // Verdoppele die Wartezeit für den nächsten Versuch (exponentielles Backoff)
      delay *= 2;
    }
  }
}

Future<void> _deleteLocalFileIfExists(String name) async {
  try {
    final file = await OfflineProvider.localFile(name);
    if (await file.exists()) {
      await file.delete();
    }
  } catch (e) {
    debugPrint('Could not delete file $name: $e');
  }
}

Future<void> _deleteLocalFiles(Iterable<String> names) async {
  final uniqueNames = names.where((n) => n.isNotEmpty).toSet();
  for (final name in uniqueNames) {
    await _deleteLocalFileIfExists(name);
  }
}

Future<void> _cleanupMultipartFilesFromRequests(
    List<(String, RequestData?)> requests) async {
  final names = <String>{};
  for (final (_, rd) in requests) {
    if (rd?.multipartFileNames != null) {
      names.addAll(rd!.multipartFileNames!);
    }
  }
  await _deleteLocalFiles(names);
}

Future<void> _deleteFilesForData(WithImgHashes data) async {
  final names = <String>{};
  if (data.mainhash != null) names.add(data.mainhash!);
  if (data.imagehashes != null) names.addAll(data.imagehashes!);
  await _deleteLocalFiles(names);
}

Future<void> _deleteDefectsForCheckpoint(CheckPoint checkpoint) async {
  final defects = (await OfflineProvider.getAllChildrenFrom<CheckPointDefect>(
              checkpoint.id))
          ?.whereType<CheckPointDefect>()
          .toList() ??
      [];

  for (final defect in defects) {
    await _deleteFilesForData(defect);
    await OfflineProvider.deleteData<CheckPointDefect>(defect.id,
        parentId: checkpoint.id);
  }
}

Future<void> _deleteCheckpointsForCategory(CheckCategory category) async {
  final checkpoints =
      (await OfflineProvider.getAllChildrenFrom<CheckPoint>(category.id))
              ?.whereType<CheckPoint>()
              .toList() ??
          [];

  for (final checkpoint in checkpoints) {
    await _deleteFilesForData(checkpoint);
    await _deleteDefectsForCheckpoint(checkpoint);
    await OfflineProvider.deleteData<CheckPoint>(checkpoint.id,
        parentId: category.id);
  }
}

Future<void> _deleteInspectionLocally(
    InspectionLocation inspection, String rootId) async {
  try {
    await _deleteFilesForData(inspection);

    final docNames = inspection.dokuspaths
            ?.map((doc) => doc.docupath.split('/').last)
            .where((name) => name.isNotEmpty) ??
        [];
    await _deleteLocalFiles(docNames);

    final categories =
        (await OfflineProvider.getAllChildrenFrom<CheckCategory>(inspection.id))
                ?.whereType<CheckCategory>()
                .toList() ??
            [];

    for (final category in categories) {
      await _deleteFilesForData(category);
      await _deleteCheckpointsForCategory(category);
      await OfflineProvider.deleteData<CheckCategory>(category.id,
          parentId: inspection.id);
    }

    await OfflineProvider.deleteData<InspectionLocation>(inspection.id,
        parentId: rootId);
  } catch (e) {
    debugPrint('Failed to remove local inspection ${inspection.id}: $e');
  }
}

Future<void> deleteInspectionFromDevice(InspectionLocation inspection) async {
  final rootId = await API().rootID;
  await _deleteInspectionLocally(inspection, rootId);
  try {
    await OfflineProvider.otherCollection
        .doc('__sync_maps__${inspection.pjNr}')
        .delete();
  } catch (_) {}
}

/// Returns null if the list is unknown, which must not be confused with an empty
/// list: everything that is missing in it is removed from the device.
Future<List<InspectionLocation>?> _fetchRemoteInspectionsForCleanup() async {
  try {
    final rap =
        API().remote.getNextDatapoint<InspectionLocation, WithOffline?>(null);
    final response = await API().remote.postJSON(rap.rd);

    if (response is http.StreamedResponse) {
      final res = await http.Response.fromStream(response);
      if (res.statusCode ~/ 100 != 2) return null;
      return await rap.parser(res);
    } else if (response is http.Response) {
      if (response.statusCode ~/ 100 != 2) return null;
      return await rap.parser(response);
    }
  } catch (e) {
    debugPrint('Failed to fetch remote inspections: $e');
  }
  return null;
}

Future<void> _pruneLocalInspections() async {
  try {
    final remoteInspections = await _fetchRemoteInspectionsForCleanup();
    if (remoteInspections == null) return;
    final remoteIds = remoteInspections.map((insp) => insp.id).toSet();
    final localInspections = await API()
        .local
        .getNextDatapoint<InspectionLocation, WithOffline?>(null);
    final rootId = await API().rootID;

    for (final inspection in localInspections) {
      if (!remoteIds.contains(inspection.id)) {
        await _deleteInspectionLocally(inspection, rootId);
      }
    }
  } catch (e) {
    debugPrint('Failed pruning local inspections: $e');
  }
}

Future<void> _resetForceOfflineFlagsForAllLocalInspections() async {
  try {
    final rootId = await API().rootID;
    Future<Map<String, dynamic>?> _asMap(dynamic v) async {
      if (v is Map<String, dynamic>) return Map<String, dynamic>.from(v);
      if (v is Map) return Map<String, dynamic>.from(v.cast<String, dynamic>());
      return null;
    }

    String _docIdFromKey(String key) => key.split('/').last;

    Future<List<String>> _resetCollection(String collectionName) async {
      final raw =
          await OfflineProvider.readLocalstoreCollection(collectionName);
      if (raw == null) return const [];
      final docIds = <String>[];
      for (final entry in raw.entries) {
        final docId = _docIdFromKey(entry.key);
        final map = await _asMap(entry.value);
        if (map == null) continue;
        map['local_id'] = docId; // normalize legacy docs
        map['offline'] = false;
        await OfflineProvider.db.collection(collectionName).doc(docId).set(map);
        docIds.add(docId);
      }
      return docIds;
    }

    // Root level: inspections
    final inspectionIds = await _resetCollection(rootId);

    // Descend: categories -> checkpoints -> defects
    for (final inspectionId in inspectionIds) {
      final categoryIds = await _resetCollection(inspectionId);
      for (final categoryId in categoryIds) {
        final checkpointIds = await _resetCollection(categoryId);
        for (final checkpointId in checkpointIds) {
          await _resetCollection(checkpointId);
        }
      }
    }
  } catch (e) {
    debugPrint('Failed resetting forceOffline flags: $e');
  }
}

/// Die eigentliche Isolate-Funktion mit Sortierung, Gruppierung, Fortschrittsanzeige & Benachrichtigung.
Future<void> _retryFailedRequestsIsolate(
    _RetryFailedRequestsIsolateInput input) async {
  if (!kIsWeb) {
    BG.initialize(input.rootIsolateToken);
  }

  // debugPrint('retry failed requests isolate started');
  final upsn = UploadProgressWriter();
  await upsn.awaitInitDone();
  // debugPrint('retry failed requests isolate init done');

  if (upsn.loading) {
    input.report(1.0, false, null, 1.0, '');
    return;
  }
  await upsn.setLoading(true);

  // Aktiviere Wakelock, um zu verhindern, dass das Gerät in den Schlafmodus wechselt
  if (!kIsWeb) {
    try {
      await WakelockPlus.enable();
      // debugPrint('Wakelock aktiviert - verhindere Geräteschlafmodus');
    } catch (e) {
      // debugPrint('Fehler beim Aktivieren des Wakelocks: $e');
    }
  }

  // Setze verbesserte HTTP-Einstellungen
  HttpOverrides.global = _ExtendedTimeoutHttpOverrides();
  // Timeline logging retains metadata for every transferred network chunk. A
  // rescue sync can upload hundreds of large photos in one isolate, so keeping
  // it enabled in debug builds lets memory grow until Android kills the app.
  HttpClient.enableTimelineLogging = false;

  // debugPrint('HTTP-Verbindungseinstellungen optimiert für Hintergrundausführung');

  try {
    final failedReqs = await _inspectionVisibility.filterVisibleFailedRequests(
      await API().local.getAllFailedRequests() ?? [],
    );
    final user = await API().user;
    if (user == null) {
      input.report(1.0, false, null, 1.0, '');
      await upsn.setLoading(false);
      return;
    }

    bool success = true;
    final quarantinedRequestIds = <String>{};
    int skippedFiles = 0;
    final grouped = _groupRequestsByInspection(failedReqs);
    final totalRequests =
        grouped.values.fold<int>(0, (acc, list) => acc + list.length);

    if (totalRequests == 0) {
      input.report(1.0, true, null, 1.0, '');
      await upsn.setLoading(false);
      return;
    }

    final progress = SyncProgress(totalRequests);

    // Erster Status
    input.report(
        0.0, null, '', 0.0, _formatDuration(progress.estimatedTimeRemaining));
    upsn.setProgress(0.0);
    await _updateSyncNotification(progress: progress, successSoFar: true);

    // Start-Benachrichtigung mit Ton
    if (input.notificationsAllowed) {
      if (await _ensureNotificationsAllowed()) {
        // debugPrint('Sende START-Benachrichtigung mit Kanal: SYNC_COMPLETE');
        try {
          await AwesomeNotifications().createNotification(
            content: NotificationContent(
              id: 900,
              channelKey:
                  'mbg_all_notifications', // use the shared channel (avoids "channel does not exist")
              title: '🔄 Upload Sync gestartet',
              body:
                  'Die Synchronisierung von ${totalRequests} Requests beginnt...',
              category: NotificationCategory.Progress,
              notificationLayout: NotificationLayout.Default,
              progress: 0,
              locked: false,
              displayOnForeground: true,
              displayOnBackground: true,
              autoDismissible: true, // Automatisch schließen
            ),
            actionButtons: [
              NotificationActionButton(
                key: 'OPEN_APP',
                label: 'Öffnen',
                autoDismissible: true,
              ),
            ],
          );
        } catch (e) {
          // debugPrint('Fehler beim Senden der Start-Benachrichtigung: $e');
        }
      }
    }

    for (final inspId in grouped.keys) {
      progress.currentInspectionId = inspId;
      final requests = grouped[inspId]!;
      progress.currentInspectionTotal = requests.length;
      progress.currentInspectionDone = 0;

      // Maps for this inspection to replace local placeholders with backend identifiers.
      final localIdMap = <String, String>{};
      final imageHashMap = <String, String>{};
      try {
        final stored = await OfflineProvider.getSyncMaps(inspId);
        localIdMap.addAll(stored.localIdMap);
        imageHashMap.addAll(stored.imageHashMap);
      } catch (_) {}

      String? pjNr;
      try {
        if (inspId != 'Backup') {
          final (_, requestData) = requests.first;
          if (requestData != null) {
            final jsonData = requestData.json;
            if (jsonData != null) {
              final data = jsonData['data'];
              Map<String, dynamic> parsedData;

              if (data is String) {
                parsedData = Map<String, dynamic>.from(json.decode(data));
              } else {
                parsedData = Map<String, dynamic>.from(data);
              }

              pjNr = parsedData['PjNr']?.toString();
            }
          }
        }
      } catch (e) {
        debugPrint('Error extracting PJNr: $e');
      }

      await _updateSyncNotification(
        progress: progress,
        successSoFar: success,
        pjNr: pjNr,
      );

      for (int i = 0; i < requests.length; i++) {
        final (docID, rd) = requests[i];
        if (rd == null) {
          progress.doneRequests++;
          progress.currentInspectionDone++;
          continue;
        }

        final start = DateTime.now();

        // Verwende ein exponentielles Backoff-Verfahren für Wiederholungsversuche
        try {
          rd.logIfFailed = false;

          bool requestSuccess = false;

          Future<void> ensureParentLocalIdIfMissing(RequestData req) async {
            final jsonData = req.json;
            if (jsonData == null) return;
            if (req.route != '/set') return;

            final type = jsonData['type']?.toString();
            final dataField = jsonData['data'];
            Map<String, dynamic>? dataMap;
            bool wasString = false;
            if (dataField is String) {
              wasString = true;
              try {
                final decoded = json.decode(dataField);
                if (decoded is Map) {
                  dataMap = Map<String, dynamic>.from(decoded);
                }
              } catch (_) {}
            } else if (dataField is Map) {
              dataMap = Map<String, dynamic>.from(dataField);
            }
            if (dataMap == null) return;

            final hasParent = (dataMap['parent_local_id'] is String) &&
                (dataMap['parent_local_id'] as String).trim().isNotEmpty;
            if (hasParent) return;

            final childId = dataMap['local_id']?.toString();
            if (childId == null || childId.trim().isEmpty) return;

            String? inferred;

            // Category is always directly under the inspection.
            if (type == 'category') {
              inferred = inspId;
            } else if (type == 'checkpoint') {
              try {
                final cats =
                    await OfflineProvider.readLocalstoreCollection(inspId);
                if (cats != null) {
                  for (final key in cats.keys) {
                    final catId = key.split('/').last;
                    final doc = await OfflineProvider.db
                        .collection(catId)
                        .doc(childId)
                        .get();
                    if (doc != null) {
                      inferred = catId;
                      break;
                    }
                  }
                }
              } catch (_) {}
            } else if (type == 'defect') {
              try {
                final cats =
                    await OfflineProvider.readLocalstoreCollection(inspId);
                if (cats != null) {
                  for (final catKey in cats.keys) {
                    final catId = catKey.split('/').last;
                    final cps =
                        await OfflineProvider.readLocalstoreCollection(catId);
                    if (cps == null) continue;
                    for (final cpKey in cps.keys) {
                      final cpId = cpKey.split('/').last;
                      final doc = await OfflineProvider.db
                          .collection(cpId)
                          .doc(childId)
                          .get();
                      if (doc != null) {
                        inferred = cpId;
                        break;
                      }
                    }
                    if (inferred != null) break;
                  }
                }
              } catch (_) {}
            }

            if (inferred == null || inferred.trim().isEmpty) return;
            dataMap['parent_local_id'] = inferred;
            jsonData['data'] = wasString ? json.encode(dataMap) : dataMap;
          }

          void patchRequestInPlace(RequestData req) {
            final jsonData = req.json;
            if (jsonData == null) return;

            String rewriteLocalId(String v) {
              return localIdMap[v] ?? v;
            }

            String rewriteHash(String v) {
              // local hashes might be scoped like "<scope>/__loc__foo.jpg"
              final base = v.contains('/') ? v.split('/').last : v;
              return imageHashMap[base] ?? imageHashMap[v] ?? v;
            }

            // Patch top-level hash param if present.
            final hash = jsonData['hash'];
            if (hash is String && hash.isNotEmpty) {
              jsonData['hash'] = rewriteHash(hash);
            }

            // Patch embedded data payload (Map or JSON string).
            final dataField = jsonData['data'];
            Map<String, dynamic>? dataMap;
            bool wasString = false;
            if (dataField is String) {
              wasString = true;
              try {
                final decoded = json.decode(dataField);
                if (decoded is Map) {
                  dataMap = Map<String, dynamic>.from(decoded);
                }
              } catch (_) {}
            } else if (dataField is Map) {
              dataMap = Map<String, dynamic>.from(dataField);
            }

            if (dataMap != null) {
              final lid = dataMap['local_id'];
              if (lid is String && lid.isNotEmpty) {
                dataMap['local_id'] = rewriteLocalId(lid);
              }
              final plid = dataMap['parent_local_id'];
              if (plid is String && plid.isNotEmpty) {
                dataMap['parent_local_id'] = rewriteLocalId(plid);
              }
              // If mainhash uses local placeholder names, translate it too.
              final mh = dataMap['mainhash'];
              if (mh is String && mh.isNotEmpty) {
                dataMap['mainhash'] = rewriteHash(mh);
              }
              final imgs = dataMap['images'];
              if (imgs is List) {
                dataMap['images'] =
                    imgs.map((e) => e is String ? rewriteHash(e) : e).toList();
              }

              jsonData['data'] = wasString ? json.encode(dataMap) : dataMap;
            }
          }

          // Verbesserte Wiederholungsstrategie mit exponentiellem Backoff
          await _retryWithBackoff(
            operation: () async {
              // Verwende die verbesserte Methode für Socket-Fehler
              final missingFiles =
                  await canonicalizeImageMultipartFilenames(rd);
              if (missingFiles.isNotEmpty) {
                skippedFiles += missingFiles.length;
                debugPrint(
                  'Upload $docID: ${missingFiles.length} fehlende Datei(en) '
                  'übersprungen, die übrigen werden gesendet.',
                );
              }
              await ensureParentLocalIdIfMissing(rd);
              patchRequestInPlace(rd);
              if (imageUploadNeedsServerId(rd)) {
                debugPrint(
                  'Bild-Upload $docID wartet auf die Server-ID seines '
                  'lokalen Datensatzes.',
                );
                return false;
              }
              final baseRes = await API().remote.postJSONWithSocketRetry(
                    rd,
                    maxRetries: 3,
                    initialDelay: Duration(seconds: 2),
                    exponentialBackoff: true,
                  );

              http.Response? res;
              try {
                if (baseRes is http.Response) {
                  res = baseRes;
                } else if (baseRes is http.StreamedResponse) {
                  res = await http.Response.fromStream(baseRes);
                }
              } catch (_) {}

              if (res != null && res.statusCode ~/ 100 == 2) {
                // Learn mappings from successful responses to make later requests stateless.
                try {
                  if (rd.route == '/set') {
                    final decoded = json.decode(res.body);
                    final qr =
                        (decoded is Map) ? decoded['query_result'] : null;
                    if (qr is Map) {
                      final newLocalId = qr['local_id']?.toString();
                      final dataField = rd.json?['data'];
                      String? oldLocalId;
                      String? parentLocalId;
                      if (dataField is Map) {
                        oldLocalId = dataField['local_id']?.toString();
                        parentLocalId =
                            dataField['parent_local_id']?.toString();
                      } else if (dataField is String) {
                        try {
                          final dm = json.decode(dataField);
                          if (dm is Map) {
                            oldLocalId = dm['local_id']?.toString();
                            parentLocalId = dm['parent_local_id']?.toString();
                          }
                        } catch (_) {}
                      }
                      if (oldLocalId != null &&
                          oldLocalId.isNotEmpty &&
                          newLocalId != null &&
                          newLocalId.isNotEmpty &&
                          oldLocalId != newLocalId) {
                        localIdMap[oldLocalId] = newLocalId;
                        try {
                          await OfflineProvider.applyLocalIdMapping(
                            oldLocalId: oldLocalId,
                            newLocalId: newLocalId,
                            parentLocalId: parentLocalId,
                          );
                        } catch (_) {}
                        try {
                          await OfflineProvider.storeSyncMaps(
                            inspId,
                            localIdMap: localIdMap,
                            imageHashMap: imageHashMap,
                          );
                        } catch (_) {}
                      }
                    }
                  } else if (rd.route == '/image/set') {
                    final decoded = json.decode(res.body);
                    final uploaded =
                        (decoded is Map) ? decoded['uploaded_images'] : null;
                    final scope = _extractScopeFromRequest(rd);
                    if (uploaded is List) {
                      for (final e in uploaded) {
                        if (e is Map) {
                          final client = e['client_filename']?.toString();
                          final hash = e['hash']?.toString();
                          if (client != null &&
                              client.isNotEmpty &&
                              hash != null &&
                              hash.isNotEmpty) {
                            imageHashMap[client] = hash;
                            final base = client.contains('/')
                                ? client.split('/').last
                                : client;
                            final baseNoLocalPrefix =
                                base.startsWith(_localImagePrefix)
                                    ? base.substring(_localImagePrefix.length)
                                    : base;
                            final localPrefixedBase =
                                '$_localImagePrefix$baseNoLocalPrefix';
                            imageHashMap[base] = hash;
                            imageHashMap[baseNoLocalPrefix] = hash;
                            imageHashMap[localPrefixedBase] = hash;

                            String scoped(String b) =>
                                scope.isNotEmpty ? '$scope/$b' : b;

                            final candidateStoredNames = <String>[
                              scoped(baseNoLocalPrefix),
                              scoped(base),
                              scoped(localPrefixedBase),
                            ];
                            String storedName = candidateStoredNames.first;
                            for (final candidate in candidateStoredNames) {
                              final f =
                                  await OfflineProvider.localFile(candidate);
                              if (f.existsSync()) {
                                storedName = candidate;
                                break;
                              }
                            }
                            await OfflineProvider.indexImageHash(
                              hash: hash,
                              storedName: storedName,
                              scope: scope,
                            );
                            final fallbackStoredName =
                                scope.isNotEmpty ? '$scope/$hash' : hash;
                            if (fallbackStoredName != storedName) {
                              try {
                                final fallbackFile =
                                    await OfflineProvider.localFile(
                                        fallbackStoredName);
                                if (fallbackFile.existsSync()) {
                                  await fallbackFile.delete();
                                }
                              } catch (_) {}
                            }
                          }
                        }
                      }
                      try {
                        await OfflineProvider.storeSyncMaps(
                          inspId,
                          localIdMap: localIdMap,
                          imageHashMap: imageHashMap,
                        );
                      } catch (_) {}
                    }
                  }
                } catch (_) {}

                await API().local.failedRequestWasSuccessful(docID);
                requestSuccess = true;
                return true;
              } else {
                debugPrint(
                    'Request fehlgeschlagen mit Status: ${res?.statusCode ?? baseRes?.statusCode ?? "null"}');
                return false;
              }
            },
            maxRetries:
                3, // Insgesamt bis zu 9 Versuche (3 in operation * 3 hier)
            initialDelay: Duration(seconds: 5),
          ).catchError((e) {
            debugPrint('Alle Wiederholungsversuche fehlgeschlagen: $e');
            throw e; // Fehler weitergeben
          });

          if (!requestSuccess) {
            debugPrint('Request war nach mehreren Versuchen nicht erfolgreich');
            success = false;
          }
        } on MultipartFileUnavailableException catch (e) {
          await OfflineProvider.quarantineFailedRequest(
            docID,
            reason: 'local multipart file unavailable',
            details: {
              'path': e.path,
              'error': e.reason,
              'candidates': e.candidates,
              'route': rd.route,
            },
          );
          quarantinedRequestIds.add(docID);
          debugPrint(
            'Nicht wiederherstellbarer Upload $docID wurde isoliert; '
            'Synchronisierung wird fortgesetzt: $e',
          );
        } catch (e) {
          debugPrint('Kritischer Fehler bei der Verarbeitung: $e');
          success = false;
        }

        final dur = DateTime.now().difference(start);
        progress.updateTiming(dur);

        progress.doneRequests++;
        progress.currentInspectionDone++;

        final overall = progress.overallProgress;
        final inspProg = progress.currentInspectionProgress;
        final etaStr = _formatDuration(progress.estimatedTimeRemaining);

        input.report(overall, null, inspId, inspProg, etaStr);
        upsn.setProgress(overall);

        await _updateSyncNotification(
          progress: progress,
          successSoFar: success,
          pjNr: pjNr,
        );
      }
    }

    if (success) {
      try {
        // Files of quarantined requests were not uploaded and must be kept.
        await _cleanupMultipartFilesFromRequests(failedReqs
            .where((entry) => !quarantinedRequestIds.contains(entry.$1))
            .toList());
        await _pruneLocalInspections();
        await _resetForceOfflineFlagsForAllLocalInspections();
      } catch (e) {
        debugPrint('Post-upload cleanup failed: $e');
      }
    }

    // Ende
    final skippedUploads = quarantinedRequestIds.length + skippedFiles;
    final finalOverall = progress.overallProgress;
    debugPrint('Final overall progress: $finalOverall');

    input.report(finalOverall, success, null, 1.0, '');
    await upsn.setProgress(finalOverall);
    await upsn.setSuccess(success);
    await upsn.setLoading(false);

    // Abschließende Notification
    if (input.notificationsAllowed) {
      if (await _ensureNotificationsAllowed()) {
        if (success) {
          debugPrint('Sende ERFOLGS-Benachrichtigung mit gemeinsamen Kanal');
          try {
            // NUR diese Benachrichtigung erzeugt einen Ton (sync_complete Kanal)
            await AwesomeNotifications().createNotification(
              content: NotificationContent(
                id: 999, // Eindeutige ID für die Erfolgsbenachrichtigung
                channelKey:
                    'mbg_all_notifications', // GEÄNDERT: Neuer gemeinsamer Kanal
                title: skippedUploads > 0
                    ? '⚠️ Upload Sync mit Hinweisen'
                    : '✅ Upload Sync Done',
                body: skippedUploads > 0
                    ? '$skippedUploads Bild-Upload(s) wurden übersprungen, '
                        'weil die lokale Datei fehlte. Alle übrigen Änderungen '
                        'wurden synchronisiert.'
                    : 'Offline Änderungen wurden erfolgreich synchronisiert.',
                category: NotificationCategory.Progress,
                notificationLayout: NotificationLayout.Default,
                progress: 100,
                locked: false,
                displayOnForeground: true,
                displayOnBackground: true,
                autoDismissible:
                    false, // Diese Benachrichtigung NICHT automatisch schließen
              ),
              actionButtons: [
                NotificationActionButton(
                  key: 'OPEN_APP',
                  label: 'Öffnen',
                  autoDismissible: true,
                ),
              ],
            );
          } catch (e) {
            debugPrint('Fehler beim Senden der Erfolgs-Benachrichtigung: $e');
          }
        } else {
          debugPrint('Sende FEHLER-Benachrichtigung mit gemeinsamen Kanal');
          try {
            // Fehlerbenachrichtigung - kein Ton
            await AwesomeNotifications().createNotification(
              content: NotificationContent(
                id: 997, // Eindeutige ID für die Fehlerbenachrichtigung
                channelKey:
                    'mbg_all_notifications', // GEÄNDERT: Neuer gemeinsamer Kanal
                title: '❌ Upload Sync Failed',
                body: 'Einige Uploads konnten nicht verarbeitet werden.',
                category: NotificationCategory.Progress,
                notificationLayout: NotificationLayout.Default,
                progress: 100,
                locked: false,
                displayOnForeground: true,
                displayOnBackground: true,
                autoDismissible: true, // Automatisch schließen
              ),
              actionButtons: [
                NotificationActionButton(
                  key: 'OPEN_APP',
                  label: 'Öffnen',
                  autoDismissible: true,
                ),
              ],
            );
          } catch (e) {
            debugPrint('Fehler beim Senden der Fehler-Benachrichtigung: $e');
          }
        }
      }
    }
  } catch (e, stackTrace) {
    debugPrint('Unerwarteter Fehler beim Upload-Sync: $e\n$stackTrace');
    input.report(1.0, false, null, 1.0, '');
    await upsn.setSuccess(false);
  } finally {
    await upsn.setLoading(false);
    // Deaktiviere Wakelock am Ende, unabhängig vom Ergebnis
    if (!kIsWeb) {
      try {
        await WakelockPlus.disable();
        debugPrint('Wakelock deaktiviert');
      } catch (e) {
        debugPrint('Fehler beim Deaktivieren des Wakelocks: $e');
      }
    }

    // Setze HTTP-Overrides zurück
    HttpOverrides.global = null;
  }
}

/// Repräsentiert eine gruppierte Inspektion mit allen relevanten Informationen
/// Verständliche Bezeichnung einer Anfrage für die Sync-Ansicht.
@visibleForTesting
String syncRequestLabel(String route) => switch (route) {
      '/set' => 'Neu',
      '/update' => 'Geändert',
      '/delete' => 'Gelöscht',
      '/image/set' => 'Foto-Uploads',
      '/deleteImgH' => 'Gelöschte Fotos',
      '/setMainImgH' => 'Vorschaubild',
      '/pruefer/touch' => 'Prüfer',
      _ => 'Sonstige',
    };

class GroupedInspection {
  final String pjNr;
  final List<String> requests;
  final int total;
  final int completed;
  final double progress;
  final Map<String, int>
      requestTypes; // Neue Map für die verschiedenen Request-Typen
  final int totalSize; // Gesamtgröße aller Requests in Bytes
  final DateTime lastModified; // Zeitstempel der letzten Änderung

  GroupedInspection({
    required this.pjNr,
    required this.requests,
    required this.total,
    required this.completed,
    required this.progress,
    required this.requestTypes,
    required this.totalSize,
    required this.lastModified,
  });

  // Hilfsmethode zum Formatieren der Größe
  String get formattedSize {
    if (totalSize < 1024) return '$totalSize B';
    if (totalSize < 1024 * 1024)
      return '${(totalSize / 1024).toStringAsFixed(1)} KB';
    return '${(totalSize / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  // Hilfsmethode zum Formatieren des Zeitstempels
  String get formattedLastModified {
    final now = DateTime.now();
    final difference = now.difference(lastModified);

    if (difference.inDays > 0) return '${difference.inDays} Tage';
    if (difference.inHours > 0) return '${difference.inHours} Stunden';
    if (difference.inMinutes > 0) return '${difference.inMinutes} Minuten';
    return '${difference.inSeconds} Sekunden';
  }
}

/// Fordert die Benachrichtigungsberechtigung an
Future<bool> _requestNotificationPermission() async {
  debugPrint('Fordere Benachrichtigungsberechtigung an...');

  // Initialisiere die Benachrichtigungen mit nur einem Kanal
  await AwesomeNotifications().initialize(
    'resource://drawable/ic_icon',
    [
      NotificationChannel(
        channelKey:
            'mbg_all_notifications', // GEÄNDERT: Neuer gemeinsamer Kanal
        channelName: 'MBG App Benachrichtigungen',
        channelDescription: 'Alle Benachrichtigungen der MBG App',
        defaultColor: Colors.blue,
        importance:
            NotificationImportance.Max, // Maximale Priorität für Sichtbarkeit
        playSound: true, // Sound einschalten für bessere Erkennung
        enableVibration: true, // Vibration für bessere Erkennung
        ledColor: Colors.blue,
      ),
    ],
  );

  // Keine Test-Benachrichtigung mehr senden
  debugPrint('Benachrichtigungskanal erfolgreich initialisiert');
  return true;
}

/// Prüft alle notwendigen Berechtigungen für die Synchronisierung
Future<bool> _checkPermissions(BuildContext context) async {
  debugPrint('Prüfe Berechtigungen...');

  // Prüfe und fordere Benachrichtigungsberechtigung an
  final notificationStatus =
      await AwesomeNotifications().isNotificationAllowed();
  if (!notificationStatus) {
    debugPrint(
        'Benachrichtigungen sind nicht erlaubt, fordere Berechtigung an...');

    // Versuche die Berechtigung anzufordern
    final permissionGranted = await _requestNotificationPermission();
    if (!permissionGranted) {
      // Zeige Dialog zum Aktivieren der Benachrichtigungen
      final bool? shouldOpenSettings = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) {
          return AlertDialog(
            title: Text('Benachrichtigungen aktivieren'),
            content: Text(
                'Um den Fortschritt der Synchronisierung zu sehen, müssen Benachrichtigungen aktiviert werden. Möchten Sie die Einstellungen öffnen?'),
            actions: <Widget>[
              TextButton(
                child: Text('Abbrechen'),
                onPressed: () => Navigator.of(context).pop(false),
              ),
              TextButton(
                child: Text('Einstellungen öffnen'),
                onPressed: () => Navigator.of(context).pop(true),
              ),
            ],
          );
        },
      );

      if (shouldOpenSettings == true) {
        debugPrint('Öffne App-Einstellungen...');
        // Öffne die App-Einstellungen
        await openAppSettings();

        // Warte kurz und prüfe dann erneut
        await Future.delayed(Duration(seconds: 1));
        final newStatus = await AwesomeNotifications().isNotificationAllowed();
        if (!newStatus) {
          debugPrint('Benachrichtigungen immer noch nicht erlaubt');
          showToast(
              'Bitte erlauben Sie Benachrichtigungen in den Einstellungen');
          return false;
        }
        debugPrint('Benachrichtigungen wurden aktiviert');
      } else {
        debugPrint('Benutzer hat abgebrochen');
        showToast('Bitte erlauben Sie Benachrichtigungen in den Einstellungen');
        return false;
      }
    }
  }

  debugPrint('Alle Berechtigungen sind vorhanden');
  return true;
}

/// Haupt-Klasse, die den Upload orchestriert und im UI aufgerufen wird.
class FailedRequestmanager {
  Future<InspectionLocation> refreshInspectionForDownload(
    InspectionLocation current,
  ) async {
    await API().tryNetwork(requestType: Helper.SimulatedRequestType.GET);
    final request =
        API().remote.getNextDatapoint<InspectionLocation, WithOffline?>(
              null,
              preloadFullImages: false,
            );
    final response = await API().remote.postJSON(request.rd);
    if (response is! http.Response) {
      throw StateError(
        'Inspektionen konnten nicht direkt vom Server geladen werden',
      );
    }
    final inspections = await request.parser(response);
    final refreshed =
        selectRefreshedInspectionForDownload(current, inspections);
    if (refreshed == null) {
      throw StateError(
        'Inspektion ${current.pjNr}/${current.stONr} konnte nicht aktualisiert werden',
      );
    }
    preserveExistingDocumentsForDownload(current, refreshed);
    return refreshed;
  }

  /// Gruppiert die fehlgeschlagenen Requests nach PJNr
  Future<List<GroupedInspection>> getGroupedFailedRequests() async {
    debugPrint('getGroupedFailedRequests: Starte...');
    final failedReqs = await _inspectionVisibility.filterVisibleFailedRequests(
      await API().local.getAllFailedRequests() ?? [],
    );
    debugPrint(
        'getGroupedFailedRequests: ${failedReqs.length} fehlgeschlagene Requests gefunden');

    Map<String, Map<String, dynamic>> groupedRequests = {};

    for (var (id, requestData) in failedReqs) {
      try {
        if (requestData != null) {
          final jsonData = requestData.json;
          if (jsonData != null) {
            final data = jsonData['data'];
            Map<String, dynamic> parsedData;

            if (data is String) {
              parsedData = Map<String, dynamic>.from(json.decode(data));
            } else {
              parsedData = Map<String, dynamic>.from(data);
            }

            final pjNr = parsedData['PjNr']?.toString() ?? 'Unbekannt';
            final route = requestData.route;
            final timestamp =
                DateTime.fromMillisecondsSinceEpoch(int.parse(id, radix: 36));

            if (!groupedRequests.containsKey(pjNr)) {
              groupedRequests[pjNr] = {
                'requests': <String>[],
                'total': 0,
                'completed': 0,
                'progress': 0.0,
                'requestTypes': <String, int>{},
                'totalSize': 0, // Set to 0 or skip for large batches
                'lastModified': timestamp,
              };
            }

            // Aktualisiere die Map mit den Request-Informationen
            final group = groupedRequests[pjNr]!;
            (group['requests'] as List<String>).add(route);
            group['total'] = (group['total'] as int) + 1;

            // Zähle die Request-Typen
            final requestType = syncRequestLabel(route);
            group['requestTypes'][requestType] =
                (group['requestTypes'][requestType] ?? 0) + 1;

            // Do NOT serialize the full request, just estimate or skip size
            // group['totalSize'] = (group['totalSize'] as int) + 0;

            // Aktualisiere den Zeitstempel der letzten Änderung
            if (timestamp.isAfter(group['lastModified'] as DateTime)) {
              group['lastModified'] = timestamp;
            }

            if (parsedData['offline'] == false) {
              group['completed'] = (group['completed'] as int) + 1;
            }
          }
        }
      } catch (e) {
        debugPrint('Error parsing request: $e');
      }
    }

    debugPrint(
        'getGroupedFailedRequests: ${groupedRequests.length} verschiedene Inspektionen gefunden');

    // Berechne den Fortschritt für jede Inspektion
    for (var pjNr in groupedRequests.keys) {
      final total = groupedRequests[pjNr]!['total'] as int;
      final completed = groupedRequests[pjNr]!['completed'] as int;
      groupedRequests[pjNr]!['progress'] = total > 0 ? completed / total : 0.0;
    }

    // Konvertiere die Map in eine Liste von GroupedInspection Objekten
    final result = groupedRequests.entries
        .map((entry) => GroupedInspection(
              pjNr: entry.key,
              requests: List<String>.from(entry.value['requests'] as List),
              total: entry.value['total'] as int,
              completed: entry.value['completed'] as int,
              progress: entry.value['progress'] as double,
              requestTypes:
                  Map<String, int>.from(entry.value['requestTypes'] as Map),
              totalSize: entry.value['totalSize'] as int,
              lastModified: entry.value['lastModified'] as DateTime,
            ))
        .toList();

    debugPrint(
        'getGroupedFailedRequests: Fertig. ${result.length} Inspektionen zurückgegeben');
    return result;
  }

  /// Startet den Upload, ggf. mit fortlaufender Progress-Callback.
  Future<bool> retryFailedrequests({
    required BuildContext context,
    SyncProgressCallback? onProgress,
  }) async {
    debugPrint('retry failed requests started');

    // Prüfe zuerst alle Berechtigungen
    if (!await _checkPermissions(context)) {
      return false;
    }

    try {
      // Check Internet
      await API().tryNetwork(requestType: Helper.SimulatedRequestType.PUT);
    } catch (e) {
      // z.B. wenn Uploads über mobile Daten in den Einstellungen verboten sind
      showToast(e is NoConnectionToBackendException && e.cause != null
          ? e.toString()
          : 'Keine funktionierende Internetverbindung');
      return false;
    }

    // Notifications erlauben?
    bool notificationsAllowed = await allowNotificationGuard(
      context,
      'Wir können dir eine Benachrichtigung über den Sync-Fortschritt senden.',
    );

    // Statt über ein echtes Isolate (spawn) auszulagern,
    // rufen wir hier direkt die Upload-Logik asynchron auf:
    final finalSuccess = await runSyncWithProgress(
      onProgress: onProgress,
      sync: (report) {
        Future<void> upload() =>
            _retryFailedRequestsIsolate(_RetryFailedRequestsIsolateInput(
              rootIsolateToken: RootIsolateToken.instance!,
              report: report,
              notificationsAllowed: notificationsAllowed,
            ));
        if (kIsWeb) return upload();
        return withSyncKeepAlive(
          ping: () async {
            await API()
                .tryNetwork(requestType: Helper.SimulatedRequestType.GET);
          },
          body: upload,
        );
      },
    );

    if (finalSuccess) {
      // Ensure all open dropdown pages rebuild and clear locally completed states.
      SyncEvents.instance.notifySyncCompleted();
    }

    return finalSuccess;
  }

  /// Andere Methoden wie loadAndCacheAll, setOnlineAll etc. können hier bleiben ...
  Future<bool> downloadInspectionForOffline(
    InspectionLocation inspection, {
    required String rootId,
  }) async {
    final progressSession = DownloadProgress.instance.active;
    final collectedAssets = <Data>[inspection];

    try {
      await API().tryNetwork(requestType: Helper.SimulatedRequestType.GET);

      progressSession?.setStep(
        InspectionDownloadSteps.categories,
        label: InspectionDownloadSteps.categoriesLabel,
      );
      progressSession?.reserveTask(
        inspectionDownloadRequestKey('/category/get', inspection.toSmallJson()),
        step: InspectionDownloadSteps.categories,
      );
      final categories = await API()
          .getNextDatapoint<CheckCategory, InspectionLocation>(
            inspection,
            preloadFullImages: false,
          )
          .last;
      collectedAssets.addAll(categories);

      progressSession?.setStep(
        InspectionDownloadSteps.checkpoints,
        label: InspectionDownloadSteps.checkpointsLabel,
      );
      for (final category in categories) {
        progressSession?.reserveTask(
          inspectionDownloadRequestKey(
            '/checkpoint/get',
            category.toSmallJson(),
          ),
          step: InspectionDownloadSteps.checkpoints,
        );
      }

      final categoryByCheckpoint = <CheckPoint, CheckCategory>{};
      final checkpoints = <CheckPoint>[];
      for (final category in categories) {
        final children = await API()
            .getNextDatapoint<CheckPoint, CheckCategory>(
              category,
              preloadFullImages: false,
            )
            .last;
        for (final checkpoint in children) {
          categoryByCheckpoint[checkpoint] = category;
        }
        checkpoints.addAll(children);
        collectedAssets.addAll(children);
      }

      progressSession?.setStep(
        InspectionDownloadSteps.defects,
        label: InspectionDownloadSteps.defectsLabel,
      );
      for (final checkpoint in checkpoints) {
        progressSession?.reserveTask(
          inspectionDownloadRequestKey(
            '/defect/get',
            checkpoint.toSmallJson(),
          ),
          step: InspectionDownloadSteps.defects,
        );
      }

      final defectsByCheckpoint = <CheckPoint, List<CheckPointDefect>>{};
      for (final checkpoint in checkpoints) {
        final defects = await API()
            .getNextDatapoint<CheckPointDefect, CheckPoint>(
              checkpoint,
              preloadFullImages: false,
            )
            .last;
        defectsByCheckpoint[checkpoint] = defects;
        collectedAssets.addAll(defects);
      }

      final warnings = <InspectionDownloadWarning>[];
      final photosSucceeded = await cacheInspectionImagesForDownload(
        collectedAssets,
        progressSession: progressSession,
        onWarning: warnings.add,
      );
      if (photosSucceeded) {
        await saveInspectionDownloadWarnings(
          inspectionDownloadKey(inspection),
          warnings,
        );
      }
      final documentsSucceeded = await cacheInspectionDocumentsForDownload(
        inspection,
        progressSession: progressSession,
      );
      final succeeded = photosSucceeded && documentsSucceeded;
      if (!succeeded) return false;

      for (final entry in defectsByCheckpoint.entries) {
        for (final defect in entry.value) {
          defect.forceOffline = true;
          await API().local.storeData(defect, forId: entry.key.id);
        }
        entry.key.forceOffline = true;
        final category = categoryByCheckpoint[entry.key];
        if (category == null) return false;
        await API().local.storeData(entry.key, forId: category.id);
      }
      for (final category in categories) {
        category.forceOffline = true;
        await API().local.storeData(category, forId: inspection.id);
      }
      inspection.forceOffline = true;
      await API().local.storeData(inspection, forId: rootId);
      return true;
    } catch (error, stackTrace) {
      debugPrint('Inspektionsdownload fehlgeschlagen: $error\n$stackTrace');
      return false;
    }
  }

  Future<bool> loadAndCacheAll<
      ChildData extends WithLangText,
      ParentData extends WithOffline,
      DDModel extends DropDownModel<ChildData, ParentData>>(
    DDModel caller,
    int depth, {
    String? name,
    String? parentID,
    List<Data>? assetCollector,
  }) async {
    final progressSession = DownloadProgress.instance.active;
    final isRootDownloadCall = assetCollector == null;
    final collectedAssets = assetCollector ?? <Data>[];

    void collectAssetData(Data data) {
      collectedAssets.add(data);
    }

    // base-case: CheckPointDefects have no children
    if (depth == 0) return true;
    depth--;
    try {
      //fail early if no connection
      await API().tryNetwork(requestType: Helper.SimulatedRequestType.GET);

      var localAssetsSucceeded = true;
      collectAssetData(caller.currentData);

      //get all children, this will also cache them internally
      if (caller.currentData is CheckPoint) {
        progressSession?.setStep(
          InspectionDownloadSteps.defects,
          label: InspectionDownloadSteps.defectsLabel,
        );
      } else if (caller.currentData is CheckCategory) {
        progressSession?.setStep(
          InspectionDownloadSteps.checkpoints,
          label: InspectionDownloadSteps.checkpointsLabel,
        );
      } else {
        progressSession?.setStep(
          InspectionDownloadSteps.categories,
          label: InspectionDownloadSteps.categoriesLabel,
        );
      }
      var children = await caller.all(preloadFullImages: false).last;
      for (final child in children) {
        collectAssetData(child as Data);
      }

      final childResults = <bool>[];
      for (final child in children) {
        if (depth == 0) {
          childResults.add(true); //base-case as to not call generateNextModel
          continue;
        }
        final childSucceeded = await loadAndCacheAll(
          caller.generateNextModel(child),
          depth,
          name: name,
          parentID: caller.currentData.id,
          assetCollector: collectedAssets,
        );
        childResults.add(childSucceeded);
      }

      if (caller.currentData is InspectionLocation) {
        if (isRootDownloadCall) {
          final warnings = <InspectionDownloadWarning>[];
          final photosSucceeded = await cacheInspectionImagesForDownload(
            collectedAssets,
            progressSession: progressSession,
            onWarning: warnings.add,
          );
          if (photosSucceeded) {
            await saveInspectionDownloadWarnings(
              inspectionDownloadKey(caller.currentData as InspectionLocation),
              warnings,
            );
          }
          localAssetsSucceeded = localAssetsSucceeded && photosSucceeded;
        }
        progressSession?.setStep(
          InspectionDownloadSteps.documents,
          label: InspectionDownloadSteps.documentsPrepareLabel,
        );
        final documentsSucceeded = await cacheInspectionDocumentsForDownload(
          caller.currentData as InspectionLocation,
          progressSession: progressSession,
        );
        localAssetsSucceeded = localAssetsSucceeded && documentsSucceeded;
      }

      //if all children succeeded recursive calling succeeded
      bool success = localAssetsSucceeded && childResults.every((el) => el);
      if (success) {
        caller.currentData.forceOffline = true;
        if (parentID == null) return false;

        try {
          await API().local.storeData(caller.currentData, forId: parentID);
        } catch (e) {
          return false;
        }
      }

      return success;
    } catch (error) {
      debugPrint('failed! ${depth + 1}');
      showToast(error.toString() +
          "\n" +
          'Probiere es später nochmal'); // Using string directly instead of S.current
      return false; //failed
    }
  }

  Future<void> setOnlineAll<ChildData, ParentData, DDModel>(
    DDModel caller,
    int depth, {
    String? name,
    String? parentID,
  }) async {
    // ...
  }
}

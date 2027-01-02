import 'dart:io';
import 'dart:ui' as ui;

import 'package:downsize/downsize.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'svg_image_provider.dart';
import 'upload_dedupe.dart';

class ImageCompressConfig {
  const ImageCompressConfig({
    required this.enabled,
    required this.quality,
    required this.maxLongEdge,
    required this.includeTransparent,
  });

  final bool enabled;
  final int quality;
  final int maxLongEdge;
  final bool includeTransparent;
}

class ImageCompressor {
  static const int kMinBytesToCompress = 64 * 1024;

  /// Keeps the imported pixels as an edit baseline without making our own
  /// source copy look like a shared upload during a second dedupe pass.
  static Future<({UploadWrite source, UploadWrite? image})?> prepareForEditing(
    String sourcePath,
    Directory directory,
    ImageCompressConfig config, {
    bool ownsSource = false,
    bool reuseSourceInPlace = false,
    Future<UploadWrite> Function(String sourcePath)? renderEdits,
  }) async {
    try {
      final file = File(sourcePath);
      final svg = p.extension(sourcePath).toLowerCase() == '.svg';
      final bytes = svg
          ? await SvgImageProvider(file.absolute.path).pngBytes(scale: 1)
          : await file.readAsBytes();
      final source =
          !svg &&
              (ownsSource || reuseSourceInPlace) &&
              _inDirectory(sourcePath, directory)
          ? UploadWrite(sourcePath, reused: !ownsSource)
          : await _writeToUploadDir(
              svg ? p.setExtension(sourcePath, '.png') : sourcePath,
              directory,
              bytes,
              asJpeg: false,
            );
      try {
        if (renderEdits != null) {
          return (source: source, image: await renderEdits(source.path));
        }
        final compressed = await compressBytes(bytes, config);
        if (compressed == null) return (source: source, image: source);
        final image = await _writeToUploadDir(
          sourcePath,
          directory,
          compressed,
          asJpeg: true,
        );
        return (source: source, image: image);
      } catch (error) {
        debugPrint(
          '[ImageCompressor] Failed to prepare image $sourcePath: $error',
        );
        return (source: source, image: null);
      }
    } catch (error) {
      debugPrint('[ImageCompressor] Failed to import $sourcePath: $error');
      return null;
    }
  }

  /// Projection-profile sideways-document correction.
  ///
  /// Camera JPEGs shot flat-lay under portrait lock can carry EXIF
  /// orientation 0/1 while the page content lies sideways, which
  /// vision models read poorly. Text lines are periodic in exactly
  /// one direction: for an upright page the row projection (ink per
  /// row) oscillates between text lines and blank gaps while the
  /// column projection stays flat, and for a sideways page the two
  /// swap. The variance ratio row/column therefore separates them
  /// by orders of magnitude, provided the binarization isolates ink:
  /// an Otsu threshold does, while a fixed percentile does not (the
  /// earlier 55th-percentile cut counted 55% of pixels as ink, so
  /// paper shading swamped the profile and two real sideways exam
  /// pages measured 1.89 and 0.57, both missed). With Otsu those
  /// pages measure 0.212 and 0.012 sideways and 4.7 and 81 upright,
  /// at 6-8% ink; a text-free object photo measures 0.79-0.93.
  /// Pages whose Otsu ink fraction falls outside 2-40% (dark UI
  /// screenshots, night photos) are not measured at all. Below 0.35
  /// the decoded pixels are rotated
  /// counterclockwise into a new JPEG in [directory] and its path
  /// is returned; anything ambiguous, non-JPEG, or undecodable
  /// returns [path] unchanged, so the failure mode is a missed
  /// rotation, never a wrong one. The profile does not determine
  /// direction; sideways pages from this phone consistently need
  /// the counterclockwise turn. Skia applies EXIF orientation
  /// during decode, so correctly tagged photos measure upright
  /// here and pass through untouched. Runs on a ~512px thumbnail:
  /// tens of milliseconds, only at pick time.
  static Future<String> uprightSidewaysJpeg(
    String path,
    Directory directory,
  ) async {
    try {
      final bytes = await File(path).readAsBytes();
      if (_detectFormat(bytes) != _DetectedImageFormat.jpeg) return path;
      final ratio = await _projectionRatio(bytes);
      if (ratio == null || ratio >= 0.35) return path;
      final pixels = await _decodeJpegNative(bytes);
      final rotated = await compute(
        _rotateCcwTask,
        _RotateParams(
          rgba: pixels.bytes,
          width: pixels.width,
          height: pixels.height,
        ),
      );
      final base = p.basenameWithoutExtension(path);
      final written = await _writeToUploadDir(
        p.join(directory.path, '${base.isEmpty ? 'image' : base}_upright.jpg'),
        directory,
        rotated,
        asJpeg: true,
      );
      debugPrint(
        '[ImageCompressor] Rotated sideways document $path '
        '(projection ratio ${ratio.toStringAsFixed(3)})',
      );
      return written.path;
    } catch (error) {
      debugPrint('[ImageCompressor] Sideways check failed for $path: $error');
      return path;
    }
  }

  /// Whether [bytes] hold a complete JPEG: the main image scan
  /// reaches its EOI marker. The walk follows segment lengths, so
  /// an FFD9 inside an APP segment (the EXIF thumbnail, vendor
  /// debug blocks) or trailing embedded images after the main EOI
  /// do not confuse it. Non-JPEG and malformed inputs return false.
  static bool isCompleteJpeg(Uint8List bytes) {
    if (_detectFormat(bytes) != _DetectedImageFormat.jpeg) return false;
    var i = 2; // past SOI
    while (i + 1 < bytes.lengthInBytes) {
      if (bytes[i] != 0xff) return false;
      var marker = bytes[i + 1];
      while (marker == 0xff) {
        // Fill bytes before a marker.
        i++;
        if (i + 1 >= bytes.lengthInBytes) return false;
        marker = bytes[i + 1];
      }
      if (marker == 0xd9) return true; // EOI
      if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8)) {
        i += 2; // standalone markers carry no length
        continue;
      }
      if (i + 3 >= bytes.lengthInBytes) return false;
      final segmentLength = (bytes[i + 2] << 8) | bytes[i + 3];
      if (segmentLength < 2) return false;
      if (marker != 0xda) {
        i += 2 + segmentLength;
        continue;
      }
      // SOS: entropy-coded scan until EOI or the next marker
      // segment (progressive JPEGs interleave scans and tables).
      var j = i + 2 + segmentLength;
      while (j + 1 < bytes.lengthInBytes) {
        if (bytes[j] != 0xff) {
          j++;
          continue;
        }
        final next = bytes[j + 1];
        if (next == 0x00 || (next >= 0xd0 && next <= 0xd7)) {
          j += 2; // stuffed 0xff, or a restart marker
          continue;
        }
        if (next == 0xd9) return true;
        break;
      }
      if (j + 1 >= bytes.lengthInBytes) return false;
      i = j;
    }
    return false;
  }

  /// Waits until the JPEG at [path] is complete, returning whether
  /// it got there. A photo picked seconds after capture can be
  /// copied while the camera is still writing it: the copy then
  /// ends mid-scan (measured 2027-01-02: a 939,201-byte copy of a
  /// 3,181,963-byte photo), and every later decode fails. While
  /// the file keeps growing this waits, up to [timeout]; a file
  /// whose size has been stable for [stableFor] yet is still
  /// incomplete is a closed truncated copy that will never heal,
  /// so it fails fast instead of stalling the pick flow.
  /// Non-JPEG files are not this guard's concern and pass.
  static Future<bool> waitForCompleteJpeg(
    String path, {
    Duration timeout = const Duration(seconds: 8),
    Duration stableFor = const Duration(milliseconds: 600),
    Duration pollInterval = const Duration(milliseconds: 150),
  }) async {
    final file = File(path);
    final deadline = DateTime.now().add(timeout);
    var lastSize = -1;
    var stableSince = DateTime.now();
    while (true) {
      try {
        // First pass reads directly; only a truncated file pays
        // for size polling while it grows.
        final size = lastSize < 0 ? null : await file.length();
        if (size == null || size != lastSize) {
          final bytes = await file.readAsBytes();
          lastSize = bytes.lengthInBytes;
          stableSince = DateTime.now();
          if (_detectFormat(bytes) != _DetectedImageFormat.jpeg) {
            return true;
          }
          if (isCompleteJpeg(bytes)) return true;
        }
      } catch (_) {
        return false;
      }
      final now = DateTime.now();
      if (now.difference(stableSince) >= stableFor) return false;
      if (now.isAfter(deadline)) return false;
      await Future<void>.delayed(pollInterval);
    }
  }

  /// Row/column projection variance ratio of a ~512px thumbnail, or
  /// `null` when the image cannot be measured. Must run on the main
  /// isolate: `dart:ui` decoding is unavailable in `compute`.
  static Future<double?> _projectionRatio(Uint8List bytes) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? frame;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width <= 0 || descriptor.height <= 0) return null;
      final longEdge = descriptor.width > descriptor.height
          ? descriptor.width
          : descriptor.height;
      final scale = longEdge > 512 ? 512 / longEdge : 1.0;
      codec = await descriptor.instantiateCodec(
        targetWidth: (descriptor.width * scale).round().clamp(
          1,
          descriptor.width,
        ),
        targetHeight: (descriptor.height * scale).round().clamp(
          1,
          descriptor.height,
        ),
      );
      frame = (await codec.getNextFrame()).image;
      final byteData = await frame.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) return null;
      return _ratioFromRgba(
        byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        frame.width,
        frame.height,
      );
    } finally {
      frame?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  static double? _ratioFromRgba(Uint8List rgba, int width, int height) {
    final total = width * height;
    if (total == 0 || rgba.lengthInBytes < total * 4) return null;
    final gray = Uint8List(total);
    final hist = List<int>.filled(256, 0);
    for (var i = 0; i < total; i++) {
      final o = i * 4;
      final g = (rgba[o] * 299 + rgba[o + 1] * 587 + rgba[o + 2] * 114) ~/ 1000;
      gray[i] = g;
      hist[g]++;
    }
    // Otsu threshold: separates ink from paper wherever the two
    // modes sit, unlike a percentile cut, which forces a fixed
    // fraction of pixels to count as ink and lets paper shading
    // dominate the projection on sparse pages.
    var sumAll = 0;
    for (var i = 0; i < 256; i++) {
      sumAll += i * hist[i];
    }
    var weightBackground = 0;
    var sumBackground = 0;
    var bestBetweenClass = -1.0;
    var threshold = 0;
    for (var i = 0; i < 256; i++) {
      weightBackground += hist[i];
      if (weightBackground == 0) continue;
      final weightForeground = total - weightBackground;
      if (weightForeground == 0) break;
      sumBackground += i * hist[i];
      final meanBackground = sumBackground / weightBackground;
      final meanForeground = (sumAll - sumBackground) / weightForeground;
      final betweenClass =
          weightBackground *
          weightForeground *
          (meanBackground - meanForeground) *
          (meanBackground - meanForeground);
      if (betweenClass > bestBetweenClass) {
        bestBetweenClass = betweenClass;
        // Ink is gray < threshold, and level i belongs to the
        // dark class, so the cut sits one step above it. Without
        // this, a purely bimodal page (black bars on white) cuts
        // at 0 and counts no ink at all.
        threshold = i + 1;
      }
    }
    final row = List<double>.filled(height, 0);
    final col = List<double>.filled(width, 0);
    var ink = 0;
    for (var y = 0; y < height; y++) {
      final base = y * width;
      for (var x = 0; x < width; x++) {
        if (gray[base + x] < threshold) {
          row[y]++;
          col[x]++;
          ink++;
        }
      }
    }
    // Real document pages carry a few percent ink. Far outside
    // that range the Otsu split is separating something else
    // (a dark screenshot, a night photo), and its projection
    // ratio must not be trusted to rotate the image.
    if (ink < total * 0.02 || ink > total * 0.40) return null;
    for (var y = 0; y < height; y++) {
      row[y] /= width;
    }
    for (var x = 0; x < width; x++) {
      col[x] /= height;
    }
    final colVariance = _variance(col);
    if (colVariance <= 1e-9) return null;
    return _variance(row) / colVariance;
  }

  static double _variance(List<double> values) {
    var mean = 0.0;
    for (final v in values) {
      mean += v;
    }
    mean /= values.length;
    var sum = 0.0;
    for (final v in values) {
      sum += (v - mean) * (v - mean);
    }
    return sum / values.length;
  }

  /// Compresses [srcPath] into [dir].
  ///
  /// Images that are skipped, fail to decode, or would grow are copied
  /// unchanged; an image whose bytes are already stored in [dir] is reused.
  /// Returns `null` only when the source cannot be persisted.
  static Future<UploadWrite?> compressToUploadDir(
    String srcPath,
    Directory dir,
    ImageCompressConfig config, {
    bool reuseSourceInPlace = false,
  }) async {
    Uint8List? originalBytes;
    try {
      originalBytes = await File(srcPath).readAsBytes();
      if (reuseSourceInPlace && _inDirectory(srcPath, dir)) {
        final compressed = await compressBytes(originalBytes, config);
        if (compressed == null) return UploadWrite(srcPath, reused: true);
        return await _writeToUploadDir(srcPath, dir, compressed, asJpeg: true);
      }
      return await storeEncodedImage(srcPath, dir, originalBytes, config);
    } catch (error, stackTrace) {
      debugPrint('[ImageCompressor] Failed to compress $srcPath: $error');
      debugPrintStack(stackTrace: stackTrace);
      if (originalBytes != null) {
        try {
          return await _writeToUploadDir(
            srcPath,
            dir,
            originalBytes,
            asJpeg: false,
          );
        } catch (copyError) {
          debugPrint(
            '[ImageCompressor] Failed to copy original $srcPath: $copyError',
          );
        }
      }
      return null;
    }
  }

  static bool _inDirectory(String path, Directory directory) =>
      p.equals(File(path).absolute.parent.path, directory.absolute.path);

  /// Persists already encoded pixels without introducing a second owner for
  /// the file that this operation just created.
  static Future<UploadWrite> storeEncodedImage(
    String name,
    Directory directory,
    Uint8List bytes,
    ImageCompressConfig config,
  ) async {
    final compressed = await compressBytes(bytes, config);
    return _writeToUploadDir(
      name,
      directory,
      compressed ?? bytes,
      asJpeg: compressed != null,
    );
  }

  /// Returns a smaller JPEG, or `null` when compression should be skipped.
  static Future<Uint8List?> compressBytes(
    Uint8List bytes,
    ImageCompressConfig config,
  ) async {
    if (!config.enabled || bytes.lengthInBytes < kMinBytesToCompress) {
      return null;
    }

    // JPEGs go through the native Skia decoder first. The pure-Dart JPEG
    // decoder (package:image decodeImage) silently returns half-blank
    // images for some real camera JPEGs with DRI restart markers; Skia
    // handles them correctly. A native-decode failure falls back to the
    // pure-Dart path below.
    if (_detectFormat(bytes) == _DetectedImageFormat.jpeg) {
      try {
        return await _compressJpegNative(bytes, config);
      } catch (error, stackTrace) {
        debugPrint(
          '[ImageCompressor] Native JPEG decode failed, falling back: $error',
        );
        debugPrintStack(stackTrace: stackTrace);
      }
    }

    try {
      return await compute(
        _compressTask,
        _CompressTaskParams(
          bytes: bytes,
          quality: config.quality,
          maxLongEdge: config.maxLongEdge,
          includeTransparent: config.includeTransparent,
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('[ImageCompressor] Compression failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      return null;
    }
  }

  /// Decodes a JPEG with the native Skia codec and hands raw RGBA pixels to
  /// a background isolate for resize + JPEG encode.
  ///
  /// Must run on the main isolate: `compute` isolates have no Flutter
  /// engine, so `dart:ui` image decoding cannot run there.
  ///
  /// Throws only when the native decode itself fails; callers fall back to
  /// the pure-Dart path in that case. Returns `null` when compression should
  /// be skipped (already small enough), matching [compressBytes]. A resize /
  /// encode failure after a successful decode returns `null` instead of
  /// falling back: the pure-Dart decoder is the component that silently
  /// truncates this exact class of JPEGs.
  static Future<Uint8List?> _compressJpegNative(
    Uint8List bytes,
    ImageCompressConfig config,
  ) async {
    final pixels = await _decodeJpegNative(bytes);
    try {
      return await compute(
        _compressPixelsTask,
        _CompressPixelsParams(
          rgba: pixels.bytes,
          width: pixels.width,
          height: pixels.height,
          quality: config.quality,
          maxLongEdge: config.maxLongEdge,
          originalLength: bytes.lengthInBytes,
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('[ImageCompressor] Native pixel compression failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      return null;
    }
  }

  /// Decodes JPEG [bytes] with the Skia codec and returns raw RGBA pixels.
  /// The codec applies EXIF orientation during decode, so the returned
  /// pixels are already upright; the downstream `bakeOrientation` is a
  /// no-op for them (the rebuilt image carries no EXIF data).
  /// Must run on the main isolate. Throws on decode failure.
  static Future<({Uint8List bytes, int width, int height})> _decodeJpegNative(
    Uint8List bytes,
  ) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? frame;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width <= 0 || descriptor.height <= 0) {
        throw const FormatException('Invalid image dimensions');
      }
      codec = await descriptor.instantiateCodec();
      frame = (await codec.getNextFrame()).image;
      final byteData = await frame.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) {
        throw const FormatException('Failed to read image pixels');
      }
      return (
        bytes: byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        width: frame.width,
        height: frame.height,
      );
    } finally {
      frame?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  static Future<UploadWrite> _writeToUploadDir(
    String srcPath,
    Directory dir,
    Uint8List bytes, {
    required bool asJpeg,
  }) async {
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    final originalName = p.basename(srcPath);
    final baseName = p.basenameWithoutExtension(originalName);
    final outputName = asJpeg
        ? '${baseName.isEmpty ? 'image' : baseName}.jpg'
        : (originalName.isEmpty ? 'image' : originalName);

    // Reuse an already stored image with the same name and bytes instead of
    // piling up copies; this also covers re-importing a file from [dir].
    final existing = await UploadDedupe.findIdentical(dir, bytes, outputName);
    if (existing != null) return UploadWrite(existing, reused: true);

    final reserved = await UploadDedupe.reserveUniqueFile(dir, outputName);
    try {
      await reserved.writeAsBytes(bytes, flush: true);
      return UploadWrite(reserved.path, reused: false);
    } catch (_) {
      try {
        await reserved.delete();
      } catch (_) {}
      rethrow;
    }
  }
}

enum _DetectedImageFormat { jpeg, png, gif, other }

class _CompressTaskParams {
  const _CompressTaskParams({
    required this.bytes,
    required this.quality,
    required this.maxLongEdge,
    required this.includeTransparent,
  });

  final Uint8List bytes;
  final int quality;
  final int maxLongEdge;
  final bool includeTransparent;
}

Uint8List? _compressTask(_CompressTaskParams params) {
  final format = _detectFormat(params.bytes);

  switch (format) {
    case _DetectedImageFormat.jpeg:
      break;
    case _DetectedImageFormat.png:
      if (!params.includeTransparent && _pngNeedsOptIn(params.bytes)) {
        return null;
      }
      break;
    case _DetectedImageFormat.gif:
    case _DetectedImageFormat.other:
      if (!params.includeTransparent) {
        return null;
      }
      break;
  }

  final compressed = Downsize().compress(
    Config(
      data: params.bytes,
      quality: params.quality,
      maxLongEdge: params.maxLongEdge,
    ),
  );
  if (compressed == null ||
      compressed.lengthInBytes >= params.bytes.lengthInBytes) {
    return null;
  }
  return compressed;
}

class _CompressPixelsParams {
  const _CompressPixelsParams({
    required this.rgba,
    required this.width,
    required this.height,
    required this.quality,
    required this.maxLongEdge,
    required this.originalLength,
  });

  final Uint8List rgba;
  final int width;
  final int height;
  final int quality;
  final int maxLongEdge;
  final int originalLength;
}

/// Resizes raw RGBA pixels (already decoded with the native codec, EXIF
/// orientation already applied) and encodes them as JPEG. Runs in a
/// background isolate via [compute]; must not touch `dart:ui`.
Uint8List? _compressPixelsTask(_CompressPixelsParams params) {
  final image = img.Image.fromBytes(
    width: params.width,
    height: params.height,
    bytes: params.rgba.buffer,
    bytesOffset: params.rgba.offsetInBytes,
    numChannels: 4,
  );
  final compressed = Downsize().compressJpg(
    image: image,
    config: Config(
      // `data` is unused by compressJpg (it only reads quality,
      // minQuality, maxSize and maxLongEdge); required by the constructor.
      data: Uint8List(0),
      quality: params.quality,
      maxLongEdge: params.maxLongEdge,
    ),
  );
  if (compressed.lengthInBytes >= params.originalLength) {
    return null;
  }
  return compressed;
}

class _RotateParams {
  const _RotateParams({
    required this.rgba,
    required this.width,
    required this.height,
  });

  final Uint8List rgba;
  final int width;
  final int height;
}

/// Rotates raw RGBA pixels counterclockwise and encodes them as JPEG.
/// Runs in a background isolate via [compute]; must not touch `dart:ui`.
/// The pixel mapping is spelled out instead of using a library rotate
/// so the direction is unambiguous: a point on the east side of the
/// source lands on the north side of the result.
Uint8List _rotateCcwTask(_RotateParams params) {
  final width = params.width;
  final height = params.height;
  final src = params.rgba;
  final dst = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final s = (y * width + x) * 4;
      final d = ((width - 1 - x) * height + y) * 4;
      dst[d] = src[s];
      dst[d + 1] = src[s + 1];
      dst[d + 2] = src[s + 2];
      dst[d + 3] = 255;
    }
  }
  final image = img.Image.fromBytes(
    width: height,
    height: width,
    bytes: dst.buffer,
    numChannels: 4,
  );
  return img.encodeJpg(image, quality: 92);
}

_DetectedImageFormat _detectFormat(Uint8List bytes) {
  if (bytes.lengthInBytes >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return _DetectedImageFormat.jpeg;
  }
  if (bytes.lengthInBytes >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4e &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0d &&
      bytes[5] == 0x0a &&
      bytes[6] == 0x1a &&
      bytes[7] == 0x0a) {
    return _DetectedImageFormat.png;
  }
  if (bytes.lengthInBytes >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    return _DetectedImageFormat.gif;
  }
  return _DetectedImageFormat.other;
}

bool _pngNeedsOptIn(Uint8List bytes) {
  const ihdrChunkEnd = 33;
  if (bytes.lengthInBytes < ihdrChunkEnd ||
      _readUint32(bytes, 8) != 13 ||
      !_isChunkType(bytes, 12, 0x49, 0x48, 0x44, 0x52)) {
    return false;
  }

  // This is intentionally conservative: color types 4/6 and tRNS mean the
  // image can contain transparency. An all-opaque alpha channel is therefore
  // skipped too; proving otherwise would require the full pixel scan avoided
  // here.
  final colorType = bytes[25];
  if (colorType == 4 || colorType == 6) return true;

  var offset = ihdrChunkEnd;
  while (offset + 12 <= bytes.lengthInBytes) {
    final dataLength = _readUint32(bytes, offset);
    if (dataLength > bytes.lengthInBytes - offset - 12) return false;

    final typeOffset = offset + 4;
    if (_isChunkType(bytes, typeOffset, 0x74, 0x52, 0x4e, 0x53) ||
        _isChunkType(bytes, typeOffset, 0x61, 0x63, 0x54, 0x4c)) {
      return true;
    }
    if (_isChunkType(bytes, typeOffset, 0x49, 0x44, 0x41, 0x54) ||
        _isChunkType(bytes, typeOffset, 0x49, 0x45, 0x4e, 0x44)) {
      return false;
    }
    offset += dataLength + 12;
  }
  return false;
}

int _readUint32(Uint8List bytes, int offset) {
  return bytes[offset] << 24 |
      bytes[offset + 1] << 16 |
      bytes[offset + 2] << 8 |
      bytes[offset + 3];
}

bool _isChunkType(Uint8List bytes, int offset, int a, int b, int c, int d) {
  return bytes[offset] == a &&
      bytes[offset + 1] == b &&
      bytes[offset + 2] == c &&
      bytes[offset + 3] == d;
}

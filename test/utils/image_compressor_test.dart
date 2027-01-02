import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:Kelivo/utils/image_compressor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

void main() {
  const config = ImageCompressConfig(
    enabled: true,
    quality: 70,
    maxLongEdge: 1024,
    includeTransparent: false,
  );

  test('compresses a large JPEG and limits its longest edge', () async {
    final source = img.encodeJpg(_noiseImage(1600, 1000), quality: 100);

    final result = await ImageCompressor.compressBytes(source, config);

    expect(result, isNotNull);
    expect(result!.lengthInBytes, lessThan(source.lengthInBytes));
    expect(img.JpegDecoder().isValidFile(result), isTrue);
    final decoded = img.decodeJpg(result)!;
    expect(max(decoded.width, decoded.height), 1024);
  });

  test(
    'uses PNG metadata to gate alpha, transparency, and animation',
    () async {
      final opaque = _noiseImage(512, 512);
      final opaqueBytes = img.encodePng(opaque);
      final opaqueResult = await ImageCompressor.compressBytes(
        opaqueBytes,
        config,
      );
      expect(opaqueResult, isNotNull);

      final opaqueWithAlpha = img.encodePng(
        _noiseImage(512, 512, withAlpha: true),
      );
      expect(
        await ImageCompressor.compressBytes(opaqueWithAlpha, config),
        isNull,
      );

      final indexedWithTransparencyChunk = img.encodePng(
        _opaqueIndexedImage(512, 512),
      );
      expect(
        await ImageCompressor.compressBytes(
          indexedWithTransparencyChunk,
          config,
        ),
        isNull,
      );

      final transparent = _noiseImage(512, 512, withAlpha: true);
      for (var y = 0; y < transparent.height; y++) {
        for (var x = 0; x < transparent.width ~/ 4; x++) {
          final pixel = transparent.getPixel(x, y);
          transparent.setPixelRgba(x, y, pixel.r, pixel.g, pixel.b, 0);
        }
      }
      final transparentBytes = img.encodePng(transparent);
      expect(
        await ImageCompressor.compressBytes(transparentBytes, config),
        isNull,
      );

      final flattened = await ImageCompressor.compressBytes(
        transparentBytes,
        const ImageCompressConfig(
          enabled: true,
          quality: 70,
          maxLongEdge: 1024,
          includeTransparent: true,
        ),
      );
      expect(flattened, isNotNull);
      final decoded = img.decodeJpg(flattened!)!;
      final whitePixel = decoded.getPixel(20, decoded.height ~/ 2);
      expect(whitePixel.r, greaterThan(240));
      expect(whitePixel.g, greaterThan(240));
      expect(whitePixel.b, greaterThan(240));

      final animated = _noiseImage(320, 320)..addFrame(_noiseImage(320, 320));
      final animatedBytes = img.encodePng(animated);
      expect(img.decodePng(animatedBytes)!.hasAnimation, isTrue);
      expect(
        await ImageCompressor.compressBytes(animatedBytes, config),
        isNull,
      );
      expect(
        await ImageCompressor.compressBytes(
          animatedBytes,
          const ImageCompressConfig(
            enabled: true,
            quality: 70,
            maxLongEdge: 1024,
            includeTransparent: true,
          ),
        ),
        isNotNull,
      );
    },
  );

  test('gates other formats and safely skips unusable inputs', () async {
    final sourceImage = _noiseImage(512, 512);
    final gif = img.encodeGif(sourceImage);
    final bmp = img.encodeBmp(sourceImage);

    expect(await ImageCompressor.compressBytes(gif, config), isNull);
    expect(await ImageCompressor.compressBytes(bmp, config), isNull);
    expect(
      await ImageCompressor.compressBytes(
        gif,
        const ImageCompressConfig(
          enabled: true,
          quality: 70,
          maxLongEdge: 1024,
          includeTransparent: true,
        ),
      ),
      isNotNull,
    );
    expect(
      await ImageCompressor.compressBytes(
        bmp,
        const ImageCompressConfig(
          enabled: true,
          quality: 70,
          maxLongEdge: 1024,
          includeTransparent: true,
        ),
      ),
      isNotNull,
    );
    expect(
      await ImageCompressor.compressBytes(
        img.encodeJpg(sourceImage, quality: 100),
        const ImageCompressConfig(
          enabled: false,
          quality: 70,
          maxLongEdge: 1024,
          includeTransparent: true,
        ),
      ),
      isNull,
    );
    expect(
      await ImageCompressor.compressBytes(
        Uint8List(ImageCompressor.kMinBytesToCompress),
        const ImageCompressConfig(
          enabled: true,
          quality: 70,
          maxLongEdge: 1024,
          includeTransparent: true,
        ),
      ),
      isNull,
    );
    expect(
      await ImageCompressor.compressBytes(
        img.encodeJpg(img.Image(width: 16, height: 16)),
        config,
      ),
      isNull,
    );

    final lowQualityJpeg = img.encodeJpg(_noiseImage(1600, 1000), quality: 1);
    expect(
      lowQualityJpeg.lengthInBytes,
      greaterThanOrEqualTo(ImageCompressor.kMinBytesToCompress),
    );
    expect(
      await ImageCompressor.compressBytes(
        lowQualityJpeg,
        const ImageCompressConfig(
          enabled: true,
          quality: 100,
          maxLongEdge: 2000,
          includeTransparent: false,
        ),
      ),
      isNull,
    );
  });

  test('reuses stored uploads and keeps differing images apart', () async {
    final temp = await Directory.systemTemp.createTemp(
      'kelivo_image_compressor_test_',
    );
    addTearDown(() => temp.delete(recursive: true));
    final sourceDir = Directory(p.join(temp.path, 'source'))
      ..createSync(recursive: true);
    final uploadDir = Directory(p.join(temp.path, 'upload'));
    final source = File(p.join(sourceDir.path, 'photo.png'));
    await source.writeAsBytes(img.encodePng(_noiseImage(512, 512)));

    final first = await ImageCompressor.compressToUploadDir(
      source.path,
      uploadDir,
      config,
    );
    expect(first, isNotNull);
    final firstPath = first!.path;
    expect(first.reused, isFalse);
    expect(p.basename(firstPath), 'photo.jpg');

    // Re-importing the very same picture reuses the stored copy.
    final again = await ImageCompressor.compressToUploadDir(
      source.path,
      uploadDir,
      config,
    );
    expect(again?.path, firstPath);
    expect(again?.reused, isTrue);
    expect(uploadDir.listSync().whereType<File>(), hasLength(1));

    // A different picture under the same name gets a versioned name.
    final firstBytes = await File(firstPath).readAsBytes();
    final other = File(p.join(sourceDir.path, 'photo.png'));
    await other.writeAsBytes(img.encodePng(_noiseImage(480, 480)));
    final second = await ImageCompressor.compressToUploadDir(
      other.path,
      uploadDir,
      config,
    );
    expect(second, isNotNull);
    expect(second!.reused, isFalse);
    expect(p.basename(second.path), 'photo(1).jpg');
    expect(await File(firstPath).readAsBytes(), orderedEquals(firstBytes));

    // Re-importing a stored upload never rewrites it in place.
    expect(
      await ImageCompressor.compressToUploadDir(firstPath, uploadDir, config),
      isNotNull,
    );
    expect(await File(firstPath).readAsBytes(), orderedEquals(firstBytes));

    expect(
      await ImageCompressor.compressToUploadDir(
        p.join(sourceDir.path, 'missing.png'),
        uploadDir,
        config,
      ),
      isNull,
    );
  });

  test('concurrent imports never clobber each other', () async {
    final temp = await Directory.systemTemp.createTemp(
      'kelivo_image_compressor_test_',
    );
    addTearDown(() => temp.delete(recursive: true));
    final sourceDir = Directory(p.join(temp.path, 'source'))
      ..createSync(recursive: true);
    final uploadDir = Directory(p.join(temp.path, 'upload'));
    final first = File(p.join(sourceDir.path, 'photo.png'));
    final second = File(p.join(sourceDir.path, 'other.png'));
    await first.writeAsBytes(img.encodePng(_noiseImage(512, 512)));
    await second.writeAsBytes(img.encodePng(_noiseImage(400, 400)));

    final paths = await Future.wait([
      ImageCompressor.compressToUploadDir(first.path, uploadDir, config),
      ImageCompressor.compressToUploadDir(second.path, uploadDir, config),
    ]);

    expect(paths, everyElement(isNotNull));
    expect(paths.map((write) => write?.path).toSet(), hasLength(2));
    for (final path in paths.nonNulls.map((write) => write.path)) {
      expect(
        img.JpegDecoder().isValidFile(await File(path).readAsBytes()),
        isTrue,
      );
    }
  });

  test('uprights a sideways document page and leaves upright pages', () async {
    final dir = await Directory.systemTemp.createTemp('kelivo-upright-');
    addTearDown(() => dir.delete(recursive: true));

    final uprightFile = File(p.join(dir.path, 'upright.jpg'));
    await uprightFile.writeAsBytes(
      img.encodeJpg(_textPage(sideways: false), quality: 95),
    );
    expect(
      await ImageCompressor.uprightSidewaysJpeg(uprightFile.path, dir),
      uprightFile.path,
    );

    final sidewaysFile = File(p.join(dir.path, 'sideways.jpg'));
    await sidewaysFile.writeAsBytes(
      img.encodeJpg(_textPage(sideways: true), quality: 95),
    );
    final rotatedPath = await ImageCompressor.uprightSidewaysJpeg(
      sidewaysFile.path,
      dir,
    );
    expect(rotatedPath, isNot(sidewaysFile.path));
    final rotated = img.decodeJpg(await File(rotatedPath).readAsBytes())!;
    // 600x800 sideways becomes 800x600 upright.
    expect(rotated.width, 800);
    expect(rotated.height, 600);
    // The marker block sat on the east side of the sideways page;
    // counterclockwise rotation puts it on the north side.
    expect(rotated.getPixel(400, 30).r, lessThan(80));
    expect(rotated.getPixel(400, 570).r, greaterThan(180));
  });

  test('uprights a sparse shaded sideways page, leaves dark images', () async {
    final dir = await Directory.systemTemp.createTemp('kelivo-upright-');
    addTearDown(() => dir.delete(recursive: true));

    // Half-blank page under a shading gradient: the shape that a
    // percentile binarization missed on real exam photos.
    final sidewaysFile = File(p.join(dir.path, 'sparse-sideways.jpg'));
    await sidewaysFile.writeAsBytes(
      img.encodeJpg(_sparseShadedPage(sideways: true), quality: 95),
    );
    final rotatedPath = await ImageCompressor.uprightSidewaysJpeg(
      sidewaysFile.path,
      dir,
    );
    expect(rotatedPath, isNot(sidewaysFile.path));

    final uprightFile = File(p.join(dir.path, 'sparse-upright.jpg'));
    await uprightFile.writeAsBytes(
      img.encodeJpg(_sparseShadedPage(sideways: false), quality: 95),
    );
    expect(
      await ImageCompressor.uprightSidewaysJpeg(uprightFile.path, dir),
      uprightFile.path,
    );

    // Light bars on a dark ground are not ink on paper; the ink
    // fraction guard must keep this from rotating.
    final darkFile = File(p.join(dir.path, 'dark.jpg'));
    await darkFile.writeAsBytes(
      img.encodeJpg(_darkSidewaysBars(), quality: 95),
    );
    expect(
      await ImageCompressor.uprightSidewaysJpeg(darkFile.path, dir),
      darkFile.path,
    );
  });

  test('detects truncated JPEGs past an embedded thumbnail EOI', () {
    final complete = img.encodeJpg(_textPage(sideways: false), quality: 95);
    expect(ImageCompressor.isCompleteJpeg(complete), isTrue);
    expect(
      ImageCompressor.isCompleteJpeg(
        complete.sublist(0, complete.length * 2 ~/ 3),
      ),
      isFalse,
    );

    // An APP1 segment holding FFD9 (as an EXIF thumbnail does)
    // must not make a truncated main scan look complete.
    final withThumbnail = Uint8List.fromList([
      0xff, 0xd8, // SOI
      0xff, 0xe1, 0x00, 0x06, 0xff, 0xd9, 0x01, 0x02, // APP1
      ...complete.sublist(2),
    ]);
    expect(ImageCompressor.isCompleteJpeg(withThumbnail), isTrue);
    expect(
      ImageCompressor.isCompleteJpeg(
        withThumbnail.sublist(0, withThumbnail.length * 2 ~/ 3),
      ),
      isFalse,
    );

    expect(
      ImageCompressor.isCompleteJpeg(img.encodePng(_textPage(sideways: false))),
      isFalse,
    );
  });

  test(
    'waitForCompleteJpeg waits out growth, fails fast when stable',
    () async {
      final dir = await Directory.systemTemp.createTemp('kelivo-truncated-');
      addTearDown(() => dir.delete(recursive: true));
      final complete = img.encodeJpg(_noiseImage(800, 600), quality: 95);
      final cut = complete.length ~/ 3;

      final growing = File(p.join(dir.path, 'growing.jpg'));
      await growing.writeAsBytes(complete.sublist(0, cut));
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 300), () async {
          await growing.writeAsBytes(
            complete.sublist(cut),
            mode: FileMode.append,
          );
        }),
      );
      expect(await ImageCompressor.waitForCompleteJpeg(growing.path), isTrue);

      final stable = File(p.join(dir.path, 'stable.jpg'));
      await stable.writeAsBytes(complete.sublist(0, cut));
      final stopwatch = Stopwatch()..start();
      expect(await ImageCompressor.waitForCompleteJpeg(stable.path), isFalse);
      // A closed truncated copy fails on the stability window,
      // not after the full timeout.
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
    },
  );
}

img.Image _noiseImage(int width, int height, {bool withAlpha = false}) {
  final image = img.Image(
    width: width,
    height: height,
    numChannels: withAlpha ? 4 : 3,
  );
  final random = Random(7);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelRgba(
        x,
        y,
        random.nextInt(256),
        random.nextInt(256),
        random.nextInt(256),
        255,
      );
    }
  }
  return image;
}

img.Image _opaqueIndexedImage(int width, int height) {
  final random = Random(7);
  final palette = img.PaletteUint8(256, 4);
  for (var i = 0; i < palette.numColors; i++) {
    palette.setRgba(
      i,
      random.nextInt(256),
      random.nextInt(256),
      random.nextInt(256),
      255,
    );
  }
  final image = img.Image(width: width, height: height, palette: palette);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      image.setPixelIndex(x, y, random.nextInt(256));
    }
  }
  return image;
}

/// White page with dark bars standing in for text lines. Upright bars
/// run horizontally; sideways bars run vertically and a marker block
/// sits on the east side, where a page header would be after a
/// landscape shot stored in portrait pixels.
img.Image _textPage({required bool sideways}) {
  final image = img.Image(width: 600, height: 800, numChannels: 3);
  img.fill(image, color: img.ColorRgb8(255, 255, 255));
  final black = img.ColorRgb8(0, 0, 0);
  if (sideways) {
    for (var x = 40; x < 560; x += 40) {
      img.fillRect(image, x1: x, y1: 40, x2: x + 12, y2: 760, color: black);
    }
    img.fillRect(image, x1: 540, y1: 360, x2: 590, y2: 440, color: black);
  } else {
    for (var y = 40; y < 760; y += 40) {
      img.fillRect(image, x1: 40, y1: y, x2: 560, y2: y + 12, color: black);
    }
  }
  return image;
}

/// Half-blank page under a left-to-right shading gradient, bars
/// only on one half. Paper gray runs 190-245, so any binarization
/// that forces a fixed ink fraction cuts inside the paper.
img.Image _sparseShadedPage({required bool sideways}) {
  final image = img.Image(width: 600, height: 800, numChannels: 3);
  for (var y = 0; y < 800; y++) {
    for (var x = 0; x < 600; x++) {
      final gray = 190 + x * 55 ~/ 600;
      image.setPixelRgb(x, y, gray, gray, gray);
    }
  }
  final black = img.ColorRgb8(0, 0, 0);
  if (sideways) {
    for (var x = 340; x < 580; x += 40) {
      img.fillRect(image, x1: x, y1: 40, x2: x + 12, y2: 760, color: black);
    }
  } else {
    for (var y = 40; y < 400; y += 40) {
      img.fillRect(image, x1: 40, y1: y, x2: 560, y2: y + 12, color: black);
    }
  }
  return image;
}

/// Vertical light bars on a dark ground: sideways-looking
/// periodicity, but not ink on paper.
img.Image _darkSidewaysBars() {
  final image = img.Image(width: 600, height: 800, numChannels: 3);
  img.fill(image, color: img.ColorRgb8(35, 35, 35));
  final light = img.ColorRgb8(210, 210, 210);
  for (var x = 40; x < 560; x += 40) {
    img.fillRect(image, x1: x, y1: 40, x2: x + 12, y2: 760, color: light);
  }
  return image;
}

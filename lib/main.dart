import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:saver_gallery/saver_gallery.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:platform_image_converter/platform_image_converter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

// Read image dimensions from container headers only. Import must never fully
// decode a 20–100 MP photograph on the Flutter UI isolate just to learn its size.
Map<String, int>? _readImageHeader(Uint8List bytes) {
  if (bytes.length < 16) return null;
  int u16be(int o) => (o >= 0 && o + 2 <= bytes.length) ? (bytes[o] << 8) | bytes[o + 1] : -1;
  int u32be(int o) => (o >= 0 && o + 4 <= bytes.length)
      ? (bytes[o] << 24) | (bytes[o + 1] << 16) | (bytes[o + 2] << 8) | bytes[o + 3] : -1;
  int u16le(int o) => (o >= 0 && o + 2 <= bytes.length) ? bytes[o] | (bytes[o + 1] << 8) : -1;
  int u32le(int o) => (o >= 0 && o + 4 <= bytes.length)
      ? bytes[o] | (bytes[o + 1] << 8) | (bytes[o + 2] << 16) | (bytes[o + 3] << 24) : -1;
  int s32le(int o) { final value = u32le(o); return value >= 0x80000000 ? value - 0x100000000 : value; }
  Map<String, int>? result(int w, int h, [int orientation = 1]) {
    if (w <= 0 || h <= 0 || w > 100000 || h > 100000) return null;
    if (orientation >= 5 && orientation <= 8) { final t = w; w = h; h = t; }
    return <String, int>{'width': w, 'height': h};
  }
  int? tiffValue(int start, int limit, int wantedTag, bool little) {
    int r16(int o) => o < start || o + 2 > limit ? -1 : (little ? u16le(o) : u16be(o));
    int r32(int o) => o < start || o + 4 > limit ? -1 : (little ? u32le(o) : u32be(o));
    if (start + 8 > limit) return null;
    final ifdRel = r32(start + 4);
    if (ifdRel < 8 || start + ifdRel + 2 > limit) return null;
    final ifd = start + ifdRel;
    final count = r16(ifd);
    if (count < 0 || count > 4096 || ifd + 2 + count * 12 > limit) return null;
    for (var n = 0; n < count; n++) {
      final e = ifd + 2 + n * 12;
      if (r16(e) != wantedTag) continue;
      final type = r16(e + 2), itemCount = r32(e + 4);
      if (itemCount <= 0 || itemCount > 1024) return null;
      if (type == 3) {
        if (itemCount == 1) return r16(e + 8);
        final off = start + r32(e + 8);
        return off >= start && off + 2 <= limit ? r16(off) : null;
      }
      if (type == 4) {
        if (itemCount == 1) return r32(e + 8);
        final off = start + r32(e + 8);
        return off >= start && off + 4 <= limit ? r32(off) : null;
      }
      return null;
    }
    return null;
  }
  Map<String, int>? tiffHeader(int start, int limit) {
    if (start + 8 > limit) return null;
    final little = bytes[start] == 0x49 && bytes[start + 1] == 0x49;
    if (!little && !(bytes[start] == 0x4D && bytes[start + 1] == 0x4D)) return null;
    final magic = little ? u16le(start + 2) : u16be(start + 2);
    if (magic != 42) return null;
    final w = tiffValue(start, limit, 256, little);
    final h = tiffValue(start, limit, 257, little);
    final orientation = tiffValue(start, limit, 274, little) ?? 1;
    return (w == null || h == null) ? null : result(w, h, orientation);
  }

  // JPEG: scan marker headers until SOS; no entropy data is decoded.
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    var p = 2, width = 0, height = 0, orientation = 1;
    final sof = <int>{0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF};
    final scanLimit = bytes.length < 4 * 1024 * 1024 ? bytes.length : 4 * 1024 * 1024;
    while (p + 4 < scanLimit) {
      if (bytes[p] != 0xFF) { p++; continue; }
      while (p < scanLimit && bytes[p] == 0xFF) { p++; }
      if (p >= scanLimit) break;
      final marker = bytes[p++];
      if (marker == 0xDA || marker == 0xD9) break;
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
      final length = u16be(p);
      if (length < 2 || p + length > scanLimit) break;
      final data = p + 2;
      if (marker == 0xE1 && data + 14 <= p + length &&
          bytes[data] == 0x45 && bytes[data + 1] == 0x78 && bytes[data + 2] == 0x69 &&
          bytes[data + 3] == 0x66 && bytes[data + 4] == 0 && bytes[data + 5] == 0) {
        final tiffStart = data + 6;
        final little = bytes[tiffStart] == 0x49 && bytes[tiffStart + 1] == 0x49;
        orientation = tiffValue(tiffStart, p + length, 274, little) ?? orientation;
      }
      if (sof.contains(marker) && length >= 7) {
        height = u16be(data + 1); width = u16be(data + 3);
        break;
      }
      p += length;
    }
    return result(width, height, orientation);
  }

  // PNG IHDR dimensions.
  if (bytes.length >= 24 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
    return result(u32be(16), u32be(20));
  }

  // BMP DIB header.
  if (bytes[0] == 0x42 && bytes[1] == 0x4D && bytes.length >= 26) {
    final w = s32le(18), rawH = s32le(22);
    final h = rawH == -2147483648 ? -1 : rawH.abs();
    return result(w, h);
  }

  // WebP supports VP8X, VP8 and VP8L dimension headers.
  if (bytes.length >= 30 && String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
      String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
    var p = 12;
    final limit = bytes.length < 1024 * 1024 ? bytes.length : 1024 * 1024;
    while (p + 8 <= limit) {
      final kind = String.fromCharCodes(bytes.sublist(p, p + 4));
      final size = u32le(p + 4);
      final d = p + 8;
      if (kind == 'VP8X' && d + 10 <= limit) {
        final w = 1 + bytes[d + 4] + (bytes[d + 5] << 8) + (bytes[d + 6] << 16);
        final h = 1 + bytes[d + 7] + (bytes[d + 8] << 8) + (bytes[d + 9] << 16);
        return result(w, h);
      }
      if (kind == 'VP8 ' && d + 10 <= limit && bytes[d + 3] == 0x9D && bytes[d + 4] == 0x01 && bytes[d + 5] == 0x2A) {
        return result(u16le(d + 6) & 0x3FFF, u16le(d + 8) & 0x3FFF);
      }
      if (kind == 'VP8L' && d + 5 <= limit && bytes[d] == 0x2F) {
        final w = 1 + bytes[d + 1] + ((bytes[d + 2] & 0x3F) << 8);
        final h = 1 + (bytes[d + 2] >> 6) + (bytes[d + 3] << 2) + ((bytes[d + 4] & 0x0F) << 10);
        return result(w, h);
      }
      if (size < 0 || size > limit || d + size > limit) break;
      p = d + size + (size.isOdd ? 1 : 0);
    }
  }

  // TIFF/DNG: read only the first IFD dimension tags.
  final tiff = tiffHeader(0, bytes.length);
  if (tiff != null) return tiff;

  // HEIF/HEIC/AVIF item property ispe: dimensions follow its FullBox flags.
  final isoLimit = bytes.length < 4 * 1024 * 1024 ? bytes.length : 4 * 1024 * 1024;
  for (var i = 4; i + 16 <= isoLimit; i++) {
    if (bytes[i] == 0x69 && bytes[i + 1] == 0x73 && bytes[i + 2] == 0x70 && bytes[i + 3] == 0x65) {
      final w = u32be(i + 8), h = u32be(i + 12);
      final parsed = result(w, h);
      if (parsed != null) return parsed;
    }
  }
  return null;
}

// Maker-specific EXIF fallback runs in an isolate too. A few camera JPEGs
// have unusually large metadata blocks; parsing them must not stall the UI.
Map<String, int>? _readDecodedImageDimensionsJob(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final oriented = img.bakeOrientation(decoded);
    return <String, int>{'width': oriented.width, 'height': oriented.height};
  } catch (_) {
    return null;
  }
}

Uint8List? _makeTiffPreviewJob(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final oriented = img.bakeOrientation(decoded);
    const maxSide = 2400;
    img.Image preview = oriented;
    if (math.max(oriented.width, oriented.height) > maxSide) {
      final scale = maxSide / math.max(oriented.width, oriented.height);
      preview = img.copyResize(
        oriented,
        width: math.max(1, (oriented.width * scale).round()),
        height: math.max(1, (oriented.height * scale).round()),
        interpolation: img.Interpolation.average,
      );
    }
    return Uint8List.fromList(img.encodePng(preview, level: 1));
  } catch (_) {
    return null;
  }
}

Future<Map<String, String>?> _extractXmpIptcDateFallbackJob(Uint8List metadataBytes) async {
  DateTime? parse(String raw) {
    final value = raw.replaceAll('\u0000', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    var normalizedIso = value.replaceFirstMapped(
      RegExp(r'^(\d{4}):(\d{2}):(\d{2})(?=[ T])'),
      (match) => '${match[1]}-${match[2]}-${match[3]}',
    );
    normalizedIso = normalizedIso.replaceFirstMapped(
      RegExp(r'([+-]\d{2})(\d{2})$'),
      (match) => '${match[1]}:${match[2]}',
    );
    if (normalizedIso.contains(' ') && !normalizedIso.contains('T')) {
      normalizedIso = normalizedIso.replaceFirst(' ', 'T');
    }
    final iso = DateTime.tryParse(normalizedIso);
    if (iso != null && iso.year >= 1900 && iso.year <= 2200) return iso.isUtc ? iso.toLocal() : iso;
    final dateOnly = RegExp(r'^(\d{4})[-:](\d{2})[-:](\d{2})$').firstMatch(value);
    if (dateOnly != null) {
      final year = int.parse(dateOnly.group(1)!);
      final month = int.parse(dateOnly.group(2)!);
      final day = int.parse(dateOnly.group(3)!);
      if (year >= 1900 && year <= 2200 && month >= 1 && month <= 12 && day >= 1 && day <= 31) {
        final date = DateTime(year, month, day);
        if (date.year == year && date.month == month && date.day == day) return date;
      }
    }
    final separated = RegExp(r'(\d{4})[:\-](\d{2})[:\-](\d{2})(?:[ T](\d{2}):(\d{2}):(\d{2})(?:[.,]\d+)?)?').firstMatch(value);
    final compact = separated == null ? RegExp(r'(\d{4})(\d{2})(\d{2})(?:[ T]?(\d{2})(\d{2})(\d{2}))?').firstMatch(value) : null;
    final match = separated ?? compact;
    if (match == null) return null;
    try {
      final year = int.parse(match.group(1)!);
      final month = int.parse(match.group(2)!);
      final day = int.parse(match.group(3)!);
      final hour = int.parse(match.group(4) ?? '0');
      final minute = int.parse(match.group(5) ?? '0');
      final second = int.parse(match.group(6) ?? '0');
      if (year < 1900 || year > 2200 || month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 60) return null;
      final date = DateTime(year, month, day, hour, minute, math.min(second, 59));
      if (date.year != year || date.month != month || date.day != day) return null;
      return date;
    } catch (_) { return null; }
  }
  Map<String, String> found(DateTime date, String source) => <String, String>{'iso': date.toIso8601String(), 'source': source};

  // This worker receives only a small metadata prefix. It deliberately does
  // not invoke a generic full-detail EXIF parser or touch JPEG entropy data.
  final metadataText = latin1.decode(metadataBytes, allowInvalid: true);
  const groups = <({List<String> names, String source, String priority})>[
    (names: ['DateTimeOriginal', 'DateOriginal', 'DateTaken', 'DateAcquired', 'CreateDateOriginal', 'OriginalDateTime', 'OriginalDate'], source: 'XMP 原始拍摄时间', priority: 'original'),
    (names: ['DateCreated', 'DateCreatedOriginal', 'CreationDate', 'DateTimeCreated', 'ContentCreateDate'], source: 'IPTC/XMP 内容创建时间', priority: 'created'),
    (names: ['DateTimeDigitized', 'CreateDate', 'DigitalCreationDate', 'DigitalCreationDateTime'], source: 'XMP 数字化时间', priority: 'digital'),
    (names: ['DateTime'], source: 'XMP 图像时间', priority: 'generic'),
  ];
  Map<String, String>? xmpOriginal;
  Map<String, String>? xmpCreated;
  Map<String, String>? xmpDigital;
  Map<String, String>? xmpGeneric;
  for (final group in groups) {
    for (final localName in group.names) {
      final tag = '(?:[A-Za-z_][A-Za-z0-9_.-]*:)?${RegExp.escape(localName)}';
      final attribute = RegExp("$tag\\s*=\\s*['\"]([^'\"]+)['\"]", caseSensitive: false).firstMatch(metadataText);
      final element = RegExp('<$tag(?:\\s+[^>]*)?>([^<]+)</$tag\\s*>', caseSensitive: false).firstMatch(metadataText);
      final value = attribute?.group(1) ?? element?.group(1);
      if (value == null) continue;
      final date = parse(value);
      if (date == null) continue;
      final candidate = found(date, group.source);
      switch (group.priority) {
        case 'original':
          xmpOriginal ??= candidate;
          break;
        case 'created':
          xmpCreated ??= candidate;
          break;
        case 'digital':
          xmpDigital ??= candidate;
          break;
        case 'generic':
          xmpGeneric ??= candidate;
          break;
      }
    }
  }

  String? iptcDate;
  String? iptcTime;
  String? iptcDigitalDate;
  String? iptcDigitalTime;
  void readIptcIim(Uint8List block) {
    for (var i = 0; i + 5 <= block.length; i++) {
      if (block[i] != 0x1C || block[i + 1] != 0x02) continue;
      final dataset = block[i + 2];
      var length = (block[i + 3] << 8) | block[i + 4];
      var valueStart = i + 5;
      // IPTC extended length form (high bit set, followed by 1–4 length bytes).
      if ((length & 0x8000) != 0) {
        final lengthBytes = length & 0x7FFF;
        if (lengthBytes < 1 || lengthBytes > 4 || valueStart + lengthBytes > block.length) continue;
        length = 0;
        for (var n = 0; n < lengthBytes; n++) length = (length << 8) | block[valueStart + n];
        valueStart += lengthBytes;
      }
      if (length <= 0 || length > 128 || valueStart + length > block.length) continue;
      final value = latin1.decode(block.sublist(valueStart, valueStart + length), allowInvalid: true).trim();
      if (dataset == 0x37) iptcDate = value;        // DateCreated
      if (dataset == 0x3C) iptcTime = value;        // TimeCreated
      if (dataset == 0x3E) iptcDigitalDate = value; // DigitalCreationDate
      if (dataset == 0x3F) iptcDigitalTime = value; // DigitalCreationTime
      i = valueStart + length - 1;
    }
  }

  bool isJpeg = metadataBytes.length > 4 && metadataBytes[0] == 0xFF && metadataBytes[1] == 0xD8;
  if (isJpeg) {
    // Read IPTC only from JPEG APP13 Photoshop Image Resource Blocks, not from
    // the compressed pixel stream (which can coincidentally contain 0x1C bytes).
    var offset = 2;
    while (offset + 4 <= metadataBytes.length) {
      if (metadataBytes[offset] != 0xFF) { offset++; continue; }
      while (offset < metadataBytes.length && metadataBytes[offset] == 0xFF) { offset++; }
      if (offset >= metadataBytes.length) break;
      final marker = metadataBytes[offset++];
      if (marker == 0xDA || marker == 0xD9) break;
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
      if (offset + 2 > metadataBytes.length) break;
      final segmentLength = (metadataBytes[offset] << 8) | metadataBytes[offset + 1];
      if (segmentLength < 2 || offset + segmentLength > metadataBytes.length) break;
      final payloadStart = offset + 2;
      final payloadEnd = offset + segmentLength;
      if (marker == 0xED && payloadStart + 14 <= payloadEnd &&
          latin1.decode(metadataBytes.sublist(payloadStart, payloadStart + 14)) == 'Photoshop 3.0\u0000') {
        var cursor = payloadStart + 14;
        while (cursor + 12 <= payloadEnd) {
          final signature = latin1.decode(metadataBytes.sublist(cursor, cursor + 4), allowInvalid: true);
          if (signature != '8BIM') break;
          final resourceId = (metadataBytes[cursor + 4] << 8) | metadataBytes[cursor + 5];
          final nameLength = metadataBytes[cursor + 6];
          var dataLengthOffset = cursor + 7 + nameLength;
          if ((1 + nameLength).isOdd) dataLengthOffset++;
          if (dataLengthOffset + 4 > payloadEnd) break;
          final dataLength = (metadataBytes[dataLengthOffset] << 24) |
              (metadataBytes[dataLengthOffset + 1] << 16) |
              (metadataBytes[dataLengthOffset + 2] << 8) |
              metadataBytes[dataLengthOffset + 3];
          final dataStart = dataLengthOffset + 4;
          if (dataLength < 0 || dataStart + dataLength > payloadEnd) break;
          if (resourceId == 0x0404) {
            readIptcIim(Uint8List.sublistView(metadataBytes, dataStart, dataStart + dataLength));
          }
          cursor = dataStart + dataLength + (dataLength.isOdd ? 1 : 0);
        }
      }
      offset += segmentLength;
    }
  } else {
    // TIFF and a few legacy image containers may store a naked IIM block.
    readIptcIim(metadataBytes);
  }
  if (xmpOriginal != null) return xmpOriginal;
  if (iptcDate != null) {
    final compactDate = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(iptcDate!);
    final normalizedDate = compactDate == null
        ? iptcDate!
        : '${compactDate[1]}-${compactDate[2]}-${compactDate[3]}';
    String raw = normalizedDate;
    if (iptcTime != null) {
      final timeMatch = RegExp(r'^(\d{2})(\d{2})(\d{2})([+-])(\d{2})(\d{2})$').firstMatch(iptcTime!);
      final separatedTime = RegExp(r'^(\d{2}):(\d{2}):(\d{2})([+-]\d{2}:?\d{2})?$').firstMatch(iptcTime!);
      if (timeMatch != null) {
        raw = '${normalizedDate}T${timeMatch[1]}:${timeMatch[2]}:${timeMatch[3]}${timeMatch[4]}${timeMatch[5]}:${timeMatch[6]}';
      } else if (separatedTime != null) {
        var zone = separatedTime.group(4) ?? '';
        if (zone.length == 5 && !zone.contains(':')) zone = '${zone.substring(0, 3)}:${zone.substring(3)}';
        raw = '${normalizedDate}T${separatedTime[1]}:${separatedTime[2]}:${separatedTime[3]}$zone';
      } else {
        final compactTime = RegExp(r'^(\d{2})(\d{2})(\d{2})').firstMatch(iptcTime!);
        if (compactTime != null) raw = '$normalizedDate ${compactTime[1]}:${compactTime[2]}:${compactTime[3]}';
      }
    }
    final date = parse(raw);
    if (date != null) return found(date, 'IPTC 拍摄日期');
  }
  if (xmpCreated != null) return xmpCreated;
  if (iptcDigitalDate != null) {
    final compactDate = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(iptcDigitalDate!);
    final normalizedDate = compactDate == null
        ? iptcDigitalDate!
        : '${compactDate[1]}-${compactDate[2]}-${compactDate[3]}';
    String raw = normalizedDate;
    if (iptcDigitalTime != null) {
      final timeMatch = RegExp(r'^(\d{2})(\d{2})(\d{2})([+-])(\d{2})(\d{2})$').firstMatch(iptcDigitalTime!);
      final separatedTime = RegExp(r'^(\d{2}):(\d{2}):(\d{2})([+-]\d{2}:?\d{2})?$').firstMatch(iptcDigitalTime!);
      if (timeMatch != null) {
        raw = '${normalizedDate}T${timeMatch[1]}:${timeMatch[2]}:${timeMatch[3]}${timeMatch[4]}${timeMatch[5]}:${timeMatch[6]}';
      } else if (separatedTime != null) {
        var zone = separatedTime.group(4) ?? '';
        if (zone.length == 5 && !zone.contains(':')) zone = '${zone.substring(0, 3)}:${zone.substring(3)}';
        raw = '${normalizedDate}T${separatedTime[1]}:${separatedTime[2]}:${separatedTime[3]}$zone';
      } else {
        final compactTime = RegExp(r'^(\d{2})(\d{2})(\d{2})').firstMatch(iptcDigitalTime!);
        if (compactTime != null) raw = '$normalizedDate ${compactTime[1]}:${compactTime[2]}:${compactTime[3]}';
      }
    }
    final date = parse(raw);
    if (date != null) return found(date, 'IPTC 数字创建日期');
  }
  if (xmpDigital != null) return xmpDigital;
  if (xmpGeneric != null) return xmpGeneric;
  return null;
}

const _paperWidthMm = 148.0;
const _paperHeightMm = 100.0;
const _cardWidthMm = 54.0;
const _cardHeightMm = 86.0;
const _photoWidthMm = 45.05;
const _photoHeightMm = 61.29;
const _photoLeftMm = 4.67;
const _photoTopMm = 7.95;
const _noteZoneTopMm = 74.2;
const _noteSafeTopMm = 0.92;
const _noteSafeBottomMm = 0.98;
const _cardTopMm = 7.0;
const _referenceFrameAsset = 'assets/paper/instax_reference_frame.png';
const _cardXsMm = [16.0, 78.0];
const _dpi = 600;
const MethodChannel _mediaMetadataChannel = MethodChannel('instax_studio/media_metadata');
// The app accepts the common camera formats, including TIFF and HEIC/HEIF.
// TIFF gets a PNG preview generated in an isolate while its original bytes are
// retained for export. HEIC/HEIF is decoded through the platform image backend;
// a missing OS codec fails only that file, never the rest of the batch.
const _supportedExtensions = {'jpg', 'jpeg', 'png', 'bmp', 'webp', 'tif', 'tiff', 'heic', 'heif'};

enum StudioThemeId { cream, lavender, darkroom }

enum PaperStylePreset { classic, cream, studio }

class CaptionFontSpec {
  const CaptionFontSpec({required this.id, required this.label, required this.family, required this.description});
  final String id;
  final String label;
  final String family;
  final String description;
}

// Open-licensed Simplified Chinese handwriting families. Font files are fetched
// by the build scripts and bundled into the app, so the editor/export works offline.
const List<CaptionFontSpec> _captionFonts = [
  CaptionFontSpec(id: 'qingsong_1', label: '清松手写体 1', family: 'Qingsong1', description: '圆润、轻松'),
  CaptionFontSpec(id: 'qingsong_2', label: '清松手写体 2', family: 'Qingsong2', description: '秀气、轻巧'),
  CaptionFontSpec(id: 'like_jianjian', label: '栗壳坚坚体', family: 'LikeJianJianTi', description: '轻松自然的中文手写感'),
  CaptionFontSpec(id: 'acy', label: 'Acy 手写体', family: 'Acy', description: '铅笔笔触，字形更随性'),
];

// The third Qingsong family is intentionally retained for date numerals,
// but is no longer offered for the main handwritten caption.
const List<CaptionFontSpec> _dateFonts = [
  ..._captionFonts,
  CaptionFontSpec(id: 'qingsong_3', label: '清松手写体 3', family: 'Qingsong3', description: '活泼、自然'),
];

class PaperStyleSpec {
  const PaperStyleSpec({required this.name, required this.description, required this.paper, required this.edge, required this.shadowOpacity});
  final String name;
  final String description;
  final Color paper;
  /// Independent physical paper edge tint; texture asset never contains edges.
  final Color edge;
  /// Subtle contact shadow from the old frame design, not sampled from the photo.
  final double shadowOpacity;
}

const Map<PaperStylePreset, PaperStyleSpec> _paperStyles = {
  PaperStylePreset.classic: PaperStyleSpec(
    name: 'Classic 原生经典', description: '自然白 · 原图纸纹', paper: Color(0xFFFCFBF8), edge: Color(0xFFE7E1D8), shadowOpacity: .075,
  ),
  PaperStylePreset.cream: PaperStyleSpec(
    name: 'Cream 奶油纸面', description: '微暖纸白 · 原图纸纹', paper: Color(0xFFFBF6EE), edge: Color(0xFFE9DFD0), shadowOpacity: .060,
  ),
  PaperStylePreset.studio: PaperStyleSpec(
    name: 'Studio 纯净白', description: '中性白 · 原图纸纹', paper: Color(0xFFFDFDFC), edge: Color(0xFFE6E7E8), shadowOpacity: .085,
  ),
};

BoxDecoration _instaxCardDecoration(PaperStyleSpec spec, {bool showShadow = true}) => BoxDecoration(
  color: spec.paper,
  border: Border(
    top: BorderSide(color: spec.edge.withOpacity(.98), width: 1.15),
    left: BorderSide(color: spec.edge.withOpacity(.98), width: 1.15),
    right: BorderSide(color: spec.edge.withOpacity(.60), width: .65),
    bottom: BorderSide(color: spec.edge.withOpacity(.70), width: .75),
  ),
  boxShadow: showShadow ? [BoxShadow(color: Colors.black.withOpacity(spec.shadowOpacity), blurRadius: 8, offset: const Offset(1, 3))] : const [],
);


// Recolor the 2.8.0 reference frame without changing its original silhouette,
// aperture, divider, or micro-relief. The reference image is neutral grayscale;
// this affine tone mapping shifts its paper base to the selected preset while
// preserving its local light/dark texture and the alpha-transparent photo window.
ColorFilter _paperFrameColorFilter(PaperStyleSpec spec) {
  const sourcePaperLuma = 228.0;
  const reliefContrast = 0.68;
  double offset(int channel) => channel - sourcePaperLuma * reliefContrast;
  return ColorFilter.matrix(<double>[
    reliefContrast, 0, 0, 0, offset(spec.paper.red),
    0, reliefContrast, 0, 0, offset(spec.paper.green),
    0, 0, reliefContrast, 0, offset(spec.paper.blue),
    0, 0, 0, 1, 0,
  ]);
}

class StudioPalette {
  const StudioPalette({
    required this.name,
    required this.page,
    required this.surface,
    required this.surfaceAlt,
    required this.ink,
    required this.muted,
    required this.line,
    required this.accent,
    required this.accentDeep,
    required this.accentSoft,
    required this.accentPale,
    required this.isDark,
  });
  final String name;
  final Color page;
  final Color surface;
  final Color surfaceAlt;
  final Color ink;
  final Color muted;
  final Color line;
  final Color accent;
  final Color accentDeep;
  final Color accentSoft;
  final Color accentPale;
  final bool isDark;
}

const Map<StudioThemeId, StudioPalette> _palettes = {
  StudioThemeId.cream: StudioPalette(
    name: 'Cream 奶油白', page: Color(0xFFF7F3EC), surface: Color(0xFFFFFDFA),
    surfaceAlt: Color(0xFFF0EAE1), ink: Color(0xFF403A34), muted: Color(0xFF94897E),
    line: Color(0xFFE8E0D6), accent: Color(0xFFB48D70), accentDeep: Color(0xFF886449),
    accentSoft: Color(0xFFF0E3D6), accentPale: Color(0xFFF8F1E9), isDark: false,
  ),
  StudioThemeId.lavender: StudioPalette(
    name: 'Lavender 雾紫', page: Color(0xFFF5F2FC), surface: Color(0xFFFFFEFF),
    surfaceAlt: Color(0xFFF0EDFA), ink: Color(0xFF37314F), muted: Color(0xFF8983A4),
    line: Color(0xFFE7E2F2), accent: Color(0xFF8674D8), accentDeep: Color(0xFF6452B4),
    accentSoft: Color(0xFFECE7FB), accentPale: Color(0xFFF7F5FD), isDark: false,
  ),
  StudioThemeId.darkroom: StudioPalette(
    name: 'Darkroom 暗房黑', page: Color(0xFF17191E), surface: Color(0xFF23262D),
    surfaceAlt: Color(0xFF2B3038), ink: Color(0xFFF2EEE5), muted: Color(0xFFA6A19A),
    line: Color(0xFF414650), accent: Color(0xFFE0B56F), accentDeep: Color(0xFFB98236),
    accentSoft: Color(0xFF3D3325), accentPale: Color(0xFF29251F), isDark: true,
  ),
};

final ValueNotifier<StudioThemeId> _studioTheme = ValueNotifier(StudioThemeId.cream);
StudioPalette get _palette => _palettes[_studioTheme.value]!;
Color get _ink => _palette.ink;
Color get _muted => _palette.muted;
Color get _accent => _palette.accent;
Color get _accentDeep => _palette.accentDeep;
Color get _page => _palette.page;
Color get _line => _palette.line;
Color get _surfaceColor => _palette.surface;
Color get _surfaceAlt => _palette.surfaceAlt;
Color get _accentSoft => _palette.accentSoft;
Color get _accentPale => _palette.accentPale;

String _introFrameAsset(StudioThemeId theme, int frame) =>
    'assets/intro_frames/${theme.name}/frame_${frame.toString().padLeft(2, '0')}.png';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const InstaxLayoutApp());
}

class InstaxLayoutApp extends StatefulWidget {
  const InstaxLayoutApp({super.key});
  @override
  State<InstaxLayoutApp> createState() => _InstaxLayoutAppState();
}

class _InstaxLayoutAppState extends State<InstaxLayoutApp> {
  bool _showSplash = true;

  @override
  void initState() {
    super.initState();
    _restoreTheme();
  }

  Future<void> _restoreTheme() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getInt('instax_studio_theme') ?? 0;
      _studioTheme.value = StudioThemeId.values[saved.clamp(0, StudioThemeId.values.length - 1).toInt()];
    } catch (_) {}
  }

  void _finishSplash() {
    if (mounted && _showSplash) setState(() => _showSplash = false);
  }

  ThemeData _makeTheme(StudioPalette p) {
    final brightness = p.isDark ? Brightness.dark : Brightness.light;
    final scheme = ColorScheme.fromSeed(
      seedColor: p.accent,
      brightness: brightness,
      surface: p.surface,
    ).copyWith(
      primary: p.accentDeep,
      onPrimary: p.isDark ? const Color(0xFF24212D) : Colors.white,
      secondary: p.accent,
      surface: p.surface,
      onSurface: p.ink,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: p.page,
      fontFamily: Platform.isWindows ? 'Microsoft YaHei UI' : null,
      textTheme: (p.isDark ? ThemeData.dark() : ThemeData.light()).textTheme.apply(
        bodyColor: p.ink,
        displayColor: p.ink,
      ),
      splashFactory: InkSparkle.splashFactory,
      visualDensity: VisualDensity.standard,
      appBarTheme: AppBarTheme(
        backgroundColor: p.page,
        foregroundColor: p.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(color: p.ink, fontSize: 18, fontWeight: FontWeight.w800, letterSpacing: -.35),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: p.accent,
          foregroundColor: p.isDark ? const Color(0xFF24212D) : Colors.white,
          disabledBackgroundColor: p.surfaceAlt,
          disabledForegroundColor: p.muted,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, letterSpacing: .05),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: p.accentDeep,
          side: BorderSide(color: p.line),
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
          textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: p.accentDeep,
          textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(foregroundColor: p.muted, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 8,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: p.line)),
        textStyle: TextStyle(color: p.ink, fontSize: 12, fontWeight: FontWeight.w600),
      ),
      dividerTheme: DividerThemeData(color: p.line, thickness: 1, space: 1),
      chipTheme: ChipThemeData(
        backgroundColor: p.surfaceAlt,
        selectedColor: p.accentSoft,
        secondarySelectedColor: p.accentSoft,
        disabledColor: p.surfaceAlt.withOpacity(.55),
        labelStyle: TextStyle(color: p.ink, fontSize: 11, fontWeight: FontWeight.w700),
        secondaryLabelStyle: TextStyle(color: p.accentDeep, fontSize: 11, fontWeight: FontWeight.w700),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: p.line)),
        side: BorderSide(color: p.line),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: p.accent,
        inactiveTrackColor: p.accentSoft,
        thumbColor: p.accentDeep,
        overlayColor: p.accent.withOpacity(.12),
        trackHeight: 3,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? p.accentDeep : p.surface),
        side: BorderSide(color: p.muted.withOpacity(.65)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? (p.isDark ? const Color(0xFF24212D) : Colors.white) : p.muted),
        trackColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? p.accent : p.surfaceAlt),
        trackOutlineColor: WidgetStateProperty.all(p.line),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.surfaceAlt,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        hintStyle: TextStyle(color: p.muted.withOpacity(.82), fontSize: 12),
        labelStyle: TextStyle(color: p.muted, fontSize: 11, fontWeight: FontWeight.w600),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: p.line)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: p.line)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: p.accent, width: 1.5)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<StudioThemeId>(
      valueListenable: _studioTheme,
      builder: (context, id, _) {
        final palette = _palettes[id]!;
        return MaterialApp(
          title: 'Instax Studio',
          debugShowCheckedModeBanner: false,
          // Keep the whole app's date and calendar UI in Simplified Chinese.
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: _makeTheme(palette),
          home: _showSplash
              ? _BrandSplash(palette: palette, onFinished: _finishSplash)
              : InstaxHomePage(key: const ValueKey('instax-home')),
        );
      },
    );
  }
}

class _BrandSplash extends StatefulWidget {
  const _BrandSplash({required this.palette, required this.onFinished});
  final StudioPalette palette;
  final VoidCallback onFinished;
  @override
  State<_BrandSplash> createState() => _BrandSplashState();
}

class _BrandSplashState extends State<_BrandSplash> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    )..forward();
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed) widget.onFinished();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the original camera-print sequence. Transparent frames blend into the
    // theme background and remove the hard rectangular GIF canvas.
    final themeId = StudioThemeId.values.firstWhere((id) => _palettes[id] == widget.palette, orElse: () => StudioThemeId.cream);
    final splashInk = widget.palette.ink;
    final splashMuted = widget.palette.muted;

    return Scaffold(
      backgroundColor: widget.palette.page,
      body: DecoratedBox(
        decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [widget.palette.page, widget.palette.surfaceAlt])),
        child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final availableWidth = math.max(0.0, constraints.maxWidth - 36).toDouble();
            final artWidth = math.min(420.0, math.min(availableWidth, constraints.maxHeight * .66)).toDouble();
            final artHeight = artWidth * 388 / 437;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 500),
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) {
                    final t = Curves.easeOutCubic.transform(_controller.value);
                    final artScale = .985 + (.015 * Curves.easeOutBack.transform(t));
                    final floatY = math.sin(_controller.value * math.pi) * -2.0;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Transform.translate(
                          offset: Offset(0, floatY),
                          child: Transform.scale(
                            scale: artScale,
                            child: SizedBox(
                              width: artWidth,
                              height: artHeight,
                              child: Image.asset(
                                _introFrameAsset(themeId, math.min(7, (_controller.value * 8).floor()).toInt()),
                                fit: BoxFit.contain,
                                gaplessPlayback: true,
                                filterQuality: FilterQuality.high,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Opacity(
                          opacity: (t * 1.8).clamp(0.0, 1.0),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'Instax Studio',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 31,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -.8,
                                  color: splashInk,
                                ),
                              ),
                              const SizedBox(height: 7),
                              Text(
                                'CREATE YOUR INSTANT MOMENTS',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 10,
                                  letterSpacing: 2.2,
                                  fontWeight: FontWeight.w700,
                                  color: splashMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 22),
                        SizedBox(
                          width: math.min(180.0, artWidth * .58).toDouble(),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(20),
                            child: LinearProgressIndicator(
                              value: t,
                              minHeight: 4,
                              backgroundColor: widget.palette.accentSoft,
                              color: widget.palette.accent,
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            );
          },
        ),
        ),
      ),
    );
  }
}

class _CenteredCameraLogoPainter extends CustomPainter {
  const _CenteredCameraLogoPainter(this.palette);
  final StudioPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width / 100, size.height / 100).toDouble();
    canvas.save();
    canvas.translate((size.width - 100 * scale) / 2, (size.height - 100 * scale) / 2);
    canvas.scale(scale);
    canvas.translate(0, 5.5);
    final paper = Paint()..color = const Color(0xFFFFFEFA);
    final outline = Paint()..color = palette.accentDeep.withOpacity(.60)..style = PaintingStyle.stroke..strokeWidth = 2.0;
    final body = RRect.fromRectAndRadius(const Rect.fromLTWH(13, 30, 74, 48), const Radius.circular(11));
    canvas.drawRRect(body.shift(const Offset(0, 2)), Paint()..color = palette.accentDeep.withOpacity(.12));
    canvas.drawRRect(body, paper);
    canvas.drawRRect(body, outline);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(22, 24, 20, 10), const Radius.circular(3)), paper);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(22, 24, 20, 10), const Radius.circular(3)), outline);
    canvas.drawCircle(const Offset(50, 53), 18, Paint()..color = palette.accent.withOpacity(.25));
    canvas.drawCircle(const Offset(50, 53), 15, paper);
    canvas.drawCircle(const Offset(50, 53), 12, Paint()..color = palette.accentDeep);
    canvas.drawCircle(const Offset(50, 53), 7, Paint()..color = const Color(0xFF363344));
    canvas.drawCircle(const Offset(46, 48), 2.3, Paint()..color = Colors.white.withOpacity(.78));
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(30, 73, 40, 3), const Radius.circular(2)), Paint()..color = palette.accentDeep.withOpacity(.78));
    // A small print peeks from the top slot and remains centred with the camera.
    final print = RRect.fromRectAndRadius(const Rect.fromLTWH(57, 11, 25, 31), const Radius.circular(2));
    canvas.drawRRect(print, Paint()..color = const Color(0xFFFFFEFA));
    canvas.drawRRect(print, Paint()..color = palette.accentDeep.withOpacity(.25)..style = PaintingStyle.stroke..strokeWidth = 1);
    canvas.drawRect(const Rect.fromLTWH(61, 15, 17, 14), Paint()..color = palette.accentSoft);
    canvas.drawCircle(const Offset(73, 18), 2.2, Paint()..color = const Color(0xFFFFD98A));
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CenteredCameraLogoPainter oldDelegate) => oldDelegate.palette != palette;
}

class _CaptionBandPainter extends CustomPainter {
  const _CaptionBandPainter({
    required this.caption,
    required this.date,
    required this.captionFamily,
    required this.dateFamily,
    required this.captionSizePt,
    required this.dateSizePt,
    required this.layoutMode,
  });

  final String caption;
  final String date;
  final String captionFamily;
  final String dateFamily;
  final double captionSizePt;
  final double dateSizePt;
  final String layoutMode;

  TextPainter _makePainter(
    String value,
    String family,
    double points,
    double maxWidth,
    Color color,
    double scale,
  ) {
    final painter = TextPainter(
      text: TextSpan(
        text: value,
        style: TextStyle(
          fontFamily: family,
          fontSize: points * 25.4 / 72.0 * scale,
          height: 1.0,
          color: color,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    );
    painter.layout(maxWidth: maxWidth);
    return painter;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if ((caption.isEmpty && date.isEmpty) || size.width <= 0 || size.height <= 0) return;

    // The user-marked green rectangle is the complete note strip. Date centring
    // is calculated against this whole strip, never against the photo window.
    final scale = size.width / _cardWidthMm;
    final safeLeft = _photoLeftMm * scale;
    final safeRight = (_photoLeftMm + _photoWidthMm) * scale;
    final safeTop = _noteSafeTopMm * scale;
    final safeBottom = size.height - _noteSafeBottomMm * scale;
    final safeHeight = math.max(1.0, safeBottom - safeTop).toDouble();
    final safeWidth = math.max(1.0, safeRight - safeLeft).toDouble();
    final stripCenterX = size.width / 2.0;
    const mainInk = Color(0xFF514B55);
    const dateInk = Color(0xFF77717A);

    TextPainter? captionPainter;
    TextPainter? datePainter;
    if (caption.isNotEmpty) {
      captionPainter = _makePainter(
        caption, captionFamily, captionSizePt, safeWidth, mainInk, scale,
      );
    }
    if (date.isNotEmpty) {
      // Measure in the safe width, but centre the measured glyphs in the full
      // green note strip. This is the requested optical centre of the region.
      datePainter = _makePainter(
        date, dateFamily, dateSizePt, safeWidth, dateInk, scale,
      );
    }

    double dateX(TextPainter painter) => layoutMode == 'airy'
        ? safeRight - painter.width
        : stripCenterX - painter.width / 2.0;
    double leftCaptionX(TextPainter painter) => safeLeft;
    double centredCaptionX(TextPainter painter) => stripCenterX - painter.width / 2.0;

    if (captionPainter == null && datePainter != null) {
      final dateY = layoutMode == 'stacked'
          ? safeBottom - datePainter.height
          : safeTop + (safeHeight - datePainter.height) / 2.0;
      datePainter.paint(canvas, Offset(dateX(datePainter), dateY));
      return;
    }

    if (datePainter == null && captionPainter != null) {
      final captionY = layoutMode == 'stacked'
          ? safeTop
          : safeTop + (safeHeight - captionPainter.height) / 2.0;
      final captionX = layoutMode == 'airy'
          ? centredCaptionX(captionPainter)
          : leftCaptionX(captionPainter);
      captionPainter.paint(canvas, Offset(captionX, captionY));
      return;
    }

    if (captionPainter == null || datePainter == null) return;

    if (layoutMode == 'stacked') {
      // Preset 02: physically separated upper/lower rows, with ample air.
      final captionY = safeTop;
      final dateY = safeBottom - datePainter.height;
      captionPainter.paint(canvas, Offset(leftCaptionX(captionPainter), captionY));
      datePainter.paint(canvas, Offset(dateX(datePainter), dateY));
      return;
    }

    if (layoutMode == 'airy') {
      // Preset 03: left-aligned caption and right-aligned date, with generous spacing.
      final availableGap = math.max(0.0, safeHeight - captionPainter.height - datePainter.height).toDouble();
      final gap = math.min(1.4 * scale, availableGap * .86).toDouble();
      final groupHeight = captionPainter.height + gap + datePainter.height;
      final groupTop = safeTop + math.max(0.0, (safeHeight - groupHeight) / 2.0);
      captionPainter.paint(
        canvas,
        Offset(centredCaptionX(captionPainter), groupTop),
      );
      datePainter.paint(
        canvas,
        Offset(dateX(datePainter), groupTop + captionPainter.height + gap),
      );
      return;
    }

    // Preset 01 (default): compact classic note. Caption aligns to the photo
    // window's left grid; date is centred to the entire note strip.
    const gapMm = 0.48;
    final gap = gapMm * scale;
    final groupHeight = captionPainter.height + gap + datePainter.height;
    final groupTop = safeTop + math.max(0.0, (safeHeight - groupHeight) / 2.0);
    captionPainter.paint(canvas, Offset(leftCaptionX(captionPainter), groupTop));
    datePainter.paint(
      canvas,
      Offset(dateX(datePainter), groupTop + captionPainter.height + gap),
    );
  }

  @override
  bool shouldRepaint(covariant _CaptionBandPainter oldDelegate) =>
      oldDelegate.caption != caption ||
      oldDelegate.date != date ||
      oldDelegate.captionFamily != captionFamily ||
      oldDelegate.dateFamily != dateFamily ||
      oldDelegate.captionSizePt != captionSizePt ||
      oldDelegate.dateSizePt != dateSizePt ||
      oldDelegate.layoutMode != layoutMode;
}

class _FlatCameraSplashPainter extends CustomPainter {
  const _FlatCameraSplashPainter({
    required this.progress,
    required this.palette,
    this.centerYFactor = .52,
  });
  final double progress;
  final StudioPalette palette;
  final double centerYFactor;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height * centerYFactor);
    final scale = math.min(size.width / 360, size.height / 270).toDouble();
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.scale(scale);
    final accent = Paint()..color = palette.accent.withOpacity(.20);
    final accentSolid = Paint()..color = palette.accent;
    final deep = Paint()..color = palette.accentDeep;
    final paperPaint = Paint()..color = const Color(0xFFFFFEFA);
    final ink = Paint()..color = const Color(0xFF363344);
    final white = Paint()..color = Colors.white;
    final progressT = ((progress - .10) / .66).clamp(0.0, 1.0).toDouble();
    final photoY = -30 + Curves.easeOutBack.transform(progressT) * 102;

    // Soft orbital swoosh and a few graphic sparkles.
    final orbit = Path()..addOval(Rect.fromCenter(center: Offset(0, 4), width: 275, height: 76));
    canvas.drawPath(orbit, Paint()..color = palette.accent.withOpacity(.24)..style = PaintingStyle.stroke..strokeWidth = 5);
    for (final star in [const Offset(-132, -54), const Offset(126, -43), const Offset(140, 66)]) {
      final starPaint = Paint()..color = palette.accent.withOpacity(.72);
      final path = Path()..moveTo(star.dx, star.dy - 7)..quadraticBezierTo(star.dx + 2, star.dy - 2, star.dx + 8, star.dy)..quadraticBezierTo(star.dx + 2, star.dy + 2, star.dx, star.dy + 8)..quadraticBezierTo(star.dx - 2, star.dy + 2, star.dx - 8, star.dy)..quadraticBezierTo(star.dx - 2, star.dy - 2, star.dx, star.dy - 7)..close();
      canvas.drawPath(path, starPaint);
    }

    // The instant print slides out from behind the camera.
    canvas.save();
    canvas.translate(0, photoY);
    canvas.rotate(-.055 * (1 - progressT));
    final printRect = RRect.fromRectAndRadius(const Rect.fromLTWH(-47, 0, 94, 122), const Radius.circular(4));
    canvas.drawRRect(printRect, Paint()..color = palette.ink.withOpacity(.10));
    canvas.drawRRect(printRect, paperPaint);
    final photoRect = const Rect.fromLTWH(-39, 8, 78, 80);
    canvas.drawRect(photoRect, Paint()..color = palette.accentSoft);
    canvas.drawCircle(const Offset(22, 22), 7, Paint()..color = const Color(0xFFFFD98A));
    final hills = Path()..moveTo(-39, 69)..lineTo(-39, 54)..lineTo(-15, 36)..lineTo(5, 52)..lineTo(22, 34)..lineTo(39, 49)..lineTo(39, 69)..close();
    canvas.drawPath(hills, Paint()..color = palette.accent.withOpacity(.80));
    final hill2 = Path()..moveTo(-39, 69)..lineTo(-39, 62)..lineTo(-8, 51)..lineTo(15, 64)..lineTo(39, 55)..lineTo(39, 69)..close();
    canvas.drawPath(hill2, Paint()..color = palette.accentDeep.withOpacity(.84));
    canvas.restore();

    // Camera body with intentionally flat, friendly geometry.
    final body = RRect.fromRectAndRadius(const Rect.fromLTWH(-102, -38, 204, 128), const Radius.circular(22));
    canvas.drawRRect(body.shift(const Offset(0, 5)), Paint()..color = palette.accentDeep.withOpacity(.18));
    canvas.drawRRect(body, paperPaint);
    canvas.drawRRect(body, Paint()..color = palette.accentDeep.withOpacity(.46)..style = PaintingStyle.stroke..strokeWidth = 2);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(-75, -25, 34, 24), const Radius.circular(6)), accent);
    final flashPulse = (1 - ((progressT - .24).abs() / .22)).clamp(0.0, 1.0).toDouble();
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(47, -25, 35, 24), const Radius.circular(6)), Paint()..color = Color.lerp(const Color(0xFFFFE6B2), const Color(0xFFFFFFFF), flashPulse * .72)!);
    canvas.drawCircle(const Offset(-68, 17), 10, accentSolid);
    canvas.drawCircle(const Offset(0, 19), 41, Paint()..color = palette.accent.withOpacity(.35));
    canvas.drawCircle(const Offset(0, 19), 33, white);
    canvas.drawCircle(const Offset(0, 19), 28, deep);
    canvas.drawCircle(const Offset(-8, 9), 5, Paint()..color = Colors.white.withOpacity(.72));
    canvas.drawCircle(const Offset(0, 19), 17, ink);
    // Little printed slot and motion marks.
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(-42, 72, 84, 7), const Radius.circular(4)), Paint()..color = palette.accentDeep.withOpacity(.8));
    final marks = Paint()..color = palette.accent..strokeWidth = 4..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(104, -46), const Offset(112, -58), marks);
    canvas.drawLine(const Offset(116, -39), const Offset(128, -47), marks);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _FlatCameraSplashPainter oldDelegate) => oldDelegate.progress != progress || oldDelegate.palette != palette || oldDelegate.centerYFactor != centerYFactor;
}

enum _PolaroidProcessKind { importing, exporting }

/// A lightweight, real-progress-driven instant-photo animation shared by
/// import and export. It is intentionally decorative only: it never delays
/// the underlying file work and never substitutes a fake completion state.
class _PolaroidProcessAnimation extends StatefulWidget {
  const _PolaroidProcessAnimation({
    required this.kind,
    required this.palette,
    required this.progress,
    this.height = 112,
  });

  final _PolaroidProcessKind kind;
  final StudioPalette palette;
  final double? progress;
  final double height;

  @override
  State<_PolaroidProcessAnimation> createState() => _PolaroidProcessAnimationState();
}

class _PolaroidProcessAnimationState extends State<_PolaroidProcessAnimation>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2100),
    )..repeat();
  }

  @override
  void didUpdateWidget(covariant _PolaroidProcessAnimation oldWidget) {
    super.didUpdateWidget(oldWidget);
    final complete = widget.progress != null && widget.progress! >= 1.0;
    if (complete && _controller.isAnimating) {
      _controller.stop(canceled: false);
    } else if (!complete && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: widget.height,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => CustomPaint(
          painter: _PolaroidProcessPainter(
            phase: _controller.value,
            progress: widget.progress,
            kind: widget.kind,
            palette: widget.palette,
          ),
        ),
      ),
    );
  }
}

class _PolaroidProcessPainter extends CustomPainter {
  const _PolaroidProcessPainter({
    required this.phase,
    required this.progress,
    required this.kind,
    required this.palette,
  });

  final double phase;
  final double? progress;
  final _PolaroidProcessKind kind;
  final StudioPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (kind == _PolaroidProcessKind.importing) {
      _paintImportScene(canvas, size);
    } else {
      _paintDevelopScene(canvas, size);
    }
  }

  double _scaleAndCenter(Canvas canvas, Size size, double width, double height) {
    final scale = math.min(size.width / width, size.height / height).toDouble();
    canvas.save();
    canvas.translate((size.width - width * scale) / 2, (size.height - height * scale) / 2);
    canvas.scale(scale);
    return scale;
  }

  void _paintImportScene(Canvas canvas, Size size) {
    const w = 360.0, h = 252.0;
    _scaleAndCenter(canvas, size, w, h);
    final p = (progress ?? (.28 + .16 * (math.sin(phase * math.pi * 2) + 1))).clamp(0.0, 1.0).toDouble();
    final bob = math.sin(phase * math.pi * 2) * 2.2;

    // A soft pool of darkroom light keeps the composition visually centered.
    canvas.drawCircle(const Offset(183, 126), 112, Paint()..shader = RadialGradient(colors: [palette.accent.withOpacity(.17), palette.accent.withOpacity(0)]).createShader(const Rect.fromLTWH(70, 12, 226, 226)));

    // Incoming camera sits to the left, with the photo card as the main focal point.
    final camera = RRect.fromRectAndRadius(const Rect.fromLTWH(23, 86, 118, 91), const Radius.circular(20));
    canvas.drawRRect(camera.shift(const Offset(0, 6)), Paint()..color = palette.ink.withOpacity(.12));
    canvas.drawRRect(camera, Paint()..color = palette.surface);
    canvas.drawRRect(camera, Paint()..color = palette.accentDeep.withOpacity(.40)..style = PaintingStyle.stroke..strokeWidth = 2);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(39, 73, 34, 17), const Radius.circular(7)), Paint()..color = palette.surfaceAlt);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(43, 77, 26, 9), const Radius.circular(4)), Paint()..color = palette.accentSoft);
    canvas.drawCircle(const Offset(82, 132), 29, Paint()..color = palette.accentSoft);
    canvas.drawCircle(const Offset(82, 132), 22, Paint()..color = palette.accentDeep.withOpacity(.86));
    canvas.drawCircle(const Offset(76, 125), 7, Paint()..color = Colors.white.withOpacity(.64));
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(112, 104, 16, 8), const Radius.circular(3)), Paint()..color = palette.accent);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(112, 161, 18, 4), const Radius.circular(2)), Paint()..color = palette.muted.withOpacity(.4));

    // A beam of warm light links the selected photo to its fresh instant print.
    final beam = Paint()..shader = LinearGradient(colors: [palette.accent.withOpacity(.02), palette.accent.withOpacity(.42), palette.accent.withOpacity(.02)]).createShader(const Rect.fromLTWH(133, 111, 46, 38));
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(133, 115, 47, 28), const Radius.circular(14)), beam);
    final pulseX = 137 + ((phase * 45) % 38);
    canvas.drawCircle(Offset(pulseX, 129 + bob), 3.2, Paint()..color = palette.accentDeep.withOpacity(.74));

    final cardX = 188.0 + math.sin(phase * math.pi * 2) * 1.5;
    final cardY = 31.0 + bob;
    final card = Rect.fromLTWH(cardX, cardY, 133, 188);
    final frame = RRect.fromRectAndRadius(card, const Radius.circular(5));
    canvas.drawRRect(frame.shift(const Offset(0, 6)), Paint()..color = palette.ink.withOpacity(.13));
    canvas.drawRRect(frame, Paint()..color = palette.surface);
    canvas.drawRRect(frame, Paint()..color = palette.accentDeep.withOpacity(.24)..style = PaintingStyle.stroke..strokeWidth = 1.2);
    final photo = Rect.fromLTWH(cardX + 12, cardY + 12, 109, 133);
    canvas.drawRect(photo, Paint()..color = palette.surfaceAlt);
    _drawDevelopingPhoto(canvas, photo, p, phase, palette);
    final lower = Rect.fromLTWH(cardX + 13, cardY + 151, 107, 25);
    canvas.drawRRect(RRect.fromRectAndRadius(lower, const Radius.circular(2)), Paint()..color = palette.surfaceAlt.withOpacity(.45));
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(cardX + 36, cardY + 162, 62, 2.4), const Radius.circular(2)), Paint()..color = palette.muted.withOpacity(.42 + .25 * p));
    canvas.drawCircle(Offset(cardX + 112, cardY + 9), 3.2, Paint()..color = palette.accent.withOpacity(.8));
    canvas.restore();
  }

  void _paintDevelopScene(Canvas canvas, Size size) {
    const w = 360.0, h = 252.0;
    _scaleAndCenter(canvas, size, w, h);
    final p = (progress ?? (.32 + .18 * (math.sin(phase * math.pi * 2) + 1))).clamp(0.0, 1.0).toDouble();
    final floatY = math.sin(phase * math.pi * 2) * 2.0;
    final cardX = 111.0;
    final cardY = 17.0 + floatY;
    final card = Rect.fromLTWH(cardX, cardY, 138, 207);
    final frame = RRect.fromRectAndRadius(card, const Radius.circular(5));

    // A quiet halo, not a printer: export is represented by the chemistry of a print developing.
    canvas.drawCircle(const Offset(180, 125), 116, Paint()..shader = RadialGradient(colors: [palette.accent.withOpacity(.17), palette.accent.withOpacity(0)]).createShader(const Rect.fromLTWH(64, 8, 232, 232)));
    canvas.drawRRect(frame.shift(const Offset(0, 7)), Paint()..color = palette.ink.withOpacity(.12));
    canvas.drawRRect(frame, Paint()..color = palette.surface.withOpacity(.28 + .72 * p));
    canvas.drawRRect(frame, Paint()..color = palette.accentDeep.withOpacity(.12 + .20 * p)..style = PaintingStyle.stroke..strokeWidth = 1.2);

    final photo = Rect.fromLTWH(cardX + 12, cardY + 12, 114, 145);
    canvas.drawRect(photo, Paint()..color = palette.surfaceAlt);
    _drawDevelopingPhoto(canvas, photo, p, phase, palette);

    // The white paper border gradually becomes visible around the image.
    final borderAlpha = (.22 + .78 * Curves.easeOutCubic.transform(p)).clamp(0.0, 1.0).toDouble();
    final frameStroke = Paint()..color = palette.surface.withOpacity(borderAlpha)..style = PaintingStyle.stroke..strokeWidth = 2.4;
    canvas.drawRRect(frame, frameStroke);

    // The lower writing area appears after the image has mostly developed.
    final noteProgress = ((p - .72) / .28).clamp(0.0, 1.0).toDouble();
    final noteArea = Rect.fromLTWH(cardX + 12, cardY + 163, 114, 31);
    canvas.drawRect(noteArea, Paint()..color = palette.surface.withOpacity(.25 + .75 * noteProgress));
    final lineAlpha = .12 + .48 * noteProgress;
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(cardX + 35, cardY + 178, 68, 2), const Radius.circular(2)), Paint()..color = palette.muted.withOpacity(lineAlpha));
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(cardX + 46, cardY + 185, 46, 1.5), const Radius.circular(2)), Paint()..color = palette.muted.withOpacity(lineAlpha * .72));

    // A faint silver-gel sheen moves across the surface while real work progresses.
    if (p < 1) {
      final sheenX = photo.left - 30 + (photo.width + 60) * phase;
      final sheen = Paint()..shader = LinearGradient(colors: [Colors.transparent, Colors.white.withOpacity(.32 * (1 - p)), Colors.transparent]).createShader(Rect.fromLTWH(sheenX - 20, photo.top, 40, photo.height));
      canvas.save();
      canvas.clipRRect(RRect.fromRectAndRadius(photo, const Radius.circular(1)));
      canvas.drawRect(photo, sheen);
      canvas.restore();
    }
    canvas.restore();
  }

  void _drawDevelopingPhoto(Canvas canvas, Rect rect, double progress, double phase, StudioPalette palette) {
    final p = progress.clamp(0.0, 1.0).toDouble();
    final blur = (1.0 - p) * 5.5;
    final sceneLayer = Paint()
      ..imageFilter = blur > .15 ? ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur) : null;
    canvas.saveLayer(rect, sceneLayer);
    canvas.drawRect(rect, Paint()..color = Color.lerp(const Color(0xFFE8EDF0), const Color(0xFF9CCFE3), p)!);
    // Sun and soft sky glow.
    canvas.drawCircle(Offset(rect.right - rect.width * .22, rect.top + rect.height * .22), rect.width * .10, Paint()..color = const Color(0xFFF4D9A2).withOpacity(.30 + .70 * p));
    final distant = Path()
      ..moveTo(rect.left, rect.top + rect.height * .65)
      ..lineTo(rect.left + rect.width * .27, rect.top + rect.height * .37)
      ..lineTo(rect.left + rect.width * .49, rect.top + rect.height * .62)
      ..lineTo(rect.left + rect.width * .72, rect.top + rect.height * .33)
      ..lineTo(rect.right, rect.top + rect.height * .60)
      ..lineTo(rect.right, rect.bottom)
      ..lineTo(rect.left, rect.bottom)
      ..close();
    canvas.drawPath(distant, Paint()..color = Color.lerp(const Color(0xFFD4D9D5), palette.accent.withOpacity(.72), p)!);
    final foreground = Path()
      ..moveTo(rect.left, rect.top + rect.height * .82)
      ..lineTo(rect.left + rect.width * .33, rect.top + rect.height * .61)
      ..lineTo(rect.left + rect.width * .58, rect.top + rect.height * .78)
      ..lineTo(rect.right, rect.top + rect.height * .58)
      ..lineTo(rect.right, rect.bottom)
      ..lineTo(rect.left, rect.bottom)
      ..close();
    canvas.drawPath(foreground, Paint()..color = Color.lerp(const Color(0xFFC8D0C7), palette.accentDeep.withOpacity(.86), p)!);
    // Fine details emerge only as the print clears.
    final detailAlpha = (p * p).clamp(0.0, 1.0).toDouble();
    final detailPaint = Paint()..color = Colors.white.withOpacity(.16 * detailAlpha)..strokeWidth = 1.2..strokeCap = StrokeCap.round;
    for (var i = 0; i < 5; i++) {
      final x = rect.left + rect.width * (.12 + i * .17);
      final y = rect.top + rect.height * (.74 + .08 * math.sin(i * 1.7));
      canvas.drawLine(Offset(x, y), Offset(x + 5, y - 7), detailPaint);
    }
    canvas.restore();
    final fogOpacity = (.88 * math.pow(1 - p, 1.18)).clamp(0.0, .88).toDouble();
    if (fogOpacity > .001) {
      canvas.drawRect(rect, Paint()..color = const Color(0xFFF7F6F1).withOpacity(fogOpacity));
    }
    final edgeAlpha = .08 + .20 * p;
    canvas.drawRect(rect, Paint()..color = palette.accentDeep.withOpacity(edgeAlpha)..style = PaintingStyle.stroke..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(covariant _PolaroidProcessPainter oldDelegate) =>
      oldDelegate.phase != phase ||
      oldDelegate.progress != progress ||
      oldDelegate.kind != kind ||
      oldDelegate.palette != palette;
}

class CaptureDateInfo {
  const CaptureDateInfo(this.date, this.source);
  final DateTime date;
  final String source;
}

class AndroidPhotoDateInfo {
  const AndroidPhotoDateInfo({this.captureDate, this.captureSource, this.modifiedDate});
  final DateTime? captureDate;
  final String? captureSource;
  final DateTime? modifiedDate;
}

// Camera JPEG originals can be 24–100 MP. Use Flutter's native codec to
// create a display-only downscaled PNG preview; the untouched original bytes
// remain the sole export source. Native JPEG downsampling avoids allocating a
// full-resolution Dart RGBA bitmap during import.
Future<Uint8List?> _makeCameraJpegPreview(Uint8List source, int width, int height) async {
  ui.Codec? codec;
  ui.Image? frameImage;
  try {
    final longest = width > height ? width : height;
    final target = longest > 1800 ? 1800 : longest;
    codec = await ui.instantiateImageCodec(
      source,
      targetWidth: width >= height ? target : null,
      targetHeight: height > width ? target : null,
      allowUpscaling: false,
    ).timeout(const Duration(seconds: 30));
    final frame = await codec.getNextFrame().timeout(const Duration(seconds: 30));
    frameImage = frame.image;
    final data = await frameImage.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  } catch (_) {
    return null;
  } finally {
    frameImage?.dispose();
    codec?.dispose();
  }
}

class _ImportPhotoSource {
  const _ImportPhotoSource({
    required this.name,
    required this.length,
    required this.readAsBytes,
    this.uri,
    this.path,
    this.materializePath,
    this.readFromMaterializedPath = false,
  });

  final String name;
  final Future<int?> Function() length;
  final Future<Uint8List> Function() readAsBytes;
  final Uri? uri;
  final String? path;
  final Future<String?> Function()? materializePath;
  final bool readFromMaterializedPath;
}

class PhotoAsset {
  PhotoAsset({required this.name, required this.bytes, required this.id, required this.width, required this.height, this.dateTaken, this.dateSource, this.dateIsModifiedFallback = false, this.renderBytes, this.previewBytes});
  final String name;
  /// Original imported bytes are retained for metadata and lossless source handling.
  final Uint8List bytes;
  /// A normalized decode representation is used only when the source format
  /// cannot be decoded by the app's export renderer (currently HEIC/HEIF).
  final Uint8List? renderBytes;
  /// A reduced PNG is used only for formats Flutter's image widget cannot show
  /// directly (TIFF). It is never used as the export source.
  final Uint8List? previewBytes;
  final String id;
  final int width;
  final int height;
  /// Original capture date read from embedded metadata or the Android media library.
  final DateTime? dateTaken;
  final String? dateSource;
  /// True when dateTaken is a last-modified timestamp, not a capture timestamp.
  final bool dateIsModifiedFallback;
  Uint8List get displayBytes => previewBytes ?? renderBytes ?? bytes;
  Uint8List get exportBytes => renderBytes ?? bytes;
  int get residentBytes => bytes.length + (renderBytes?.length ?? 0) + (previewBytes?.length ?? 0);
}

/// Per-photo crop transform. Offsets are stored as a fraction of the photo
/// window so the same composition works in both the preview and 600-DPI export.
class CropTransform {
  const CropTransform({this.zoom = 1.0, this.offsetX = 0, this.offsetY = 0});
  final double zoom;
  final double offsetX;
  final double offsetY;

  Map<String, double> toMap() => {
    'zoom': zoom,
    'offsetX': offsetX,
    'offsetY': offsetY,
  };

  factory CropTransform.fromMap(dynamic value) {
    if (value is! Map) return const CropTransform();
    return CropTransform(
      zoom: (value['zoom'] as num?)?.toDouble() ?? 1.0,
      offsetX: (value['offsetX'] as num?)?.toDouble() ?? 0.0,
      offsetY: (value['offsetY'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class _ImportPhotoTransferArt extends StatefulWidget {
  const _ImportPhotoTransferArt({required this.accent, required this.paper, required this.width, required this.height});
  final Color accent;
  final Color paper;
  final double width;
  final double height;
  @override
  State<_ImportPhotoTransferArt> createState() => _ImportPhotoTransferArtState();
}

class _ImportPhotoTransferArtState extends State<_ImportPhotoTransferArt> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat();
  }
  @override
  void dispose() { _controller.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, _) {
      final t = Curves.easeInOutCubic.transform((_controller.value * 1.4) % 1.0);
      return SizedBox(width: widget.width, height: widget.height, child: Stack(alignment: Alignment.center, children: [
        Container(width: widget.width * .62, height: widget.height * .82, decoration: BoxDecoration(color: widget.paper, borderRadius: BorderRadius.circular(15), border: Border.all(color: widget.accent.withOpacity(.35), width: 1.4), boxShadow: [BoxShadow(color: widget.accent.withOpacity(.12), blurRadius: 18, offset: const Offset(0, 7))])),
        Positioned(left: widget.width * .18 + t * widget.width * .12, top: widget.height * (.18 + (1-t)*.12), child: Transform.rotate(angle: -.10 + t*.08, child: Container(width: widget.width*.34, height: widget.height*.43, padding: const EdgeInsets.all(5), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(5), boxShadow: [BoxShadow(color: Colors.black.withOpacity(.12), blurRadius: 8, offset: const Offset(0, 3))]), child: Column(children: [Expanded(child: Container(decoration: BoxDecoration(borderRadius: BorderRadius.circular(2), gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [widget.accent.withOpacity(.35), widget.accent.withOpacity(.75), widget.accent.withOpacity(.25)]))),), const SizedBox(height: 4), Container(height: 3, width: 22, decoration: BoxDecoration(color: widget.accent.withOpacity(.25), borderRadius: BorderRadius.circular(4)))])))),
        Positioned(right: widget.width*.14, bottom: widget.height*.15, child: Container(width: 27, height: 27, decoration: BoxDecoration(color: widget.accent, shape: BoxShape.circle, boxShadow: [BoxShadow(color: widget.accent.withOpacity(.25), blurRadius: 12)]), child: const Icon(Icons.add_rounded, color: Colors.white, size: 18))),
        Positioned(bottom: widget.height*.04, child: Text('照片 · 相纸 · 排版', style: TextStyle(color: widget.accent, fontSize: 9, fontWeight: FontWeight.w800, letterSpacing: 1.1))),
      ]));
    },
  );
}

class _ExportCameraLoop extends StatefulWidget {
  const _ExportCameraLoop({required this.theme, this.width = 154, this.height = 138, this.completed = false});
  final StudioThemeId theme;
  final double width;
  final double height;
  final bool completed;

  @override
  State<_ExportCameraLoop> createState() => _ExportCameraLoopState();
}

class _ExportCameraLoopState extends State<_ExportCameraLoop> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1500));
    if (widget.completed) {
      _controller.forward();
    } else {
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant _ExportCameraLoop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.completed && !oldWidget.completed) {
      _controller.forward(from: 0);
    } else if (!widget.completed && oldWidget.completed) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final frame = math.min(7, (_controller.value * 8).floor()).toInt();
        // Retain the original eight-frame camera artwork. A very subtle float
        // adds life while leaving the illustration and its colors untouched.
        final floatY = math.sin(_controller.value * math.pi * 2) * 3.0;
        final scale = 1.0 + (math.sin(_controller.value * math.pi * 2) * .008);
        return SizedBox(
          width: widget.width,
          height: widget.height,
          child: Transform.translate(
            offset: Offset(0, floatY),
            child: Transform.scale(
              scale: scale,
              child: Image.asset(
                _introFrameAsset(widget.theme, frame),
                fit: BoxFit.contain,
                filterQuality: FilterQuality.high,
                gaplessPlayback: true,
              ),
            ),
          ),
        );
      },
    );
  }
}

const String _configuredGithubRepository = String.fromEnvironment('INSTAX_GITHUB_REPOSITORY', defaultValue: '');
const String _fallbackAppVersion = '2.8.22';

class _GitHubReleaseInfo {
  const _GitHubReleaseInfo({
    required this.version,
    required this.title,
    required this.body,
    required this.htmlUrl,
    this.publishedAt = '',
    this.androidApkUrl,
    this.windowsInstallerUrl,
  });

  final String version;
  final String title;
  final String body;
  final String htmlUrl;
  final String publishedAt;
  final String? androidApkUrl;
  final String? windowsInstallerUrl;

  static void _validateRepository(String repository) {
    if (!RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$').hasMatch(repository.trim())) {
      throw const FormatException('发布仓库未配置或格式不正确');
    }
  }

  static Future<dynamic> _getJson(String repository, String path, {Map<String, String>? query}) async {
    _validateRepository(repository.trim());
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(Uri.https('api.github.com', path, query))
          .timeout(const Duration(seconds: 10));
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      request.headers.set(HttpHeaders.userAgentHeader, 'InstaxStudio-Updater');
      final response = await request.close().timeout(const Duration(seconds: 12));
      final responseBody = await utf8.decoder.bind(response).join().timeout(const Duration(seconds: 12));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('更新服务器返回 ${response.statusCode}，请稍后重试');
      }
      return jsonDecode(responseBody);
    } finally {
      client.close(force: true);
    }
  }

  static _GitHubReleaseInfo _fromJson(Map<String, dynamic> json) {
    final tag = (json['tag_name'] ?? '').toString().trim();
    final version = tag.replaceFirst(RegExp(r'^[vV]'), '');
    if (version.isEmpty) throw const FormatException('发布版本号缺失');
    final assets = (json['assets'] as List? ?? const [])
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    String? assetUrl(RegExp pattern) {
      for (final asset in assets) {
        final name = (asset['name'] ?? '').toString();
        final url = (asset['browser_download_url'] ?? '').toString();
        if (pattern.hasMatch(name) && url.startsWith('https://')) return url;
      }
      return null;
    }
    return _GitHubReleaseInfo(
      version: version,
      title: (json['name'] ?? 'Instax Studio $version').toString(),
      body: (json['body'] ?? '').toString(),
      htmlUrl: (json['html_url'] ?? '').toString(),
      publishedAt: (json['published_at'] ?? '').toString(),
      androidApkUrl: assetUrl(RegExp(r'^InstaxStudio_Android_.*\.apk$', caseSensitive: false)),
      windowsInstallerUrl: assetUrl(RegExp(r'^InstaxStudio_Setup_.*\.exe$', caseSensitive: false)),
    );
  }

  static Future<_GitHubReleaseInfo> fetchLatest(String repository) async {
    final json = await _getJson(repository, '/repos/${repository.trim()}/releases/latest');
    if (json is! Map<String, dynamic>) throw const FormatException('更新信息格式不正确');
    return _fromJson(json);
  }

  static Future<List<_GitHubReleaseInfo>> fetchRecent(String repository) async {
    final json = await _getJson(repository, '/repos/${repository.trim()}/releases', query: {'per_page': '8'});
    if (json is! List) throw const FormatException('更新记录格式不正确');
    return json.whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .where((item) => item['draft'] != true && item['prerelease'] != true)
        .map(_fromJson)
        .toList(growable: false);
  }
}

bool _isRemoteVersionNewer(String remote, String local) {
  List<int> parts(String value) => RegExp(r'\d+')
      .allMatches(value)
      .map((match) => int.tryParse(match.group(0) ?? '') ?? 0)
      .take(4)
      .toList();
  final a = parts(remote), b = parts(local);
  for (var i = 0; i < math.max(a.length, b.length); i++) {
    final av = i < a.length ? a[i] : 0;
    final bv = i < b.length ? b[i] : 0;
    if (av != bv) return av > bv;
  }
  return false;
}

class _WorkflowFilmStripPainter extends CustomPainter {
  const _WorkflowFilmStripPainter({required this.palette, required this.activeStep});
  final StudioPalette palette;
  final int activeStep;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final stripHeight = math.min(38.0, size.height * .36);
    final top = (size.height - stripHeight) / 2;
    final stripRect = Rect.fromLTWH(2, top, size.width - 4, stripHeight);
    final strip = RRect.fromRectAndRadius(stripRect, const Radius.circular(7));
    final stripFill = palette.isDark ? const Color(0xFF353137) : const Color(0xFFE3D8C9);
    canvas.drawRRect(strip.shift(const Offset(0, 2)), Paint()..color = Colors.black.withOpacity(.08));
    canvas.drawRRect(strip, Paint()..color = stripFill.withOpacity(palette.isDark ? .8 : .72));
    canvas.drawRRect(strip, Paint()..color = palette.line.withOpacity(.7)..style = PaintingStyle.stroke..strokeWidth = 1);

    // The perforations and frame marks intentionally read as a strip of film,
    // rather than a generic stepper connector.
    final holePaint = Paint()..color = palette.page.withOpacity(palette.isDark ? .88 : .96);
    const holeW = 7.0, holeH = 4.2, gap = 8.0;
    for (var x = 10.0; x < size.width - 9; x += holeW + gap) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(x, top + 3, holeW, holeH), const Radius.circular(1.3)), holePaint);
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(x, top + stripHeight - holeH - 3, holeW, holeH), const Radius.circular(1.3)), holePaint);
    }
    final centerY = size.height / 2;
    final centerX = size.width * (activeStep + .5) / 4;
    canvas.drawCircle(Offset(centerX, centerY), 11, Paint()..color = palette.accent.withOpacity(.16));
    canvas.drawCircle(Offset(centerX, centerY), 4, Paint()..color = palette.accentDeep.withOpacity(.88));
  }

  @override
  bool shouldRepaint(covariant _WorkflowFilmStripPainter oldDelegate) =>
      oldDelegate.palette != palette || oldDelegate.activeStep != activeStep;
}

class _WorkflowMiniPhotoPainter extends CustomPainter {
  const _WorkflowMiniPhotoPainter({required this.step, required this.palette, required this.active});
  final int step;
  final StudioPalette palette;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final sky = Paint()..shader = const LinearGradient(
      begin: Alignment.topCenter, end: Alignment.bottomCenter,
      colors: [Color(0xFFB9D9E6), Color(0xFFF2DCCB)],
    ).createShader(rect);
    canvas.drawRect(rect, sky);
    final scale = math.min(size.width / 54, size.height / 58).toDouble();
    canvas.save();
    canvas.translate((size.width - 54 * scale) / 2, (size.height - 58 * scale) / 2);
    canvas.scale(scale);
    final ink = const Color(0xFF5C554B);
    final coral = const Color(0xFFD78C7B);
    final green = const Color(0xFF829B86);
    final white = const Color(0xFFFFFCF7);
    if (step == 0) {
      canvas.drawCircle(const Offset(39, 12), 6, Paint()..color = const Color(0xFFFFE8BB));
      final hills = Path()..moveTo(0, 39)..lineTo(14, 25)..lineTo(26, 36)..lineTo(39, 22)..lineTo(54, 35)..lineTo(54, 58)..lineTo(0, 58)..close();
      canvas.drawPath(hills, Paint()..color = green.withOpacity(.88));
      canvas.drawCircle(const Offset(11, 14), 5, Paint()..color = coral.withOpacity(.9));
      canvas.drawCircle(const Offset(17, 20), 3.8, Paint()..color = const Color(0xFFF5B5A9));
      canvas.drawCircle(const Offset(7, 22), 3.2, Paint()..color = const Color(0xFFF3C4B8));
      canvas.drawLine(const Offset(12, 25), const Offset(15, 42), Paint()..color = green..strokeWidth = 1.5);
    } else if (step == 1) {
      canvas.drawCircle(const Offset(39, 14), 6, Paint()..color = const Color(0xFFFFE8BB));
      final hill = Path()..moveTo(0, 42)..lineTo(17, 26)..lineTo(31, 39)..lineTo(43, 25)..lineTo(54, 35)..lineTo(54, 58)..lineTo(0, 58)..close();
      canvas.drawPath(hill, Paint()..color = green.withOpacity(.85));
      final crop = Paint()..color = white.withOpacity(.95)..style = PaintingStyle.stroke..strokeWidth = 1.5..strokeCap = StrokeCap.square;
      const l = 8.0, inset = 5.0;
      for (final x in [inset, 54.0 - inset]) {
        for (final y in [inset, 58.0 - inset]) {
          final sx = x == inset ? 1.0 : -1.0;
          final sy = y == inset ? 1.0 : -1.0;
          canvas.drawLine(Offset(x, y), Offset(x + l * sx, y), crop);
          canvas.drawLine(Offset(x, y), Offset(x, y + l * sy), crop);
        }
      }
    } else if (step == 2) {
      canvas.drawRect(Rect.fromLTWH(0, 0, 54, 58), Paint()..color = const Color(0xFFF8F0E5));
      final line = Paint()..color = ink.withOpacity(.48)..strokeWidth = 1.3..strokeCap = StrokeCap.round;
      for (var i = 0; i < 4; i++) {
        final y = 17.0 + i * 8;
        canvas.drawLine(Offset(9, y), Offset(i == 1 ? 38 : 44, y), line);
      }
      final pen = Paint()..color = coral..strokeWidth = 2.4..strokeCap = StrokeCap.round..style = PaintingStyle.stroke;
      final path = Path()..moveTo(35, 43)..quadraticBezierTo(40, 34, 43, 41)..quadraticBezierTo(47, 47, 49, 37);
      canvas.drawPath(path, pen);
      canvas.drawLine(const Offset(34, 48), const Offset(47, 48), Paint()..color = coral.withOpacity(.5)..strokeWidth = 1);
    } else {
      final mini = RRect.fromRectAndRadius(const Rect.fromLTWH(9, 5, 36, 48), const Radius.circular(2));
      canvas.drawRRect(mini.shift(const Offset(3, 2)), Paint()..color = ink.withOpacity(.12));
      canvas.drawRRect(mini, Paint()..color = white);
      final photo = Rect.fromLTWH(13, 9, 28, 31);
      canvas.drawRect(photo, Paint()..color = const Color(0xFFB9D9E6));
      canvas.drawCircle(const Offset(34, 15), 3.5, Paint()..color = const Color(0xFFFFE5B2));
      final hill = Path()..moveTo(13, 32)..lineTo(22, 23)..lineTo(29, 31)..lineTo(35, 25)..lineTo(41, 31)..lineTo(41, 40)..lineTo(13, 40)..close();
      canvas.drawPath(hill, Paint()..color = green);
      canvas.drawLine(const Offset(22, 46), const Offset(32, 46), Paint()..color = ink.withOpacity(.3)..strokeWidth = 1.1);
      canvas.drawCircle(const Offset(43, 9), 3, Paint()..color = coral);
    }
    if (active) {
      final glint = Paint()..color = Colors.white.withOpacity(.7)..strokeWidth = 1.1..strokeCap = StrokeCap.round;
      canvas.drawLine(const Offset(45, 3), const Offset(45, 9), glint);
      canvas.drawLine(const Offset(42, 6), const Offset(48, 6), glint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _WorkflowMiniPhotoPainter oldDelegate) =>
      oldDelegate.step != step || oldDelegate.palette != palette || oldDelegate.active != active;
}

class InstaxHomePage extends StatefulWidget {
  const InstaxHomePage({super.key});

  @override
  State<InstaxHomePage> createState() => _InstaxHomePageState();
}

class _InstaxHomePageState extends State<InstaxHomePage> with WidgetsBindingObserver {
  final PageController _stepController = PageController(viewportFraction: .965);
  final PageController _notePhotoController = PageController(viewportFraction: .78);
  final PageController _exportPreviewController = PageController();
  final ScrollController _captionControlsScrollController = ScrollController();
  final FocusNode _captionFocusNode = FocusNode();
  final FocusNode _captionFocusEditorNode = FocusNode();
  final List<PhotoAsset> _photos = [];
  final ImagePicker _imagePicker = ImagePicker();
  final Map<String, CropTransform> _cropTransforms = {};
  String? _selectedCropPhotoId;
  String? _gesturePhotoId;
  Offset _gestureStartLocalFocalPoint = Offset.zero;
  double _gestureStartZoom = 1.0;
  double _gestureStartOffsetX = 0.0;
  double _gestureStartOffsetY = 0.0;
  bool _adding = false;
  String _importStatus = '正在准备导入';
  int _importCurrent = 0;
  double _importStageProgress = 0;
  int _importTotal = 0;
  bool _exporting = false;
  bool _exportComplete = false;
  int _exportResultCount = 0;
  bool _exportResultAndroid = false;
  String _exportStatus = '正在准备相纸';
  bool _showCutMarks = true;
  bool _centerSingle = true;
  bool _cropToFill = true;
  String _format = 'PNG';
  String _prefix = 'Instax';
  int _page = 0;
  int _currentStep = 0;
  int _notePhotoIndex = 0;
  int _exportPreviewPage = 0;
  bool _isCropFocus = false;
  bool _isCaptionFocus = false;
  int _captionReturnStep = 2;
  bool _showExportHelp = false;
  PaperStylePreset _paperPreset = PaperStylePreset.classic;
  int _exportProgress = 0;
  double _exportStageProgress = 0;
  int _exportTotal = 0;
  final TextEditingController _prefixController = TextEditingController(text: 'Instax');
  final TextEditingController _captionController = TextEditingController();
  final Map<String, String> _photoCaptions = {};
  final Map<String, double> _photoCaptionSizes = {};
  final Map<String, String> _photoCaptionFonts = {};
  final Map<String, double> _photoDateCaptionSizes = {};
  final Map<String, String> _photoDateCaptionFonts = {};
  final Map<String, String> _photoDateFormats = {};
  final Map<String, String> _photoCaptionLayouts = {};
  final Map<String, bool> _photoShowDates = {};
  String _defaultCaptionFontId = 'qingsong_1';
  double _defaultCaptionSizePt = 11.5;
  String _defaultDateFontId = 'like_jianjian';
  double _defaultDateSizePt = 8.5;
  String _defaultDateFormat = 'slash';
  String _defaultCaptionLayout = 'classic';
  bool _inheritCaptionStyleToFollowing = true;
  final Map<String, DateTime> _photoDateOverrides = {};
  bool _checkingForUpdate = false;
  String _installedVersion = _fallbackAppVersion;
  String _updateStatus = '尚未检查';
  String? _updateError;
  _GitHubReleaseInfo? _availableRelease;
  Timer? _updateCheckTimer;
  bool _appIsInForeground = true;

  int get _pageCount => (_photos.length / 2).ceil();
  int get _pagePhotoCount => _photos.isEmpty ? 0 : math.min(2, _photos.length - _page * 2).toInt();
  List<PhotoAsset> get _currentPagePhotos {
    final start = _page * 2;
    if (start >= _photos.length) return const [];
    return _photos.sublist(start, math.min(start + 2, _photos.length).toInt());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshInstalledVersion();
    _captionFocusNode.addListener(_handleCaptionFocusChanged);
    _captionFocusEditorNode.addListener(_handleCaptionFocusChanged);
    _updateCheckTimer = Timer.periodic(const Duration(hours: 2), (_) {
      if (mounted && _appIsInForeground) {
        _checkForUpdates(userInitiated: false, showPrompt: true);
      }
    });
    _restorePaperPreset();
    _restoreCaptionStyleDefaults();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recoverLostGalleryData();
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (mounted) _checkForUpdates(userInitiated: false, showPrompt: true);
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appIsInForeground = state == AppLifecycleState.resumed;
    if (_appIsInForeground) {
      _checkForUpdates(userInitiated: false, showPrompt: true);
    }
  }

  Future<void> _refreshInstalledVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _installedVersion = info.version);
    } catch (_) {
      // Keep the source fallback version when package metadata is unavailable.
    }
  }

  Future<void> _checkForUpdates({bool userInitiated = false, bool showPrompt = false, bool notifyResult = true}) async {
    if (_checkingForUpdate) return;
    if (_configuredGithubRepository.isEmpty) {
      if (mounted) setState(() => _updateStatus = '发布仓库尚未配置');
      if (userInitiated && mounted) _showSnack('自动更新尚未连接发布仓库，请先配置 GitHub 仓库。');
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastCheck = prefs.getInt('instax_last_update_check_ms') ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (!userInitiated && now - lastCheck < const Duration(hours: 2).inMilliseconds) return;
      if (mounted) setState(() { _checkingForUpdate = true; _updateError = null; _updateStatus = '正在检查新版本…'; });
      final packageInfo = await PackageInfo.fromPlatform().timeout(const Duration(seconds: 8));
      final release = await _GitHubReleaseInfo.fetchLatest(_configuredGithubRepository);
      final hasUpdate = _isRemoteVersionNewer(release.version, packageInfo.version);
      await prefs.setInt('instax_last_update_check_ms', now);
      if (!mounted) return;
      setState(() {
        _installedVersion = packageInfo.version;
        _availableRelease = hasUpdate ? release : null;
        _checkingForUpdate = false;
        _updateStatus = hasUpdate ? '发现新版本 ${release.version}' : '已是最新版本';
        _updateError = null;
      });
      if (hasUpdate && showPrompt) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _showUpdateAvailableDialog(release);
        });
      } else if (userInitiated && notifyResult) {
        _showSnack(hasUpdate ? '发现新版本 ${release.version}' : '当前已经是最新版本。');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _checkingForUpdate = false;
        _updateError = error.toString();
        _updateStatus = '检查更新失败';
      });
      if (userInitiated) _showSnack('检查更新失败：$error');
    }
  }

  Future<void> _openReleaseDownload(_GitHubReleaseInfo release) async {
    final url = Platform.isAndroid ? release.androidApkUrl : release.windowsInstallerUrl;
    final target = url ?? release.htmlUrl;
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme) {
      _showSnack('没有找到适用于当前平台的安装包，请打开版本发布页。');
      return;
    }
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) _showSnack('无法打开下载地址，请检查网络连接。');
  }

  Future<void> _openPublisherPortal() async {
    if (_configuredGithubRepository.isEmpty) {
      _showSnack('发布入口尚未配置：需要先将工程上传到 GitHub，并通过构建变量设置仓库名称。');
      return;
    }
    final uri = Uri.https('github.com', '/$_configuredGithubRepository/actions/workflows/build-installers.yml');
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) _showSnack('无法打开 GitHub 发布中心。');
  }

  void _showUpdateAvailableDialog(_GitHubReleaseInfo release) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Row(children: [Icon(Icons.auto_awesome_rounded, color: _accentDeep), const SizedBox(width: 8), const Expanded(child: Text('发现新的相纸工坊版本'))]),
        content: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('Instax Studio ${release.version}', style: TextStyle(color: _accentDeep, fontWeight: FontWeight.w900, fontSize: 16)),
          const SizedBox(height: 8),
          Text(release.body.trim().isEmpty ? '新版本已经准备好，建议更新以获得最新体验。' : release.body.trim(), style: TextStyle(color: _muted, fontSize: 12, height: 1.55)),
          const SizedBox(height: 10),
          Text('更新将通过系统浏览器下载，并由系统确认安装。', style: TextStyle(color: _muted, fontSize: 10)),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('稍后')),
          FilledButton.icon(onPressed: () { Navigator.pop(dialogContext); _openReleaseDownload(release); }, icon: const Icon(Icons.download_rounded, size: 17), label: const Text('获取更新')),
        ],
      ),
    );
  }

  Widget _buildReleaseHistory(
    Future<List<_GitHubReleaseInfo>> historyFuture,
    List<(String, List<String>)> fallback,
  ) {
    return FutureBuilder<List<_GitHubReleaseInfo>>(
      future: historyFuture,
      builder: (context, snapshot) {
        final releases = snapshot.data ?? const <_GitHubReleaseInfo>[];
        if (releases.isNotEmpty) {
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final release in releases) ...[
              Padding(padding: const EdgeInsets.only(bottom: 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(width: 7, height: 7, margin: const EdgeInsets.only(top: 5), decoration: BoxDecoration(color: _accent, shape: BoxShape.circle)),
                const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Text(release.version, style: TextStyle(color: _accentDeep, fontSize: 10, fontWeight: FontWeight.w900)),
                    if (release.publishedAt.length >= 10) ...[
                      const SizedBox(width: 7),
                      Text(release.publishedAt.substring(0, 10), style: TextStyle(color: _muted.withOpacity(.75), fontSize: 9)),
                    ],
                  ]),
                  const SizedBox(height: 3),
                  for (final line in release.body.split(RegExp(r'\r?\n')).map((line) => line.trim()).where((line) => line.isNotEmpty && line != '---').take(5))
                    Padding(padding: const EdgeInsets.only(bottom: 2), child: Text(line.replaceFirst(RegExp(r'^(?:[-*•]|\d+[.)])\s*'), ''), style: TextStyle(color: _muted, fontSize: 10, height: 1.35))),
                  if (release.body.trim().isEmpty) Text('该版本暂无更新说明。', style: TextStyle(color: _muted, fontSize: 10)),
                ])),
              ])),
            ],
          ]);
        }
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Padding(padding: const EdgeInsets.symmetric(vertical: 7), child: Row(children: [
            const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8)),
            const SizedBox(width: 8),
            Text('正在读取最近版本记录…', style: TextStyle(color: _muted, fontSize: 10)),
          ]));
        }
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final item in fallback) Padding(padding: const EdgeInsets.only(bottom: 10), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(width: 7, height: 7, margin: const EdgeInsets.only(top: 5), decoration: BoxDecoration(color: _accent, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(item.$1, style: TextStyle(color: _accentDeep, fontSize: 10, fontWeight: FontWeight.w900)),
              const SizedBox(height: 3),
              for (final note in item.$2) Padding(padding: const EdgeInsets.only(bottom: 2), child: Text('· $note', style: TextStyle(color: _muted, fontSize: 10, height: 1.35))),
            ])),
          ])),
        ]);
      },
    );
  }

  Future<void> _showAppInformation() async {
    PackageInfo? info;
    try { info = await PackageInfo.fromPlatform(); } catch (_) {}
    if (!mounted) return;
    final versionText = info == null ? _installedVersion : '${info.version} (${info.buildNumber})';
    final historyFuture = _configuredGithubRepository.isEmpty
        ? Future<List<_GitHubReleaseInfo>>.value(const <_GitHubReleaseInfo>[])
        : _GitHubReleaseInfo.fetchRecent(_configuredGithubRepository).catchError((_) => <_GitHubReleaseInfo>[]);
    final changelog = <(String, List<String>)>[
      ('2.8.21', ['小记输入改为独立全屏精细编辑页，输入时保留更大的实时相纸预览与完整控制区。', '页面切换加入柔和淡入、位移和轻微缩放衔接，步骤与照片切换动画更连贯。', '原胶片式四步流程导航保持原有造型，仅进一步缩小尺寸。']),
      ('2.8.22', ['修复小记全屏编辑点击完成后返回首页的问题，确保回到小记步骤。', '导入动画改为照片进入相纸排版的语义，不再复用出片/显影动画。', '日期默认格式改为斜杠格式，日期默认字体改为栗壳坚坚体。', '日期排版预设增加左侧正文、右侧日期的非居中布局。', '导出主操作前置，说明文字改为可展开查看。']),
      ('2.8.20', ['统一全局按钮、输入框、弹出菜单、选择控件和提示组件的视觉规范。', '优化主内容卡片的留白、圆角、边界与层次，收敛顶部栏和四步导航的比例。', '保留既有流程导航风格、相纸预览、导入导出动画与照片原始画质处理。']),
      ('2.8.19', ['优化小记输入状态的实时预览：键盘弹出后明显放大相纸预览，完整显示照片与小记区域。', '桌面端输入时预览高度提升至 245px；移动端根据可用空间自适应放大至约 164–188px。', '保留原有小记编辑控件与实时同步逻辑，控件区域仍可独立滚动。']),
      ('2.8.18', ['导出过程保持同一套相纸动画，完成时以轻柔标记衔接，不再突然切换动画。', '将原来的拍立得出片动画放入导出进度区域，替代条形进度条，并保留真实页数提示。', '保留原有胶片四步导航样式，只缩小卡片与整体高度。', '导入改为相机出片动画，不再使用显影效果；导入说明统一改为添加照片与生成预览。']),
      ('2.8.17', ['应用信息里的更新记录改为读取 GitHub 最近稳定版本及发布说明。', '发布入口改为 GitHub Actions，可填写版本号和更新内容后自动构建发布。', '底部版本号跟随实际安装版本自动变化。']),
      ('2.8.16', ['导入动画按完整屏幕居中，显影主体放大。', '导出采用独立的相纸渐显过程。', '四步导航改为带照片缩略画面的胶片相纸卡。', '新增应用内版本检测和开发者发布入口。']),
      ('2.8.15', ['调整导入与导出动画尺寸和视觉位置。']),
      ('2.8.14', ['导入和导出流程加入拍立得显影仪式动画。']),
      ('2.8.13', ['补强拍摄日期元数据识别和导出状态。']),
    ];
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: _surfaceColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26), side: BorderSide(color: _line)),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 540, maxHeight: MediaQuery.of(dialogContext).size.height * .84),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(padding: const EdgeInsets.fromLTRB(20, 18, 12, 12), child: Row(children: [
              Container(width: 42, height: 42, decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(14)), child: Icon(Icons.photo_camera_back_rounded, color: _accentDeep)),
              const SizedBox(width: 11),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('关于 Instax Studio', style: TextStyle(color: _ink, fontSize: 16, fontWeight: FontWeight.w900)),
                Text('把日常照片，排成值得收藏的拍立得相纸。', style: TextStyle(color: _muted, fontSize: 10)),
              ])),
              IconButton(onPressed: () => Navigator.pop(dialogContext), icon: Icon(Icons.close_rounded, color: _muted)),
            ])),
            Divider(height: 1, color: _line),
            Expanded(child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(18, 14, 18, 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('一款面向 6 寸照片纸的通用拍立得风格排版工具。把普通照片排成约 3 寸的即时相纸效果，支持构图、小记、日期和批量高清导出。', style: TextStyle(color: _muted, fontSize: 11, height: 1.6)),
              const SizedBox(height: 13),
              Container(padding: const EdgeInsets.all(13), decoration: BoxDecoration(color: _accentPale, borderRadius: BorderRadius.circular(16), border: Border.all(color: _line)), child: Row(children: [
                Icon(Icons.verified_outlined, color: _accentDeep, size: 19), const SizedBox(width: 9),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('当前版本', style: TextStyle(color: _muted, fontSize: 9)), Text('Instax Studio $versionText', style: TextStyle(color: _ink, fontSize: 12, fontWeight: FontWeight.w900))])),
                Text('6 寸画布', style: TextStyle(color: _accentDeep, fontSize: 10, fontWeight: FontWeight.w800)),
              ])),
              const SizedBox(height: 16),
              Row(children: [Text('版本更新', style: TextStyle(color: _ink, fontSize: 13, fontWeight: FontWeight.w900)), const Spacer(), if (_checkingForUpdate) const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))]),
              const SizedBox(height: 5),
              Text(_updateStatus, style: TextStyle(color: _availableRelease != null ? _accentDeep : _muted, fontSize: 10, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text('应用启动、返回前台及使用期间会自动检查；发现新版本时会在应用内提醒。', style: TextStyle(color: _muted, fontSize: 9, height: 1.45)),
              if (_updateError != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(_updateError!, style: const TextStyle(color: Colors.redAccent, fontSize: 9))),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                OutlinedButton.icon(onPressed: _checkingForUpdate ? null : () async {
                  Navigator.pop(dialogContext);
                  await _checkForUpdates(userInitiated: true, showPrompt: false, notifyResult: false);
                  if (mounted) _showAppInformation();
                }, icon: const Icon(Icons.refresh_rounded, size: 16), label: const Text('检查更新')),
                if (_availableRelease != null) FilledButton.icon(onPressed: () => _openReleaseDownload(_availableRelease!), icon: const Icon(Icons.download_rounded, size: 16), label: Text('下载 ${_availableRelease!.version}')),
              ]),
              const SizedBox(height: 17),
              Text('更新记录', style: TextStyle(color: _ink, fontSize: 13, fontWeight: FontWeight.w900)),
              const SizedBox(height: 7),
              _buildReleaseHistory(historyFuture, changelog),
              const SizedBox(height: 5),
              OutlinedButton.icon(onPressed: () async {
                if (_configuredGithubRepository.isEmpty) { _showSnack('尚未配置版本仓库。'); return; }
                final uri = Uri.https('github.com', '/$_configuredGithubRepository/releases');
                await launchUrl(uri, mode: LaunchMode.externalApplication);
              }, icon: const Icon(Icons.history_rounded, size: 16), label: const Text('查看完整更新记录')),
              const SizedBox(height: 18),
              Container(height: 1, color: _line),
              const SizedBox(height: 13),
              Row(children: [Icon(Icons.rocket_launch_outlined, color: _accentDeep, size: 18), const SizedBox(width: 8), Text('开发者发布', style: TextStyle(color: _ink, fontSize: 12, fontWeight: FontWeight.w900))]),
              const SizedBox(height: 5),
              Text('进入发布中心后，点击 Run workflow，填写版本号和更新说明。系统会自动构建 Android APK、Windows 安装包并发布版本。仅拥有仓库写入权限的账号可以操作；应用内不保存发布密钥。', style: TextStyle(color: _muted, fontSize: 10, height: 1.5)),
              const SizedBox(height: 8),
              SizedBox(width: double.infinity, child: FilledButton.tonalIcon(onPressed: _openPublisherPortal, icon: const Icon(Icons.publish_rounded, size: 17), label: const Text('打开 GitHub 发布中心'))),
              if (_configuredGithubRepository.isEmpty) Padding(padding: const EdgeInsets.only(top: 5), child: Text('发布中心将在正式构建时连接发布仓库后启用。', style: TextStyle(color: _muted, fontSize: 9))),
            ]))),
          ]),
        ),
      ),
    );
  }

  Future<void> _recoverLostGalleryData() async {
    if (!Platform.isAndroid) return;
    try {
      final response = await _imagePicker.retrieveLostData();
      final files = response.files;
      if (response.isEmpty || files == null || files.isEmpty || !mounted) return;
      setState(() {
        _adding = true;
        _importStatus = '正在恢复系统相册选择结果…';
        _importCurrent = 0;
        _importStageProgress = 0;
        _importTotal = files.length;
      });
      final sources = files.map((file) => _ImportPhotoSource(
        name: file.name,
        length: () async => await file.length(),
        readAsBytes: () => file.readAsBytes(),
        path: file.path,
      )).toList();
      await _processImportSources(sources);
    } catch (error) {
      if (mounted) _showSnack('恢复相册选择结果失败：$error');
    } finally {
      if (mounted) setState(() {
        _adding = false;
        _importStatus = '正在准备导入';
        _importCurrent = 0;
        _importTotal = 0;
      });
    }
  }

  Future<void> _restorePaperPreset() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getInt('instax_studio_paper_preset') ?? 0;
      if (!mounted) return;
      setState(() => _paperPreset = PaperStylePreset.values[saved.clamp(0, PaperStylePreset.values.length - 1).toInt()]);
    } catch (_) {}
  }

  Future<void> _changePaperPreset(PaperStylePreset preset) async {
    setState(() => _paperPreset = preset);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('instax_studio_paper_preset', preset.index);
    } catch (_) {}
  }

  PaperStyleSpec get _activePaperStyle => _paperStyles[_paperPreset]!;

  Future<void> _changeTheme(StudioThemeId theme) async {
    _studioTheme.value = theme;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('instax_studio_theme', theme.index);
    } catch (_) {}
  }

  void _goToStep(int step) {
    if (step < 0 || step > 3) return;
    if (step > 0 && _photos.isEmpty) {
      _showSnack('请先导入照片，再继续下一步。');
      return;
    }
    if ((step == 1 || step == 2) && _selectedCropPhotoId == null && _photos.isNotEmpty) {
      _selectedCropPhotoId = _photos.first.id;
    }
    if (step == 2 && _photos.isNotEmpty) {
      final selectedIndex = _photos.indexWhere((photo) => photo.id == _selectedCropPhotoId);
      _notePhotoIndex = selectedIndex < 0 ? 0 : selectedIndex;
      _selectedCropPhotoId = _photos[_notePhotoIndex].id;
      _syncCaptionEditor();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _notePhotoController.hasClients) _notePhotoController.jumpToPage(_notePhotoIndex);
      });
    }
    if (step == 3) {
      _exportPreviewPage = _exportPreviewPage.clamp(0, math.max(0, _pageCount - 1)).toInt();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _exportPreviewController.hasClients && _pageCount > 0) {
          _exportPreviewController.jumpToPage(_exportPreviewPage);
        }
      });
    }
    if (_stepController.hasClients) {
      _stepController.animateToPage(step, duration: const Duration(milliseconds: 480), curve: Curves.easeInOutCubic);
    } else {
      setState(() => _currentStep = step);
    }
  }

  void _onStepPageChanged(int step) {
    if (step > 0 && _photos.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _stepController.hasClients) {
          _stepController.animateToPage(0, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic);
        }
      });
      _showSnack('请先导入照片，再继续下一步。');
      return;
    }
    setState(() {
      _currentStep = step;
      if (step == 1 && _selectedCropPhotoId == null && _photos.isNotEmpty) {
        _selectedCropPhotoId = _currentPagePhotos.first.id;
      }
      if (step == 2 && _photos.isNotEmpty) {
        final selectedIndex = _photos.indexWhere((photo) => photo.id == _selectedCropPhotoId);
        _notePhotoIndex = selectedIndex < 0 ? 0 : selectedIndex;
        _selectedCropPhotoId = _photos[_notePhotoIndex].id;
      }
      if (step == 3) _exportPreviewPage = _exportPreviewPage.clamp(0, math.max(0, _pageCount - 1)).toInt();
    });
    _syncCaptionEditor();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (step == 2 && _notePhotoController.hasClients) _notePhotoController.jumpToPage(_notePhotoIndex);
      if (step == 3 && _exportPreviewController.hasClients && _pageCount > 0) _exportPreviewController.jumpToPage(_exportPreviewPage);
    });
  }

  PhotoAsset? get _selectedPhoto {
    for (final photo in _photos) {
      if (photo.id == _selectedCropPhotoId) return photo;
    }
    return null;
  }

  void _setFocusedZoom(PhotoAsset photo, Size viewport, double zoom) {
    final current = _cropTransforms[photo.id] ?? const CropTransform();
    final next = _clampCropTransform(
      photo, viewport, zoom: zoom,
      offsetX: current.offsetX, offsetY: current.offsetY,
    );
    setState(() {
      _cropToFill = true;
      _cropTransforms[photo.id] = next;
    });
  }

  void _nudgeFocusedCrop(PhotoAsset photo, Size viewport, Offset delta) {
    final current = _cropTransforms[photo.id] ?? const CropTransform();
    final next = _clampCropTransform(
      photo, viewport,
      zoom: current.zoom,
      offsetX: current.offsetX + delta.dx,
      offsetY: current.offsetY + delta.dy,
    );
    setState(() => _cropTransforms[photo.id] = next);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _updateCheckTimer?.cancel();
    _stepController.dispose();
    _notePhotoController.dispose();
    _exportPreviewController.dispose();
    _captionControlsScrollController.dispose();
    _captionFocusNode.removeListener(_handleCaptionFocusChanged);
    _captionFocusEditorNode.removeListener(_handleCaptionFocusChanged);
    _captionFocusNode.dispose();
    _captionFocusEditorNode.dispose();
    _prefixController.dispose();
    _captionController.dispose();
    super.dispose();
  }

  List<Uint8List> _embeddedExifTiffBlocks(Uint8List bytes) {
    final blocks = <Uint8List>[];
    bool isTiffAt(int offset) => offset >= 0 && offset + 4 <= bytes.length &&
        ((bytes[offset] == 0x49 && bytes[offset + 1] == 0x49 && bytes[offset + 2] == 0x2A && bytes[offset + 3] == 0x00) ||
         (bytes[offset] == 0x4D && bytes[offset + 1] == 0x4D && bytes[offset + 2] == 0x00 && bytes[offset + 3] == 0x2A));

    // Standalone TIFF / DNG-family containers.
    if (isTiffAt(0)) blocks.add(bytes);

    // JPEG EXIF APP1 segment. Stop at SOS; the image scan is not metadata.
    if (bytes.length > 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
      var offset = 2;
      final metadataLimit = math.min(bytes.length, 4 * 1024 * 1024);
      while (offset + 4 < metadataLimit) {
        if (bytes[offset] != 0xFF) { offset++; continue; }
        while (offset < metadataLimit && bytes[offset] == 0xFF) { offset++; }
        if (offset >= metadataLimit) break;
        final marker = bytes[offset++];
        if (marker == 0xDA || marker == 0xD9) break;
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
        if (offset + 2 > bytes.length) break;
        final length = (bytes[offset] << 8) | bytes[offset + 1];
        if (length < 2 || offset + length > metadataLimit) break;
        final payload = offset + 2;
        final payloadEnd = offset + length;
        if (marker == 0xE1 && payload + 6 <= payloadEnd &&
            bytes[payload] == 0x45 && bytes[payload + 1] == 0x78 &&
            bytes[payload + 2] == 0x69 && bytes[payload + 3] == 0x66 &&
            bytes[payload + 4] == 0 && bytes[payload + 5] == 0) {
          final tiffStart = payload + 6;
          if (isTiffAt(tiffStart)) blocks.add(Uint8List.sublistView(bytes, tiffStart, payloadEnd));
        }
        offset += length;
      }
    }

    // PNG eXIf chunk.
    if (bytes.length > 20 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      var offset = 8;
      final metadataLimit = math.min(bytes.length, 4 * 1024 * 1024);
      while (offset + 12 <= metadataLimit) {
        final length = (bytes[offset] << 24) | (bytes[offset + 1] << 16) |
            (bytes[offset + 2] << 8) | bytes[offset + 3];
        if (length < 0 || offset + 12 + length > metadataLimit) break;
        final type = String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
        final dataStart = offset + 8;
        if (type == 'eXIf' && isTiffAt(dataStart)) {
          blocks.add(Uint8List.sublistView(bytes, dataStart, dataStart + length));
        }
        offset += 12 + length;
        if (type == 'IEND') break;
      }
    }

    // WebP EXIF chunks are RIFF chunks; some include the optional Exif\0\0 prefix.
    if (bytes.length > 16 &&
        String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
        String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
      var offset = 12;
      final limit = math.min(bytes.length, 8 * 1024 * 1024);
      while (offset + 8 <= limit) {
        final kind = String.fromCharCodes(bytes.sublist(offset, offset + 4));
        final length = bytes[offset + 4] | (bytes[offset + 5] << 8) |
            (bytes[offset + 6] << 16) | (bytes[offset + 7] << 24);
        final dataStart = offset + 8;
        if (length < 0 || dataStart + length > limit) break;
        if (kind == 'EXIF' && length >= 8) {
          var tiffStart = dataStart;
          if (bytes[tiffStart] == 0x45 && bytes[tiffStart + 1] == 0x78 &&
              bytes[tiffStart + 2] == 0x69 && bytes[tiffStart + 3] == 0x66 &&
              bytes[tiffStart + 4] == 0 && bytes[tiffStart + 5] == 0) {
            tiffStart += 6;
          }
          if (isTiffAt(tiffStart)) blocks.add(Uint8List.sublistView(bytes, tiffStart, dataStart + length));
        }
        offset = dataStart + length + (length.isOdd ? 1 : 0);
      }
    }
    return blocks;
  }

  List<String?> _readTiffExifDates(Uint8List tiff) {
    if (tiff.length < 8) return const [null, null, null];
    final little = tiff[0] == 0x49 && tiff[1] == 0x49;
    if (!little && !(tiff[0] == 0x4D && tiff[1] == 0x4D)) return const [null, null, null];
    final data = ByteData.sublistView(tiff);
    int u16(int offset) => offset < 0 || offset + 2 > tiff.length ? -1 : data.getUint16(offset, little ? Endian.little : Endian.big);
    int u32(int offset) => offset < 0 || offset + 4 > tiff.length ? -1 : data.getUint32(offset, little ? Endian.little : Endian.big);
    if (u16(2) != 42) return const [null, null, null];

    String? asciiTag(int ifdOffset, int wantedTag) {
      final count = u16(ifdOffset);
      if (count < 0 || count > 4096 || ifdOffset + 2 + count * 12 > tiff.length) return null;
      for (var index = 0; index < count; index++) {
        final entry = ifdOffset + 2 + index * 12;
        if (u16(entry) != wantedTag) continue;
        final type = u16(entry + 2);
        final byteCount = u32(entry + 4);
        if (byteCount <= 0 || byteCount > 256) return null;
        final valueOffset = byteCount <= 4 ? entry + 8 : u32(entry + 8);
        if (valueOffset < 0 || valueOffset + byteCount > tiff.length) return null;
        final end = valueOffset + byteCount;
        if (type == 2) { // TIFF ASCII date tags
          final chars = <int>[];
          for (var p = valueOffset; p < end && tiff[p] != 0; p++) { chars.add(tiff[p]); }
          return latin1.decode(chars, allowInvalid: true).trim();
        }
        if (wantedTag == 0x9C4E && (type == 1 || type == 7)) { // XPDateTime, UTF-16LE
          final chars = <int>[];
          for (var p = valueOffset; p + 1 < end; p += 2) {
            if (tiff[p] == 0 && tiff[p + 1] == 0) break;
            chars.add(tiff[p]);
          }
          return latin1.decode(chars, allowInvalid: true).trim();
        }
      }
      return null;
    }

    int? longTag(int ifdOffset, int wantedTag) {
      final count = u16(ifdOffset);
      if (count < 0 || count > 4096 || ifdOffset + 2 + count * 12 > tiff.length) return null;
      for (var index = 0; index < count; index++) {
        final entry = ifdOffset + 2 + index * 12;
        if (u16(entry) != wantedTag) continue;
        final type = u16(entry + 2);
        if (type == 4) return u32(entry + 8); // LONG, always inline for one value
        if (type == 3) return u16(entry + 8); // SHORT
      }
      return null;
    }

    final ifd0 = u32(4);
    if (ifd0 < 8 || ifd0 >= tiff.length) return const [null, null, null];
    final imageDate = asciiTag(ifd0, 0x0132); // TIFF DateTime
    final xpDate = asciiTag(ifd0, 0x9C4E); // Windows XPDateTime, common in phone exports
    final exifIfd = longTag(ifd0, 0x8769);   // ExifIFDPointer
    final gpsIfd = longTag(ifd0, 0x8825);     // GPSInfoIFDPointer
    final originalRaw = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9003);
    final digitizedRaw = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9004);
    final offsetOriginal = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9011);
    final offsetDigitized = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9012);
    final offsetImage = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9010);
    final subsecOriginal = exifIfd == null || exifIfd < 8 || exifIfd >= tiff.length ? null : asciiTag(exifIfd, 0x9291);
    String? withOffset(String? raw, String? offset, [String? subsec]) {
      if (raw == null) return null;
      final fractional = subsec == null || subsec.isEmpty ? '' : '.${subsec.replaceAll(RegExp(r'[^0-9]'), '')}';
      final time = raw.replaceFirst(' ', 'T') + fractional;
      if (offset != null && RegExp(r'^[+-]\d{2}:\d{2}$').hasMatch(offset)) return '$time$offset';
      return fractional.isNotEmpty ? time : raw;
    }
    final original = withOffset(originalRaw, offsetOriginal, subsecOriginal);
    final digitized = withOffset(digitizedRaw, offsetDigitized);
    final imageDateWithOffset = withOffset(imageDate, offsetImage);
    final gpsDate = gpsIfd == null || gpsIfd < 8 || gpsIfd >= tiff.length
        ? null
        : asciiTag(gpsIfd, 0x001D); // GPSDateStamp is UTC, often date-only.
    final gpsDateTime = gpsDate != null && RegExp(r'^\d{4}:\d{2}:\d{2}$').hasMatch(gpsDate)
        ? '${gpsDate.replaceAll(':', '-')}T00:00:00Z'
        : gpsDate;
    return [original, digitized, imageDateWithOffset, xpDate, gpsDateTime];
  }

  DateTime? _parseExifDateValue(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final value = raw.replaceAll('\u0000', '').trim();
    final isoCandidate = value.contains(' ') && RegExp(r'^\d{4}[:\-]').hasMatch(value)
        ? value.replaceFirst(' ', 'T').replaceFirstMapped(RegExp(r'^(\d{4}):(\d{2}):(\d{2})'), (m) => '${m[1]}-${m[2]}-${m[3]}')
        : value;
    final iso = DateTime.tryParse(isoCandidate);
    if (iso != null && iso.year >= 1900 && iso.year <= 2200) return iso.isUtc ? iso.toLocal() : iso;
    final match = RegExp(r'^(\d{4})[:\-](\d{2})[:\-](\d{2})[ T](\d{2}):(\d{2}):(\d{2})').firstMatch(value);
    if (match == null) return null;
    try {
      final year = int.parse(match.group(1)!);
      final month = int.parse(match.group(2)!);
      final day = int.parse(match.group(3)!);
      final hour = int.parse(match.group(4)!);
      final minute = int.parse(match.group(5)!);
      final second = int.parse(match.group(6)!);
      if (year < 1900 || year > 2200 || month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 60) return null;
      final date = DateTime(year, month, day, hour, minute, math.min(second, 59));
      if (date.year != year || date.month != month || date.day != day) return null;
      return date;
    } catch (_) { return null; }
  }

  Future<CaptureDateInfo?> _extractExifCaptureDate(Uint8List bytes) async {
    // Keep original capture time separate from weaker timestamps such as
    // digitized/file-created time. XMP/IPTC capture dates must get a chance to
    // outrank generic EXIF DateTime/XPDateTime values.
    CaptureDateInfo? exifDigitized;
    CaptureDateInfo? exifImage;
    CaptureDateInfo? exifXp;
    CaptureDateInfo? exifGps;
    for (final tiff in _embeddedExifTiffBlocks(bytes)) {
      final values = _readTiffExifDates(tiff);
      if (values.isNotEmpty) {
        final original = _parseExifDateValue(values[0]);
        if (original != null) return CaptureDateInfo(original, 'EXIF 原始拍摄时间');
      }
      if (values.length > 1) {
        final date = _parseExifDateValue(values[1]);
        if (date != null) exifDigitized ??= CaptureDateInfo(date, 'EXIF 数字化时间');
      }
      if (values.length > 2) {
        final date = _parseExifDateValue(values[2]);
        if (date != null) exifImage ??= CaptureDateInfo(date, 'EXIF 图像时间');
      }
      if (values.length > 3) {
        final date = _parseExifDateValue(values[3]);
        if (date != null) exifXp ??= CaptureDateInfo(date, 'EXIF XPDateTime');
      }
      if (values.length > 4) {
        final date = _parseExifDateValue(values[4]);
        if (date != null) exifGps ??= CaptureDateInfo(date, 'EXIF GPS 日期');
      }
    }

    // XMP/IPTC metadata is scanned on an isolate and limited to the leading
    // metadata region; it never scans/decompresses JPEG pixel data.
    final prefix = Uint8List.fromList(bytes.sublist(0, math.min(bytes.length, 8 * 1024 * 1024)));
    try {
      final hit = await compute(_extractXmpIptcDateFallbackJob, prefix);
      if (hit != null) {
        final date = DateTime.tryParse(hit['iso'] ?? '');
        if (date != null) return CaptureDateInfo(date, hit['source'] ?? 'XMP/IPTC 日期');
      }
    } catch (_) { }

    return exifDigitized ?? exifImage ?? exifXp ?? exifGps;
  }

  Future<AndroidPhotoDateInfo?> _readAndroidPhotoDateMetadata(
    Uri? uri, {String? displayName, int? sizeBytes, String? filePath}
  ) async {
    if (!Platform.isAndroid) return null;
    try {
      // The native reader checks the indexed MediaStore capture date, AndroidX
      // EXIF (including raw XMP), MediaMetadataRetriever, and finally the
      // MediaStore/DocumentsProvider file-modified timestamp. These are kept
      // separate so a modified time is never mislabeled as a capture time.
      final values = await _mediaMetadataChannel.invokeMapMethod<String, dynamic>(
        'getPhotoDateMetadata',
        <String, Object>{
          'uri': uri?.toString() ?? '',
          'displayName': displayName ?? '',
          'sizeBytes': sizeBytes ?? -1,
          'filePath': filePath ?? '',
        },
      );
      if (values == null) return null;
      DateTime? dateFrom(dynamic value) {
        final millis = value is num ? value.toInt() : int.tryParse('$value');
        if (millis == null || millis <= 0) return null;
        final date = DateTime.fromMillisecondsSinceEpoch(millis);
        return date.year >= 1900 && date.year <= 2200 ? date : null;
      }
      final capture = dateFrom(values['captureDateMillis']);
      final modified = dateFrom(values['modifiedDateMillis']);
      if (capture == null && modified == null) return null;
      return AndroidPhotoDateInfo(
        captureDate: capture,
        captureSource: values['captureDateSource']?.toString(),
        modifiedDate: modified,
      );
    } on MissingPluginException {
      // If a custom runner has no native bridge, Dart metadata parsing remains available.
    } catch (error) {
      debugPrint('Android photo date lookup failed: $error');
    }
    return null;
  }

  DateTime? _photoDateFor(PhotoAsset photo) => _photoDateOverrides[photo.id] ?? photo.dateTaken;

  // Date captions are enabled by default for every newly imported photo.
  // An explicit false in _photoShowDates still respects a user's per-photo opt-out.
  bool _isPhotoDateVisible(PhotoAsset photo) => _photoShowDates[photo.id] ?? true;

  String _formatPhotoDate(DateTime? date, [PhotoAsset? photo]) {
    if (date == null) return '';
    String two(int value) => value.toString().padLeft(2, '0');
    final format = photo == null ? _defaultDateFormat : (_photoDateFormats[photo.id] ?? _defaultDateFormat);
    switch (format) {
      case 'short':
        return '${date.year.toString().substring(2)}.${two(date.month)}.${two(date.day)}';
      case 'cn':
        return '${date.year}年${two(date.month)}月${two(date.day)}日';
      case 'slash':
        return '${date.year}/${two(date.month)}/${two(date.day)}';
      default:
        return '${date.year}.${two(date.month)}.${two(date.day)}';
    }
  }

  CaptionFontSpec _fontSpecFor(PhotoAsset photo) {
    final id = _photoCaptionFonts[photo.id] ?? _defaultCaptionFontId;
    return _captionFonts.firstWhere((font) => font.id == id, orElse: () => _captionFonts.first);
  }

  String _captionFontFamilyFor(PhotoAsset photo) => _fontSpecFor(photo).family;

  double _effectiveSourceDpi(PhotoAsset photo) {
    final targetW = _photoWidthMm * _dpi / 25.4;
    final targetH = _photoHeightMm * _dpi / 25.4;
    final sx = targetW / math.max(1, photo.width);
    final sy = targetH / math.max(1, photo.height);
    final fitScale = _cropToFill ? math.max(sx, sy) : math.min(sx, sy);
    final zoom = (_cropTransforms[photo.id]?.zoom ?? 1.0).clamp(1.0, 5.0);
    if (fitScale <= 0) return 0;
    return _dpi / (fitScale * zoom);
  }

  void _handleCaptionFocusChanged() {
    if (!mounted) return;
    setState(() {});
    if (!_captionFocusNode.hasFocus && !_captionFocusEditorNode.hasFocus) return;
    // The text field is the first editable control. Bring it back into view
    // even if the settings panel was previously scrolled down.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_captionControlsScrollController.hasClients) return;
      _captionControlsScrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _syncCaptionEditor() {
    final id = _selectedCropPhotoId;
    final value = id == null ? '' : (_photoCaptions[id] ?? '');
    if (_captionController.text != value) {
      _captionController.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
  }

  void _selectPhotoForEditing(PhotoAsset photo, {bool openFocus = false}) {
    setState(() {
      _selectedCropPhotoId = photo.id;
      if (openFocus) _isCropFocus = true;
      _syncCaptionEditor();
    });
  }

  void _onNotePhotoChanged(int index) {
    if (index < 0 || index >= _photos.length) return;
    setState(() {
      _notePhotoIndex = index;
      _selectedCropPhotoId = _photos[index].id;
      _syncCaptionEditor();
    });
  }

  void _goToNotePhoto(int index) {
    if (_photos.isEmpty) return;
    final next = index.clamp(0, _photos.length - 1).toInt();
    if (_notePhotoController.hasClients) {
      _notePhotoController.animateToPage(next, duration: const Duration(milliseconds: 420), curve: Curves.easeInOutCubic);
    } else {
      _onNotePhotoChanged(next);
    }
  }

  double _captionSizeFor(PhotoAsset photo) => _photoCaptionSizes[photo.id] ?? _defaultCaptionSizePt;
  double _dateCaptionSizeFor(PhotoAsset photo) => _photoDateCaptionSizes[photo.id] ?? _defaultDateSizePt;
  String _captionLayoutFor(PhotoAsset photo) => _photoCaptionLayouts[photo.id] ?? _defaultCaptionLayout;
  CaptionFontSpec _dateFontSpecFor(PhotoAsset photo) {
    final id = _photoDateCaptionFonts[photo.id] ?? _defaultDateFontId;
    return _dateFonts.firstWhere((font) => font.id == id, orElse: () => _dateFonts.firstWhere((font) => font.id == 'like_jianjian', orElse: () => _dateFonts.first));
  }
  String _dateFontFamilyFor(PhotoAsset photo) => _dateFontSpecFor(photo).family;

  void _freezeEarlierCaptionStyles(PhotoAsset selectedPhoto) {
    if (!_inheritCaptionStyleToFollowing) return;
    final index = _photos.indexWhere((photo) => photo.id == selectedPhoto.id);
    if (index <= 0) return;
    // Snapshot the old defaults for earlier photos before moving the defaults
    // forward, so a later edit never retroactively restyles previous prints.
    for (var i = 0; i < index; i++) {
      final photo = _photos[i];
      _photoCaptionFonts.putIfAbsent(photo.id, () => _defaultCaptionFontId);
      _photoCaptionSizes.putIfAbsent(photo.id, () => _defaultCaptionSizePt);
      _photoDateCaptionFonts.putIfAbsent(photo.id, () => _defaultDateFontId);
      _photoDateCaptionSizes.putIfAbsent(photo.id, () => _defaultDateSizePt);
      _photoDateFormats.putIfAbsent(photo.id, () => _defaultDateFormat);
      _photoCaptionLayouts.putIfAbsent(photo.id, () => _defaultCaptionLayout);
    }
  }

  Future<void> _persistCaptionStyleDefaults() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('instax_studio_caption_style_v2', jsonEncode({
        'captionFont': _defaultCaptionFontId,
        'captionSize': _defaultCaptionSizePt,
        'dateFont': _defaultDateFontId,
        'dateSize': _defaultDateSizePt,
        'dateFormat': _defaultDateFormat,
        'layout': _defaultCaptionLayout,
        'inherit': _inheritCaptionStyleToFollowing,
      }));
    } catch (_) {}
  }

  Future<void> _restoreCaptionStyleDefaults() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('instax_studio_caption_style_v2');
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _defaultCaptionFontId = (data['captionFont'] as String?) ?? _defaultCaptionFontId;
        _defaultCaptionSizePt = ((data['captionSize'] as num?)?.toDouble() ?? _defaultCaptionSizePt).clamp(9.0, 12.5).toDouble();
        _defaultDateFontId = (data['dateFont'] as String?) ?? _defaultDateFontId;
        _defaultDateSizePt = ((data['dateSize'] as num?)?.toDouble() ?? _defaultDateSizePt).clamp(7.0, 9.5).toDouble();
        _defaultDateFormat = (data['dateFormat'] as String?) ?? _defaultDateFormat;
        _defaultCaptionLayout = (data['layout'] as String?) ?? _defaultCaptionLayout;
        _inheritCaptionStyleToFollowing = (data['inherit'] as bool?) ?? true;
      });
    } catch (_) {}
  }

  void _updatePhotoDateCaptionFont(PhotoAsset photo, String id) {
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoDateCaptionFonts[photo.id] = id;
      if (_inheritCaptionStyleToFollowing) _defaultDateFontId = id;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoCaptionFont(PhotoAsset photo, String id) {
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoCaptionFonts[photo.id] = id;
      if (_inheritCaptionStyleToFollowing) _defaultCaptionFontId = id;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoCaptionSize(PhotoAsset photo, double value) {
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoCaptionSizes[photo.id] = value;
      if (_inheritCaptionStyleToFollowing) _defaultCaptionSizePt = value;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoDateCaptionSize(PhotoAsset photo, double value) {
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoDateCaptionSizes[photo.id] = value;
      if (_inheritCaptionStyleToFollowing) _defaultDateSizePt = value;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoDateFormat(PhotoAsset photo, String value) {
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoDateFormats[photo.id] = value;
      if (_inheritCaptionStyleToFollowing) _defaultDateFormat = value;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoCaptionLayout(PhotoAsset photo, String value) {
    // Use the exact photo represented by this editor panel. This avoids stale
    // selection IDs when the note filmstrip/PageView has just changed pages.
    if (!const {'classic', 'stacked', 'airy'}.contains(value)) return;
    setState(() {
      _freezeEarlierCaptionStyles(photo);
      _photoCaptionLayouts[photo.id] = value;
      if (_inheritCaptionStyleToFollowing) _defaultCaptionLayout = value;
    });
    if (_inheritCaptionStyleToFollowing) unawaited(_persistCaptionStyleDefaults());
  }

  void _toggleCaptionStyleInheritance(bool value, PhotoAsset photo) {
    setState(() {
      if (value) {
        _defaultCaptionFontId = _fontSpecFor(photo).id;
        _defaultCaptionSizePt = _captionSizeFor(photo);
        _defaultDateFontId = _dateFontSpecFor(photo).id;
        _defaultDateSizePt = _dateCaptionSizeFor(photo);
        _defaultDateFormat = _photoDateFormats[photo.id] ?? _defaultDateFormat;
        _defaultCaptionLayout = _captionLayoutFor(photo);
      }
      _inheritCaptionStyleToFollowing = value;
    });
    unawaited(_persistCaptionStyleDefaults());
  }

  void _updatePhotoCaption(PhotoAsset photo, String value) {
    if (value.trim().isEmpty) {
      _photoCaptions.remove(photo.id);
    } else {
      _photoCaptions[photo.id] = value;
    }
    setState(() {});
  }

  void _updatePhotoDateVisibility(PhotoAsset photo, bool show) {
    if (show && _photoDateFor(photo) == null) {
      _pickManualPhotoDate(photo);
      return;
    }
    setState(() => _photoShowDates[photo.id] = show);
  }

  Future<void> _pickManualPhotoDate(PhotoAsset photo) async {
    final existing = _photoDateFor(photo) ?? DateTime.now();
    final now = DateTime.now();
    var selectedYear = existing.year;
    var selectedMonth = existing.month;
    var selectedDay = existing.day;
    final picked = await showDialog<DateTime>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final daysInMonth = DateTime(selectedYear, selectedMonth + 1, 0).day;
          final firstWeekday = DateTime(selectedYear, selectedMonth, 1).weekday - 1;
          final cells = ((firstWeekday + daysInMonth + 6) ~/ 7) * 7;
          void changeMonth(int nextMonth) {
            setDialogState(() {
              selectedMonth = nextMonth;
              selectedDay = math.min(selectedDay, DateTime(selectedYear, selectedMonth + 1, 0).day).toInt();
            });
          }
          return Dialog(
            backgroundColor: _surfaceColor,
            insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 360, maxHeight: MediaQuery.sizeOf(context).height * .84),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 17, 18, 14),
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('选择拍摄日期', style: TextStyle(color: _ink, fontSize: 16, fontWeight: FontWeight.w900)),
                  const SizedBox(height: 4),
                  Text('可直接切换年份和月份', style: TextStyle(color: _muted, fontSize: 10)),
                  const SizedBox(height: 14),
                  Row(children: [
                    Expanded(child: _datePickerSelect<int>(
                      value: selectedYear,
                      label: '选择年份',
                      values: [for (var year = 1900; year <= now.year + 1; year++) year],
                      format: (value) => '$value 年',
                      onChanged: (value) => setDialogState(() {
                        selectedYear = value;
                        selectedDay = math.min(selectedDay, DateTime(selectedYear, selectedMonth + 1, 0).day).toInt();
                      }),
                    )),
                    const SizedBox(width: 12),
                    Text('月份', style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w800)),
                  ]),
                  const SizedBox(height: 7),
                  GridView.count(
                    crossAxisCount: 4,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    mainAxisSpacing: 5,
                    crossAxisSpacing: 6,
                    childAspectRatio: 2.25,
                    children: [
                      for (var month = 1; month <= 12; month++)
                        InkWell(
                          onTap: () => changeMonth(month),
                          borderRadius: BorderRadius.circular(9),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 120),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: selectedMonth == month ? _accent : _surfaceAlt,
                              borderRadius: BorderRadius.circular(9),
                              border: Border.all(color: selectedMonth == month ? _accent : _line),
                            ),
                            child: Text('$month 月', style: TextStyle(
                              color: selectedMonth == month ? (_palette.isDark ? const Color(0xFF28242E) : Colors.white) : _ink,
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                            )),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(children: [
                    for (final label in const ['一', '二', '三', '四', '五', '六', '日'])
                      Expanded(child: Center(child: Text(label, style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w800)))),
                  ]),
                  const SizedBox(height: 7),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: cells,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 7, mainAxisSpacing: 5, crossAxisSpacing: 3, childAspectRatio: 1.18),
                    itemBuilder: (context, index) {
                      final day = index - firstWeekday + 1;
                      if (day < 1 || day > daysInMonth) return const SizedBox.shrink();
                      final isSelected = day == selectedDay;
                      final isToday = day == now.day && selectedMonth == now.month && selectedYear == now.year;
                      return InkWell(
                        onTap: () => setDialogState(() => selectedDay = day),
                        borderRadius: BorderRadius.circular(11),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 120),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: isSelected ? _accent : Colors.transparent,
                            borderRadius: BorderRadius.circular(11),
                            border: !isSelected && isToday ? Border.all(color: _accent, width: 1) : null,
                          ),
                          child: Text('$day', style: TextStyle(color: isSelected ? (_palette.isDark ? const Color(0xFF28242E) : Colors.white) : _ink, fontSize: 11, fontWeight: isSelected || isToday ? FontWeight.w900 : FontWeight.w600)),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 14),
                  Row(children: [
                    TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text('取消', style: TextStyle(color: _muted, fontSize: 11))),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(dialogContext, DateTime(selectedYear, selectedMonth, selectedDay)),
                      style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: _palette.isDark ? const Color(0xFF24212D) : Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                      child: const Text('确定日期', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
                    ),
                  ]),
                  ]),
                ),
              ),
            ),
          );
        },
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _photoDateOverrides[photo.id] = DateTime(picked.year, picked.month, picked.day);
      _photoShowDates[photo.id] = true;
    });
  }

  void _applyManualDateToFollowing(PhotoAsset photo) {
    final currentIndex = _photos.indexWhere((item) => item.id == photo.id);
    final date = _photoDateOverrides[photo.id];
    if (currentIndex < 0 || date == null || currentIndex >= _photos.length - 1) return;
    final following = _photos.skip(currentIndex + 1).toList();
    setState(() {
      for (final item in following) {
        _photoDateOverrides[item.id] = date;
        _photoShowDates[item.id] = true;
      }
    });
    _showSnack('已将 ${_formatPhotoDate(date)} 沿用到后续 ${following.length} 张照片');
  }

  Widget _datePickerSelect<T>({
    required T value,
    required String label,
    required List<T> values,
    required String Function(T) format,
    required ValueChanged<T> onChanged,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 1),
      decoration: BoxDecoration(color: _surfaceAlt, borderRadius: BorderRadius.circular(12), border: Border.all(color: _line)),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: value,
          isExpanded: true,
          icon: Icon(Icons.expand_more_rounded, color: _muted, size: 18),
          style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w800),
          items: values.map((item) => DropdownMenuItem<T>(value: item, child: Text(format(item), style: TextStyle(color: _ink, fontSize: 11)))).toList(),
          onChanged: (next) { if (next != null) onChanged(next); },
        ),
      ),
    );
  }

  Future<Uint8List?> _renderCaptionOverlay(PhotoAsset photo) async {
    final caption = (_photoCaptions[photo.id] ?? '').trim();
    final date = _isPhotoDateVisible(photo) ? _formatPhotoDate(_photoDateFor(photo), photo) : '';
    if (caption.isEmpty && date.isEmpty) return null;

    int px(double mm) => math.max(1, (mm * _dpi / 25.4).round()).toInt();
    final bandWidth = px(_cardWidthMm);
    final bandHeight = px(_cardHeightMm - _noteZoneTopMm);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final painter = _CaptionBandPainter(
      caption: caption,
      date: date,
      captionFamily: _captionFontFamilyFor(photo),
      dateFamily: _dateFontFamilyFor(photo),
      captionSizePt: _captionSizeFor(photo).clamp(9.0, 12.5).toDouble(),
      dateSizePt: _dateCaptionSizeFor(photo).clamp(7.0, 9.5).toDouble(),
      layoutMode: _captionLayoutFor(photo),
    );
    painter.paint(canvas, Size(bandWidth.toDouble(), bandHeight.toDouble()));
    final picture = recorder.endRecording();
    final image = await picture.toImage(bandWidth, bandHeight);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final result = data?.buffer.asUint8List();
    image.dispose();
    picture.dispose();
    return result;
  }

  Future<PhotoAsset> _prepareImportedPhoto({
    required String name,
    required Uint8List bytes,
    required String id,
    Uri? uri,
    String? sourcePath,
    DateTime? fileModifiedDate,
  }) async {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    Uint8List? renderBytes;
    Uint8List? previewBytes;
    Map<String, int>? header;

    // Read the small header prefix in a worker. JPEG/PNG/WebP/BMP/TIFF dimensions
    // do not require decoding the whole high-resolution image.
    final prefix = Uint8List.fromList(bytes.sublist(0, math.min(bytes.length, 4 * 1024 * 1024)));
    header = await compute(_readImageHeader, prefix);
    final knownWidth = header?['width'] ?? 0;
    final knownHeight = header?['height'] ?? 0;
    if (knownWidth > 0 && knownHeight > 0 && knownWidth * knownHeight > 120 * 1000 * 1000) {
      throw const FormatException('像素尺寸超过 1.2 亿像素，已单独跳过此文件');
    }

    if (ext == 'heic' || ext == 'heif') {
      // Decode through the native platform codec. Keep the untouched original
      // bytes for metadata; PNG is the rendering/export representation only.
      renderBytes = await ImageConverter.convert(
        inputData: bytes,
        format: OutputFormat.png,
        quality: 100,
        orientation: ExifOrientationPolicy.apply,
        runInIsolate: true,
      );
      previewBytes = renderBytes;
      final normalizedPrefix = Uint8List.fromList(renderBytes.sublist(0, math.min(renderBytes.length, 64 * 1024)));
      header = await compute(_readImageHeader, normalizedPrefix) ?? header;
    } else if (ext == 'tif' || ext == 'tiff') {
      // Flutter's Image widget does not display TIFF on all platforms. Decode
      // a preview in the worker, but keep the original TIFF as the export input.
      previewBytes = await compute(_makeTiffPreviewJob, bytes);
      if (previewBytes == null) throw const FormatException('TIFF 解码失败或文件损坏');
      header ??= await compute(_readDecodedImageDimensionsJob, bytes);
    }

    if (header == null && (ext == 'jpg' || ext == 'jpeg')) {
      // A valid JPEG must expose a SOF marker in its header. Do not fall back
      // to full-resolution Dart decoding for camera JPEGs: that can allocate
      // several hundred MB just to obtain dimensions. Skip this one malformed
      // or unsupported file and keep processing the rest of the batch.
      throw const FormatException('无法安全读取 JPEG 图片头；请检查文件完整性，其他照片仍会继续导入');
    }
    header ??= await compute(_readDecodedImageDimensionsJob, bytes);
    if (header == null) throw const FormatException('无法识别图片尺寸或文件内容不完整');
    final width = header['width'] ?? 0;
    final height = header['height'] ?? 0;
    if (width <= 0 || height <= 0 || width * height > 120 * 1000 * 1000) {
      throw const FormatException('像素尺寸异常或超过 1.2 亿像素');
    }

    if ((ext == 'jpg' || ext == 'jpeg') && previewBytes == null) {
      // The native codec performs JPEG downsampling without building a huge
      // full-resolution RGBA bitmap in Dart. If this preview cannot be made,
      // leave the original as display fallback; import/export data stay intact.
      previewBytes = await _makeCameraJpegPreview(bytes, width, height);
      if (previewBytes == null) {
        throw const FormatException('系统无法为这张 JPG 生成安全预览，已单独跳过；原始文件未修改，其他照片会继续导入');
      }
    }

    // Exhaust capture-time sources before considering last-modified time:
    // 1) Android media index / native EXIF / MediaMetadataRetriever;
    // 2) embedded EXIF, XMP and IPTC in the original bytes;
    // 3) MediaStore or DocumentsProvider modified date;
    // 4) original local file mtime on desktop (never Android picker cache mtime).
    final androidDates = Platform.isAndroid
        ? await _readAndroidPhotoDateMetadata(
            uri,
            displayName: name,
            sizeBytes: bytes.length,
            filePath: sourcePath,
          )
        : null;
    // Always inspect the selected original bytes. The Dart parser orders
    // EXIF Original, XMP Original, IPTC DateCreated, then weaker embedded tags;
    // AndroidX/MediaStore remains the fallback for containers the parser misses.
    final embeddedDate = await _extractExifCaptureDate(bytes);
    final captureDate = embeddedDate?.date ?? androidDates?.captureDate;
    final candidateModifiedDate = androidDates?.modifiedDate ?? fileModifiedDate;
    final modifiedFallback = captureDate == null &&
            candidateModifiedDate != null &&
            candidateModifiedDate.year >= 1900 && candidateModifiedDate.year <= 2200
        ? candidateModifiedDate
        : null;
    final resolvedDate = captureDate ?? modifiedFallback;
    final resolvedSource = captureDate != null
        ? (embeddedDate?.source ?? androidDates?.captureSource ?? '照片拍摄元数据')
        : modifiedFallback != null
            ? '文件修改日期（非拍摄时间）'
            : null;
    return PhotoAsset(
      name: name,
      bytes: bytes,
      renderBytes: renderBytes,
      previewBytes: previewBytes,
      id: id,
      width: width,
      height: height,
      dateTaken: resolvedDate,
      dateSource: resolvedSource,
      dateIsModifiedFallback: modifiedFallback != null,
    );
  }

  Future<void> _pickPhotos() async {
    if (_adding) return;
    setState(() {
      _adding = true;
      _importStatus = (Platform.isAndroid || Platform.isIOS)
          ? '正在打开系统相册…'
          : '正在打开照片选择器…';
      _importCurrent = 0;
      _importStageProgress = 0;
      _importTotal = 0;
    });
    try {
      final sources = <_ImportPhotoSource>[];
      if (Platform.isAndroid || Platform.isIOS) {
        // Use the endorsed image_picker implementation to open the system
        // gallery/photo picker. Do not launch ACTION_PICK_IMAGES through our
        // metadata MethodChannel: some OEM Android builds do not expose that
        // exact Activity, which caused an immediate picker_failed error.
        // No maxWidth/maxHeight/imageQuality is supplied, so the selected
        // original image bytes are retained. Full metadata is requested where
        // the platform picker supports it; the app also parses original bytes.
        final selected = await _imagePicker.pickMultiImage(
          requestFullMetadata: true,
        );
        sources.addAll(selected.map((file) => _ImportPhotoSource(
          name: file.name,
          length: () => file.length(),
          readAsBytes: () => file.readAsBytes(),
          path: file.path,
        )));
      } else {
        final selected = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: _supportedExtensions.toList(),
        );
        sources.addAll(selected.map((file) => _ImportPhotoSource(
          name: file.name,
          length: () => file.length(),
          readAsBytes: () => file.readAsBytes(),
          uri: file.uri,
          path: file.path,
        )));
      }
      if (!mounted || sources.isEmpty) return;
      await _processImportSources(sources);
    } on MissingPluginException catch (error) {
      debugPrint('Instax gallery picker plugin missing: $error');
      if (mounted) _showSnack('系统相册组件未正确加载，请重新安装本版本应用');
    } on PlatformException catch (error) {
      debugPrint('Instax gallery picker failed [${error.code}]: ${error.message}');
      if (mounted) {
        final detail = (error.message ?? '').trim();
        _showSnack(detail.isEmpty
            ? '系统相册打开失败（${error.code}），请稍后重试'
            : '系统相册打开失败：$detail');
      }
    } catch (error, stackTrace) {
      debugPrint('Instax photo import entry failed: $error\n$stackTrace');
      if (mounted) _showSnack('导入失败：$error');
    } finally {
      if (mounted) setState(() {
        _adding = false;
        _importStatus = '正在准备导入';
        _importCurrent = 0;
        _importStageProgress = 0;
        _importTotal = 0;
      });
    }
  }

  // Optional file-browser path for TIFF/HEIC/HEIF and images stored outside
  // the normal photo library. The normal Add Photo action remains the gallery.
  Future<void> _pickOtherFiles() async {
    if (_adding) return;
    setState(() {
      _adding = true;
      _importStatus = '正在打开文件选择器…';
      _importCurrent = 0;
      _importStageProgress = 0;
      _importTotal = 0;
    });
    try {
      final selected = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: _supportedExtensions.toList(),
      );
      if (!mounted || selected.isEmpty) return;
      final sources = selected.map((file) => _ImportPhotoSource(
        name: file.name,
        length: () => file.length(),
        readAsBytes: () => file.readAsBytes(),
        uri: file.uri,
        path: file.path,
      )).toList();
      await _processImportSources(sources);
    } catch (error) {
      if (mounted) _showSnack('文件导入失败：$error');
    } finally {
      if (mounted) setState(() {
        _adding = false;
        _importStatus = '正在准备导入';
        _importCurrent = 0;
        _importStageProgress = 0;
        _importTotal = 0;
      });
    }
  }

  Future<void> _processImportSources(List<_ImportPhotoSource> picked) async {
    if (picked.isEmpty || !mounted) return;
    if (mounted) setState(() { _importTotal = picked.length; _importCurrent = 0; _importStageProgress = 0; });
    final next = <PhotoAsset>[];
    final skipped = <String>[];
    var acceptedBytes = _photos.fold<int>(0, (sum, p) => sum + p.residentBytes);
    final maxOneFileBytes = Platform.isAndroid ? 100 * 1024 * 1024 : 150 * 1024 * 1024;
    final maxTotalBytes = Platform.isAndroid ? 260 * 1024 * 1024 : 420 * 1024 * 1024;
    for (var index = 0; index < picked.length; index++) {
      final file = picked[index];
      if (!mounted) return;
      final ext = file.name.contains('.') ? file.name.split('.').last.toLowerCase() : '';
      if (!_supportedExtensions.contains(ext)) {
        skipped.add('${file.name}（暂不支持的扩展名；支持 JPG/PNG/WebP/BMP/TIFF/HEIC/HEIF）');
        setState(() { _importCurrent = index + 1; _importStageProgress = 0; _importStatus = '已跳过不兼容格式：${file.name}'; });
        continue;
      }
      setState(() {
        _importCurrent = index;
        _importStageProgress = .06;
        _importStatus = '正在挑选第 ${index + 1} 张相纸';
      });
      // Yield a frame before each potentially large asynchronous file read.
      await Future<void>.delayed(Duration.zero);
      String? localPath;
      try {
        final reportedLength = await file.length();
        if (mounted) setState(() { _importStageProgress = .18; _importStatus = '正在读取照片原图…'; });
        if (reportedLength != null && reportedLength > maxOneFileBytes) {
          skipped.add('${file.name}（单张超过 ${(maxOneFileBytes / (1024 * 1024)).round()} MB）');
          continue;
        }
        localPath = file.path ?? await file.materializePath?.call();
        DateTime? sourceModifiedDate;
        if (!Platform.isAndroid && !Platform.isIOS && localPath != null) {
          try { sourceModifiedDate = (await File(localPath).stat()).modified; } catch (_) { }
        }
        final bytes = file.readFromMaterializedPath && localPath != null
            ? await File(localPath).readAsBytes()
            : await file.readAsBytes();
        if (mounted) setState(() { _importStageProgress = .38; _importStatus = '正在整理照片信息…'; });
        if (bytes.length > maxOneFileBytes) {
          skipped.add('${file.name}（单张超过 ${(maxOneFileBytes / (1024 * 1024)).round()} MB）');
          continue;
        }
        if (bytes.isEmpty) {
          skipped.add('${file.name}（文件为空）');
          continue;
        }
        if (acceptedBytes + bytes.length > maxTotalBytes) {
          skipped.add('${file.name}（本次导入内存预算已满，请分批导入）');
          continue;
        }
        if (mounted) setState(() { _importStageProgress = .52; _importStatus = '正在生成浏览预览并读取日期…'; });
        final asset = await _prepareImportedPhoto(
          name: file.name,
          bytes: bytes,
          id: '${DateTime.now().microsecondsSinceEpoch}_${index}_${file.name}',
          uri: file.uri,
          sourcePath: localPath,
          fileModifiedDate: sourceModifiedDate,
        );
        if (acceptedBytes + asset.residentBytes > maxTotalBytes) {
          skipped.add('${file.name}（本次导入内存预算已满，请分批导入）');
          continue;
        }
        if (mounted) setState(() { _importStageProgress = .92; _importStatus = '正在整理照片…'; });
        _photoShowDates.putIfAbsent(asset.id, () => true);
        next.add(asset);
        acceptedBytes += asset.residentBytes;
        if (mounted) setState(() { _importCurrent = index + 1; _importStageProgress = 0; _importStatus = '已添加 ${index + 1} / ${picked.length} 张'; });
      } catch (error) {
        final reason = error.toString().replaceFirst(RegExp(r'^\w+(Exception|Error):\s*'), '');
        skipped.add('${file.name}（${reason.length > 86 ? reason.substring(0, 86) : reason}）');
        if (mounted) setState(() { _importCurrent = index + 1; _importStageProgress = 0; _importStatus = '已略过这一张，继续下一张…'; });
      } finally {
        // Only delete the private copy created by our native Photo Picker bridge;
        // never remove an original file selected from the filesystem.
        if (file.materializePath != null && localPath != null) {
          try { await File(localPath).delete(); } catch (_) { }
        }
      }
    }
    if (!mounted) return;
    if (next.isEmpty) {
      final skippedSummary = skipped.take(2).join('；');
      _showSnack(skipped.isEmpty
          ? '没有找到可读取的照片。支持 JPG、PNG、WebP、BMP、TIFF；HEIC/HEIF 取决于设备解码组件。'
          : '没有照片导入成功：$skippedSummary');
    } else {
      setState(() {
        _photos.addAll(next);
        _page = (_photos.length > 2) ? _page.clamp(0, _pageCount - 1).toInt() : 0;
        _selectedCropPhotoId ??= next.first.id;
      });
      _syncCaptionEditor();
      _refreshPreview();
      final captureCount = next.where((p) => p.dateTaken != null && !p.dateIsModifiedFallback).length;
      final modifiedCount = next.where((p) => p.dateIsModifiedFallback).length;
      final missingDateCount = next.length - captureCount - modifiedCount;
      final skippedText = skipped.isEmpty ? '' : ' · 跳过 ${skipped.length} 张';
      _showSnack('已导入 ${next.length} 张 · 拍摄时间 $captureCount · 修改日期 $modifiedCount · 未识别 $missingDateCount$skippedText');
    }
  }

  Future<void> _pickFolder() async {
    if (_adding) return;
    setState(() { _adding = true; _importStatus = '正在选择文件夹…'; _importCurrent = 0; _importStageProgress = 0; _importTotal = 0; });
    try {
      final directoryUri = await FilePicker.pickDirectory();
      if (directoryUri == null) return;
      final path = directoryUri.toFilePath();
      final root = Directory(path);
      final found = <File>[];
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          final ext = entity.path.split('.').last.toLowerCase();
          if (_supportedExtensions.contains(ext)) found.add(entity);
        }
      }
      found.sort((a, b) => _naturalCompare(a.path, b.path));
      if (mounted) setState(() { _importStatus = '找到 ${found.length} 张照片，准备添加…'; _importCurrent = 0; _importStageProgress = 0; _importTotal = found.length; });
      final next = <PhotoAsset>[];
      var acceptedBytes = _photos.fold<int>(0, (sum, p) => sum + p.residentBytes);
      final maxOneFileBytes = Platform.isAndroid ? 100 * 1024 * 1024 : 150 * 1024 * 1024;
      final maxTotalBytes = Platform.isAndroid ? 260 * 1024 * 1024 : 420 * 1024 * 1024;
      final skipped = <String>[];
      _importTotal = found.length;
      for (var index = 0; index < found.length; index++) {
        final file = found[index];
        if (!mounted) return;
        setState(() { _importCurrent = index; _importStageProgress = .12; _importStatus = '正在添加第 ${index + 1} 张…'; });
        await Future<void>.delayed(Duration.zero);
        try {
          if (await file.length() > maxOneFileBytes) { skipped.add('${file.path}（单张超过 ${(maxOneFileBytes / (1024 * 1024)).round()} MB）'); continue; }
          final bytes = await file.readAsBytes();
          if (mounted) setState(() { _importStageProgress = .38; _importStatus = '正在整理照片信息…'; });
          if (bytes.length > maxOneFileBytes || bytes.isEmpty || acceptedBytes + bytes.length > maxTotalBytes) { skipped.add('${file.path}（空文件或本次内存预算已满）'); continue; }
          final displayName = file.uri.pathSegments.isEmpty ? file.path : file.uri.pathSegments.last;
          final lastModified = file.lastModifiedSync();
          if (mounted) setState(() { _importStageProgress = .55; _importStatus = '正在读取日期并生成预览…'; });
          final asset = await _prepareImportedPhoto(
            name: displayName,
            bytes: bytes,
            id: '${file.path}_${lastModified.millisecondsSinceEpoch}',
            uri: file.uri,
            sourcePath: file.path,
            fileModifiedDate: lastModified,
          );
          if (acceptedBytes + asset.residentBytes > maxTotalBytes) {
            skipped.add('${file.path}（本次导入内存预算已满，请分批导入）');
            continue;
          }
          _photoShowDates.putIfAbsent(asset.id, () => true);
          next.add(asset);
          acceptedBytes += asset.residentBytes;
          if (mounted) setState(() { _importCurrent = index + 1; _importStageProgress = 0; _importStatus = '已添加 ${index + 1} / ${found.length} 张'; });
        } catch (error) {
          final reason = error.toString().replaceFirst(RegExp(r'^\w+(Exception|Error):\s*'), '');
          skipped.add('${file.path}（${reason.length > 86 ? reason.substring(0, 86) : reason}）');
          if (mounted) setState(() { _importCurrent = index + 1; _importStageProgress = 0; _importStatus = '已略过这一张，继续下一张…'; });
        }
      }
      if (!mounted) return;
      setState(() {
        _photos.addAll(next);
        _page = 0;
        _selectedCropPhotoId ??= next.isEmpty ? null : next.first.id;
      });
      _syncCaptionEditor();
      _refreshPreview();
      final captureCount = next.where((p) => p.dateTaken != null && !p.dateIsModifiedFallback).length;
      final modifiedCount = next.where((p) => p.dateIsModifiedFallback).length;
      final missingDateCount = next.length - captureCount - modifiedCount;
      final folderSkippedText = skipped.isEmpty ? '' : ' · 跳过 ${skipped.length} 张';
      _showSnack('导入 ${next.length} 张 · 拍摄时间 $captureCount · 修改日期 $modifiedCount · 未识别 $missingDateCount$folderSkippedText');
    } catch (error) {
      if (mounted) _showSnack('文件夹读取失败：$error');
    } finally {
      if (mounted) setState(() { _adding = false; _importStatus = '正在准备导入'; _importCurrent = 0; _importStageProgress = 0; _importTotal = 0; });
    }
  }

  int _naturalCompare(String a, String b) {
    final re = RegExp(r'\d+|\D+');
    final pa = re.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
    final pb = re.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
    for (var i = 0; i < math.min(pa.length, pb.length); i++) {
      final na = int.tryParse(pa[i]);
      final nb = int.tryParse(pb[i]);
      final cmp = (na != null && nb != null) ? na.compareTo(nb) : pa[i].compareTo(pb[i]);
      if (cmp != 0) return cmp;
    }
    return pa.length.compareTo(pb.length);
  }

  void _removePhoto(int index) {
    setState(() {
      final removed = _photos.removeAt(index);
      _cropTransforms.remove(removed.id);
      _photoCaptions.remove(removed.id);
      _photoCaptionSizes.remove(removed.id);
      _photoCaptionFonts.remove(removed.id);
      _photoDateCaptionSizes.remove(removed.id);
      _photoDateCaptionFonts.remove(removed.id);
      _photoDateFormats.remove(removed.id);
      _photoCaptionLayouts.remove(removed.id);
      _photoShowDates.remove(removed.id);
      _photoDateOverrides.remove(removed.id);
      if (_selectedCropPhotoId == removed.id) _selectedCropPhotoId = null;
      _page = _page.clamp(0, math.max(0, _pageCount - 1)).toInt();
      _notePhotoIndex = _notePhotoIndex.clamp(0, math.max(0, _photos.length - 1)).toInt();
      if (_selectedCropPhotoId == null && _currentPagePhotos.isNotEmpty) {
        _selectedCropPhotoId = _currentPagePhotos.first.id;
      }
    });
    _syncCaptionEditor();
    _refreshPreview();
  }

  void _reorderPhotos(int oldIndex, int newIndex) {
    setState(() {
      if (newIndex > oldIndex) newIndex -= 1;
      final item = _photos.removeAt(oldIndex);
      _photos.insert(newIndex, item);
      final selectedIndex = _photos.indexWhere((photo) => photo.id == _selectedCropPhotoId);
      if (selectedIndex >= 0) {
        _page = selectedIndex ~/ 2;
      } else {
        _page = _page.clamp(0, math.max(0, _pageCount - 1)).toInt();
        _selectedCropPhotoId = _currentPagePhotos.isEmpty ? null : _currentPagePhotos.first.id;
      }
    });
    _syncCaptionEditor();
    _refreshPreview();
  }

  CropTransform _clampCropTransform(
    PhotoAsset photo,
    Size viewport, {
    required double zoom,
    required double offsetX,
    required double offsetY,
  }) {
    if (viewport.width <= 0 || viewport.height <= 0) {
      return CropTransform(zoom: zoom.clamp(1.0, 5.0).toDouble(), offsetX: offsetX, offsetY: offsetY);
    }
    final aspect = photo.width / math.max(1, photo.height);
    // Match BoxFit.cover in the live canvas and the cover-resize in export.
    final fittedWidth = math.max(viewport.width, viewport.height * aspect).toDouble();
    final fittedHeight = math.max(viewport.height, viewport.width / aspect).toDouble();
    final safeZoom = zoom.clamp(1.0, 5.0).toDouble();
    final maxDx = math.max(0.0, (fittedWidth * safeZoom - viewport.width) / 2);
    final maxDy = math.max(0.0, (fittedHeight * safeZoom - viewport.height) / 2);
    final dx = (offsetX * viewport.width).clamp(-maxDx, maxDx).toDouble();
    final dy = (offsetY * viewport.height).clamp(-maxDy, maxDy).toDouble();
    return CropTransform(
      zoom: safeZoom,
      offsetX: dx / viewport.width,
      offsetY: dy / viewport.height,
    );
  }

  void _startCanvasCrop(PhotoAsset photo, Size viewport, ScaleStartDetails details) {
    final current = _cropTransforms[photo.id] ?? const CropTransform();
    _gesturePhotoId = photo.id;
    _gestureStartLocalFocalPoint = details.localFocalPoint;
    _gestureStartZoom = current.zoom;
    _gestureStartOffsetX = current.offsetX;
    _gestureStartOffsetY = current.offsetY;
    setState(() {
      _selectedCropPhotoId = photo.id;
      // Direct manipulation is always based on a filled photo window.
      _cropToFill = true;
    });
  }

  void _updateCanvasCrop(PhotoAsset photo, Size viewport, ScaleUpdateDetails details) {
    if (_gesturePhotoId != photo.id || viewport.width <= 0 || viewport.height <= 0) return;
    final nextZoom = _gestureStartZoom * details.scale;
    final startDx = _gestureStartOffsetX * viewport.width;
    final startDy = _gestureStartOffsetY * viewport.height;
    final center = viewport.center(Offset.zero);
    // Keep the content under the fingers anchored while the focal point moves
    // and/or the user pinches. At scale=1 this reduces to ordinary 1-finger pan.
    final nextDx = details.localFocalPoint.dx - center.dx -
        (_gestureStartLocalFocalPoint.dx - center.dx - startDx) * details.scale;
    final nextDy = details.localFocalPoint.dy - center.dy -
        (_gestureStartLocalFocalPoint.dy - center.dy - startDy) * details.scale;
    final next = _clampCropTransform(
      photo,
      viewport,
      zoom: nextZoom,
      offsetX: nextDx / viewport.width,
      offsetY: nextDy / viewport.height,
    );
    setState(() {
      _selectedCropPhotoId = photo.id;
      _cropTransforms[photo.id] = next;
    });
  }

  void _zoomCanvasCrop(PhotoAsset photo, Size viewport, double multiplier) {
    final current = _cropTransforms[photo.id] ?? const CropTransform();
    final next = _clampCropTransform(
      photo,
      viewport,
      zoom: current.zoom * multiplier,
      offsetX: current.offsetX,
      offsetY: current.offsetY,
    );
    setState(() {
      _selectedCropPhotoId = photo.id;
      _cropToFill = true;
      _cropTransforms[photo.id] = next;
    });
  }

  void _resetSelectedCrop() {
    final id = _selectedCropPhotoId;
    if (id == null || !_cropTransforms.containsKey(id)) return;
    setState(() => _cropTransforms.remove(id));
    PhotoAsset? photo;
    for (final item in _photos) {
      if (item.id == id) { photo = item; break; }
    }
    _showSnack(photo == null ? '已重置构图' : '已重置「${photo.name}」的构图');
  }

  // The preview is now a live Flutter canvas, not a flattened raster image.
  // This lets the user drag the actual photo windows and see the exact crop
  // transform that is later reused by the 600-DPI export renderer.
  void _refreshPreview() {}

  void _changePage(int delta) {
    if (_pageCount == 0) return;
    setState(() {
      _page = (_page + delta).clamp(0, _pageCount - 1).toInt();
      final pageItems = _currentPagePhotos;
      _selectedCropPhotoId = pageItems.isEmpty ? null : pageItems.first.id;
    });
    _syncCaptionEditor();
    _refreshPreview();
  }

  Future<void> _exportAll() async {
    if (_photos.isEmpty || _exporting) return;
    final safePrefix = _prefix.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
    if (safePrefix.isEmpty) {
      _showSnack('请给这组相纸起个名字');
      return;
    }

    final isAndroid = Platform.isAndroid;
    String? outputDirectory;
    if (!isAndroid) {
      final chosen = await FilePicker.pickDirectory();
      if (chosen == null) return;
      outputDirectory = chosen.toFilePath();
    }

    setState(() {
      _exporting = true;
      _exportComplete = false;
      _exportResultCount = 0;
      _exportResultAndroid = isAndroid;
      _exportProgress = 0;
      _exportStageProgress = 0;
      _exportTotal = _pageCount;
      _exportStatus = '正在准备相纸';
    });

    final ext = _format.toLowerCase() == 'jpg' ? 'jpg' : 'png';
    var savedToGallery = 0;
    _SheetRenderWorker? renderWorker;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    try {
      final referenceFrameData = await rootBundle.load(_referenceFrameAsset);
      final referenceFrameBytes = referenceFrameData.buffer.asUint8List();
      // A persistent isolate pays off only for multi-page batches; for a single
      // sheet keep the existing one-shot compute path and avoid worker startup.
      if (_pageCount > 1) {
        try { renderWorker = await _SheetRenderWorker.start(); } catch (_) { renderWorker = null; }
      }
      for (var pageIndex = 0; pageIndex < _pageCount; pageIndex++) {
        final start = pageIndex * 2;
        final items = _photos.sublist(start, math.min(start + 2, _photos.length).toInt());
        if (mounted) setState(() { _exportStageProgress = .08; _exportStatus = '正在整理第 ${pageIndex + 1} 张相纸…'; });
        final captionOverlays = <Uint8List?>[];
        for (final photo in items) {
          captionOverlays.add(await _renderCaptionOverlay(photo));
        }
        if (mounted) setState(() { _exportStageProgress = .24; _exportStatus = '正在排版照片与手写日期…'; });
        final renderArgs = <String, dynamic>{
          'photos': items.map((p) => p.exportBytes).toList(),
          'captions': captionOverlays,
          'cropTransforms': items.map((p) => _cropTransforms[p.id]?.toMap()).toList(),
          'dpi': _dpi,
          'crop': _cropToFill,
          'cutMarks': _showCutMarks,
          'centerSingle': _centerSingle,
          'paperPreset': _paperPreset.index,
          'format': _format,
          'referenceFrame': referenceFrameBytes,
        };
        if (mounted) setState(() { _exportStageProgress = .34; _exportStatus = '正在整理照片…'; });
        Uint8List bytes;
        if (renderWorker != null) {
          // Transfer large buffers to one persistent worker. It keeps the tinted
          // frame and blurred paper shadow in memory for all pages in this run.
          final workerArgs = <String, dynamic>{
            ...renderArgs,
            'photos': (renderArgs['photos'] as List<Uint8List>)
                .map((value) => TransferableTypedData.fromList(<Uint8List>[value])).toList(),
            'captions': captionOverlays.map((value) => value == null ? null : TransferableTypedData.fromList(<Uint8List>[value])).toList(),
            'referenceFrame': pageIndex == 0 ? TransferableTypedData.fromList(<Uint8List>[referenceFrameBytes]) : null,
          };
          try {
            bytes = await renderWorker!.render(workerArgs);
          } catch (_) {
            await renderWorker?.close();
            renderWorker = null;
            bytes = await compute(_renderSheetJob, renderArgs);
          }
        } else {
          bytes = await compute(_renderSheetJob, renderArgs);
        }
        if (mounted) setState(() { _exportStageProgress = .82; _exportStatus = '相纸显影完成，正在保存…'; });
        final name = '${safePrefix}_${(pageIndex + 1).toString().padLeft(3, '0')}.$ext';
        if (isAndroid) {
          // Save each sheet as a normal photo in Android MediaStore/Gallery.
          // Mi Home can then select it from the phone's photo library.
          final result = await SaverGallery.saveImage(
            bytes,
            quality: 100,
            fileName: name,
            androidRelativePath: 'Pictures/Instax Studio',
            skipIfExists: false,
          );
          if (!result.isSuccess) {
            throw Exception('保存到手机相册失败：$name ${result.errorMessage ?? ''}');
          }
          savedToGallery++;
        } else {
          final target = File('$outputDirectory${Platform.pathSeparator}$name');
          await target.writeAsBytes(bytes, flush: false);
        }
        if (mounted) setState(() {
          _exportProgress = pageIndex + 1;
          _exportStageProgress = 0;
          _exportStatus = pageIndex + 1 == _pageCount ? '最后一张相纸已落叠' : '已完成 ${pageIndex + 1} / $_pageCount 页';
        });
      }

      // Let the real 100% progress settle before transitioning the existing
      // export stage into its completion state. No new dialog/route is pushed.
      if (mounted) {
        setState(() {
          _exportProgress = _exportTotal;
          _exportStageProgress = 0;
          _exportStatus = '正在整理最后一张相纸';
        });
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      if (mounted) {
        setState(() {
          _exportProgress = _exportTotal;
          _exportStageProgress = 0;
          _exportComplete = true;
          _exportResultCount = isAndroid ? savedToGallery : _pageCount;
          _exportResultAndroid = isAndroid;
          _exportStatus = '所有相纸都准备好了';
        });
      }
    } catch (error) {
      _showSnack('导出失败：$error');
    } finally {
      await renderWorker?.close();
      // On success the full-screen stage remains visible until the user closes
      // the completion state. On failure it closes automatically.
      if (mounted && !_exportComplete) setState(() => _exporting = false);
    }
  }

  void _dismissExportCompletion() {
    if (!mounted) return;
    setState(() {
      _exportComplete = false;
      _exporting = false;
    });
  }

  void _showSnack(String message) {
    final viewInsets = MediaQuery.maybeOf(context)?.viewInsets.bottom ?? 0;
    final bottomClearance = viewInsets > 0 ? viewInsets + 18 : 96.0;
    final isError = RegExp(r'失败|无法|没有照片|未能|错误').hasMatch(message);
    final isWarning = !isError && RegExp(r'跳过|未识别|修改日期').hasMatch(message);
    final icon = isError
        ? Icons.error_outline_rounded
        : isWarning
            ? Icons.info_outline_rounded
            : Icons.check_circle_outline_rounded;
    final iconColor = isError
        ? const Color(0xFFB85A4B)
        : isWarning
            ? const Color(0xFFB77932)
            : _accentDeep;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Row(children: [
          Icon(icon, size: 18, color: iconColor),
          const SizedBox(width: 9),
          Expanded(child: Text(message, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, height: 1.25, fontWeight: FontWeight.w700, color: _ink))),
        ]),
        backgroundColor: _surfaceColor,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 2800),
        margin: EdgeInsets.fromLTRB(16, 0, 16, bottomClearance),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: _line)),
        elevation: 8,
      ));
  }

  @override
  Widget build(BuildContext context) {
    final pageKey = _isCaptionFocus
        ? const ValueKey<String>('caption-focus-page')
        : _isCropFocus
            ? const ValueKey<String>('crop-focus-page')
            : const ValueKey<String>('studio-home-page');
    final page = _isCaptionFocus
        ? _buildFocusedCaptionScreen()
        : _buildMainHome();
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 460),
      reverseDuration: const Duration(milliseconds: 380),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) {
        final slide = Tween<Offset>(begin: const Offset(0, .035), end: Offset.zero)
            .animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic));
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(position: slide, child: ScaleTransition(
            scale: Tween<double>(begin: .985, end: 1).animate(animation), child: child,
          )),
        );
      },
      child: KeyedSubtree(key: pageKey, child: page),
    );
  }

  Widget _buildMainHome() {
    if (_isCropFocus) return _buildFocusedCropScreen();
    return Stack(
      fit: StackFit.expand,
      children: [
      Scaffold(
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 980;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(wide ? 30 : 12, 10, wide ? 30 : 12, 8),
                  child: Column(
                    children: [
                      _buildTopBar(wide),
                      const SizedBox(height: 10),
                      _buildWorkflowTimeline(),
                      const SizedBox(height: 9),
                      Expanded(
                        child: PageView.builder(
                          controller: _stepController,
                          itemCount: 4,
                          onPageChanged: _onStepPageChanged,
                          physics: (_captionFocusNode.hasFocus || _captionFocusEditorNode.hasFocus || MediaQuery.of(context).viewInsets.bottom > 0)
                              ? const NeverScrollableScrollPhysics()
                              : const PageScrollPhysics(parent: BouncingScrollPhysics()),
                          itemBuilder: (context, index) => AnimatedBuilder(
                            animation: _stepController,
                            builder: (context, child) {
                              var page = _currentStep.toDouble();
                              if (_stepController.hasClients && _stepController.position.haveDimensions) {
                                page = _stepController.page ?? _currentStep.toDouble();
                              }
                              final distance = (page - index).abs().clamp(0.0, 1.0).toDouble();
                              final scale = 1.0 - distance * .018;
                              final opacity = 1.0 - distance * .10;
                              return Opacity(
                                opacity: opacity,
                                child: Transform.scale(scale: scale, child: child),
                              );
                            },
                            child: _buildStepCard(index, wide),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildStepNavigation(wide),
                      const SizedBox(height: 5),
                      _buildFooter(),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
      ),
      if (_adding && !_exporting) _buildImportProgressOverlay(),
      if (_exporting) _buildExportProgressOverlay(),
      ],
    );
  }

  Widget _buildExportProgressOverlay() {
    // Completion is a latched state: never let a late rebuild / reset render 0%.
    final progress = _exportComplete
        ? 1.0
        : _exportTotal <= 0
            ? 0.0
            : ((_exportProgress + _exportStageProgress) / _exportTotal).clamp(0.0, 1.0).toDouble();
    final palette = _palette;
    final dark = palette.isDark;

    final backgroundColors = dark
        ? const [Color(0xFF101216), Color(0xFF20232A), Color(0xFF14161B)]
        : _studioTheme.value == StudioThemeId.cream
            ? const [Color(0xFFF9F4EC), Color(0xFFECE3D8), Color(0xFFFFFCF7)]
            : const [Color(0xFFF3F0FC), Color(0xFFE4DDF7), Color(0xFFFFFCFF)];
    final glassFill = dark
        ? const Color(0xB8272A31)
        : Colors.white.withOpacity(.58);
    final glassBorder = dark
        ? const Color(0x55E0B56F)
        : Colors.white.withOpacity(.82);
    final accentGlow = palette.accent.withOpacity(dark ? .18 : .22);

    Widget glow(double size, Color color) => ImageFiltered(
          imageFilter: ui.ImageFilter.blur(sigmaX: 30, sigmaY: 30),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [color, color.withOpacity(0)],
              ),
            ),
          ),
        );

    return Positioned.fill(
      child: Material(
        color: Colors.transparent,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Full-screen blur and tint turn export into a dedicated stage.
            BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: ColoredBox(
                color: dark
                    ? const Color(0xC90D0F13)
                    : const Color(0xBFF4F0F7),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: backgroundColors
                      .map((color) => color.withOpacity(dark ? .97 : .91))
                      .toList(),
                ),
              ),
            ),
            Positioned(top: -100, left: -85, child: glow(320, accentGlow)),
            Positioned(
              right: -115,
              bottom: -115,
              child: glow(360, palette.accentDeep.withOpacity(dark ? .15 : .13)),
            ),
            Positioned(
              right: 30,
              top: 110,
              child: glow(150, palette.accentSoft.withOpacity(dark ? .30 : .48)),
            ),
            SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxHeight < 690;
                  final horizontalPadding = constraints.maxWidth < 520 ? 22.0 : 42.0;
                  final artHeightLimit = math.min(
                    constraints.maxHeight * (compact ? .40 : .46),
                    math.max(190.0, constraints.maxHeight - (compact ? 290.0 : 310.0)),
                  ).toDouble();
                  final artWidth = math.min(
                    500.0,
                    math.min(constraints.maxWidth * .96, artHeightLimit * 360 / 252),
                  ).toDouble();
                  final artHeight = artWidth * 252 / 360;

                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: horizontalPadding,
                          vertical: compact ? 12 : 24,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.photo_camera_rounded,
                                    size: 15, color: palette.accentDeep),
                                const SizedBox(width: 8),
                                Text(
                                  'INSTAX STUDIO',
                                  style: TextStyle(
                                    color: palette.muted,
                                    fontSize: 9,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 2.2,
                                  ),
                                ),
                              ],
                            ),
                            SizedBox(height: compact ? 2 : 8),
                            // Keep the same print animation on screen from start to finish.
                            // Completion is revealed as a small badge instead of swapping
                            // to a second unrelated animation sequence.
                            SizedBox(
                              width: artWidth,
                              height: artHeight,
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Positioned.fill(
                                    child: _PolaroidProcessAnimation(
                                      kind: _PolaroidProcessKind.exporting,
                                      palette: palette,
                                      progress: progress,
                                      height: artHeight,
                                    ),
                                  ),
                                  Positioned(
                                    right: artWidth * .10,
                                    top: artHeight * .08,
                                    child: AnimatedOpacity(
                                      opacity: _exportComplete ? 1 : 0,
                                      duration: const Duration(milliseconds: 700),
                                      curve: Curves.easeOutCubic,
                                      child: AnimatedScale(
                                        scale: _exportComplete ? 1 : .72,
                                        duration: const Duration(milliseconds: 700),
                                        curve: Curves.easeOutBack,
                                        child: Container(
                                          width: 34,
                                          height: 34,
                                          decoration: BoxDecoration(
                                            color: palette.surface.withOpacity(.94),
                                            shape: BoxShape.circle,
                                            boxShadow: [BoxShadow(color: palette.accentDeep.withOpacity(.18), blurRadius: 16, spreadRadius: 1)],
                                            border: Border.all(color: palette.accentDeep.withOpacity(.28)),
                                          ),
                                          child: Icon(Icons.check_rounded, color: palette.accentDeep, size: 22),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            SizedBox(height: compact ? 0 : 5),
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 480),
                              transitionBuilder: (child, animation) => FadeTransition(
                                opacity: animation,
                                child: SlideTransition(
                                  position: Tween<Offset>(begin: const Offset(0, .10), end: Offset.zero).animate(animation),
                                  child: child,
                                ),
                              ),
                              child: Text(
                                _exportComplete ? '相纸已经准备好了' : '正在冲印你的相纸',
                                key: ValueKey(_exportComplete ? 'done-title' : 'working-title'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: palette.ink,
                                  fontSize: compact ? 14 : 16,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -.35,
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 240),
                              transitionBuilder: (child, animation) => FadeTransition(
                                opacity: animation,
                                child: SlideTransition(
                                  position: Tween<Offset>(
                                    begin: const Offset(0, .12),
                                    end: Offset.zero,
                                  ).animate(animation),
                                  child: child,
                                ),
                              ),
                              child: Text(
                                _exportComplete
                                    ? '${_exportResultCount} 张相纸已${_exportResultAndroid ? '保存到相册' : '导出'}'
                                    : _exportStatus,
                                key: ValueKey(_exportComplete ? 'export-result' : _exportStatus),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: palette.muted,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            SizedBox(height: compact ? 10 : 14),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(28),
                              child: BackdropFilter(
                                filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                                child: Container(
                                  width: double.infinity,
                                  padding: EdgeInsets.fromLTRB(
                                    compact ? 14 : 17,
                                    compact ? 14 : 16,
                                    compact ? 14 : 17,
                                    compact ? 12 : 14,
                                  ),
                                  decoration: BoxDecoration(
                                    color: glassFill,
                                    borderRadius: BorderRadius.circular(28),
                                    border: Border.all(color: glassBorder, width: 1.2),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withOpacity(dark ? .22 : .07),
                                        blurRadius: 36,
                                        offset: const Offset(0, 16),
                                      ),
                                      BoxShadow(
                                        color: palette.accent.withOpacity(dark ? .08 : .10),
                                        blurRadius: 28,
                                        spreadRadius: -8,
                                      ),
                                    ],
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Row(
                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          Text(
                                            _exportComplete ? '冲印完成' : '制作进度',
                                            style: TextStyle(
                                              color: palette.ink,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 11,
                                              vertical: 6,
                                            ),
                                            decoration: BoxDecoration(
                                              color: palette.accentSoft.withOpacity(dark ? .75 : .86),
                                              borderRadius: BorderRadius.circular(30),
                                            ),
                                            child: Text(
                                              _exportComplete ? '全部完成' : '${math.min(_exportProgress + 1, _exportTotal)} / $_exportTotal 页',
                                              style: TextStyle(
                                                color: palette.accentDeep,
                                                fontSize: 10,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 3),
                                      SizedBox(
                                        height: compact ? 62 : 72,
                                        child: Row(
                                          children: [
                                            SizedBox(
                                              width: compact ? 84 : 104,
                                              height: compact ? 62 : 72,
                                              child: _ExportCameraLoop(
                                                theme: _studioTheme.value,
                                                width: compact ? 84 : 104,
                                                height: compact ? 62 : 72,
                                                completed: _exportComplete,
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: AnimatedSwitcher(
                                                duration: const Duration(milliseconds: 360),
                                                child: Text(
                                                  _exportComplete
                                                      ? '相纸已经全部整理好'
                                                      : '正在制作高清相纸\n照片原始色彩保持不变',
                                                  key: ValueKey(_exportComplete ? 'print-done-caption' : 'print-working-caption'),
                                                  style: TextStyle(color: palette.muted, fontSize: 10, height: 1.5, fontWeight: FontWeight.w600),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      AnimatedSwitcher(
                                        duration: const Duration(milliseconds: 420),
                                        transitionBuilder: (child, animation) => FadeTransition(
                                          opacity: animation,
                                          child: SlideTransition(
                                            position: Tween<Offset>(begin: const Offset(0, .12), end: Offset.zero).animate(animation),
                                            child: child,
                                          ),
                                        ),
                                        child: _exportComplete
                                            ? Row(
                                                key: const ValueKey('export-done-action'),
                                                children: [
                                                  Icon(Icons.check_circle_rounded, color: palette.accentDeep, size: 17),
                                                  const SizedBox(width: 7),
                                                  Expanded(
                                                    child: Text(
                                                      '已保存好，可以去查看了',
                                                      style: TextStyle(color: palette.muted, fontSize: 10, fontWeight: FontWeight.w700),
                                                    ),
                                                  ),
                                                  FilledButton(
                                                    onPressed: _dismissExportCompletion,
                                                    style: FilledButton.styleFrom(
                                                      backgroundColor: palette.accent,
                                                      foregroundColor: dark ? const Color(0xFF211D17) : Colors.white,
                                                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                                                      minimumSize: Size.zero,
                                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                                    ),
                                                    child: const Text('完成', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
                                                  ),
                                                ],
                                              )
                                            : const SizedBox.shrink(key: ValueKey('export-progress-animation-active')),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(height: compact ? 9 : 15),
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 420),
                              child: Text(
                                _exportComplete
                                    ? '感谢使用 Instax Studio'
                                    : '照片保持原始色彩 · 正在生成高清相纸',
                                key: ValueKey(_exportComplete ? 'export-thanks' : 'export-footnote'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: palette.muted.withOpacity(.88),
                                  fontSize: 9,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: .1,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStepCard(int index, bool wide) {
    final content = _buildStepContent(wide, index);
    final padding = EdgeInsets.all(wide ? 20 : 14);
    final shell = BoxDecoration(
      color: _surfaceColor,
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: _line.withOpacity(.92)),
      boxShadow: [BoxShadow(color: Colors.black.withOpacity(_palette.isDark ? .14 : .045), blurRadius: 22, offset: const Offset(0, 7))],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
      child: Container(
        decoration: shell,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(21),
          child: index == 2
              ? Padding(padding: padding, child: SizedBox.expand(child: content))
              : SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  padding: padding,
                  child: content,
                ),
        ),
      ),
    );
  }

  Widget _buildStepContent(bool wide, [int? step]) {
    switch (step ?? _currentStep) {
      case 0:
        return Column(
          key: const ValueKey('import-step'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _stepIntro('挑选瞬间', '选出想留在相纸上的照片。', Icons.add_photo_alternate_rounded),
            const SizedBox(height: 16),
            _buildPhotoPanel(),
          ],
        );
      case 1:
        return Column(key: const ValueKey('layout-step'), children: [
          _buildPreviewCard(),
          const SizedBox(height: 12),
          _buildPaperPresetCard(),
        ]);
      case 2:
        return _buildCaptionStep(wide);
      default:
        return Column(key: const ValueKey('export-step'), children: [
          _buildExportIntro(),
          const SizedBox(height: 8),
          _buildExportBar(wide),
          const SizedBox(height: 12),
          _buildExportPreview(),
          const SizedBox(height: 12),
          _buildSettingsCard(),
        ]);
    }
  }

  Widget _buildWorkflowTimeline() {
    const labels = ['选片', '构图', '小记', '冲印'];
    const tilts = [-.035, .028, -.022, .032];
    return SizedBox(
      height: 72,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final slotWidth = constraints.maxWidth / 4;
          final activeWidth = math.min(55.0, slotWidth - 3).toDouble();
          final idleWidth = math.min(50.0, slotWidth - 6).toDouble();
          return Stack(
            fit: StackFit.expand,
            children: [
              CustomPaint(painter: _WorkflowFilmStripPainter(palette: _palette, activeStep: _currentStep)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Row(children: [
                  for (var i = 0; i < 4; i++) Expanded(
                    child: Center(
                      child: GestureDetector(
                        onTap: i <= _currentStep || _photos.isNotEmpty ? () => _goToStep(i) : null,
                        child: AnimatedScale(
                          scale: i == _currentStep ? 1.045 : .965,
                          duration: const Duration(milliseconds: 380),
                          curve: Curves.easeInOutCubic,
                          child: Transform.rotate(
                            angle: i == _currentStep ? 0 : tilts[i],
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 380),
                              width: i == _currentStep ? activeWidth : idleWidth,
                              height: i == _currentStep ? 63 : 59,
                              padding: const EdgeInsets.fromLTRB(4, 4, 4, 3),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFFFEFA),
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: i == _currentStep ? _accent : const Color(0xFFD8D0C4), width: i == _currentStep ? 1.5 : .8),
                                boxShadow: [
                                  BoxShadow(color: Colors.black.withOpacity(i == _currentStep ? .18 : .085), blurRadius: i == _currentStep ? 15 : 8, offset: Offset(0, i == _currentStep ? 5 : 3)),
                                  if (i == _currentStep) BoxShadow(color: _accent.withOpacity(.16), blurRadius: 17, spreadRadius: -4),
                                ],
                              ),
                              child: Column(children: [
                                Expanded(child: ClipRRect(
                                  borderRadius: BorderRadius.circular(2),
                                  child: CustomPaint(
                                    painter: _WorkflowMiniPhotoPainter(step: i, palette: _palette, active: i == _currentStep),
                                    child: const SizedBox.expand(),
                                  ),
                                )),
                                const SizedBox(height: 3),
                                SizedBox(
                                  height: 13,
                                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                                    if (i < _currentStep) const Padding(padding: EdgeInsets.only(right: 2), child: Icon(Icons.check_rounded, size: 7, color: Color(0xFF6D997D))),
                                    Flexible(child: Text(labels[i], maxLines: 1, overflow: TextOverflow.clip, style: TextStyle(color: const Color(0xFF4D4942), fontSize: 8.0, fontWeight: i == _currentStep ? FontWeight.w900 : FontWeight.w700, letterSpacing: .15))),
                                  ]),
                                ),
                              ]),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ]),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildStepNavigation(bool wide) {
    final canContinue = _photos.isNotEmpty;
    final nextLabel = _currentStep == 2 ? '去导出' : _currentStep == 1 ? '写下小记' : '下一步';
    return Row(children: [
      if (_currentStep > 0)
        TextButton.icon(
          onPressed: () => _goToStep(_currentStep - 1),
          icon: const Icon(Icons.chevron_left_rounded, size: 20),
          label: const Text('上一步'),
          style: TextButton.styleFrom(foregroundColor: _muted),
        )
      else
        const SizedBox(width: 72),
      const Spacer(),
      Text('${_currentStep + 1} / 4', style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w800)),
      const Spacer(),
      if (_currentStep < 3)
        FilledButton.icon(
          onPressed: (_currentStep == 0 && !canContinue) ? null : () => _goToStep(_currentStep + 1),
          icon: Icon(_currentStep == 2 ? Icons.file_download_outlined : Icons.chevron_right_rounded, size: 18),
          label: Text(nextLabel),
          style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: _palette.isDark ? const Color(0xFF24212D) : Colors.white, padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
        )
      else
        const SizedBox(width: 72),
    ]);
  }

  Widget _buildImportStep(bool wide) => _buildStepContent(wide);

  Widget _buildLayoutStep(bool wide) => _buildStepContent(wide);

  Widget _buildExportStep(bool wide) => _buildStepContent(wide);

void _openCaptionFocus() {
    if (_isCaptionFocus) return;
    _captionFocusNode.unfocus();
    setState(() => _isCaptionFocus = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _captionFocusEditorNode.requestFocus();
    });
  }

  void _closeCaptionFocus() {
    _captionFocusNode.unfocus();
    _captionFocusEditorNode.unfocus();
    setState(() {
      _isCaptionFocus = false;
      _currentStep = _captionReturnStep.clamp(0, 3).toInt();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _stepController.hasClients) {
        _stepController.jumpToPage(_captionReturnStep.clamp(0, 3).toInt());
      }
    });
  }

  Widget _buildFocusedCaptionScreen() {
    if (_photos.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _isCaptionFocus = false);
      });
      return const Scaffold(body: Center(child: Text('没有可编辑的照片')));
    }
    return WillPopScope(
      onWillPop: () async {
        _closeCaptionFocus();
        return false;
      },
      child: Scaffold(
      key: const ValueKey<String>('caption-editor-scaffold'),
      backgroundColor: _palette.page,
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: LayoutBuilder(builder: (context, bounds) {
          final keyboard = MediaQuery.of(context).viewInsets.bottom > 0;
          final photo = _photos[_notePhotoIndex.clamp(0, _photos.length - 1).toInt()];
          final desktop = bounds.maxWidth >= 820;
          final previewHeight = desktop
              ? math.min(560.0, bounds.maxHeight - 100).toDouble()
              : (keyboard
                  ? math.max(205.0, math.min(270.0, bounds.maxHeight * .40)).toDouble()
                  : math.max(270.0, math.min(430.0, bounds.maxHeight * .57)).toDouble());
          final previewWidth = math.min(
            desktop ? math.min(470.0, bounds.maxWidth * .43) : bounds.maxWidth - 28,
            previewHeight * _cardWidthMm / _cardHeightMm,
          ).toDouble();
          final preview = _buildNotePreviewPanel(previewWidth, previewHeight);
          final controls = _buildCaptionControls(photo);
          return Padding(
            padding: EdgeInsets.fromLTRB(desktop ? 28 : 14, 7, desktop ? 28 : 14, keyboard ? 3 : 12),
            child: Column(children: [
              Row(children: [
                IconButton(
                  tooltip: '返回小记页面',
                  onPressed: _closeCaptionFocus,
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('小记 · 精细编辑', style: TextStyle(color: _ink, fontSize: 16, fontWeight: FontWeight.w900)),
                  Text('${_notePhotoIndex + 1} / ${_photos.length} 张照片', style: TextStyle(color: _muted, fontSize: 9)),
                ])),
                TextButton.icon(
                  onPressed: _closeCaptionFocus,
                  icon: const Icon(Icons.check_rounded, size: 17),
                  label: const Text('完成'),
                  style: TextButton.styleFrom(foregroundColor: _accentDeep),
                ),
              ]),
              const SizedBox(height: 4),
              if (desktop)
                Expanded(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Expanded(flex: 5, child: Center(child: preview)),
                  const SizedBox(width: 24),
                  Expanded(flex: 6, child: controls),
                ]))
              else ...[
                SizedBox(height: previewHeight + 30, child: Center(child: preview)),
                const SizedBox(height: 6),
                Expanded(child: controls),
              ],
            ]),
          );
        }),
      ),
      ),
    );
  }

  Widget _buildCaptionStep(bool wide) {
    if (_photos.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(builder: (context, constraints) {
      final photo = _photos[_notePhotoIndex.clamp(0, _photos.length - 1).toInt()];
      final desktop = wide && constraints.maxWidth >= 720;
      final keyboardVisible = MediaQuery.of(context).viewInsets.bottom > 0 || _captionFocusNode.hasFocus || _captionFocusEditorNode.hasFocus;
      // Keep the live paper preview visible, but compact it while typing so the
      // keyboard cannot push the actual input field out of the available area.
      final previewHeight = desktop
          // Keep the paper preview readable while typing; the previous 185px
          // desktop / 104px mobile preview became too small once the keyboard
          // appeared. Controls remain independently scrollable below it.
          ? (keyboardVisible ? 245.0 : math.min(410.0, constraints.maxHeight * .86).toDouble())
          : (keyboardVisible ? math.min(188.0, math.max(164.0, constraints.maxHeight * .43)).toDouble() : math.min(270.0, math.max(210.0, constraints.maxHeight * .47)).toDouble());
      final previewWidth = previewHeight * _cardWidthMm / _cardHeightMm;
      final preview = _buildNotePreviewPanel(previewWidth, previewHeight);
      final controls = _buildCaptionControls(photo);
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.edit_note_rounded, color: _accentDeep, size: 19),
          const SizedBox(width: 8),
          Expanded(child: Text('写下这一刻', style: TextStyle(color: _ink, fontSize: 14, fontWeight: FontWeight.w900))),
          Text('${_notePhotoIndex + 1} / ${_photos.length}', style: TextStyle(color: _muted, fontSize: 9, fontWeight: FontWeight.w700)),
        ]),
        const SizedBox(height: 6),
        Expanded(child: desktop
            ? Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SizedBox(width: math.min(390.0, constraints.maxWidth * .43), child: Center(child: preview)),
                const SizedBox(width: 16),
                Expanded(child: controls),
              ])
            : Column(children: [
                SizedBox(height: previewHeight + 31, child: Center(child: preview)),
                const SizedBox(height: 3),
                Expanded(child: controls),
              ])),
      ]);
    });
  }

  Widget _buildNotePreviewPanel(double cardWidth, double cardHeight) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(
        height: cardHeight + 4,
        width: double.infinity,
        child: PageView.builder(
          controller: _notePhotoController,
          itemCount: _photos.length,
          physics: (_captionFocusNode.hasFocus || _captionFocusEditorNode.hasFocus || MediaQuery.of(context).viewInsets.bottom > 0)
              ? const NeverScrollableScrollPhysics()
              : const PageScrollPhysics(parent: BouncingScrollPhysics()),
          onPageChanged: _onNotePhotoChanged,
          itemBuilder: (context, index) {
            final item = _photos[index];
            final selected = index == _notePhotoIndex;
            return AnimatedPadding(
              duration: const Duration(milliseconds: 340),
              curve: Curves.easeInOutCubic,
              padding: EdgeInsets.symmetric(horizontal: selected ? 2 : 12, vertical: selected ? 1 : 8),
              child: AnimatedScale(
                duration: const Duration(milliseconds: 340),
                scale: selected ? 1 : .94,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 340),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  child: Center(
                    key: ValueKey<String>('note-${item.id}-${_captionLayoutFor(item)}'),
                    child: _buildNotePhotoMockup(item, width: cardWidth),
                  ),
                ),
              ),
            );
          },
        ),
      ),
      SizedBox(height: 29, child: Row(children: [
        IconButton(
          tooltip: '上一张',
          onPressed: _notePhotoIndex <= 0 ? null : () => _goToNotePhoto(_notePhotoIndex - 1),
          icon: const Icon(Icons.chevron_left_rounded),
          visualDensity: VisualDensity.compact,
        ),
        Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text('${_notePhotoIndex + 1} / ${_photos.length} · ${_photos[_notePhotoIndex].name}', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _ink, fontSize: 9, fontWeight: FontWeight.w800)),
          Text('左右滑动切换', style: TextStyle(color: _muted, fontSize: 8)),
        ])),
        IconButton(
          tooltip: '下一张',
          onPressed: _notePhotoIndex >= _photos.length - 1 ? null : () => _goToNotePhoto(_notePhotoIndex + 1),
          icon: const Icon(Icons.chevron_right_rounded),
          visualDensity: VisualDensity.compact,
        ),
      ])),
    ]);
  }

  Widget _buildCaptionControls(PhotoAsset photo) {
    final editorFocusNode = _isCaptionFocus ? _captionFocusEditorNode : _captionFocusNode;
    final keyboardVisible = MediaQuery.of(context).viewInsets.bottom > 0 || editorFocusNode.hasFocus;
    final fontSpec = _fontSpecFor(photo);
    final captureDate = _photoDateFor(photo);
    final dateEnabled = _isPhotoDateVisible(photo);
    final dateFont = _dateFontSpecFor(photo);
    final layout = _captionLayoutFor(photo);
    final dateFormat = _photoDateFormats[photo.id] ?? _defaultDateFormat;

    Widget blockTitle(String title, String hint) => Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Text(title, style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w900)),
        if (hint.isNotEmpty) ...[
          const SizedBox(width: 7),
          Expanded(child: Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _muted, fontSize: 8.5))),
        ],
      ]),
    );

    Widget sizeControl(String label, double value, double min, double max, int divisions, ValueChanged<double> onChanged) => Padding(
      padding: const EdgeInsets.only(top: 5, bottom: 2),
      child: Row(children: [
        SizedBox(width: 58, child: Text(label, style: TextStyle(color: _muted, fontSize: 9, fontWeight: FontWeight.w700))),
        Expanded(child: Slider(value: value.clamp(min, max).toDouble(), min: min, max: max, divisions: divisions, onChanged: onChanged)),
        SizedBox(width: 43, child: Text('${value.toStringAsFixed(1)} pt', textAlign: TextAlign.end, style: TextStyle(color: _ink, fontSize: 9, fontWeight: FontWeight.w800))),
      ]),
    );

    return SingleChildScrollView(
      controller: _captionControlsScrollController,
      physics: const BouncingScrollPhysics(),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.only(right: 3, bottom: keyboardVisible ? 28 : 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!keyboardVisible) ...[
          Row(children: [
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('这一张的样式', style: TextStyle(color: _ink, fontSize: 13, fontWeight: FontWeight.w900)),
              
            ])),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text('沿用到后续', style: TextStyle(color: _muted, fontSize: 8.5, fontWeight: FontWeight.w800)),
              Switch.adaptive(
                value: _inheritCaptionStyleToFollowing,
                onChanged: (value) => _toggleCaptionStyleInheritance(value, photo),
                activeColor: _accent,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ]),
          ]),
          const SizedBox(height: 5),
        ] else
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(children: [
              Expanded(child: Text('正在编辑：${photo.name}', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _muted, fontSize: 9, fontWeight: FontWeight.w700))),
              TextButton(onPressed: editorFocusNode.unfocus, style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8)), child: const Text('完成', style: TextStyle(fontSize: 10))),
            ]),
          ),
        TextField(
          key: ValueKey('caption-field-${photo.id}'),
          focusNode: editorFocusNode,
          onTap: _openCaptionFocus,
          controller: _captionController,
          scrollPadding: const EdgeInsets.only(bottom: 36),
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => editorFocusNode.unfocus(),
          maxLength: 18,
          maxLines: 1,
          onChanged: (value) => _updatePhotoCaption(photo, value),
          style: TextStyle(color: _ink, fontSize: 13),
          decoration: InputDecoration(
            labelText: '小记内容',
            hintText: '例如：海边的傍晚 / 和你在一起',
                        counterText: '',
            isDense: true,
            suffixIcon: (_photoCaptions[photo.id] ?? '').isNotEmpty
                ? IconButton(onPressed: () { _captionController.clear(); _updatePhotoCaption(photo, ''); }, icon: Icon(Icons.close_rounded, size: 16, color: _muted), tooltip: '清空')
                : null,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          ),
        ),
        const SizedBox(height: 10),
        blockTitle('排版预设', ''),
        SizedBox(height: 76, child: Row(children: [
          for (final option in const [
            ('classic', '经典记录', '文字与日期居中', Icons.view_week_rounded),
            ('stacked', '上下两行', '正文靠上 · 日期靠下', Icons.vertical_align_center_rounded),
            ('airy', '留白旁注', '文字靠左 · 日期靠右', Icons.space_dashboard_rounded),
          ])
            Expanded(child: Padding(padding: const EdgeInsets.only(right: 6), child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _updatePhotoCaptionLayout(photo, option.$1),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                decoration: BoxDecoration(
                  color: layout == option.$1 ? _accentSoft : _surfaceAlt,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: layout == option.$1 ? _accent : _line, width: layout == option.$1 ? 1.4 : 1),
                ),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(option.$4, size: 18, color: layout == option.$1 ? _accentDeep : _muted),
                  const SizedBox(height: 3),
                  Text(option.$2, maxLines: 1, style: TextStyle(color: _ink, fontSize: 9, fontWeight: FontWeight.w900)),
                  Text(option.$3, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _muted, fontSize: 7.5)),
                ]),
              ),
            ))),
        ])),
        if (_isCaptionFocus) ...[
        const SizedBox(height: 11),
        blockTitle('正文手写字体', '默认 11.5 pt，实际打印更清楚'),
        SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
          for (final font in _captionFonts)
            Padding(padding: const EdgeInsets.only(right: 6), child: ChoiceChip(
              selected: font.id == fontSpec.id,
              onSelected: (_) => _updatePhotoCaptionFont(photo, font.id),
              label: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('春', style: TextStyle(fontFamily: font.family, fontSize: 16, color: font.id == fontSpec.id ? _accentDeep : _ink)),
                const SizedBox(width: 4),
                Text(font.label, style: const TextStyle(fontSize: 8.5, fontWeight: FontWeight.w700)),
              ]),
              visualDensity: VisualDensity.compact,
              side: BorderSide(color: font.id == fontSpec.id ? _accent : _line),
              backgroundColor: _surfaceAlt,
              selectedColor: _accentSoft,
              labelPadding: const EdgeInsets.symmetric(horizontal: 4),
            )),
        ])),
        sizeControl('正文大小', _captionSizeFor(photo), 9, 12.5, 14, (value) => _updatePhotoCaptionSize(photo, value)),
        ],
        const Divider(height: 22),
        Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('日期', style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w900)),
            Text(
              captureDate == null
                  ? '未找到日期 · 可手动设置'
                  : _photoDateOverrides.containsKey(photo.id)
                      ? '${_formatPhotoDate(captureDate, photo)} · 手动设置'
                      : photo.dateIsModifiedFallback
                          ? '${_formatPhotoDate(captureDate, photo)} · 使用文件修改日期（非拍摄时间）'
                          : '${_formatPhotoDate(captureDate, photo)} · ${photo.dateSource ?? '照片元数据'}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: photo.dateIsModifiedFallback && !_photoDateOverrides.containsKey(photo.id)
                    ? const Color(0xFFB77932)
                    : _muted,
                fontSize: 8.5,
                height: 1.25,
              ),
            ),
          ])),
          TextButton(
            onPressed: () => _pickManualPhotoDate(photo),
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact, foregroundColor: _accentDeep, padding: const EdgeInsets.symmetric(horizontal: 7)),
            child: Text(captureDate == null ? '设置' : '修改', style: const TextStyle(fontSize: 9)),
          ),
          Switch.adaptive(value: dateEnabled, onChanged: (show) => _updatePhotoDateVisibility(photo, show), materialTapTargetSize: MaterialTapTargetSize.shrinkWrap, activeColor: _accent),
        ]),
        if (_photoDateOverrides.containsKey(photo.id) && _photos.indexWhere((item) => item.id == photo.id) >= 0 && _photos.indexWhere((item) => item.id == photo.id) < _photos.length - 1) ...[
          const SizedBox(height: 3),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => _applyManualDateToFollowing(photo),
              icon: const Icon(Icons.content_copy_rounded, size: 13),
              label: Text('将此日期沿用到后续 ${_photos.length - _photos.indexWhere((item) => item.id == photo.id) - 1} 张', style: const TextStyle(fontSize: 9)),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2), foregroundColor: _accentDeep),
            ),
          ),
        ],
        if (_isCaptionFocus && dateEnabled && captureDate != null) ...[
          const SizedBox(height: 4),
          blockTitle('日期格式', ''),
          Wrap(spacing: 5, runSpacing: 3, children: [
            for (final option in const [('short', '26.11.27'), ('dot', '2026.11.27'), ('cn', '2026年11月27日'), ('slash', '2026/11/27')])
              ChoiceChip(
                label: Text(option.$2, style: const TextStyle(fontSize: 8.5)),
                selected: dateFormat == option.$1,
                onSelected: (_) => _updatePhotoDateFormat(photo, option.$1),
                visualDensity: VisualDensity.compact,
                labelPadding: const EdgeInsets.symmetric(horizontal: 3),
                side: BorderSide(color: dateFormat == option.$1 ? _accent : _line),
                selectedColor: _accentSoft,
                backgroundColor: _surfaceAlt,
              ),
          ]),
          const SizedBox(height: 7),
          blockTitle('日期字体', ''),
          SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
            for (final font in _dateFonts)
              Padding(padding: const EdgeInsets.only(right: 6), child: ChoiceChip(
                selected: font.id == dateFont.id,
                onSelected: (_) => _updatePhotoDateCaptionFont(photo, font.id),
                label: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text('2026', style: TextStyle(fontFamily: font.family, fontSize: 12, color: font.id == dateFont.id ? _accentDeep : _ink)),
                  const SizedBox(width: 3),
                  Text(font.label, style: const TextStyle(fontSize: 8, fontWeight: FontWeight.w700)),
                ]),
                visualDensity: VisualDensity.compact,
                side: BorderSide(color: font.id == dateFont.id ? _accent : _line),
                backgroundColor: _surfaceAlt,
                selectedColor: _accentSoft,
                labelPadding: const EdgeInsets.symmetric(horizontal: 3),
              )),
          ])),
          sizeControl('日期大小', _dateCaptionSizeFor(photo), 7, 9.5, 10, (value) => _updatePhotoDateCaptionSize(photo, value)),
        ],
        const SizedBox(height: 5),
      ]),
    );
  }

  Widget _buildNotePhotoMockup(PhotoAsset photo, {required double width}) {
    final height = width * _cardHeightMm / _cardWidthMm;
    final left = width * _photoLeftMm / _cardWidthMm;
    final top = height * _photoTopMm / _cardHeightMm;
    final photoWidth = width * _photoWidthMm / _cardWidthMm;
    final photoHeight = height * _photoHeightMm / _cardHeightMm;
    final transform = _cropTransforms[photo.id] ?? const CropTransform();
    final caption = (_photoCaptions[photo.id] ?? '').trim();
    final date = _isPhotoDateVisible(photo) ? _formatPhotoDate(_photoDateFor(photo), photo) : '';
    return SizedBox(
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: _instaxCardDecoration(_activePaperStyle),
        child: Stack(children: [
          Positioned(left: left - .35, top: top - .35, width: photoWidth + .7, height: photoHeight + .7,
            child: Container(
              padding: const EdgeInsets.all(.35),
              decoration: BoxDecoration(color: _activePaperStyle.paper, border: Border.all(color: _activePaperStyle.edge.withOpacity(.62), width: .45)),
              child: ClipRect(child: Stack(fit: StackFit.expand, children: [
                Transform.translate(
                  offset: Offset(transform.offsetX * photoWidth, transform.offsetY * photoHeight),
                  child: Transform.scale(
                    scale: transform.zoom,
                    alignment: Alignment.center,
                    child: Image.memory(photo.displayBytes, cacheWidth: 1800, fit: _cropToFill ? BoxFit.cover : BoxFit.contain, filterQuality: FilterQuality.high,
                      errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined)))),
                  ),
                ),
                Positioned(left: 0, right: 0, top: 0, child: Container(height: 1, color: Colors.white.withOpacity(.62))),
              ])),
            ),
          ),
          // Original 2.8.0 transparent reference frame: retain its paper silhouette,
          // photo-window lip and divider. The color filter only activates the
          // selected paper preset; alpha and the transparent photo aperture stay intact.
          Positioned.fill(child: IgnorePointer(child: ColorFiltered(colorFilter: _paperFrameColorFilter(_activePaperStyle), child: Image.asset(_referenceFrameAsset, fit: BoxFit.fill, filterQuality: FilterQuality.high)))),
          Positioned(left: 0, right: 0, top: height * _noteZoneTopMm / _cardHeightMm, bottom: 0,
            child: IgnorePointer(child: _buildCaptionBand(photo, width, height * (_cardHeightMm - _noteZoneTopMm) / _cardHeightMm, caption, date))),
        ]),
      ),
    );
  }

  double fontSizeScale(double pt) => pt * 25.4 / 72.0 / _cardWidthMm;

Widget _buildPaperPresetCard() {
    final selectedStyle = _activePaperStyle;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sectionHeading('相纸外观', '恢复纸张压边与照片窗口凹边；纹理仅作用于纸面，不覆盖照片', Icons.photo_size_select_actual_rounded),
      const SizedBox(height: 10),
      SizedBox(
        height: 242,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          itemCount: PaperStylePreset.values.length,
          separatorBuilder: (_, __) => const SizedBox(width: 9),
          itemBuilder: (context, index) {
            final preset = PaperStylePreset.values[index];
            final spec = _paperStyles[preset]!;
            final isSelected = _paperPreset == preset;
            return InkWell(
              onTap: () => _changePaperPreset(preset),
              borderRadius: BorderRadius.circular(18),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                width: 168,
                padding: const EdgeInsets.fromLTRB(11, 9, 11, 8),
                decoration: BoxDecoration(
                  color: isSelected ? _accentSoft : _surfaceAlt,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: isSelected ? _accent : _line, width: isSelected ? 1.7 : 1),
                ),
                child: Column(children: [
                  Expanded(child: Center(child: _paperPreviewMockup(spec, width: 96, height: 152))),
                  const SizedBox(height: 5),
                  Text(spec.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _ink, fontSize: 10, fontWeight: FontWeight.w900)),
                  const SizedBox(height: 3),
                  Text(spec.description, maxLines: 2, textAlign: TextAlign.center, style: TextStyle(color: _muted, fontSize: 8.5, height: 1.25)),
                  const SizedBox(height: 3),
                  Icon(isSelected ? Icons.check_circle_rounded : Icons.circle_outlined, color: isSelected ? _accentDeep : _muted.withOpacity(.45), size: 14),
                ]),
              ),
            );
          },
        ),
      ),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: Text('照片窗口', style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w800))),
        SegmentedButton<bool>(
          segments: const [ButtonSegment(value: true, label: Text('铺满裁切')), ButtonSegment(value: false, label: Text('完整留白'))],
          selected: {_cropToFill},
          onSelectionChanged: (value) => setState(() => _cropToFill = value.first),
          showSelectedIcon: false,
          style: const ButtonStyle(textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 10, fontWeight: FontWeight.w700)), visualDensity: VisualDensity.compact),
        ),
      ]),
      const SizedBox(height: 6),
      Text('当前：${selectedStyle.name} · ${selectedStyle.description}；统一应用到本项目所有页。', style: TextStyle(color: _muted, fontSize: 9, height: 1.35)),
    ]);
  }

  Widget _paperPreviewMockup(PaperStyleSpec spec, {required double width, required double height}) {
    final photoHeight = height * _photoHeightMm / _cardHeightMm;
    final topSpace = height * _photoTopMm / _cardHeightMm;
    final sideSpace = width * _photoLeftMm / _cardWidthMm;
    final photoWidth = width * _photoWidthMm / _cardWidthMm;
    return SizedBox(
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: _instaxCardDecoration(spec, showShadow: false),
        child: Stack(children: [
          Positioned(left: sideSpace - .35, top: topSpace - .35, width: photoWidth + .7, height: photoHeight + .7,
            child: Container(
              padding: const EdgeInsets.all(.35),
              decoration: BoxDecoration(color: spec.paper, border: Border.all(color: spec.edge.withOpacity(.62), width: .45)),
              child: const DecoratedBox(
                decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF9BB6D2), Color(0xFF7587A7), Color(0xFF4B526B)])),
              ),
            ),
          ),
          Positioned.fill(child: IgnorePointer(child: ColorFiltered(colorFilter: _paperFrameColorFilter(spec), child: Image.asset(_referenceFrameAsset, fit: BoxFit.fill, filterQuality: FilterQuality.high)))),
        ]),
      ),
    );
  }

  void _goToExportPreviewPage(int page) {
    if (_pageCount <= 0) return;
    final next = page.clamp(0, _pageCount - 1).toInt();
    if (_exportPreviewController.hasClients) {
      _exportPreviewController.animateToPage(
        next,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      setState(() => _exportPreviewPage = next);
    }
  }

  Widget _buildExportPreview() {
    if (_photos.isEmpty) return const SizedBox.shrink();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_exportPreviewController.hasClients || _pageCount <= 0) return;
      final attachedPage = (_exportPreviewController.page ?? _exportPreviewPage.toDouble()).round();
      if (attachedPage != _exportPreviewPage) _exportPreviewController.jumpToPage(_exportPreviewPage.clamp(0, _pageCount - 1).toInt());
    });
    return _surface(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sectionHeading('成品预览', '按页检查相纸、留白文字和日期；这里看到的就是导出效果。', Icons.preview_rounded),
      const SizedBox(height: 10),
      Row(children: [
        IconButton(
          tooltip: '上一页',
          onPressed: _exportPreviewPage <= 0 ? null : () => _goToExportPreviewPage(_exportPreviewPage - 1),
          icon: const Icon(Icons.chevron_left_rounded), visualDensity: VisualDensity.compact,
        ),
        Expanded(child: Center(child: Text('第 ${_exportPreviewPage + 1} / $_pageCount 页', style: TextStyle(color: _ink, fontSize: 10, fontWeight: FontWeight.w800)))),
        IconButton(
          tooltip: '下一页',
          onPressed: _exportPreviewPage >= _pageCount - 1 ? null : () => _goToExportPreviewPage(_exportPreviewPage + 1),
          icon: const Icon(Icons.chevron_right_rounded), visualDensity: VisualDensity.compact,
        ),
      ]),
      SizedBox(
        height: MediaQuery.of(context).size.width < 600 ? 190 : 300,
        child: PageView.builder(
          controller: _exportPreviewController,
          itemCount: _pageCount,
          physics: const PageScrollPhysics(parent: BouncingScrollPhysics()),
          onPageChanged: (page) {
            if (mounted && page != _exportPreviewPage) setState(() => _exportPreviewPage = page);
          },
          itemBuilder: (context, page) => Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
            child: Center(child: _buildExportSheetPage(page)),
          ),
        ),
      ),
      const SizedBox(height: 4),
      Center(child: Text('左右滑动切换打印页 · 6 寸 · 148 × 100 mm · 600 DPI', style: TextStyle(color: _muted, fontSize: 8.5))),
    ]));
  }

  Widget _buildExportSheetPage(int pageIndex) {
    final start = pageIndex * 2;
    final items = _photos.sublist(start, math.min(start + 2, _photos.length).toInt());
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 620),
      child: AspectRatio(
        aspectRatio: _paperWidthMm / _paperHeightMm,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xFFFFFEFC),
            border: Border.all(color: _line),
            borderRadius: BorderRadius.circular(4),
            boxShadow: [BoxShadow(color: Colors.black.withOpacity(.10), blurRadius: 14, offset: const Offset(0, 5))],
          ),
          child: LayoutBuilder(builder: (context, constraints) {
            final canvasW = constraints.maxWidth;
            final canvasH = constraints.maxHeight;
            return Stack(clipBehavior: Clip.hardEdge, children: [
              for (var i = 0; i < items.length; i++) _buildStaticExportPolaroid(items[i], i, items.length, canvasW, canvasH),
              if (_showCutMarks) _buildStaticCutMarks(items.length, canvasW, canvasH),
            ]);
          }),
        ),
      ),
    );
  }

  Widget _buildStaticExportPolaroid(PhotoAsset photo, int slot, int count, double canvasW, double canvasH) {
    final cardXmm = (count == 1 && _centerSingle) ? (_paperWidthMm - _cardWidthMm) / 2 : _cardXsMm[slot];
    final cardW = canvasW * _cardWidthMm / _paperWidthMm;
    final cardH = canvasH * _cardHeightMm / _paperHeightMm;
    final photoW = cardW * _photoWidthMm / _cardWidthMm;
    final photoH = cardH * _photoHeightMm / _cardHeightMm;
    final photoLeft = cardW * _photoLeftMm / _cardWidthMm;
    final photoTop = cardH * _photoTopMm / _cardHeightMm;
    final transform = _cropTransforms[photo.id] ?? const CropTransform();
    final caption = (_photoCaptions[photo.id] ?? '').trim();
    final date = _isPhotoDateVisible(photo) ? _formatPhotoDate(_photoDateFor(photo), photo) : '';
    return Positioned(
      left: canvasW * cardXmm / _paperWidthMm,
      top: canvasH * _cardTopMm / _paperHeightMm,
      width: cardW,
      height: cardH,
      child: DecoratedBox(
        decoration: _instaxCardDecoration(_activePaperStyle),
        child: Stack(children: [
          Positioned(left: photoLeft - .35, top: photoTop - .35, width: photoW + .7, height: photoH + .7,
            child: Container(
              padding: const EdgeInsets.all(.35),
              decoration: BoxDecoration(color: _activePaperStyle.paper, border: Border.all(color: _activePaperStyle.edge.withOpacity(.62), width: .45)),
              child: ClipRect(child: Stack(fit: StackFit.expand, children: [
                Transform.translate(
                  offset: Offset(transform.offsetX * photoW, transform.offsetY * photoH),
                  child: Transform.scale(
                    scale: transform.zoom,
                    alignment: Alignment.center,
                    child: Image.memory(photo.displayBytes, cacheWidth: 1800, fit: _cropToFill ? BoxFit.cover : BoxFit.contain, filterQuality: FilterQuality.high,
                      errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined)))),
                  ),
                ),
                Positioned(left: 0, right: 0, top: 0, child: Container(height: 1, color: Colors.white.withOpacity(.60))),
              ])),
            ),
          ),
          Positioned.fill(child: IgnorePointer(child: ColorFiltered(colorFilter: _paperFrameColorFilter(_activePaperStyle), child: Image.asset(_referenceFrameAsset, fit: BoxFit.fill, filterQuality: FilterQuality.high)))),
          if (caption.isNotEmpty || date.isNotEmpty)
            Positioned(left: 0, right: 0, top: cardH * _noteZoneTopMm / _cardHeightMm, bottom: 0,
              child: IgnorePointer(child: _buildCaptionBand(photo, cardW, cardH * (_cardHeightMm - _noteZoneTopMm) / _cardHeightMm, caption, date))),
        ]),
      ),
    );
  }

  Widget _buildCaptionBand(PhotoAsset photo, double bandWidth, double bandHeight, String caption, String date) {
    return CustomPaint(
      painter: _CaptionBandPainter(
        caption: caption,
        date: date,
        captionFamily: _captionFontFamilyFor(photo),
        dateFamily: _dateFontFamilyFor(photo),
        captionSizePt: _captionSizeFor(photo).clamp(9.0, 12.5).toDouble(),
        dateSizePt: _dateCaptionSizeFor(photo).clamp(7.0, 9.5).toDouble(),
        layoutMode: _captionLayoutFor(photo),
      ),
      size: Size(bandWidth, bandHeight),
    );
  }

  Widget _buildStaticCutMarks(int count, double canvasW, double canvasH) {
    final xs = count == 1 && _centerSingle ? [(_paperWidthMm - _cardWidthMm) / 2] : List<double>.generate(count, (i) => _cardXsMm[i]);
    return IgnorePointer(child: CustomPaint(size: Size(canvasW, canvasH), painter: _CanvasCutMarkPainter(cardXs: xs, color: const Color(0xFF9B9AA3))));
  }

  Widget _buildExportIntro() {
    return Row(children: [
      Container(width: 52, height: 52, decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(17)), child: CustomPaint(painter: _MiniCameraPainter(_palette))),
      const SizedBox(width: 13),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('打印前最后确认', style: TextStyle(color: _ink, fontSize: 16, fontWeight: FontWeight.w900)),
        const SizedBox(height: 4),
        Text('${_photos.length} 张照片 · $_pageCount 页 6 寸排版 · 每页最多 2 张 Instax Mini', style: TextStyle(color: _muted, fontSize: 10, height: 1.4)),
      ])),
    ]);
  }

  void _finishCropFocus() {
    setState(() {
      _isCropFocus = false;
      _currentStep = 1;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _stepController.hasClients) _stepController.jumpToPage(1);
    });
  }

Widget _buildFocusedCropScreen() {
    final photo = _selectedPhoto;
    if (photo == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) setState(() => _isCropFocus = false); });
      return const Scaffold(body: Center(child: Text('没有选中的照片')));
    }
    final transform = _cropTransforms[photo.id] ?? const CropTransform();
    final paperStyle = _activePaperStyle;
    return Scaffold(
      backgroundColor: _palette.page,
      body: SafeArea(
        child: LayoutBuilder(builder: (context, outer) {
          final maxCardHeight = math.max(220.0, outer.maxHeight - 250).toDouble();
          final cardWidth = math.min(460.0, math.min(outer.maxWidth - 34, maxCardHeight * _cardWidthMm / _cardHeightMm)).toDouble();
          final cardHeight = cardWidth * _cardHeightMm / _cardWidthMm;
          final photoWidth = cardWidth * _photoWidthMm / _cardWidthMm;
          final photoHeight = cardHeight * _photoHeightMm / _cardHeightMm;
          final photoLeft = cardWidth * _photoLeftMm / _cardWidthMm;
          final photoTop = cardHeight * _photoTopMm / _cardHeightMm;
          final viewport = Size(photoWidth, photoHeight);
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 7, 16, 10),
            child: Column(children: [
              Row(children: [
                IconButton(onPressed: _finishCropFocus, icon: const Icon(Icons.arrow_back_rounded)),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('实时排版 · 精细构图', style: TextStyle(color: _ink, fontSize: 15, fontWeight: FontWeight.w900)),
                  Text(photo.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _muted, fontSize: 9)),
                ])),
                TextButton.icon(onPressed: _resetSelectedCrop, icon: const Icon(Icons.restart_alt_rounded, size: 15), label: const Text('重置')),
              ]),
              const SizedBox(height: 4),
              Expanded(child: Center(child: SizedBox(
                width: cardWidth,
                height: cardHeight,
                child: DecoratedBox(
                  decoration: _instaxCardDecoration(paperStyle),
                  child: Stack(children: [
                    Positioned(
                      left: photoLeft,
                      top: photoTop,
                      width: photoWidth,
                      height: photoHeight,
                      child: ClipRect(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onScaleStart: (details) => _startCanvasCrop(photo, viewport, details),
                          onScaleUpdate: (details) => _updateCanvasCrop(photo, viewport, details),
                          onScaleEnd: (_) => _gesturePhotoId = null,
                          child: Stack(fit: StackFit.expand, children: [
                            Transform.translate(
                              offset: Offset(transform.offsetX * photoWidth, transform.offsetY * photoHeight),
                              child: Transform.scale(
                                scale: transform.zoom,
                                alignment: Alignment.center,
                                child: Image.memory(photo.displayBytes, width: photoWidth, height: photoHeight, cacheWidth: 1800, fit: _cropToFill ? BoxFit.cover : BoxFit.contain, filterQuality: FilterQuality.high, errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined)))),
                              ),
                            ),
                            Positioned(left: 8, top: 8, child: IgnorePointer(child: Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5), decoration: BoxDecoration(color: Colors.black.withOpacity(.34), borderRadius: BorderRadius.circular(20)), child: const Text('拖动照片调整取景', style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w700))))),
                          ]),
                        ),
                      ),
                    ),
                    Positioned.fill(child: IgnorePointer(child: ColorFiltered(colorFilter: _paperFrameColorFilter(_activePaperStyle), child: Image.asset(_referenceFrameAsset, fit: BoxFit.fill, filterQuality: FilterQuality.high, errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined))))))),
                  ]),
                ),
              ))),
              const SizedBox(height: 4),
              Text('只调整照片窗口内的取景；相纸纹理与压边独立绘制，不覆盖或调色照片。', textAlign: TextAlign.center, style: TextStyle(color: _muted, fontSize: 9, fontWeight: FontWeight.w600)),
              Row(children: [
                Text('缩放', style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w700)),
                Expanded(child: Slider(value: transform.zoom.clamp(1.0, 5.0).toDouble(), min: 1, max: 5, onChanged: (value) => _setFocusedZoom(photo, viewport, value))),
                SizedBox(width: 40, child: Text('${transform.zoom.toStringAsFixed(1)}×', textAlign: TextAlign.end, style: TextStyle(color: _ink, fontSize: 10, fontWeight: FontWeight.w800))),
              ]),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                _nudgeButton(Icons.arrow_left_rounded, () => _nudgeFocusedCrop(photo, viewport, const Offset(-.025, 0))),
                const SizedBox(width: 6),
                Column(children: [
                  _nudgeButton(Icons.arrow_upward_rounded, () => _nudgeFocusedCrop(photo, viewport, const Offset(0, -.025))),
                  const SizedBox(height: 4),
                  _nudgeButton(Icons.arrow_downward_rounded, () => _nudgeFocusedCrop(photo, viewport, const Offset(0, .025))),
                ]),
                const SizedBox(width: 6),
                _nudgeButton(Icons.arrow_right_rounded, () => _nudgeFocusedCrop(photo, viewport, const Offset(.025, 0))),
              ]),
              const SizedBox(height: 7),
              SizedBox(width: double.infinity, child: FilledButton.icon(
                onPressed: _finishCropFocus,
                icon: const Icon(Icons.check_rounded),
                label: const Text('完成构图，返回实时排版'),
                style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: _palette.isDark ? const Color(0xFF24212D) : Colors.white, padding: const EdgeInsets.symmetric(vertical: 12), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
              )),
            ]),
          );
        }),
      ),
    );
  }

  Widget _nudgeButton(IconData icon, VoidCallback onPressed) => Material(
    color: _accentSoft,
    borderRadius: BorderRadius.circular(12),
    child: InkWell(onTap: onPressed, borderRadius: BorderRadius.circular(12), child: SizedBox(width: 42, height: 36, child: Icon(icon, color: _accentDeep, size: 21))),
  );

  Widget _buildTopBar(bool wide) {
    return Row(children: [
      Container(
        width: wide ? 48 : 44, height: wide ? 48 : 44,
        decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(17), border: Border.all(color: _line)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: CustomPaint(painter: _CenteredCameraLogoPainter(_palette)),
        ),
      ),
      const SizedBox(width: 12),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Instax Studio', style: TextStyle(fontSize: wide ? 20 : 18, fontWeight: FontWeight.w900, letterSpacing: -.6, color: _ink)),
        Text('把这一刻，慢慢冲印成相纸' , style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w600)),
      ])),
      PopupMenuButton<StudioThemeId>(
        tooltip: '切换界面主题',
        onSelected: _changeTheme,
        itemBuilder: (context) => StudioThemeId.values.map((id) {
          final p = _palettes[id]!;
          return PopupMenuItem<StudioThemeId>(value: id, child: Row(children: [
            Container(width: 18, height: 18, decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(6), border: Border.all(color: p.line))),
            const SizedBox(width: 10),
            Expanded(child: Text(p.name, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
            if (_studioTheme.value == id) Icon(Icons.check_rounded, color: _accent, size: 17),
          ]));
        }).toList(),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: wide ? 12 : 9, vertical: 9),
          decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.palette_outlined, color: _accentDeep, size: 17),
            const SizedBox(width: 6),
            Text('主题', style: TextStyle(color: _accentDeep, fontSize: 11, fontWeight: FontWeight.w800)),
            const SizedBox(width: 3),
            Icon(Icons.expand_more_rounded, color: _accentDeep, size: 16),
          ]),
        ),
      ),
      IconButton(
        tooltip: '应用信息与更新',
        onPressed: _showAppInformation,
        icon: Icon(Icons.info_outline_rounded, color: _muted),
      ),
    ]);
  }

  Widget _buildHero(bool wide) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.fromLTRB(wide ? 24 : 20, 20, wide ? 24 : 20, 20),
      decoration: BoxDecoration(
        color: _accentPale,
        borderRadius: BorderRadius.circular(25),
        border: Border.all(color: _line),
      ),
      child: Row(children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(30)), child: Text('YOUR MOMENTS, YOUR PRINTS', style: TextStyle(color: _accentDeep, fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1.1))),
          const SizedBox(height: 12),
          Text(wide ? '把照片，变成\n可以握在手里的纪念。' : '把照片，变成可以握在手里的纪念。', style: TextStyle(color: _ink, fontSize: wide ? 24 : 20, height: 1.28, fontWeight: FontWeight.w900, letterSpacing: -.5)),
          const SizedBox(height: 8),
          Text('6 寸照片纸 · 拍立得 3 寸效果 · 自由排版', style: TextStyle(color: _muted, fontSize: 10, height: 1.5)),
        ])),
        const SizedBox(width: 12),
        SizedBox(width: wide ? 150 : 100, height: wide ? 112 : 92, child: CustomPaint(painter: _FlatCameraSplashPainter(progress: .95, palette: _palette))),
      ]),
    );
  }

  Widget _buildStats() {
    return Row(children: [
      Expanded(child: _statCard(Icons.collections_rounded, '${_photos.length}', '已添加照片', _accentSoft, _accentDeep)),
      const SizedBox(width: 10),
      Expanded(child: _statCard(Icons.auto_awesome_mosaic_rounded, '$_pageCount', '预计打印页', _surfaceAlt, _accentDeep)),
      const SizedBox(width: 10),
      Expanded(child: _statCard(Icons.aspect_ratio_rounded, '2 / 页', 'Instax Mini', _accentPale, _accentDeep)),
    ]);
  }

  Widget _statCard(IconData icon, String value, String label, Color tint, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(color: _surfaceColor, borderRadius: BorderRadius.circular(18), border: Border.all(color: _line)),
      child: Row(
        children: [
          Container(width: 34, height: 34, decoration: BoxDecoration(color: tint, borderRadius: BorderRadius.circular(11)), child: Icon(icon, size: 17, color: color)),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w500)),
          ])),
        ],
      ),
    );
  }

  Widget _stepIntro(String title, String subtitle, IconData icon) {
    return Row(children: [
      Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(15)),
        child: Icon(icon, color: _accentDeep, size: 21),
      ),
      const SizedBox(width: 11),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: TextStyle(color: _ink, fontSize: 18, fontWeight: FontWeight.w900, letterSpacing: -.35)),
        const SizedBox(height: 3),
        Text(subtitle, style: TextStyle(color: _muted, fontSize: 10, height: 1.35)),
      ])),
    ]);
  }

Widget _buildImportProgressOverlay() {
    final fraction = _importTotal <= 0
        ? null
        : ((_importCurrent + _importStageProgress) / _importTotal).clamp(0.0, 1.0).toDouble();
    final displayCount = _importStageProgress > 0
        ? math.min(_importCurrent + 1, _importTotal)
        : math.min(_importCurrent, _importTotal);
    final screen = MediaQuery.of(context).size;
    final panelWidth = math.min(500.0, screen.width - 32.0).toDouble();
    final artHeight = math.min(248.0, math.max(176.0, screen.height * .29)).toDouble();

    final panel = Container(
      width: panelWidth,
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
      decoration: BoxDecoration(
        color: _surfaceColor.withOpacity(_palette.isDark ? .985 : .975),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: _line.withOpacity(.9)),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(_palette.isDark ? .30 : .14), blurRadius: 40, offset: const Offset(0, 18)),
          BoxShadow(color: _accent.withOpacity(.12), blurRadius: 34, spreadRadius: -10),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: double.infinity,
            height: artHeight,
            child: Center(
              child: _ImportPhotoTransferArt(
                accent: _accent,
                paper: _surfaceColor,
                width: math.min(panelWidth * .78, artHeight * 1.13).toDouble(),
                height: artHeight,
              ),
            ),
          ),
          const SizedBox(height: 5),
          Text('正在添加照片', textAlign: TextAlign.center,
            style: TextStyle(color: _ink, fontSize: 12, fontWeight: FontWeight.w800, letterSpacing: .2)),
          const SizedBox(height: 3),
          Text(_importStatus, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center,
            style: TextStyle(color: _muted, fontSize: 9, height: 1.2, fontWeight: FontWeight.w500)),
          if (_importTotal > 0) ...[
            const SizedBox(height: 7),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 3.5,
                backgroundColor: _accentSoft.withOpacity(.7),
                valueColor: AlwaysStoppedAnimation<Color>(_accentDeep),
              ),
            ),
            const SizedBox(height: 6),
            Text('$displayCount / $_importTotal 张', textAlign: TextAlign.center,
              style: TextStyle(color: _accentDeep, fontSize: 9.5, fontWeight: FontWeight.w700)),
          ],
        ],
      ),
    );

    // Center relative to the complete app viewport. Do not apply SafeArea here:
    // asymmetric system insets were the cause of the previous optical offset.
    return Positioned.fill(
      child: Material(
        color: Colors.black.withOpacity(_palette.isDark ? .28 : .13),
        child: LayoutBuilder(
          builder: (context, constraints) {
            return Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: constraints.maxHeight - 28, maxWidth: panelWidth),
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: .92, end: 1),
                  duration: const Duration(milliseconds: 520),
                  curve: Curves.easeOutBack,
                  child: panel,
                  builder: (context, value, child) => Opacity(
                    opacity: ((value - .92) / .08).clamp(0.0, 1.0).toDouble(),
                    child: Transform.scale(scale: value, child: child),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

Widget _buildPhotoPanel() {
    if (_photos.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(onTap: _adding ? null : _pickPhotos, borderRadius: BorderRadius.circular(22), child: _emptyPhotoState()),
          if (Platform.isAndroid || Platform.isIOS) ...[
            const SizedBox(height: 4),
            Center(child: TextButton.icon(
              onPressed: _adding ? null : _pickOtherFiles,
              icon: const Icon(Icons.folder_open_rounded, size: 16),
              label: const Text('从文件中选择其他格式照片'),
              style: TextButton.styleFrom(foregroundColor: _muted),
            )),
          ],
          if (!Platform.isAndroid && !Platform.isIOS) ...[
            const SizedBox(height: 10),
            Center(child: TextButton.icon(
              onPressed: _adding ? null : _pickFolder,
              icon: const Icon(Icons.folder_open_rounded, size: 17),
              label: const Text('或从文件夹批量导入'),
              style: TextButton.styleFrom(foregroundColor: _muted),
            )),
          ],
        ],
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: _softActionButton(Icons.add_photo_alternate_rounded, Platform.isAndroid || Platform.isIOS ? '从系统相册添加照片' : '继续添加照片', _pickPhotos, primary: true)),
        if (!Platform.isAndroid && !Platform.isIOS) ...[
          const SizedBox(width: 8),
          Expanded(child: _softActionButton(Icons.folder_open_rounded, '导入文件夹', _pickFolder)),
        ],
      ]),
      if (Platform.isAndroid || Platform.isIOS)
        Align(alignment: Alignment.centerLeft, child: TextButton.icon(
          onPressed: _adding ? null : _pickOtherFiles,
          icon: const Icon(Icons.folder_open_rounded, size: 14),
          label: const Text('从文件中选择其他格式照片', style: TextStyle(fontSize: 9)),
          style: TextButton.styleFrom(foregroundColor: _muted, visualDensity: VisualDensity.compact),
        )),
      const SizedBox(height: 10),
      Row(children: [
        _compactStat('${_photos.length}', '张照片'),
        const SizedBox(width: 7),
        _compactStat('$_pageCount', '页相纸'),
        const SizedBox(width: 7),
        _compactStat('2', '张 / 页'),
        const Spacer(),
        TextButton.icon(
          onPressed: () {
            setState(() { _photos.clear(); _cropTransforms.clear(); _selectedCropPhotoId = null; _page = 0; });
            _refreshPreview();
          },
          icon: const Icon(Icons.delete_outline_rounded, size: 14),
          label: const Text('清空', style: TextStyle(fontSize: 10)),
          style: TextButton.styleFrom(foregroundColor: _muted, visualDensity: VisualDensity.compact),
        ),
      ]),
      const SizedBox(height: 5),
      SizedBox(
        height: math.min(360.0, math.max(170.0, _photos.length * 62.0)).toDouble(),
        child: ReorderableListView.builder(
          padding: EdgeInsets.zero,
          buildDefaultDragHandles: false,
          itemCount: _photos.length,
          onReorder: _reorderPhotos,
          itemBuilder: (context, index) => _photoRow(index, key: ValueKey(_photos[index].id)),
        ),
      ),
      const SizedBox(height: 7),
      Row(children: [
        Icon(Icons.drag_indicator_rounded, color: _muted, size: 14),
        const SizedBox(width: 6),
        Expanded(child: Text('拖动照片左侧把手排序；每两张自动排成一页。', style: TextStyle(color: _muted, fontSize: 9, height: 1.4))),
      ]),
    ]);
  }

  Widget _compactStat(String value, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(color: _surfaceAlt, borderRadius: BorderRadius.circular(10)),
      child: RichText(text: TextSpan(children: [
        TextSpan(text: value, style: TextStyle(color: _accentDeep, fontSize: 10, fontWeight: FontWeight.w900)),
        TextSpan(text: ' $label', style: TextStyle(color: _muted, fontSize: 9, fontWeight: FontWeight.w600)),
      ])),
    );
  }

Widget _emptyPhotoState() {
    return Container(
      height: 252,
      width: double.infinity,
      decoration: BoxDecoration(
        color: _surfaceAlt,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: _accent.withOpacity(.42), width: 1.2),
      ),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        SizedBox(
          width: 88,
          height: 100,
          child: Stack(alignment: Alignment.center, children: [
            Positioned(
              left: 8,
              top: 13,
              child: Transform.rotate(
                angle: -.13,
                child: Container(
                  width: 48,
                  height: 68,
                  decoration: BoxDecoration(
                    color: _surfaceColor,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: _line),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(.07), blurRadius: 8, offset: const Offset(1, 3))],
                  ),
                ),
              ),
            ),
            Positioned(
              right: 7,
              top: 8,
              child: Transform.rotate(
                angle: .12,
                child: Container(
                  width: 48,
                  height: 68,
                  decoration: BoxDecoration(
                    color: _surfaceColor,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: _line),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(.06), blurRadius: 7, offset: const Offset(1, 3))],
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: 3,
              child: Container(
                width: 52,
                height: 76,
                padding: const EdgeInsets.fromLTRB(5, 5, 5, 9),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFFEFA),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: const Color(0xFFE7E1D7)),
                  boxShadow: [BoxShadow(color: Colors.black.withOpacity(.12), blurRadius: 10, offset: const Offset(1, 4))],
                ),
                child: Column(children: [
                  Expanded(
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(2)),
                      child: Icon(Icons.landscape_outlined, color: _accentDeep.withOpacity(.72), size: 21),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Container(width: 21, height: 2.2, decoration: BoxDecoration(color: _accent.withOpacity(.58), borderRadius: BorderRadius.circular(2))),
                ]),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 9),
        Text('挑选照片，开始制作拍立得', style: TextStyle(color: _ink, fontWeight: FontWeight.w900, fontSize: 14)),
        const SizedBox(height: 5),
        Text('一次选好几张，排成一页页相纸', style: TextStyle(color: _muted, fontSize: 10.5)),
      ]),
    );
  }

  Widget _photoRow(int index, {required Key key}) {
    final photo = _photos[index];
    final active = index ~/ 2 == _page;
    return Container(
      key: key,
      margin: const EdgeInsets.only(bottom: 7),
      decoration: BoxDecoration(
        color: active ? _accentSoft : _surfaceAlt,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: active ? _accent.withOpacity(.45) : _line),
      ),
      child: Row(children: [
        ReorderableDragStartListener(index: index, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 9), child: Icon(Icons.drag_indicator_rounded, color: _muted.withOpacity(.65), size: 19))),
        ClipRRect(
          borderRadius: BorderRadius.circular(9),
          child: SizedBox(width: 43, height: 49, child: Image.memory(photo.displayBytes, cacheWidth: 160, cacheHeight: 180, fit: BoxFit.cover, errorBuilder: (_, __, ___) => ColoredBox(color: _line, child: const Icon(Icons.image_not_supported_outlined)))),
        ),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(photo.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
          const SizedBox(height: 3),
          Builder(builder: (context) {
            final sourceDpi = _effectiveSourceDpi(photo);
            final qualityText = sourceDpi < 300
                ? '裁切后约 ${sourceDpi.round()} DPI · 细节偏低'
                : sourceDpi < 600
                    ? '裁切后约 ${sourceDpi.round()} DPI · 满足 300 DPI 打印'
                    : '裁切后约 ${sourceDpi.round()} DPI · 原片细节充足';
            return Text('${photo.width} × ${photo.height} px  ·  $qualityText',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: sourceDpi < 300 ? const Color(0xFFB56B4D) : _muted, fontSize: 8.5));
          }),
          const SizedBox(height: 2),
          Text('第 ${index ~/ 2 + 1} 页 · ${index.isEven ? '左侧' : '右侧'}', style: TextStyle(color: _muted, fontSize: 9)),
        ])),
        IconButton(onPressed: () => _removePhoto(index), visualDensity: VisualDensity.compact, icon: Icon(Icons.close_rounded, size: 16, color: _muted), tooltip: '移除'),
        const SizedBox(width: 3),
      ]),
    );
  }

  Widget _buildWorkspacePanel() {
    return Column(
      children: [
        _buildPreviewCard(),
        const SizedBox(height: 16),
        _buildSettingsCard(),
      ],
    );
  }

  Widget _buildPreviewCard() {
    PhotoAsset? selected;
    for (final item in _photos) {
      if (item.id == _selectedCropPhotoId) { selected = item; break; }
    }
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(child: _sectionHeading('实时排版预览', Platform.isAndroid ? '轻触相纸，进入带完整白边的大画面构图' : '拖动照片调整取景，双击相纸进入大画面构图', Icons.dashboard_customize_outlined)),
            _pageNavigation(),
          ]),
          const SizedBox(height: 15),
          AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              gradient: LinearGradient(colors: [_surfaceAlt, _accentPale], begin: Alignment.topLeft, end: Alignment.bottomRight),
            ),
            child: _photos.isEmpty
                ? SizedBox(height: 205, child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.photo_size_select_actual_outlined, color: _muted.withOpacity(.7), size: 36),
                    const SizedBox(height: 10),
                    Text('等待照片加入画布', style: TextStyle(color: _muted, fontWeight: FontWeight.w600, fontSize: 12)),
                    const SizedBox(height: 4),
                    Text('添加照片后，可直接在这里调整每张拍立得的取景', style: TextStyle(color: _muted.withOpacity(.8), fontSize: 10)),
                  ]))
                : Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 760),
                      child: AspectRatio(
                        aspectRatio: _paperWidthMm / _paperHeightMm,
                        child: LayoutBuilder(builder: (context, constraints) {
                          final canvasW = constraints.maxWidth;
                          final canvasH = constraints.maxHeight;
                          return DecoratedBox(
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFFEFA),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(color: _line),
                              boxShadow: const [BoxShadow(color: Color(0x1824243A), blurRadius: 18, offset: Offset(0, 7))],
                            ),
                            child: Stack(clipBehavior: Clip.hardEdge, children: [
                              for (var i = 0; i < _currentPagePhotos.length; i++)
                                _buildInteractivePolaroid(_currentPagePhotos[i], i, canvasW, canvasH),
                              if (_showCutMarks) _buildCanvasCutMarks(canvasW, canvasH),
                            ]),
                          );
                        }),
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: Text(
                selected == null
                    ? (Platform.isAndroid
                        ? '操作：轻触相纸进入大画面；在完整白边框内拖动照片调整取景。'
                        : '操作：拖动照片窗口内的画面调整取景，双击相纸进入大画面。')
                    : (Platform.isAndroid
                        ? '已选中：${selected.name} · 相纸边框与照片一起预览'
                        : '正在调整：${selected.name} · 取景会同步到最终导出'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: _muted, fontSize: 10, height: 1.45, fontWeight: FontWeight.w500),
              ),
            ),
            TextButton.icon(
              onPressed: selected == null ? null : _resetSelectedCrop,
              icon: const Icon(Icons.restart_alt_rounded, size: 15),
              label: const Text('重置'),
              style: TextButton.styleFrom(foregroundColor: _accent, visualDensity: VisualDensity.compact),
            ),
          ]),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Center(child: Text(
              '6 寸 148 × 100 mm   ·   600 DPI   ·   Instax Mini 54 × 86 mm   ·   每页 2 张',
              textAlign: TextAlign.center,
              style: TextStyle(color: _muted.withOpacity(.78), fontSize: 8, fontWeight: FontWeight.w500),
            )),
          ),
        ],
      );
  }

  Widget _buildInteractivePolaroid(PhotoAsset photo, int slot, double canvasW, double canvasH) {
    final selected = _selectedCropPhotoId == photo.id;
    final cardXmm = (_currentPagePhotos.length == 1 && _centerSingle)
        ? (_paperWidthMm - _cardWidthMm) / 2
        : _cardXsMm[slot];
    final cardW = canvasW * _cardWidthMm / _paperWidthMm;
    final cardH = canvasH * _cardHeightMm / _paperHeightMm;
    final photoW = cardW * _photoWidthMm / _cardWidthMm;
    final photoH = cardH * _photoHeightMm / _cardHeightMm;
    final photoLeft = cardW * _photoLeftMm / _cardWidthMm;
    final photoTop = cardH * _photoTopMm / _cardHeightMm;
    final transform = _cropTransforms[photo.id] ?? const CropTransform();
    final caption = (_photoCaptions[photo.id] ?? '').trim();
    final date = _isPhotoDateVisible(photo) ? _formatPhotoDate(_photoDateFor(photo), photo) : '';

    return Positioned(
      left: canvasW * cardXmm / _paperWidthMm,
      top: canvasH * _cardTopMm / _paperHeightMm,
      width: cardW,
      height: cardH,
      child: ColoredBox(
        color: _activePaperStyle.paper,
        child: Stack(children: [
          Positioned(
            left: photoLeft,
            top: photoTop,
            width: photoW,
            height: photoH,
            child: LayoutBuilder(builder: (context, constraints) {
              final viewport = Size(constraints.maxWidth, constraints.maxHeight);
              return Listener(
                behavior: HitTestBehavior.opaque,
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent) {
                    GestureBinding.instance.pointerSignalResolver.register(event, (resolvedEvent) {
                      if (resolvedEvent is PointerScrollEvent) {
                        final multiplier = math.pow(1.08, -resolvedEvent.scrollDelta.dy / 100).toDouble();
                        _zoomCanvasCrop(photo, viewport, multiplier);
                      }
                    });
                  }
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    setState(() {
                      _selectedCropPhotoId = photo.id;
                      if (Platform.isAndroid) _isCropFocus = true;
                    });
                  },
                  onDoubleTap: () {
                    setState(() {
                      _selectedCropPhotoId = photo.id;
                      _isCropFocus = true;
                    });
                  },
                  onScaleStart: Platform.isAndroid ? null : (details) => _startCanvasCrop(photo, viewport, details),
                  onScaleUpdate: Platform.isAndroid ? null : (details) => _updateCanvasCrop(photo, viewport, details),
                  onScaleEnd: Platform.isAndroid ? null : (_) => _gesturePhotoId = null,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: ClipRect(
                      child: Stack(fit: StackFit.expand, children: [
                        if (_cropToFill)
                          Transform.translate(
                            offset: Offset(transform.offsetX * viewport.width, transform.offsetY * viewport.height),
                            child: Transform.scale(
                              scale: transform.zoom,
                              alignment: Alignment.center,
                              child: Image.memory(photo.displayBytes, width: viewport.width, height: viewport.height, cacheWidth: 1800, fit: BoxFit.cover, filterQuality: FilterQuality.high, errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined)))),
                            ),
                          )
                        else
                          ColoredBox(color: const Color(0xFFF2F1ED), child: Image.memory(photo.displayBytes, cacheWidth: 1800, fit: BoxFit.contain, filterQuality: FilterQuality.high, errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined))))),
                        if (selected)
                          const Positioned(right: 5, top: 5, child: IgnorePointer(child: Icon(Icons.open_with_rounded, color: Colors.white, size: 14, shadows: [Shadow(color: Colors.black54, blurRadius: 5)]))),
                      ]),
                    ),
                  ),
                ),
              );
            }),
          ),
          Positioned.fill(child: IgnorePointer(child: ColorFiltered(colorFilter: _paperFrameColorFilter(_activePaperStyle), child: Image.asset(_referenceFrameAsset, fit: BoxFit.fill, filterQuality: FilterQuality.high, errorBuilder: (context, error, stackTrace) => ColoredBox(color: _line, child: const Center(child: Icon(Icons.broken_image_outlined))))))),
          if (caption.isNotEmpty || date.isNotEmpty)
            Positioned(
              left: 0, right: 0, top: cardH * _noteZoneTopMm / _cardHeightMm, bottom: 0,
              child: IgnorePointer(child: _buildCaptionBand(photo, cardW, cardH * (_cardHeightMm - _noteZoneTopMm) / _cardHeightMm, caption, date)),
            ),
        ]),
      ),
    );
  }

  Widget _buildCanvasCutMarks(double canvasW, double canvasH) {
    return IgnorePointer(
      child: CustomPaint(
        size: Size(canvasW, canvasH),
        painter: _CanvasCutMarkPainter(
          cardXs: (_currentPagePhotos.length == 1 && _centerSingle)
              ? [(_paperWidthMm - _cardWidthMm) / 2]
              : List<double>.generate(_currentPagePhotos.length, (i) => _cardXsMm[i]),
          color: const Color(0xFF9B9AA3),
        ),
      ),
    );
  }

  Widget _pageNavigation() {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: _surfaceAlt, borderRadius: BorderRadius.circular(13)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        _navButton(Icons.chevron_left_rounded, () => _changePage(-1), disabled: _page <= 0),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: Text('第 ${_pageCount == 0 ? 0 : _page + 1} / $_pageCount 页', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700))),
        _navButton(Icons.chevron_right_rounded, () => _changePage(1), disabled: _page >= _pageCount - 1),
      ]),
    );
  }

  Widget _navButton(IconData icon, VoidCallback action, {bool disabled = false}) {
    return InkWell(
      onTap: disabled ? null : action,
      borderRadius: BorderRadius.circular(9),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: 29,
        height: 29,
        decoration: BoxDecoration(color: disabled ? Colors.transparent : _surfaceColor, borderRadius: BorderRadius.circular(9), boxShadow: disabled ? [] : [BoxShadow(color: Colors.black.withOpacity(.06), blurRadius: 5, offset: const Offset(0, 2))]),
        child: Icon(icon, size: 18, color: disabled ? _muted.withOpacity(.4) : _ink),
      ),
    );
  }

  Widget _buildSettingsCard() {
    return _surface(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sectionHeading('打印与导出设置', '设置完成后即可批量导出', Icons.tune_rounded),
      Align(alignment: Alignment.centerRight, child: TextButton.icon(onPressed: () => setState(() => _showExportHelp = !_showExportHelp), icon: Icon(_showExportHelp ? Icons.expand_less : Icons.info_outline, size: 14), label: Text(_showExportHelp ? '收起说明' : '查看说明', style: const TextStyle(fontSize: 9)))),
      if (_showExportHelp) Padding(padding: const EdgeInsets.only(bottom: 10), child: Text('这些选项只调整相纸版式和文件输出，不会改变导入照片的颜色或画质。', style: TextStyle(color: _muted, fontSize: 9, height: 1.4))),
      const SizedBox(height: 5),
      _settingSwitch(Icons.crop_free_rounded, '裁切辅助线', '打印后更方便沿边裁切', _showCutMarks, (v) { setState(() => _showCutMarks = v); }),
      _settingSwitch(Icons.center_focus_strong_rounded, '最后一张自动居中', '单数照片时让末页更平衡', _centerSingle, (v) { setState(() => _centerSingle = v); }),
      const SizedBox(height: 8),
      Divider(height: 1, color: _line),
      const SizedBox(height: 13),
      Row(children: [
        Expanded(child: Text('导出格式', style: TextStyle(color: _ink, fontSize: 12, fontWeight: FontWeight.w800))),
        SegmentedButton<String>(
          segments: const [ButtonSegment(value: 'PNG', label: Text('PNG')), ButtonSegment(value: 'JPG', label: Text('JPG'))],
          selected: {_format},
          onSelectionChanged: (value) => setState(() => _format = value.first),
          showSelectedIcon: false,
          style: ButtonStyle(textStyle: const WidgetStatePropertyAll(TextStyle(fontSize: 11, fontWeight: FontWeight.w700)), padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 13, vertical: 8)), visualDensity: VisualDensity.compact),
        ),
      ]),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('给这组相纸起个名字', style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w800)),
          const SizedBox(height: 2),
          Text('每一页会自动加上编号', style: TextStyle(color: _muted, fontSize: 9)),
        ])),
      ]),
      const SizedBox(height: 7),
      TextField(
        controller: _prefixController,
        onChanged: (value) => _prefix = value,
        style: TextStyle(color: _ink, fontSize: 12),
        decoration: InputDecoration(
          hintText: '例如：海边日记',
          prefixIcon: Icon(Icons.drive_file_rename_outline_rounded, size: 19, color: _muted),
          contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
        ),
      ),
      const SizedBox(height: 5),
      Text('导出示例：${_prefixController.text.trim().isEmpty ? '相纸' : _prefixController.text.trim()}_001.${_format.toLowerCase()}', style: TextStyle(color: _muted, fontSize: 9)),
      const SizedBox(height: 12),
      if (_showExportHelp) Container(padding: const EdgeInsets.all(10), decoration: BoxDecoration(color: _accentPale, borderRadius: BorderRadius.circular(12)), child: Row(children: [Icon(Icons.lock_outline_rounded, size: 15, color: _accentDeep), const SizedBox(width: 8), Expanded(child: Text('原片保护：不加滤镜、不调色、不自动增强。', style: TextStyle(color: _muted, fontSize: 9, height: 1.4)))])),
    ]));
  }

  Widget _settingSwitch(IconData icon, String title, String subtitle, bool value, ValueChanged<bool> onChanged) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(children: [
        Container(width: 36, height: 36, decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(13)), child: Icon(icon, color: _accentDeep, size: 17)),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: TextStyle(color: _ink, fontSize: 11, fontWeight: FontWeight.w800)), Text(subtitle, style: TextStyle(color: _muted, fontSize: 9))])),
        Switch.adaptive(value: value, onChanged: onChanged, activeColor: _accent),
      ]),
    );
  }

  Widget _buildExportBar(bool wide) {
    final exportButton = SizedBox(
      height: 46,
      child: FilledButton.icon(
        onPressed: _photos.isEmpty || _exporting ? null : _exportAll,
        icon: const Icon(Icons.file_download_done_rounded, size: 18),
        label: Text(_exporting ? '正在制作相纸' : '批量导出', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
        style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: _palette.isDark ? const Color(0xFF24212D) : Colors.white, padding: const EdgeInsets.symmetric(horizontal: 18), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
      ),
    );
    final intro = Row(children: [
      Container(width: 44, height: 44, decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(15)), child: Icon(Icons.print_rounded, color: _accentDeep, size: 21)),
      const SizedBox(width: 12),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('准备好打印了吗？', style: TextStyle(color: _ink, fontWeight: FontWeight.w900, fontSize: 13)),
        Text(Platform.isAndroid ? '$_pageCount 页 · 保存到相册' : '$_pageCount 页 · 高清排版图', style: TextStyle(color: _muted, fontSize: 10)),
      ])),
    ]);
    return Container(
      padding: EdgeInsets.all(wide ? 18 : 14),
      decoration: BoxDecoration(color: _surfaceColor, borderRadius: BorderRadius.circular(22), border: Border.all(color: _line)),
      child: wide
          ? Row(children: [Expanded(child: intro), const SizedBox(width: 14), exportButton])
          : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [intro, const SizedBox(height: 13), exportButton]),
    );
  }

  Widget _buildFooter() {
    return Center(child: Text(_installedVersion, style: TextStyle(color: _muted.withOpacity(.72), fontSize: 9, letterSpacing: .2))); 
  }

  Widget _surface({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(17),
      decoration: BoxDecoration(color: _surfaceColor, borderRadius: BorderRadius.circular(23), border: Border.all(color: _line), boxShadow: [BoxShadow(color: Colors.black.withOpacity(_palette.isDark ? .12 : .035), blurRadius: 18, offset: const Offset(0, 6))]),
      child: child,
    );
  }

  Widget _sectionHeading(String title, String subtitle, IconData icon) {
    return Row(children: [
      Container(width: 37, height: 37, decoration: BoxDecoration(color: _accentSoft, borderRadius: BorderRadius.circular(13)), child: Icon(icon, color: _accentDeep, size: 18)),
      const SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: TextStyle(color: _ink, fontSize: 13, fontWeight: FontWeight.w900, letterSpacing: -.2)), const SizedBox(height: 2), Text(subtitle, style: TextStyle(fontSize: 9, color: _muted))])),
    ]);
  }

  Widget _softActionButton(IconData icon, String label, VoidCallback onPressed, {bool primary = false}) {
    return SizedBox(height: 43, child: FilledButton.tonalIcon(
      onPressed: _adding ? null : onPressed,
      icon: _adding ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : Icon(icon, size: 17),
      label: Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
      style: FilledButton.styleFrom(
        backgroundColor: primary ? _accent : _accentSoft,
        foregroundColor: primary ? (_palette.isDark ? const Color(0xFF24212D) : Colors.white) : _accentDeep,
        disabledBackgroundColor: _surfaceAlt,
        disabledForegroundColor: _muted,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        elevation: 0,
      ),
    ));
  }

  Widget _specChip(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(color: _surfaceAlt, borderRadius: BorderRadius.circular(10), border: Border.all(color: _line)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, color: _accentDeep, size: 14), const SizedBox(width: 6), Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: _ink))]),
    );
  }

}

class _MiniCameraPainter extends CustomPainter {
  const _MiniCameraPainter(this.palette);
  final StudioPalette palette;
  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 52;
    final sy = size.height / 52;
    canvas.save();
    canvas.scale(sx, sy);
    final body = RRect.fromRectAndRadius(const Rect.fromLTWH(7, 15, 38, 27), const Radius.circular(7));
    canvas.drawRRect(body, Paint()..color = const Color(0xFFFFFEFA));
    canvas.drawRRect(body, Paint()..color = palette.accentDeep.withOpacity(.65)..style = PaintingStyle.stroke..strokeWidth = 1.3);
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(12, 11, 11, 7), const Radius.circular(2)), Paint()..color = const Color(0xFFFFFEFA));
    canvas.drawCircle(const Offset(26, 29), 9, Paint()..color = palette.accent.withOpacity(.42));
    canvas.drawCircle(const Offset(26, 29), 6.5, Paint()..color = palette.accentDeep);
    canvas.drawCircle(const Offset(24, 27), 1.5, Paint()..color = Colors.white.withOpacity(.8));
    canvas.drawCircle(const Offset(38, 21), 2.3, Paint()..color = const Color(0xFFFFD98A));
    canvas.restore();
  }
  @override
  bool shouldRepaint(covariant _MiniCameraPainter oldDelegate) => oldDelegate.palette != palette;
}

class _FloatingPolaroids extends StatelessWidget {
  const _FloatingPolaroids();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 205,
      height: 125,
      child: Stack(alignment: Alignment.center, children: [
        Positioned(right: 8, top: 8, child: Transform.rotate(angle: .13, child: _miniCard(const Color(0xFFFFD9C4), const Color(0xFFF1B89D), 70, 88))),
        Positioned(left: 18, top: 17, child: Transform.rotate(angle: -.13, child: _miniCard(const Color(0xFFC6E7DF), const Color(0xFF8BC6B4), 70, 88))),
        Positioned(left: 67, top: 0, child: Transform.rotate(angle: .025, child: _miniCard(const Color(0xFFFFE9BE), const Color(0xFFE9C77D), 75, 96))),
      ]),
    );
  }

  Widget _miniCard(Color c1, Color c2, double width, double height) {
    return Container(
      width: width,
      height: height,
      padding: const EdgeInsets.fromLTRB(5, 5, 5, 17),
      decoration: BoxDecoration(color: const Color(0xFFFFFEFC), borderRadius: BorderRadius.circular(4), boxShadow: [const BoxShadow(color: Color(0x332D245E), blurRadius: 12, offset: Offset(0, 5))]),
      child: Container(decoration: BoxDecoration(borderRadius: BorderRadius.circular(2), gradient: LinearGradient(colors: [c1, c2], begin: Alignment.topLeft, end: Alignment.bottomRight)), child: const Center(child: Icon(Icons.star_rounded, color: Colors.white70, size: 22))),
    );
  }
}

class _PaperPreviewLandscapePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final back = Path()
      ..moveTo(0, size.height * .78)
      ..lineTo(size.width * .25, size.height * .30)
      ..lineTo(size.width * .48, size.height * .66)
      ..lineTo(size.width * .70, size.height * .22)
      ..lineTo(size.width, size.height * .73)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(back, Paint()..color = const Color(0xFF657A9C));
    final front = Path()
      ..moveTo(0, size.height * .78)
      ..lineTo(size.width * .28, size.height * .52)
      ..lineTo(size.width * .52, size.height * .78)
      ..lineTo(size.width * .78, size.height * .42)
      ..lineTo(size.width, size.height * .72)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(front, Paint()..color = const Color(0xFF3F526F));
  }
  @override
  bool shouldRepaint(covariant _PaperPreviewLandscapePainter oldDelegate) => false;
}

class _CanvasCutMarkPainter extends CustomPainter {
  const _CanvasCutMarkPainter({required this.cardXs, required this.color});
  final List<double> cardXs;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // Cutter-friendly registration: distinct corner L marks plus a centre
    // tick on every side. Marks sit OUTSIDE the finished print boundary.
    final paint = Paint()
      ..color = color.withOpacity(.96)
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.square
      ..style = PaintingStyle.stroke;
    final sx = size.width / _paperWidthMm;
    final sy = size.height / _paperHeightMm;
    const offset = 0.7; // clearance from the finished print edge, mm
    const arm = 2.6; // long enough to register a ruler against, mm
    const mid = 2.8;
    for (final cardX in cardXs) {
      final l = cardX * sx;
      final t = _cardTopMm * sy;
      final r = (cardX + _cardWidthMm) * sx;
      final b = (_cardTopMm + _cardHeightMm) * sy;
      final ox = offset * sx, oy = offset * sy;
      final ax = arm * sx, ay = arm * sy;
      // Four corner Ls. They indicate the exact cut line without printing
      // a continuous rule across the white Instax border.
      canvas.drawLine(Offset(l - ox - ax, t - oy), Offset(l - ox, t - oy), paint);
      canvas.drawLine(Offset(l - ox, t - oy - ay), Offset(l - ox, t - oy), paint);
      canvas.drawLine(Offset(r + ox, t - oy), Offset(r + ox + ax, t - oy), paint);
      canvas.drawLine(Offset(r + ox, t - oy - ay), Offset(r + ox, t - oy), paint);
      canvas.drawLine(Offset(l - ox - ax, b + oy), Offset(l - ox, b + oy), paint);
      canvas.drawLine(Offset(l - ox, b + oy), Offset(l - ox, b + oy + ay), paint);
      canvas.drawLine(Offset(r + ox, b + oy), Offset(r + ox + ax, b + oy), paint);
      canvas.drawLine(Offset(r + ox, b + oy), Offset(r + ox, b + oy + ay), paint);
      // Mid-edge ticks make long cuts easier to keep straight with a ruler.
      final mx = (l + r) / 2, my = (t + b) / 2;
      canvas.drawLine(Offset(mx - mid * sx / 2, t - oy), Offset(mx + mid * sx / 2, t - oy), paint);
      canvas.drawLine(Offset(mx - mid * sx / 2, b + oy), Offset(mx + mid * sx / 2, b + oy), paint);
      canvas.drawLine(Offset(l - ox, my - mid * sy / 2), Offset(l - ox, my + mid * sy / 2), paint);
      canvas.drawLine(Offset(r + ox, my - mid * sy / 2), Offset(r + ox, my + mid * sy / 2), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CanvasCutMarkPainter oldDelegate) =>
      oldDelegate.cardXs != cardXs || oldDelegate.color != color;
}

// Apply the same paper preset mapping as the Flutter ColorFilter above.
// Alpha is kept unchanged, so the photo aperture remains completely transparent.
img.Image _tintReferenceFrameForPreset(img.Image source, List<int> targetPaper) {
  const sourcePaperLuma = 228.0;
  const reliefContrast = 0.68;
  final output = img.Image(width: source.width, height: source.height, numChannels: 4);
  for (var y = 0; y < source.height; y++) {
    for (var x = 0; x < source.width; x++) {
      final pixel = source.getPixel(x, y);
      final alpha = pixel.a.round().clamp(0, 255).toInt();
      if (alpha == 0) {
        output.setPixelRgba(x, y, 0, 0, 0, 0);
        continue;
      }
      final luma = 0.299 * pixel.r + 0.587 * pixel.g + 0.114 * pixel.b;
      final delta = (luma - sourcePaperLuma) * reliefContrast;
      output.setPixelRgba(
        x, y,
        (targetPaper[0] + delta).round().clamp(0, 255).toInt(),
        (targetPaper[1] + delta).round().clamp(0, 255).toInt(),
        (targetPaper[2] + delta).round().clamp(0, 255).toInt(),
        alpha,
      );
    }
  }
  return output;
}

// Background worker. It keeps full-resolution rendering away from the UI isolate.
Uint8List _renderSheetJob(Map<String, dynamic> args) => _renderSheetJobInternal(args, null);

Uint8List _renderSheetJobInternal(Map<String, dynamic> args, _SheetRenderCache? cache) {
  final photos = (args['photos'] as List).cast<Uint8List>();
  final captions = ((args['captions'] as List?) ?? const []).cast<Uint8List?>();
  final dpi = args['dpi'] as int;
  final crop = args['crop'] as bool;
  final cropTransforms = ((args['cropTransforms'] as List?) ?? const []).map(CropTransform.fromMap).toList();
  final shadow = args['shadow'] as bool? ?? true;
  final cutMarks = args['cutMarks'] as bool;
  final centerSingle = args['centerSingle'] as bool;
  final paperPreset = (args['paperPreset'] as int?) ?? 0;
  final styleIndex = paperPreset.clamp(0, 2).toInt();
  final format = args['format'] as String;
  final referenceFrameBytes = args['referenceFrame'] as Uint8List?;
  const paperRgb = <List<int>>[
    [252, 251, 248], // Classic
    [251, 246, 238], // Cream
    [253, 253, 252], // Studio
  ];
  final selectedPaper = paperRgb[styleIndex];
  const shadowAlphas = <int>[19, 15, 22];

  int px(double mm) => math.max(1, (mm * dpi / 25.4).round()).toInt();
  final pageW = px(_paperWidthMm);
  final pageH = px(_paperHeightMm);
  final page = img.Image(width: pageW, height: pageH, numChannels: 3);
  img.fill(page, color: img.ColorRgb8(255, 255, 255));

  final cardW = px(_cardWidthMm);
  final cardH = px(_cardHeightMm);
  final photoW = px(_photoWidthMm);
  final photoH = px(_photoHeightMm);
  final photoLeft = px(_photoLeftMm);
  final photoTop = px(_photoTopMm);
  final shadowOffset = px(.22);
  final shadowRadius = math.max(1, px(.38)).toInt();
  final shadowPadding = shadowRadius * 2 + shadowOffset + 2;

  // Cache immutable paper layers for the lifetime of the export worker. The
  // image frame is tinted/resized once for the whole batch, not once per page.
  final frameKey = '$styleIndex:$dpi:${cardW}x$cardH';
  img.Image? matchedFrame = cache?.matchedFrameKey == frameKey ? cache?.matchedFrame : null;
  if (matchedFrame == null && referenceFrameBytes != null) {
    final decodedReferenceFrame = img.decodeImage(referenceFrameBytes);
    if (decodedReferenceFrame != null) {
      final tinted = _tintReferenceFrameForPreset(decodedReferenceFrame, selectedPaper);
      matchedFrame = tinted.width == cardW && tinted.height == cardH
          ? tinted
          : img.copyResize(tinted, width: cardW, height: cardH, interpolation: img.Interpolation.cubic);
      if (cache != null) {
        cache.matchedFrame = matchedFrame;
        cache.matchedFrameKey = frameKey;
      }
    }
  }

  final shadowKey = '$frameKey:$shadow';
  img.Image? blurredShadow = cache?.blurredShadowKey == shadowKey ? cache?.blurredShadow : null;
  if (shadow && blurredShadow == null) {
    final shadowLayer = img.Image(
      width: cardW + shadowPadding * 2,
      height: cardH + shadowPadding * 2,
      numChannels: 4,
    );
    img.fill(shadowLayer, color: img.ColorRgba8(0, 0, 0, 0));
    img.fillRect(
      shadowLayer,
      x1: shadowPadding + shadowOffset,
      y1: shadowPadding + shadowOffset,
      x2: shadowPadding + cardW + shadowOffset - 1,
      y2: shadowPadding + cardH + shadowOffset - 1,
      color: img.ColorRgba8(0, 0, 0, shadowAlphas[styleIndex]),
    );
    blurredShadow = img.gaussianBlur(shadowLayer, radius: shadowRadius);
    if (cache != null) {
      cache.blurredShadow = blurredShadow;
      cache.blurredShadowKey = shadowKey;
    }
  }

  for (var i = 0; i < math.min(photos.length, 2); i++) {
    final cardXmm = (photos.length == 1 && centerSingle) ? (_paperWidthMm - _cardWidthMm) / 2 : _cardXsMm[i];
    final x = px(cardXmm);
    final y = px(_cardTopMm);

    if (blurredShadow != null) {
      img.compositeImage(page, blurredShadow, dstX: x - shadowPadding, dstY: y - shadowPadding);
    }

    final card = img.Image(width: cardW, height: cardH, numChannels: 3);
    img.fill(card, color: img.ColorRgb8(selectedPaper[0], selectedPaper[1], selectedPaper[2]));
    final decoded = img.decodeImage(photos[i]);
    if (decoded != null) {
      final oriented = img.bakeOrientation(decoded);
      final transform = i < cropTransforms.length ? cropTransforms[i] : const CropTransform();
      final fitted = _fitPhoto(oriented, photoW, photoH, crop, transform);
      img.compositeImage(card, fitted.image, dstX: photoLeft + fitted.x, dstY: photoTop + fitted.y);
    }
    // Keep the original 2.8.0 frame shape and compositing order unchanged.
    if (matchedFrame != null) img.compositeImage(card, matchedFrame);
    if (i < captions.length && captions[i] != null) {
      final captionImage = img.decodeImage(captions[i]!);
      if (captionImage != null) img.compositeImage(card, captionImage, dstX: 0, dstY: px(_noteZoneTopMm));
    }
    img.compositeImage(page, card, dstX: x, dstY: y);

    if (cutMarks) {
      final cutPaintColor = img.ColorRgb8(72, 70, 67);
      final drawGuide = (int x1, int y1, int x2, int y2) => img.drawLine(
        page, x1: x1, y1: y1, x2: x2, y2: y2,
        color: cutPaintColor, thickness: math.max(2, (dpi * .35 / 25.4).round()).toInt());
      final offset = px(0.7), arm = px(2.6), mid = px(2.8);
      final l = x, t = y, r = x + cardW, b = y + cardH;
      drawGuide(l-offset-arm,t-offset,l-offset,t-offset); drawGuide(l-offset,t-offset-arm,l-offset,t-offset);
      drawGuide(r+offset,t-offset,r+offset+arm,t-offset); drawGuide(r+offset,t-offset-arm,r+offset,t-offset);
      drawGuide(l-offset-arm,b+offset,l-offset,b+offset); drawGuide(l-offset,b+offset,l-offset,b+offset+arm);
      drawGuide(r+offset,b+offset,r+offset+arm,b+offset); drawGuide(r+offset,b+offset,r+offset,b+offset+arm);
      final mx = (l+r) ~/ 2, my = (t+b) ~/ 2;
      drawGuide(mx-mid~/2,t-offset,mx+mid~/2,t-offset);
      drawGuide(mx-mid~/2,b+offset,mx+mid~/2,b+offset);
      drawGuide(l-offset,my-mid~/2,l-offset,my+mid~/2);
      drawGuide(r+offset,my-mid~/2,r+offset,my+mid~/2);
    }
  }

  if (format.toUpperCase() == 'JPG') {
    // Preserve the existing maximum-quality JPEG master, full 600-DPI dimensions
    // and 4:4:4 chroma; speed gains come from less resampling and cached layers.
    return _addJpegDpi(Uint8List.fromList(img.encodeJpg(page, quality: 100, chroma: img.JpegChroma.yuv444)), dpi);
  }
  // PNG compression level 1 is still lossless; it trades CPU time for a larger file.
  return _addPngDpi(Uint8List.fromList(img.encodePng(page, level: 1)), dpi);
}

class _SheetRenderCache {
  img.Image? matchedFrame;
  String? matchedFrameKey;
  img.Image? blurredShadow;
  String? blurredShadowKey;
}

class _SheetRenderWorker {
  _SheetRenderWorker(
    this._isolate,
    this._receivePort,
    this._errorPort,
    this._exitPort,
    this._subscription,
    this._errorSubscription,
    this._exitSubscription,
    this._sendPort,
    this._pending,
  );

  final Isolate _isolate;
  final ReceivePort _receivePort;
  final ReceivePort _errorPort;
  final ReceivePort _exitPort;
  final StreamSubscription<dynamic> _subscription;
  final StreamSubscription<dynamic> _errorSubscription;
  final StreamSubscription<dynamic> _exitSubscription;
  final SendPort _sendPort;
  final Map<int, Completer<Uint8List>> _pending;
  int _nextId = 0;
  bool _closed = false;

  static Future<_SheetRenderWorker> start() async {
    final receive = ReceivePort();
    final errors = ReceivePort();
    final exits = ReceivePort();
    final ready = Completer<SendPort>();
    final pending = <int, Completer<Uint8List>>{};
    SendPort? workerPort;
    Isolate? isolate;

    void failPending(Object error) {
      for (final item in pending.values) {
        if (!item.isCompleted) item.completeError(error);
      }
      pending.clear();
      if (!ready.isCompleted) ready.completeError(error);
    }

    final subscription = receive.listen((dynamic message) {
      if (message is SendPort) {
        workerPort = message;
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map) return;
      final id = message['id'];
      if (id is! int) return;
      final completer = pending.remove(id);
      if (completer == null || completer.isCompleted) return;
      final payload = message['bytes'];
      if (payload is TransferableTypedData) {
        completer.complete(payload.materialize().asUint8List());
      } else {
        completer.completeError(StateError((message['error'] ?? '后台相纸渲染失败').toString()));
      }
    });
    final errorSubscription = errors.listen((dynamic message) {
      final details = message is List && message.isNotEmpty ? message.first : message;
      failPending(StateError('后台渲染线程异常：$details'));
    });
    final exitSubscription = exits.listen((dynamic _) {
      failPending(StateError('后台渲染线程意外退出'));
    });

    try {
      final spawned = await Isolate.spawn(
        _sheetRenderWorkerEntry,
        receive.sendPort,
        errorsAreFatal: true,
        onError: errors.sendPort,
        onExit: exits.sendPort,
      );
      isolate = spawned;
      final port = await ready.future.timeout(const Duration(seconds: 12));
      return _SheetRenderWorker(
        spawned, receive, errors, exits, subscription,
        errorSubscription, exitSubscription, port, pending,
      );
    } catch (_) {
      isolate?.kill(priority: Isolate.immediate);
      for (final item in pending.values) {
        if (!item.isCompleted) item.completeError(StateError('后台渲染线程启动失败'));
      }
      await subscription.cancel();
      await errorSubscription.cancel();
      await exitSubscription.cancel();
      receive.close();
      errors.close();
      exits.close();
      if (workerPort != null) workerPort!.send(<String, Object>{'close': true});
      rethrow;
    }
  }

  Future<Uint8List> render(Map<String, dynamic> args) {
    if (_closed) return Future<Uint8List>.error(StateError('后台渲染线程已关闭'));
    final id = ++_nextId;
    final completer = Completer<Uint8List>();
    _pending[id] = completer;
    _sendPort.send(<String, Object?>{'id': id, 'args': args});
    return completer.future.timeout(
      const Duration(minutes: 4),
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('后台相纸渲染超时，正在切换备用渲染方式');
      },
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _sendPort.send(<String, Object>{'close': true});
    for (final item in _pending.values) {
      if (!item.isCompleted) item.completeError(StateError('导出已结束'));
    }
    _pending.clear();
    await _subscription.cancel();
    await _errorSubscription.cancel();
    await _exitSubscription.cancel();
    _receivePort.close();
    _errorPort.close();
    _exitPort.close();
    _isolate.kill(priority: Isolate.immediate);
  }
}

void _sheetRenderWorkerEntry(SendPort mainPort) {
  final inbox = ReceivePort();
  final cache = _SheetRenderCache();
  mainPort.send(inbox.sendPort);
  inbox.listen((dynamic message) {
    if (message is! Map) return;
    if (message['close'] == true) {
      inbox.close();
      return;
    }
    final id = message['id'];
    final sourceArgs = message['args'];
    if (id is! int || sourceArgs is! Map) return;
    try {
      final args = Map<String, dynamic>.from(sourceArgs);
      Uint8List materialize(dynamic value) {
        if (value is TransferableTypedData) return value.materialize().asUint8List();
        if (value is Uint8List) return value;
        throw const FormatException('导出输入数据格式错误');
      }
      args['photos'] = (args['photos'] as List).map(materialize).toList();
      args['captions'] = ((args['captions'] as List?) ?? const <dynamic>[])
          .map((value) => value == null ? null : materialize(value)).toList();
      final ref = args['referenceFrame'];
      if (ref != null) args['referenceFrame'] = materialize(ref);
      final output = _renderSheetJobInternal(args, cache);
      mainPort.send(<String, Object>{
        'id': id,
        'bytes': TransferableTypedData.fromList(<Uint8List>[output]),
      });
    } catch (error) {
      mainPort.send(<String, Object>{'id': id, 'error': error.toString()});
    }
  });
}

class _FittedPhoto {
  const _FittedPhoto(this.image, this.x, this.y);
  final img.Image image;
  final int x;
  final int y;
}

img.Interpolation _photoResamplingForScale(double scale) =>
    scale < 1.0 ? img.Interpolation.average : img.Interpolation.cubic;

_FittedPhoto _fitPhoto(img.Image source, int width, int height, bool crop, [CropTransform transform = const CropTransform()]) {
  if (crop) {
    final scale = math.max(width / source.width, height / source.height) * transform.zoom.clamp(1.0, 5.0);
    final resizedW = math.max(width, (source.width * scale).ceil()).toInt();
    final resizedH = math.max(height, (source.height * scale).ceil()).toInt();
    final resized = img.copyResize(
      source,
      width: resizedW,
      height: resizedH,
      interpolation: _photoResamplingForScale(scale),
      linearBlend: scale < 1.0,
    );
    final centeredLeft = (resized.width - width) / 2;
    final centeredTop = (resized.height - height) / 2;
    final left = (centeredLeft - transform.offsetX * width).round().clamp(0, resized.width - width).toInt();
    final top = (centeredTop - transform.offsetY * height).round().clamp(0, resized.height - height).toInt();
    return _FittedPhoto(img.copyCrop(resized, x: left, y: top, width: width, height: height), 0, 0);
  }
  final scale = math.min(width / source.width, height / source.height);
  final resizedW = math.max(1, (source.width * scale).round()).toInt();
  final resizedH = math.max(1, (source.height * scale).round()).toInt();
  final resized = img.copyResize(
    source,
    width: resizedW,
    height: resizedH,
    interpolation: _photoResamplingForScale(scale),
    linearBlend: scale < 1.0,
  );
  final canvas = img.Image(width: width, height: height, numChannels: 3);
  img.fill(canvas, color: img.ColorRgb8(242, 241, 237));
  final x = (width - resized.width) ~/ 2;
  final y = (height - resized.height) ~/ 2;
  img.compositeImage(canvas, resized, dstX: x, dstY: y);
  return _FittedPhoto(canvas, 0, 0);
}

Uint8List _addPngDpi(Uint8List source, int dpi) {
  if (source.length < 33 || source[0] != 137 || source[1] != 80) return source;
  final builder = BytesBuilder(copy: false);
  builder.add(source.sublist(0, 8));
  var offset = 8;
  var inserted = false;
  while (offset + 12 <= source.length) {
    final data = ByteData.sublistView(source, offset, offset + 4);
    final length = data.getUint32(0, Endian.big);
    final end = offset + 12 + length;
    if (end > source.length) break;
    builder.add(source.sublist(offset, end));
    final type = String.fromCharCodes(source.sublist(offset + 4, offset + 8));
    if (type == 'IHDR' && !inserted) {
      final ppm = (dpi / 0.0254).round();
      final phys = Uint8List(9);
      final bd = ByteData.sublistView(phys);
      bd.setUint32(0, ppm, Endian.big);
      bd.setUint32(4, ppm, Endian.big);
      phys[8] = 1;
      final chunkType = asciiBytes('pHYs');
      final crcInput = Uint8List.fromList([...chunkType, ...phys]);
      final chunk = BytesBuilder(copy: false);
      final len = ByteData(4)..setUint32(0, 9, Endian.big);
      chunk.add(len.buffer.asUint8List());
      chunk.add(chunkType);
      chunk.add(phys);
      final crc = ByteData(4)..setUint32(0, _crc32(crcInput), Endian.big);
      chunk.add(crc.buffer.asUint8List());
      builder.add(chunk.takeBytes());
      inserted = true;
    }
    offset = end;
    if (type == 'IEND') break;
  }
  if (offset < source.length) builder.add(source.sublist(offset));
  return builder.takeBytes();
}

Uint8List _addJpegDpi(Uint8List source, int dpi) {
  final result = Uint8List.fromList(source);
  if (result.length > 18 && result[0] == 0xFF && result[1] == 0xD8 && result[2] == 0xFF && result[3] == 0xE0) {
    final isJfif = result[6] == 0x4A && result[7] == 0x46 && result[8] == 0x49 && result[9] == 0x46 && result[10] == 0;
    if (isJfif) {
      result[13] = 1;
      result[14] = (dpi >> 8) & 0xFF;
      result[15] = dpi & 0xFF;
      result[16] = (dpi >> 8) & 0xFF;
      result[17] = dpi & 0xFF;
    }
  }
  return result;
}

List<int> asciiBytes(String value) => value.codeUnits;

int _crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
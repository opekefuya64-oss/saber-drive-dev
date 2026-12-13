import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:archive/archive_io.dart'
    show InputFileStream, InputStream, ZipDirectory, ZipFileHeader, getCrc32;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';

export 'package:saber/data/note_storage/note_source_limits.dart'
    show maxSourceBytes;

/// Restore only the format emitted by writeSnapshotSba. No entry name is
/// used for a filesystem write, and the generic ZIP extractor never runs.
/// The caller owns an empty private staging directory and cleans it on error.
Future<List<File>> readSnapshotSba(
  File archive,
  Directory destination, {
  required String expectedDigest,
}) {
  return unpackLocalArchive(archive, destination).then((contents) {
    if (contents.digest != expectedDigest) {
      throw const FormatException('Source group digest mismatch');
    }
    return contents.files;
  });
}

/// An explicitly chosen offline file has no trusted external digest. This
/// still checks structure, expansion bounds, every CRC and every member hash.
/// Drive restores always use [readSnapshotSba] with a verified receipt.
Future<({List<File> files, String digest})> unpackLocalArchive(
  File archive,
  Directory destination,
) {
  final zipPath = archive.path;
  final root = destination.path;
  return Isolate.run(() => _unpack(zipPath, root));
}

const _invalid = FormatException('Invalid or unsupported Saber archive');

Future<({List<File> files, String digest})> _unpack(
  String path,
  String root,
) async {
  final input = InputFileStream(path);
  try {
    // The writer emits classic, single-disk ZIP with no archive comment.
    // Bound the parser's own allocations before ZipDirectory reads entries.
    // InputFileStream.length is the *remaining* length, not the file size.
    final length = input.length;
    checkSourceLength(length);
    input.setPosition(length - 22);
    if (input.readUint32() != ZipDirectory.eocdSignature ||
        input.readUint32() != 0)
      throw _invalid;
    final count = input.readUint16();
    if (count < 1 || count > maxSourceMembers || count != input.readUint16())
      throw _invalid;
    final directorySize = input.readUint32();
    final offset = input.readUint32();
    if (directorySize < 46 * count ||
        directorySize > 128 * count ||
        offset + directorySize != length - 22 ||
        input.readUint16() != 0)
      throw _invalid;
    input.setPosition(0);
    final directory = ZipDirectory()..read(input);
    final headers = directory.fileHeaders;
    if (directory.numberOfThisDisk != 0 ||
        directory.diskWithTheStartOfTheCentralDirectory != 0 ||
        headers.isEmpty ||
        headers.length > maxSourceMembers ||
        headers.length != directory.totalCentralDirectoryEntries ||
        headers.length != directory.totalCentralDirectoryEntriesOnThisDisk ||
        directory.centralDirectorySize != directorySize ||
        directory.centralDirectoryOffset != offset ||
        directory.filePosition != length - 22)
      throw _invalid;

    final sorted = <int, ZipFileHeader>{};
    var total = 0;
    var nextOffset = 0;
    for (final entry in headers) {
      final name = entry.filename;
      final match = RegExp(r'^main\.sbn2(?:\.(0|[1-9][0-9]{0,3}))?$')
          .firstMatch(name);
      if (match == null || match.end != name.length) throw _invalid;
      final number = match[1] == null ? 0 : int.parse(match[1]!) + 1;
      final member = entry.file;
      final size = entry.uncompressedSize;
      final mode = entry.externalFileAttributes >> 16 & 0xf000;
      total += size;
      if (member == null ||
          member.filename != name ||
          entry.diskNumberStart != 0 ||
          (mode != 0 && mode != 0x8000) ||
          (entry.generalPurposeBitFlag | member.flags) & 1 != 0 ||
          sorted.containsKey(number) ||
          number >= headers.length ||
          entry.localHeaderOffset != nextOffset ||
          member.flags != entry.generalPurposeBitFlag ||
          member.crc32 != entry.crc32 ||
          member.extraField?.isNotEmpty == true ||
          entry.extraField?.isNotEmpty == true ||
          entry.localHeaderOffset >= directory.centralDirectoryOffset ||
          (entry.compressionMethod != 0 && entry.compressionMethod != 8) ||
          entry.compressedSize <= 0 ||
          entry.compressedSize > length ||
          size <= 0 ||
          size > maxSourceBytes ||
          total > maxSourceBytes ||
          (number == 0 && size > maxSourceBodyBytes) ||
          (entry.compressionMethod == 0 && entry.compressedSize != size))
        throw _invalid;
      sorted[number] = entry;
      nextOffset += 30 + name.length + entry.compressedSize;
    }
    if (nextOffset != offset) throw _invalid;
    final files = <File>[];
    final parts = <SnapshotPart>[];
    for (int i = 0; i < headers.length; i++) {
      final entry = sorted[i]!;
      final raw = entry.file!.getStream(decompress: false);
      final compressed = entry.compressionMethod == 8;
      if (raw.length != entry.compressedSize) throw _invalid;
      final target = File(p.join(root, 'part-$i'));
      await target.create(exclusive: true);
      final out = await target.open(mode: FileMode.writeOnly);
      try {
        final source = _chunks(raw, compressed ? 4096 : 128 * 1024);
        final decoded = compressed
            ? ZLibDecoder(raw: true).bind(source)
            : source;
        var crc = 0;
        var length = 0;
        final stream = decoded.asyncMap((chunk) async {
          length += chunk.length;
          if (length > entry.uncompressedSize) throw _invalid;
          crc = getCrc32(chunk, crc);
          await out.writeFrom(chunk);
          return chunk;
        });
        final hash = await sha256.bind(stream).first;
        parts.add((digest: hash.toString(), length: length));
        if (length != entry.uncompressedSize || crc != entry.crc32)
          throw _invalid;
        await out.flush();
      } finally {
        await out.close();
      }
      files.add(target);
    }
    return (files: files, digest: NoteSnapshot.groupDigest(parts));
  } finally {
    input.closeSync();
  }
}

Stream<List<int>> _chunks(InputStream raw, int chunkSize) async* {
  while (!raw.isEOS) {
    final bytes = raw.readBytes(min(chunkSize, raw.length)).toUint8List();
    if (bytes.isEmpty) throw _invalid;
    yield bytes;
  }
}

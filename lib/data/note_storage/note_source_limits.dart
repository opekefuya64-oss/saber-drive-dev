import 'package:saber/data/note_storage/note_file_group_store.dart';

// One envelope for both ends. Keep the existing restore limits, including
// classic ZIP headers in the transferred length and expanded member lengths.
const maxSourceBytes = 2 * 1024 * 1024 * 1024;
const maxSourceBodyBytes = 128 * 1024 * 1024;
const maxSourceMembers = 8192;
const maxCompressedBodyBytes = 1024 * 1024;

String sourceMemberName(int i) => i == 0 ? 'main.sbn2' : 'main.sbn2.${i - 1}';

void checkSourceLength(int bytes) {
  if (bytes < 22 || bytes > maxSourceBytes) {
    throw const FormatException('Unsupported source archive length');
  }
}

void checkSourceMembers(List<SnapshotPart> members) {
  if (members.isEmpty ||
      members.length > maxSourceMembers ||
      members.first.length > maxSourceBodyBytes) {
    throw const FormatException('Unsupported source group');
  }
  var expanded = 0;
  var minimum = 22; // Single disk ZIP end record, no comment.
  for (final (i, member) in members.indexed) {
    expanded += member.length;
    if (member.length <= 0 || expanded > maxSourceBytes) {
      throw const FormatException('Invalid source member length');
    }
    // Two ASCII filenames plus the local and central directory records.
    // Attachments and large bodies are stored without recompression.
    minimum += 30 + 46 + 2 * sourceMemberName(i).length;
    minimum += i == 0 && member.length <= maxCompressedBodyBytes
        ? 1
        : member.length;
  }
  checkSourceLength(minimum);
}

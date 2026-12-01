import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport_alarm/transit/services/download_progress.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('zip_check_'));
  tearDown(() => dir.delete(recursive: true));

  // A real empty zip: just the 22-byte end-of-central-directory record.
  final emptyZip = [0x50, 0x4B, 0x05, 0x06, ...List.filled(18, 0)];

  Future<File> write(List<int> bytes) async {
    final file = File('${dir.path}/test.zip');
    await file.writeAsBytes(bytes);
    return file;
  }

  test('a complete zip passes', () async {
    expect(await isCompleteZip(await write([...List.filled(1000, 7), ...emptyZip])), isTrue);
  });

  test('a zip with a comment after the record passes', () async {
    final comment = List.filled(300, 0x41);
    final record = [...emptyZip.sublist(0, 20), comment.length & 0xFF, comment.length >> 8];
    expect(await isCompleteZip(await write([...List.filled(1000, 7), ...record, ...comment])), isTrue);
  });

  test('a download cut short fails', () async {
    expect(await isCompleteZip(await write([0x50, 0x4B, 0x03, 0x04, ...List.filled(5000, 7)])), isFalse);
  });

  test('a tiny file fails', () async {
    expect(await isCompleteZip(await write([0x50, 0x4B])), isFalse);
  });
}

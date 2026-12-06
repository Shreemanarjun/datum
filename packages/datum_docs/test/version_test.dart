import 'dart:io';

import 'package:datum_docs/datum_version.dart';
import 'package:test/test.dart';

void main() {
  test('the site takes the datum version from the pubspec; no file of the site writes it out', () {
    expect(datumVersion, matches(RegExp(r'^\d+\.\d+\.\d+')));
    final sources = Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'));
    expect(sources, isNotEmpty);
    for (final file in sources) {
      expect(file.readAsStringSync(), isNot(contains(datumVersion)), reason: '${file.path} hard-codes the version');
    }
  });

  test('every datum package version written in the content is the current one', () {
    final pages = Directory('content').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.md'));
    final written = [
      for (final page in pages)
        for (final match in RegExp(r'\bdatum\w*: \^(\S+)').allMatches(page.readAsStringSync())) (page.path, match[1]),
    ];
    expect(written, isNotEmpty);
    expect(written.where((w) => w.$2 != datumVersion), isEmpty);
  });
}

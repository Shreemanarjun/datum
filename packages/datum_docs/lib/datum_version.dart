import 'dart:io';

/// The datum version the site documents, read from the package's pubspec
/// when the site is built. Server only: it uses `dart:io`.
final String datumVersion = RegExp(r'^version:\s*(\S+)', multiLine: true).firstMatch(File('../datum/pubspec.yaml').readAsStringSync())!.group(1)!;

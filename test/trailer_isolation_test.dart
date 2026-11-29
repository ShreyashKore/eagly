import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Trailer mode's stand-in devices must never reach the app users download.
/// Release builds compile `lib/main.dart`; Dart leaves out code nothing there
/// reaches, so the fakes stay out as long as only `lib/main_trailer.dart`
/// imports them. These checks hold that line; the release workflow also
/// searches the built app for `trailerMarker` as a last check.
void main() {
  final libFiles = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .toList();

  bool isTrailerCode(String path) {
    final p = path.replaceAll(r'\', '/');
    return p.startsWith('lib/trailer/') || p == 'lib/main_trailer.dart';
  }

  test('only lib/main_trailer.dart imports lib/trailer/', () {
    // Each whole directive, conditional URIs included, up to its `;`.
    final directive = RegExp(
      r'^\s*(?:import|export|part)\b[^;]*;',
      multiLine: true,
    );
    final trailerUri = RegExp(r'''['"][^'"]*(?:trailer/|main_trailer\.dart)''');
    final offenders = [
      for (final file in libFiles)
        if (!isTrailerCode(file.path) &&
            directive
                .allMatches(file.readAsStringSync())
                .any((d) => trailerUri.hasMatch(d[0]!)))
          file.path,
    ];
    expect(offenders, isEmpty, reason: 'These reach the shipped app.');
  });

  test('only lib/main_trailer.dart sets the trailer hooks', () {
    final assignment = RegExp(
      r'(ServiceOverrides\.\w+|LogController\.onCreated)\s*\??=[^=]',
    );
    final offenders = [
      for (final file in libFiles)
        if (file.path.replaceAll(r'\', '/') != 'lib/main_trailer.dart' &&
            assignment.hasMatch(file.readAsStringSync()))
          file.path,
    ];
    expect(offenders, isEmpty);
  });

  test('the release workflow checks the built app for the marker', () {
    final workflow = File('.github/workflows/release.yml').readAsStringSync();
    final marker = RegExp(
      r"const trailerMarker = '([^']+)'",
    ).firstMatch(File('lib/trailer/trailer_marker.dart').readAsStringSync())!;
    expect(workflow, contains(marker.group(1)));
  });
}

// Evaluates an exported TestBundle zip against `docs/runs/sheets/pose-androidxr.md`
// §10 and §11.6 and prints a single markdown verdict table. Run it from
// packages/wmr_tracking:
//
//   dart run tool/bundle_verdict_report.dart --bundle path/to/wmr-ext.zip
//
// Exit 0 means all computable rows pass, 1 means at least one computable row
// failed, 2 means the bundle could not be read, and 3 means at least one
// computable row is missing (with none failing).
import 'dart:convert';
import 'dart:io';

import 'src/bundle_verdict_report.dart';

const String _usage =
    'usage: dart run tool/bundle_verdict_report.dart --bundle <zip>';

void main(List<String> args) {
  String? bundlePath;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--bundle' && i + 1 < args.length) {
      bundlePath = args[++i];
    } else if (arg.startsWith('--bundle=')) {
      bundlePath = arg.substring('--bundle='.length);
    } else if (arg == '--help' || arg == '-h') {
      stdout.writeln(_usage);
      return;
    } else {
      _fail('unknown argument: $arg', 2);
      return;
    }
  }
  if (bundlePath == null || bundlePath.isEmpty) {
    _fail(_usage, 2);
    return;
  }

  final BundleVerdictReport report;
  try {
    report = evaluateTestBundle(File(bundlePath));
  } on BundleReportException catch (error) {
    _fail(error.message, 2);
    return;
  }

  stdout.write(report.toMarkdown());
  exitCode = report.exitCode;
}

void _fail(String message, int code) {
  stderr.writeln(jsonEncode({'error': message}));
  exitCode = code;
}

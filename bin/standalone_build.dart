import 'dart:io';

import 'package:args/args.dart';

import '../lib/src/squadron_build_hook.dart';

void main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('concurrency',
        abbr: 'c',
        defaultsTo: '2',
        help: 'Number of concurrent compilation tasks.')
    ..addFlag('force',
        abbr: 'f',
        defaultsTo: false,
        help: 'Force compilation even if targets are up-to-date.')
    ..addFlag('dry-run',
        abbr: 'd',
        defaultsTo: false,
        help: 'Resolve targets and check status without compiling.')
    ..addFlag('full-details',
        abbr: 'v',
        defaultsTo: false,
        help: 'Show detailed discrepancy reports and diagnostics.')
    ..addFlag('help',
        abbr: 'h', negatable: false, help: 'Show usage information.');

  ArgResults argResults;
  try {
    argResults = parser.parse(args);
  } catch (e) {
    print('Error: $e');
    print(
        'Usage: dart run squadron_build_hook:standalone_build [options] [directory]');
    print(parser.usage);
    exit(-1);
  }

  if (argResults['help'] == true) {
    print(
        'Usage: dart run squadron_build_hook:standalone_build [options] [directory]');
    print(parser.usage);
    exit(0);
  }

  final concurrency = int.tryParse(argResults['concurrency'] as String) ?? 2;
  final force = argResults['force'] as bool;
  final dryRun = argResults['dry-run'] as bool;
  final fullDetails = argResults['full-details'] as bool;

  final runMode =
      dryRun ? RunMode.dryRun : (force ? RunMode.force : RunMode.normal);
  final reportMode = fullDetails ? ReportMode.fullDetails : ReportMode.normal;

  final rest = argResults.rest;
  final targetPath = rest.isNotEmpty ? rest.first : '.';

  final targetDir = Directory(targetPath);
  if (!targetDir.existsSync()) {
    print('Directory "${targetDir.path}" not found.');
    exit(-1);
  }

  final initialDir = Directory.current;
  try {
    Directory.current = targetDir;
    final result = await runStandalone(
      concurrency: concurrency,
      runMode: runMode,
      reportMode: reportMode,
      force: force,
    );
    if (!result.success) {
      exitCode = 1;
    }
  } finally {
    Directory.current = initialDir;
  }
}

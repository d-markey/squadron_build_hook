import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:cancelation_token/cancelation_token.dart';
import 'package:squadron_build_hook/squadron_build_hook.dart';

void main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('concurrency',
        abbr: 'c',
        defaultsTo: '2',
        help: 'Number of concurrent compilation tasks.')
    ..addOption('slug',
        abbr: 's',
        help:
            'Manifest slug discriminator (e.g. prod loads squadron.manifest.prod.yaml).')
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
    if (argResults['help'] == true) printUsage(parser);
  } catch (e) {
    printUsage(parser, e);
  }

  final concurrency = int.tryParse(argResults['concurrency'] as String) ?? 2;
  final manifestSlug = argResults['slug'] as String?;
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
  final logger = getLogger(tag: 'HOOK');

  StreamSubscription<ProcessSignal>? sigintSub;
  StreamSubscription<ProcessSignal>? sigtermSub;

  try {
    final token = CancelableToken();
    token.onCanceled.then((ex) => logger.log('Cancelling build hook...'));

    sigintSub = ProcessSignal.sigint.watch().listen(
          (_) => token.cancel(CanceledException('Received SIGINT')),
          onError: (_) {},
        );

    if (!Platform.isWindows) {
      sigtermSub = ProcessSignal.sigterm.watch().listen(
            (_) => token.cancel(CanceledException('Received SIGTERM')),
            onError: (_) {},
          );
    }

    Directory.current = targetDir;
    final result = await runStandalone(
      concurrency: concurrency,
      runMode: runMode,
      reportMode: reportMode,
      force: force,
      manifestSlug: manifestSlug,
      token: token,
      logger: logger,
    );
    if (!result.success) {
      exitCode = 1;
    }
  } on CanceledException catch (ex) {
    logger.log('Build hook cancelled: ${ex.message}.');
  } finally {
    sigintSub?.cancel();
    sigtermSub?.cancel();
    Directory.current = initialDir;
  }
}

Never printUsage(ArgParser parser, [Object? error]) {
  if (error != null) print('Error: $error');
  print(
    'Usage: dart run squadron_build_hook:standalone_build [options] [directory]',
  );
  print(parser.usage);
  exit((error == null) ? 0 : -1);
}

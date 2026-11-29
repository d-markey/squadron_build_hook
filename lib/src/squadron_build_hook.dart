import 'dart:io';

import 'package:cancelation_token/cancelation_token.dart';
import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as path;
import 'package:synchronize/synchronize.dart';

import 'backends/compiler_registry.dart';
import 'build_cache.dart';
import 'compiler.dart';
import 'dart_file_analysis.dart';
import 'heuristics/heuristics.dart';
import 'manifest.dart';
import 'utils.dart';

enum RunMode {
  normal,
  force,
  dryRun,
}

enum ReportMode {
  normal,
  fullDetails,
}

class StandaloneBuildResult {
  const StandaloneBuildResult({
    required this.workersLoaded,
    required this.totalTargets,
    required this.compiledTargets,
    required this.skippedTargets,
    required this.failedTargets,
    required this.workersNotCompiled,
  });

  final int workersLoaded;
  final int totalTargets;
  final int compiledTargets;
  final int skippedTargets;
  final int failedTargets;
  final List<String> workersNotCompiled;

  bool get success =>
      workersLoaded > 0 && workersNotCompiled.isEmpty && failedTargets == 0;
}

class WorkerResolutionResult {
  const WorkerResolutionResult({
    required this.associatedTargetsCount,
    required this.targetsToCompile,
    required this.hasAmbiguity,
    this.ambiguityMessage,
  });

  final int associatedTargetsCount;
  final List<CompilationTarget> targetsToCompile;
  final bool hasAmbiguity;
  final String? ambiguityMessage;
}

Future<void> _logOutOfDateReasons(
  BuildLogger logger,
  BuildCache cache,
  CompilationTarget target,
  String projectRoot,
  ReportMode reportMode,
) async {
  final reasons = await cache.getOutOfDateReasons(
    target,
    projectRoot: projectRoot,
    onlyFirst: reportMode == ReportMode.normal,
  );
  for (final r in reasons) {
    logger.log(
        reportMode == ReportMode.fullDetails ? '    - $r' : '    - Reason: $r');
  }
}

Future<StandaloneBuildResult> runStandalone({
  int concurrency = 2,
  RunMode runMode = RunMode.normal,
  ReportMode reportMode = ReportMode.normal,
  bool force = false,
  String? manifestSlug,
  BuildLogger? logger,
  CompilerRegistry? registry,
  CancelationToken? token,
}) async {
  final effectiveRunMode = force ? RunMode.force : runMode;
  final mainLogger = logger ?? getLogger();
  mainLogger.log(
      'Build hook started at ${DateTime.now()} -- force = $force, concurrency = $concurrency...');

  final pckRoot = await SquadronManifest.findPackageRoot();
  final manifest = await SquadronManifest.load(pckRoot, manifestSlug);
  if (manifest == null) {
    mainLogger.log('No squadron.manifest[.yaml] found in $pckRoot');
    return const StandaloneBuildResult(
      workersLoaded: 0,
      totalTargets: 0,
      compiledTargets: 0,
      skippedTargets: 0,
      failedTargets: 0,
      workersNotCompiled: [],
    );
  }

  mainLogger.log(
      'Loaded ${manifest.workers.length} workers from ${path.basename(manifest.manifestFile.path)}.');

  final cache = await BuildCache.load(pckRoot, token, manifestSlug);
  final analyzer = DartFileAnalyzer();
  final compiler =
      WorkerCompiler(projectRoot: pckRoot, registry: registry, token: token);
  final semaphore = Semaphore(concurrency, maxCount: concurrency);

  int totalAssociatedTargets = 0;
  int totalSkippedTargets = 0;
  int totalCompiledTargets = 0;
  int totalFailedTargets = 0;
  int totalDryRunPendingTargets = 0;
  final notCompiledWorkers = <String>[];

  Future<void> processWorker(WorkerDefinition worker) async {
    await token?.refreshAndThrowIfCanceled();

    final workerLogger =
        getLogger(tag: path.basename(worker.source), log: mainLogger.log);

    final resolution = await _resolveWorkerTargets(
      worker,
      projectRoot: pckRoot,
      manifestOutputs: manifest.outputs,
      logger: workerLogger,
      analyzer: analyzer,
      registry: registry,
      reportMode: reportMode,
      throwOnAmbiguity: false,
    );

    totalAssociatedTargets += resolution.associatedTargetsCount;

    int workerSuccessfulCount = 0;
    bool compilationFailed = false;

    if (!resolution.hasAmbiguity) {
      for (final target in resolution.targetsToCompile) {
        final isUpToDate =
            await cache.isTargetUpToDate(target, projectRoot: pckRoot);

        if (effectiveRunMode == RunMode.normal && isUpToDate) {
          totalSkippedTargets++;
          workerSuccessfulCount++;
          workerLogger.log(
              'Standalone: Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date (skipped)');
          continue;
        }

        if (effectiveRunMode == RunMode.dryRun) {
          workerSuccessfulCount++;
          if (isUpToDate) {
            totalSkippedTargets++;
            workerLogger.log(
                '[Dry-run] Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date');
          } else {
            totalDryRunPendingTargets++;
            workerLogger.log(
                '[Dry-run] Would compile [${target.compiler}] ${target.source} -> ${target.output}');
            await _logOutOfDateReasons(
                workerLogger, cache, target, pckRoot, reportMode);
          }
          continue;
        }

        if (effectiveRunMode == RunMode.force && isUpToDate) {
          workerLogger.log(
              'Standalone: Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date (forced recompile)');
        } else if (!isUpToDate) {
          await _logOutOfDateReasons(
              workerLogger, cache, target, pckRoot, reportMode);
        }

        final lock = await semaphore.enter();
        try {
          workerLogger.log(
              'Standalone: Compiling [${target.compiler}] ${target.source} -> ${target.output}');
          final result = await compiler.compile(
            compiler: target.compiler,
            source: target.source,
            output: target.output,
            defines: target.defines,
            optimizationLevel: target.optimizationLevel,
            logger: workerLogger,
          );
          if (result.exitCode != 0) {
            compilationFailed = true;
            totalFailedTargets++;
            workerLogger.log(
                'Standalone: Failed to compile [${target.compiler}] ${target.source} with exit code ${result.exitCode}');
          } else {
            workerSuccessfulCount++;
            totalCompiledTargets++;
            workerLogger.log(
                'Standalone: Target produced ${result.dependencies.length} dependencies');
            final targetDeps = <String>{};
            if (result.dependencies.isNotEmpty) {
              for (final dep in result.dependencies) {
                _registerDependencyUri(dep, targetDeps);
              }
            } else {
              await _registerSourceDependencies(
                target.source,
                projectRoot: pckRoot,
                dependencies: targetDeps,
                analyzer: analyzer,
              );
            }
            await cache.updateTarget(
              target,
              projectRoot: pckRoot,
              dependencies: targetDeps.toList(),
            );
          }
        } catch (e) {
          compilationFailed = true;
          totalFailedTargets++;
          workerLogger.log(
              'Standalone: Error compiling [${target.compiler}] ${target.source}: $e');
        } finally {
          lock.release();
        }
      }
    } else {
      workerLogger.log(
          'Standalone: Skipping worker ${worker.name} due to ambiguity: ${resolution.ambiguityMessage}');
    }

    final isCompiled = !resolution.hasAmbiguity &&
        !compilationFailed &&
        resolution.associatedTargetsCount > 0 &&
        workerSuccessfulCount == resolution.associatedTargetsCount;

    if (!isCompiled) {
      notCompiledWorkers.add(worker.name);
    }
  }

  await Future.wait(manifest.workers.map(processWorker));

  if (effectiveRunMode != RunMode.dryRun) {
    await cache.save(pckRoot, manifestSlug);
  }

  mainLogger.log('Standalone build summary:');
  mainLogger.log('  * Workers loaded: ${manifest.workers.length}');
  mainLogger.log('  * Total associated targets: $totalAssociatedTargets');
  mainLogger.log('  * Targets up-to-date: $totalSkippedTargets');
  mainLogger.log('  * Targets compiled: $totalCompiledTargets');
  if (totalFailedTargets > 0) {
    mainLogger.log('  * Targets failed: $totalFailedTargets');
  }
  if (effectiveRunMode == RunMode.dryRun) {
    mainLogger.log(
        '  * Targets pending compilation (dry-run): $totalDryRunPendingTargets');
  }
  if (notCompiledWorkers.isNotEmpty) {
    mainLogger.log('  * Workers not compiled (${notCompiledWorkers.length}):');
    for (final name in notCompiledWorkers) {
      mainLogger.log('    - $name');
    }
  } else if (totalFailedTargets == 0) {
    mainLogger.log('Standalone build completed successfully.');
  }

  return StandaloneBuildResult(
    workersLoaded: manifest.workers.length,
    totalTargets: totalAssociatedTargets,
    compiledTargets: totalCompiledTargets,
    skippedTargets: totalSkippedTargets,
    failedTargets: totalFailedTargets,
    workersNotCompiled: notCompiledWorkers,
  );
}

Future<void> runSquadronBuildHook(
  List<String> args, {
  int concurrency = 2,
  RunMode runMode = RunMode.normal,
  ReportMode reportMode = ReportMode.normal,
  bool force = false,
  String? manifestSlug,
  BuildLogger? logger,
  CompilerRegistry? registry,
  CancelationToken? token,
}) async {
  final effectiveRunMode = force ? RunMode.force : runMode;
  await build(args, (input, output) async {
    final reportLines = <String>[];
    final baseLogger = logger ?? getLogger();
    final BuildLogger mainLogger = (
      log: (msg) {
        baseLogger.log(msg);
        reportLines.add(msg);
      },
      logAndThrow: (msg) {
        reportLines.add(msg);
        baseLogger.logAndThrow(msg);
      },
    );

    try {
      mainLogger.log('Build hook started at ${DateTime.now()}...');

      final pckRoot = File(input.packageRoot.toFilePath()).absolute.path;
      final manifest = await SquadronManifest.load(pckRoot, manifestSlug);
      if (manifest == null) {
        mainLogger.log('No squadron.manifest[.yaml] found in $pckRoot');
        return;
      }

      output.dependencies.add(input.packageRoot.resolve('pubspec.lock'));
      output.dependencies
          .add(input.packageRoot.resolve('.dart_tool/package_config.json'));
      output.dependencies.add(manifest.manifestFile.uri);

      mainLogger.log(
          'Loaded ${manifest.workers.length} workers from ${path.basename(manifest.manifestFile.path)}.');

      final cache = await BuildCache.load(pckRoot, token, manifestSlug);
      final analyzer = DartFileAnalyzer();
      final dependencies = <String>{};
      final compiler = WorkerCompiler(
          projectRoot: pckRoot, registry: registry, token: token);
      final semaphore = Semaphore(concurrency, maxCount: concurrency);

      int totalAssociatedTargets = 0;
      int totalSkippedTargets = 0;
      int totalCompiledTargets = 0;
      int totalFailedTargets = 0;
      int totalDryRunPendingTargets = 0;
      final notCompiledWorkers = <String>[];

      Future<void> processWorker(WorkerDefinition worker) async {
        final workerLogger =
            getLogger(tag: path.basename(worker.source), log: mainLogger.log);

        final workerSrcFile = resolveFile(worker.source, pckRoot);
        if (workerSrcFile == null) {
          workerLogger
              .logAndThrow('Worker source file not found: ${worker.source}');
        }

        final resolution = await _resolveWorkerTargets(
          worker,
          projectRoot: pckRoot,
          manifestOutputs: manifest.outputs,
          logger: workerLogger,
          analyzer: analyzer,
          registry: registry,
          reportMode: reportMode,
          throwOnAmbiguity: true,
        );

        totalAssociatedTargets += resolution.associatedTargetsCount;

        int workerSuccessfulCount = 0;
        bool compilationFailed = false;

        if (resolution.hasAmbiguity) {
          workerLogger.logAndThrow(resolution.ambiguityMessage ??
              'Ambiguous target for worker ${worker.name}');
        }

        if (worker.targets.isNotEmpty &&
            resolution.targetsToCompile.length < worker.targets.length) {
          workerLogger.logAndThrow(
              'Worker ${worker.name} has missing/unresolvable targets: expected ${worker.targets.length}, resolved ${resolution.targetsToCompile.length}');
        }

        if (resolution.targetsToCompile.isEmpty) {
          workerLogger.logAndThrow(
              'No valid compilation targets found for worker ${worker.name}');
        }

        for (final target in resolution.targetsToCompile) {
          final isUpToDate =
              await cache.isTargetUpToDate(target, projectRoot: pckRoot);

          if (effectiveRunMode == RunMode.normal && isUpToDate) {
            totalSkippedTargets++;
            workerSuccessfulCount++;
            workerLogger.log(
                'Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date (skipped)');
            final cachedDeps = cache.getTargetDependencies(
              target,
              projectRoot: pckRoot,
            );
            for (final dep in cachedDeps) {
              _registerDependencyUri(dep, dependencies);
            }
            continue;
          }

          if (effectiveRunMode == RunMode.dryRun) {
            workerSuccessfulCount++;
            if (isUpToDate) {
              totalSkippedTargets++;
              workerLogger.log(
                  '[Dry-run] Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date');
            } else {
              totalDryRunPendingTargets++;
              workerLogger.log(
                  '[Dry-run] Would compile [${target.compiler}] ${target.source} -> ${target.output}');
              await _logOutOfDateReasons(
                  workerLogger, cache, target, pckRoot, reportMode);
            }
            continue;
          }

          if (effectiveRunMode == RunMode.force && isUpToDate) {
            workerLogger.log(
                'Target [${target.compiler}] ${target.source} -> ${target.output} is up-to-date (forced recompile)');
          } else if (!isUpToDate) {
            await _logOutOfDateReasons(
                workerLogger, cache, target, pckRoot, reportMode);
          }

          final lock = await semaphore.enter();
          try {
            workerLogger.log(
                'Compiling [${target.compiler}] ${target.source} -> ${target.output}');
            final result = await compiler.compile(
              compiler: target.compiler,
              source: target.source,
              output: target.output,
              defines: target.defines,
              optimizationLevel: target.optimizationLevel,
              logger: workerLogger,
            );
            if (result.exitCode != 0) {
              compilationFailed = true;
              totalFailedTargets++;
              workerLogger.logAndThrow(
                  'Failed to compile worker target [${target.compiler}] ${target.source} with exit code ${result.exitCode}');
            }

            workerSuccessfulCount++;
            totalCompiledTargets++;
            final targetDeps = <String>{};
            if (result.dependencies.isNotEmpty) {
              for (final dep in result.dependencies) {
                _registerDependencyUri(dep, targetDeps);
              }
            } else {
              await _registerSourceDependencies(
                target.source,
                projectRoot: pckRoot,
                dependencies: targetDeps,
                analyzer: analyzer,
              );
            }

            await cache.updateTarget(
              target,
              projectRoot: pckRoot,
              dependencies: targetDeps.toList(),
            );
            dependencies.addAll(targetDeps);
          } catch (e) {
            compilationFailed = true;
            totalFailedTargets++;
            rethrow;
          } finally {
            lock.release();
          }
        }

        final isCompiled = !resolution.hasAmbiguity &&
            !compilationFailed &&
            resolution.associatedTargetsCount > 0 &&
            workerSuccessfulCount == resolution.associatedTargetsCount;

        if (!isCompiled) {
          notCompiledWorkers.add(worker.name);
        }
      }

      await Future.wait(manifest.workers.map(processWorker));

      if (effectiveRunMode != RunMode.dryRun) {
        await cache.save(pckRoot, manifestSlug);
      }

      output.dependencies.addAll(dependencies.map(Uri.file));

      mainLogger.log('Squadron build hook summary:');
      mainLogger.log('  * Workers loaded: ${manifest.workers.length}');
      mainLogger.log('  * Total associated targets: $totalAssociatedTargets');
      mainLogger.log('  * Targets up-to-date: $totalSkippedTargets');
      mainLogger.log('  * Targets compiled: $totalCompiledTargets');
      if (totalFailedTargets > 0) {
        mainLogger.log('  * Targets failed: $totalFailedTargets');
      }
      if (effectiveRunMode == RunMode.dryRun) {
        mainLogger.log(
            '  * Targets pending compilation (dry-run): $totalDryRunPendingTargets');
      }
      if (notCompiledWorkers.isNotEmpty) {
        mainLogger
            .log('  * Workers not compiled (${notCompiledWorkers.length}):');
        for (final name in notCompiledWorkers) {
          mainLogger.log('    - $name');
        }
      } else if (totalFailedTargets == 0) {
        mainLogger.log('Squadron build hook completed successfully.');
      }
    } finally {
      final assetName = 'squadron_build_report.txt';
      final assetPath = input.outputDirectory.resolve(assetName);

      await File.fromUri(assetPath)
          .writeAsString(reportLines.join('\n') + '\n');
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: assetName,
          file: assetPath,
          linkMode: LookupInProcess(),
        ),
      );
    }
  });
}

Future<WorkerResolutionResult> _resolveWorkerTargets(
  WorkerDefinition worker, {
  required String projectRoot,
  required Map<String, Map<String, String>> manifestOutputs,
  required BuildLogger logger,
  DartFileAnalyzer? analyzer,
  CompilerRegistry? registry,
  ReportMode reportMode = ReportMode.normal,
  bool throwOnAmbiguity = false,
}) async {
  final resolvedTargets = <CompilationTarget>[];
  bool needsDiagnostics = false;

  final outputDirs =
      worker.outputs != null ? manifestOutputs[worker.outputs] : null;

  if (worker.targets.isEmpty) {
    needsDiagnostics = true;
  } else {
    for (final t in worker.targets) {
      if (t.source.isEmpty) {
        needsDiagnostics = true;
        break;
      }
      final srcFile = resolveFile(t.source, projectRoot);
      if (srcFile == null) {
        needsDiagnostics = true;
        break;
      }

      final outputDir = outputDirs?[t.compiler];
      final backend =
          (registry ?? CompilerRegistry.defaultRegistry)[t.compiler];
      final output = t.output.isNotEmpty
          ? t.output
          : backend.inferOutput(t.source, outputDir);
      resolvedTargets.add(CompilationTarget(
        compiler: t.compiler,
        source: t.source,
        output: output,
        defines: t.defines,
        optimizationLevel: t.optimizationLevel.isNotEmpty
            ? t.optimizationLevel
            : worker.optimizationLevel,
      ));

      if (reportMode == ReportMode.fullDetails) {
        logger.log('Target [${t.compiler}] manifest source: ${t.source}');
        logger.log('Target [${t.compiler}] manifest output: ${output}');
      }
    }
  }

  if (!needsDiagnostics && resolvedTargets.length == worker.targets.length) {
    return WorkerResolutionResult(
      associatedTargetsCount: worker.targets.length,
      targetsToCompile: resolvedTargets,
      hasAmbiguity: false,
    );
  }

  final heuristicGroups = await WorkerHeuristics.resolveTargets(
    worker,
    projectRoot: projectRoot,
    outputDirs: outputDirs,
    analyzer: analyzer,
    registry: registry,
  );

  if (reportMode == ReportMode.fullDetails) {
    for (final group in heuristicGroups) {
      for (final c in group.candidates) {
        if (c.method == 'manifest') {
          logger.log('Target [${group.compiler}] manifest source: ${c.source}');
          logger.log('Target [${group.compiler}] manifest output: ${c.output}');
        } else {
          logger.log(
              'Target [${group.compiler}] missing source resolved to ${c.source} by ${c.method}');
          logger.log(
              'Target [${group.compiler}] missing output inferred as ${c.output}');
        }
      }
    }
  }

  final ambiguousGroups =
      heuristicGroups.where((g) => g.candidates.length > 1).toList();

  if (ambiguousGroups.isNotEmpty) {
    final msg = ambiguousGroups.map((g) {
      final candidates = g.candidates.map((c) => c.source).join(', ');
      return 'Ambiguous target [${g.compiler}] with ${g.candidates.length} candidates ($candidates)';
    }).join('; ');

    logger.log('Ambiguity detected for worker ${worker.name}: $msg');

    if (throwOnAmbiguity) {
      logger.logAndThrow('Worker ${worker.name} cannot be compiled: $msg');
    }

    final associatedCount = worker.targets.isNotEmpty
        ? worker.targets.length
        : heuristicGroups.where((g) => g.candidates.isNotEmpty).length;

    return WorkerResolutionResult(
      associatedTargetsCount: associatedCount,
      targetsToCompile: const [],
      hasAmbiguity: true,
      ambiguityMessage: msg,
    );
  }

  final compiledTargets = <CompilationTarget>[];
  for (final group in heuristicGroups) {
    if (group.candidates.isEmpty) {
      logger.log(
        'Skipping [${group.compiler}]: No entrypoint candidate found.',
      );
    } else {
      final c = group.candidates.first;
      compiledTargets.add(CompilationTarget(
        compiler: group.compiler,
        source: c.source,
        output: c.output,
        defines: c.defines,
        optimizationLevel: c.optimizationLevel.isNotEmpty
            ? c.optimizationLevel
            : worker.optimizationLevel,
      ));
    }
  }

  final associatedCount = worker.targets.isNotEmpty
      ? worker.targets.length
      : compiledTargets.length;

  return WorkerResolutionResult(
    associatedTargetsCount: associatedCount,
    targetsToCompile: compiledTargets,
    hasAmbiguity: false,
  );
}

void _registerDependencyUri(String depPath, Set<String> dependencies) {
  if (depPath.toLowerCase().startsWith('dart:')) return;

  final file = resolveFile(depPath)?.absolute;
  if (file == null) return;

  final normalizedPath = file.path.toLowerCase().replaceAll('\\', '/');
  if (normalizedPath.contains('/dart-sdk/') ||
      normalizedPath.contains('/lib/_internal/')) {
    return;
  }

  dependencies.add(
    Platform.isWindows
        ? path.canonicalize(file.path).toLowerCase()
        : path.canonicalize(file.path),
  );
}

Future<void> _registerSourceDependencies(
  String sourcePath, {
  required String projectRoot,
  required Set<String> dependencies,
  DartFileAnalyzer? analyzer,
}) async {
  final srcFile = resolveFile(sourcePath, projectRoot);
  if (srcFile != null) {
    _registerDependencyUri(srcFile.path, dependencies);
    try {
      final fileAnalyzer = analyzer ?? DartFileAnalyzer();
      final analysis = await fileAnalyzer.analyze(srcFile);
      final dir = srcFile.parent.path;
      for (final uri in [...analysis.imports, ...analysis.parts]) {
        if (!uri.startsWith('dart:') && !uri.startsWith('package:')) {
          final relFile = resolveFile(uri, dir);
          if (relFile != null) {
            _registerDependencyUri(relFile.path, dependencies);
          }
        }
      }
    } catch (_) {}
  }
}

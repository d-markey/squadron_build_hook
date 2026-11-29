import 'dart:convert';
import 'dart:io';

import 'package:cancelation_token/cancelation_token.dart';
import 'package:path/path.dart' as path;

import 'manifest.dart';
import 'utils.dart';

/// 64-bit FNV-1a content hashing for byte streams.
Future<int> _computeStreamHash(Stream<List<int>> stream) async {
  int hash = -3750763034362895579; // 14695981039346656037 in signed 64-bit int
  await for (final chunk in stream) {
    for (int i = 0; i < chunk.length; i++) {
      hash ^= chunk[i];
      hash = (hash * 1099511628211).toSigned(64);
    }
  }
  return hash;
}

class TargetCacheEntry {
  TargetCacheEntry({
    required this.compiler,
    required this.source,
    required this.output,
    required this.optimizationLevel,
    required this.defines,
    required this.outputHash,
    required this.dependencies,
  });

  factory TargetCacheEntry.fromJson(Map<String, dynamic> json) {
    final depsJson = json['dependencies'] as Map<String, dynamic>? ?? {};
    final depsMap = <String, int>{};
    for (final entry in depsJson.entries) {
      final val = entry.value;
      if (val is int) {
        depsMap[entry.key] = val;
      } else if (val != null) {
        depsMap[entry.key] = int.tryParse(val.toString()) ?? 0;
      }
    }

    final definesJson = json['defines'] as Map<String, dynamic>? ?? {};
    final definesMap = <String, String>{};
    for (final entry in definesJson.entries) {
      definesMap[entry.key] = entry.value?.toString() ?? '';
    }

    return TargetCacheEntry(
      compiler: json['compiler'] as String? ?? '',
      source: json['source'] as String? ?? '',
      output: json['output'] as String? ?? '',
      optimizationLevel: json['optimizationLevel'] as String? ?? '',
      defines: definesMap,
      outputHash: (json['outputHash'] is int)
          ? json['outputHash'] as int
          : int.tryParse(json['outputHash']?.toString() ?? '0') ?? 0,
      dependencies: depsMap,
    );
  }

  final String compiler;
  final String source;
  final String output;
  final String optimizationLevel;
  final Map<String, String> defines;
  final int outputHash;

  /// Map of dependency file path -> content hash
  final Map<String, int> dependencies;

  Map<String, dynamic> toJson() => {
        'compiler': compiler,
        'source': source,
        'output': output,
        'optimizationLevel': optimizationLevel,
        'defines': defines,
        'outputHash': outputHash,
        'dependencies': dependencies,
      };
}

class _FileHashEntry {
  _FileHashEntry(this.hash, FileStat stat)
      : modified = stat.modified,
        size = stat.size;

  final int hash;
  final DateTime modified;
  final int size;

  bool matchesStat(FileStat stat) =>
      stat.size == size && stat.modified.isAtSameMomentAs(modified);
}

class BuildCache {
  BuildCache({
    Map<String, TargetCacheEntry>? targets,
    this.token,
  })  : targets = targets ?? {},
        _fileHashCache = {};

  final CancelationToken? token;

  final Map<String, TargetCacheEntry> targets;
  final Map<String, _FileHashEntry> _fileHashCache;
  final Map<String, Future<int>> _inFlightHashes = {};

  int get cachedFileCount => _fileHashCache.length;

  Future<int> _computeFileHash(File file, String normPath) async {
    try {
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.notFound) return 0;

      final hash = await _computeStreamHash(file.openRead());
      _fileHashCache[normPath] = _FileHashEntry(hash, stat);
      return hash;
    } catch (_) {
      return 0;
    } finally {
      _inFlightHashes.remove(normPath);
    }
  }

  Future<int> computeFileHash(File file, [String? projectRoot]) {
    token?.throwIfCanceled();

    final normPath = normalizePath(file.path, projectRoot);
    final inFlightHash = _inFlightHashes[normPath];
    if (inFlightHash != null) return inFlightHash;

    final future = _computeFileHash(file, normPath);
    _inFlightHashes[normPath] = future;
    return future;
  }

  factory BuildCache.fromJson(
    Map<String, dynamic> json, [
    CancelationToken? token,
  ]) {
    final rawTargets = json['targets'] as Map<String, dynamic>? ?? {};
    final targetsMap = <String, TargetCacheEntry>{};
    for (final entry in rawTargets.entries) {
      if (entry.value is Map<String, dynamic>) {
        targetsMap[entry.key] = TargetCacheEntry.fromJson(
          entry.value as Map<String, dynamic>,
        );
      } else if (entry.value is Map) {
        targetsMap[entry.key] = TargetCacheEntry.fromJson(
          (entry.value as Map).cast<String, dynamic>(),
        );
      }
    }
    return BuildCache(targets: targetsMap, token: token);
  }

  static String cacheFilePath(String projectRoot, [String? slug]) {
    validateManifestSlug(slug);
    final trimmedSlug = slug?.trim();
    final fileName = (trimmedSlug != null && trimmedSlug.isNotEmpty)
        ? 'build_cache.$trimmedSlug.json'
        : 'build_cache.json';
    return path.normalize(
      path.join(projectRoot, '.dart_tool', 'squadron_build_hook', fileName),
    );
  }

  static Future<BuildCache> load(
    String projectRoot, [
    CancelationToken? token,
    String? slug,
  ]) async {
    final file = File(cacheFilePath(projectRoot, slug));
    if (file.existsSync()) {
      try {
        final content = await file.readAsString();
        if (content.trim().isNotEmpty) {
          var doc = jsonDecode(content);
          if (doc is Map) {
            return BuildCache.fromJson(doc.cast<String, dynamic>(), token);
          }
        }
      } catch (_) {}
    }
    return BuildCache(token: token);
  }

  Future<void> save(String projectRoot, [String? slug]) async {
    final file = File(cacheFilePath(projectRoot, slug));
    await file.parent.create(recursive: true);
    final encoder = const JsonEncoder.withIndent('  ');
    await file.writeAsString(encoder.convert(toJson()));
  }

  Map<String, dynamic> toJson() => {
        'version': 1,
        'targets': targets.map((k, v) => MapEntry(k, v.toJson())),
      };

  static String normalizePath(String p, [String? projectRoot]) {
    final absPath =
        (projectRoot != null && projectRoot.isNotEmpty && !path.isAbsolute(p))
            ? path.join(projectRoot, p)
            : p;
    final canonical = path.canonicalize(absPath);
    return Platform.isWindows ? canonical.toLowerCase() : canonical;
  }

  Future<bool> isTargetUpToDate(
    CompilationTarget target, {
    required String projectRoot,
    BuildLogger? logger,
  }) async {
    final targetKey = normalizePath(target.output, projectRoot);
    final entry = targets[targetKey];
    if (entry == null) {
      return false;
    }

    if (entry.compiler != target.compiler) {
      return false;
    }
    if (normalizePath(entry.source, projectRoot) !=
        normalizePath(target.source, projectRoot)) {
      return false;
    }
    if (entry.optimizationLevel != target.optimizationLevel) {
      return false;
    }
    if (!_mapsEqual(entry.defines, target.defines)) {
      return false;
    }

    // Check output file
    final outFile = File(normalizePath(target.output, projectRoot));
    if (await computeFileHash(outFile, projectRoot) != entry.outputHash) {
      return false;
    }

    // Check dependencies concurrently in parallel
    if (entry.dependencies.isEmpty) {
      return false;
    }
    final depResults = await Future.wait(
      entry.dependencies.entries.map((depEntry) async {
        final currentHash =
            await computeFileHash(File(depEntry.key), projectRoot);
        return currentHash == depEntry.value;
      }),
    );
    if (depResults.contains(false)) {
      return false;
    }

    return true;
  }

  Future<void> updateTarget(
    CompilationTarget target, {
    required String projectRoot,
    required List<String> dependencies,
  }) async {
    final targetKey = normalizePath(target.output, projectRoot);
    final outFile = File(normalizePath(target.output, projectRoot));
    final outputHash = await computeFileHash(outFile, projectRoot);

    final depPairs = await Future.wait(
      dependencies.map((dep) async {
        final normPath = normalizePath(dep, projectRoot);
        final hash = await computeFileHash(File(normPath), projectRoot);
        return (normPath, hash);
      }),
    );

    final depHashes = <String, int>{
      for (final (normPath, hash) in depPairs)
        if (hash != 0) normPath: hash,
    };

    targets[targetKey] = TargetCacheEntry(
      compiler: target.compiler,
      source: target.source,
      output: target.output,
      optimizationLevel: target.optimizationLevel,
      defines: Map.from(target.defines),
      outputHash: outputHash,
      dependencies: depHashes,
    );
  }

  List<String> getTargetDependencies(
    CompilationTarget target, {
    required String projectRoot,
  }) {
    final targetKey = normalizePath(target.output, projectRoot);
    final entry = targets[targetKey];
    if (entry == null) return const [];
    return entry.dependencies.keys.toList();
  }

  Future<List<String>> getOutOfDateReasons(
    CompilationTarget target, {
    required String projectRoot,
    bool onlyFirst = false,
  }) async {
    final targetKey = normalizePath(target.output, projectRoot);
    final entry = targets[targetKey];
    if (entry == null) {
      return ['Target [${target.compiler}] missing output'];
    }

    final reasons = <String>[];

    if (entry.compiler != target.compiler) {
      final r =
          'Target [${target.compiler}] compiler mismatch: cached (${entry.compiler}) vs target (${target.compiler})';
      if (onlyFirst) return [r];
      reasons.add(r);
    }
    if (normalizePath(entry.source, projectRoot) !=
        normalizePath(target.source, projectRoot)) {
      final r =
          'Target [${target.compiler}] source mismatch: cached (${entry.source}) vs target (${target.source})';
      if (onlyFirst) return [r];
      reasons.add(r);
    }
    if (entry.optimizationLevel != target.optimizationLevel) {
      final r =
          'Target [${target.compiler}] optimization level changed from ${entry.optimizationLevel} to ${target.optimizationLevel}';
      if (onlyFirst) return [r];
      reasons.add(r);
    }
    if (!_mapsEqual(entry.defines, target.defines)) {
      final r =
          'Target [${target.compiler}] defines changes: cached ${entry.defines} vs target ${target.defines}';
      if (onlyFirst) return [r];
      reasons.add(r);
    }

    final outFile = File(normalizePath(target.output, projectRoot));
    final currentHash = await computeFileHash(outFile, projectRoot);
    if (currentHash == 0) {
      final r = 'Target [${target.compiler}] missing output';
      if (onlyFirst) return [r];
      reasons.add(r);
    } else if (currentHash != entry.outputHash) {
      final r = 'Target [${target.compiler}] output file hash changed';
      if (onlyFirst) return [r];
      reasons.add(r);
    }

    if (entry.dependencies.isNotEmpty) {
      final depResults = await Future.wait(
        entry.dependencies.entries.map((depEntry) async {
          final currentDepHash =
              await computeFileHash(File(depEntry.key), projectRoot);
          return (depEntry, currentDepHash);
        }),
      );

      for (final (depEntry, currentDepHash) in depResults) {
        if (currentDepHash != depEntry.value) {
          final r =
              'Target [${target.compiler}] dependency change: ${path.basename(depEntry.key)}';
          if (onlyFirst) return [r];
          reasons.add(r);
        }
      }
    }

    return reasons;
  }

  bool _mapsEqual(Map<String, String> m1, Map<String, String> m2) {
    if (m1.length != m2.length) return false;
    for (final key in m1.keys) {
      if (!m2.containsKey(key) || m1[key] != m2[key]) return false;
    }
    return true;
  }
}

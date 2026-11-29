import 'dart:async';

import 'package:cancelation_token/cancelation_token.dart';
import 'package:path/path.dart' as path;

import '../compiler.dart';
import '../utils.dart';

abstract class CompilerBackend {
  const CompilerBackend();

  String get name;

  bool get supportsDepfileArg;

  String get extension => '.$name';

  String get defaultOutputDirectory => 'build/workers';

  String inferOutput(String source, [String? outputDir]) {
    final fileName = path.basename(source);
    if (outputDir != null && outputDir.isNotEmpty) {
      return path.join(outputDir, '$fileName$extension').replaceAll('\\', '/');
    }
    return path
        .join(defaultOutputDirectory, '$fileName$extension')
        .replaceAll('\\', '/');
  }

  String defaultDepfile(String resolvedOutput);

  List<String> parseDepfile(String content, String? projectRoot);

  Future<CompilationResult> compile({
    required String projectRoot,
    required String source,
    required String output,
    String optimizationLevel = '',
    Map<String, String>? defines,
    String? depfile,
    required BuildLogger logger,
    CancelationToken? token,
  });
}

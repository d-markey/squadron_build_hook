import 'dart_compiler_backend.dart';

class ExeCompilerBackend extends DartCompilerBackend {
  const ExeCompilerBackend();

  @override
  String get name => 'exe';

  @override
  String get extension => '.exe';

  @override
  String get defaultOutputDirectory => 'bin/workers';
}

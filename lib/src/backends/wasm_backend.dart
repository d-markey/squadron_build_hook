import 'dart_compiler_backend.dart';

class WasmCompilerBackend extends DartCompilerBackend {
  const WasmCompilerBackend();

  @override
  String get name => 'wasm';

  @override
  String get extension => '.wasm';

  @override
  String get defaultOutputDirectory => 'web/workers';
}

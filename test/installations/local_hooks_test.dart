import 'dart:convert';
import 'dart:io';

import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/installations/local.dart';
import 'package:rk/src/installations/model.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/installations/store.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

void main() {
  for (final (live, configured) in [
    (true, true),
    (false, false),
    (false, true),
  ]) {
    test(
      '${live ? 'live' : 'compiled'} Local with defines=$configured keeps native hooks, cwd, arguments, stdin, stderr and exit status',
      () async {
        final scratch = Directory.systemTemp.createTempSync(
          'rk hooks dollar\$ ',
        );
        addTearDown(() => scratch.deleteSync(recursive: true));
        final original = fixture(scratch, commands: ['orbit']);
        final project = ExecutableProject(
          root: original.root,
          unit: original.unit,
          entrypoints: original.entrypoints,
          project: ResolvedProject(
            unitName: original.project.unitName,
            config: original.project.config,
            pubspec: original.project.pubspec,
            dartDefines: configured
                ? {'probe.identity': r'identity $literal'}
                : const {},
          ),
        );
        final root = Directory(project.directory);
        final native = Directory('${scratch.path}/native_probe')..createSync();
        File('${native.path}/pubspec.yaml').writeAsStringSync(
          'name: local_native\nenvironment:\n  sdk: ^3.10.4\n'
          'dependencies:\n  hooks: 2.2.0\n  code_assets: 2.1.0\n',
        );
        final pubspec = File('${root.path}/pubspec.yaml');
        pubspec.writeAsStringSync(
          '${pubspec.readAsStringSync()}\ndependencies:\n'
          '  local_native:\n    path: ${native.path}\n',
        );
        File(
          '${native.path}/probe.c',
        ).writeAsStringSync('int probe(void) { return 41; }');
        File('${native.path}/hook/build.dart')
          ..createSync(recursive: true)
          ..writeAsStringSync(r'''
import 'dart:io';
import 'package:hooks/hooks.dart';
import 'package:code_assets/code_assets.dart';
Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final src = input.packageRoot.resolve('probe.c');
  final lib = input.outputDirectory.resolve(Platform.isMacOS ? 'libprobe.dylib' : 'libprobe.so');
  final result = await Process.run('cc', ['-shared', '-fPIC', if (Platform.isMacOS) '-Wl,-headerpad_max_install_names', src.toFilePath(), '-o', lib.toFilePath()]);
  if (result.exitCode != 0) throw StateError('${result.stderr}');
  output.dependencies.add(src);
  output.assets.code.add(CodeAsset(package: input.packageName, name: 'probe', file: lib, linkMode: DynamicLoadingBundled()));
});
''');
        final entry = File('${root.path}/bin/orbit_main.dart')
          ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
@Native<Int32 Function()>(assetId: 'package:local_native/probe')
external int probe();
Future<void> main(List<String> args) async {
  final input = await stdin.transform(utf8.decoder).join();
  print(jsonEncode({'cwd': Directory.current.path, 'script': Platform.script.toFilePath(), 'executable': Platform.resolvedExecutable, 'args': args, 'input': input, 'native': probe(), 'identity': const String.fromEnvironment('probe.identity')}));
  stderr.writeln('app stderr');
  exitCode = args.contains('nonzero') ? 7 : 0;
}
''');
        final store = InstallationStore(
          '${scratch.path}/data',
          const SystemTools(),
        );
        var compiler = Platform.resolvedExecutable;
        if (!live && configured) {
          // A Flutter-style wrapper must resolve to its SDK before the helper
          // receives the SDK directory; a wrapper's parent is not an SDK.
          final bin = Directory('${scratch.path}/flutter/bin')
            ..createSync(recursive: true);
          Link('${bin.path}/cache/dart-sdk')
            ..parent.createSync(recursive: true)
            ..createSync(File(compiler).parent.parent.path);
          final wrapper = File('${bin.path}/dart');
          wrapper.writeAsStringSync(
            '#!/bin/sh\nexec "\$(dirname "\$0")/cache/dart-sdk/bin/dart" "\$@"\n',
          );
          final mode = await Process.run('chmod', ['+x', wrapper.path]);
          expect(mode.exitCode, 0);
          compiler = wrapper.path;
        }
        final provider = LocalInstallationProvider(
          const SystemTools(),
          compiler,
          store,
          live: live,
        );
        final installed = await provider.install(project, null, (_) {});
        expect(
          installed.commands['orbit']!.workingDirectory,
          live ? root.path : isNull,
        );
        await store.activate(project, installed);
        final caller = Directory('${scratch.path}/caller')..createSync();
        // An unrelated, invalid package config must not influence the selected app.
        File('${caller.path}/.dart_tool/package_config.json')
          ..createSync(recursive: true)
          ..writeAsStringSync('{"configVersion": 2, "packages": []}');
        Future<(int, String, String)> invoke(List<String> args) async {
          final process = await Process.start(
            '${store.bin}/orbit',
            args,
            workingDirectory: caller.path,
          );
          final out = process.stdout.transform(utf8.decoder).join();
          final err = process.stderr.transform(utf8.decoder).join();
          process.stdin.write('caller stdin\n');
          await process.stdin.close();
          return (await process.exitCode, await out, await err);
        }

        final first = await invoke(['space value', r'$literal', 'nonzero']);
        expect(first.$1, 7, reason: first.$3);
        final result = jsonDecode(first.$2) as Map;
        expect(
          Directory(result['cwd'] as String).resolveSymbolicLinksSync(),
          caller.resolveSymbolicLinksSync(),
        );
        expect(
          File(
            (live ? result['script'] : result['executable']) as String,
          ).resolveSymbolicLinksSync(),
          File(
            live ? entry.path : installed.commands['orbit']!.executable,
          ).resolveSymbolicLinksSync(),
        );
        expect(result['args'], ['space value', r'$literal', 'nonzero']);
        expect(result['input'], 'caller stdin\n');
        expect(result['native'], 41);
        expect(result['identity'], configured ? r'identity $literal' : '');
        expect(first.$3, contains('app stderr'));
        if (!live) {
          entry.writeAsStringSync(
            'void main() { print(missingOne); print(missingTwo); }',
          );
          await expectLater(
            provider.install(project, null, (_) {}),
            throwsA(
              isA<InstallationFailure>().having(
                (e) => e.evidence,
                'native compiler output',
                allOf(
                  contains('missingOne'),
                  contains('missingTwo'),
                  contains('Dart compiler:'),
                  contains('Native build helper:'),
                ),
              ),
            ),
          );
          // The bundled library still works without the source or hook cache.
          root.deleteSync(recursive: true);
          native.deleteSync(recursive: true);
          final detached = await invoke([]);
          expect(detached.$1, 0, reason: detached.$3);
          expect((jsonDecode(detached.$2) as Map)['native'], 41);
        }
      },
      skip: Platform.isWindows
          ? 'native fixture needs a Unix compiler'
          : !live &&
                configured &&
                Platform.environment['RK_DART_BUILD_TOOL'] == null
          ? 'set RK_DART_BUILD_TOOL to exercise native assets with declarations'
          : false,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}

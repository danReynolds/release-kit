import 'dart:convert';
import 'dart:io';

import 'package:rk/src/builds/capability.dart';
import 'package:rk/src/builds/dart_cli.dart';
import 'package:rk/src/builds/dart_native.dart';
import 'package:rk/src/commands/release.dart';
import 'package:rk/src/commands/status.dart';
import 'package:rk/src/engine/config.dart';
import 'package:rk/src/engine/diagnostic.dart';
import 'package:rk/src/engine/git.dart';
import 'package:rk/src/engine/inspect.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/engine/stage.dart';
import 'package:rk/src/engine/stage_plan.dart';
import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/engine/unit_release.dart';
import 'package:rk/src/output/output.dart';
import 'package:rk/src/output/report.dart';
import 'package:rk/src/targets/pub_dev/module.dart';
import 'package:rk/src/targets/target_module.dart';
import 'package:test/test.dart';

import 'status_test.dart' show FakeRegistry;
import 'support/memory_source_tree.dart';

const _head = '1111111111111111111111111111111111111111';
const _otherHead = '2222222222222222222222222222222222222222';
const _tagObject = '3333333333333333333333333333333333333333';

void main() {
  group('release.toml Linux build environment settings', () {
    test('parses binary.linux_dockerfile and includes it in stagePlanFor', () {
      final tree = MemorySourceTree({
        'release.toml': '''
schema = 3

[release.cli]
path = "packages/cli"
publish = ["git-tag", "github-release"]
binary.platforms = ["macos-arm64", "linux-x64"]
binary.linux_dockerfile = "tool/linux_release.Dockerfile"
''',
        'packages/cli/pubspec.yaml': '''
name: cli
version: 1.0.0
publish_to: none
environment:
  sdk: ^3.10.4
executables:
  cli: cli
''',
        'tool/linux_release.Dockerfile': 'FROM ubuntu:22.04\n',
      });
      final problems = Diagnostics();
      final config = ReleaseConfig.parse(
        tree.read('release.toml')!,
        'release.toml',
        problems,
      )!;
      expect(problems.found, isEmpty);
      final resolution = Resolution.resolve(config, tree, problems)!;
      expect(problems.found, isEmpty);
      final project = resolution.units.single.projects.single;
      expect(project.linuxDockerfile, 'tool/linux_release.Dockerfile');

      final plan = stagePlanFor(resolution.units.single, 'owner/repo');
      final projectPlan = (plan['projects'] as List).single as Map;
      expect(projectPlan['linux_dockerfile'], 'tool/linux_release.Dockerfile');
    });

    test('validates binary.linux_dockerfile requires platforms and exists', () {
      final withoutPlatforms = Diagnostics();
      ReleaseConfig.parse(
        '''
schema = 3

[release.cli]
path = "packages/cli"
binary.linux_dockerfile = "tool/linux.Dockerfile"
''',
        'release.toml',
        withoutPlatforms,
      );
      expect(
        withoutPlatforms.found.map((d) => d.code),
        contains('RK-CONF-009'),
      );

      // Missing Dockerfile in committed source tree.
      final tree = MemorySourceTree({
        'release.toml': '''
schema = 3

[release.cli]
path = "packages/cli"
binary.platforms = ["linux-x64"]
binary.linux_dockerfile = "tool/missing.Dockerfile"
''',
        'packages/cli/pubspec.yaml': '''
name: cli
version: 1.0.0
publish_to: none
environment:
  sdk: ^3.10.4
executables:
  cli: cli
''',
      });
      final problems = Diagnostics();
      final config = ReleaseConfig.parse(
        tree.read('release.toml')!,
        'release.toml',
        problems,
      )!;
      Resolution.resolve(config, tree, problems);
      expect(problems.found.map((d) => d.code), contains('RK-RES-001'));
    });
  });

  group('ensureLinuxBuildImage', () {
    test(
      'builds and caches rk built-in default image with zero config',
      () async {
        final dir = Directory.systemTemp.createTempSync('rk-default-img-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final expectedTag = dockerfileBuildImageTag(
          projectName: 'default',
          platform: 'linux-x64',
          dockerfileBytes: utf8.encode(defaultLinuxBuildDockerfile),
        );
        expect(expectedTag, startsWith('rk-linux-build-default-amd64:'));

        var inspectCount = 0;
        var built = false;
        final tools = _CallbackTools((exe, args) async {
          if (exe == 'docker' && args.first == 'image') {
            inspectCount++;
            if (inspectCount == 1) {
              return ToolResult(
                exitCode: 1,
                stdout: '',
                stderr: 'No such image',
              );
            }
            return ToolResult(
              exitCode: 0,
              stdout: 'sha256:default123\n',
              stderr: '',
            );
          }
          if (exe == 'docker' && args.first == 'build') {
            built = true;
            expect(
              args,
              containsAll(['--platform', 'linux/amd64', '-t', expectedTag]),
            );
            return ToolResult(exitCode: 0, stdout: '', stderr: '');
          }
          return ToolResult(exitCode: 0, stdout: '', stderr: '');
        });

        var notified = false;
        final resolved = await ensureLinuxBuildImage(
          tools: tools,
          runtime: 'docker',
          platform: 'linux-x64',
          repositoryRoot: dir.path,
          projectName: 'my_cli',
          onBuildImage: () => notified = true,
        );
        expect(resolved.problem, isNull);
        expect(resolved.isDefault, isTrue);
        expect(resolved.image, expectedTag);
        expect(resolved.imageId, 'sha256:default123');
        expect(built, isTrue);
        expect(notified, isTrue);
      },
    );

    test('builds and caches content-hashed image from Dockerfile', () async {
      final dir = Directory.systemTemp.createTempSync('rk-dockerfile-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dockerfile = File('${dir.path}/tool/linux.Dockerfile')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('FROM ubuntu:22.04\n');
      final expectedTag = dockerfileBuildImageTag(
        projectName: 'keybay_cli',
        platform: 'linux-arm64',
        dockerfileBytes: dockerfile.readAsBytesSync(),
      );
      expect(expectedTag, startsWith('rk-linux-build-keybay_cli-arm64:'));

      // Changing Dockerfile contents invalidates the hash tag.
      final changedTag = dockerfileBuildImageTag(
        projectName: 'keybay_cli',
        platform: 'linux-arm64',
        dockerfileBytes: utf8.encode('FROM ubuntu:24.04\n'),
      );
      expect(changedTag, isNot(expectedTag));

      var inspectCount = 0;
      var built = false;
      final tools = _CallbackTools((exe, args) async {
        if (exe == 'docker' && args.first == 'image') {
          inspectCount++;
          if (inspectCount == 1) {
            return ToolResult(exitCode: 1, stdout: '', stderr: 'No such image');
          }
          return ToolResult(
            exitCode: 0,
            stdout: 'sha256:deadbeef\n',
            stderr: '',
          );
        }
        if (exe == 'docker' && args.first == 'build') {
          built = true;
          expect(
            args,
            containsAll(['--platform', 'linux/arm64', '-t', expectedTag]),
          );
          return ToolResult(exitCode: 0, stdout: '', stderr: '');
        }
        return ToolResult(exitCode: 0, stdout: '', stderr: '');
      });

      var notified = false;
      final resolved = await ensureLinuxBuildImage(
        tools: tools,
        runtime: 'docker',
        platform: 'linux-arm64',
        repositoryRoot: dir.path,
        projectName: 'keybay_cli',
        dockerfile: 'tool/linux.Dockerfile',
        onBuildImage: () => notified = true,
      );
      expect(resolved.problem, isNull);
      expect(resolved.image, expectedTag);
      expect(resolved.imageId, 'sha256:deadbeef');
      expect(built, isTrue);
      expect(notified, isTrue);
    });
  });

  group('project-aware native-hook preflight (RK-HOST-001)', () {
    Future<({int code, String text, List<String> calls})> runPreflight({
      required String? containerRuntime,
      String? extraConfig,
      Map<String, String> env = const {},
      bool imagePresent = true,
    }) async {
      final dir = Directory.systemTemp.createTempSync('rk-hook-preflight-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final files = <String, String>{
        'release.toml':
            '''
schema = 3

[release.cli]
path = "packages/cli"
tag = "cli-v{version}"
publish = ["git-tag", "github-release"]
binary.platforms = ["macos-arm64", "linux-x64", "linux-arm64"]
${extraConfig ?? ''}
''',
        'packages/cli/pubspec.yaml': '''
name: cli
version: 1.0.0
publish_to: none
environment:
  sdk: ^3.10.4
executables:
  cli: cli
''',
        'packages/cli/CHANGELOG.md': '## 1.0.0\n\n- Release.\n',
        'packages/cli/hook/build.dart': 'void main() {}\n',
        if (extraConfig != null && extraConfig.contains('linux_dockerfile'))
          'tool/linux.Dockerfile': 'FROM ubuntu:22.04\n',
      };
      final tree = MemorySourceTree(files, description: dir.path);
      final problems = Diagnostics();
      final config = ReleaseConfig.parse(
        tree.read('release.toml')!,
        'release.toml',
        problems,
      )!;
      final resolution = Resolution.resolve(config, tree, problems)!;
      expect(problems.found, isEmpty);

      final calls = <String>[];
      final tools = _CallbackTools((exe, args) async {
        calls.add('$exe ${args.join(' ')}');
        if (exe == 'git' && args.contains('ls-remote')) {
          return ToolResult(exitCode: 0, stdout: '', stderr: '');
        }
        if (exe == 'gh' && args.first == 'api') {
          return ToolResult(
            exitCode: 1,
            stdout: '',
            stderr: 'gh: Not Found (HTTP 404)',
          );
        }
        if (exe == 'gh' && args.first == 'repo') {
          return ToolResult(exitCode: 0, stdout: '{"name":"repo"}', stderr: '');
        }
        if (exe == 'docker' && args.first == 'image') {
          return ToolResult(
            exitCode: imagePresent ? 0 : 1,
            stdout: imagePresent ? 'sha256:abc\n' : '',
            stderr: imagePresent ? '' : 'No such image',
          );
        }
        return ToolResult(exitCode: 0, stdout: '', stderr: '');
      });
      final git = GitState(
        root: dir.path,
        head: _head,
        headTree: _head,
        branch: 'main',
        isClean: true,
        uncommitted: const [],
        headIsPushed: true,
        tags: const [],
        signingConfigured: false,
        originUrl: 'owner/repo',
      );
      final buffer = StringBuffer();
      final output = Output(
        sink: buffer.write,
        isTerminal: false,
        report: Report('stage'),
      );
      final code = await ReleaseCommand(
        resolution: resolution,
        tree: tree,
        git: git,
        inspector: Inspector(
          registry: null,
          git: git,
          tools: tools,
          repository: 'owner/repo',
        ),
        tools: tools,
        capabilities: HostCapabilities(
          hostPlatform: 'macos-arm64',
          containerRuntime: containerRuntime,
        ),
        output: output,
        confirm: null,
        allowInteractiveTools: false,
        stageOnly: true,
        refreshEnvironment: () => env,
        stageFor: (unit) => Stages(dir.path).of(unit, git, tree),
      ).run();
      output.close();
      return (code: code, text: buffer.toString(), calls: calls);
    }

    test(
      'fails fast before macOS build when Docker/Podman is stopped',
      () async {
        final run = await runPreflight(containerRuntime: null);
        expect(run.code, ExitCodes.refused);
        expect(run.text, contains('linux-x64, linux-arm64'));
        expect(run.text, contains('Docker or Podman running'));
        expect(
          run.calls.where((c) => c.contains('dart') || c.contains('codesign')),
          isEmpty,
        );
      },
    );

    test(
      'fails fast when explicit RK_DART_BUILD_IMAGE is missing locally',
      () async {
        final run = await runPreflight(
          containerRuntime: 'docker',
          env: const {'RK_DART_BUILD_IMAGE': 'keybay-release:{arch}'},
          imagePresent: false,
        );
        expect(run.code, ExitCodes.refused);
        expect(run.text, contains('keybay-release:amd64'));
        expect(run.text, contains('keybay-release:arm64'));
        expect(run.text, contains('not built locally'));
      },
    );
  });

  test(
    'DartCliBuilder renames Dart 3.14+ libdartaot<entry>.so to match target executable name',
    () async {
      final dir = Directory.systemTemp.createTempSync('rk-dart314-rename-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final repo = Directory('${dir.path}/repo')..createSync();
      File('${repo.path}/pubspec.yaml').writeAsStringSync(
        'name: probe\nversion: 1.2.3\nenvironment:\n  sdk: ^3.10.4\n',
      );
      File('${repo.path}/hook/build.dart')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      final outDir = Directory('${dir.path}/out')..createSync();

      final tools = _CallbackTools((exe, args) async {
        final isDart = exe == 'dart' || exe.endsWith('/dart');
        if (isDart && args.length >= 2 && args[0] == 'build') {
          final outIndex = args.indexOf('--output');
          final bundle = '${args[outIndex + 1]}/bundle';
          File('$bundle/bin/probe')
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('ELF');
          File('$bundle/lib/libdartaotprobe.so')
            ..parent.createSync(recursive: true)
            ..writeAsStringSync('AOT');
          File('$bundle/lib/libhook.so').writeAsStringSync('HOOK');
          return ToolResult(exitCode: 0, stdout: '', stderr: '');
        }
        if (exe.endsWith('/renamed')) {
          return ToolResult(exitCode: 0, stdout: 'renamed 1.2.3\n', stderr: '');
        }
        return ToolResult(exitCode: 0, stdout: '', stderr: '');
      });

      final built =
          await DartCliBuilder(
            tools: tools,
            capabilities: HostCapabilities(
              hostPlatform: 'linux-x64',
              containerRuntime: null,
            ),
            compilerExecutable: 'dart',
          ).build(
            platform: 'linux-x64',
            entryPoint: 'bin/probe.dart',
            output: '${outDir.path}/renamed',
            workingDirectory: repo.path,
            repositoryRoot: repo.path,
            expectedVersion: '1.2.3',
            knownNativeHooks: true,
          );

      expect(built.ok, isTrue, reason: built.problem);
      expect(
        File('${outDir.path}/lib/libdartaotrenamed.so').existsSync(),
        isTrue,
      );
      expect(
        File('${outDir.path}/lib/libdartaotprobe.so').existsSync(),
        isFalse,
      );
      expect(
        built.artifact!.files.map((f) => f.path),
        containsAll(['lib/libdartaotrenamed.so', 'lib/libhook.so']),
      );
    },
  );

  test(
    'PubDevTargetModule recognizes GitHub Actions OIDC and skips polling when mayHaveActed is false',
    () async {
      final tree = MemorySourceTree({
        'release.toml': '''
schema = 3

[release.pkg]
path = "packages/pkg"
publish = ["pub.dev"]
''',
        'packages/pkg/pubspec.yaml':
            'name: pkg\nversion: 1.0.0\nenvironment:\n  sdk: ^3.10.4\n',
        'packages/pkg/CHANGELOG.md': '## 1.0.0\n\n- Initial.\n',
      });
      final problems = Diagnostics();
      final config = ReleaseConfig.parse(
        tree.read('release.toml')!,
        'release.toml',
        problems,
      )!;
      final resolution = Resolution.resolve(config, tree, problems)!;
      final unit = resolution.units.single;
      final release = UnitRelease.derive(
        unit,
        resolution,
        repository: 'owner/repo',
        problems: problems,
      );
      const module = PubDevTargetModule();

      final oidc = await module.ready(
        TargetReadinessContext(
          tools: _CallbackTools(
            (_, _) async => ToolResult(exitCode: 0, stdout: '', stderr: ''),
          ),
          git: GitState.none('/repo'),
          environment: const {
            'GITHUB_ACTIONS': 'true',
            'ACTIONS_ID_TOKEN_REQUEST_URL': 'https://token.actions.example',
            'ACTIONS_ID_TOKEN_REQUEST_TOKEN': 'secret-token',
          },
        ),
        unit,
        signIn: true,
      );
      expect(oidc.problem, isNull);
      expect(oidc.note, 'GitHub Actions OIDC');

      var waited = 0;
      final registry = FakeRegistry(const {});
      final inspector = Inspector(
        registry: registry,
        pubDev: registry,
        git: GitState.none('/repo'),
      );
      final confirmed = await module.confirm(
        TargetReleaseContext(
          reads: inspector.targetReads,
          tools: RecordingTools(),
          release: release,
          stage: null,
          progress: Rows(const []),
          wait: (_) async => waited++,
          confirmDeadline: const Duration(minutes: 10),
          confirmInterval: const Duration(seconds: 5),
        ),
        unit,
        release.targets.single,
        const TargetActOutcome(ok: false, mayHaveActed: false),
      );
      expect(confirmed.isAbsent, isTrue);
      expect(waited, 0);
    },
  );

  test(
    'rk status still suggests the ready unreleased unit when a sibling has RK-MONO-004',
    () async {
      final tree = MemorySourceTree({
        'release.toml': '''
schema = 3

[release.core]
path = "packages/core"
tag = "v{version}"
publish = ["git-tag", "pub.dev"]

[release.cli]
path = "packages/cli"
tag = "cli-v{version}"
publish = ["git-tag", "pub.dev"]
''',
        'packages/core/pubspec.yaml':
            'name: core\nversion: 1.0.0\nenvironment:\n  sdk: ^3.10.4\n',
        'packages/core/CHANGELOG.md': '## 1.0.0\n\n- Initial.\n',
        'packages/cli/pubspec.yaml':
            'name: cli\nversion: 1.0.0\nenvironment:\n  sdk: ^3.10.4\n',
        'packages/cli/CHANGELOG.md': '## 1.0.0\n\n- Initial.\n',
      });
      final problems = Diagnostics();
      final config = ReleaseConfig.parse(
        tree.read('release.toml')!,
        'release.toml',
        problems,
      )!;
      final resolution = Resolution.resolve(config, tree, problems)!;
      final git = GitState(
        root: '/repo',
        head: _head,
        headTree: _head,
        branch: 'main',
        isClean: true,
        uncommitted: const [],
        headIsPushed: true,
        tags: const ['v1.0.0'],
        tagObjects: const {'v1.0.0': _tagObject},
        tagTargets: const {'v1.0.0': _otherHead},
        signingConfigured: false,
        originUrl: 'owner/repo',
      );
      final registry = FakeRegistry({
        'core': ['1.0.0'],
      });
      final tools = _CallbackTools((exe, args) async {
        if (exe == 'git' && args.contains('ls-remote')) {
          return ToolResult(
            exitCode: 0,
            stdout:
                '$_tagObject\trefs/tags/v1.0.0\n'
                '$_otherHead\trefs/tags/v1.0.0^{}\n',
            stderr: '',
          );
        }
        if (exe == 'git' && args.contains('diff-tree')) {
          return ToolResult(exitCode: 1, stdout: '', stderr: '');
        }
        if (exe == 'git' && args.first == 'cat-file') {
          return ToolResult(
            exitCode: 0,
            stdout:
                'object $_otherHead\n'
                'type commit\n'
                'tag v1.0.0\n'
                'tagger Test <t@e> 0 +0000\n\n'
                'core 1.0.0\n\n'
                'release-manifest-sha256: ${'a' * 64}\n',
            stderr: '',
          );
        }
        return ToolResult(exitCode: 0, stdout: '', stderr: '');
      });
      final status = await StatusCommand(
        resolution: resolution,
        tree: tree,
        git: git,
        inspector: Inspector(
          registry: registry,
          pubDev: registry,
          git: git,
          tools: tools,
          repository: 'owner/repo',
        ),
        output: Output(sink: (_) {}, isTerminal: false),
      ).collect();

      expect(status.issues.map((i) => i.diagnostic.code), ['RK-MONO-004']);
      expect(status.nextCommand, 'rk stage cli');
    },
  );
}

final class _CallbackTools implements Tools {
  _CallbackTools(this._handler);

  final Future<ToolResult> Function(String executable, List<String> arguments)
  _handler;

  @override
  Future<ToolResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout,
    List<int>? stdin,
  }) => _handler(executable, arguments);

  @override
  Future<int> runInteractive(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async => 0;
}

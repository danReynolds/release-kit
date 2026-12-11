import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:rk/src/builds/capability.dart';
import 'package:rk/src/commands/clean.dart';
import 'package:rk/src/commands/doctor.dart';
import 'package:rk/src/commands/init.dart';
import 'package:rk/src/commands/release.dart';
import 'package:rk/src/engine/config.dart';
import 'package:rk/src/engine/diagnostic.dart';
import 'package:rk/src/engine/git.dart';
import 'package:rk/src/engine/init_plan.dart';
import 'package:rk/src/engine/inspect.dart';
import 'package:rk/src/engine/receipt.dart';
import 'package:rk/src/engine/registry.dart';
import 'package:rk/src/engine/release_choice.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/engine/stage.dart';
import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/engine/version.dart';
import 'package:rk/src/installations/manager.dart';
import 'package:rk/src/installations/model.dart';
import 'package:rk/src/output/output.dart';
import 'package:rk/src/targets/pub_dev/client.dart';
import 'package:rk/src/tui/use_picker.dart';
import 'package:test/test.dart';

import 'scripted_tools.dart';
import 'support/memory_source_tree.dart';

class _BlockingTools implements Tools {
  _BlockingTools(this._handler);

  final Future<ToolResult> Function(String key) _handler;
  final List<String> started = [];

  @override
  Future<ToolResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout,
    List<int>? stdin,
  }) {
    final key = '$executable ${arguments.join(' ')}'.trim();
    started.add(key);
    return _handler(key);
  }

  @override
  Future<int> runInteractive(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) => throw UnimplementedError();
}

class _StubRegistry implements RegistryReader {
  _StubRegistry(this.versionsByPackage);

  final Map<String, List<Version>> versionsByPackage;

  @override
  Future<RegistryPackage?> lookup(String package) async {
    final versions = versionsByPackage[package];
    if (versions == null) return null;
    return RegistryPackage(
      name: package,
      versions: [
        for (final version in versions)
          PublishedVersion(
            version: version,
            archiveSha256: 'a' * 64,
            published: DateTime.utc(2026, 1, 1),
          ),
      ],
    );
  }

  @override
  Future<PublishedVersion?> lookupVersion(
    String package,
    Version version,
  ) async {
    final pkg = await lookup(package);
    return pkg?.at(version);
  }

  @override
  void forget(String package) {}
}

void main() {
  group('rk init standalone CLI and Cargo discovery', () {
    test(
      'auto-selects git-tag, github-release, and binary for publish_to: none CLIs',
      () async {
        final tree = MemorySourceTree({
          'pubspec.yaml': '''
name: my_cli
version: 0.4.0
publish_to: none
executables:
  mycli:
''',
        }, description: '/repo/my_cli');
        final written = <String, String>{};
        final output = Output(sink: (_) {}, isTerminal: false, useColor: false);
        final code = await InitCommand(
          tree: tree,
          output: output,
          origin: 'owner/my_cli',
          gitBound: true,
          hasRemote: true,
          capabilities: HostCapabilities(
            hostPlatform: 'macos-arm64',
            containerRuntime: null,
          ),
          write: (path, contents) => written[path] = contents,
          yes: true,
        ).run();

        expect(code, ExitCodes.ok);
        final toml = written['release.toml']!;
        expect(toml, contains('[release.my_cli]'));
        expect(toml, contains('git-tag'));
        expect(toml, contains('github-release'));
        expect(toml, contains('binary.platforms'));

        // And the generated config resolves cleanly end-to-end.
        final problems = Diagnostics();
        final parsed = ReleaseConfig.parse(toml, 'release.toml', problems)!;
        final resolved = Resolution.resolve(parsed, tree, problems);
        expect(resolved, isNotNull, reason: problems.found.join('\n'));
      },
    );

    test('notes discovered Cargo.toml crates that need a build command', () {
      final tree = MemorySourceTree({
        'Cargo.toml': '[package]\nname = "fast_tool"\nversion = "0.2.0"\n',
      });
      final plan = InitPlan.discover(
        tree: tree,
        gitBound: true,
        hasRemote: true,
        githubRepository: 'owner/fast_tool',
        platformCapabilities: const [
          PlatformCapability('macos-arm64', Capability.native),
        ],
      );

      expect(
        plan.notices.any(
          (notice) =>
              notice.contains('fast_tool') && notice.contains('build command'),
        ),
        isTrue,
        reason: plan.notices.join('\n'),
      );
      expect(
        plan.candidates.where((c) => c.selected.contains(ReleaseChoice.pubDev)),
        isEmpty,
      );
    });
  });

  group('rk doctor', () {
    test('passes when all local prerequisites are satisfied', () async {
      final tree = MemorySourceTree({
        'pubspec.yaml': 'name: tool\nversion: 1.0.0\nexecutables:\n  tool:\n',
        'tool/linux.Dockerfile': 'FROM ubuntu:22.04\n',
      }, description: '/repo/tool');
      final diagnostics = Diagnostics();
      final resolution = Resolution.resolve(
        ReleaseConfig.parse(
          '''
schema = 3
[release.cli]
tag = "v{version}"
homebrew.tap = "owner/homebrew-tap"
publish = ["git-tag", "github-release", "homebrew"]
binary.platforms = ["linux-x64"]
binary.linux_dockerfile = "tool/linux.Dockerfile"
''',
          'release.toml',
          diagnostics,
        )!,
        tree,
        diagnostics,
      )!;
      final tools = RecordingTools(
        answers: (key) => switch (key) {
          'git --version' => ok('git version 2.45.0'),
          'git config --bool tag.gpgSign' => ok('false'),
          'gh auth status --active --hostname github.com' => ok(''),
          'gh repo view owner/homebrew-tap --json viewerPermission' => ok(
            '{"viewerPermission":"ADMIN"}',
          ),
          _ => null,
        },
      );
      final buffer = StringBuffer();
      final output = Output(
        sink: buffer.write,
        isTerminal: false,
        useColor: false,
      );
      final code = await DoctorCommand(
        output: output,
        tools: tools,
        capabilities: HostCapabilities(
          hostPlatform: 'macos-arm64',
          containerRuntime: 'docker',
        ),
        resolution: resolution,
        tree: tree,
        git: GitState(
          root: '/repo/tool',
          head: 'a' * 40,
          branch: 'main',
          isClean: true,
          uncommitted: const [],
          headIsPushed: true,
          hasRemote: true,
          aheadOfUpstream: 0,
          tags: const [],
          signingConfigured: false,
          originUrl: 'owner/tool',
        ),
        environment: const {},
      ).run();

      expect(code, ExitCodes.ok, reason: buffer.toString());
      final doc = jsonDecode(output.report.encode(exit: code)) as Map;
      final checks = (doc['doctor'] as Map)['checks'] as List;
      expect(
        checks.every((check) => (check as Map)['status'] == 'ok'),
        isTrue,
        reason: '$checks',
      );
    });

    test(
      'fails when tap is read-only or container runtime is missing',
      () async {
        final tree = MemorySourceTree({
          'pubspec.yaml': 'name: tool\nversion: 1.0.0\nexecutables:\n  tool:\n',
          'tool/linux.Dockerfile': 'FROM ubuntu:22.04\n',
        }, description: '/repo/tool');
        final diagnostics = Diagnostics();
        final resolution = Resolution.resolve(
          ReleaseConfig.parse(
            '''
schema = 3
[release.cli]
tag = "v{version}"
homebrew.tap = "owner/homebrew-tap"
publish = ["git-tag", "github-release", "homebrew"]
binary.platforms = ["linux-x64"]
binary.linux_dockerfile = "tool/linux.Dockerfile"
''',
            'release.toml',
            diagnostics,
          )!,
          tree,
          diagnostics,
        )!;
        final tools = RecordingTools(
          answers: (key) => switch (key) {
            'git --version' => ok('git version 2.45.0'),
            'git config --bool tag.gpgSign' => ok('false'),
            'gh auth status --active --hostname github.com' => ok(''),
            'gh repo view owner/homebrew-tap --json viewerPermission' => ok(
              '{"viewerPermission":"READ"}',
            ),
            _ => null,
          },
        );
        final buffer = StringBuffer();
        final output = Output(
          sink: buffer.write,
          isTerminal: false,
          useColor: false,
        );
        final code = await DoctorCommand(
          output: output,
          tools: tools,
          capabilities: HostCapabilities(
            hostPlatform: 'macos-arm64',
            containerRuntime: null,
          ),
          resolution: resolution,
          tree: tree,
          git: GitState(
            root: '/repo/tool',
            head: 'a' * 40,
            branch: 'main',
            isClean: true,
            uncommitted: const [],
            headIsPushed: true,
            hasRemote: true,
            aheadOfUpstream: 0,
            tags: const [],
            signingConfigured: false,
            originUrl: 'owner/tool',
          ),
          environment: const {},
        ).run();

        expect(code, ExitCodes.refused);
        expect(buffer.toString(), contains('push access required'));
        expect(buffer.toString(), contains('Docker/Podman not running'));
      },
    );

    test(
      'runs independent checks concurrently and streams live terminal progress',
      () async {
        final tree = MemorySourceTree({
          'pubspec.yaml': 'name: tool\nversion: 1.0.0\nexecutables:\n  tool:\n',
          'tool/linux.Dockerfile': 'FROM ubuntu:22.04\n',
        }, description: '/repo/tool');
        final diagnostics = Diagnostics();
        final resolution = Resolution.resolve(
          ReleaseConfig.parse(
            '''
schema = 3
[release.cli]
tag = "v{version}"
homebrew.tap = "owner/homebrew-tap"
publish = ["git-tag", "github-release", "homebrew"]
binary.platforms = ["linux-x64"]
binary.linux_dockerfile = "tool/linux.Dockerfile"
''',
            'release.toml',
            diagnostics,
          )!,
          tree,
          diagnostics,
        )!;

        final gitRelease = Completer<ToolResult>();
        final ghRelease = Completer<ToolResult>();
        final tapRelease = Completer<ToolResult>();
        final tools = _BlockingTools((key) {
          return switch (key) {
            'git --version' => gitRelease.future,
            'git config --bool tag.gpgSign' => Future.value(ok('false')),
            'gh auth status --active --hostname github.com' => ghRelease.future,
            'gh repo view owner/homebrew-tap --json viewerPermission' =>
              tapRelease.future,
            _ => Future.value(ToolResult(exitCode: 1, stdout: '', stderr: '')),
          };
        });

        final buffer = StringBuffer();
        final output = Output(
          sink: buffer.write,
          isTerminal: true,
          useColor: false,
          terminalWidth: 100,
        );
        final runFuture = DoctorCommand(
          output: output,
          tools: tools,
          capabilities: HostCapabilities(
            hostPlatform: 'macos-arm64',
            containerRuntime: 'docker',
          ),
          resolution: resolution,
          tree: tree,
          git: GitState(
            root: '/repo/tool',
            head: 'a' * 40,
            branch: 'main',
            isClean: true,
            uncommitted: const [],
            headIsPushed: true,
            hasRemote: true,
            aheadOfUpstream: 0,
            tags: const [],
            signingConfigured: false,
            originUrl: 'owner/tool',
          ),
          environment: const {},
        ).run();

        // Give the zero-delay timer a turn to paint live progress while both
        // git and gh are still blocked.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          tools.started,
          containsAll([
            'git --version',
            'gh auth status --active --hostname github.com',
          ]),
          reason: 'independent probes must launch concurrently',
        );
        expect(buffer.toString(), contains('Doctor · tool'));
        expect(buffer.toString(), contains('checking'));
        expect(buffer.toString(), contains('waiting on GitHub CLI'));

        gitRelease.complete(ok('git version 2.45.0'));
        ghRelease.complete(ok(''));
        tapRelease.complete(ok('{"viewerPermission":"ADMIN"}'));

        final code = await runFuture;
        expect(code, ExitCodes.ok, reason: buffer.toString());
        final doc = jsonDecode(output.report.encode(exit: code)) as Map;
        final names = [
          for (final check in (doc['doctor'] as Map)['checks'] as List)
            (check as Map)['name'],
        ];
        expect(
          names,
          equals([
            'Git',
            'GitHub CLI',
            'Homebrew tap',
            'Container runtime',
            'Linux Dockerfile',
          ]),
        );
      },
    );
  });

  group('rk clean --stale and disk usage', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('rk-clean-stale-'));
    tearDown(() => root.deleteSync(recursive: true));

    String writeStage(String commit, {required String unit}) {
      final id = StageId.of(
        commit: commit,
        tree: 't' * 40,
        plan: {
          'unit': {'name': unit, 'version': '1.0.0'},
        },
      );
      final dir = Directory('${root.path}/.rk/work/stages/${id.id}')
        ..createSync(recursive: true);
      File('${dir.path}/payload.bin').writeAsBytesSync(List.filled(2048, 7));
      final receipt = Receipt(
        stage: id,
        plan: {
          'unit': {'name': unit, 'version': '1.0.0'},
        },
        producers: const {Receipt.barrier: {}},
        files: const {},
      );
      File('${dir.path}/stage.json').writeAsStringSync(receipt.encode());
      return id.id;
    }

    test(
      'removes only stale stages, keeps HEAD stage, and displays disk usage',
      () async {
        final headCommit = 'a' * 40;
        final oldCommit = 'b' * 40;
        final currentId = writeStage(headCommit, unit: 'cli');
        final staleId = writeStage(oldCommit, unit: 'cli');
        File('${root.path}/.rk/cache/linux-pub-cache/pkg.bin')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(List.filled(4096, 1));

        final buffer = StringBuffer();
        final output = Output(
          sink: buffer.write,
          isTerminal: false,
          useColor: false,
        );
        final code = await CleanCommand(
          stages: Stages(root.path),
          output: output,
          yes: true,
          staleOnly: true,
          currentCommit: headCommit,
        ).run();

        expect(code, ExitCodes.ok, reason: buffer.toString());
        expect(
          Directory('${root.path}/.rk/work/stages/$currentId').existsSync(),
          isTrue,
        );
        expect(
          Directory('${root.path}/.rk/work/stages/$staleId').existsSync(),
          isFalse,
        );
        expect(buffer.toString(), contains('KB'));
        expect(buffer.toString(), contains('build cache'));
        expect(buffer.toString(), contains('1 current stage'));

        // Re-running --stale now finds nothing to remove and reports kept count.
        final secondBuf = StringBuffer();
        final secondOut = Output(
          sink: secondBuf.write,
          isTerminal: false,
          useColor: false,
        );
        final secondCode = await CleanCommand(
          stages: Stages(root.path),
          output: secondOut,
          yes: true,
          staleOnly: true,
          currentCommit: headCommit,
        ).run();
        expect(secondCode, ExitCodes.ok);
        expect(secondBuf.toString(), contains('no stale staged release work'));
        expect(secondBuf.toString(), contains('kept 1 current stage'));
      },
    );
  });

  group('idempotent release when git-tag is already published', () {
    test('does not refuse with RK-GIT-003 when everything is already released '
        'on a detached HEAD', () async {
      const head = '1111111111111111111111111111111111111111';
      const tagObj = '2222222222222222222222222222222222222222';
      final tree = MemorySourceTree({
        'pubspec.yaml': 'name: core\nversion: 1.0.0\n',
        'CHANGELOG.md': '# Changelog\n\n## 1.0.0\n\n- Initial release.\n',
      }, description: '/repo/core');
      final diagnostics = Diagnostics();
      final resolution = Resolution.resolve(
        ReleaseConfig.parse(
          '''
schema = 3
[release.core]
tag = "v{version}"
publish = ["git-tag", "pub.dev"]
''',
          'release.toml',
          diagnostics,
        )!,
        tree,
        diagnostics,
      )!;
      final git = GitState(
        root: '/repo/core',
        head: head,
        branch: null, // detached HEAD -> unpushedProblem() returns RK-GIT-003
        isClean: true,
        uncommitted: const [],
        headIsPushed: false,
        hasRemote: true,
        aheadOfUpstream: null,
        tags: const ['v1.0.0'],
        tagObjects: const {'v1.0.0': tagObj},
        tagTargets: const {'v1.0.0': head},
        signingConfigured: false,
        originUrl: 'owner/core',
      );
      final tools = RecordingTools(
        answers: (key) => switch (key) {
          'git ls-remote origin refs/tags/v1.0.0' ||
          'git ls-remote --tags origin' => ok(
            '$tagObj\trefs/tags/v1.0.0\n$head\trefs/tags/v1.0.0^{}\n',
          ),
          'git cat-file tag $tagObj' => ok(
            'object $head\ntype commit\ntag v1.0.0\n'
            'tagger Dev <d@e> 1 +0000\n\n'
            'core 1.0.0\n\n'
            'release-manifest-sha256: ${'c' * 64}\n',
          ),
          _ => null,
        },
      );
      final registry = _StubRegistry({
        'core': [Version.tryParse('1.0.0')!],
      });
      final buffer = StringBuffer();
      final output = Output(
        sink: buffer.write,
        isTerminal: false,
        useColor: false,
      );
      final code = await ReleaseCommand(
        resolution: resolution,
        tree: tree,
        git: git,
        inspector: Inspector(
          registry: registry,
          pubDev: PubDevTarget(registry: registry),
          git: git,
          tools: tools,
          repository: 'owner/core',
        ),
        tools: tools,
        output: output,
        confirm: (_) async => fail('nothing left to release'),
        allowInteractiveTools: false,
        capabilities: HostCapabilities(
          hostPlatform: 'macos-arm64',
          containerRuntime: null,
        ),
      ).run();

      expect(code, ExitCodes.ok, reason: buffer.toString());
      final doc = jsonDecode(output.report.encode(exit: code)) as Map;
      expect(doc['problems'], isEmpty);
    });
  });

  group('rk use TUI live toggle and explicit rebuild', () {
    test(
      'UsePicker queues live-mode toggle and force-rebuild operations cleanly',
      () async {
        final scratch = Directory.systemTemp.createTempSync('rk-use-tui-');
        addTearDown(() => scratch.deleteSync(recursive: true));
        File('${scratch.path}/bin/tool.dart')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('void main() {}\n');
        final tree = MemorySourceTree({
          'pubspec.yaml': 'name: tool\nversion: 1.0.0\nexecutables:\n  tool:\n',
        }, description: scratch.path);
        final diagnostics = Diagnostics();
        final resolution = Resolution.resolve(
          ReleaseConfig.parse(
            'schema = 3\n[release.cli]\nbinary.platforms = ["macos-arm64"]\n',
            'release.toml',
            diagnostics,
          )!,
          tree,
          diagnostics,
        )!;
        final project = executableProjects(resolution, scratch.path).single;
        final compiledState = ProjectInstallations(
          project,
          {
            InstallationSource.local: SourceInspection(
              installation: Installation(
                source: InstallationSource.local,
                version: '1.0.0',
                checkout: scratch.path,
                location: '/data/local/123',
                commands: const {},
              ),
            ),
          },
          selected: InstallationSource.local,
          resolvedCommands: const {'tool': '/data/bin/tool'},
          currentSources: const {'tool': InstallationSource.local},
          routing: const [],
        );
        final liveState = ProjectInstallations(
          project,
          {
            InstallationSource.local: SourceInspection(
              installation: Installation(
                source: InstallationSource.local,
                version: '1.0.0',
                location: scratch.path,
                commands: const {},
              ),
            ),
          },
          selected: InstallationSource.local,
          resolvedCommands: const {'tool': '/data/bin/tool'},
          currentSources: const {'tool': InstallationSource.local},
          routing: const [],
        );

        final performed = <Operation>[];
        final picker = UsePicker(
          states: [compiledState],
          refresh: () async => [compiledState],
          check: (_, _, _) async => throw UnimplementedError(),
          perform: (op, _) async {
            performed.add(op);
            return 'ok';
          },
          close: () {},
        );
        addTearDown(picker.dispose);

        expect(picker.isLocalLive(compiledState), isFalse);
        expect(picker.isLocalLive(liveState), isTrue);

        await picker.toggleLocalLive(compiledState);
        expect(performed.last.live, isTrue);
        expect(performed.last.forceRebuild, isFalse);

        await picker.toggleLocalLive(liveState);
        expect(performed.last.live, isFalse);
        expect(performed.last.forceRebuild, isFalse);

        await picker.rebuildLocal(compiledState);
        expect(performed.last.live, isFalse);
        expect(performed.last.forceRebuild, isTrue);
      },
    );
  });
}

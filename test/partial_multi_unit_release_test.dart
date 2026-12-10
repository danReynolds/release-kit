import 'dart:convert';
import 'dart:io';

import 'package:rk/src/builds/capability.dart';
import 'package:rk/src/commands/release.dart';
import 'package:rk/src/engine/config.dart';
import 'package:rk/src/engine/diagnostic.dart';
import 'package:rk/src/engine/git.dart';
import 'package:rk/src/engine/inspect.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/engine/stage.dart';
import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/output/output.dart';
import 'package:rk/src/output/report.dart';
import 'package:test/test.dart';

import 'status_test.dart' show FakeRegistry;
import 'support/memory_source_tree.dart';

const _head = '1111111111111111111111111111111111111111';
const _releasedHead = 'bc4ca9ea9a4be37440a1827197eac71b8d2c4168';
const _tagObject = '2222222222222222222222222222222222222222';
const _otherTagObject = '3333333333333333333333333333333333333333';

void main() {
  late _Harness harness;

  setUp(() => harness = _Harness());
  tearDown(() => harness.close());

  test(
    'multi-unit stage shows released vs unreleased and proceeds when confirmed',
    () async {
      final prompts = <String>[];
      final run = await harness.run(
        stageOnly: true,
        confirm: (prompt) async {
          prompts.add(prompt);
          return 'y';
        },
      );

      expect(run.code, ExitCodes.ok, reason: run.text);
      expect(prompts, ['Continue staging only cli 0.5.1? [y/N] ']);
      expect(run.text, contains('Already released (will be skipped)'));
      expect(run.text, contains('core 0.5.1'));
      expect(run.text, contains('released from bc4ca9e; 1 file changed since'));
      expect(run.text, contains('packages/core/test/core_test.dart'));
      expect(run.text, contains('Not yet released (will stage)'));
      expect(run.text, contains('cli 0.5.1'));
      expect(
        run.text,
        contains('depends on workspace core (source differs from bc4ca9e)'),
      );
      expect(run.text, contains('cli 0.5.1 staged successfully'));
      expect(run.text, contains('Ready to publish: rk release cli'));
      expect(harness.tools.stagedPackages, ['packages/cli']);
      expect(harness.tools.publishedPackages, isEmpty);
    },
  );

  test(
    'multi-unit release confirms skip then authorizes and publishes only unreleased',
    () async {
      final prompts = <String>[];
      final run = await harness.run(
        stageOnly: false,
        confirm: (prompt) async {
          prompts.add(prompt);
          return 'yes';
        },
      );

      expect(run.code, ExitCodes.ok, reason: run.text);
      expect(prompts, [
        'Continue releasing only cli 0.5.1? [y/N] ',
        'Release cli 0.5.1? [y/N] ',
      ]);
      expect(run.text, contains('Release order: cli 0.5.1'));
      expect(harness.tools.pushedTags, ['cli-v0.5.1']);
      expect(harness.tools.publishedPackages, ['cli']);
    },
  );

  for (final answer in ['n', '', null]) {
    test(
      'declining ($answer) stops before staging or publishing anything',
      () async {
        final run = await harness.run(
          stageOnly: true,
          confirm: (_) async => answer,
        );

        expect(run.code, ExitCodes.refused);
        expect(harness.tools.stagedPackages, isEmpty);
        expect(harness.tools.publishedPackages, isEmpty);
        expect(
          run.text,
          contains(
            answer == null
                ? 'No confirmation received; nothing was staged.'
                : 'Cancelled; nothing was staged.',
          ),
        );
        expect(
          run.text,
          contains('Or run rk stage cli to stage only the unreleased unit.'),
        );
        expect(run.text, contains('rk stage cli'));
        expect(run.report['rerun_helps'], isFalse);
        expect(
          (run.report['problems'] as List).cast<Map>().single['code'],
          'RK-MONO-004',
        );
        expect(run.report['next'], ['rk stage cli']);
      },
    );
  }

  test('--yes fails closed without prompting on source drift', () async {
    final run = await harness.run(
      stageOnly: false,
      assumeYes: true,
      confirm: (_) async => fail('--yes must not bypass source drift'),
    );

    expect(run.code, ExitCodes.refused);
    expect(harness.tools.stagedPackages, isEmpty);
    expect(harness.tools.publishedPackages, isEmpty);
    expect(run.text, contains('Already released'));
    expect(run.text, isNot(contains('will be skipped')));
    expect(run.text, contains('Not yet released'));
    expect(
      run.text,
      contains('Or run rk release cli to release only the unreleased unit.'),
    );
    expect(run.report['rerun_helps'], isFalse);
    expect(
      (run.report['problems'] as List).cast<Map>().single['code'],
      'RK-MONO-004',
    );
    expect(run.report['next'], ['rk release cli']);
  });

  test('non-interactive run fails closed with scoped remedy', () async {
    final run = await harness.run(stageOnly: true, confirm: null);

    expect(run.code, ExitCodes.refused);
    expect(harness.tools.stagedPackages, isEmpty);
    expect(run.text, contains('Already released'));
    expect(run.text, contains('Not yet released'));
    expect(run.report['rerun_helps'], isFalse);
    expect(
      (run.report['problems'] as List).cast<Map>().single['code'],
      'RK-MONO-004',
    );
    expect(run.report['next'], ['rk stage cli']);
  });

  test('explicit single-unit run refuses without prompting', () async {
    final run = await harness.run(
      stageOnly: true,
      only: 'core',
      confirm: (_) async => fail('explicit unit must not prompt to skip'),
    );

    expect(run.code, ExitCodes.refused);
    expect(
      run.text,
      contains('version 0.5.1 is already released from different source'),
    );
    expect(run.text, isNot(contains('Already released (will be skipped)')));
  });

  test('all units drifted refuses without prompting', () async {
    harness.markDrifted('cli', 'cli-v0.5.1', ['packages/cli/lib/cli.dart']);
    final run = await harness.run(
      stageOnly: true,
      confirm: (_) async => fail('no unreleased unit exists to continue with'),
    );

    expect(run.code, ExitCodes.refused);
    expect(run.text, isNot(contains('Already released (will be skipped)')));
    expect(
      (run.report['problems'] as List).cast<Map>().single['code'],
      'RK-MONO-004',
    );
  });

  test(
    'three-unit repo lists unchanged and drifted released units distinctly',
    () async {
      final three = _Harness(includeBase: true);
      addTearDown(three.close);
      final prompts = <String>[];
      final run = await three.run(
        stageOnly: true,
        confirm: (prompt) async {
          prompts.add(prompt);
          return 'y';
        },
      );

      expect(run.code, ExitCodes.ok, reason: run.text);
      expect(prompts, ['Continue staging only cli 0.5.1? [y/N] ']);
      expect(run.text, contains('base 0.5.1'));
      expect(run.text, contains('unchanged since release'));
      expect(run.text, contains('core 0.5.1'));
      expect(run.text, contains('released from bc4ca9e; 1 file changed since'));
      expect(three.tools.stagedPackages, ['packages/cli']);
    },
  );

  test(
    'half-finished earlier release is not treated as already released',
    () async {
      // core has its tag on an earlier commit, but pub.dev is NOT published.
      harness.registry.published.remove('core');
      final run = await harness.run(
        stageOnly: true,
        confirm: (_) async =>
            fail('unfinished earlier release must not be skipped'),
      );

      expect(run.code, ExitCodes.refused);
      expect(harness.tools.stagedPackages, isEmpty);
      expect(run.text, isNot(contains('Already released (will be skipped)')));
    },
  );
}

final class _Harness {
  _Harness({this.includeBase = false})
    : root = Directory.systemTemp.createTempSync('rk-partial-multi-') {
    _writeFixture();
    tools = _FakeTools(
      root: root.path,
      registry: registry,
      remoteTags: {
        'v0.5.1': (_tagObject, _releasedHead),
        if (includeBase) 'base-v0.5.1': (_otherTagObject, _releasedHead),
      },
      unchangedPaths: {if (includeBase) 'packages/base'},
      changedPathsByDir: {
        'packages/core': ['packages/core/test/core_test.dart'],
      },
    );
  }

  final bool includeBase;
  final Directory root;
  final registry = FakeRegistry({
    'core': ['0.5.1'],
    'base': ['0.5.1'],
  });
  late final _FakeTools tools;
  late final MemorySourceTree source;
  late final Resolution resolution;
  late GitState git;

  void markDrifted(String unit, String tag, List<String> changed) {
    registry.published[unit] = ['0.5.1'];
    tools.remoteTags[tag] = (_otherTagObject, _releasedHead);
    tools.changedPathsByDir['packages/$unit'] = changed;
    git = GitState(
      root: root.path,
      head: _head,
      headTree: _head,
      branch: 'main',
      isClean: true,
      uncommitted: const [],
      headIsPushed: true,
      tags: [...git.tags, tag],
      tagObjects: {...git.tagObjects, tag: _otherTagObject},
      tagTargets: {...git.tagTargets, tag: _releasedHead},
      signingConfigured: false,
      originUrl: 'owner/repo',
    );
  }

  void _writeFixture() {
    final config = StringBuffer('schema = 3\n');
    if (includeBase) {
      config.writeln('''
[release.base]
path = "packages/base"
tag = "base-v{version}"
publish = ["git-tag", "pub.dev"]
''');
    }
    config.writeln('''
[release.core]
path = "packages/core"
tag = "v{version}"
publish = ["git-tag", "pub.dev"]

[release.cli]
path = "packages/cli"
tag = "cli-v{version}"
publish = ["git-tag", "pub.dev"]
''');

    final files = <String, String>{
      'release.toml': config.toString(),
      if (includeBase) ...{
        'packages/base/pubspec.yaml':
            'name: base\nversion: 0.5.1\nenvironment:\n  sdk: ^3.10.4\n',
        'packages/base/CHANGELOG.md': '## 0.5.1\n\n- Release.\n',
      },
      'packages/core/pubspec.yaml':
          'name: core\nversion: 0.5.1\nenvironment:\n  sdk: ^3.10.4\n',
      'packages/core/CHANGELOG.md': '## 0.5.1\n\n- Release.\n',
      'packages/cli/pubspec.yaml':
          'name: cli\nversion: 0.5.1\nenvironment:\n  sdk: ^3.10.4\n'
          'dependencies:\n  core: ^0.5.1\n',
      'packages/cli/CHANGELOG.md': '## 0.5.1\n\n- Release.\n',
    };
    for (final entry in files.entries) {
      final file = File('${root.path}/${entry.key}')
        ..parent.createSync(recursive: true);
      file.writeAsStringSync(entry.value);
    }

    source = MemorySourceTree(files, description: root.path);
    final problems = Diagnostics();
    final parsed = ReleaseConfig.parse(
      source.read('release.toml')!,
      'release.toml',
      problems,
    )!;
    resolution = Resolution.resolve(parsed, source, problems)!;
    expect(problems.found, isEmpty);

    git = GitState(
      root: root.path,
      head: _head,
      headTree: _head,
      branch: 'main',
      isClean: true,
      uncommitted: const [],
      headIsPushed: true,
      tags: ['v0.5.1', if (includeBase) 'base-v0.5.1'],
      tagObjects: {
        'v0.5.1': _tagObject,
        if (includeBase) 'base-v0.5.1': _otherTagObject,
      },
      tagTargets: {
        'v0.5.1': _releasedHead,
        if (includeBase) 'base-v0.5.1': _releasedHead,
      },
      signingConfigured: false,
      originUrl: 'owner/repo',
    );
  }

  Future<({int code, String text, Map<String, Object?> report})> run({
    required bool stageOnly,
    required Future<String?> Function(String prompt)? confirm,
    bool assumeYes = false,
    String? only,
  }) async {
    final buffer = StringBuffer();
    final report = Report(stageOnly ? 'stage' : 'release');
    final output = Output(
      sink: buffer.write,
      isTerminal: false,
      report: report,
    );
    final inspector = Inspector(
      registry: registry,
      pubDev: registry,
      git: git,
      tools: tools,
      repository: git.originUrl,
    );
    final code = await ReleaseCommand(
      resolution: resolution,
      tree: source,
      git: git,
      inspector: inspector,
      tools: tools,
      capabilities: HostCapabilities.inspect(),
      output: output,
      confirm: confirm,
      assumeYes: assumeYes,
      allowInteractiveTools: false,
      stageOnly: stageOnly,
      stageFor: (unit) => Stages(root.path).of(unit, git, source),
      wait: (_) async {},
    ).run(only: only);
    output.close();
    final decoded =
        jsonDecode(report.encode(exit: code)) as Map<String, Object?>;
    return (code: code, text: buffer.toString(), report: decoded);
  }

  void close() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  }
}

final class _FakeTools implements Tools {
  _FakeTools({
    required this.root,
    required this.registry,
    required this.remoteTags,
    required this.unchangedPaths,
    required this.changedPathsByDir,
  });

  final String root;
  final FakeRegistry registry;
  final Map<String, (String object, String commit)> remoteTags;
  final Set<String> unchangedPaths;
  final Map<String, List<String>> changedPathsByDir;

  final stagedPackages = <String>[];
  final pushedTags = <String>[];
  final publishedPackages = <String>[];
  final _localTags = <String, (String object, String body)>{};

  @override
  Future<ToolResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout,
    List<int>? stdin,
  }) async {
    if (executable == 'git') {
      return _git(arguments);
    }
    if (executable == 'dart') {
      return _dart(arguments, workingDirectory: workingDirectory);
    }
    return ToolResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<int> runInteractive(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async => 0;

  ToolResult _git(List<String> args) {
    final normalized = args.firstOrNull == '--no-optional-locks'
        ? args.sublist(1)
        : args;
    if (normalized.isEmpty) {
      return ToolResult(exitCode: 0, stdout: '', stderr: '');
    }
    if (normalized.first == 'ls-remote') {
      final lines = StringBuffer();
      for (final entry in remoteTags.entries) {
        final (obj, commit) = entry.value;
        lines.writeln('$obj\trefs/tags/${entry.key}');
        lines.writeln('$commit\trefs/tags/${entry.key}^{}');
      }
      return ToolResult(exitCode: 0, stdout: lines.toString(), stderr: '');
    }
    if (normalized.contains('diff-tree')) {
      final sep = normalized.indexOf('--');
      final paths = sep >= 0 ? normalized.sublist(sep + 1) : const <String>[];
      if (normalized.contains('--quiet')) {
        final unchanged =
            paths.isNotEmpty && paths.every(unchangedPaths.contains);
        return ToolResult(exitCode: unchanged ? 0 : 1, stdout: '', stderr: '');
      }
      if (normalized.contains('--name-only')) {
        final changed = [for (final dir in paths) ...?changedPathsByDir[dir]];
        return ToolResult(
          exitCode: 0,
          stdout: changed.isEmpty ? '' : '${changed.join('\u0000')}\u0000',
          stderr: '',
        );
      }
    }
    if (normalized.first == 'cat-file' && normalized.length >= 3) {
      final id = normalized[2];
      for (final local in _localTags.values) {
        if (local.$1 == id) {
          return ToolResult(exitCode: 0, stdout: local.$2, stderr: '');
        }
      }
      final digest = 'a' * 64;
      return ToolResult(
        exitCode: 0,
        stdout:
            'object $_releasedHead\n'
            'type commit\n'
            'tag v0.5.1\n'
            'tagger Test <test@example.com> 0 +0000\n\n'
            'core 0.5.1\n\n'
            'release-manifest-sha256: $digest\n',
        stderr: '',
      );
    }
    if (normalized.first == 'archive') {
      // Materialize tracked files into the target worktree.
      final files = Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => !f.path.contains('/.rk/'));
      final tar = Process.runSync('tar', [
        '-cf',
        '-',
        '-C',
        root,
        for (final f in files) f.path.substring(root.length + 1),
      ]);
      return ToolResult(
        exitCode: tar.exitCode,
        stdout: latin1.decode(tar.stdout as List<int>),
        stderr: '',
      );
    }
    if (normalized.first == 'tag' && normalized.contains('-a')) {
      final tag = normalized[normalized.indexOf('-a') + 1];
      final fileIdx = normalized.indexOf('-F');
      final message = fileIdx >= 0
          ? File(normalized[fileIdx + 1]).readAsStringSync()
          : '';
      final object = '4' * 40;
      _localTags[tag] = (
        object,
        'object $_head\ntype commit\ntag $tag\n'
            'tagger Test <test@example.com> 0 +0000\n\n$message',
      );
      return ToolResult(exitCode: 0, stdout: '', stderr: '');
    }
    if (normalized.first == 'rev-parse' &&
        normalized.last.startsWith('refs/tags/')) {
      var tag = normalized.last.substring('refs/tags/'.length);
      if (tag.endsWith('^{tag}')) {
        tag = tag.substring(0, tag.length - '^{tag}'.length);
      }
      final local = _localTags[tag];
      if (local != null) {
        return ToolResult(exitCode: 0, stdout: '${local.$1}\n', stderr: '');
      }
    }
    if (normalized.first == 'push') {
      final ref = normalized.last.split(':').last;
      final tag = ref.startsWith('refs/tags/')
          ? ref.substring('refs/tags/'.length)
          : ref;
      pushedTags.add(tag);
      final local = _localTags[tag];
      if (local != null) {
        remoteTags[tag] = (local.$1, _head);
      }
      return ToolResult(exitCode: 0, stdout: '', stderr: '');
    }
    if (normalized.first == 'config') {
      return ToolResult(exitCode: 0, stdout: '', stderr: '');
    }
    return ToolResult(exitCode: 0, stdout: '', stderr: '');
  }

  ToolResult _dart(List<String> args, {String? workingDirectory}) {
    if (args.length >= 2 && args[0] == 'pub' && args[1] == 'publish') {
      final toArchive = args.indexWhere((a) => a.startsWith('--to-archive='));
      final toArchiveIdx = args.indexOf('--to-archive');
      if (toArchive >= 0 || toArchiveIdx >= 0) {
        final archivePath = toArchive >= 0
            ? args[toArchive].substring('--to-archive='.length)
            : args[toArchiveIdx + 1];
        File(archivePath)
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(const [0x1f, 0x8b, 0x08, 0x00]);
        if (workingDirectory != null) {
          final match = RegExp(r'packages/[^/]+$').firstMatch(workingDirectory);
          if (match != null) stagedPackages.add(match.group(0)!);
        }
        return ToolResult(
          exitCode: 0,
          stdout: 'Package has 0 warnings.\n',
          stderr: '',
        );
      }
      final fromArchiveIdx = args.indexOf('--from-archive');
      if (fromArchiveIdx >= 0) {
        final archivePath = args[fromArchiveIdx + 1];
        final pkg = archivePath.contains('/cli/') ? 'cli' : 'core';
        publishedPackages.add(pkg);
        registry.published.putIfAbsent(pkg, () => []).add('0.5.1');
        return ToolResult(
          exitCode: 0,
          stdout: 'Successfully uploaded package.\n',
          stderr: '',
        );
      }
    }
    if (args.length >= 2 && args[0] == 'pub' && args[1] == 'token') {
      return ToolResult(exitCode: 0, stdout: 'https://pub.dev\n', stderr: '');
    }
    return ToolResult(exitCode: 0, stdout: '', stderr: '');
  }
}

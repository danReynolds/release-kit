import 'dart:convert';
import 'dart:io';

import 'package:rk/src/builds/dart_native.dart';
import 'package:rk/src/builds/macos_identity.dart';
import 'package:rk/src/engine/config.dart';
import 'package:rk/src/engine/diagnostic.dart';
import 'package:rk/src/engine/git.dart';
import 'package:rk/src/engine/process_guard.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/output/output.dart';
import 'package:rk/src/targets/github_release/client.dart';
import 'package:rk/src/targets/homebrew/client.dart';
import 'package:rk/src/targets/homebrew/module.dart';
import 'package:rk/src/targets/target_module.dart';
import 'package:rk/src/transforms/archive.dart';
import 'package:rk/src/transforms/digest.dart';
import 'package:rk/src/transforms/macos.dart';
import 'package:test/test.dart';

import 'scripted_tools.dart';
import 'support/memory_source_tree.dart';

ResolvedUnit _cliUnit({String? tap}) {
  final diagnostics = Diagnostics();
  final tapLine = tap == null ? '' : 'homebrew.tap = "$tap"\n';
  final resolution = Resolution.resolve(
    ReleaseConfig.parse(
      '''
schema = 3
[release.cli]
tag = "v{version}"
${tapLine}publish = ["git-tag", "github-release", "homebrew"]
binary.platforms = ["macos-arm64"]
''',
      'release.toml',
      diagnostics,
    )!,
    MemorySourceTree({
      'pubspec.yaml': 'name: tool\nversion: 1.0.0\nexecutables:\n  tool:\n',
    }),
    diagnostics,
  )!;
  return resolution.unit('cli')!;
}

class _EnvCapturingTools implements Tools {
  _EnvCapturingTools({this.onRun});

  final void Function(String key, Map<String, String>? env)? onRun;
  final List<(String key, Map<String, String>? env)> calls = [];

  @override
  Future<ToolResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    Duration? timeout,
    List<int>? stdin,
  }) async {
    final key = [executable, ...arguments].join(' ');
    calls.add((key, environment));
    onRun?.call(key, environment);
    return ToolResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<int> runInteractive(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async => 0;
}

void main() {
  group('Homebrew tap readiness and git auth', () {
    const module = HomebrewTargetModule();
    final unit = _cliUnit(tap: 'owner/homebrew-tap');

    test('needsSignIn is true for HomebrewTargetModule', () {
      expect(module.needsSignIn, isTrue);
    });

    test('refuses with RK-GITHUB-010 when gh auth status fails', () async {
      final tools = RecordingTools(
        answers: (key) => key == 'gh auth status --active --hostname github.com'
            ? failed('secret token details')
            : null,
      );
      final readiness = await module.ready(
        TargetReadinessContext(
          tools: tools,
          git: GitState.none('/repo'),
          environment: const {},
        ),
        unit,
        signIn: true,
      );
      expect(readiness.problem?.code, 'RK-GITHUB-010');
      expect(readiness.problem?.evidence, isNull);
    });

    test(
      'refuses with RK-BREW-004 when tap is inaccessible or read-only',
      () async {
        for (final response in [
          failed('GraphQL: Could not resolve to a Repository'),
          ok('{"viewerPermission":"READ"}'),
          ok('{"viewerPermission":"TRIAGE"}'),
          ok('{"viewerPermission":"NONE"}'),
        ]) {
          final tools = RecordingTools(
            answers: (key) => switch (key) {
              'gh auth status --active --hostname github.com' => ok(''),
              'gh repo view owner/homebrew-tap --json viewerPermission' =>
                response,
              _ => null,
            },
          );
          final readiness = await module.ready(
            TargetReadinessContext(
              tools: tools,
              git: GitState.none('/repo'),
              environment: const {},
            ),
            unit,
            signIn: true,
          );
          expect(
            readiness.problem?.code,
            'RK-BREW-004',
            reason: 'response: ${response.stdout}${response.stderr}',
          );
        }
      },
    );

    test('accepts ADMIN, MAINTAIN, and WRITE tap permissions', () async {
      for (final permission in ['ADMIN', 'MAINTAIN', 'WRITE']) {
        final tools = RecordingTools(
          answers: (key) => switch (key) {
            'gh auth status --active --hostname github.com' => ok(''),
            'gh repo view owner/homebrew-tap --json viewerPermission' => ok(
              '{"viewerPermission":"$permission"}',
            ),
            _ => null,
          },
        );
        final readiness = await module.ready(
          TargetReadinessContext(
            tools: tools,
            git: GitState.none('/repo'),
            environment: const {},
          ),
          unit,
          signIn: true,
        );
        expect(readiness.problem, isNull, reason: permission);
        expect(readiness.note, 'signed in');
      }
    });

    test(
      'HomebrewTap passes gh auth git-credential helper to clone and push',
      () async {
        final scratch = Directory.systemTemp.createTempSync('rk-tap-env-');
        addTearDown(() => scratch.deleteSync(recursive: true));
        final checkout = '${scratch.path}/tap';
        final tools = _EnvCapturingTools(
          onRun: (key, _) {
            if (key.startsWith('git clone')) {
              Directory(checkout).createSync(recursive: true);
            }
          },
        );

        final outcome =
            await HomebrewTap(
              tools: tools,
              tap: 'owner/homebrew-tap',
              checkout: checkout,
            ).update(
              formulaPath: 'Formula/tool.rb',
              contents: '# Generated by rk.\n',
              message: 'tool 1.0.0',
              authority: const HomebrewUpdateAuthority.absent(),
            );

        expect(outcome.ok, isTrue);
        final cloneCall = tools.calls.firstWhere(
          (call) => call.$1.startsWith('git clone'),
        );
        final pushCall = tools.calls.firstWhere(
          (call) => call.$1.startsWith('git push'),
        );
        for (final call in [cloneCall, pushCall]) {
          final env = call.$2!;
          final count = int.parse(env['GIT_CONFIG_COUNT']!);
          expect(count, greaterThanOrEqualTo(1));
          expect(
            env['GIT_CONFIG_KEY_${count - 1}'],
            'credential.https://github.com.helper',
          );
          expect(
            env['GIT_CONFIG_VALUE_${count - 1}'],
            '!gh auth git-credential',
          );
        }
      },
    );
  });

  group('macOS certificate deduplication and interactive picker', () {
    const sha1A = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const sha1B = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

    test('availableIdentities deduplicates identical SHA-1 entries', () async {
      final tools = RecordingTools(
        answers: (key) => key == 'security find-identity -v -p codesigning'
            ? ok(
                '  1) $sha1A "Developer ID Application: Alice (TEAM123456)"\n'
                '  2) ${sha1A.toUpperCase()} '
                '"Developer ID Application: Alice (TEAM123456)"\n'
                '     2 valid identities found\n',
              )
            : null,
      );
      final identities = await MacOsSigner(tools: tools).availableIdentities();
      expect(identities, hasLength(1));
      expect(identities!.single.sha1, sha1A);
    });

    test(
      'settle lets an interactive terminal pick among multiple certs',
      () async {
        final unit = _cliUnit();
        final tools = RecordingTools(
          answers: (key) => switch (key) {
            'xcrun notarytool history --keychain-profile rk-notary '
                '--output-format json' =>
              ok('{"history":[]}'),
            'gh api --paginate --slurp repos/owner/tool/releases' => ok('[[]]'),
            'security find-identity -v -p codesigning' => ok(
              '  1) $sha1A "Developer ID Application: Team A (TEAMAAAAAA)"\n'
              '  2) $sha1B "Developer ID Application: Team B (TEAMBBBBBB)"\n',
            ),
            _ => null,
          },
        );
        final buffer = StringBuffer();
        final output = Output(
          sink: buffer.write,
          isTerminal: true,
          useColor: false,
        );
        final settled = await MacIdentity.settle(
          tools,
          output,
          unit,
          GitState.none('/repo'),
          confirm: (_) async => '2',
        );
        expect(settled, isNotNull, reason: buffer.toString());
        expect(settled!.identity!.sha1, sha1B);
        expect(settled.identity!.team, 'TEAMBBBBBB');
      },
    );

    test('settle refuses fail-closed when cancelled or non-terminal', () async {
      final unit = _cliUnit();
      final tools = RecordingTools(
        answers: (key) => switch (key) {
          'xcrun notarytool history --keychain-profile rk-notary '
              '--output-format json' =>
            ok('{"history":[]}'),
          'security find-identity -v -p codesigning' => ok(
            '  1) $sha1A "Developer ID Application: Team A (TEAMAAAAAA)"\n'
            '  2) $sha1B "Developer ID Application: Team B (TEAMBBBBBB)"\n',
          ),
          _ => null,
        },
      );

      // Cancelled interactively
      final cancelledOut = Output(
        sink: (_) {},
        isTerminal: true,
        useColor: false,
      );
      final cancelled = await MacIdentity.settle(
        tools,
        cancelledOut,
        unit,
        GitState.none('/repo'),
        confirm: (_) async => '',
      );
      expect(cancelled, isNull);
      expect(
        (jsonDecode(cancelledOut.report.encode(exit: 1))['problems'] as List)
            .map((p) => (p as Map)['code']),
        contains('RK-SIGN-008'),
      );

      // Non-terminal never prompts
      var prompted = false;
      final nonTermOut = Output(
        sink: (_) {},
        isTerminal: false,
        useColor: false,
      );
      final nonTerm = await MacIdentity.settle(
        tools,
        nonTermOut,
        unit,
        GitState.none('/repo'),
        confirm: (_) async {
          prompted = true;
          return '1';
        },
      );
      expect(nonTerm, isNull);
      expect(prompted, isFalse);
    });
  });

  group('GitHub draft starter asset recovery', () {
    late Directory scratch;
    setUp(
      () => scratch = Directory.systemTemp.createTempSync('rk-gh-starter-'),
    );
    tearDown(() => scratch.deleteSync(recursive: true));

    List<GithubReleaseAssetUpload> stageAssets(Map<String, List<int>> files) {
      return [
        for (final entry in files.entries)
          () {
            final file = File('${scratch.path}/${entry.key}')
              ..writeAsBytesSync(entry.value);
            return GithubReleaseAssetUpload(
              publicName: entry.key,
              stagedPath: file.path,
              size: entry.value.length,
              sha256: Sha256.hex(entry.value),
            );
          }(),
      ];
    }

    test(
      'deletes only the interrupted starter asset and re-uploads it cleanly',
      () async {
        final notes = File('${scratch.path}/notes.md')
          ..writeAsStringSync('notes');
        final aBytes = utf8.encode('good-a');
        final bBytes = utf8.encode('good-b');
        final uploads = stageAssets({'a.tar.gz': aBytes, 'b.tar.gz': bBytes});

        var starterDeleted = false;
        var bReuploaded = false;
        final tools = RecordingTools(
          answers: (key) {
            if (key == 'gh api --paginate --slurp repos/owner/tool/releases') {
              return ok(
                jsonEncode([
                  [
                    {
                      'id': 42,
                      'tag_name': 'v1.0.0',
                      'draft': true,
                      'prerelease': false,
                    },
                  ],
                ]),
              );
            }
            if (key == 'gh api repos/owner/tool/releases/42') {
              return ok(
                jsonEncode({
                  'id': 42,
                  'tag_name': 'v1.0.0',
                  'name': 'tool 1.0.0',
                  'body': 'notes',
                  'draft': true,
                  'prerelease': false,
                  'assets': [
                    {
                      'id': 101,
                      'name': 'a.tar.gz',
                      'state': 'uploaded',
                      'size': aBytes.length,
                      'digest': 'sha256:${Sha256.hex(aBytes)}',
                    },
                    if (!starterDeleted)
                      {
                        'id': 102,
                        'name': 'b.tar.gz',
                        'state': 'starter',
                        'size': 0,
                        'digest': null,
                      },
                    if (bReuploaded)
                      {
                        'id': 103,
                        'name': 'b.tar.gz',
                        'state': 'uploaded',
                        'size': bBytes.length,
                        'digest': 'sha256:${Sha256.hex(bBytes)}',
                      },
                  ],
                }),
              );
            }
            if (key ==
                'gh api -X DELETE repos/owner/tool/releases/assets/102') {
              starterDeleted = true;
              return ok('');
            }
            if (key.contains('uploads.github.com') &&
                key.contains('name=b.tar.gz')) {
              bReuploaded = true;
              return ok('');
            }
            if (key.contains('-X PATCH repos/owner/tool/releases/42')) {
              return ok('');
            }
            return null;
          },
        );

        final outcome =
            await GithubRelease(
              tools: tools,
              repository: 'owner/tool',
              workingDirectory: scratch.path,
            ).publish(
              tag: 'v1.0.0',
              title: 'tool 1.0.0',
              notesPath: notes.path,
              assets: uploads,
              prerelease: false,
            );

        expect(outcome.ok, isTrue, reason: outcome.problem ?? '');
        expect(
          tools.calls,
          contains('gh api -X DELETE repos/owner/tool/releases/assets/102'),
        );
        expect(
          tools.calls.where((c) => c.contains('uploads.github.com')),
          hasLength(1),
          reason: 'finished a.tar.gz must not be re-uploaded',
        );
      },
    );

    test(
      'never deletes starter assets if another uploaded asset has wrong bytes',
      () async {
        final notes = File('${scratch.path}/notes.md')
          ..writeAsStringSync('notes');
        final aBytes = utf8.encode('good-a');
        final wrongA = utf8.encode('corrupted-a');
        final bBytes = utf8.encode('good-b');
        final uploads = stageAssets({'a.tar.gz': aBytes, 'b.tar.gz': bBytes});

        final tools = RecordingTools(
          answers: (key) {
            if (key == 'gh api --paginate --slurp repos/owner/tool/releases') {
              return ok(
                jsonEncode([
                  [
                    {
                      'id': 42,
                      'tag_name': 'v1.0.0',
                      'draft': true,
                      'prerelease': false,
                    },
                  ],
                ]),
              );
            }
            if (key == 'gh api repos/owner/tool/releases/42') {
              return ok(
                jsonEncode({
                  'id': 42,
                  'tag_name': 'v1.0.0',
                  'name': 'tool 1.0.0',
                  'body': 'notes',
                  'draft': true,
                  'prerelease': false,
                  'assets': [
                    {
                      'id': 101,
                      'name': 'a.tar.gz',
                      'state': 'uploaded',
                      'size': wrongA.length,
                      'digest': 'sha256:${Sha256.hex(wrongA)}',
                    },
                    {
                      'id': 102,
                      'name': 'b.tar.gz',
                      'state': 'starter',
                      'size': 0,
                      'digest': null,
                    },
                  ],
                }),
              );
            }
            return null;
          },
        );

        final outcome =
            await GithubRelease(
              tools: tools,
              repository: 'owner/tool',
              workingDirectory: scratch.path,
            ).publish(
              tag: 'v1.0.0',
              title: 'tool 1.0.0',
              notesPath: notes.path,
              assets: uploads,
              prerelease: false,
            );

        expect(outcome.ok, isFalse);
        expect(outcome.draftEffect, DraftEffect.none);
        expect(
          tools.calls.where((c) => c.contains('-X DELETE')),
          isEmpty,
          reason: 'divergent draft must remain untouched',
        );
      },
    );
  });

  group('Inline failure excerpts and ProcessGuard', () {
    test(
      'Output.problem prints a bounded stderr excerpt without framing noise',
      () {
        final buffer = StringBuffer();
        final output = Output(
          sink: buffer.write,
          isTerminal: false,
          useColor: false,
        );

        output.problem(
          Diagnostic(
            code: 'RK-PUB-001',
            message: 'pkg: pub rejected the package',
            remedy: 'fix what dart pub reported and re-run',
            evidence: [
              'exit 65',
              '--- stdout ---',
              'Validating package...',
              '--- stderr ---',
              for (var i = 1; i <= 8; i++) 'Line $i: validation detail',
            ].join('\n'),
          ),
        );

        final text = buffer.toString();
        expect(text, contains('... (2 earlier lines omitted)'));
        expect(text, contains('Line 3: validation detail'));
        expect(text, contains('Line 8: validation detail'));
        expect(text, isNot(contains('Line 1: validation detail')));
        expect(text, isNot(contains('--- stderr ---')));
        expect(text, isNot(contains('exit 65')));
      },
    );

    test(
      'ProcessGuard.shutdown cleans tracked scratches and processes',
      () async {
        final scratch = Directory.systemTemp.createTempSync('rk-guard-test-');
        ProcessGuard.trackScratch(scratch);
        final proc = await Process.start('sleep', ['30']);
        ProcessGuard.trackProcess(proc);

        expect(ProcessGuard.activeScratchCount, greaterThanOrEqualTo(1));
        expect(ProcessGuard.activeProcessCount, greaterThanOrEqualTo(1));

        ProcessGuard.shutdown();

        expect(scratch.existsSync(), isFalse);
        final exitCode = await proc.exitCode.timeout(
          const Duration(seconds: 3),
        );
        expect(exitCode, isNot(0));
      },
    );
  });

  group('Priority 3 integrity hardening', () {
    test(
      'ArchiveReader.decode rejects gzip payloads exceeding expanded limit',
      () {
        final largePayload = List<int>.filled(1024 * 1024, 0);
        final compressed = GZipCodec().encode(largePayload);
        expect(compressed.length, lessThan(8192));
        expect(
          () => ArchiveReader.decode(compressed, maxExpandedBytes: 16 * 1024),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('expanded size limit'),
            ),
          ),
        );
      },
    );

    test(
      'GithubRelease downloads glob-metacharacter assets by exact asset id',
      () async {
        final payload = utf8.encode('exact-asset-bytes');
        final sha = Sha256.hex(payload);
        const assetName = 'tool-[1.0].tar.gz';
        final tools = RecordingTools(
          answers: (key) => switch (key) {
            'gh api repos/owner/tool/releases/tags/v1.0.0' => ok(
              jsonEncode({
                'id': 99,
                'tag_name': 'v1.0.0',
                'draft': false,
                'prerelease': false,
                'assets': [
                  {'id': 777, 'name': assetName},
                ],
              }),
            ),
            'gh api -H Accept: application/octet-stream '
                'repos/owner/tool/releases/assets/777' =>
              ok(utf8.decode(payload)),
            _ => null,
          },
        );
        final inspection =
            await GithubRelease(
              tools: tools,
              repository: 'owner/tool',
              workingDirectory: Directory.systemTemp.path,
            ).inspectExact(
              GithubReleaseExpectation(
                tag: 'v1.0.0',
                prerelease: false,
                assetSha256: {assetName: sha},
              ),
            );

        expect(inspection.isExact, isTrue, reason: inspection.detail);
        expect(
          tools.calls,
          contains(
            'gh api -H Accept: application/octet-stream '
            'repos/owner/tool/releases/assets/777',
          ),
        );
        expect(
          tools.calls.where((c) => c.startsWith('gh release download')),
          isEmpty,
        );
      },
    );

    test(
      'probeLocalNativeBuildHelper auto-discovers paired ~/.local/share helper and SDK',
      () async {
        final home = Directory.systemTemp.createTempSync('rk-helper-home-');
        addTearDown(() => home.deleteSync(recursive: true));
        final helperFile = File(
          '${home.path}/.local/share/rk-dart-build/rk-dart-build-3.13.5/rk-dart-build',
        )..createSync(recursive: true);
        final dartFile = File('${home.path}/.local/share/dart/3.13.5/bin/dart')
          ..createSync(recursive: true);
        final pairedSdk = '${home.path}/.local/share/dart/3.13.5';

        final tools = RecordingTools(
          answers: (key) => switch (key) {
            '/usr/bin/dart build cli --help' => ok(
              'Usage: dart build cli\n-t, --target\n',
            ),
            'rk-dart-build /usr --help' => failed('not found'),
            final k when k == '${helperFile.path} $pairedSdk --help' => ok(
              '--format --define',
            ),
            _ => null,
          },
        );

        final probe = await probeLocalNativeBuildHelper(
          tools: tools,
          compiler: '/usr/bin/dart',
          separateAot: true,
          hasDefines: true,
          environment: {'HOME': home.path},
        );
        expect(probe.ready, isTrue);
        expect(probe.compiler, dartFile.path);
        expect(probe.helper, helperFile.path);
        expect(probe.detail, contains('3.13.5'));
      },
    );
  });
}

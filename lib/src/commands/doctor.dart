import 'dart:convert';
import 'dart:io';

import '../builds/capability.dart';
import '../builds/dart_native.dart';
import '../engine/git.dart';
import '../engine/publish_target.dart';
import '../engine/resolve.dart';
import '../engine/source_tree.dart';
import '../engine/stage_plan.dart';
import '../engine/tools.dart';
import '../output/output.dart';
import '../targets/pub_dev/endpoint.dart';
import '../transforms/macos.dart';

enum DoctorCheckState { ok, warn, failed }

final class DoctorCheck {
  const DoctorCheck({
    required this.name,
    required this.state,
    required this.detail,
    this.remedy,
  });

  final String name;
  final DoctorCheckState state;
  final String detail;
  final String? remedy;

  Map<String, Object?> toJson() => {
    'name': name,
    'status': state.name,
    'detail': detail,
    if (remedy != null) 'remedy': remedy,
  };
}

/// Checks local host prerequisites required to stage and release this
/// repository (or general local release tools outside a configured repo).
final class DoctorCommand {
  DoctorCommand({
    required this.output,
    required this.tools,
    required this.capabilities,
    this.resolution,
    this.tree,
    this.git,
    this.pubEndpoint = const PubEndpoint.pubDev(),
    Map<String, String>? environment,
  }) : environment = Map.unmodifiable(environment ?? Platform.environment);

  static const usage = '''
rk doctor [--json]

Check local tools, credentials, certificates, and container runtime needed
to stage and release this repository. Read-only: makes no changes.

--json    emit one structured report

Example: rk doctor
''';

  final Output output;
  final Tools tools;
  final HostCapabilities capabilities;
  final Resolution? resolution;
  final SourceTree? tree;
  final GitState? git;
  final PubEndpoint pubEndpoint;
  final Map<String, String> environment;

  Future<int> run() async {
    final units = resolution?.units ?? const <ResolvedUnit>[];
    final scoped = units.isNotEmpty;
    final heading = scoped
        ? 'Doctor · ${tree?.description.split('/').last ?? 'repository'}'
        : 'Doctor';

    final usesGitTag =
        !scoped ||
        units.any((unit) => unit.publish.contains(PublishTarget.gitTag));
    final usesPub =
        !scoped ||
        units.any(
          (unit) => unit.projects.any(
            (project) => project.publish.contains(PublishTarget.pubDev),
          ),
        );
    final usesGithub =
        !scoped ||
        units.any(
          (unit) =>
              unit.publish.contains(PublishTarget.githubRelease) ||
              unit.projects.any(
                (project) => project.publish.contains(PublishTarget.homebrew),
              ),
        );
    final sortedTaps = <String>{
      for (final unit in units)
        if (unit.projects.any(
          (project) => project.publish.contains(PublishTarget.homebrew),
        ))
          if (unit.homebrewTap case final explicit?)
            explicit
          else if (git?.originUrl case final repo?)
            unit.tapFor(repo),
    }.toList()..sort();
    final usesMacSigning =
        Platform.isMacOS &&
        (!scoped ||
            units.any(
              (unit) => unit.projects.any(
                (project) => project.binaryPlatforms.any(
                  (platform) => platform.startsWith('macos-'),
                ),
              ),
            ));
    final needsMacOsNativeHelper =
        usesMacSigning && _needsMacOsNativeHelper(units);
    final needsLinuxContainer = _needsLinuxContainer(units);

    final board = output.board(heading, delay: Duration.zero, heartbeat: true);
    final groups = <Future<List<DoctorCheck>>>[];

    Future<List<DoctorCheck>> runRow(
      String id,
      String label,
      Future<DoctorCheck> Function() probe,
    ) async {
      final row = board.add(id, label)..begin(Activities.checking);
      final check = await probe();
      _settleRow(row, check);
      return [check];
    }

    late final List<DoctorCheck> checks;
    try {
      if (usesGitTag) {
        groups.add(runRow('git', 'Git', _checkGit));
      }
      if (usesPub) {
        groups.add(runRow('pub', 'pub.dev', _checkPub));
      }
      if (usesGithub) {
        final ghRow = board.add('github', 'GitHub CLI')
          ..begin(Activities.checking);
        final tapRows = <(String, Row)>[
          for (final tap in sortedTaps)
            (
              tap,
              board.add(
                'homebrew:$tap',
                'Homebrew tap',
                coordinate: sortedTaps.length > 1 ? tap : null,
              )..wait('waiting on GitHub CLI'),
            ),
        ];
        groups.add(() async {
          final ghCheck = await _checkGithub();
          _settleRow(ghRow, ghCheck);
          if (ghCheck.state != DoctorCheckState.ok) {
            for (final (_, tapRow) in tapRows) {
              tapRow.skip(note: 'skipped');
            }
            return [ghCheck];
          }
          final tapChecks = await Future.wait([
            for (final (tap, tapRow) in tapRows)
              () async {
                tapRow.begin(Activities.checking);
                final check = await _checkHomebrewTap(tap);
                _settleRow(tapRow, check);
                return check;
              }(),
          ]);
          return [ghCheck, ...tapChecks];
        }());
      }
      if (usesMacSigning) {
        groups.add(runRow('dev-id', 'Developer ID cert', _checkDeveloperId));
        groups.add(runRow('notary', 'Apple notarization', _checkNotary));
        if (needsMacOsNativeHelper) {
          groups.add(
            runRow(
              'native-helper',
              'Native build helper',
              () => _checkMacOsNativeHelper(units),
            ),
          );
        }
      }
      if (needsLinuxContainer.needed) {
        groups.add(
          runRow(
            'container',
            'Container runtime',
            () =>
                _checkContainerRuntime(required: needsLinuxContainer.required),
          ),
        );
      }
      for (final dockerfile in needsLinuxContainer.dockerfiles) {
        final row = board.add(
          'dockerfile:$dockerfile',
          'Linux Dockerfile',
          coordinate: needsLinuxContainer.dockerfiles.length > 1
              ? dockerfile
              : null,
        );
        final check = _checkDockerfile(dockerfile);
        _settleRow(row, check);
        groups.add(Future.value([check]));
      }

      checks = [for (final group in await Future.wait(groups)) ...group];
    } finally {
      board.discard();
    }

    output.heading(heading);
    output.blank();
    for (final check in checks) {
      final (mark, state) = switch (check.state) {
        DoctorCheckState.ok => (Mark.done, RuntimeState.success),
        DoctorCheckState.warn => (Mark.warning, RuntimeState.attention),
        DoctorCheckState.failed => (Mark.blocked, RuntimeState.failure),
      };
      output.line(
        check.name,
        mark: mark,
        note: check.detail,
        labelWidth: 22,
        state: state,
        noteRole: VisualRole.secondary,
      );
      if (check.remedy case final remedy?) {
        output.say(remedy, depth: 1, role: VisualRole.secondary);
      }
    }

    output.report.section(ReportSection.doctor, {
      'scoped': scoped,
      'checks': [for (final check in checks) check.toJson()],
    });

    final hasFailure = checks.any(
      (check) => check.state == DoctorCheckState.failed,
    );
    return hasFailure ? ExitCodes.refused : ExitCodes.ok;
  }

  static void _settleRow(Row row, DoctorCheck check) {
    switch (check.state) {
      case DoctorCheckState.ok:
        row.complete(
          check.detail,
          mark: Mark.done,
          tone: RuntimeState.satisfied,
        );
      case DoctorCheckState.warn:
        row.complete(
          check.detail,
          mark: Mark.warning,
          tone: RuntimeState.attention,
        );
      case DoctorCheckState.failed:
        if (row.state == RowState.active) {
          row.fail(note: check.detail);
        } else {
          row.complete(
            check.detail,
            mark: Mark.blocked,
            tone: RuntimeState.failure,
          );
        }
    }
  }

  ({bool needed, bool required, List<String> dockerfiles}) _needsLinuxContainer(
    List<ResolvedUnit> units,
  ) {
    if (units.isEmpty) {
      return (needed: true, required: false, dockerfiles: const []);
    }
    var hasLinux = false;
    var hasHooks = false;
    final dockerfiles = <String>{};
    for (final unit in units) {
      for (final project in unit.projects) {
        final linux = project.binaryPlatforms.any(
          (platform) => platform.startsWith('linux-'),
        );
        if (!linux) continue;
        hasLinux = true;
        if (project.linuxDockerfile case final file?) {
          dockerfiles.add(file);
          hasHooks = true;
        }
        if (tree case final sourceTree?) {
          final workspaceRoot = git?.root ?? '.';
          if (hasDartBuildHooks(
            project.pubspec.directory == '.'
                ? workspaceRoot
                : '$workspaceRoot/${project.pubspec.directory}',
            workspaceRoot,
          )) {
            hasHooks = true;
          } else if (sourceTree.exists(
            project.pubspec.directory == '.'
                ? 'hook/build.dart'
                : '${project.pubspec.directory}/hook/build.dart',
          )) {
            hasHooks = true;
          }
        }
      }
    }
    return (
      needed: hasLinux,
      required: hasHooks,
      dockerfiles: dockerfiles.toList()..sort(),
    );
  }

  Future<DoctorCheck> _checkGit() async {
    final version = await _safeRun('git', const ['--version']);
    if (!version.ok) {
      return const DoctorCheck(
        name: 'Git',
        state: DoctorCheckState.failed,
        detail: 'git not found on PATH',
        remedy: 'Install Git and ensure `git` is on PATH.',
      );
    }
    final root = git?.root;
    if (root == null) {
      return DoctorCheck(
        name: 'Git',
        state: DoctorCheckState.ok,
        detail: version.stdout.trim(),
      );
    }
    final gpgSign = await _safeRun('git', const [
      'config',
      '--bool',
      'tag.gpgSign',
    ], workingDirectory: root);
    if (gpgSign.ok && gpgSign.stdout.trim() == 'true') {
      final key = await _safeRun('git', const [
        'config',
        'user.signingkey',
      ], workingDirectory: root);
      if (!key.ok || key.stdout.trim().isEmpty) {
        return const DoctorCheck(
          name: 'Git signing',
          state: DoctorCheckState.failed,
          detail: 'tag.gpgSign is enabled but user.signingkey is empty',
          remedy:
              'Configure `git config user.signingkey <key>` or disable '
              '`tag.gpgSign`.',
        );
      }
    }
    if (git?.originUrl == null) {
      return const DoctorCheck(
        name: 'Git origin',
        state: DoctorCheckState.warn,
        detail: 'no recognized origin remote',
        remedy: 'Add an origin remote (`git remote add origin <url>`).',
      );
    }
    return DoctorCheck(
      name: 'Git',
      state: DoctorCheckState.ok,
      detail: 'origin ${git!.originUrl}',
    );
  }

  Future<DoctorCheck> _checkPub() async {
    final hosted = environment['PUB_HOSTED_URL'];
    if (hosted != null &&
        hosted.trim().isNotEmpty &&
        !pubEndpoint.matches(hosted)) {
      return const DoctorCheck(
        name: 'pub.dev',
        state: DoctorCheckState.failed,
        detail: 'PUB_HOSTED_URL redirects away from pub.dev',
        remedy: 'Unset PUB_HOSTED_URL before releasing to pub.dev.',
      );
    }
    final tokens = await _safeRun('dart', const ['pub', 'token', 'list']);
    if (!tokens.ok) {
      return const DoctorCheck(
        name: 'pub.dev',
        state: DoctorCheckState.failed,
        detail: 'dart CLI not available',
        remedy: 'Install the Dart SDK and ensure `dart` is on PATH.',
      );
    }
    final hasToken = tokens.stdout
        .split('\n')
        .any((line) => pubEndpoint.matches(line.trim()));
    if (hasToken || _hasPubCredentialsFile()) {
      return const DoctorCheck(
        name: 'pub.dev',
        state: DoctorCheckState.ok,
        detail: 'signed in',
      );
    }
    return const DoctorCheck(
      name: 'pub.dev',
      state: DoctorCheckState.warn,
      detail: 'no cached pub.dev credentials found',
      remedy:
          'Run `dart pub login` (or `rk release` will prompt you to sign in).',
    );
  }

  bool _hasPubCredentialsFile() {
    final home = environment['HOME'] ?? environment['USERPROFILE'];
    final pubCache = environment['PUB_CACHE'];
    final xdgConfig = environment['XDG_CONFIG_HOME'];
    final candidates = [
      if (pubCache != null) '$pubCache/credentials.json',
      if (xdgConfig != null) '$xdgConfig/dart/pub-credentials.json',
      if (home != null) '$home/.config/dart/pub-credentials.json',
      if (home != null)
        '$home/Library/Application Support/dart/pub-credentials.json',
    ];
    return candidates.any((path) => File(path).existsSync());
  }

  Future<DoctorCheck> _checkGithub() async {
    final status = await _safeRun('gh', const [
      'auth',
      'status',
      '--active',
      '--hostname',
      'github.com',
    ], workingDirectory: git?.root);
    if (status.ok) {
      return const DoctorCheck(
        name: 'GitHub CLI',
        state: DoctorCheckState.ok,
        detail: 'signed in to github.com',
      );
    }
    return const DoctorCheck(
      name: 'GitHub CLI',
      state: DoctorCheckState.failed,
      detail: 'not authenticated (or gh missing)',
      remedy: 'Install `gh` and run `gh auth login`.',
    );
  }

  Future<DoctorCheck> _checkHomebrewTap(String tap) async {
    final view = await _safeRun('gh', [
      'repo',
      'view',
      tap,
      '--json',
      'viewerPermission',
    ], workingDirectory: git?.root);
    if (!view.ok) {
      return DoctorCheck(
        name: 'Homebrew tap',
        state: DoctorCheckState.failed,
        detail: '$tap not accessible',
        remedy: 'Verify $tap exists on GitHub and your gh account can push.',
      );
    }
    final trimmed = view.stdout.trim();
    if (trimmed.isNotEmpty) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map && decoded['viewerPermission'] is String) {
          final perm = (decoded['viewerPermission'] as String).toUpperCase();
          if (!const {'ADMIN', 'MAINTAIN', 'WRITE'}.contains(perm)) {
            return DoctorCheck(
              name: 'Homebrew tap',
              state: DoctorCheckState.failed,
              detail: '$tap ($perm — push access required)',
              remedy:
                  'Grant write access to $tap or sign in with an account that '
                  'can push.',
            );
          }
          return DoctorCheck(
            name: 'Homebrew tap',
            state: DoctorCheckState.ok,
            detail: '$tap ($perm)',
          );
        }
      } on FormatException {
        // Ignore unparseable JSON; non-empty ok status still passed.
      }
    }
    return DoctorCheck(
      name: 'Homebrew tap',
      state: DoctorCheckState.ok,
      detail: tap,
    );
  }

  Future<DoctorCheck> _checkDeveloperId() async {
    final certs = await MacOsSigner(tools: tools).availableIdentities();
    if (certs == null) {
      return const DoctorCheck(
        name: 'Developer ID cert',
        state: DoctorCheckState.failed,
        detail: 'keychain could not be read',
        remedy: 'Unlock the login keychain (`security unlock-keychain`).',
      );
    }
    if (certs.isEmpty) {
      return const DoctorCheck(
        name: 'Developer ID cert',
        state: DoctorCheckState.failed,
        detail: 'none installed in login keychain',
        remedy:
            'Install a Developer ID Application certificate in the login '
            'keychain.',
      );
    }
    return DoctorCheck(
      name: 'Developer ID cert',
      state: DoctorCheckState.ok,
      detail: certs.length == 1
          ? certs.single.name
          : '${certs.length} installed (${certs.map((c) => c.team).toSet().join(', ')})',
    );
  }

  Future<DoctorCheck> _checkNotary() async {
    final preflight = await MacOsNotarizer(tools: tools).preflight();
    if (preflight.ok) {
      return const DoctorCheck(
        name: 'Apple notarization',
        state: DoctorCheckState.ok,
        detail: 'rk-notary profile ready',
      );
    }
    return DoctorCheck(
      name: 'Apple notarization',
      state: DoctorCheckState.failed,
      detail: 'rk-notary profile not ready',
      remedy:
          preflight.remedy ??
          'Store credentials with `xcrun notarytool store-credentials rk-notary`.',
    );
  }

  bool _needsMacOsNativeHelper(List<ResolvedUnit> units) {
    for (final unit in units) {
      for (final project in unit.projects) {
        if (!project.binaryPlatforms.any((p) => p.startsWith('macos-'))) {
          continue;
        }
        if (tree case final sourceTree?) {
          if (projectUsesDartBuildHooks(
            project,
            sourceTree,
            resolution: resolution,
            workspaceRoot: git?.root,
          )) {
            return true;
          }
        }
      }
    }
    return false;
  }

  Future<DoctorCheck> _checkMacOsNativeHelper(List<ResolvedUnit> units) async {
    final hasDefines = units.any(
      (unit) => unit.projects.any((project) => project.dartDefines.isNotEmpty),
    );
    String compiler;
    try {
      compiler = DartSdk.read(path: environment['PATH'] ?? '').executable;
    } on DartSdkUnavailable {
      return const DoctorCheck(
        name: 'Native build helper',
        state: DoctorCheckState.failed,
        detail: 'dart CLI not found on PATH',
        remedy: 'Install the Dart SDK and ensure `dart` is on PATH.',
      );
    }
    final probe = await probeLocalNativeBuildHelper(
      tools: tools,
      compiler: compiler,
      helper: environment['RK_DART_BUILD_TOOL'],
      separateAot: true,
      hasDefines: hasDefines,
      workingDirectory: git?.root,
      environment: environment,
    );
    if (probe.ready) {
      return DoctorCheck(
        name: 'Native build helper',
        state: DoctorCheckState.ok,
        detail: probe.detail ?? 'ready',
      );
    }
    return DoctorCheck(
      name: 'Native build helper',
      state: DoctorCheckState.failed,
      detail: probe.detail ?? 'rk-dart-build not ready',
      remedy: probe.remedy,
    );
  }

  Future<DoctorCheck> _checkContainerRuntime({required bool required}) async {
    final runtime = await capabilities.containerRuntime();
    if (runtime != null) {
      return DoctorCheck(
        name: 'Container runtime',
        state: DoctorCheckState.ok,
        detail: '$runtime ready',
      );
    }
    return DoctorCheck(
      name: 'Container runtime',
      state: required ? DoctorCheckState.failed : DoctorCheckState.warn,
      detail: 'Docker/Podman not running',
      remedy: required
          ? 'Start Docker or Podman for Linux native-hook builds.'
          : 'Start Docker or Podman to run Linux smoke tests locally.',
    );
  }

  DoctorCheck _checkDockerfile(String path) {
    final exists = tree?.exists(path) ?? File(path).existsSync();
    return exists
        ? DoctorCheck(
            name: 'Linux Dockerfile',
            state: DoctorCheckState.ok,
            detail: path,
          )
        : DoctorCheck(
            name: 'Linux Dockerfile',
            state: DoctorCheckState.failed,
            detail: '$path not found',
            remedy:
                'Commit $path or remove `binary.linux_dockerfile` from '
                'release.toml.',
          );
  }

  Future<ToolResult> _safeRun(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    try {
      return await tools.run(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        timeout: const Duration(seconds: 10),
      );
    } on ProcessException catch (error) {
      return ToolResult(exitCode: -1, stdout: '', stderr: error.message);
    }
  }
}

/// Native composition root for project-scoped installation commands.
library;

import 'dart:io';

import 'package:rk/src/builds/capability.dart';
import 'package:rk/src/engine/diagnostic.dart';
import 'package:rk/src/engine/git.dart';
import 'package:rk/src/engine/release_source.dart';
import 'package:rk/src/engine/resolve.dart';
import 'package:rk/src/engine/source_tree.dart';
import 'package:rk/src/engine/timings.dart';
import 'package:rk/src/engine/tools.dart';
import 'package:rk/src/installations/local.dart';
import 'package:rk/src/installations/manager.dart';
import 'package:rk/src/installations/model.dart';
import 'package:rk/src/installations/provider.dart';
import 'package:rk/src/installations/store.dart';
import 'package:rk/src/output/output.dart';
import 'package:rk/src/targets/github_release/installation.dart';
import 'package:rk/src/targets/homebrew/installation.dart';
import 'package:rk/src/targets/pub_dev/installation.dart';
import 'package:rk/src/tui/use_picker.dart';

const installationUsage = '''
rk use [source] [-p project]              install if needed, then switch
rk use install <source> [-p project]      prepare or update without switching
rk use uninstall <source> [-p project]    remove an inactive installation

Sources: local, homebrew, pub, github — only those configured for this project.
No source: open the matrix in a terminal, or list sources when redirected.
--latest        use install: get the latest compatible version; keep the selected source
--live          use [install] local: run source directly instead of a prepared build
--rebuild       use [install] local: force a fresh compiled local snapshot
--list          inspect available sources and current selection; no changes
-p, --project   package name; required for an explicit source in a multi-app repo
--json          one structured report, no TUI or prompts
-y, --yes       use uninstall: confirm removal of that exact installation

Run inside a directory containing release.toml, or one of its descendants.
SDK packages are not installations. A project's commands switch together.
Local reuses a completed host-platform stage of this clean checkout, or builds it.
''';

Future<void> installationMain(List<String> args) async {
  final json = args.contains('--json');
  final output = Output.stdio(json: json, command: 'use');
  var code = ExitCodes.ok;
  try {
    code = await _run(args, output, json);
  } on Exception catch (error) {
    final failure = installationFailure(error);
    code = _reportFailure(output, failure);
  } on Object catch (error) {
    output.problem(
      Diagnostic(
        code: 'RK-INT-001',
        message: 'Installation failed unexpectedly: $error',
        remedy: 'Inspect rk use --list before retrying.',
      ),
    );
    code = ExitCodes.crashed;
  } finally {
    output.close();
  }
  Timings.report(stderr);
  exitCode = code;
  if (json) stdout.write(output.report.encode(exit: code));
}

int _reportFailure(
  Output output,
  InstallationFailure failure, {
  int code = ExitCodes.refused,
}) {
  output.problem(
    Diagnostic(
      code: 'RK-USE-001',
      message: failure.message,
      remedy: failure.remedy,
      evidence: failure.evidence,
    ),
  );
  if (failure.evidence != null) {
    try {
      final root = _installationRoot();
      if (root != null) {
        final at = output.report.writeDiagnosis(
          root,
          stamp: DateTime.now().toUtc().toIso8601String().replaceAll(':', '-'),
          exit: code,
        );
        output.say('Full tool output: $at');
      } else {
        output.say(failure.evidence!);
      }
    } on FileSystemException {
      // Keep the original failure useful even in a read-only checkout.
      output.say(failure.evidence!);
      output.say(
        'Could not save the diagnosis; --json also includes the full output.',
      );
    }
  }
  return code;
}

/// What [args] ask of `rk use`, with the first usage error among them.
({
  InstallationAction action,
  String? project,
  String? source,
  bool list,
  bool yes,
  bool latest,
  bool live,
  bool rebuild,
  bool help,
  String? error,
})
_arguments(List<String> args) {
  var action = InstallationAction.use;
  var explicitAction = false;
  String? project, source, error;
  var list = false,
      yes = false,
      latest = false,
      live = false,
      rebuild = false,
      help = false;
  final rest = [...args]..remove('use');
  for (var i = 0; i < rest.length && error == null; i++) {
    final arg = rest[i];
    switch (arg) {
      case '--latest':
        latest = true;
      case '--live':
        live = true;
      case '--rebuild':
        rebuild = true;
      case '--list':
        list = true;
      case '--json': // Owned by the output.
        break;
      case '-y' || '--yes':
        yes = true;
      case '-h' || '--help':
        help = true;
      case _ when arg == '--' 'clean':
        error = '--clean was renamed to --live.';
      case _
          when arg == '-p' ||
              arg == '--project' ||
              arg.startsWith('--project='):
        if (project != null) {
          error = 'Name one project only.';
        } else {
          project = arg.startsWith('--project=')
              ? arg.substring(10)
              : ++i < rest.length && !rest[i].startsWith('-')
              ? rest[i]
              : '';
          if (project.isEmpty) error = '$arg needs a package name.';
        }
      case 'install' when !explicitAction && source == null:
        action = InstallationAction.install;
        explicitAction = true;
      case 'uninstall' when !explicitAction && source == null:
        action = InstallationAction.uninstall;
        explicitAction = true;
      case _ when !arg.startsWith('-') && source == null:
        source = arg;
      default:
        error = 'Unexpected argument: $arg';
    }
  }
  if (error == null && !help) {
    if (explicitAction && source == null && !list) {
      error =
          'rk use ${action.name} needs a source (local, homebrew, pub, github) '
          '— or run rk use for the interactive matrix.';
    } else if (explicitAction && list) {
      error = '--list does not take ${action.name}; run rk use --list.';
    } else if (latest &&
        (action != InstallationAction.install || source == null || list)) {
      error = '--latest needs rk use install <source>.';
    } else if (latest && source == 'local') {
      error = followsCheckout;
    } else if (live && rebuild) {
      error = '--live and --rebuild cannot be combined.';
    } else if (live &&
        (source != 'local' || action == InstallationAction.uninstall || list)) {
      error = '--live needs rk use local or rk use install local.';
    } else if (rebuild &&
        (source != 'local' || action == InstallationAction.uninstall || list)) {
      error = '--rebuild needs rk use local or rk use install local.';
    } else if (yes &&
        (action != InstallationAction.uninstall || source == null || list)) {
      error = '--yes needs rk use uninstall <source>.';
    } else if (list && source != null) {
      error = '--list does not select a source.';
    }
  }
  return (
    action: action,
    project: project,
    source: source,
    list: list,
    yes: yes,
    latest: latest,
    live: live,
    rebuild: rebuild,
    help: help,
    error: error,
  );
}

String? _installationRoot() {
  Directory? directory = Directory.current.absolute;
  String? root;
  while (directory != null) {
    if (File('${directory.path}/release.toml').existsSync()) {
      root = directory.resolveSymbolicLinksSync();
      break;
    }
    // Do not cross a nested repository into another application's config.
    if (FileSystemEntity.typeSync('${directory.path}/.git') !=
        FileSystemEntityType.notFound) {
      break;
    }
    final parent = directory.parent;
    directory = parent.path == directory.path ? null : parent;
  }
  return root;
}

Future<int> _run(List<String> args, Output output, bool json) async {
  final asked = _arguments(args);
  if (asked.error case final usageError?) {
    output.problem(
      Diagnostic(
        code: 'RK-CLI-005',
        message: usageError,
        remedy: 'rk help use',
      ),
    );
    return ExitCodes.usage;
  }
  if (asked.help) {
    output.help(installationUsage);
    output.report.next(installationUsage);
    return ExitCodes.ok;
  }
  if (!Platform.isMacOS && !Platform.isLinux) {
    throw const InstallationFailure(
      'Installation switching currently supports macOS and Linux.',
    );
  }
  final root = _installationRoot();
  if (root == null) {
    throw const InstallationFailure(
      'No rk setup found in this directory.',
      'Run inside your project, or start with rk init.',
    );
  }
  final Resolution resolution;
  switch (await ReleaseSource.configIn(
    WorkingTree(root, git: false),
    releasing: false,
  )) {
    case ConfigResolved(resolution: final resolved):
      resolution = resolved;
    case ConfigProblems(:final problems):
      output.problems(problems);
      return ExitCodes.refused;
    case ConfigMissing():
      throw const InstallationFailure(
        'No rk setup found in this directory.',
        'Run inside your project, or start with rk init.',
      );
  }
  // Installation discovery needs only the origin, not release preflight's
  // worktree status, tags, signing configuration or branch ancestry.
  final repository = await GitState.readOrigin(root);
  final discovered = executableProjects(
    resolution,
    root,
    repository: repository,
  );
  var projects = discovered;
  if (asked.project case final name?) {
    projects = projects.where((p) => p.name == name).toList();
    if (projects.isEmpty) {
      throw InstallationFailure(
        '$name is not an executable project here.',
        'Executable projects: ${discovered.map((p) => p.name).join(', ')}.',
      );
    }
  }
  if (projects.isEmpty) {
    throw const InstallationFailure(
      'This configuration contains no executable projects.',
      'Libraries are consumed as dependencies; they cannot be selected with rk use.',
    );
  }
  final source = asked.source == null
      ? null
      : InstallationSource.named(asked.source!);
  if (asked.source != null && source == null) {
    throw InstallationFailure(
      'Unknown source: ${asked.source}',
      'Use rk use --list to see supported sources.',
    );
  }
  if (source != null && projects.length != 1) {
    throw InstallationFailure(
      'Choose one executable project.',
      'Add -p ${projects.first.name}, or run rk use for the matrix. Available: ${projects.map((p) => p.name).join(', ')}.',
    );
  }
  if (source != null && !projects.single.sources.contains(source)) {
    throw InstallationFailure(
      '${projects.single.name} does not support ${source.label}.',
      'Available sources: ${projects.single.sources.map((s) => s.name).join(', ')}.',
    );
  }
  final environment = Map<String, String>.of(Platform.environment);
  final tools = const SystemTools();
  final store = InstallationStore(
    InstallationStore.defaultRoot(environment),
    tools,
  );
  final dart = findExecutable('dart', environment);
  final platform = HostCapabilities.inspect().hostPlatform;
  final manager = InstallationManager(
    store: store,
    environment: environment,
    providers: {
      InstallationSource.local: LocalInstallationProvider(
        tools,
        dart,
        store,
        live: asked.live,
        platform: platform,
      ),
      InstallationSource.pub: PubInstallationProvider(tools, dart, environment),
      InstallationSource.homebrew: HomebrewInstallationProvider(
        tools,
        findExecutable('brew', environment),
        platform: platform,
      ),
      InstallationSource.github: GithubInstallationProvider(
        tools,
        store,
        platform,
      ),
    },
  );
  final commandAction = asked.action;
  final outcomes = <String>[];
  Future<List<ProjectInstallations>> refresh() async {
    final states = await Future.wait([
      for (final project in projects) manager.inspect(project),
    ]);
    output.report.section(ReportSection.installations, {
      'root': root,
      'managed_bin': store.bin,
      'projects': states.map((s) => s.toJson()).toList(),
      'outcomes': outcomes.toList(),
    });
    return states;
  }

  Future<String> perform(
    Operation operation,
    void Function(String) progress,
  ) async {
    output.report.acted = true;
    final message = await manager.apply(operation, progress: progress);
    outcomes.add(message);
    return message;
  }

  final interactive =
      !json &&
      stdin.hasTerminal &&
      stdout.hasTerminal &&
      environment['TERM'] != 'dumb';
  if (source == null && !asked.list && interactive) {
    final states = await refresh();
    final result = await runUsePicker(
      states: states,
      refresh: refresh,
      check: (project, source, check) =>
          manager.latest(project, source, check: check),
      perform: perform,
      command: 'rk use',
    );
    // The picker refreshes after operations. Dismissing it is not another
    // inspection: a Homebrew subprocess here delayed even an idle Ctrl+C.
    for (final message in outcomes) {
      _result(output, message);
    }
    if (result.failure case final failure?) {
      return _reportFailure(
        output,
        failure,
        code: result.exitCode == 0 ? ExitCodes.refused : result.exitCode,
      );
    }
    if (result.exitCode != 0) return result.exitCode;
    if (outcomes.isEmpty) output.say('No installations changed.');
  } else if (source == null) {
    final states = await refresh();
    _list(output, states);
  } else {
    final project = projects.single;
    if (commandAction == InstallationAction.uninstall && !asked.yes) {
      if (!interactive) {
        throw const InstallationFailure(
          'Removal needs confirmation.',
          'Repeat the same rk use uninstall command with --yes to confirm.',
        );
      }
      final states = await refresh();
      final installation = states.single.sources[source]?.installation;
      output.prompt(
        'Remove ${project.name} from ${source.label}${installation == null ? '' : ' (${installation.version})'}? [y/N] ',
      );
      if (!{'y', 'yes'}.contains(stdin.readLineSync()?.trim().toLowerCase())) {
        output.say('Nothing removed.');
        return ExitCodes.ok;
      }
    }
    final board = output.isTerminal
        ? output.board(
            '${project.name} · ${source.label}',
            delay: Duration.zero,
            heartbeat: true,
          )
        : null;
    final row = board?.add(
      '${project.name}/${source.name}',
      project.name,
      coordinate: source.label,
    );
    void reportProgress(String message) {
      if (row != null) {
        final label = message.endsWith('…')
            ? message.substring(0, message.length - 1)
            : message;
        row.begin((running: label, failed: 'failed'));
      } else {
        output.say(message);
      }
    }

    try {
      AvailableInstallation? release;
      if (asked.latest) {
        reportProgress('Checking latest ${source.label} release…');
        release = await manager.latest(project, source);
      }
      if (row != null && row.state == RowState.pending) {
        reportProgress(switch (commandAction) {
          InstallationAction.use => 'Switching to ${source.label}…',
          InstallationAction.install => 'Installing from ${source.label}…',
          InstallationAction.uninstall => 'Removing from ${source.label}…',
        });
      }
      final result = await perform(
        Operation(
          project,
          source,
          commandAction,
          release: release,
          forceRebuild: asked.rebuild,
        ),
        reportProgress,
      );
      board?.discard();
      _result(output, result);
    } finally {
      board?.discard();
      if (json) await refresh();
    }
  }
  return ExitCodes.ok;
}

void _result(Output output, String message) {
  final lines = message.split('\n');
  for (var i = 0; i < lines.length; i++) {
    output.line(lines[i], mark: i == 0 ? Mark.done : Mark.none);
  }
}

/// The inventory `--list`, or a bare command without a terminal, prints.
void _list(Output output, List<ProjectInstallations> states) {
  for (final state in states) {
    output.line(
      state.project.name == state.project.label
          ? state.project.name
          : '${state.project.name} · ${state.project.label}',
      strong: true,
    );
    for (final e in state.sources.entries) {
      output.line(
        e.key.label,
        depth: 1,
        mark: state.selected == e.key || state.currentSource == e.key
            ? Mark.done
            : Mark.none,
        note:
            e.value.problem ??
            (e.value.installation == null
                ? 'Not installed'
                : '${e.value.installation!.version}${state.currentSource == e.key
                      ? ' · default on PATH'
                      : state.selected == e.key
                      ? ' · selected'
                      : ' · installed'}'),
      );
      if (e.key == InstallationSource.local && e.value.installation != null) {
        output.line(
          '${e.value.installation!.checkout == null ? 'Live' : 'Compiled'} · ${e.value.installation!.checkout ?? e.value.installation!.location}',
          depth: 2,
          role: VisualRole.secondary,
        );
        if (e.value.installation!.build case final build?) {
          output.line(build.description, depth: 2, role: VisualRole.secondary);
        }
      }
    }
    for (final problem in state.routing) {
      output.line(problem, mark: Mark.warning);
    }
  }
}

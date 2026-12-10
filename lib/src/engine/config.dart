import 'diagnostic.dart';
import 'publish_target.dart';
import 'ref_name.dart';
import 'source_tree.dart';
import 'toml.dart';

/// The release intent declared in `release.toml`, structurally validated but
/// not yet resolved against the repository.
///
/// This layer knows nothing about packages or versions: it holds what the
/// author asked for. Native facts arrive later, when project paths are read.
class ReleaseConfig {
  ReleaseConfig._(this.units);

  /// Release units in declaration order, though order carries no meaning.
  final List<UnitConfig> units;

  /// The only schema version this build understands.
  static const supportedSchema = 3;

  static final targetNames = Set<String>.unmodifiable(
    PublishTarget.values.map((t) => t.configName),
  );

  /// The closed, enumerable platform vocabulary, matching public asset names.
  static const supportedPlatformsList = [
    'linux-x64',
    'linux-arm64',
    'macos-arm64',
  ];

  static ReleaseConfig? parse(
    String source,
    String path,
    Diagnostics diagnostics,
  ) {
    final root = parseToml(source, path, diagnostics);
    return root == null ? null : _Reader(root, path, diagnostics).run();
  }
}

class UnitConfig {
  UnitConfig({
    required this.name,
    required this.publish,
    required this.tagPattern,
    required this.projects,
    required this.location,
    this.homebrewTap,
    this.homebrewDescription,
  });

  final String name;
  final Set<PublishTarget> publish;

  /// The declared tag pattern, or null when it should be derived from the
  /// publication target's convention once package names are known.
  final String? tagPattern;

  /// The tap's GitHub repository, `owner/homebrew-name`, when the
  /// project that publishes the formula names one.
  final String? homebrewTap;

  /// The formula's `desc`, when the project that publishes it names one.
  final String? homebrewDescription;

  final List<ProjectConfig> projects;
  final SourceLocation location;
}

class ProjectConfig {
  ProjectConfig({
    required this.path,
    required this.publish,
    required this.binaryPlatforms,
    this.dartDefinesFromPubspec = const [],
    this.linuxBuildImage,
    this.linuxDockerfile,
    this.build = const [],
    this.assets = const [],
    required this.location,
  });

  /// Repository-relative directory, canonicalized; "." for the root.
  final String path;

  final Set<PublishTarget> publish;

  /// Empty unless standalone Dart CLI archives were explicitly requested.
  final List<String> binaryPlatforms;

  /// Native manifest fields to project into Dart compile-time environment.
  final List<String> dartDefinesFromPubspec;

  /// Container image used to build Linux native-hook binaries (may contain
  /// `{arch}`, expanded to `amd64` or `arm64`). Overridden by
  /// `RK_DART_BUILD_IMAGE` when set in the environment.
  final String? linuxBuildImage;

  /// Repository-relative Dockerfile used to build & cache a content-hashed
  /// Linux native-hook build image automatically. Overridden by
  /// `RK_DART_BUILD_IMAGE` when set in the environment.
  final String? linuxDockerfile;

  /// The project's own command that builds its release assets: the program
  /// and its arguments, where `{out}` names the directory it writes to.
  /// Empty unless the project declares one.
  final List<String> build;

  /// The files [build] writes that the unit's GitHub release publishes,
  /// relative to its output directory, each under its own file name.
  final List<String> assets;

  final SourceLocation location;

  bool get wantsBinaries => binaryPlatforms.isNotEmpty;

  bool get buildsAssets => build.isNotEmpty;
}

/// The shape of a setting's value.
enum _Shape { text, texts, rows }

/// One setting `release.toml` may hold, and what it accepts.
final class _Setting {
  const _Setting(
    this.key,
    this.shape,
    this.example, {
    this.empty = false,
    this.choices,
    this.check,
    this.sameAs,
    this.hint,
  });

  final String key;
  final _Shape shape;

  /// The setting written out, for the remedy; `{unit}` is the unit's name.
  final String example;

  /// Whether an empty list is a value: `publish = []` publishes nothing.
  final bool empty;

  /// The only items it accepts: targets, platforms.
  final Iterable<String>? choices;

  /// Why a text value, or one item of a list, is refused; null when it is
  /// not.
  final String? Function(String value)? check;

  /// What no two items may share, for a list whose items may not repeat:
  /// assets are published under their file names.
  final String Function(String item)? sameAs;

  /// Where to read more, after the remedy.
  final String? hint;
}

/// What a project holds: a project row, or the unit's own table for a unit
/// of one project.
final _projectSettings = [
  const _Setting(
    'path',
    _Shape.text,
    'path = "packages/keybay"',
    check: _staysInside,
  ),
  _Setting(
    'publish',
    _Shape.texts,
    'publish = ["git-tag", "pub.dev"]',
    empty: true,
    choices: ReleaseConfig.targetNames,
    sameAs: _itself,
    hint: 'Run rk target list to see what each choice does.',
  ),
  const _Setting(
    'binary.platforms',
    _Shape.texts,
    'binary.platforms = ["macos-arm64"]',
    choices: ReleaseConfig.supportedPlatformsList,
    sameAs: _itself,
  ),
  const _Setting(
    'binary.defines_from_pubspec',
    _Shape.texts,
    'binary.defines_from_pubspec = ["app.name"]',
    empty: true,
    check: _dottedField,
    sameAs: _itself,
  ),
  const _Setting(
    'binary.linux_build_image',
    _Shape.text,
    'binary.linux_build_image = "my-app-release:{arch}"',
    check: _linuxBuildImage,
  ),
  const _Setting(
    'binary.linux_dockerfile',
    _Shape.text,
    'binary.linux_dockerfile = "tool/linux_release.Dockerfile"',
    check: _staysInside,
  ),
  const _Setting(
    'assets.build',
    _Shape.texts,
    'assets.build = ["tool/build.sh", "{out}"], run from the project\'s '
        'directory',
    check: _onlyOutPlaceholder,
  ),
  const _Setting(
    'assets.files',
    _Shape.texts,
    'assets.files = ["lib-macos-arm64.dylib"], relative to {out}',
    check: _insideOutput,
    sameAs: _publishedName,
  ),
  const _Setting(
    'homebrew.tap',
    _Shape.text,
    'homebrew.tap = "some-org/tools", as brew tap names it; omit it for '
        '<GitHub owner>/tap',
    check: _tapName,
    hint: 'Run rk target homebrew for the inferred default and example.',
  ),
  const _Setting(
    'homebrew.description',
    _Shape.text,
    'homebrew.description = "Fast tool that does one thing well"',
    check: _homebrewDescription,
    hint: 'brew info shows it; brew audit checks its style.',
  ),
];

/// What a unit holds: its project's settings, when it has one project, and
/// its own.
final _unitSettings = [
  ..._projectSettings,
  const _Setting(
    'tag',
    _Shape.text,
    'tag = "{unit}-v{version}"',
    check: _tagPattern,
  ),
  const _Setting('project', _Shape.rows, '[[release.{unit}.project]]'),
];

/// The project settings a unit with project rows keeps on the rows.
const _rowSettings = {
  'path',
  'binary.platforms',
  'binary.defines_from_pubspec',
  'binary.linux_build_image',
  'binary.linux_dockerfile',
  'assets.build',
  'assets.files',
  'homebrew.tap',
  'homebrew.description',
};

/// The groups dotted keys name, each holding some of the settings above.
const _groups = {'binary', 'assets', 'homebrew'};

/// Schema 2's names for the settings schema 3 groups.
const _schema2Names = {
  'binary_platforms': 'binary.platforms',
  'dart_defines_from_pubspec': 'binary.defines_from_pubspec',
  'build': 'assets.build',
  'assets': 'assets.files',
  'homebrew_tap': 'homebrew.tap',
  'homebrew_description': 'homebrew.description',
};

class _Reader {
  _Reader(this._root, this._path, this._diagnostics);

  final TomlTable _root;
  final String _path;
  final Diagnostics _diagnostics;

  static final _unitName = RegExp(r'^[a-z][a-z0-9_-]{0,62}$');

  ReleaseConfig? run() {
    final schema = _root['schema'];
    if (schema != ReleaseConfig.supportedSchema) {
      _diagnostics.add(
        'RK-CONF-002',
        schema == null
            ? 'release.toml must declare its schema version'
            : 'this rk understands schema ${ReleaseConfig.supportedSchema}, '
                  'and this file declares $schema',
        source: schema == null
            ? SourceLocation(_path, 1)
            : _root.locationOf('schema'),
        remedy: schema == null
            ? 'add: schema = ${ReleaseConfig.supportedSchema}'
            : schema == 2
            ? 'schema 3 groups settings under dotted keys; set schema = 3 '
                  'and rename these where they appear:\n'
                  '${[for (final MapEntry(:key, :value) in _schema2Names.entries) '  ${key.padRight(26)} -> $value'].join('\n')}'
            : 'upgrade rk, or use schema ${ReleaseConfig.supportedSchema}',
      );
      return null;
    }
    for (final key in _root.keys) {
      if (key == 'schema' || key == 'release') continue;
      _diagnostics.add(
        'RK-CONF-003',
        'unknown setting "$key"',
        source: _root.locationOf(key),
        remedy: 'release.toml holds only schema, release',
      );
    }
    final table = _root['release'];
    if (table is! TomlTable) {
      _diagnostics.add(
        'RK-CONF-005',
        table == null
            ? 'release.toml declares no release units'
            : '"release" must hold units, as in [release.core]',
        source: table == null
            ? SourceLocation(_path, 1)
            : _root.locationOf('release'),
        remedy: table == null
            ? 'add a unit, as in:\n'
                  '  [release.core]\n'
                  '  path = "packages/keybay"\n'
                  '  publish = ["pub.dev"]'
            : null,
      );
      return null;
    }
    final units = [
      for (final name in table.keys)
        ?_unit(name, table[name], table.locationOf(name)),
    ];
    if (_diagnostics.isEmpty) _checkTags(units);
    return _diagnostics.isEmpty ? ReleaseConfig._(units) : null;
  }

  UnitConfig? _unit(String name, Object? value, SourceLocation location) {
    if (!_unitName.hasMatch(name)) {
      _diagnostics.add(
        'RK-CONF-005',
        'unit name "$name" is not usable',
        source: location,
        remedy:
            'start with a lowercase letter, then lowercase letters, '
            'digits, hyphens or underscores',
      );
      return null;
    }
    if (value is! TomlTable) {
      _diagnostics.add(
        'RK-CONF-005',
        'unit "$name" must be a table, as in [release.$name]',
        source: location,
      );
      return null;
    }
    final table = _flat(value);
    if (!_checkShape(table, _unitSettings, unit: name)) return null;
    final rows = (table['project'] as TomlArray?)?.tables.map(_flat).toList();
    if (rows != null) {
      final inline = table.keys.where(_rowSettings.contains).toList();
      for (final key in inline) {
        _diagnostics.add(
          'RK-CONF-003',
          '"$key" belongs to a project in "$name"',
          source: table.locationOf(key),
          remedy: 'move it to the relevant [[release.$name.project]] row',
        );
      }
      if (inline.isNotEmpty) return null;
    }

    final unitTargets = <PublishTarget>{};
    final projectTargets = <PublishTarget>{};
    for (final target in _targets(table)) {
      if (target.scope == TargetScope.unit) {
        unitTargets.add(target);
      } else if (rows == null) {
        projectTargets.add(target);
      } else {
        _diagnostics.add(
          'RK-CONF-003',
          '"${target.configName}" belongs to a project in "$name"',
          source: table.locationOf('publish'),
          remedy:
              'move it to the relevant [[release.$name.project]] row\n'
              'Run rk target ${target.configName} for a complete example.',
        );
      }
    }
    final projects = [
      if (rows == null)
        _project(name, table, projectTargets, location)
      else
        for (final row in rows) _row(name, row),
    ];
    if (projects.contains(null)) return null;
    // A unit ships binaries from at most one project (RK-RES-009), so it
    // publishes at most one formula, described where it is selected.
    final formula = (rows ?? [table])
        .where((project) => project.keys.any((k) => k.startsWith('homebrew.')))
        .firstOrNull;
    final tap = formula?['homebrew.tap'] as String?;
    final unit = UnitConfig(
      name: name,
      publish: Set.unmodifiable(unitTargets),
      tagPattern: table['tag'] as String?,
      homebrewTap: tap == null ? null : _tapRepository(tap),
      homebrewDescription: formula?['homebrew.description'] as String?,
      projects: List.unmodifiable(projects.nonNulls),
      location: location,
    );
    _checkRules(unit, table);
    return unit;
  }

  /// [table]'s settings by their dotted names: its own keys, and each key of
  /// a group dotted keys made under the group's name, as `binary.platforms`.
  static TomlTable _flat(TomlTable table) {
    final flat = TomlTable(table.location);
    for (final key in table.keys) {
      if (table[key] case final TomlTable group when group.dotted) {
        for (final name in group.keys) {
          flat.values['$key.$name'] = group[name]!;
          flat.keyLocations['$key.$name'] = group.locationOf(name);
        }
      } else {
        flat.values[key] = table[key]!;
        flat.keyLocations[key] = table.locationOf(key);
      }
    }
    return flat;
  }

  /// A project row, whose targets are its project's own.
  ProjectConfig? _row(String unit, TomlTable row) {
    if (!_checkShape(row, _projectSettings, unit: unit, row: true)) {
      return null;
    }
    final targets = <PublishTarget>{};
    for (final target in _targets(row)) {
      if (target.scope == TargetScope.project) {
        targets.add(target);
        continue;
      }
      _diagnostics.add(
        'RK-CONF-003',
        '"${target.configName}" belongs to the unit "$unit"',
        source: row.locationOf('publish'),
        remedy: 'move it to [release.$unit]',
      );
    }
    return _project(unit, row, targets, row.location);
  }

  /// The project [table] declares, its values already checked, and what its
  /// settings require of one another.
  ProjectConfig? _project(
    String unit,
    TomlTable table,
    Set<PublishTarget> publish,
    SourceLocation location,
  ) {
    List<String> texts(String key) =>
        List.unmodifiable(table[key] as List<String>? ?? const <String>[]);
    final linuxBuildImage = table['binary.linux_build_image'] as String?;
    final rawDockerfile = table['binary.linux_dockerfile'] as String?;
    final linuxDockerfile = rawDockerfile == null
        ? null
        : _canonical(rawDockerfile);
    final project = ProjectConfig(
      path: _canonical(table['path'] as String? ?? '.'),
      publish: Set.unmodifiable(publish),
      binaryPlatforms: texts('binary.platforms'),
      dartDefinesFromPubspec: texts('binary.defines_from_pubspec'),
      linuxBuildImage: linuxBuildImage,
      linuxDockerfile: linuxDockerfile,
      build: texts('assets.build'),
      assets: texts('assets.files'),
      location: location,
    );
    if (project.dartDefinesFromPubspec.isNotEmpty && !project.wantsBinaries) {
      _rule(
        table.locationOf('binary.defines_from_pubspec'),
        'a project of "$unit" declares binary.defines_from_pubspec without '
            'binary.platforms',
        'the fields are compiled into its binaries: add binary.platforms, '
            'or remove binary.defines_from_pubspec',
      );
      return null;
    }
    if ((linuxBuildImage != null || linuxDockerfile != null) &&
        !project.wantsBinaries) {
      final key = linuxDockerfile != null
          ? 'binary.linux_dockerfile'
          : 'binary.linux_build_image';
      _rule(
        table.locationOf(key),
        'a project of "$unit" declares $key without binary.platforms',
        'add Linux targets to binary.platforms, or remove $key',
      );
      return null;
    }
    if (linuxBuildImage != null && linuxDockerfile != null) {
      _rule(
        table.locationOf('binary.linux_dockerfile'),
        'a project of "$unit" declares both binary.linux_build_image and '
            'binary.linux_dockerfile',
        'use binary.linux_dockerfile to let rk build and cache the image '
            'from source, or binary.linux_build_image to name a prebuilt image',
      );
      return null;
    }
    final apart = project.build.isEmpty != project.assets.isEmpty;
    if (apart || project.buildsAssets && project.wantsBinaries) {
      _rule(
        table.locationOf(
          project.build.isEmpty ? 'assets.files' : 'assets.build',
        ),
        apart
            ? 'a project of "$unit" declares '
                  '${project.build.isEmpty ? 'assets.files without assets.build' : 'assets.build without assets.files'}'
            : 'a project of "$unit" declares both assets.build and '
                  'binary.platforms',
        apart
            ? 'assets.build names the command, and assets.files the files it '
                  'writes that the release publishes; declare both'
            : 'rk compiles binary.platforms itself; a project releases '
                  'either those or what its own build writes',
      );
      return null;
    }
    for (final key in const ['homebrew.tap', 'homebrew.description']) {
      if (table.has(key) && !publish.contains(PublishTarget.homebrew)) {
        _rule(
          table.locationOf(key),
          'a project of "$unit" declares $key but does not publish to '
              'homebrew',
          'add "homebrew" to the publish list beside it, or remove $key',
        );
        return null;
      }
    }
    return project;
  }

  /// RK-CONF-003 for each key [table] does not hold, and RK-CONF-005 for
  /// each value of another shape, empty, outside its choices, repeated, or
  /// refused by its check: `<key>: <why>` at the key's line, with the
  /// remedy `as in <example>`. Whether every value is one rk accepts.
  bool _checkShape(
    TomlTable table,
    List<_Setting> settings, {
    required String unit,
    bool row = false,
  }) {
    final before = _diagnostics.found.length;
    final known = {for (final setting in settings) setting.key: setting};
    for (final key in table.keys) {
      final setting = known[key];
      if (setting == null) {
        final (message, remedy) = _unknown(key, known.keys, unit, row);
        _diagnostics.add(
          'RK-CONF-003',
          message,
          source: table.locationOf(key),
          remedy: remedy,
        );
        continue;
      }
      if (_refusal(setting, table[key]) case final why?) {
        _diagnostics.add(
          'RK-CONF-005',
          '$key: $why',
          source: table.locationOf(key),
          remedy: [
            'as in ${setting.example.replaceAll('{unit}', unit)}',
            ?setting.hint,
          ].join('\n'),
        );
      }
    }
    return _diagnostics.found.length == before;
  }

  /// Why [key] is not a setting here, and what to write instead: [known]
  /// are the settings it does hold.
  static (String, String) _unknown(
    String key,
    Iterable<String> known,
    String unit,
    bool row,
  ) {
    final where = row ? 'a project of "$unit"' : 'unit "$unit"';
    final group = key.split('.').first;
    if (row && _unitSettings.any((s) => s.key == key)) {
      return (
        '"$key" belongs to the unit "$unit", not to one of its projects',
        'a unit releases its projects under one $key — move it up to '
            '[release.$unit]',
      );
    }
    if (_schema2Names[key] case final renamed?) {
      return ('"$key" is schema 2\'s name for $renamed', 'write $renamed');
    }
    if (_groups.contains(key)) {
      return (
        'unknown setting "$key" in $where',
        'write its settings as dotted keys, as in '
            '${_unitSettings.firstWhere((s) => s.key.startsWith('$key.')).example}',
      );
    }
    if (key.contains('.') && _groups.contains(group)) {
      final names = [
        for (final name in known)
          if (name.startsWith('$group.')) name.substring(group.length + 1),
      ];
      return (
        'unknown setting "$key" in $where',
        '$group holds ${names.join(', ')}',
      );
    }
    return (
      'unknown setting "$key" in $where',
      '${row ? 'a project' : 'a unit'} holds ${known.join(', ')}',
    );
  }

  /// Why [value] is not one [setting] accepts, or null when it is.
  static String? _refusal(_Setting setting, Object? value) {
    switch (setting.shape) {
      case _Shape.rows:
        return value is TomlArray ? null : 'must be [[...]] rows';
      case _Shape.text:
        if (value is! String) return 'must be text';
        if (value.trim().isEmpty) return 'is empty';
        return setting.check?.call(value);
      case _Shape.texts:
        if (value is! List<String>) return 'must be a list of text';
        if (value.isEmpty && !setting.empty) return 'is empty';
        final seen = <String, String>{};
        for (final item in value) {
          if (setting.choices case final choices?
              when !choices.contains(item)) {
            return '"$item" is not one of ${choices.join(', ')}';
          }
          if (setting.check?.call(item) case final why?) return why;
          if (setting.sameAs case final same?) {
            if (seen[same(item)] case final first?) {
              return first == item
                  ? '"$item" is listed twice'
                  : '"$first" and "$item" would be published under one name';
            }
            seen[same(item)] = item;
          }
        }
        return null;
    }
  }

  /// RK-CONF-009: what a unit's settings require of one another.
  void _checkRules(UnitConfig unit, TomlTable table) {
    final name = unit.name;
    final targets = unit.publish;
    if (unit.tagPattern != null && !targets.contains(PublishTarget.gitTag)) {
      _rule(
        table.locationOf('tag'),
        'unit "$name" declares a tag but does not publish a Git tag',
        'add "git-tag" to publish, or remove tag',
      );
    }
    for (final target in targets) {
      for (final prerequisite in target.prerequisites.difference(targets)) {
        _rule(
          table.locationOf('publish'),
          '${target.configName} needs ${prerequisite.configName}',
          'add "${prerequisite.configName}", or drop "${target.configName}"\n'
              'Run rk target ${target.configName} for its requirements.',
        );
      }
    }
    if (unit.projects.length > 1 &&
        targets.contains(PublishTarget.gitTag) &&
        unit.tagPattern == null) {
      _rule(
        unit.location,
        'unit "$name" releases several projects, so its tag cannot be derived',
        'a set of packages has no canonical name — declare one, as in '
            'tag = "$name-v{version}"',
      );
    }
    final building = unit.projects.where((project) => project.buildsAssets);
    if (building.isNotEmpty && !targets.contains(PublishTarget.githubRelease)) {
      _rule(
        building.first.location,
        'unit "$name" builds release assets but does not publish a GitHub '
            'release',
        'add "github-release" and "git-tag" to its publish list: the '
            'assets are published as that release',
      );
    }
    if (targets.isEmpty &&
        unit.projects.every(
          (project) => project.publish.isEmpty && !project.wantsBinaries,
        )) {
      _rule(
        unit.location,
        'unit "$name" selects no release output',
        'add a publish target or binary.platforms',
      );
    }
    final homebrew = [
      for (final project in unit.projects)
        if (project.publish.contains(PublishTarget.homebrew)) project,
    ];
    for (final prerequisite
        in homebrew.isEmpty
            ? const <PublishTarget>{}
            : PublishTarget.homebrew.prerequisites.difference(targets)) {
      _rule(
        homebrew.first.location,
        'homebrew needs ${prerequisite.configName}',
        'add "${prerequisite.configName}" and its prerequisites to the unit '
            'publish list, or drop "homebrew"\n'
            'Run rk target homebrew for a complete example.',
      );
    }
    for (final project in homebrew) {
      if (project.wantsBinaries) continue;
      _rule(
        project.location,
        'a Homebrew project in "$name" names no binary platforms',
        'add binary.platforms, or drop "homebrew"\n'
            'Run rk target homebrew for supported values and an example.',
      );
    }
  }

  /// RK-CONF-009, for several tagged units: each names its tag, or a unit
  /// added later would change the tags the others already have.
  void _checkTags(List<UnitConfig> units) {
    final tagged = [
      for (final unit in units)
        if (unit.publish.contains(PublishTarget.gitTag)) unit,
    ];
    if (tagged.length < 2) return;
    for (final unit in tagged.where((unit) => unit.tagPattern == null)) {
      _rule(
        unit.location,
        'unit "${unit.name}" needs an explicit tag pattern',
        'this repository tags several units; declaring '
            'tag = "${unit.name}-v{version}" keeps this unit\'s public tag '
            'namespace stable if the repository changes again',
      );
    }
  }

  void _rule(SourceLocation at, String message, String remedy) =>
      _diagnostics.add('RK-CONF-009', message, source: at, remedy: remedy);

  /// The targets [table] publishes to, its names already checked.
  static Iterable<PublishTarget> _targets(TomlTable table) => [
    for (final name in table['publish'] as List<String>? ?? const <String>[])
      PublishTarget.named(name)!,
  ];

  static String _canonical(String path) {
    final parts = path
        .split('/')
        .where((p) => p.isNotEmpty && p != '.')
        .toList();
    return parts.isEmpty ? '.' : parts.join('/');
  }
}

String _itself(String item) => item;

String? _staysInside(String path) => path.startsWith('/') || path.contains('..')
    ? '"$path" leaves the repository; paths are relative to its root and '
          'stay inside it'
    : null;

String? _linuxBuildImage(String image) {
  if (image.isEmpty || RegExp(r'[\s\x00-\x1f\x7f]').hasMatch(image)) {
    return '"$image" is not a valid container image reference';
  }
  if (image.replaceAll('{arch}', '').contains(RegExp(r'[{}]'))) {
    return '"$image" uses a placeholder rk does not have; {arch} '
        '(amd64 or arm64) is the only one';
  }
  return null;
}

String? _dottedField(String field) =>
    RegExp(
      r'^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$',
    ).hasMatch(field)
    ? null
    : '"$field" is not a dotted pubspec field name';

String? _onlyOutPlaceholder(String argument) => argument.isEmpty
    ? 'an argument is empty'
    : argument.replaceAll('{out}', '').contains(RegExp(r'[{}]'))
    ? '"$argument" uses a placeholder rk does not have; {out}, the '
          'directory the build writes to, is the only one'
    : null;

String? _insideOutput(String asset) {
  final name = asset.split('/').last;
  if (relativeSegments(asset) == null || asset.contains('{')) {
    return '"$asset" is not a file inside the build\'s output; name it '
        'relative to {out}, without the placeholder, as in "$name"';
  }
  if (name.toLowerCase() == 'release-manifest.json') {
    return '"$asset" would be published as $name, which is rk\'s own';
  }
  if (name.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
    return '"$asset" cannot be published under a name with a control '
        'character';
  }
  return null;
}

/// An asset is published under its file name, which GitHub compares
/// without case.
String _publishedName(String asset) => asset.split('/').last.toLowerCase();

String? _tagPattern(String pattern) {
  if ('{version}'.allMatches(pattern).length != 1) {
    return 'must contain {version} exactly once';
  }
  if (pattern.replaceAll('{version}', '').contains('{')) {
    return 'uses a placeholder rk does not have; {version} is the only one, '
        'and the rest is literal text';
  }
  // What git is handed is the pattern with a version in it, so that is what
  // is checked; every version rk accepts is itself ref-safe.
  final issue = refNameIssue(pattern.replaceAll('{version}', '0.0.0'));
  return issue == null
      ? null
      : 'git will not accept it: $issue; a tag is a git ref, so its name '
            'follows git\'s rules';
}

/// Homebrew limits a formula's `desc` to one line of 80 characters. The
/// renderer escapes it; this keeps the release from failing `brew audit`.
String? _homebrewDescription(String description) =>
    description.runes.length <= 80 &&
        description.runes.every((rune) => rune >= 0x20 && rune != 0x7f)
    ? null
    : 'must be one line of at most 80 characters';

String? _tapName(String tap) =>
    RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$').hasMatch(tap) &&
        !tap.split('/').any((part) => part == '.' || part == '..')
    ? null
    : 'must be a tap name, owner/name, as brew tap takes it';

/// The GitHub repository behind a tap named as `brew tap` names it: brew
/// finds `owner/name` at `owner/homebrew-name`, and takes that full name too.
String _tapRepository(String tap) {
  final [owner, name] = tap.split('/');
  return name.startsWith('homebrew-') ? tap : '$owner/homebrew-$name';
}

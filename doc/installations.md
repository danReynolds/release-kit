# Choose the commands you use

From a project with `release.toml`:

```sh
rk use                          # compare sources and available updates
rk use --list                   # inspect without opening the TUI
rk use local                    # reuse this checkout's stage or compile, then select
rk use local --live              # run source directly while editing
rk use local --rebuild           # force a fresh compiled local snapshot
rk use install homebrew          # install without changing the selection
rk use install homebrew --latest # install the latest compatible version
rk use homebrew                  # select it; install first if missing
rk use uninstall pub             # confirm removal of an inactive installation
```

`rk use` with no source opens the interactive table, which
installs, updates and removes from its rows.

The picker opens inline beneath your prompt and grows to fit its content, up to
24 rows. The source table is left-aligned and capped at 104 columns, shrinking
with narrower terminals. Other command matrices cap at 128 columns to fit their
additional outputs. Your terminal keeps its background; green marks the effective
default and blue marks action focus. The table accepts mouse clicks; hovering
does not highlight buttons or move keyboard focus. It opens without focus, so
the default stays green until you navigate or click. Checkmarks and reverse
video preserve those distinctions with `NO_COLOR`. Use Tab or arrow keys to
navigate and Enter to choose. Other command matrices use keyboard controls.

A successful source switch for one project closes the picker and leaves its result in
shell history. With several projects, the picker stays open so you can change
another row; choose Done or press Escape when finished. `-p` limits it to one
project and restores single-action completion. Errors stay open for inspection
and retry. The source table shows unavailable reasons and repair commands
beneath the affected row and disables unavailable actions. Uninstall appears in
the footer for a focused inactive installation. Removal asks for confirmation
and restores your place when cancelled; it never removes the active or saved
selected source.


Long configuration reviews and explanations show a scrollbar and accept
PageUp/PageDown or Home/End from their footer actions. Discovery notes in
`rk init` explain omitted packages and build-platform choices before you write
the configuration.

The table groups sources by executable package. Up/Down moves between sources;
Left/Right chooses an action; Tab moves between buttons. Enter activates exactly
the blue action. **Default** is a static badge: the commands resolve to that
source on the process's PATH. **Selected** means RK has saved the selection,
but something earlier on PATH can still take precedence. `--list --json` also
reports each resolved command path. Shell aliases and functions are outside
this process-level PATH check.

Bare commands print an inventory when redirected. Explicit source arguments
work without a TUI; `--json` produces one structured report. Noninteractive
removal needs `--yes`. SDK packages are consumed as dependencies and do not
appear as installations.

## Install and update

`rk use` opens with **Installed** from local inspection and **Available** checking
in the background. Each source finishes independently. You can use an installed
version while checks run, and a failed check leaves that version usable. Focus
an affected row to see its error; **Retry** checks just that source and **Refresh**
checks all sources. Closing the picker cancels its background network requests.
`--list` and redirected commands remain local, without remote checks.

**Update** appears only when a successful check confirms a newer compatible
version. Checking and current sources have no Update button; an absent
installation offers **Install** after its version check.

While an install or update runs, other rows and Refresh remain usable. Additional
actions show **Queued** and run in order, keeping package-manager and routing
changes serialized. Esc cancels queued actions and lets the running operation
settle safely. A failed operation clears the queue for review.

**Use** selects an installed source and closes a single-project picker.
**Install** or **Update** installs the displayed available version and keeps the picker open.
It does not select another source. If you update the source already selected,
its new version runs on the next command. Local has no remote version: **Use**
prepares and selects the checkout you are in, reusing its completed stage when
possible. Select **Use** again after edits to refresh Local. Explicit `rk use pub`, for example,
still installs first when missing; the table keeps those two actions separate.

| Source | What Available means | Install / Update |
| --- | --- | --- |
| Homebrew | Stable RK-generated formula in the configured public tap for this host | Refresh Homebrew metadata, verify the formula still matches, then install or upgrade that formula |
| Pub | Highest stable, non-retracted release with the same commands and a compatible installed Dart SDK | Activate that exact version with Pub; its dependency solver remains the final compatibility check |
| GitHub | Stable release matching this release unit, with an archive for this host | Download the checked archive and verify its size, checksum, layout, and executable |

Checks do not install packages or refresh Homebrew's local repositories.
A Homebrew update runs `brew update` before installing; it can refresh other
tap metadata, but RK only asks to install or upgrade the chosen formula.
Existing Homebrew links follow the package manager's normal upgrade behavior.
The manager protects RK's source selection, not external shell aliases or links.

Installations show progress in place. Escape or Ctrl+C during a package-manager
operation waits for it to finish safely. An update already committed is retained,
and RK finishes recording it before restoring the terminal. Cancellation is not
an undo operation. Completed installations never automatically move focus to **Use**.

## Workspaces and multiple commands

One executable package is inferred. With several, an explicit source requires
its package name; the bare table lets you work through all of them:

```sh
rk use
rk use local -p orbit_cli
rk use install pub --project orbit_admin
rk use uninstall homebrew -p orbit_cli --yes
```

`-p` names the native package, not a release unit or an individual command. If
`orbit_cli` exports `orbit` and `orbit-admin`, they switch together. A shared SDK
follows that installation's dependency graph; it cannot be selected separately.

Commands look for a containing `release.toml`, stopping at a repository boundary.
They do not maintain a global application picker. Outside an RK project, they
report that no RK setup was found. The selected executables themselves work
from any directory.

## Sources

| Source | When offered | Preparation and execution |
| --- | --- | --- |
| Local | Package declares executables | Reuse this clean checkout's staged binary for the host, or compile a development snapshot (`--live` runs source with Dart) |
| Homebrew | Project publishes to Homebrew | Install the configured tap/formula with `--skip-link`; launch it through Homebrew's `opt` link, which follows upgrades |
| Pub | Project publishes to pub.dev | Activate the package with `--no-executables`; run its native global activation |
| GitHub | Project publishes native binaries through GitHub Releases | Download the latest stable release matching the unit's tag pattern and the current platform |

Existing Pub and Homebrew installations are discovered through their native
metadata: Pub's activation, and Homebrew's `opt/<name>` link with the receipt
that names the tap it came from (what `brew list --full-name` reads), so
inspecting Homebrew asks `brew` only for its prefix. Pub path/Git activations are identified as a different source and are
not overwritten. Custom Pub registries and private GitHub downloads are not
supported by these installation adapters yet. A missing Dart or Homebrew tool
is reported with a reason; RK does not install the package manager itself.

`install` leaves routing unchanged. `use` prepares a missing installation and
then switches. Existing published installations are reused, never silently
upgraded. Local first reuses a completed release stage when the checkout is
clean and its commit, tree, release configuration, origin and host platform
match. It verifies the host archive against its recorded checksum and installs
the complete bundle, preserving signatures and native library paths. No Dart
SDK, signing credentials, public-target reads or rebuild are needed to use it.
Only this archive is checked; other platforms' artifacts are not read.

Without a matching stage, Local refreshes dependencies and compiles every
declared executable from the checkout, including uncommitted edits. Normal
commands then launch those compiled copies without starting Dart's compiler.
After editing or pulling source, run `rk use local` again to rebuild. RK does
not pull source or check it for changes on every launch.

`rk use install local` prepares without switching, keeping the currently selected
copy usable. `rk use local` prepares and selects. An installed copy from the
same stage archive is reused, including after `rk clean` removes the stage.
The copy lives in the installation store, independently of the stage. Stage
preparation never changes the selected installation. Both commands accept
`--live` to retain direct Dart source execution, where edits take effect on
the next invocation. A live checkout counts as installed only while selected.
The launched program keeps your working directory, arguments and stdio in
both modes. Compiled programs see their executable as `Platform.script`;
use `--live` for programs that require source-relative files or JIT features.
`--list --json` identifies Local's `mode`, original `checkout`, installed
`version`, and artifact `location`. New compiled builds also record `build`:
`built_at` (UTC completion time), `commit` and `dirty`. The table and `--list`
show these saved observations, so two builds of the same version are distinct.
A staged Local copy also records `stage` (the stage identity) and
`archive_sha256` under `build`, and reports "Installed from stage". Its
`built_at` is the installation time. A source build records compilation time.
Git state is read once after dependency resolution and before compilation;
`dirty` includes tracked edits and untracked files across the repository.
Unknown Git state is reported as unknown. Older builds remain usable without
this information. These observations do not check whether the checkout has
changed since compilation or identify edits made during the build.

GitHub archives must use RK's current release manifest and supported single-file
or Dart bundle layout. The installer checks the manifest's unit, version and
tag, archive size and SHA-256, and the complete file inventory. It rejects
links, traversal, duplicate entries and unknown files, and keeps the
archive's file modes. The command must successfully report the released
version before the installation is accepted. Checksums prove consistency
with that GitHub release; they are not independent publisher authentication.

## Routing and recovery

A failed build or package-manager command keeps a short error summary and the
complete tool output. `--json` includes it in `attachments`, linked by the
problem's `evidence` field. The picker shows it in scrollable error details.
Exiting on the failure also writes the report and output under `.rk/diagnosis`
and prints its path. RK never reads these diagnostic files back; they can be
deleted. Native build failures include the Dart compiler path and configured
helper. Fix the reported error and retry the same command; a failed Local
rebuild leaves the previous selected commands usable.

Command launchers live in `$XDG_DATA_HOME/rk/bin`, or `~/.local/share/rk/bin`.
Each one names its project and source in a header, so rk reads the selection
back from the launchers rather than storing it. GitHub downloads live in
`downloads/<package>/<version>` beside `bin`; compiled Local copies live in
`local/<package>/<build>`, with a small record of their version, checkout and
executables. Inspection shows the selected Local build, or the newest completed
one when another source is selected. `use`
replaces each command's launcher atomically. A failed prepare or a
cancellation before the launchers are written leaves the old selection
usable. Cancelling waits for the current package-manager operation to settle;
an installation that already finished can remain installed without being
selected.

On fish, `use` prepends this directory through `fish_add_path` using universal
state. Existing fish sessions normally pick that up at their next prompt.
Other shells receive the exact PATH command to run and persist in their own
configuration. RK never rewrites shell startup files. The next `rk use --list`
checks the environment actually inherited from the shell.

A launcher names its project by package name and its source by name, as in
`# rk-managed:orbit_cli:homebrew`, and each command's launcher is read on its
own. RK refuses to overwrite a command in its bin directory that it did not
write, or that it selected for another project; `rk use --list` reports a
command another project's launcher holds. Changing a project's origin or
moving its checkout does not lock rk out of its own commands. A launcher rk
0.1.14 wrote names its project by a hash and forwards to that project's
`projects/<hash>/current`, which records the source: rk reads the selection
from there, and the next `rk use` of a project exporting the command replaces
it.

Removing a source any of the project's commands runs is refused: select
another first. Local uninstall removes RK's compiled copies and keeps the checkout.
Uninstalling Pub or Homebrew removes that package manager's installation,
including one installed outside RK. GitHub uninstall removes RK's downloads
for that project. An update replaces the previous download once the new one is
installed and routed. A download is recorded by its directory, so an install
or update interrupted after unpacking finishes when it runs again, without
downloading again.

If a checkout or native installation moves or disappears, launchers stop with
repair instructions. They do not fall back to another source. Homebrew and Pub
launchers follow their package manager's own upgrades: `brew upgrade` moves the
`opt` link, and `dart pub global run` runs whatever Pub has activated.

### When rk's own checkout does not compile

Compiled Local keeps working if source edits break compilation. A failed
`rk use local` leaves the previous compiled commands selected. A successful
rebuild retires older copies, except copies still used by any launcher.

With `rk use local --live`, `rk` runs the source itself: while that checkout
does not compile, `rk use` cannot run to switch back. Fix the source, or run
an already installed rk by its path from the checkout:

```sh
$(brew --prefix)/opt/rk/bin/rk use homebrew
dart pub global run rk use pub
~/.local/share/rk/downloads/rk/<version>/rk use github
```

The published rk must already be installed (`dart pub global activate rk`
installs one) and newer than 0.1.14, which refuses to replace these
launchers.

## Implementation and qualification

`use` shares the bounded table, focus treatment, detail view and terminal
lifecycle with [`status`](status.md). Green identifies the
effective local default; blue identifies the one action Enter will activate.
Status uses green for verified stage/publication facts. Its cells inspect
release evidence, while Use changes local installations and command routing.

`installations/manager.dart` owns the shared operation lifecycle;
`installations/store.dart` owns the launchers. Provider adapters
live beside their publication counterparts under `targets/*/installation.dart`.
The Local adapter reuses staged archives and owns development compilation and
live source preparation. The Fleury views in `tui/`
provide input and presentation and call the same coordinator as explicit CLI
commands. Publication modules do not import the installation adapters.

The TUI dependency raises RK's minimum SDK to Dart 3.10.4. Fleury is confined to
`lib/src/tui`. Elsewhere rk imports only the Dart team's `crypto`, `pub_semver`
and `yaml`: SHA-256 digests, Pub's version semantics (the Pub installation
adapter evaluates SDK constraints with them), and pubspecs read as Pub reads
them. A test in `test/end_to_end_test.dart` keeps it that way. One HTTPS fetch
serves the pub.dev and GitHub checks and downloads, following their
redirects. The GitHub adapter reuses the release engine's exact archive
inventory validator. `RK_TIMINGS=1` traces where an installation command's
time goes.

The [qualification record](archive/installation-qualification.md) lists the
checks run when installations were built.

### Local packages with native build hooks

Compiled Local uses `dart build cli` to bundle native libraries alongside each
executable. The bundle remains usable if the checkout or hook cache moves.
Projects with native hooks and configured Dart defines use the same hook-aware
compiler selection as releases. Until the stock SDK supports declarations,
install the matching [Dart build helper](../tool/dart_build_patch/README.md)
and set `RK_DART_BUILD_TOOL` (or put `rk-dart-build` on PATH). Local snapshots
use executable output on every platform; signed macOS releases retain their
separate runtime and AOT module. Pure Dart projects can use `dart compile exe`
for declarations without the helper. Failed builds leave the selected command
usable and never silently drop declarations or native libraries.

With `--live`, for a package whose resolved dependencies contain `hook/build.dart`, RK
starts Dart in the owning package so a cold launch prepares its native assets.
A generated bootstrap then starts the original entrypoint in an isolate with
the caller's working directory. Arguments, stdin, exit status and Platform.script
continue to describe the actual application. Native source edits rerun the hook
through Dart's normal cache checks.

This covers Dart's current directory-dependent hook discovery. Plain Dart local
packages retain the direct launcher. Reselect Local after adding/removing a hook
dependency, changing package resolution, or upgrading RK from an older launcher.
An existing local selection does not rewrite its own generation automatically.

Installation discovery allows unpublished path and Git dependencies in
development checkouts. Release planning and publication retain their existing
dependency-source checks.

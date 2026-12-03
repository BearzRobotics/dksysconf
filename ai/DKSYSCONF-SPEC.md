# dksysconf — Specification

**Status:** draft 0.1 (2026-12-02). Normative where it says MUST / MUST NOT; everything under "Open questions" is undecided. Requirements are listed in
`DKSYSCONF-REQUIREMENTS.md` (IDs `DKS-nnn`). Engineering standards: `AGENTS.md`. The survey this comes from: `docs/tasks.md`.

## 1. Purpose

FenrirOS packages put files on the disk. Some of them also need the system to *notice* those files: a database rebuilt, an account created, a directory given an owner,
the previous kernel kept, a boot entry added. Today each package does that in its own install script or trigger (54 packages have scripts), repeating the same work
and with no way to run it again when something went wrong. dksysconf is the one program that does that work, from small rule files that packages ship.

apk decides *when* (its triggers and install scripts call dksysconf). dksysconf decides *what* and *in which order*, does it, records the result, and can do it all again
(`run --all`) or say what is out of date (`check`). It may be pointed at another root (`--root DIR`): an image being built, the installer's target, a rescue mount.

Modeled on the ideas of Solus's usysconf (rules in TOML, triggers, a repair command). Written for apk and FenrirOS in Zig, not ported; no usysconf code is used.

## 2. Boundaries

dksysconf MUST NOT: install, remove or upgrade packages; reinstall the boot loader (docs/os/boot-loader.md in the dkbuild repository: only on purpose, by hand); rewrite
configuration that people own (it MAY append, as `dklilo config --add-missing` does, when the task is defined to); restart services (it MAY print that one is needed).
It does not parse apk's database and tracks no packages. It needs no D-Bus, no systemd, no network, no libraries but libc (static musl build, like dkconsole and dklilo).
It reads TOML with toml-zig (https://github.com/BearzRobotics/toml-zig), a build dependency fetched at build time like dkconsole's.

## 3. Concepts

- **Task:** one unit of setup work with a unique name: a program to run (argv, no shell) or a built-in task of the program. Safe to run again, always.
- **Rule file:** a TOML file with one or more tasks. Packages ship them in `/usr/lib/dksysconf/rules.d/`; an administrator overrides or disables in `/etc/dksysconf/rules.d/`.
- **Trigger directory:** a directory whose change makes a task due (the same directories apk triggers watch).
- **Root:** the directory standing for `/` (`--root`, default `/`). Rules, state and programs are all inside it.
- **State:** `/var/lib/dksysconf/<task>.toml` inside the root: when the task last ran, its result, its exit status and duration. `check` compares it with the trigger directories.

## 4. Rule files

Locations, in this order: `/usr/lib/dksysconf/rules.d/*.toml`, then `/etc/dksysconf/rules.d/*.toml`. A task in `/etc` with the same `name` replaces the packaged one;
`disabled = true` there turns it off. Files are read in name order. A rule file MUST be a regular file owned by root and not writable by group or others, in a directory with
the same properties, or it is refused with a message (and the other files still load): rules run as root.

```toml
[[task]]
name        = "glib-schemas"                      # [a-z0-9][a-z0-9._-]*, unique over all rule files
description = "Compile the GLib settings schemas"
run         = ["/usr/bin/glib-compile-schemas", "/usr/share/glib-2.0/schemas"]   # argv; the first is an absolute path; never a shell string
when        = ["/usr/share/glib-2.0/schemas"]     # trigger directories: due when one changed since the last good run
after       = []                                  # tasks that must finish first (ordering only; does not pull them in)
before      = []
needs       = ["/usr/bin/glib-compile-schemas"]   # paths that must exist; if one is missing the task is "skipped (not installed)", not a failure
watch       = ["/usr/bin/glib-compile-schemas"]   # files (not directories): due also when one is newer than the last good run (a tool upgraded); default none
online      = false                               # true: needs a running system (/proc, /sys, services): skipped when --root is not "/"
timeout     = 120                                 # seconds; the task is killed after that (default 300)
failure     = "warn"                              # "warn": log it and go on; "fatal": the tasks that come after it are skipped
env         = { LC_ALL = "C" }                    # added to a cleaned environment (PATH and LANG only)
dirs        = "none"                              # what to do with the trigger directories that matched: "none"; "append" (added to the arguments);
                                                  # "each" (the program runs once for each directory, which is added as the last argument)

[[task]]
name        = "font-cache"                        # a font package installed, updated or removed: the directory it put files in
description = "Rebuild the font cache for the font directories that changed"
run         = ["/usr/bin/fc-cache", "-s"]
when        = ["/usr/share/fonts", "/usr/share/fonts/*"]
needs       = ["/usr/bin/fc-cache"]
dirs        = "append"                            # run --all: every directory the patterns match

[[task]]
name        = "icon-cache"
description = "Rebuild the icon cache of each icon theme that changed"
run         = ["/usr/bin/gtk-update-icon-cache", "-f", "-t", "-q"]
when        = ["/usr/share/icons/*"]
needs       = ["/usr/bin/gtk-update-icon-cache"]
dirs        = "each"                              # gtk-update-icon-cache takes one theme directory (gtk3's tool: the gtk4 package removes its own copy)

[[task]]
name    = "kernel-keep"
builtin = "kernel-keep"                           # a task the program implements (section 8), instead of run
```

Validation: unknown keys, a task with both or neither of `run` and `builtin`, an unknown `builtin`, a non-absolute `run[0]`, a name used twice in one directory and ordering cycles are
errors reported with the file and the line of the task's `[[task]]` header (toml-zig keeps no line for single keys; a syntax error carries its own line and column); `list` and `check` report them, `run` refuses only the tasks involved. Later kinds (phase 2, section 9): `[[path]]` (directory, owner, group,
mode, capabilities: what 26 post-install scripts and `setcap` do by hand), `[[member]]` (a user in a group).

## 5. Commands

```
dksysconf [--root DIR] [--no-chroot] [--dry-run] [--log FILE] COMMAND
  list                      the tasks, in the order they would run, with the state of each (never run, ok, failed, skipped, due)
  show NAME                 one task: the rule, where it came from, the state, what makes it due
  run NAME...               run those tasks (and nothing else), in order
  run --all                 run every task that is not disabled, in order
  run --trigger DIR...      run the tasks whose `when` names one of those directories (what apk's trigger scripts call)
  check                     what is due or failed, without running anything; exit status 3 if there is something
  status                    the state of every task, as `list` without the order
  help, version
```

`NAME -- ARG...` passes ARG... to a built-in task (section 8). `--dry-run` prints what would run and writes nothing. Exit status: 0 everything asked ran or was
skipped for a stated reason; 1 a task failed (the others still ran); 2 usage or a rule error; 3 `check` found something. Messages go to standard error, one line per task (`ok`,
`skipped (not installed)`, `FAILED (exit 1, see LOG)`); the program's own output goes to the log (`--log`, default `/var/log/dksysconf.log` inside the root, appended; 1 MiB then
`.1`).

## 6. Execution

0. A task's state records when it FINISHED. A program that writes its result into a directory it watches (glib-compile-schemas) would otherwise be due forever; the cost is that a
   change made in the same few milliseconds as the end of a run (file times come from a coarse clock) is missed, which one instance per root and apk's lock rule out in practice.
1. One instance at a time per root (a lock in `/var/lib/dksysconf`); a second waits, then says so and exits.
2. Order: a topological order of `after` and `before`, ties broken by name. A failure marked `fatal` skips the tasks after it in that order and says which. Other failures do not stop anything.
3. A task runs in the root: with `--root DIR` and privilege, the child does `chroot(DIR)` and `chdir("/")` before `execve`; `--no-chroot` (for tests) runs the programs on the host
   with no path translation. `online` tasks are skipped with a message when the root is not `/` or `/proc` is absent.
4. The child gets a cleaned environment, no terminal, standard input from `/dev/null`, its own process group (killed whole on timeout), and its output captured to the log.
5. With `dirs` other than `none`, the directories are the ones `run --trigger` was given that match a `when` pattern; with `run --all` and `check` they are the directories under the root that match the
   patterns (a theme directory without an `index.theme` is left out). A task with `dirs` and no matching directory is skipped ("nothing to do").
6. A task that needs a path that is missing is skipped, not failed: packages ship rules for tools that may not be installed.
7. `run --trigger DIR` where no installed task names DIR does nothing and exits 0 (apk may call it for a directory whose rule is not installed).

## 7. Integration

- **apk:** a package keeps its `triggers = [...]`; its `trigger` script is `command -v dksysconf >/dev/null 2>&1 && exec dksysconf run --trigger "$@"; exit 0`
  (dkbuild gives packages that script; the dksysconf package is a dependency of those that need it). Install and upgrade scripts that set up accounts, directories or
  permissions become rules; scripts that must run at one moment of a transaction (the kernel's stash before an upgrade) call a built-in task with arguments.
- **Image builds (dkbuild) and the installer:** after the packages are in place, `dksysconf run --all --root DIR` once. During a bootstrap, when dksysconf is not installed yet,
  the trigger scripts do nothing silently; this one run makes the system consistent. The installer (dkinstaller) calls it once on `/target` after the extra packages and before
  the boot loader step; a failure is reported to the user and does not stop the install (docs/requests-2026-12-01-dkinstaller-dklilo.md in the dkbuild repository).
- **sd-tools:** the existing `sd-sysusers` and `sd-tmpfiles` stay; the first tasks call them (reuse, not reimplementation).
- **kernel-keep:** section 8.

## 8. Built-in tasks

Only what cannot be "run this program when that directory changes".

- **kernel-keep:** keeps the kernel an upgrade replaces. The behaviour is defined by `packages/k/kernel-keep/files/kernel-keep` and its tests `tests/kernel-keep.sh` in the dkbuild
  repository (43 checks: the newest two kernels stay, the running one never goes, `.old` link, old series names kept as links, same-release rebuilds replace, a limit in
  `/etc/kernel-keep.conf` never below two, per-package state, the call to `dklilo config --add-missing`). The built-in MUST pass the same cases; until it does, the shell script stays: the kernel packages still call `kernel-keep stash` and `finish` themselves (they must run at one moment of the transaction), and phase 1 ships
  rules (`rules.d/10-kernel.toml`) that run `kernel-keep prune linux` and `prune linux-lts`, which are safe to repeat. Sub-commands: `dksysconf run kernel-keep -- stash PKG` (pre-upgrade), `-- finish PKG` (post-install, post-upgrade), `-- list PKG`, `-- prune PKG`.
- **boot-entries:** asks dklilo for `config --add-missing` when the system boots with dklilo and dklilo has the command (today called by kernel-keep).

## 9. Phases

1. **Phase 1:** the program with `list`, `show`, `run`, `check`, the rule format, state and the log; rule files for the 13 database and cache tasks of `docs/tasks.md` (A: the 11 that exist as triggers or scripts today, and the font and icon caches) and for `sd-sysusers` and `sd-tmpfiles`;
   the `kernel-keep` shell script run by a rule. Packages switch their triggers to `dksysconf run --trigger`.
2. **Phase 2:** the built-in `kernel-keep` (the shell script retired); `[[path]]` and `[[member]]` rules replace the mkdir/chown/chmod/setcap/usermod scripts (26 post-install scripts only create a
   directory), and `check` reports a wrong owner or mode.
3. **Phase 3:** first-boot tasks, the installed-system initramfs, GRUB and systemd-boot configuration when those loaders are in use.

## 10. Build, packaging and acceptance

Zig 0.17.1 (as dkconsole); no system libraries; `zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe` makes a static binary. Package `dksysconf` (a dkbuild recipe with the
`zigdeps` option like dkconsole) installs `/usr/sbin/dksysconf`, the files of `rules.d/` in this repository to `/usr/lib/dksysconf/rules.d/`, the manual pages `dksysconf(1)` and `dksysconf.rule(5)` (`docs/manpage/template.md`).

Acceptance: unit tests for the rule parser (every validation error above), ordering (cycles, ties, `fatal`), staleness (`when` against the state) and the permission checks, run in a scratch root
with `--no-chroot` and stub programs; an end-to-end test that builds a root, runs `run --all --root`, then `check` returns 0; a second `run --all` changes nothing that matters (idempotent);
the same on a dkbuild image (the dkde-devel ISO tests: `tests/iso-boot.sh` runs `dksysconf check` and expects 0).

## 11. Decisions (2026-12-02) and open questions

Decided:

1. **Events:** no `events` key. A package script that must act at one moment of a transaction calls a built-in task with arguments (`run kernel-keep -- stash linux`). Revisit when a second consumer appears.
2. **`when`:** directories only (phase 1), matching what apk triggers watch.
3. **Parallelism:** none; tasks run one after another in order.
4. **Program upgraded:** the optional `watch` key (section 4) makes a task due when a listed file is newer than the last good run. `needs` is not used for this.

Open:

5. Where the first-boot tasks live and what triggers them (a dinit service that runs `dksysconf run --all` once): phase 3.

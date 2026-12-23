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
errors reported with the file and the line of the task's `[[task]]` header (toml-zig keeps no line for single keys; a syntax error carries its own line and column); `list` and `check` report them, `run` refuses only the tasks involved.

### 4.1 Rules that are not programs: `[[path]]` and `[[member]]` (phase 2)

Decided 2026-12-02. These fill the gaps `sd-tmpfiles` leaves; they do not create directories (109 recipes already ship `tmpfiles.d` files and the `tmpfiles` task runs them).
A path or member rule is a task like any other: it has a `name` (unique among all tasks), a state file, and the keys `description`, `after`, `before`, `needs`, `disabled` and `failure`,
and it shows up in `list`, `show`, `run` and `check`. It has no `run`, `when`, `watch`, `dirs`, `env` or `online`.

```toml
[[path]]
name  = "dbus-launch-helper"
path  = "/usr/libexec/dbus-daemon-launch-helper"   # must exist, or the rule is "skipped (not installed)"; never a symbolic link
owner = "root"                                     # a name or a number; names are looked up in the root's /etc/passwd when the rule runs
group = "messagebus"                               # a name or a number (the root's /etc/group)
mode  = "4750"                                     # octal digits, 3 or 4 of them (the setuid, setgid and sticky bits are the 4th)
caps  = "cap_net_raw,cap_net_admin+eip"            # optional: file capabilities, as setcap(8) takes them
after = ["sysusers"]                               # the group may be created by an earlier task

[[member]]
name  = "libvirt-member"
user  = "qemu"
group = "kvm"
needs = ["/usr/sbin/usermod"]
```

- **owner, group, mode, caps** are each optional, but a `[[path]]` has at least one. A key that is absent is left as it is.
- **Applying** a path rule opens the path inside the root without following any symbolic link (`openat2` with `RESOLVE_IN_ROOT`, so even an absolute link in the target cannot
  lead out of it), then changes owner and group first and the mode after (changing the owner clears the setuid bits), and runs `setcap` last, inside the root, for `caps`.
  A path that is itself a symbolic link is refused. Names are resolved at that moment, not when the rule is loaded, because `sysusers` may have created the account in the same run.
  A number is taken as it is. A name that does not exist fails the task with a message naming it.
- **Due:** a path rule is due when its owner, group or mode differs from the rule (`check` says which: "owner is 0:0, want 120:120"), or, with `caps`, when the file is newer than the last good
  run (an upgrade replaces the file and drops its capabilities) or the task never ran. The state of the last run does not otherwise matter: this is what repairing means.
- **`caps` needs `setcap`:** `/usr/bin/setcap` is an implied `needs`; if it is missing the task is skipped, not failed.
- **A member rule** runs `usermod -a -G GROUP USER` inside the root, unless the user is already in the group (a supplementary member in `/etc/group`, or the primary group in `/etc/passwd`),
  so it is safe to repeat. `/usr/sbin/usermod` or `/usr/bin/usermod` (the first that exists) is an implied `needs`. A user or group that does not exist fails the task with a message naming it. Due: the user is not in the group.
- **No direct edit of `/etc/group`** in this phase. It is state the shadow tools own (locking, `/etc/gshadow`, labels); where `usermod` is not installed the task is skipped.
  A fallback for minimal roots may come later, with the locking.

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
skipped for a stated reason; 1 a task failed (the others still ran); 2 usage or a rule error; 3 `check` found something. Messages go to standard error, one line per task that ran (a skipped one speaks only when named, or after a fatal failure; the user, 2026-12-07) (`ok`,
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

- **apk (decided 2026-12-02, with the dkbuild session): no existing package changes.** In dkbuild a recipe's hash covers `patches/`, `files/` and `scripts/`, so editing any package's trigger
  or install script rebuilds it and everything that depends on it (glib alone sits under most of the tree). Therefore:
  1. **The `dksysconf` package itself declares every trigger directory** the shipped rules name (`/usr/share/glib-2.0/schemas`, `/usr/share/mime/packages`, `/usr/share/applications`,
     `/usr/lib/gio/modules`, `/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders`, `/usr/lib/udev/hwdb.d`, `/etc/udev/hwdb.d`, `/usr/lib/modules/*/extra`, `/usr/share/fonts`, `/usr/share/fonts/*`,
     `/usr/share/icons/*`, the GHC and VLC ones, `/usr/lib/sysusers.d`, `/usr/lib/tmpfiles.d`, ...) and has one trigger script: `dksysconf run --trigger "$@"`. An apk trigger belongs to the
     package that owns the script and fires when any package installs files into the directory, so no other package has to change. dkbuild does not generate a trigger script for other packages.
  2. **The `dksysconf` package ships the rule files** for the existing cache tasks (group A of `docs/tasks.md`), including the new font and icon caches.
  3. **Packages keep their old trigger scripts.** A task run twice is harmless (every task is safe to run again, DKS-024). A package drops its script only when it is rebuilt for some other reason.
  4. **Rules shipped by individual packages are for new packages only.** Converting the 26 scripts that only create a directory is opportunistic, never a wave; for existing packages `check` and
     the gap-filling `[[path]]` rules (section 4.1) cover owner, mode, capabilities and setuid with no recipe change.
  No package or apk change is made by this project until a prototype works. The program only needs `dksysconf` in the image for the triggers to do anything: where it is missing, nothing runs.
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
   the `kernel-keep` shell script run by a rule. The `dksysconf` package declares the trigger directories itself and ships these rule files (section 7); no other package changes.
2. **Phase 2:** `[[path]]` and `[[member]]` (section 4.1: owner, mode, setuid and capability repair, and group membership; `check` reports a wrong owner or mode), then the built-in `kernel-keep`
   (the shell script retired). Replacing the 26 post-install scripts that only create a directory is later, one package at a time, and needs no change to this tool.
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
6. How the trigger list of the `dksysconf` package stays in step with `rules.d/` (decided 2026-12-02): `dksysconf triggers` prints the union of the `when` patterns of the tasks that are not disabled, sorted, one a line. The recipe lists them literally (apk triggers are static) and a test in the recipe compares its list with that output. Built; the recipe side is the dkbuild session's. Note that `[[path]]` rules with `when = ["/usr/bin"]` or `["/usr/libexec"]` make the package trigger on most transactions; the rules are cheap and change nothing when the path is right.

## 12. `utils`: the GNU or the Zig tools (2026-12-07, experimental)

The user's request: try util-core and util-unix, the shell included, as the system's commands on a test machine. A command of its own, not a task: it reads no rules and takes no lock, so that
the `utils-apply` rule (rules.d/70-utils.toml) can run `utils apply` from a trigger. The layout and the rules are in `src/utils.zig` and dksysconf(1). No package changes (section 7): the
originals are kept aside and put back by `use gnu`. A command is never missing during a switch. Open: a real design would have packages own fixed links; SELinux labels for the new paths.

## 13. `configs`: new versions of changed configuration files (2026-12-08)

apk keeps a changed file and puts the package's version beside it as `FILE.apk-new`. `dksysconf configs` goes through those under `/etc`: keep (the default), override (backup as `FILE.apk-old`;
written into the existing file, so owner, mode and SELinux label stay), diff, edit, skip. No "amend" (merging): the user's decision. `/etc/dksysconf/configs.toml` sets `mode`, `default` and per-file
answers; `DKSYSCONF_CONFIGS` replaces `mode`, and `ask` forces a question for every file. Without a terminal nothing is asked. The account files, sudoers and fstab are replaced only on a person's answer.
Package scripts and updates never prompt; `configs notice` says how many wait. Links and non-regular files are left alone.



## 14. `restarts` and the initramfs (2026-12-08)

`dksysconf restarts` reads /proc for programs and libraries under /usr that were replaced, names the dinit service whose `command` the process is, and says when a newer distribution kernel is installed. It restarts
nothing. The apk trigger ends with `configs notice` and `restarts notice`. The `initramfs` task (`kernel-keep initramfs`) remakes the initramfs of the packaged kernels when a hook, the policy or the splash theme changes.
\n
## 15. `snapshot`: going back after a bad upgrade (design agreed 2026-12-08; the packages backend written 2026-12-23, not installed or run on a real system)

- `dksysconf snapshot create|list|restore ID|delete ID`; an apk `commit_hooks.d` script takes one before each transaction (and `post-commit` prunes).
- btrfs and ZFS first; rsync later. For ext4 and XFS, LVM thin snapshots when that layout is offered (XFS on a plain partition could use reflink copies).
- `/etc/dksysconf/snapshots.toml`: `enabled = "auto"|"yes"|"no"` (auto: btrfs and ZFS), `keep = 5`, `on_failure = "warn"` (default) or `"stop"`.
- Layout (asked of dkinstaller, whole disk with dklilo first): btrfs `@`, `@home`, `@log`, `@cache`, `@snapshots`; ZFS `rpool/ROOT/fenriros`, `rpool/home`, `rpool/var` (canmount=off), `rpool/var/log`, `rpool/var/cache`; `/boot` a plain ext4 partition.
- A snapshot saves the matching kernel and initramfs from `/boot`; restore puts them back and refuses when it cannot match.
- Names never change: restore renames the current root aside ("before restore") and gives a writable copy of the snapshot its name, in the initramfs at the next boot; a "previous system" boot entry asks for it when the system does not start.
- `/home`, logs and the cache are not rolled back; the rest of `/var` is, and the tool says so. The apk database is part of the system.
- To fix first: the ZFS mount service must run before anything that writes to `/var/log`.

### 15.1 The packages backend (2026-12-23, written; the first one, for any file system)

For a root that is not btrfs or ZFS (ext4, XFS without LVM), and as the one that works everywhere. `src/snapshot.zig`; `libexec/apk-commit-hook` is the script apk runs.

- A snapshot is `/var/lib/dksysconf/snapshots/YYYYMMDD-HHMMSS/` (UTC; the next free second if taken) with `installed` (a copy of apk's database), `world`, `etc.tar` and `meta`. No snapshot is taken when the package database equals the newest snapshot's.
- apk gives a commit hook only its stage name (apk(8): `pre-commit`, `post-commit`), not the list of packages that will change; so the snapshot holds the whole package list, a few MB, and no package files.
- `restore [ID]` (the newest by default) compares the saved list with the installed one and prints the plan: `apk add NAME=VERSION` for each package that is missing or at another version, `apk del` for those that were not there. Without `--yes` nothing changes.
  With `--yes` it runs apk, writes the saved `world` back (an exact `NAME=VERSION` add pins the version in the world file otherwise) and unpacks `/etc` without the account files (passwd, shadow, group, gshadow).
- **The limit:** an old version can be installed only if apk can find its file: in the cache (`/etc/apk/cache`) or in a repository. The unstable repository removes superseded versions, so this backend is only as good as the cache or the dated stable snapshot behind the system. If apk cannot install the list, nothing further is changed (the packages step runs first), and the error says so.
- It does not touch `/var`, `/home` or `/boot` except through the packages (a kernel package brings its own `/boot` files). It is not atomic: it is a way back, not a way to make an upgrade all-or-nothing.
- Settings (`/etc/dksysconf/snapshots.toml`): `enabled = "auto"|"yes"|"no"`, `keep = 5`, `on_failure = "warn"|"stop"`. For now `auto` and `yes` both mean this backend; the btrfs and ZFS ones will be chosen by `auto` when they exist.
- Tested: the package list parser, the plan, the settings, and create, list, prune and the printed plan in a scratch root (`zig build test`). On the test machine (2026-12-23, a static musl build, rc7 system, no apk cache): `restore --yes` removed a package added after the snapshot, and reinstalled one removed after it (figlet, from the repository), put the saved `world` back (a pre-existing checksum-pinned `dksh` entry survived) and restored a changed file in `/etc`. **Not tested: the hook inside apk, the cache keeping old versions, a version that is no longer in any repository, and a restore that fails halfway.**
- The package (dksysconf) still has to install the hook and enable apk's cache; no package change was made.

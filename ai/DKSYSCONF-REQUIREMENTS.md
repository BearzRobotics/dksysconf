# dksysconf — Requirements

**Status:** draft 0.1 (2026-12-02). **Source of detail:** `DKSYSCONF-SPEC.md` (it governs interfaces; this lists what must hold). The task survey: `docs/tasks.md`.

## 1. Scope and independence

- **DKS-001 (MUST):** dksysconf builds and runs with only libc: no D-Bus, systemd, network, GLib or other libraries; the musl release build is static.
- **DKS-002 (MUST):** It reads TOML with toml-zig, a build dependency; Zig 0.17.1 or newer as stated in `build.zig.zon`.
- **DKS-003 (MUST NOT):** It does not install, remove or upgrade packages, reinstall the boot loader, restart services, or rewrite configuration people own (appending is allowed where a task is defined to).
- **DKS-004 (MUST):** It does not read apk's database; apk's triggers and install scripts call it.

## 2. Rule files

- **DKS-010 (MUST):** Rules are TOML in `/usr/lib/dksysconf/rules.d/` and `/etc/dksysconf/rules.d/` (inside the root); an `/etc` task with the same name replaces the packaged one, and `disabled = true` turns it off.
- **DKS-011 (MUST):** A rule file or its directory that is not a regular file/directory owned by root and not writable by group or others is refused with a message; other files still load.
- **DKS-012 (MUST):** A task has a unique name `[a-z0-9][a-z0-9._-]*` and exactly one of `run` (argv with an absolute first element) and `builtin`. `run` is never a shell string and is never given to a shell.
- **DKS-013 (MUST):** Unknown keys, an unknown `builtin`, a relative `run[0]`, duplicate names and ordering cycles are errors reported with file and line; only the tasks involved are refused.
- **DKS-014 (MUST):** `when` names directories (patterns allowed); `dirs` is `none`, `append` or `each`, and says how the matching directories reach the program.
- **DKS-016 (MUST):** `watch` lists files; a task is due when one is newer than its last good run. `when` names directories only.
- **DKS-015 (MUST):** `needs` lists paths; a missing path makes the task "skipped (not installed)", never a failure.

## 3. Execution

- **DKS-020 (MUST):** Tasks run in a topological order of `after` and `before`, ties by name; `failure = "fatal"` skips the tasks after it, any other failure does not stop the rest.
- **DKS-021 (MUST):** With `--root DIR` the child runs `chroot(DIR)` and `chdir("/")` before `execve`; `online` tasks are skipped unless the root is `/`. `--no-chroot` exists for tests and is documented as such.
- **DKS-022 (MUST):** The child gets a cleaned environment (PATH, LANG and the rule's `env`), stdin from `/dev/null`, its own process group, and a timeout after which the whole group is killed. Its output goes to the log.
- **DKS-023 (MUST):** One instance per root; a second waits, then says so and exits.
- **DKS-024 (MUST):** Every task is safe to run again; running `run --all` twice changes nothing that matters.
- **DKS-025 (MUST):** A task failure is logged by name with its exit status and where the output is; `run NAME` retries just it.
- **DKS-026 (MUST):** `run --trigger DIR...` runs the tasks whose `when` matches; with `dirs` it passes (`append`) or repeats for (`each`) the matching directories, and a task with `dirs` and no matching directory is skipped; a directory no task names is not an error.

## 4. Commands and state

- **DKS-030 (MUST):** Commands `list`, `show`, `run NAME... | --all | --trigger DIR...`, `check`, `status`, `help`, `version`; options `--root`, `--no-chroot`, `--dry-run`, `--log`.
- **DKS-031 (MUST):** Exit status 0 ok, 1 a task failed, 2 usage or a rule error, 3 `check` found something due or failed.
- **DKS-032 (MUST):** State per task in `/var/lib/dksysconf/<task>.toml` (last run, result, exit status, duration); `check` compares the trigger directories' times with it and changes nothing; `--dry-run` writes nothing.
- **DKS-033 (MUST):** The log is `/var/log/dksysconf.log` in the root (or `--log`), appended, 1 MiB then `.1`.

## 5. The first tasks

- **DKS-040 (MUST):** Phase 1 ships rules for: kernel module index (`depmod` for each installed kernel), GLib schemas, GIO modules, MIME database, desktop file database, image-loader cache,
  hardware database, GHC package database, VLC plugin cache, TeX databases, SELinux policy, `sd-sysusers`, `sd-tmpfiles`, **the font cache** and **the icon theme caches** (13 database and cache tasks plus the two accounts tasks).
- **DKS-041 (MUST):** The font cache task runs `fc-cache` for the font directories that changed (`/usr/share/fonts` and its subdirectories) when a font package is installed, updated or removed; the icon task runs `gtk-update-icon-cache` (gtk3's) once for each changed theme directory under `/usr/share/icons`.
- **DKS-042 (MUST):** The `kernel-keep` task behaves as `packages/k/kernel-keep/files/kernel-keep` in the dkbuild repository does and passes the same tests (`tests/kernel-keep.sh`); the newest two kernels stay, the running kernel is never removed.
- **DKS-043 (MUST NOT):** No task reinstalls the boot loader.
- **DKS-044 (MUST):** No existing package changes for dksysconf: the `dksysconf` package declares every trigger directory the shipped rules name and has the one trigger script `dksysconf run --trigger "$@"`; rule files of other packages are for new packages only (spec section 7).

## 5a. Phase 2: paths and members

- **DKS-060 (MUST):** `[[path]]` and `[[member]]` are tasks (name, state, `after`, `before`, `needs`, `disabled`, `failure`); they have no `run`, `when`, `watch`, `dirs`, `env` or `online`. Unknown keys and a `[[path]]` with none of `owner`, `group`, `mode`, `caps` are errors.
- **DKS-061 (MUST):** A path is opened inside the root without following symbolic links, including absolute links in the target (`RESOLVE_IN_ROOT`); a path that is a symbolic link is refused. Nothing outside the root is ever changed.
- **DKS-062 (MUST):** Owner and group names are looked up in the root's `/etc/passwd` and `/etc/group` when the rule runs; numbers are taken as they are; an unknown name fails that task by name.
- **DKS-063 (MUST):** Owner and group change before the mode; `caps` is applied last with `setcap` inside the root; a missing `setcap` or `usermod` skips the task ("not installed").
- **DKS-064 (MUST):** `check` reports a path whose owner, group or mode differs from its rule, a `caps` path newer than its last good run, and a user who is not in the group; it changes nothing. Running a rule that is already satisfied changes nothing.
- **DKS-065 (MUST NOT):** No task edits `/etc/passwd`, `/etc/group` or `/etc/shadow` itself; group membership is `usermod -a -G`.
- **DKS-066 (MUST):** `dksysconf triggers` prints each `when` pattern of the tasks that are not disabled once, sorted, one a line, so the package's static apk trigger list can be tested against `rules.d/`.

## 6. Quality

- **DKS-050 (MUST):** Unit tests cover the parser and every validation error, ordering, staleness, the permission checks and `dirs`; an end-to-end test runs in a scratch root with stub programs.
- **DKS-051 (MUST):** Manual pages `dksysconf(1)` and `dksysconf.rule(5)` follow `docs/manpage/template.md`; documentation describes what exists and marks what does not.
- **DKS-052 (SHOULD):** After `run --all --root` on a built image, `dksysconf check` exits 0 (the dkbuild ISO boot test checks it).

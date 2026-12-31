# dksysconf

System setup after packages change, for FenrirOS: the work that is not "put these files on the disk" but "now make the system notice them": rebuilding the databases and caches
that programs read, creating the accounts, groups, directories and permissions packages need, keeping the previous kernel, adding boot entries, and repairing all of it when
something went wrong. apk decides when (through its triggers and install scripts); dksysconf does the work, and can do all of it again.

Status (2026-12-31, 0.1.0-rc.9: `kernel-keep-prune-linux-zfs`, the kept-kernels limit for linux-zfs (the kernel for ZFS). 2026-12-25: `seat-choice` (rules.d/66-seat.toml, libexec/seat-select), seatd or elogind at boot by choice, never both. 2026-12-22: `xserver-choice` (rules.d/65-xserver.toml, libexec/xserver-select), XLibre or X.org by choice, never silently; the helper programs in libexec/ are dksh scripts now, tested by `tests/libexec.dksh`. 2026-12-13, 0.1.0-rc.8: `selinux-relabel` (rules.d/55-selinux.toml), restorecon over the system directories after the policy store is rebuilt; rc.7 (2026-12-11): no new task; the docs now name dklilo's `--label-style=versioned` as the choice to offer for boot entry names; rc.6: `pam-selinux` adds `pam_selinux` to a local `/etc/pam.d/greetd` that lacks it; rc.5: `configs` (the .apk-new files), `restarts` (what still runs replaced files), an `initramfs` task; rc.4: `utils` switches `env` too; rc.3: `utils` (GNU or Zig tools, experimental), only tasks that ran are printed (`-v` for all), color unless `NO_COLOR`): **the program exists, with its phase 1 rule files, `[[path]]` and `[[member]]` rules, and manual pages.**

- Written and tested (`zig build test`, Zig 0.17.1, also with `-Dtarget=x86_64-linux-musl`): `list`, `status`, `show`, `run` (names, `--all`, `--trigger`), `check`, `triggers`, `--dry-run`, `--root` with chroot,
  state files, the log and the lock; `[[path]]` (repair owner, mode, capabilities of an existing path) and `[[member]]` (`usermod -a -G`).
- Rule files: `rules.d/`. Manual pages: `docs/manpage/dksysconf.1.md` and `dksysconf.rule.5.md` (no pandoc here, so not rendered yet).
- Not yet: the built-in `kernel-keep` (the shell script in the dkbuild repository, `packages/k/kernel-keep`, stays until then); `run NAME -- ARG...` is refused.
- Untested as root: a real `chroot`, `setcap` and `usermod` run (the tests use `--no-chroot` and stand-ins).
- No existing package changes for dksysconf (spec section 7): the dksysconf package declares the trigger directories itself.

See `docs/tasks.md` for what the tool should handle and why, `docs/manpage/template.md` for the manual page layout.

Modeled on the ideas of Solus's usysconf (rules in TOML, triggers, a repair command); written for apk and for FenrirOS, not ported.

    src/             the program (rule.zig, loader.zig, order.zig, state.zig, runner.zig, engine.zig, main.zig)
    ai/              the specification and requirements (for the tools and people who write the code)
    docs/tasks.md    the tasks, from what the packages do today
    rules.d/         the rule files the package installs to /usr/lib/dksysconf/rules.d/
    docs/manpage/    manual pages (template.md is the layout)

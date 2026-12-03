# dksysconf

System setup after packages change, for FenrirOS: the work that is not "put these files on the disk" but "now make the system notice them": rebuilding the databases and caches
that programs read, creating the accounts, groups, directories and permissions packages need, keeping the previous kernel, adding boot entries, and repairing all of it when
something went wrong. apk decides when (through its triggers and install scripts); dksysconf does the work, and can do all of it again.

Status (2026-12-02): **the program exists, without rule files or manual pages yet.** `list`, `status`, `show`, `run` (names, `--all`, `--trigger`), `check`, `--dry-run`,
`--root` with chroot, state files, the log and the lock are written and tested (`zig build test`, Zig 0.17.1, also with `-Dtarget=x86_64-linux-musl`). Not yet: the phase 1 rule files
(`/usr/lib/dksysconf/rules.d/`), the built-in `kernel-keep` (the shell script in the dkbuild repository, `packages/k/kernel-keep`, stays until then), `[[path]]`/`[[member]]`
rules, and the manual pages. `run NAME -- ARG...` (arguments to a built-in) is refused. See `docs/tasks.md` for what the tool should handle and why, `docs/manpage/template.md` for the manual page layout.

Modeled on the ideas of Solus's usysconf (rules in TOML, triggers, a repair command); written for apk and for FenrirOS, not ported.

    src/             the program (rule.zig, loader.zig, order.zig, state.zig, runner.zig, engine.zig, main.zig)
    ai/              the specification and requirements (for the tools and people who write the code)
    docs/tasks.md    the tasks, from what the packages do today
    docs/manpage/    manual pages (template.md is the layout)

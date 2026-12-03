# dksysconf

System setup after packages change, for FenrirOS: the work that is not "put these files on the disk" but "now make the system notice them": rebuilding the databases and caches
that programs read, creating the accounts, groups, directories and permissions packages need, keeping the previous kernel, adding boot entries, and repairing all of it when
something went wrong. apk decides when (through its triggers and install scripts); dksysconf does the work, and can do all of it again.

Status (2026-12-02): **idea and survey only.** No program yet. The first task it will run exists as a shell script, `kernel-keep`, in the dkbuild repository
(packages/k/kernel-keep). See `docs/tasks.md` for what the tool should handle and why, `docs/manpage/template.md` for the manual page layout.

Modeled on the ideas of Solus's usysconf (rules in TOML, triggers, a repair command); written for apk and for FenrirOS, not ported.

    ai/              the specification and requirements (for the tools and people who write the code)
    docs/tasks.md    the tasks, from what the packages do today
    docs/manpage/    manual pages (template.md is the layout)

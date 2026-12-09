# NAME

dksysconf.rule - the rule files that tell dksysconf(1) which setup tasks exist

# SYNOPSIS

*/usr/lib/dksysconf/rules.d/NAME.toml*

*/etc/dksysconf/rules.d/NAME.toml*

# DESCRIPTION

A rule file is a TOML document (TOML 1.1) with one or more **[[task]]** tables. Each task names a program to run, and says when it is due, what must come before it and what it needs. Packages ship rule files in */usr/lib/dksysconf/rules.d/*; the administrator overrides or disables them in */etc/dksysconf/rules.d/*. Both directories are read inside the root given to **dksysconf --root**.

A file may also hold **[[path]]** tables (repair the owner, mode or capabilities of an existing path) and **[[member]]** tables (put a user in a group). They are tasks too, and are described after the keys of **[[task]]**.

# CONVENTIONS

Key names are literal. All paths are absolute and are read inside the root. A *pattern* is a path whose components may contain **\*** (any run of characters) and **?** (one character); a wildcard never matches **/** and never matches a name starting with a dot unless the pattern's component also starts with a dot.

# FILES

Locations, in this order: */usr/lib/dksysconf/rules.d/\*.toml*, then */etc/dksysconf/rules.d/\*.toml*. Within a directory files are read in name order; names that do not end in *.toml* or start with a dot are ignored.

A task in */etc* with the same **name** as a packaged task replaces it. A task in */etc* that has only **name** and **disabled = true** keeps the packaged definition and turns it off. Disabling a task that is not installed is reported as an error.

A rule file, and the directory it is in, must be owned by root and not writable by group or others, and the file must be a regular file (not a symbolic link). Otherwise the file (or, for the directory, every file in it) is refused with a message, and the other files still load. A file may be at most 256 KiB.

# CONFIGURATION

Format

    [[task]]
    name        = "font-cache"
    description = "Rebuild the font cache for the font directories that changed"
    run         = ["/usr/bin/fc-cache", "-s"]
    when        = ["/usr/share/fonts", "/usr/share/fonts/*"]
    needs       = ["/usr/bin/fc-cache"]
    dirs        = "append"

Keys of a **[[task]]**

| Key | Type | Default | Meaning |
|---|---|---|---|
| **name** | string | required | Unique name: **[a-z0-9][a-z0-9._-]\*** and at most 64 characters. |
| **description** | string | empty | One line for **list** and **show**. |
| **run** | array of strings | | The program and its arguments. The first element must be an absolute path. It is never given to a shell. Exactly one of **run** and **builtin** is required (neither is allowed only with **disabled = true**). |
| **builtin** | string | | A task the program implements itself instead of **run**. The names **kernel-keep** and **boot-entries** are accepted but not implemented yet: running one fails with a message. |
| **when** | array of patterns | none | Trigger directories. The task is due when one of the directories they match is newer than the last good run, and **run --trigger DIR** selects it when DIR matches. |
| **watch** | array of paths | none | Files. The task is also due when one of them is newer than the last good run (a program that was upgraded). |
| **needs** | array of paths | none | Paths that must exist. If one is missing the task is skipped (**skipped (not installed)**), not failed. Checked inside the root. |
| **after**, **before** | array of names | none | Ordering only: this task runs after (before) those. A name that no task has is ignored; these keys never pull a task in. |
| **online** | boolean | false | The task needs a running system. It is skipped when the root is not **/**. |
| **timeout** | integer | 300 | Seconds, 1 to 86400. When it passes, the program's whole process group is killed and the task fails. |
| **failure** | string | **"warn"** | **"warn"**: log the failure and go on. **"fatal"**: the tasks after it in the run order are skipped. |
| **env** | table of strings | empty | Variables added to the cleaned environment (**PATH** and **LANG** are the defaults and may be overridden). Names are letters, digits and underscore, not starting with a digit. |
| **dirs** | string | **"none"** | What to do with the directories that matched **when**: **"none"**: nothing, the program runs once. **"append"**: they are added to the arguments, in one run. **"each"**: the program runs once for each, with the directory as its last argument. Needs **when**. |
| **disabled** | boolean | false | The task never runs (**skipped (disabled)**). |

Which directories **dirs** uses: with **run --trigger**, the directories given on the command line that match **when** and exist; with **run NAME**, **run --all** and **check**, every directory the patterns match now. A directory under */usr/share/icons/* without an *index.theme* is left out. If **dirs** is not **none** and no directory is left, the task is skipped (**nothing to do**).

Order

Tasks run in a topological order of **after** and **before**; tasks with no order between them run by name. A task on a cycle is refused with a message naming it; tasks that only come after a cycle still run.

Validation

Errors are reported as **FILE:LINE: MESSAGE**, where LINE is the line of the task's **[[task]]** header (a TOML syntax error reports its own line). An error refuses only the task it belongs to (or the whole file, for a syntax error). Unknown keys (each kind has its own list), a wrong type, a bad name, a relative **run[0]** or path, an unknown **builtin**, both or neither of **run** and **builtin**, a **timeout** out of range, **dirs** without **when**, a name used twice in one directory (both are refused), and an unknown top-level key are all errors. **dksysconf** reports them and exits with status 2 after running what it could.

Keys of a **[[path]]**

A path rule fills a gap that **sd-tmpfiles** leaves: it repairs a path that exists, and never creates one. It has the keys **name**, **description**, **after**, **before**, **needs**, **disabled** and **failure** as above, and no **run**, **watch**, **dirs**, **env**, **online** or **timeout**.

| Key | Type | Default | Meaning |
|---|---|---|---|
| **path** | string | required | Absolute path inside the root. If it does not exist the task is skipped (**not installed**). A symbolic link is refused. |
| **owner** | string | unchanged | A user name or a number. Names are looked up in the root's */etc/passwd* when the rule runs (so an earlier task may have created the account). A name that does not exist fails the task. |
| **group** | string | unchanged | A group name or number, looked up in the root's */etc/group*. |
| **mode** | string | unchanged | Three or four octal digits, for example **"0750"** or **"4750"** (setuid, setgid and sticky are the fourth digit). A TOML integer is an error. |
| **caps** | string | none | File capabilities as **setcap**(8) takes them, for example **"cap_net_raw+ep"**. Needs */usr/bin/setcap* in the root, or the task is skipped. |

It also takes **when**: trigger directories that make **run --trigger DIR** select the rule. A path rule has no state of its own to compare with the directory, so **when** only selects it; the check always compares the path with the rule. At least one of **owner**, **group**, **mode** and **caps** is required. The path is opened inside the root without following any link (an absolute link in the target leads to the target's own file, never to the host's). The owner and group are changed first, then the mode, then **setcap** runs. A rule that is already satisfied changes nothing. **check** lists a path whose owner, group or mode differs ("mode is 0755, want 4750"); for **caps**, which cannot be read back, a path is due when it never ran, failed last time, or the file is newer than the last good run (an upgrade replaces the file and drops its capabilities).

Keys of a **[[member]]**

Same common keys as a path rule.

| Key | Type | Default | Meaning |
|---|---|---|---|
| **user** | string | required | The user. |
| **group** | string | required | The group the user must be in. |

If the user is not yet in the group (listed in */etc/group*, or the group is the user's primary group), the task runs **usermod -a -G** *GROUP* *USER* inside the root; otherwise it does nothing. Needs *usermod* (*/usr/sbin/usermod* or */usr/bin/usermod*) in the root, or the task is skipped. A user or group that does not exist fails the task. dksysconf does not edit */etc/group* itself.

# EXAMPLES

Repair a setuid helper and give a program a capability:

    [[path]]
    name  = "dbus-launch-helper"
    path  = "/usr/libexec/dbus-daemon-launch-helper"
    owner = "root"
    group = "messagebus"
    mode  = "4750"
    after = ["sysusers"]

    [[path]]
    name = "dumpcap-caps"
    path = "/usr/bin/dumpcap"
    caps = "cap_net_raw,cap_net_admin+eip"

Put a user in a group:

    [[member]]
    name  = "qemu-in-kvm"
    user  = "qemu"
    group = "kvm"

A program run when a directory changes, with a file it needs:

    [[task]]
    name  = "glib-schemas"
    run   = ["/usr/bin/glib-compile-schemas", "/usr/share/glib-2.0/schemas"]
    when  = ["/usr/share/glib-2.0/schemas"]
    needs = ["/usr/bin/glib-compile-schemas", "/usr/share/glib-2.0/schemas"]
    watch = ["/usr/bin/glib-compile-schemas"]

A program that takes one directory at a time:

    [[task]]
    name  = "icon-cache"
    run   = ["/usr/bin/gtk-update-icon-cache", "-f", "-t", "-q"]
    when  = ["/usr/share/icons/*"]
    needs = ["/usr/bin/gtk-update-icon-cache"]
    dirs  = "each"

Turn a packaged task off, in */etc/dksysconf/rules.d/local.toml*:

    [[task]]
    name     = "tex-formats"
    disabled = true

Replace a packaged task's timeout, in the same place (the whole task is replaced, so give it completely):

    [[task]]
    name    = "tex-formats"
    run     = ["/usr/bin/fmtutil-sys", "--all"]
    after   = ["tex-maps"]
    timeout = 3600

# DIAGNOSTICS

**FILE:LINE: task NAME: unknown key 'KEY'**
: A key that is not in the table above. Check the spelling.

**FILE:LINE: task NAME: run[0] 'PATH' is not an absolute path**
: Write the full path of the program.

**FILE:LINE: task NAME: exactly one of 'run' and 'builtin' is required**
: Give one of them (or only **disabled = true** to switch a packaged task off).

**FILE: ... is writable by group or others; refused**
: See FILES.

# SECURITY CONSIDERATIONS

Rules run as root; see **dksysconf**(1). A rule can name any program, including */bin/sh* with a script argument, and dksysconf will run it as written. A path rule changes the owner and mode of files as root: keep **path** to files the rule's package owns. Review rule files as you would a package script.

# COMPATIBILITY

The format is TOML 1.1 as read by toml-zig 0.3.0. It is not stable yet (version 0.1.0-rc.4): keys may be added or renamed before 1.0.

# SEE ALSO

**dksysconf**(1)

Specification: *ai/DKSYSCONF-SPEC.md* section 4. The rules shipped with the program: *rules.d/* in the source tree.

# AUTHOR

Project contributors.

# COPYRIGHT

Copyright 2026 the dksysconf contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# VERSION

This manual describes dksysconf 0.1.0-rc.4.

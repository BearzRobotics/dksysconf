# NAME

dksysconf - set the system up after packages change: rebuild caches and databases, and do it again when something went wrong

# SYNOPSIS

**dksysconf** [**-h** | **--help**] [**--version**]

**dksysconf** [*OPTIONS*] **list** | **status** | **check** | **triggers**

**dksysconf** [*OPTIONS*] **show** *NAME*

**dksysconf** [*OPTIONS*] **run** *NAME*...

**dksysconf** [*OPTIONS*] **run** **--all**

**dksysconf** [*OPTIONS*] **run** **--trigger** *DIR*...

**dksysconf** [*OPTIONS*] **utils** **status** | **apply** | **use gnu**

**dksysconf** [*OPTIONS*] **utils** **use zig** [**--shell**]

**dksysconf** [*OPTIONS*] **configs** [**list** | **notice**]

**dksysconf** **restarts** [**notice**]

# DESCRIPTION

Packages put files on the disk. Some of them also need the system to notice those files: a database rebuilt, a cache made again. **dksysconf** does that work from small rule files that packages ship (**dksysconf.rule**(5)). apk decides *when*: its trigger scripts call **dksysconf run --trigger**. dksysconf decides *what* runs and *in which order*, runs it, records the result, and can run everything again (**run --all**) or say what is out of date (**check**).

It can work on another root (**--root**): an image being built, the installer's target, a rescue mount.

It does not install, remove or upgrade packages, does not reinstall the boot loader, does not restart services, and does not rewrite configuration that people own unless asked to (**configs**). It does not read apk's database. It needs nothing but the C library: no D-Bus, no systemd, no network.

A task is one unit of work: a program to run (never through a shell) with a reason to run it. Every task is safe to run again.

# CONVENTIONS

**Bold** is literal text; *italic* is a value you supply. [item] is optional, item... may be repeated. Paths are absolute. Options may come before or after the command.

# COMMANDS

**list**
: The tasks in the order they would run, each with its state and description. Writes to standard output.

**status**
: The same, sorted by name.

**show** *NAME*
: One task: the rule, the file and line it came from, its state, and the last run (time as seconds since the epoch, result, exit status, duration).

**run** *NAME*...
: Run those tasks and nothing else, in run order. For a task with **when** and **dirs**, the directories are every directory its patterns match now. A name that no task has is a usage error (status 2) and nothing runs.

**run --all**
: Run every task that is not disabled, in order, whether or not it is due.

**run --trigger** *DIR*...
: Run the tasks whose **when** patterns match one of the directories (what apk's trigger scripts call). A task with **dirs** gets only the matching directories that exist (and, under */usr/share/icons/*, that have an *index.theme*); if none is left it is skipped ("nothing to do"). A directory no task names is not an error.

**triggers**
: Print the **when** patterns of every task that is not disabled, sorted, one a line, each once. The dksysconf package declares exactly these as its apk trigger directories (apk triggers are fixed when the package is built), and its build compares its list with this output. Takes no arguments.

**check**
: Say which tasks are due or failed last time, including a path whose owner or mode differs from its rule and a user who is not in a group, one line each on standard output, without running or writing anything. A task that is skipped (its program is not installed, it is disabled, it needs a running system, or it has nothing to do) is not due.

**utils use zig** [**--shell**]
: Use the commands of util-core and util-unix (*/opt/util-core/bin*, */opt/util-unix/bin*) in place of the system's GNU ones; with **--shell**, */bin/sh* too. Only names the system already has are switched. That includes */usr/bin/env*: Zig reads it to find the C library, and with a statically linked one it warns (**encountered StaticElfFile**) and assumes musl, which is right here. No package changes: each switched path becomes a link to */usr/lib/utils/current/NAME* and the original is kept in */usr/lib/utils/gnu*. Experimental.

**configs**
: Decide about the new versions apk leaves beside configuration files you changed (*FILE.apk-new*, under */etc*). For each one: **k**eep yours and remove the new file; **o**verride yours with the new one (yours is saved as *FILE.apk-old*; owner, mode and label stay); **d**iff shows the difference; **e**dit opens both files in the editor (**VISUAL**, **EDITOR**, else **edit**); **s**kip leaves it for later; **q**uit. Enter keeps. A new version identical to yours is removed without asking. */etc/passwd*, *shadow*, *group*, *gshadow*, *sudoers* and *fstab* are never replaced unless a person answers. Without a terminal nothing is asked and the file stays.

**configs list**
: The files that have a new version waiting, one a line.

**configs notice**
: One line saying how many are waiting; nothing when there are none. Changes nothing.

**restarts**
: What still runs files an upgrade replaced: dinit services (by name), other processes, init itself, and whether a newer distribution kernel than the running one is installed. It reports and restarts nothing. It looks only at the running system and needs root to see every process.

**restarts notice**
: One line when something needs a restart; nothing otherwise.

**utils use gnu**
: Put every original back and remove */usr/lib/utils*.

**utils status**
: Which tools are chosen and how many commands are switched.

**utils apply**
: Make the system match the choice again: after an upgrade put real files back, or after util-core or util-unix was removed. The **utils-apply** task runs it when */usr/bin* changes.

**help**, **version**
: Print the usage (standard output) or the version.

# OPTIONS

**--root** *DIR*, **--root=***DIR*
: Work on the system under *DIR* instead of **/**. Rules, state, the log and the programs are all inside it. Programs run after **chroot**(2) into *DIR*, which needs privilege. Default: **/**.

**--no-chroot**
: Run programs on the host, with their paths as written, even with **--root**. Rule, state and log files are still read and written under the root. For tests; do not use it on a real system.

**--dry-run**
: Print what would run (**NAME: would run: ARGV**) and write nothing: no state, no log, no lock.

**-v**, **--verbose**
: With **run**, also print each skipped task and why. Without it only tasks that ran are printed.

**--color=***WHEN*
: Color and emoji in the status lines (ok, skipped, FAILED, due, rule error): **always** (the default, also into a pipe, since apk reads trigger output through one), **never**, or **auto** (only when the stream is a terminal). The log stays plain text.

**--log** *FILE*, **--log=***FILE*
: Append the programs' output to *FILE* (a path on the host) instead of */var/log/dksysconf.log* inside the root.

**-h**, **--help**
: Print the usage to standard output and exit.

**--version**
: Print the version and exit.

**--shell**
: Belongs to **utils use zig**.

**--all**, **--trigger**
: Belong to **run**; see above. They cannot be combined, and **--all** takes no names.

Arguments for a built-in task after **--** are not supported yet and are refused.

# OUTPUT

Standard output
: The result of **list**, **status**, **show**, **check**, **help** and **version**.

Standard error
: Rule errors (**rule error: FILE:LINE: MESSAGE**), usage errors, and for **run** one line per task that ran: **NAME: ok** or **NAME: FAILED (REASON, see LOG)**. A skipped task prints **NAME: skipped (REASON)** only when it was named (**run** *NAME*), with **--verbose**, or when an earlier fatal failure stopped it. REASON for a failure is **exit N**, **killed by signal N**, **timed out after N s** or **could not start: ERRNO**. The programs' own output goes to the log, each task under a header line **== NAME: ARGV ==**.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Everything asked ran or was skipped for a stated reason, and the rules had no errors. |
| 1 | A task failed (the others still ran), or the lock or the log could not be taken. |
| 2 | Usage error, a name that is not a task, or a rule error. Tasks whose rules were fine still ran. |
| 3 | **check** found a task that is due or failed. |

When a task failed and there was also a rule error, the status is 1. **check** returns 2 for a rule error even if something is due.

# FILES

*/usr/lib/dksysconf/rules.d/\*.toml*
: Rules shipped by packages.

*/etc/dksysconf/rules.d/\*.toml*
: The administrator's rules. A task here with the same name as a packaged one replaces it.

*/var/lib/dksysconf/NAME.toml*
: The state of a task: **last_run_ns** (when the last run finished, nanoseconds since the epoch), **result** (**ok** or **failed**), **exit_status**, **duration_ms**. Replaced atomically. A file that cannot be understood counts as "never run". A skipped task writes none.

*/var/lib/dksysconf/lock*
: The lock file.

*/var/lib/dksysconf/utils.choice*
: What **utils use** chose.

*/usr/lib/utils/*
: **current** (a link to **sets/zig** or **sets/gnu**), the two sets, and the kept originals in **gnu**.

*/var/log/dksysconf.log*
: The log of the programs' output. Appended; when it passes 1 MiB it is renamed to *dksysconf.log.1* (one old log is kept) before the next run.

All of these are inside the root. Rule files are read in file-name order; only names ending in *.toml* and not starting with a dot are read.

# ENVIRONMENT

**DKSYSCONF_CONFIGS**
: **ask**, **keep**, **override** or **skip**: replaces **mode** of *configs.toml* for **configs**. **ask** also sets the per-file answers aside, so every file is asked about. **sudo** drops the environment: write **sudo DKSYSCONF_CONFIGS=ask dksysconf configs**.

*/etc/dksysconf/configs.toml*, all keys optional:

    mode = "ask"           # ask, keep, override or skip
    default = "keep"       # what Enter chooses: keep, override or skip
    [files]
    "/etc/ssh/sshd_config" = "keep"

dksysconf reads one environment variable, **NO_COLOR**: when it is set and not empty, color and emoji are off (**--color=always** still wins). A program it starts gets a cleaned environment: **PATH** (*/usr/sbin:/usr/bin:/sbin:/bin*), **LANG** (**C**) and the variables the rule's **env** table sets (which may override those two). Its standard input is */dev/null* and it runs in its own process group.

# EXAMPLES

Make everything consistent after unpacking an image:

    dksysconf run --all --root /mnt/target

What apk's trigger script for a font package runs, with the directories apk gives it:

    dksysconf run --trigger /usr/share/fonts/TTF

Which tasks are out of date (the status is 3 if there are any):

    dksysconf check

Try one task again after fixing its cause, and see what it would run first:

    dksysconf --dry-run run glib-schemas
    dksysconf run glib-schemas

If the Zig tools stop the system from working, one command switches all of them back, from a recovery shell too:

    /usr/lib/utils/gnu/ln -sfn sets/gnu /usr/lib/utils/current

**utils apply** leaves that alone; **utils use zig** switches to the Zig tools again.

# DIAGNOSTICS

**rule error: FILE: is not owned by the right user; its rules are ignored**
: A rule file or its directory is not owned by root. Fix the owner. Status 2.

**rule error: FILE: is writable by group or others; refused**
: Remove group and other write permission (**chmod go-w**). Status 2.

**NAME: skipped (not installed)**
: A path in the task's **needs** is missing, usually the program. Not an error.

**NAME: FAILED (exit N, see LOG)**
: The program failed. Read the log, fix the cause, and **run NAME** to retry it. The task is due again until it succeeds.

**dksysconf: another instance is running on this root; waiting**
: Printed once; dksysconf retries for up to 120 seconds and then gives up with status 1.

**NAME: FAILED (built-in task 'X' is not implemented yet)**
: The rule names a built-in task; none is implemented yet.

# SECURITY CONSIDERATIONS

Rules run as root, so whoever can write a rule file can run anything. A rule file and its directory must be owned by root and not writable by group or others; a file that is not a regular file (a symbolic link, for example) is refused. Refused files are reported and the others still load. There is no option to relax this.

A rule's **run** is an argument vector. dksysconf never gives it to a shell, and the first element must be an absolute path. (A rule may name */bin/sh* as its program; that is the rule author's choice.) Rule files are limited to 256 KiB.

With **--root**, programs run after **chroot**. That needs privilege, and a program inside the root is as trusted as the root's contents.

# RESOURCE USAGE

dksysconf is a short-lived process. Memory use has not been measured; it is a few megabytes at most by estimate (rule files and state are small and kept until exit). It starts one program at a time and waits for it without polling (a **pidfd** and **poll**(2)). The only polling is the wait for the lock, four times a second. The log is bounded by rotation at 1 MiB (plus what a single run appends).

# CONCURRENCY AND ATOMICITY

One instance at a time per root, by **flock**(2) on */var/lib/dksysconf/lock*. A second **run** waits up to 120 seconds, says so once, then exits with status 1. **list**, **show**, **check**, **status** and **--dry-run** do not take the lock. State files are written to a temporary name and renamed, so a reader never sees a half-written file. A crash during a task leaves that task's old state, so it is run again.

A task is **due** when it never ran, failed last time, or a directory its **when** patterns match, or a file in **watch**, has a modification time later than the end of the last good run. A task's own output written into a watched directory therefore does not make it due again.

# SIGNALS

dksysconf installs no signal handlers. Interrupting it ends it with the default action. The program it is running is in its own process group and is not signalled by that; on a timeout dksysconf kills the whole group with SIGKILL.

# COMPATIBILITY

Linux only (it uses **statx**(2), **pidfd_open**(2), **flock**(2) and **chroot**(2) directly). It builds as a static program with musl, and with Zig 0.17.1 or newer. The command line and the rule format are not yet stable: the version is 0.1.0-rc.4.

# LIMITATIONS

- Built-in tasks (**kernel-keep**, **boot-entries**) are accepted in rules but not implemented; **run NAME -- ARG...** is refused. The kernel packages still call the **kernel-keep** script themselves.
- A task marked **online** is skipped when the root is not **/**; dksysconf does not check that */proc* is mounted.
- Only directories can be named in **when**; **watch** is for files.
- Tasks run one at a time, in order.
- A change made in the same few milliseconds as the end of a run is not noticed (file times come from a coarse clock).
- Running under **--root** with a real **chroot** has not been tested as root yet; the tests use **--no-chroot**.
- **[[path]]** rules repair existing paths and never create one; **[[member]]** rules use **usermod** and never edit */etc/group*. A live **setcap** or **usermod** run, like **chroot**, has not been tested as root.

# CAVEATS

**run --all** runs every enabled task, including slow ones (the TeX formats take minutes). A task that fails is logged and the others still run, unless it is marked **fatal**; apk's upgrade is never stopped by dksysconf, because the trigger scripts ignore its status.

# SEE ALSO

**dksysconf.rule**(5), **chroot**(2), **flock**(2), **apk**(8)

Specification: *ai/DKSYSCONF-SPEC.md* and *ai/DKSYSCONF-REQUIREMENTS.md* in the source tree. The task survey: *docs/tasks.md*.

# AUTHOR

Project contributors.

# COPYRIGHT

Copyright 2026 the dksysconf contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# LICENSE

GNU General Public License, version 2 or (at your option) any later version. The text is in the file *LICENSE* in the source tree.

# AVAILABILITY

Source code: the dksysconf git repository (there is no public address yet).

# VERSION

This manual describes dksysconf 0.1.0-rc.6 (the `version` in *build.zig.zon*).

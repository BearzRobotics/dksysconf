# What dksysconf should handle

Drawn from the dkbuild repository on 2026-12-02: 54 packages have install scripts (42 `post-install`, 23 `pre-install`, 10 `trigger`, 10 `post-upgrade`, 4 `post-deinstall`,
2 `pre-upgrade`), 89 recipes ship `sysusers.d` files and 109 `tmpfiles.d` files. Counts are from grepping the scripts; they say where the work is, not how much each costs.

A task is a program to run, a reason to run it (a directory that changed, an event, or "always"), what must run first, and whether it is safe to run again. Every task must be
safe to run again, work on another root (`--root`, for image builds and the installer's target) and skip what needs a running system.

## A. Databases and caches that programs read (rerun when the files they are built from change)

| Task | Runs | Today | Comes from |
|---|---|---|---|
| Kernel module index | `depmod -a <release>` for each installed kernel | trigger of `linux` and `linux-lts` (when a package adds modules) | `/usr/lib/modules/*/extra` |
| GLib settings schemas | `glib-compile-schemas` | trigger of `glib` | `/usr/share/glib-2.0/schemas` |
| GIO modules | `gio-querymodules` | trigger of `glib` | `/usr/lib/gio/modules` |
| MIME database | `update-mime-database` | trigger of `shared-mime-info` | `/usr/share/mime/packages` |
| Desktop file database | `update-desktop-database` | trigger of `desktop-file-utils` | `/usr/share/applications` |
| Image loader cache | `gdk-pixbuf-query-loaders --update-cache` | trigger of `webp-pixbuf-loader` | `/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders` |
| Hardware database | `udevadm hwdb --update` | trigger of `eudev` | `/usr/lib/udev/hwdb.d`, `/etc/udev/hwdb.d` |
| GHC package database | `ghc-pkg recache` | trigger of `xmonad` | `/usr/lib/ghc-*/lib/package.conf.d` |
| VLC plugin cache | `vlc-cache-gen` | trigger of `vlc` | `/usr/lib/vlc/plugins` |
| TeX databases and formats | `mktexlsr`, `updmap-sys`, `fmtutil-sys`, `texlinks` | post-install of `texlive-basic` and one more | the TeX trees |
| SELinux policy | `semodule` | post-install of `selinux-policy-targeted` | the policy modules |
| **SELinux relabel** | `restorecon -R -i -x` over `/usr /etc /opt /srv /var/lib /var/log /var/cache /var/spool /var/mail` | **new** (the user, 2026-12-13): nothing ran it; the policy package relabelled a hand-kept list of paths | `/usr/share/selinux/targeted` (the policy store changed); also due when `file_contexts` is newer than the last good run |
| **Font cache** | `fc-cache -s` for the directories that changed | **new** (the user, 2026-12-02): nothing runs it today; `fontconfig` has no trigger | `/usr/share/fonts`, `/usr/share/fonts/*`: a font package installed, updated or removed |
| **Icon theme caches** | `gtk-update-icon-cache -f -t -q <theme>` once for each theme directory that changed | **new** (the user, 2026-12-02): nothing runs it today | `/usr/share/icons/*`: an icon theme package installed, updated or removed |

The tool is gtk3's: the gtk4 package deletes its own `gtk4-update-icon-cache` (recipe, "provided by gtk3") and adwaita-icon-theme patches out its own cache update, so nothing else makes these caches.

The two new ones (font and icon caches) are due whenever *any* package puts files in those directories: apk calls the trigger of the package that declares it (the `dksysconf` package declares them all, see below) with the
directories that changed, so a font or icon package needs no script of its own and `fontconfig` and `gtk4` need no change. The icon task runs once for each changed theme directory (a rule key, `dirs = "each"`, spec section 4). To check
when it is first tested: that GTK 4 reads the cache `gtk-update-icon-cache` (gtk3's tool) writes, and that `fc-cache` is quick enough to run after every font package.

## B. Accounts and groups

- System users and groups from `sysusers.d` (85 files in 89 recipes): today `sd-tools`' trigger runs `sd-sysusers` when `/usr/lib/sysusers.d` changes. A task would call the same
  program (reuse, not reimplementation) and report what it created.
- Adding users to groups (`usermod`: `libvirt`, `nginx`, `qemu`): a rule, not a script.
- The groups the installer gives the first user (`wheel`, `video`, `render`) are the installer's, not this tool's.

## C. Directories, files and permissions (the largest group: `mkdir` 59, `chown` 68, `chmod` 74 in the scripts)

26 post-install scripts only create a state directory and set its owner and mode, which is what `tmpfiles.d` describes (109 recipes already ship `tmpfiles.d` files and `sd-tools`'
trigger runs `sd-tmpfiles`). Moving the rest to declarative rules makes the scripts disappear and the work repairable: `dksysconf check` can say which directory has the wrong
owner. Also here: file capabilities (`setcap`: `collabora-online`, `wireshark`), setuid helpers (`dbus-daemon-launch-helper` in `dbus`), and `coolwsd-systemplate-setup`.

## D. Boot

| Task | Today |
|---|---|
| Keep the previous kernel; limit; `.old` link; old image names | `kernel-keep` (shell), called from the `linux` and `linux-lts` scripts |
| Add boot entries for kernels the menu lacks | `dklilo config --add-missing` (asked of dklilo; called by `kernel-keep`) |
| Names of those boot entries (`FenrirOS 7.0.1` or `linux`) | `dklilo config --label-style=plain\|versioned` (dklilo 0.0.7-rc.4; `plain` is its default). dksysconf's part is to ask the user and pass the choice; not done yet |
| systemd-boot entries | `gen-systemd-boot`, called by the kernel scripts when it exists |
| GRUB configuration, other systems (os-prober) | not done: the installer writes it once |
| The initramfs of installed systems | not done: `docs/initramfs.md` (design); a task when it exists |
| The boot loader itself | **never from an upgrade** (docs/os/boot-loader.md): only on purpose, by hand |

## E. First boot and repair

- First boot: machine id, SSH host keys, the keymap and time zone the installer chose (done by services and the installer today; list what is not).
- `dksysconf run --all` after a failed transaction, from a rescue system (`--root /mnt`), or after restoring a backup.
- `dksysconf check`: what is out of date or wrong (a cache older than its sources, a directory with the wrong owner, a missing group) without changing anything.

## What it should not do

Install or remove packages, write configuration people own (it may append, as dklilo's `--add-missing` does, but never rewrite), reinstall the boot loader, or restart services
(it may print that a restart is needed).

## Packages: none change (decided 2026-12-02, with the dkbuild session)

A recipe's hash in dkbuild covers `scripts/`, so editing any package's trigger or install script rebuilds it and everything above it (glib alone sits under most of the tree). So:

- the `dksysconf` package declares every trigger directory (group A above, `/usr/lib/sysusers.d`, `/usr/lib/tmpfiles.d`) and has the one trigger script, `dksysconf run --trigger "$@"`; it ships the rule files;
- the 10 packages that have their own trigger script keep it (running a task twice is harmless) and drop it only when they are rebuilt for another reason;
- `fontconfig` and `gtk4` are not touched: the font and icon caches are triggered by the `dksysconf` package's declarations;
- rules shipped by a package are for new packages; the 26 directory-only post-install scripts are converted opportunistically, never as a wave; for existing packages `dksysconf check` and the `[[path]]` rules (owner, mode, capabilities, setuid) cover the gap with no recipe change;
- `sd-tools` keeps its programs.

No package or apk change is made until a prototype works.

## Open questions

1. Which tasks are rules in a TOML file and which are built into the program (kernel retention needs real logic; most of A is "run this program when that directory changes").
2. How the rules reach apk's triggers: **decided**: the `dksysconf` package declares all the directories (see above). Open: keeping that list in step with `rules.d/` (spec section 11, item 6).
3. Whether the installer calls `dksysconf run --all --root /target` once instead of every package running its trigger in the chroot.
4. Ordering and failures: a failed task must not stop the others or the upgrade; it is logged by name and `dksysconf run <name>` retries it.

## PAM files in /etc that hide the package's (2026-12-10)

`rules.d/45-pam.toml` runs `libexec/pam-selinux`: a local `/etc/pam.d/greetd` made before greetd's PAM file gained `pam_selinux` gets the two lines added (the old file is kept). The package has to install the script to `/usr/libexec/dksysconf/` and declare `/usr/lib/pam.d` as a trigger directory.

## SELinux labels on installed files (2026-12-13)

apk sets no SELinux labels, and a new policy can change the label of a file that no package change touches: `selinux-policy-targeted` r11 stopped labelling `/usr/bin/startx` as `initrc_exec_t`, and a session started from it kept running in `initrc_t` until the file was relabelled by hand. `rules.d/55-selinux.toml` (task `selinux-relabel`) runs `restorecon -R -i -x` over `/usr`, `/etc`, `/opt`, `/srv`, `/var/lib`, `/var/log`, `/var/cache`, `/var/spool` and `/var/mail` after the task `selinux-policy` has rebuilt the policy store.

- *Only a wrong type is changed.* There is no `-F`, so the user part of a label and a type the administrator customised with `semanage fcontext` or `chcon` are left alone.
- *Left out:* `/home`, `/tmp`, `/run`, `/boot` (vfat has no labels) and `/mnt`: user data, volatile, or not this tool's to label. `-x` keeps it on one filesystem (not `/proc`, not a mounted data disk).
- *Due when:* `/usr/share/selinux/targeted` changed (the trigger directory: the `dksysconf` package must declare it, as it does), or `/etc/selinux/targeted/contexts/files/file_contexts` is newer than the last good run.
- *Skipped, not failed,* when `restorecon` is missing or SELinux is not enforcing or permissive (`/sys/fs/selinux/enforce` absent), and in an image build (`online = true`: it needs a running system).
- *Time:* a first run over a large `/usr` takes minutes; the timeout is 1800 s. Run it by hand with `dksysconf run selinux-relabel`; `dksysconf status` shows the last result.

## Which X server (2026-12-22)

The system runs XLibre (the default) or X.org. `rules.d/65-xserver.toml` has the task `xserver-choice`, which runs `libexec/xserver-select apply`: it makes the installed server the one named in `/etc/dksysconf/xserver` (one word, `xlibre` or `xorg`; no file means XLibre). `xserver-select status` shows both, and `xserver-select use xorg` writes the choice and applies it.

- *Never silent.* The task has no `when` and no `watch`, so no package trigger runs it. Only `dksysconf run xserver-choice`, `run --all` and `xserver-select` do, and with no choice file and XLibre installed they change nothing.
- *One apk transaction.* The two servers and their libinput drivers provide the virtual names `xserver` and `xserver-input-libinput` and conflict, so the desktop packages (which name the virtual ones) stay. The swap is `apk add NEW... !OLD...`: a conflict takes the place of the world entry of that name, so the old server is removed in the same transaction and does not come back by itself.
- *XLibre's video drivers* (`xlibre-xf86-video-*`) only work with XLibre. They go with it, their names are kept in `/var/lib/dksysconf/xserver-drivers`, and they are installed again when XLibre is chosen again. X.org needs none: modesetting is built in.
- *Skipped,* not failed, when the program or `/usr/bin/apk` is missing, and in an image build (`online = true`).
- *Not done:* it does not restart the display manager; it says so. Nothing asks the user yet; that is the install-time question of the login-manager design, still open.

## Which seat service (2026-12-25)

The graphical session gets its seat (the display and input devices) from seatd or elogind, and only one may run: both take the devices and fight over them. A laptop ran both, because greetd's service said `depends-on: seatd` while the image enabled elogind; greetd (r6) now starts after either and starts neither, so the one started at boot is the one used. `rules.d/66-seat.toml` has the task `seat-choice`, which runs `libexec/seat-select apply`: it makes the boot links in `/etc/dinit.d/boot.d` and greetd's PAM file follow `/etc/dksysconf/seat` (one word, `seatd` or `elogind`; no file means change nothing). `seat-select status` shows the choice, which of the two start at boot (and says so when both do) and whether pam_elogind is in `/etc/pam.d/greetd`; `seat-select use elogind` writes the choice and applies it.

- *elogind* also registers the login session (XDG_RUNTIME_DIR; the desktop's Shut Down and Restart need no password) through pam_elogind, which apply adds to `/etc/pam.d/greetd` (made from the package's file when there is none). *seatd* only gives the seat; apply takes the pam_elogind line out again.
- *Never silent.* No `when`, no `watch`: only `dksysconf run seat-choice`, `run --all` and `seat-select` run it, and with no choice file they change nothing.
- *At the next boot.* It changes what starts at boot, made the way `dkbuild image` makes it (`../NAME` for a copy in `/etc/dinit.d`, else `/usr/lib/dinit.d/NAME`), and never stops the running service: that would end the graphical session.
- *Fails* (1) when the chosen service is not installed, or elogind is chosen without pam_elogind.so while greetd is installed. *Skipped* in an image build (`online = true`); an image enables its seat itself (`seat` in the image file).
- Tested by `tests/libexec.dksh` against a scratch /etc and /usr/lib (`SEAT_SELECT_CHOICE`, `SEAT_SELECT_ETC`, `SEAT_SELECT_LIB`).

## The helper programs are dksh scripts (2026-12-22)

`libexec/pam-selinux`, `libexec/xserver-select` and `libexec/seat-select` are dksh scripts (`#!/usr/bin/dksh`; dksh 0.16.0-alpha.6 or newer, which the base image has), not POSIX sh. `pam-selinux` was ported from the shell script of rc.8 and gives the same result on every case it was tested with (the new file, its mode, the backup, the exit status and the message). `tests/libexec.dksh` runs both against scratch files and a stub apk (`tests/fixtures/apk-stub`): `dksh tests/libexec.dksh`.

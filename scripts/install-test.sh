#!/bin/sh
# install-test.sh — Layer B of the nextbsd#370 gate. Runs in the packaging VM
# AFTER build.sh produced out/repo, BEFORE the workflow's publish step. Really
# installs NextBSD-server into a scratch root from the just-built flat repo —
# a host-side `pkg -r` extraction, no boot, exactly how the ISO builders
# (nextbsd/build.sh, gershwin-on-nextbsd/build.sh) consume the repo — and asserts
# the install is COMPLETE.
#
# Why not the old metadata dry-run (verify.sh's `pkg install -n`): a two-owners-
# of-one-path collision manifests at EXTRACTION, not in catalog metadata. The
# syslog.3.gz bug was a *successful* `pkg install` that just dropped
# NextBSD-userland (and with it /sbin/launchd). Only a real extraction plus a
# per-dependency presence check catches "installed fine, minus the OS."
# Then, in a second scratch root, it checks what the optional display
# packages pull in (NextBSD-mesa without X, NextBSD-xlibre with it) and
# installs NextBSD-gnustep; in a third, that the transitional
# NextBSD-everything installs NextBSD-server (and NextBSD-desktop, when it was
# built); and in a fourth, that `pkg upgrade` from the published repo to this
# one keeps every package (nextbsd/nextbsd#680).
set -eux

ARCH="${ARCH:-amd64}"
# pkg's ABI uses 'aarch64' for 64-bit ARM; artifacts/tags use 'arm64'.
case "$ARCH" in arm64) ABIARCH=aarch64 ;; *) ABIARCH="$ARCH" ;; esac

REPO="$PWD/out/repo"
ls "$REPO"/packagesite* >/dev/null 2>&1 || { echo "FATAL: no catalog in $REPO (build.sh did not run?)" >&2; exit 1; }

# NextBSD's pkg-static, which build.sh unpacked into tool/ from the
# nextbsd-contrib artifact: the packages carry the NextBSD ABI, which only
# NextBSD's pkg knows, and this is the pkg that installs them on NextBSD. As
# in build.sh it gets an explicit empty config (-C) and repo directory (-R).
NBPKGBIN="$PWD/tool/root/usr/sbin/pkg-static"
[ -x "$NBPKGBIN" ] || { echo "FATAL: no $NBPKGBIN (build.sh did not run?)" >&2; exit 1; }

ROOT=$(mktemp -d)
REPOS=$(mktemp -d)
# The repository is named NextBSD, as on a NextBSD system: NextBSD's pkg lets
# packages from any other repository install only under /usr/local and /var,
# and takes pkg itself only from NextBSD.
cat > "$REPOS/NextBSD.conf" <<CONF
NextBSD: { url: "file://$REPO", enabled: yes, signature_type: none }
CONF

# Pin the target ABI in the ENVIRONMENT (ABI/OSVERSION), not with `-o ABI=`:
# with `-r <root>` pkg derives its ABI from the (empty) root, and only the
# environment wins the repo arch-check. Same values as build.sh stamps:
# NextBSD:27:<arch>, OSVERSION 2700000. Cross-arch is fine: arm64 packages
# (NextBSD:27:aarch64) are only untarred here, never executed.
NBOSVERSION=2700000
export ASSUME_ALWAYS_YES=yes
export ABI="NextBSD:$((NBOSVERSION / 100000)):${ABIARCH}"
export OSVERSION="${NBOSVERSION}"
PKG="$NBPKGBIN -C $PWD/tool/pkg.conf -R $REPOS -r $ROOT"

echo "=== install NextBSD-server into a scratch root (${ARCH}, real extraction) ==="
$PKG update -f
$PKG install -y NextBSD-server

echo "=== assert the install is COMPLETE (no package silently dropped) ==="
# 1. A working init must be present — the human-obvious proxy for "userland landed".
[ -x "$ROOT/sbin/launchd" ]  || { echo "FAIL: install produced no /sbin/launchd — NextBSD-userland was dropped" >&2; exit 1; }
[ -x "$ROOT/bin/launchctl" ] || { echo "FAIL: install produced no /bin/launchctl" >&2; exit 1; }

# 2. The general form: every NextBSD-server dependency must actually be
#    registered. The failure mode was a green install that excluded a package;
#    exit code alone would not catch it, `pkg info -e` per dep does.
deps="NextBSD-freebsd-compat NextBSD-overlays NextBSD-bootloader NextBSD-kernel NextBSD-userland NextBSD-contrib NextBSD-kernel-extensions pkg"
if ls "$REPO"/NextBSD-kernel-extensions-graphics-*.pkg >/dev/null 2>&1; then
  deps="$deps NextBSD-kernel-extensions-graphics"
fi
if [ "$ARCH" = amd64 ]; then
  deps="$deps NextBSD-kernel-extensions-nvidia NextBSD-kernel-extensions-audio"
fi
for p in $deps; do
  $PKG info -e "$p" || { echo "FAIL: $p not installed by NextBSD-server (SAT solver dropped it — file conflict?)" >&2; exit 1; }
done
# SystemVersion.plist belongs to NextBSD-server (nextbsd/nextbsd#536, #680).
SYSVER=/System/Library/CoreServices/SystemVersion.plist
_owner=$($PKG which -q "$SYSVER" || true)
[ "${_owner%-[0-9]*}" = NextBSD-server ] || { echo "FAIL: $SYSVER is owned by '${_owner}', not NextBSD-server" >&2; exit 1; }
# Its FreeBSDRelease is the installed world's freebsd-version -u without the
# patch level (nextbsd/nextbsd#793).
_fbsdrel=$(awk '/<key>FreeBSDRelease<\/key>/ { getline; gsub(/.*<string>|<\/string>.*/, ""); print; exit }' "$ROOT$SYSVER")
_world=$(sed -n 's/^USERLAND_VERSION="\(.*\)"$/\1/p' "$ROOT/bin/freebsd-version" | head -1)
[ -n "$_fbsdrel" ] && [ "$_fbsdrel" = "${_world%-p[0-9]*}" ] || { echo "FAIL: $SYSVER FreeBSDRelease '${_fbsdrel}' doesn't match the world's freebsd-version -u '${_world}'" >&2; exit 1; }

# 3. NextBSD-contrib's sudo must arrive setuid root: the bit is set at build time
#    and survives tar + pkg create, but a chown in any step would clear it and
#    ship a sudo that cannot escalate. Check it here, at the real extraction.
[ -u "$ROOT/usr/bin/sudo" ] || { echo "FAIL: /usr/bin/sudo is not setuid after install ($(ls -l "$ROOT/usr/bin/sudo" 2>&1))" >&2; exit 1; }

# 4. A root without /etc/ssl must not get one from the base package.
[ ! -e "$ROOT/etc/ssl" ] || { echo "FAIL: installing NextBSD-server made /etc/ssl" >&2; exit 1; }

# 5. NextBSD-overlays (nextbsd/nextbsd-overlays#43) owns the system's files,
#    seeds the editable ones without owning them, and leaves out the
#    computer's own data.
for f in /boot/loader.conf.d/nextbsd.conf /private/etc/fonts/fonts.conf /private/etc/pkg.conf; do
  _owner=$($PKG which -q "$f" || true)
  [ "${_owner%-[0-9]*}" = NextBSD-overlays ] || { echo "FAIL: $f is owned by '${_owner}', not NextBSD-overlays" >&2; exit 1; }
done
for f in /private/etc/sudoers /private/etc/ssh/sshd_config /private/etc/sysctl.conf /private/etc/pam.d/loginwindow; do
  [ -s "$ROOT$f" ] || { echo "FAIL: NextBSD-overlays did not add $f" >&2; exit 1; }
  ! $PKG which -q "$f" || { echo "FAIL: a package owns $f, so an update would replace it" >&2; exit 1; }
done
[ "$(stat -f %Lp "$ROOT/private/etc/sudoers")" = 440 ] || { echo "FAIL: /etc/sudoers is not mode 0440" >&2; exit 1; }
for f in /private/etc/master.passwd /private/etc/group /private/etc/hosts /private/etc/fstab /private/etc/pkg/NextBSD.conf; do
  [ ! -e "$ROOT$f" ] || { echo "FAIL: a package installed $f, the computer's own data" >&2; exit 1; }
done
# The channels (nextbsd/nextbsd#799): one repository config per channel,
# owned by NextBSD-overlays so updates replace them, each pointing at its own
# channel's release. NextBSD.conf, the link to one of them, is the
# computer's own (checked just above).
for c in continuous beta release; do
  f=/private/etc/pkg/channels/$c.conf
  _owner=$($PKG which -q "$f" || true)
  [ "${_owner%-[0-9]*}" = NextBSD-overlays ] || { echo "FAIL: $f is owned by '${_owner}', not NextBSD-overlays" >&2; exit 1; }
  grep -qF "releases/download/$c-\${MACHINE}\"" "$ROOT$f" || { echo "FAIL: $f does not point at $c-\${MACHINE}" >&2; exit 1; }
done

# No boot splash on a Server (nextbsd/nextbsd#1136): the loader boots
# text unless a loader.conf.d file sets boot_splash="YES", and only
# NextBSD-bootloader-splash, which the desktop packages require, does.
! $PKG info -e NextBSD-bootloader-splash || { echo "FAIL: NextBSD-server installed NextBSD-bootloader-splash (a Server boots text)" >&2; exit 1; }
if grep -ls '^[[:space:]]*boot_splash[[:space:]]*=' "$ROOT"/boot/loader.conf "$ROOT"/boot/loader.conf.d/*.conf 2>/dev/null; then
  echo "FAIL: a NextBSD-server file sets boot_splash (above); a Server boots text" >&2; exit 1
fi

echo "OK (${ARCH}): NextBSD-server installs cleanly; launchd + all deps present; sudo is setuid; no boot splash"
rm -rf "$ROOT"

# 4. The optional display packages pull in only what they need (pkg#34,
#    nextbsd-mesa#10), checked in a second scratch root:
#    - `pkg install NextBSD-mesa` (OpenGL, EGL and GBM without X) must not
#      bring NextBSD-xlibs, NextBSD-mesa-x11 or NextBSD-xlibre, by `deps` or
#      by shlibs_required;
#    - `pkg install NextBSD-xlibre` on top must bring NextBSD-mesa-x11 (the
#      server's GLX and glamor link its libGL.so.1) and NextBSD-xlibs.
ROOT=$(mktemp -d)
PKG="$NBPKGBIN -C $PWD/tool/pkg.conf -R $REPOS -r $ROOT"
echo "=== pkg install NextBSD-mesa into a fresh scratch root (${ARCH}) ==="
$PKG update -f
$PKG install -y NextBSD-mesa
echo "installed: $($PKG query '%n' | sort | tr '\n' ' ')"
for p in NextBSD-mesa NextBSD-displayserver-support; do
  $PKG info -e "$p" || { echo "FAIL: pkg install NextBSD-mesa did not install $p" >&2; exit 1; }
done
for p in NextBSD-xlibs NextBSD-mesa-x11 NextBSD-xlibre; do
  if $PKG info -e "$p"; then echo "FAIL: pkg install NextBSD-mesa installed $p" >&2; exit 1; fi
done
[ -e "$ROOT/usr/X11/lib/libgbm.so.1" ] && [ -e "$ROOT/usr/X11/lib/libEGL.so.1" ] \
  || { echo "FAIL: NextBSD-mesa installed no libgbm.so.1/libEGL.so.1" >&2; exit 1; }
[ ! -e "$ROOT/usr/X11/lib/libX11.so.6" ] && [ ! -e "$ROOT/usr/X11/lib/libGL.so.1" ] \
  || { echo "FAIL: libX11.so.6 or libGL.so.1 present after pkg install NextBSD-mesa" >&2; exit 1; }
echo "OK (${ARCH}): pkg install NextBSD-mesa installs neither NextBSD-xlibs, NextBSD-mesa-x11 nor NextBSD-xlibre"

echo "=== pkg install NextBSD-xlibre into the same root (${ARCH}) ==="
$PKG install -y NextBSD-xlibre
echo "installed: $($PKG query '%n' | sort | tr '\n' ' ')"
for p in NextBSD-xlibre NextBSD-mesa NextBSD-mesa-x11 NextBSD-xlibs; do
  $PKG info -e "$p" || { echo "FAIL: pkg install NextBSD-xlibre did not install $p" >&2; exit 1; }
done
[ -e "$ROOT/usr/X11/lib/libGL.so.1" ] || { echo "FAIL: no libGL.so.1 after pkg install NextBSD-xlibre" >&2; exit 1; }
echo "OK (${ARCH}): pkg install NextBSD-xlibre installs NextBSD-mesa, NextBSD-mesa-x11 and NextBSD-xlibs"

# 5. NextBSD-gnustep (nextbsd/nextbsd#674) on top: the GNUstep core in
#    /System/Library, with the libraries it links.
echo "=== pkg install NextBSD-gnustep into the same root (${ARCH}) ==="
$PKG install -y NextBSD-gnustep
for p in NextBSD-gnustep NextBSD-userland NextBSD-gnustep-support NextBSD-printing-support NextBSD-mesa-x11; do
  $PKG info -e "$p" || { echo "FAIL: pkg install NextBSD-gnustep did not install $p" >&2; exit 1; }
done
for f in /System/Library/Libraries/libgnustep-base.so /System/Library/Libraries/libgnustep-gui.so \
         /System/Library/Preferences/GNUstep.conf /System/Library/Tools/gdomap; do
  [ -e "$ROOT$f" ] || { echo "FAIL: no $f after pkg install NextBSD-gnustep" >&2; exit 1; }
done
echo "OK (${ARCH}): pkg install NextBSD-gnustep installs the GNUstep core and what it links"

# 5b. No WebKit packages (E77, nextbsd/nextbsd#975): Software.app installs
#     WebKit with Browser from webkit-on-gnustep.
echo "=== no NextBSD-webkit* in the repository (${ARCH}) ==="
w=$($PKG rquery -a '%n' | grep -i '^NextBSD-webkit' || true)
[ -z "$w" ] || { echo "FAIL: the repository has WebKit packages: $w" >&2; exit 1; }
echo "OK (${ARCH}): no WebKit packages"

# 6. The transitional NextBSD-everything (nextbsd/nextbsd#680) is empty and
#    installs NextBSD-server; NextBSD-desktop, when nextbsd-desktop has
#    published, installs NextBSD-server, NextBSD-gnustep and the desktop.
ROOT=$(mktemp -d)
PKG="$NBPKGBIN -C $PWD/tool/pkg.conf -R $REPOS -r $ROOT"
echo "=== pkg install NextBSD-everything (transitional) into a fresh scratch root (${ARCH}) ==="
$PKG update -f
$PKG install -y NextBSD-everything
[ -z "$($PKG query '%Fp' NextBSD-everything)" ] || { echo "FAIL: NextBSD-everything owns files" >&2; exit 1; }
for p in NextBSD-server $deps; do
  $PKG info -e "$p" || { echo "FAIL: pkg install NextBSD-everything did not install $p" >&2; exit 1; }
done
echo "OK (${ARCH}): the transitional NextBSD-everything installs NextBSD-server and the whole core OS"
if ls "$REPO"/NextBSD-desktop-[0-9]*.pkg >/dev/null 2>&1; then
  echo "=== pkg install NextBSD-desktop into the same root (${ARCH}) ==="
  $PKG install -y NextBSD-desktop
  for p in NextBSD-desktop NextBSD-desktop-apps NextBSD-gnustep NextBSD-toolchain NextBSD-server $deps; do
    $PKG info -e "$p" || { echo "FAIL: pkg install NextBSD-desktop did not install $p (or removed it)" >&2; exit 1; }
  done
  echo "OK (${ARCH}): pkg install NextBSD-desktop installs NextBSD-server, NextBSD-gnustep, NextBSD-toolchain and the desktop apps"
  # NextBSD-desktop-apps' post-install: the
  # graphical login enabled in launchd's overrides; its config files.
  OVR="$ROOT/var/db/launchd.db/com.apple.launchd/overrides.plist"
  for f in /private/etc/pam.d/loginwindow /System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist \
           /System/Library/LaunchDaemons/org.nextbsd.WindowServer.plist \
           /var/db/launchd.db/com.apple.launchd/overrides.plist; do
    [ -e "$ROOT$f" ] || { echo "FAIL: no $f after pkg install NextBSD-desktop" >&2; exit 1; }
  done
  for l in org.nextbsd.WindowServer org.nextbsd.loginwindow; do
    tr -d ' \t\n' < "$OVR" | grep -q "<key>$l</key><dict><key>Disabled</key><false/></dict>" \
      || { echo "FAIL: $l is not enabled in $OVR" >&2; cat "$OVR" >&2; exit 1; }
  done
  tr -d ' \t\n' < "$OVR" | grep -q "<key>org.nextbsd.getty.screen</key><dict><key>Disabled</key><true/></dict>" \
    || { echo "FAIL: org.nextbsd.getty.screen (the screen's text login) is not disabled in $OVR" >&2; cat "$OVR" >&2; exit 1; }
  if $PKG query '%Fp' NextBSD-desktop-apps | grep -q '^/etc/'; then
    echo "FAIL: NextBSD-desktop-apps owns files in /etc (they are nextbsd-overlays'):" >&2
    $PKG query '%Fp' NextBSD-desktop-apps | grep '^/etc/' >&2; exit 1
  fi
  echo "OK (${ARCH}): NextBSD-desktop-apps enabled WindowServer and loginwindow at boot, and disabled the screen's text login"
  # The desktop turns the boot splash on (nextbsd/nextbsd#1136), with one
  # file, the only one that sets boot_splash (loader.conf.d is read in
  # unsorted readdir order).
  SPLASHCONF=/boot/loader.conf.d/bootsplash-enable.conf
  _owner=$($PKG which -q "$SPLASHCONF" || true)
  [ "${_owner%-[0-9]*}" = NextBSD-bootloader-splash ] || { echo "FAIL: $SPLASHCONF is owned by '${_owner}', not NextBSD-bootloader-splash" >&2; exit 1; }
  grep -qx 'boot_splash="YES"' "$ROOT$SPLASHCONF" || { echo "FAIL: $SPLASHCONF does not set boot_splash=\"YES\"" >&2; exit 1; }
  _setters=$(grep -ls '^[[:space:]]*boot_splash[[:space:]]*=' "$ROOT"/boot/loader.conf "$ROOT"/boot/loader.conf.d/*.conf 2>/dev/null | wc -l | tr -d ' ')
  [ "$_setters" = 1 ] || { echo "FAIL: $_setters loader.conf files set boot_splash; only $SPLASHCONF may" >&2; exit 1; }
  echo "OK (${ARCH}): NextBSD-desktop turns the boot splash on ($SPLASHCONF, the only boot_splash setter)"
  # Its pre-deinstall takes the overrides out again (vital, hence -f);
  # /etc/pam.d/loginwindow stays, it is the admin's.
  $PKG delete -fy NextBSD-desktop NextBSD-desktop-apps
  for l in org.nextbsd.WindowServer org.nextbsd.loginwindow org.nextbsd.getty.screen; do
    if grep -q "<key>$l</key>" "$OVR"; then echo "FAIL: $l still in $OVR after pkg delete" >&2; cat "$OVR" >&2; exit 1; fi
  done
  [ ! -e "$ROOT/System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist" ] \
    || { echo "FAIL: the loginwindow LaunchDaemon is still there after pkg delete" >&2; exit 1; }
  [ -e "$ROOT/private/etc/pam.d/loginwindow" ] || { echo "FAIL: pkg delete removed /etc/pam.d/loginwindow" >&2; exit 1; }
  echo "OK (${ARCH}): pkg delete NextBSD-desktop-apps disables the graphical login and leaves /etc alone"
else
  echo "=== no NextBSD-desktop in this repo (nextbsd-desktop has not published); not tested ==="
fi

# 7. Upgrade from the published repo (nextbsd/nextbsd#680): install
#    NextBSD-everything from ${CHANNEL}-${ARCH} as it is now, then
#    `pkg upgrade` from this run's repo. Every package installed before must
#    still be installed after, NextBSD-server must be installed, and
#    SystemVersion.plist must be there, owned by NextBSD-server, with this
#    run's build. Skipped when the published repo can't be fetched.
#    CHANNEL (continuous or beta) names the published repo: a Beta run
#    upgrades from Beta, or from Continuous while Beta has none yet.
PUBREPOS=$(mktemp -d)
ROOT=$(mktemp -d)
OPKG="$NBPKGBIN -C $PWD/tool/pkg.conf -R $PUBREPOS -r $ROOT"
PKG="$NBPKGBIN -C $PWD/tool/pkg.conf -R $REPOS -r $ROOT"
_newver=$(cd "$REPO" && ls NextBSD-server-*.pkg | sed 's/^NextBSD-server-//; s/\.pkg$//')
_pubver=
for _ch in ${CHANNEL:-continuous} continuous; do
  PUBURL="https://github.com/nextbsd/nextbsd-pkg/releases/download/${_ch}-${ARCH}"
  cat > "$PUBREPOS/NextBSD.conf" <<CONF
NextBSD: { url: "${PUBURL}", enabled: yes, signature_type: none }
CONF
  if $OPKG update -f; then
    _pubver=$($OPKG rquery -U '%v' NextBSD-everything 2>/dev/null || true)
  fi
  [ -z "$_pubver" ] || break
done
echo "=== upgrade test: NextBSD-everything from ${PUBURL}, then pkg upgrade from this repo (${ARCH}) ==="
if [ -z "$_pubver" ]; then
  echo "=== upgrade test skipped: could not read NextBSD-everything from ${PUBURL} ==="
elif [ "$($NBPKGBIN version -t "$_newver" "$_pubver")" != ">" ]; then
  # A hand run whose NBBUILD is below the published run number: there is
  # nothing to upgrade to.
  echo "=== upgrade test skipped: this repo's ${_newver} is not newer than the published ${_pubver} ==="
elif $OPKG install -y NextBSD-everything; then
  before=$($OPKG query '%n' | sort)
  echo "before: $(echo "$before" | tr '\n' ' ')"
  # Trusted certificates (nextbsd/nextbsd-overlays#43): an /etc/ssl from an
  # older image, and one certificate the admin blocked.
  mkdir -p "$ROOT/etc/ssl/certs" "$ROOT/usr/local/share/certs/untrusted"
  echo stale > "$ROOT/etc/ssl/cert.pem"
  _blocked=$(ls "$ROOT"/usr/share/certs/trusted/*.pem | head -1)
  cp "$_blocked" "$ROOT/usr/local/share/certs/untrusted/"
  # Configuration files (nextbsd/nextbsd-overlays#43), as an older image left
  # them: none owned by a package, some edited, one missing.
  _e="$ROOT/private/etc"
  mkdir -p "$_e/ssh" "$_e/pam.d" "$_e/pkg" "$_e/fonts" "$ROOT/boot/loader.conf.d"
  for f in ssh/sshd_config sudoers zshrc pam.d/sshd master.passwd group hosts fstab sysctl.conf; do
    echo "# mine: $f" > "$_e/$f"
  done
  # NextBSD.conf exactly as images before the channels shipped it, which the
  # upgrade must turn into the link to channels/continuous.conf
  # (nextbsd/nextbsd#799), and the NextBSD.channel file it then removes.
  cat > "$_e/pkg/NextBSD.conf" <<'OLDCONF'
# The NextBSD package repository.
NextBSD: {
  url: "https://github.com/nextbsd/nextbsd-pkg/releases/download/continuous-${MACHINE}",
  enabled: yes,
  signature_type: none,
  priority: 100
}
OLDCONF
  echo continuous > "$_e/pkg/NextBSD.channel"
  rm -f "$_e/login.conf"
  echo "# old" > "$ROOT/boot/loader.conf.d/nextbsd.conf"
  echo "# old" > "$_e/fonts/fonts.conf"
  $PKG update -f
  $PKG upgrade -y
  after=$($PKG query '%n' | sort)
  echo "after:  $(echo "$after" | tr '\n' ' ')"
  for p in $before NextBSD-server; do
    echo "$after" | grep -qx "$p" || { echo "FAIL: $p is not installed after pkg upgrade" >&2; exit 1; }
  done
  _owner=$($PKG which -q "$SYSVER" || true)
  [ "${_owner%-[0-9]*}" = NextBSD-server ] || { echo "FAIL: after pkg upgrade $SYSVER is owned by '${_owner}', not NextBSD-server" >&2; exit 1; }
  _new=$($PKG query '%v' NextBSD-server)
  grep -q "<string>${_new##*.}</string>" "$ROOT$SYSVER" || { echo "FAIL: after pkg upgrade $SYSVER does not carry build ${_new##*.}" >&2; exit 1; }
  for f in ssh/sshd_config sudoers zshrc pam.d/sshd master.passwd group hosts fstab sysctl.conf; do
    [ "$(cat "$_e/$f")" = "# mine: $f" ] || { echo "FAIL: pkg upgrade changed /etc/$f" >&2; exit 1; }
  done
  [ -L "$_e/pkg/NextBSD.conf" ] && [ "$(readlink "$_e/pkg/NextBSD.conf")" = channels/continuous.conf ] \
    || { echo "FAIL: pkg upgrade did not make the shipped /etc/pkg/NextBSD.conf the link to channels/continuous.conf" >&2; exit 1; }
  [ ! -e "$_e/pkg/NextBSD.channel" ] || { echo "FAIL: pkg upgrade left /etc/pkg/NextBSD.channel" >&2; exit 1; }
  echo "OK (${ARCH}): pkg upgrade made the shipped NextBSD.conf the link to channels/continuous.conf"
  [ -s "$_e/login.conf" ] || { echo "FAIL: pkg upgrade did not add the missing /etc/login.conf" >&2; exit 1; }
  grep -q '^autoboot_delay=' "$ROOT/boot/loader.conf.d/nextbsd.conf" || { echo "FAIL: pkg upgrade did not replace nextbsd.conf" >&2; exit 1; }
  grep -q '<fontconfig>' "$_e/fonts/fonts.conf" || { echo "FAIL: pkg upgrade did not replace fonts.conf" >&2; exit 1; }
  echo "OK (${ARCH}): pkg upgrade replaced the system's configuration files, kept the person's and added a missing one"
  _bundle=$(grep -c 'BEGIN CERTIFICATE' "$ROOT/etc/ssl/cert.pem" || true)
  [ "$_bundle" -gt 50 ] || { echo "FAIL: pkg upgrade did not make /etc/ssl/cert.pem again (${_bundle} certificates)" >&2; exit 1; }
  # A line of the blocked certificate's own body, which no other has.
  _line=$(sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' "$_blocked" | sed -n 5p)
  [ -n "$_line" ] || { echo "FAIL: can't read $_blocked" >&2; exit 1; }
  if grep -qxF -- "$_line" "$ROOT/etc/ssl/cert.pem"; then echo "FAIL: pkg upgrade trusts ${_blocked##*/} again, which the admin blocked" >&2; exit 1; fi
  echo "OK (${ARCH}): pkg upgrade made /etc/ssl again (${_bundle} certificates) and kept a blocked one out"
  echo "OK (${ARCH}): pkg upgrade from the published repo keeps every package, installs NextBSD-server ${_new} and keeps SystemVersion.plist"
else
  echo "=== upgrade test skipped: could not install NextBSD-everything from ${PUBURL} ==="
fi

#!/bin/sh
# build.sh — runs INSIDE the FreeBSD VM (vmactions). Repackages the component
# `continuous` artifacts for ${ARCH} into one pkg(8) package each (named after
# the source repo), plus the NextBSD-server, NextBSD-everything (transitional) and
# NextBSD-desktop metas, into a FLAT repo (out/repo/).
#
# Arch-aware: both arches get every package. The kext SETS differ (arm64
# ships the drm core + virtio-gpu trio; amd64 adds Intel/AMD/Radeon/
# Bochs/VBox, plus NVIDIA as its own package), so kernel-extensions-graphics is built from whatever kext tarballs the
# workflow fetched for this arch — and skipped entirely if there are none. The
# packaging itself is cross-arch on the x86 VM — pkg create just tars
# already-built ELF with the ${ABI} label; it doesn't compile.
#
# Coherent-snapshot versioning (all share one version this run); UNSIGNED for now.
set -eux

ARCH="${ARCH:-amd64}"
# pkg's ABI uses 'aarch64' for 64-bit ARM, while the artifact files are named 'arm64'.
case "$ARCH" in arm64) ABIARCH=aarch64 ;; *) ABIARCH="$ARCH" ;; esac
# NextBSD's ABI (nextbsd-kernel#376): NextBSD's pkg computes the ABI
# NextBSD:<major>:<arch> and OSVERSION <major>*100000 + <minor>*1000 from the
# running kern.osrelease (27.1.0 -> NextBSD:27, 2701000), rather than
# __FreeBSD_version. Every package and the catalogue carry the ABI, and pkg
# create records NBOSVERSION as the package's FreeBSD_version annotation
# (pkg's name for the osversion). Both come from the environment of each pkg
# create below, not from the VM.
#
# NBOSVERSION is the MAJOR's (2700000) for every 27.x release, on purpose:
# pkg refuses a package whose osversion is above the running system's ("Newer
# FreeBSD version for package ..."), and an update runs from the old system.
# Stamping 2701000 would stop a 27.0 computer (Beta) from upgrading to 27.1
# (Continuous). Checked below against the kernel's major.
NBOSVERSION=2700000
ABI="NextBSD:$((NBOSVERSION / 100000)):${ABIARCH}"
# Package version (nextbsd/nextbsd#536): <release>.<build> for every NextBSD-*
# package, e.g. 27.0.0.42.
#   <release> is the kernel's KERNEL-VERSION (kern.osrelease, so it matches
#     `uname -r`), the asset nextbsd-kernel publishes on `continuous`; the
#     workflow downloads it into art/.
#   <build> is NBBUILD, counted per version by the workflow's build-number
#     job (git tags build/<release>.<build> in this repository): the first
#     27.1.0 build is 27.1.0.1. Both channels share one count per version, so
#     a build number names one build (nextbsd/nextbsd#997).
# pkg compares versions component by component, numerically (libpkg
# pkg_version.c, pkg_version_cmp), so 27.0.0.<build> sorts above the
# 0.0.0.<timestamp> versions published before it and systems upgrade normally.
# The build time, which the old version carried, is the org.nextbsd.build_date
# annotation on every package and NBSDBuildDate in SystemVersion.plist.
[ -s art/KERNEL-VERSION ] || { echo "ERROR: no art/KERNEL-VERSION (nextbsd-kernel's continuous asset)" >&2; exit 1; }
NBRELEASE=$(tr -d '[:space:]' < art/KERNEL-VERSION)
echo "$NBRELEASE" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' \
  || { echo "ERROR: KERNEL-VERSION '$NBRELEASE' is not <major>.<minor>.<patch>" >&2; exit 1; }
[ "${NBRELEASE%%.*}" = "$((NBOSVERSION / 100000))" ] \
  || { echo "ERROR: kernel ${NBRELEASE} is not NextBSD $((NBOSVERSION / 100000)); a new major needs NBOSVERSION and the pkg ABI planned first" >&2; exit 1; }
# NBVERSION, when set (the workflow's build-number job), is the version the
# build number was counted for; the kernel must not have moved since.
[ -z "${NBVERSION:-}" ] || [ "$NBVERSION" = "$NBRELEASE" ] \
  || { echo "ERROR: the build number was counted for ${NBVERSION}, but KERNEL-VERSION is now ${NBRELEASE}; run the build again" >&2; exit 1; }
NBBUILD="${NBBUILD:-}"
echo "$NBBUILD" | grep -Eqx '[1-9][0-9]*' \
  || { echo "ERROR: NBBUILD '$NBBUILD' must be the build number (a whole number from 1)" >&2; exit 1; }
VER="${NBRELEASE}.${NBBUILD}"
NBBUILDDATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "NextBSD ${NBRELEASE} (${NBBUILD}): package version ${VER}, built ${NBBUILDDATE}"

rm -rf stage out tool
mkdir -p out/repo

# --- NextBSD's own pkg builds the repo (pkg#19) ---
# `pkg create`, `pkg query` and `pkg repo` below, and install-test.sh, run
# NextBSD's pkg-static (from nextbsd-contrib, the same build the `pkg` package
# ships), not the VM's own pkg: only NextBSD's pkg knows the NextBSD ABI
# (nextbsd-contrib src/pkg, patch 0005). The VM is amd64 whatever ${ARCH} is,
# so the workflow always fetches the amd64 artifact as art/tool/; pkg-static
# is fully static and built against the releng/15.2 base, so it runs on this
# 15.2 VM. NextBSD's pkg reads /private/etc/pkg.conf and /private/etc/pkg/,
# which the VM doesn't have, so it gets an explicit empty config (-C) and repo
# directory (-R) instead and never falls back to a default path.
mkdir -p tool/root tool/repos
tar -C tool/root -xzf art/tool/nextbsd-contrib-pkg-amd64.tar.gz ./usr/sbin/pkg-static
: > tool/pkg.conf
NBPKG="$PWD/tool/root/usr/sbin/pkg-static -C $PWD/tool/pkg.conf -R $PWD/tool/repos"
$NBPKG --version
# The pkg-static must parse the NextBSD ABI; one from before nextbsd-contrib's
# patch 0005 stops here with "Unknown OS 'NextBSD' in ABI string".
_tabi=$(env ABI="${ABI}" OSVERSION="${NBOSVERSION}" $NBPKG config ABI) || _tabi=
[ "$_tabi" = "$ABI" ] || { echo "ERROR: nextbsd-contrib's pkg-static does not know the ABI ${ABI} (got '${_tabi}'); it needs nextbsd-contrib's patch 0005 (nextbsd-kernel#376)" >&2; exit 1; }

# Every NextBSD-* package carries these two manifest entries:
#   vital: true -- pkg refuses to delete it (pkg delete without -f, autoremove,
#     and removal to resolve a conflict with another repo's package); upgrades
#     still replace it. To retire a package, publish one last version without
#     vital (README "Vital packages").
#   annotation org.nextbsd.origin: NextBSD -- NextBSD's pkg (nextbsd-contrib)
#     lets a local package file without it install only under /usr/local and
#     /var, and only a stamped pkg may replace pkg.
# and the annotation org.nextbsd.build_date: when this run built it (UTC, ISO
# 8601), which the version no longer carries (nextbsd/nextbsd#536).
NBMARK="vital: true
annotations: { \"org.nextbsd.origin\": \"NextBSD\", \"org.nextbsd.build_date\": \"${NBBUILDDATE}\" }"

# mkpkg <name> <stagedir> <comment> <deps-ucl-or-empty> [<dir>...]
#   Every file and symlink in <stagedir> goes in the plist. Directories are
#   not listed (most come from the base mtree), so a package that must create
#   an EMPTY directory names it after the deps, and it is recorded as @dir.
#   pkg create records each ELF library's SONAME as shlibs_provided (pkg's
#   SHLIB_PROVIDE_PATHS_* are unset, so no path is filtered out) and each
#   NEEDED entry as shlibs_required. It skips ELF files whose arch differs
#   from its own ABI, so it runs with the TARGET ABI pinned (the VM is amd64):
#   without that, every arm64 package would declare no shlibs at all. pkg
#   wants OSVERSION whenever ABI is pinned. The manifest names no abi, so pkg
#   create stamps it from ABI (abi NextBSD:27:<arch>, arch nextbsd:27:...) and
#   adds the FreeBSD_version annotation from OSVERSION (2700000).
#   Two optional settings, which the caller clears again afterwards:
#     _mconfig   paths (no spaces) recorded as @config: pkg keeps a local
#                change across upgrades (it merges, or leaves the new copy
#                as <file>.pkgnew) instead of overwriting it.
#     _mscripts  a metadata directory holding pkg-<when>.lua scripts; the
#                +MANIFEST is written there and pkg create -m reads both.
mkpkg() {
  _name=$1; _root=$2; _comment=$3; _deps=$4
  shift 4
  _mf=/tmp/+MANIFEST
  [ -n "${_mscripts:-}" ] && _mf="${_mscripts}/+MANIFEST"
  cat > "$_mf" <<UCL
name: ${_name}
origin: nextbsd/${_name}
version: "${_mver:-$VER}"
comment: "${_comment}"
desc: "${_comment} — NextBSD ${ARCH} ${VER} snapshot."
maintainer: "dev@nextbsd.org"
www: "https://nextbsd.org"
prefix: "/"
${NBMARK}
UCL
  [ -n "${_deps}" ] && printf '%s\n' "${_deps}" >> "$_mf"
  ( cd "${_root}" && find . \( -type f -o -type l \) | sed 's#^\.##' ) | sort > /tmp/plist
  for _cf in ${_mconfig:-}; do
    grep -qxF "${_cf}" /tmp/plist || { echo "ERROR: ${_name}: config file ${_cf} is not in its artifact" >&2; exit 1; }
    awk -v c="${_cf}" '$0 == c { print "@config " $0; next } { print }' /tmp/plist > /tmp/plist.config
    mv /tmp/plist.config /tmp/plist
    echo "    @config ${_cf}"
  done
  for _dir in "$@"; do
    [ -d "${_root}${_dir}" ] || { echo "ERROR: ${_name}: directory ${_dir} is not in its artifact" >&2; exit 1; }
    echo "@dir ${_dir}" >> /tmp/plist
  done
  echo "=== ${_name}: $(wc -l < /tmp/plist) files ==="
  if [ -n "${_mscripts:-}" ]; then
    env ABI="${ABI}" OSVERSION="${NBOSVERSION}" \
      $NBPKG create -m "${_mscripts}" -p /tmp/plist -r "${_root}" -o out/repo
  else
    env ABI="${ABI}" OSVERSION="${NBOSVERSION}" \
      $NBPKG create -M "$_mf" -p /tmp/plist -r "${_root}" -o out/repo
  fi
}

dep()  { printf 'deps: { %s: { origin: "nextbsd/%s", version: "%s" } }\n' "$1" "$1" "$VER"; }
dep2() { printf 'deps: { %s: { origin: "nextbsd/%s", version: "%s" }, %s: { origin: "nextbsd/%s", version: "%s" } }\n' "$1" "$1" "$VER" "$2" "$2" "$VER"; }
# deps <name>... : one deps block for any number of same-snapshot NextBSD-* packages.
deps() {
  _sep=
  printf 'deps: {'
  for _d in "$@"; do printf '%s %s: { origin: "nextbsd/%s", version: "%s" }' "$_sep" "$_d" "$_d" "$VER"; _sep=,; done
  printf ' }\n'
}
# repkg [-a <artifact>] [-v <version>] <name> <stage> <comment> [<dep>...] [-- <dir>...]
#   Repackages one component repo's `continuous` artifact as is:
#   art/nextbsd-<repo>-${ARCH}.tar.gz (NextBSD-<repo> lowercased; -a names
#   another art/<artifact>-${ARCH}.tar.gz) is unpacked into stage/<stage> and
#   packaged as <name>, depending on the same-snapshot NextBSD-* packages
#   listed. The package takes the snapshot version unless -v gives its own.
#   Directories after `--` are recorded as @dir (see mkpkg). Adding a repo is
#   one call here plus one download in the workflow.
repkg() {
  _rartbase=; _mver=
  while :; do
    case "$1" in
      -a) _rartbase=$2; shift 2 ;;
      -v) _mver=$2; shift 2 ;;
      *) break ;;
    esac
  done
  _rname=$1; _rstage=stage/$2; _rcomment=$3; shift 3
  _rdeps=
  while [ $# -gt 0 ] && [ "$1" != -- ]; do _rdeps="$_rdeps $1"; shift; done
  [ "${1:-}" = -- ] && shift
  _rart="art/${_rartbase:-$(echo "$_rname" | tr '[:upper:]' '[:lower:]')}-${ARCH}.tar.gz"
  mkdir -p "$_rstage"
  tar -C "$_rstage" -xzf "$_rart"
  # shellcheck disable=SC2086 # word-splitting the dep list is intended
  mkpkg "$_rname" "$_rstage" "$_rcomment" "$([ -n "$_rdeps" ] && deps $_rdeps)" "$@"
  _mver=
}

# --- 1. NextBSD-freebsd-compat (the compat base: libc/libs, PAM, commands) ---
mkdir -p stage/compat
tar -C stage/compat -xzf "art/nextbsd-base-${ARCH}.tar.gz"
# The FreeBSD release the base is built from, for SystemVersion.plist's
# FreeBSDRelease (nextbsd/nextbsd#793): the compat world's own
# freebsd-version, which its build stamps from FREEBSD_BRANCH (releng/15.2 ->
# 15.2-RELEASE-pN), without the patch level. Taking it from the world itself
# means the key and `freebsd-version -u` can't disagree, and a base move
# (releng/15.2) changes both in the same build, never by hand.
NBFREEBSDRELEASE=$(sed -n 's/^USERLAND_VERSION="\(.*\)"$/\1/p' stage/compat/bin/freebsd-version 2>/dev/null | head -1)
NBFREEBSDRELEASE=${NBFREEBSDRELEASE%-p[0-9]*}
case "$NBFREEBSDRELEASE" in
  [0-9]*.[0-9]*-RELEASE|[0-9]*.[0-9]*-STABLE|[0-9]*.[0-9]*-BETA[0-9]*|[0-9]*.[0-9]*-RC[0-9]*|[0-9]*.[0-9]*-PRERELEASE|[0-9]*.[0-9]*-CURRENT) ;;
  *) echo "ERROR: can't read the FreeBSD release from the base's bin/freebsd-version (got '${NBFREEBSDRELEASE}')" >&2; exit 1 ;;
esac
echo "=== FreeBSD base release: ${NBFREEBSDRELEASE} ==="
# The world and the kernel must be built for the same NextBSD version: the
# world's __FreeBSD_version (nextbsd-freebsd-compat's NEXTBSD_VERSION) is
# the kernel's version as major*100000 + minor*1000 + patch*10, as the
# kernel's own is (nextbsd-kernel ci/prepare-src.sh).
_wver=$(sed -n 's/^#define[[:space:]]*__FreeBSD_version[[:space:]]*\([0-9]*\).*/\1/p' stage/compat/usr/include/osreldate.h | head -1)
_kver=$(echo "$NBRELEASE" | awk -F. '{ printf "%d%02d%02d0", $1, $2, $3 }')
[ "$_wver" = "$_kver" ] \
  || { echo "ERROR: the world is __FreeBSD_version '${_wver}', but kernel ${NBRELEASE} is ${_kver}: build nextbsd-freebsd-compat for ${NBRELEASE} (NEXTBSD_VERSION)" >&2; exit 1; }
echo "=== world and kernel: NextBSD ${NBRELEASE} (__FreeBSD_version ${_kver}) ==="
# base<->userland collisions are stripped UPSTREAM in nextbsd-freebsd-compat
# (scripts/strip-collisions.sh — self-policing: it fails the base build on any
# base<->userland overlap not in its allowlist), so the base tarball arrives
# already clean. No dedup needed here anymore (the old `rm -f Block.h
# Block_private.h` became a no-op once the base build owns collision policy).

# --- 1a. NextBSD-bootloader: the base artifact's /boot (nextbsd-pkg#44, E19 B1) ---
# The loader ships in the base tarball, which stays unchanged (nextbsd's
# artifacts mode and nextbsd-ci's assemble-image.sh unpack it whole). Here its
# /boot moves out of NextBSD-freebsd-compat into its own package, which the
# splash assets and NextBSD-bootloader-gershwin build on. Today that is all of
# /boot, on both arches: loader, loader.efi and their links (loader_lua,
# zfsloader, loader_lua.efi), loader_4th/loader_simp (and their .efi),
# loader.kboot, userboot*.so, lua/, defaults/loader.conf, images/, fonts/,
# the Forth files, loader.rc, menu.rc, the loader.help.* pages, and on amd64
# the boot blocks (boot0, boot0sio, boot1, boot2, boot, mbr, pmbr, gptboot,
# gptzfsboot, gptboot.efi, boot1.efi, cdboot, isoboot, pxeboot). The base
# artifact has no /boot/kernel and no /boot/loader.conf.d files:
# NextBSD-kernel owns /boot/kernel/kernel, the kexts live in
# /System/Library/Extensions, and loader.conf.d/nextbsd.conf comes from
# nextbsd-overlays. check-ownership.sh still fails the run if any of them
# ever overlap.
#
# Upgrades: the files move from NextBSD-freebsd-compat to NextBSD-bootloader in
# one `pkg upgrade` of NextBSD-everything, which pulls the new package in at
# the same snapshot version. pkg's scheduler orders the old package's upgrade
# before the new package's install when the old one ships a file the new one
# does (libpkg pkg_jobs_schedule.c, "old conflicts new"), as for the kext moves
# of pkg#23 and pkg#24.
mkdir -p stage/bootloader
[ -d stage/compat/boot ] || { echo "ERROR: the base artifact has no /boot (no loader to package)" >&2; exit 1; }
mv stage/compat/boot stage/bootloader/boot
echo "=== NextBSD-bootloader: /boot from the base artifact ==="
( cd stage/bootloader && find . \( -type f -o -type l \) | sort )
# The firmware starts the copy of loader.efi on the EFI partition
# (EFI/BOOT/BOOTX64.EFI), not /boot/loader.efi, so a new loader only counts
# once it is copied there (E93, nextbsd/nextbsd#1060). An upgrade into a boot
# environment (pkg upgrade or Software Update on ZFS) copies it at
# bootenv-update commit. This post-install script covers an upgrade in place,
# where pkg's root is the running system (UFS installs, NEXTBSD_PKG_IN_PLACE):
# it asks the running system's bootenv-update to copy the new loader to the
# EFI partition of each disk / lives on. Never under pkg -r: that root is a
# boot environment being made (commit copies its loader) or an image being
# assembled, whose loader must not reach this computer's disks. A
# bootenv-update older than its loader subcommand (the first upgrade that
# brings it) prints its usage and changes nothing.
BOOTMETA=$(mktemp -d /tmp/bootloader-meta.XXXXXX)
cat > "$BOOTMETA/pkg-post-install.lua" <<'LUA'
-- Copy the new loader to the EFI partitions (nextbsd/nextbsd#1060, E93).
local helper = "/usr/libexec/nextbsd/bootenv-update"
if pkg_rootdir == "/" and pkg.stat(helper) ~= nil then
  if pkg.exec({ helper, "loader" }) == nil then
    pkg.print_msg("NextBSD-bootloader: the EFI partition still has the old loader. To copy the new one: " .. helper .. " loader")
  end
end
LUA
_mscripts=$BOOTMETA
mkpkg NextBSD-bootloader stage/bootloader "NextBSD boot loader" ""
_mscripts=

# --- 1a. NextBSD-bootloader-splash: the graphical boot is opt-in (nextbsd/nextbsd#1136, E93) ---
# The boot splash belongs to the desktop, not to base: the loader
# (nextbsd-freebsd-compat patch 0029) boots text unless loader.conf sets
# boot_splash="YES", as boot.efi reads com.apple.Boot.plist. Data only, like
# NextBSD-bootloader-gershwin below: exactly one file,
# /boot/loader.conf.d/bootsplash-enable.conf. It must stay the ONLY file
# anywhere that sets boot_splash: the loader reads loader.conf.d in unsorted
# readdir order (config.lua), so a second setter would race it. Base
# nextbsd.conf (nextbsd-overlays) never sets it. The packages that bring a
# display server require it (NextBSD-desktop-apps, and
# NextBSD-bootloader-gershwin for Gershwin images); NextBSD-server never
# does, so a Server boots to a muted text console. `pkg delete -f` gives a
# text boot next time. The loader change and this package ship in the same
# snapshot, so a Desktop install never boots once without its splash.
mkdir -p stage/bootloader-splash/boot/loader.conf.d
printf 'boot_splash="YES"\n' > stage/bootloader-splash/boot/loader.conf.d/bootsplash-enable.conf
chown -R 0:0 stage/bootloader-splash
chmod 0644 stage/bootloader-splash/boot/loader.conf.d/bootsplash-enable.conf
mkpkg NextBSD-bootloader-splash stage/bootloader-splash "NextBSD graphical boot (the boot splash)" "$(dep NextBSD-bootloader)"

# --- 1b. NextBSD-bootloader-gershwin: the grey boot splash (nextbsd-pkg#45, E19 B2) ---
# Data only, written here like NextBSD-server's SystemVersion.plist. It
# ships exactly one file, /boot/loader.conf.d/bootsplash.conf, which sets the
# loader's bootsplash_style to grey (#5F6770 background, dark spinner); without
# it the style is the built-in black. It must stay the ONLY file anywhere that
# sets bootsplash_style: the loader reads loader.conf.d in unsorted readdir
# order (config.lua), so a second setter would race it. Base nextbsd.conf
# (nextbsd-overlays) never sets it. Gershwin images install this package by
# name; it is optional and NOT in NextBSD-server. `pkg delete` reverts to
# black on the next boot. It requires NextBSD-bootloader-splash: a grey
# splash needs the splash turned on (nextbsd/nextbsd#1136).
mkdir -p stage/bootloader-gershwin/boot/loader.conf.d
printf 'bootsplash_style="grey"\n' > stage/bootloader-gershwin/boot/loader.conf.d/bootsplash.conf
chown -R 0:0 stage/bootloader-gershwin
chmod 0644 stage/bootloader-gershwin/boot/loader.conf.d/bootsplash.conf
mkpkg NextBSD-bootloader-gershwin stage/bootloader-gershwin "NextBSD grey boot splash for Gershwin" "$(dep2 NextBSD-bootloader NextBSD-bootloader-splash)"

# The trusted certificates (nextbsd/nextbsd-overlays#43). This package brings
# /usr/share/certs, but programs read /etc/ssl (cert.pem, certs/), which
# certctl(8) makes from it and no package owns. The image build makes it once;
# this post-install script makes it again on every upgrade, so an installed
# system gets new certificate authorities and drops withdrawn ones. certctl
# also reads /usr/local/share/certs/trusted and untrusted, where an admin adds
# or blocks certificates, so those choices stay. It only refreshes an existing
# /etc/ssl: a root that is still being put together (an image, install-test.sh)
# may not have its /etc yet, and must not get one from here. certctl is the
# running system's, pointed at the root with -D (pkg -r: the new boot
# environment, or a cross-arch image).
COMPATMETA=$(mktemp -d /tmp/compat-meta.XXXXXX)
cat > "$COMPATMETA/pkg-post-install.lua" <<'LUA'
-- Make /etc/ssl again from the certificates in this package.
if pkg.stat("/etc/ssl") ~= nil then
  local cmd = { "/usr/sbin/certctl" }
  if pkg_rootdir ~= "/" then
    cmd[#cmd + 1] = "-D"
    cmd[#cmd + 1] = pkg_rootdir
  end
  cmd[#cmd + 1] = "rehash"
  if pkg.exec(cmd) == nil then
    pkg.print_msg("NextBSD-freebsd-compat: could not update the trusted certificates in /etc/ssl. To try again: certctl rehash")
  end
end
LUA
_mscripts=$COMPATMETA
mkpkg NextBSD-freebsd-compat stage/compat "NextBSD base system" ""
_mscripts=

# --- 1b. NextBSD-overlays (the configuration files in nextbsd-overlays, #43 there) ---
# The system's own files are always replaced by updates; everything else is
# only added if it is missing. nextbsd-overlays says which is which:
#   system-files   packaged here, so an upgrade replaces them. Where nothing
#                  owned the file before, pkg keeps an edited one as .pkgsave.
#   machine-files  accounts, hosts, fstab, the channel: left out altogether;
#                  only the image build puts them down.
#   the rest       PAM, sshd_config, sudoers, sysctl.conf, ...: packaged as
#                  copies in /usr/share/nextbsd/defaults. The post-install
#                  script copies one to its place only where there is none.
mkdir -p art/overlays stage/overlays
tar -C art/overlays --strip-components=1 -xzf art/nextbsd-overlays.tar.gz
OVSEED=/usr/share/nextbsd/defaults
OVMETA=$(mktemp -d /tmp/overlays-meta.XXXXXX)
for l in system-files machine-files; do
  [ -s "art/overlays/$l" ] || { echo "ERROR: nextbsd-overlays has no $l" >&2; exit 1; }
  sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "art/overlays/$l" | while IFS= read -r _pat; do
    ( cd art/overlays/rootfs && for f in $_pat; do
        if [ -e "$f" ] || [ -L "$f" ]; then echo "$f"; fi
      done )
  done | sort > "$OVMETA.$l"
  [ -s "$OVMETA.$l" ] || { echo "ERROR: nextbsd-overlays' $l matches nothing" >&2; exit 1; }
done
( cd art/overlays/rootfs && find . \( -type f -o -type l \) | sed 's#^\./##' ) | sort > "$OVMETA.all"
sort "$OVMETA.system-files" "$OVMETA.machine-files" | comm -23 "$OVMETA.all" - > "$OVMETA.seed"
while IFS= read -r f; do
  mkdir -p "stage/overlays/${f%/*}"
  cp -P "art/overlays/rootfs/$f" "stage/overlays/$f"
done < "$OVMETA.system-files"
while IFS= read -r f; do
  [ ! -L "art/overlays/rootfs/$f" ] || { echo "ERROR: $f is a link; pkg.copy can't seed it" >&2; exit 1; }
  mkdir -p "stage/overlays${OVSEED}/${f%/*}"
  cp "art/overlays/rootfs/$f" "stage/overlays${OVSEED}/$f"
done < "$OVMETA.seed"
chown -R -h 0:0 stage/overlays
find stage/overlays -type f -exec chmod 0644 {} +
# pkg.copy keeps the mode, and sudo refuses a sudoers that is not 0440.
chmod 0440 "stage/overlays${OVSEED}/private/etc/sudoers"
{
  echo '-- NextBSD-overlays post-install (nextbsd/nextbsd-overlays#43): add the'
  echo '-- configuration files that are missing. An existing one is never changed.'
  printf 'local SEED = "%s/"\nlocal FILES = {\n' "$OVSEED"
  sed 's/.*/  "&",/' "$OVMETA.seed"
  echo '}'
  cat <<'LUA'
for _, f in ipairs(FILES) do
  local dst = "/" .. f
  if pkg.stat(dst) == nil then
    local dir = dst:match("^(.*)/")
    if pkg.stat(dir) == nil then
      pkg.exec({ "/bin/mkdir", "-p", pkg_rootdir .. dir })
    end
    pkg.copy(SEED .. f, dst)
    if pkg.stat(dst) ~= nil then
      pkg.print_msg("NextBSD-overlays: added " .. dst:gsub("^/private", "") .. ", which was missing")
    else
      pkg.print_msg("NextBSD-overlays: could not add " .. dst:gsub("^/private", ""))
    end
  end
end

-- The channel (nextbsd/nextbsd#799): NextBSD.conf used to be a file of its
-- own; now it is a link to a channel's file. One still as NextBSD shipped it
-- becomes the link, once. An edited one, or any link, is the person's.
local CONF = "/private/etc/pkg/NextBSD.conf"
local st = pkg.stat(CONF)
if st ~= nil and st.type == "reg" and
    pkg.stat("/private/etc/pkg/channels/continuous.conf") ~= nil then
  local f = io.open(CONF, "r")
  local text = f and f:read("*a") or ""
  if f then f:close() end
  local body = text:gsub("[^\n]*\n", function(l)
    if l:match("^%s*#") or l:match("^%s*$") then return "" end
  end)
  local url = "https://github.com/nextbsd/nextbsd-pkg/releases/download/continuous-${MACHINE}"
  if body == 'NextBSD: {\n  url: "' .. url .. '",\n  enabled: yes,\n  signature_type: none,\n  priority: 100\n}\n' then
    if os.rename(CONF, CONF .. ".old") then
      if pkg.symlink("channels/continuous.conf", CONF) == -1 or pkg.stat(CONF) == nil then
        os.remove(CONF)
        os.rename(CONF .. ".old", CONF)
        pkg.print_msg("NextBSD-overlays: could not make /etc/pkg/NextBSD.conf a link; left as it was")
      else
        os.remove(CONF .. ".old")
        os.remove("/private/etc/pkg/NextBSD.channel")
      end
    end
  end
end
LUA
} > "$OVMETA/pkg-post-install.lua"
_mscripts=$OVMETA
mkpkg NextBSD-overlays stage/overlays "NextBSD system configuration files" "$(dep NextBSD-freebsd-compat)"
_mscripts=

# --- 2. NextBSD-kernel (just the stripped kernel binary from the obj tree) ---
mkdir -p stage/kernel/boot/kernel
KPATH=$(tar tzf "art/nextbsd-kernel-${ARCH}.tar.gz" | grep -E 'sys/NEXTBSD/kernel$' | head -1)
echo "kernel binary in artifact: ${KPATH:-NOT FOUND}"
[ -n "$KPATH" ] || { echo "ERROR: could not locate the kernel binary in the artifact" >&2; exit 1; }
mkdir -p /tmp/kx
tar -C /tmp/kx -xzf "art/nextbsd-kernel-${ARCH}.tar.gz" "$KPATH"
cp "/tmp/kx/$KPATH" stage/kernel/boot/kernel/kernel
chmod 555 stage/kernel/boot/kernel/kernel
# arm64 also carries the Raspberry Pi 5 family kernel (NEXTBSD-RPI5, from the
# same nextbsd-kernel run), as the ELF loader.efi boots on a Pi through U-Boot:
# loader.conf.d/rpi5.conf there says kernel="kernel.RPI5" (#53,
# nextbsd/nextbsd#687). Packaged here so pkg upgrade updates the kernel a Pi
# boots; other arm64 machines carry the file and never load it.
if [ "$ARCH" = arm64 ]; then
  [ -s art/rpi5-kernel-arm64.elf ] || { echo "ERROR: no art/rpi5-kernel-arm64.elf (nextbsd-kernel's continuous asset)" >&2; exit 1; }
  [ "$(od -An -tx1 -N4 art/rpi5-kernel-arm64.elf | tr -d ' \n')" = 7f454c46 ] \
    || { echo "ERROR: art/rpi5-kernel-arm64.elf is not an ELF" >&2; exit 1; }
  mkdir -p stage/kernel/boot/kernel.RPI5
  cp art/rpi5-kernel-arm64.elf stage/kernel/boot/kernel.RPI5/kernel
  chmod 555 stage/kernel/boot/kernel.RPI5/kernel
fi
mkpkg NextBSD-kernel stage/kernel "NextBSD kernel" ""

# The kernel's KERNEL-BUILD-ID: its kext ABI version, e.g. 27.0 (nextbsd-kernel#376; it was <commit>.<run_id>.<run_attempt> under #326),
# from the same tarball. Every kext packaged below must have been built for it.
KIDPATH=$(tar tzf "art/nextbsd-kernel-${ARCH}.tar.gz" | grep -E 'sys/NEXTBSD/KERNEL-BUILD-ID$' | head -1)
[ -n "$KIDPATH" ] || { echo "ERROR: the kernel artifact carries no KERNEL-BUILD-ID (it predates nextbsd-kernel#326)" >&2; exit 1; }
KERNEL_BUILD_ID=$(tar -xzOf "art/nextbsd-kernel-${ARCH}.tar.gz" "$KIDPATH")
echo "kernel KERNEL-BUILD-ID: ${KERNEL_BUILD_ID}"

# check_kext_build_ids <Extensions dir>: refuse to package any kext not built for
# this kernel (pkg#12). Each kext records the kernel build it was compiled for as
# NBSDKernelBuildID in its Info.plist. A mismatched kernel + kext pair boots, then
# panics in an unrelated driver (nextbsd-kernel-extensions-graphics#46), so the whole run
# fails rather than publish it. Same comparison as nextbsd-ci's assemble-image.sh.
check_kext_build_ids() {
  _bad=0; _n=0
  for _p in $(find "$1" -path '*.kext/Contents/Info.plist' | sort); do
    _k=${_p#"$1"/}; _k=${_k%/Contents/Info.plist}
    _got=$(awk '/<key>NBSDKernelBuildID<\/key>/ {
              if ($0 !~ /<string>/) getline
              if (match($0, /<string>[^<]*<\/string>/)) print substr($0, RSTART + 8, RLENGTH - 17)
              exit
            }' "$_p")
    _n=$((_n + 1))
    if [ "$_got" != "$KERNEL_BUILD_ID" ]; then
      echo "  MISMATCH  $_k: ${_got:-<no NBSDKernelBuildID>}" >&2
      _bad=$((_bad + 1))
    fi
  done
  if [ "$_bad" -ne 0 ]; then
    echo "ERROR: $_bad of $_n kexts were not built for kernel ${KERNEL_BUILD_ID}; refusing to package." >&2
    echo "       Rebuild the kexts against the current kernel first (nextbsd-kernel-extensions-graphics," >&2
    echo "       then nextbsd-kernel-extensions-nvidia and -audio), then rerun this workflow." >&2
    exit 1
  fi
  echo "=== KERNEL-BUILD-ID: all $_n kexts in $1 built for kernel ${KERNEL_BUILD_ID} ==="
}

# no_mesa_x_llvm <package>: a kext package MUST stay free of Mesa, X and LLVM. pkg
# resolves shlibs_required against every package's shlibs_provided, so a
# libgbm.so.1 (or libX11/libXext/libdrm) left in shlibs_required would make
# `pkg install NextBSD-server` pull NextBSD-mesa (or X) in. Fail the build
# instead of shipping that.
no_mesa_x_llvm() {
  _pkg=$(ls out/repo/"$1"-[0-9]*.pkg 2>/dev/null | head -1)
  [ -n "$_pkg" ] || { echo "ERROR: $1 was not built" >&2; exit 1; }
  _baddep=$($NBPKG query -F "$_pkg" '%dn' 2>/dev/null | grep -iE 'mesa|llvm|gallium|xlib' || true)
  [ -z "$_baddep" ] || { echo "ERROR: $1 gained a forbidden dependency: $_baddep" >&2; exit 1; }
  _badreq=$($NBPKG query -F "$_pkg" '%B' 2>/dev/null | grep -E '^lib(gbm|X11|Xext|drm)\.so' || true)
  [ -z "$_badreq" ] || { echo "ERROR: $1 requires $_badreq; it belongs in shlibs_required_ignore" >&2; exit 1; }
  echo "=== guard OK: $1 requires no Mesa, X or LLVM ==="
  echo "    shlibs_required: $($NBPKG query -F "$_pkg" '%B' | sort | tr '\n' ' ')"
  echo "    shlibs_provided: $($NBPKG query -F "$_pkg" '%b' | sort | tr '\n' ' ')"
}

# --- 3. NextBSD-kernel-extensions-graphics (every kext artifact this arch has) ---
# Built from nextbsd-kernel-extensions-graphics, which was nextbsd-kernel-extensions
# (nextbsd/nextbsd#551); the package was NextBSD-kernel-extensions (pkg#23).
# Glob rather than a fixed name list: the graphics asset is per-arch
# (graphics-kexts-${ARCH}.tar.gz, nextbsd-kernel-extensions-graphics#36), and the
# workflow above only ever puts THIS arch's tarballs in art/. The
# nextbsd-kernel-extensions and NVIDIA kexts land in art/freebsd/ and
# art/nvidia/, outside this glob.
HAVE_KEXTS=0
mkdir -p stage/kexts/System/Library/Extensions
for t in art/*kext*.tar.gz; do
  [ -f "$t" ] || continue
  echo "unpacking kext artifact: $t"
  tar -C stage/kexts/System/Library/Extensions -xzf "$t"
done
if ls stage/kexts/System/Library/Extensions/*.kext >/dev/null 2>&1; then
  check_kext_build_ids stage/kexts/System/Library/Extensions
  # Tarballs carry their build-runner uid; OSKext requires root:wheel + go-w.
  chown -R 0:0 stage/kexts
  find stage/kexts/System/Library/Extensions -maxdepth 1 \( -name '*.kext' -o -name '*.bundle' \) -exec chmod -R go-w {} +
  echo "=== staged kexts ==="; ls -1 stage/kexts/System/Library/Extensions
  # The Intel NIC/WiFi kexts are in NextBSD-kernel-extensions (3a) and NVIDIA in
  # its own package (3b).
  mkpkg NextBSD-kernel-extensions-graphics stage/kexts "NextBSD graphics kernel extensions" "$(dep NextBSD-kernel)"
  no_mesa_x_llvm NextBSD-kernel-extensions-graphics
  HAVE_KEXTS=1
else
  echo "=== no kexts for ${ARCH} (arch-specific kexts not built) — skipping NextBSD-kernel-extensions-graphics ==="
fi

# --- 3a. NextBSD-kernel-extensions (nextbsd-kernel-extensions) ---
# The kexts built from FreeBSD's driver sources by nextbsd-kernel-extensions (pkg#24,
# nextbsd/nextbsd#554), per arch: today IntelWiFi (with its iwlwifi firmware)
# and autofs on amd64, autofs on arm64. Until pkg#23 this name held the
# graphics kexts, and until pkg#24 the Intel kexts were in -graphics; an
# upgrade moves those files in one transaction, as both packages move to the
# same snapshot version.
mkdir -p stage/freebsd/System/Library/Extensions
if [ -f "art/freebsd/freebsd-kexts-${ARCH}.tar.gz" ]; then
  tar -C stage/freebsd/System/Library/Extensions -xzf "art/freebsd/freebsd-kexts-${ARCH}.tar.gz"
  check_kext_build_ids stage/freebsd/System/Library/Extensions
  chown -R 0:0 stage/freebsd
  find stage/freebsd/System/Library/Extensions -maxdepth 1 -name '*.kext' -exec chmod -R go-w {} +
  echo "=== staged nextbsd-kernel-extensions kexts ==="; ls -1 stage/freebsd/System/Library/Extensions
else
  echo "ERROR: no freebsd-kexts-${ARCH}.tar.gz from nextbsd-kernel-extensions" >&2
  exit 1
fi
mkpkg NextBSD-kernel-extensions stage/freebsd "NextBSD kernel extensions" "$(dep NextBSD-kernel)"
no_mesa_x_llvm NextBSD-kernel-extensions

# --- 3b. NextBSD-kernel-extensions-nvidia (amd64; nextbsd-kernel-extensions-nvidia) ---
# NVIDIA's proprietary driver lives in its own repo and package (E21 D3, pkg#22):
# the chained NVIDIACore595 / NVIDIAModeset595 / NVIDIAGraphics595 kexts and the
# NVIDIA595.bundle userland. NVIDIAGraphics595 links IOGraphics.kext
# (OSBundleLibraries), which NextBSD-kernel-extensions-graphics ships, hence the
# dep. Its files used to be in NextBSD-kernel-extensions; NextBSD-everything
# depends on both at the same snapshot version, so an upgrade moves them in one
# transaction.
HAVE_NVIDIA=0
if [ -f art/nvidia/nvidia-kexts-amd64.tar.gz ]; then
  [ "$HAVE_KEXTS" = 1 ] || { echo "ERROR: NVIDIA kexts but no NextBSD-kernel-extensions-graphics (IOGraphics) to depend on" >&2; exit 1; }
  mkdir -p stage/nvidia/System/Library/Extensions
  tar -C stage/nvidia/System/Library/Extensions -xzf art/nvidia/nvidia-kexts-amd64.tar.gz
  check_kext_build_ids stage/nvidia/System/Library/Extensions
  chown -R 0:0 stage/nvidia
  find stage/nvidia/System/Library/Extensions -maxdepth 1 \( -name '*.kext' -o -name '*.bundle' \) -exec chmod -R go-w {} +
  # NVIDIA userland bundles (NVIDIA<NNN>.bundle) are version-locked storage for the
  # X11/GL/EGL/GBM driver half. Activate each by symlinking it into the paths X,
  # rtld, GLVND and Mesa's GBM loader search (/usr/X11, E23 D15; bundles built
  # before nextbsd-kernel-extensions-nvidia#2 link /usr/local instead). Static
  # activation: the symlinks ship in the package, targeting the bundle's final
  # /System location, so they are in place whatever is installed later and in
  # whatever order; nothing runs at install or boot. The activator ships inside
  # the bundle.
  for b in stage/nvidia/System/Library/Extensions/*.bundle; do
    [ -d "$b" ] || continue
    act="$b/Contents/Resources/nvidia-activate.sh"
    [ -f "$act" ] && sh "$act" "/System/Library/Extensions/$(basename "$b")" stage/nvidia
  done
  echo "=== staged NVIDIA kexts + userland ==="; ls -1 stage/nvidia/System/Library/Extensions
  # The NVIDIA userland bundle's GLX and GBM libraries link libX11, libXext,
  # libdrm and libgbm. Those come from NextBSD-xlibs, -displayserver-support
  # and -mesa, and pkg would pull them in through shlibs_required, putting X
  # and Mesa into NextBSD-server (still open, nextbsd#571). The bundle's X
  # and GBM halves are only used once X or Mesa is installed, and installing
  # NextBSD-xlibre (or NextBSD-mesa) brings these libraries, so the package
  # doesn't require them. libgbm.so.1 used to be bundled so pkg saw it as
  # provided; the bundle now leaves it to NextBSD-mesa
  # (nextbsd-kernel-extensions-nvidia#2).
  KXIGNORE='shlibs_required_ignore: [ "libX11.so.6", "libXext.so.6", "libdrm.so.2", "libgbm.so.1" ]'
  mkpkg NextBSD-kernel-extensions-nvidia stage/nvidia \
    "NextBSD NVIDIA graphics kernel extensions" \
    "$(dep NextBSD-kernel-extensions-graphics)
${KXIGNORE}"
  no_mesa_x_llvm NextBSD-kernel-extensions-nvidia
  HAVE_NVIDIA=1
elif [ "$ARCH" = amd64 ]; then
  echo "ERROR: amd64 but no nvidia-kexts-amd64.tar.gz from nextbsd-kernel-extensions-nvidia" >&2
  exit 1
fi

# --- 3c. NextBSD-kernel-extensions-audio (amd64; nextbsd-kernel-extensions-audio) ---
# IntelSOFAudio.kext (E39, nextbsd/nextbsd#643): the Intel audio DSP (SOF),
# SoundWire and its codecs, with the sof-bin firmware inside. kextd loads it by
# its IOPCIPrimaryMatch personality (8086:51c8, Alder Lake-P).
#
# hdac(4) attaches to that controller first unless hw.snd.hdac.dsp_driver says
# otherwise (nextbsd-kernel patch 0114; the kernel default, 1, keeps hdac). The
# package sets it to 0, auto: hdac leaves a controller only when its id is one
# the SOF driver matches (8086:51c8), the BIOS enabled the DSP, and the firmware
# describes enabled SoundWire links (nextbsd-kernel#449). Every other controller,
# and an HDA-codec laptop with or without DMICs, keeps hdac. Its own
# loader.conf.d file, so no other package's setting is touched.
HAVE_AUDIO=0
if [ -f art/audio/audio-kexts-amd64.tar.gz ]; then
  mkdir -p stage/audio/System/Library/Extensions stage/audio/boot/loader.conf.d
  tar -C stage/audio/System/Library/Extensions -xzf art/audio/audio-kexts-amd64.tar.gz
  check_kext_build_ids stage/audio/System/Library/Extensions
  printf '# NextBSD-kernel-extensions-audio: let IntelSOFAudio.kext own DSP audio
# controllers the firmware describes as SoundWire machines.
hw.snd.hdac.dsp_driver="0"
' \
    > stage/audio/boot/loader.conf.d/IntelSOFAudio.conf
  chmod 0644 stage/audio/boot/loader.conf.d/IntelSOFAudio.conf
  chown -R 0:0 stage/audio
  find stage/audio/System/Library/Extensions -maxdepth 1 -name '*.kext' -exec chmod -R go-w {} +
  echo "=== staged audio kexts ==="; ls -1 stage/audio/System/Library/Extensions
  mkpkg NextBSD-kernel-extensions-audio stage/audio "NextBSD audio kernel extensions" "$(dep NextBSD-kernel)"
  no_mesa_x_llvm NextBSD-kernel-extensions-audio
  HAVE_AUDIO=1
elif [ "$ARCH" = amd64 ]; then
  echo "ERROR: amd64 but no audio-kexts-amd64.tar.gz from nextbsd-kernel-extensions-audio" >&2
  exit 1
fi

# --- 4. NextBSD-userland (Darwin Tier 0-2 runtime + daemons) ---
mkdir -p stage/userland
tar -C stage/userland -xzf "art/nextbsd-userland-${ARCH}.tar.gz"
mkpkg NextBSD-userland stage/userland "NextBSD Darwin userland" "$(dep2 NextBSD-freebsd-compat NextBSD-kernel)"

# --- 5. NextBSD-contrib (third-party base programs: sudo, zsh, pico) ---
# Built by nextbsd-contrib against the compat base only, so it depends on
# NextBSD-freebsd-compat alone. Repackaged verbatim: the tarball carries the
# modes the build staged, including setuid on /usr/bin/sudo (tar as root keeps
# it, and pkg create records it).
repkg NextBSD-contrib contrib "NextBSD third-party base programs" NextBSD-freebsd-compat

# --- 6-9. Display server stack (E23 nextbsd#561, E25 nextbsd#583) ---
# One package per repo (E23 D13), each repackaged as is. Dependencies are the
# artifacts' ELF NEEDED entries matched to the files the other artifacts ship.
# None of these is in NextBSD-server: that is still open (nextbsd#571,
# E23 step 16), so images add them by name.
#
# /etc belongs to nextbsd-overlays (pkg#25): /etc/fonts, /etc/xkb,
# /etc/libinput and the ld-elf.so.conf / PATH entries for /usr/X11 come from
# there, not from these packages. None of them ships /usr/local or an ldconfig
# drop-in, and nothing runs ldconfig after install: rtld's default path already
# covers /usr/lib and /usr/X11/lib.
#
# Base provides the X stack (E23 D14, pkg#26): pkg create records every
# library's SONAME below as shlibs_provided (libdrm.so.2, libX11.so.6,
# libxcb.so.1, libGL.so.1, libEGL.so.1, libgbm.so.1, ...), so pkg treats a
# FreeBSD package's shlibs_required on them as satisfied once these are
# installed. pkg resolves a package's `deps` by package NAME, though, and no
# declaration in these packages can satisfy a FreeBSD package's dependency on
# `libX11` or `mesa-libs`; README "Base provides the X stack" has the detail.
#
# Upgrades: pkg owns each package's file list, and `pkg upgrade` deletes the
# files the new version no longer lists (pkg_add_cleanup_old), so a library
# that moves between NextBSD packages is removed from its old place in the
# same upgrade.

# 6. NextBSD-displayserver-support: what XLibre and a GNUstep WindowServer
#    share, in /usr (E25 D4): libdrm, pixman, expat, freetype, fontconfig,
#    libxkbcommon, xkeyboard-config, epoll-shim, the IOKit libudev, libevdev,
#    mtdev, libinput and the linux-input shim, plus the org.nextbsd.fc-cache
#    LaunchDaemon. libudev links libIOKit, CoreFoundation and libdispatch from
#    the userland.
repkg NextBSD-displayserver-support displayserver "NextBSD display server support libraries" \
  NextBSD-freebsd-compat NextBSD-userland

# 7. NextBSD-xlibs: the X client libraries in /usr/X11, plus libxkbcommon-x11
#    (E25 D5). libXft and libXfont2 link freetype and fontconfig, and
#    libxkbcommon-x11 links libxkbcommon, from displayserver-support.
repkg NextBSD-xlibs xlibs "NextBSD X11 client libraries" \
  NextBSD-freebsd-compat NextBSD-displayserver-support

# 8. NextBSD-mesa: nextbsd-mesa's X-free core artifact in /usr/X11: libglvnd's
#    EGL, GLES, OpenGL and dispatch libraries, Mesa's core build (libgallium
#    with LLVM linked statically, no libLLVM; libEGL_mesa_core, libgbm,
#    dri_gbm, the DRI drivers) and GLU. Links libdrm and expat from
#    displayserver-support and nothing from xlibs (nextbsd-mesa#10, pkg#34).
repkg NextBSD-mesa mesa "NextBSD OpenGL, EGL and GBM (Mesa)" \
  NextBSD-freebsd-compat NextBSD-displayserver-support

# 8b. NextBSD-mesa-x11: nextbsd-mesa's X artifact (nextbsd-mesa-x11-<arch>):
#     Mesa's GLX (libGLX_mesa, libGLX_indirect) and x11 EGL vendor
#     (libEGL_mesa, 50_mesa.json), libglvnd's libGL and libGLX, the GLX
#     headers, gl.pc and glx.pc. They run against NextBSD-mesa's libgallium
#     and link the X client libraries.
repkg NextBSD-mesa-x11 mesa-x11 "NextBSD Mesa X11 support" \
  NextBSD-freebsd-compat NextBSD-mesa NextBSD-xlibs

# 9. NextBSD-xlibre: the XLibre 25.1.9 server, drivers (vesa and vmmouse on
#    amd64 only), tools, libepoxy, libxcvt and libpciaccess in /usr/X11; the
#    org.nextbsd.xlibre LaunchAgent (on-demand X, disabled by default); and
#    the empty /var/db/xkb for compiled keymaps. The input stack and xkb data
#    come from displayserver-support. glamor and GLX (libglamoregl.so,
#    extensions/libglx.so) link libGL.so.1 from NextBSD-mesa-x11.
repkg NextBSD-xlibre xlibre "NextBSD X server (XLibre)" \
  NextBSD-freebsd-compat NextBSD-displayserver-support NextBSD-xlibs NextBSD-mesa NextBSD-mesa-x11 \
  -- /var/db/xkb

# Log what each display package tells pkg it provides (pkg#26).
for p in NextBSD-displayserver-support NextBSD-xlibs NextBSD-mesa NextBSD-mesa-x11 NextBSD-xlibre; do
  echo "=== $p shlibs_provided ==="
  $NBPKG query -F out/repo/"$p"-[0-9]*.pkg '%b' | sort | tr '\n' ' '; echo
done

# --- 10-12. E24 (nextbsd#574): GNUstep/Gershwin requirements + the toolchain ---
# Gershwin builds and installs GNUstep itself into /System (D10); NextBSD ships
# only what it needs, in /usr and /usr/X11. None of these three is in
# NextBSD-server: Gershwin images list them in Gershwin's nextbsd.txt, and
# NextBSD-toolchain in particular is installed by default on Gershwin images
# only (D11). Repackaged verbatim: the artifacts carry no /etc (CUPS's config,
# PAM stack and accounts come from nextbsd-overlays), no /usr/local and no
# ldconfig drop-in, and nothing runs ldconfig after install (rtld's default
# path covers /usr/X11/lib; see pkg#25).
#
# nextbsd-gershwin-support is deliberately NOT packaged (maintainer,
# 2026-10-25), so nothing here may depend on it.

# 10. NextBSD-gnustep-support: image formats, GnuTLS (+ nettle, gmp), cairo
#     (in /usr/X11), libsndfile + libao, SQLite, flite, FFmpeg. cairo links
#     libX11, libxcb and libXrender from xlibs, and pixman, freetype and
#     fontconfig from displayserver-support.
repkg NextBSD-gnustep-support gnustep "NextBSD GNUstep support libraries" \
  NextBSD-freebsd-compat NextBSD-displayserver-support NextBSD-xlibs

# 11. NextBSD-printing-support: Apple's CUPS. GnuTLS comes from
#     gnustep-support; liblaunch (launch_activate_socket) and libdns_sd from
#     the userland. The compat base drops the BSD LPD suite that CUPS's lp,
#     lpr, lpq, lprm and lpc replace (nextbsd-freebsd-compat scripts/superseded).
repkg NextBSD-printing-support printing "NextBSD printing support (CUPS)" \
  NextBSD-freebsd-compat NextBSD-userland NextBSD-gnustep-support

# 12. NextBSD-toolchain: on-machine clang/lld 19.1.7, LLVM binutils, gmake,
#     pkgconf and Apple's Git (client only; libcurl from the userland).
repkg NextBSD-toolchain toolchain "NextBSD developer toolchain" \
  NextBSD-freebsd-compat NextBSD-userland

# --- 12b. NextBSD-gnustep: the GNUstep core (nextbsd/nextbsd#674, E47) ---
# nextbsd-gnustep cross-builds NextBSD's forks of tools-make, libobjc2,
# libs-base, libs-corebase, libs-gui, libs-back and libs-av for each arch and
# publishes the staged install, rooted at /, as nextbsd-gnustep-<arch>.tar.gz.
# Everything in it is under /System/Library (the gershwin layout, SYSTEM
# domain): Libraries, Headers, Frameworks, Makefiles, Tools, Bundles, the
# GSSpeechServer in CoreServices, Preferences/GNUstep.conf and the build's
# Preferences/nextbsd-gnustep-BUILD-INFO. Its SDK artifact
# (nextbsd-gnustep-sdk-<arch>) is for cross-compiling only and is not
# packaged. rtld finds /System/Library/Libraries through the userland's
# ldconfig paths. Repackaged as is.
#
# Dependencies are its ELF NEEDED entries: libc and friends from the compat
# base; libdispatch, the blocks runtime, ICU, libxml2, libxslt, libffi,
# libcurl and libdns_sd from the userland; freetype and fontconfig from
# displayserver-support; libX11 and the other X client libraries from xlibs;
# cairo, the image formats, GnuTLS, sound, flite and FFmpeg from
# gnustep-support; libcups (GSCUPS.bundle) from printing-support; libGL.so.1
# (libs-back's X11 server bundle and gpbs) from mesa-x11, which brings
# NextBSD-mesa. The same set as the sysroot nextbsd-gnustep builds against.
# The stage is gnustep-core: stage/gnustep is NextBSD-gnustep-support's.
repkg NextBSD-gnustep gnustep-core "NextBSD GNUstep" \
  NextBSD-freebsd-compat NextBSD-userland NextBSD-displayserver-support NextBSD-xlibs \
  NextBSD-gnustep-support NextBSD-printing-support NextBSD-mesa-x11

# --- 12c. WebKit isn't packaged (E77, nextbsd/nextbsd#975) ---
# Software.app installs WebKit with Browser from webkit-on-gnustep: the
# engine SDK, WebKit.framework and NextBSD's GStreamer plugins, into the
# domain chosen. NextBSD-webkit and NextBSD-webkit-support, which held
# nextbsd/WebKit and nextbsd-webkit-support's builds, aren't built at all
# (maintainer decision, 2026-12-17; nextbsd-pkg#69). A system installed
# before then still has them: `pkg delete NextBSD-webkit NextBSD-webkit-support`.

# --- 13. pkg: NextBSD's own pkg(8) (pkg#19) ---
# Built by nextbsd-contrib from its frozen pkg 2.8.4 with the NextBSD patches
# (src/pkg, NEXTBSD.md): pkg comes only from the repository named NextBSD; a
# package not from it, or a package file without org.nextbsd.origin=NextBSD,
# may only install under /usr/local and /var. Everything is under /usr. The
# package ships no configuration: /private/etc/pkg.conf and
# /private/etc/pkg/NextBSD.conf (which sets the NextBSD repo's priority) come
# from nextbsd-overlays. Its version is pkg's own (pkg.pc's Version:), not the
# snapshot, so it compares correctly with other repositories' pkg.
mkdir -p tool/pc
tar -C tool/pc -xzf "art/nextbsd-contrib-pkg-${ARCH}.tar.gz" ./usr/libdata/pkgconfig/pkg.pc
PKGVER=$(sed -n 's/^Version: *//p' tool/pc/usr/libdata/pkgconfig/pkg.pc)
[ -n "$PKGVER" ] || { echo "ERROR: no Version: in the contrib pkg artifact's pkg.pc" >&2; exit 1; }
repkg -a nextbsd-contrib-pkg -v "$PKGVER" pkg pkg "NextBSD package manager" \
  NextBSD-freebsd-compat

# --- 14. Meta-packages: NextBSD-server, NextBSD-everything, NextBSD-desktop ---
# nextbsd/nextbsd#680 (E47):
#   NextBSD-server      the core OS, what NextBSD-everything installed until
#                       now; the Server Preview images install it.
#   NextBSD-everything  transitional and empty: it depends on NextBSD-server,
#                       so `pkg upgrade` on a machine that has it moves to
#                       NextBSD-server. Removed after the transition.
#   NextBSD-desktop     NextBSD-server, NextBSD-gnustep, the desktop (14c)
#                       and NextBSD-toolchain (Software.app clones and builds
#                       apps with git, gmake and clang; Browser and WebKit
#                       come from it too, E77); the Desktop Preview images
#                       install it.
# The display stack (nextbsd#571) and the E24 packages (D11; Gershwin's
# nextbsd.txt) are deliberately not in NextBSD-server.
#
# metapkg <name> <comment> <desc> <vital: yes|no> <metadir> <stage-or-empty>
#   Writes <metadir>/+MANIFEST (the snapshot version, the NextBSD stamp, the
#   deps block from stdin) and creates the package. A <stage> is packaged with
#   every file in it, as mkpkg does; with none the package has no files.
#   pkg create -m reads the metadata directory, so a pkg-post-install.lua
#   already in <metadir> goes in too.
metapkg() {
  _mname=$1; _mcomment=$2; _mdesc=$3; _mvital=$4; _mdir=$5; _mstage=$6
  {
    echo "name: ${_mname}"
    echo "origin: nextbsd/${_mname}"
    echo "version: \"${VER}\""
    echo "comment: \"${_mcomment}\""
    echo "desc: \"${_mdesc}\""
    echo "maintainer: \"dev@nextbsd.org\""
    echo "www: \"https://nextbsd.org\""
    echo "prefix: \"/\""
    if [ "$_mvital" = yes ]; then
      echo "${NBMARK}"
    else
      echo "${NBMARK}" | grep -v '^vital:'
    fi
    cat
  } > "${_mdir}/+MANIFEST"
  if [ -n "$_mstage" ]; then
    ( cd "$_mstage" && find . \( -type f -o -type l \) | sed 's#^\.##' ) | sort > "${_mdir}.plist"
    env ABI="${ABI}" OSVERSION="${NBOSVERSION}" \
      $NBPKG create -m "${_mdir}" -p "${_mdir}.plist" -r "${_mstage}" -o out/repo
  else
    env ABI="${ABI}" OSVERSION="${NBOSVERSION}" \
      $NBPKG create -m "${_mdir}" -o out/repo
  fi
  echo "=== ${_mname} (meta): depends on $($NBPKG query -F out/repo/"${_mname}-${VER}".pkg '%dn' | sort | tr '\n' ' ')==="
}

# --- 14a. NextBSD-server (meta: the core OS for this arch) ---
# It owns one file, Darwin's /System/Library/CoreServices/SystemVersion.plist
# (nextbsd/nextbsd#536): the installed OS's name, version and build, so every
# `pkg upgrade` of NextBSD-server moves it with the packages. sw_vers(1)
# (nextbsd-userland), nextbsd-version and /etc/os-release (the login banner's
# source) read it. The keys are Darwin's; NBSDBuildDate is NextBSD's, named
# like the kexts' NBSDKernelBuildID. NextBSD-everything owned it until
# nextbsd/nextbsd#680; NextBSD-desktop requires NextBSD-server, so a desktop
# system has it too. FreeBSDRelease (nextbsd/nextbsd#793) is NextBSD's too:
# the FreeBSD release the base is built from (step 1), which `sw_vers
# -freebsdRelease` prints and serveradmin takes as the jails' target release.
mkdir -p stage/server/System/Library/CoreServices
cat > stage/server/System/Library/CoreServices/SystemVersion.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>FreeBSDRelease</key>
	<string>${NBFREEBSDRELEASE}</string>
	<key>NBSDBuildDate</key>
	<string>${NBBUILDDATE}</string>
	<key>ProductBuildVersion</key>
	<string>${NBBUILD}</string>
	<key>ProductName</key>
	<string>NextBSD</string>
	<key>ProductUserVisibleVersion</key>
	<string>${NBRELEASE}</string>
	<key>ProductVersion</key>
	<string>${NBRELEASE}</string>
</dict>
</plist>
PLIST
chown -R 0:0 stage/server
chmod 0644 stage/server/System/Library/CoreServices/SystemVersion.plist
#
# /etc/os-release follows the plist. It is not package-owned (it lives in the
# admin's /etc), so NextBSD-server regenerates it from the plist in a Lua
# post-install script, which pkg runs on every install and every upgrade of
# this package. pkg runs Lua scripts in-process against the install root
# (pkg -r included, so the cross-arch image build in nextbsd works too), and
# its io.open/os.rename resolve paths beneath that root. Without an /etc in
# the root (install-test.sh's scratch root) it does nothing. nextbsd's
# build.sh writes the same lines for a fresh image.
SERVERMETA=$(mktemp -d /tmp/server-meta.XXXXXX)
cat > "$SERVERMETA/pkg-post-install.lua" <<'LUA'
-- Regenerate /etc/os-release from SystemVersion.plist (nextbsd/nextbsd#536).
local plist = "/System/Library/CoreServices/SystemVersion.plist"
local f = io.open(plist, "r")
if f ~= nil then
  local s = f:read("*a")
  f:close()
  local function key(k)
    return s:match("<key>" .. k .. "</key>%s*<string>([^<]*)</string>")
  end
  local name, ver, build = key("ProductName"), key("ProductVersion"), key("ProductBuildVersion")
  if name == nil or ver == nil or build == nil then
    pkg.print_msg("NextBSD-server: " .. plist .. " has no version; /etc/os-release is unchanged")
  else
    local out = io.open("/etc/os-release.new", "w")
    if out ~= nil then
      out:write('NAME="' .. name .. '"\n',
                'VERSION="' .. ver .. ' (' .. build .. ')"\n',
                'VERSION_ID="' .. ver .. '"\n',
                'BUILD_ID="' .. build .. '"\n',
                'PRETTY_NAME="' .. name .. ' ' .. ver .. ' (' .. build .. ')"\n',
                'ID=nextbsd\n',
                'ID_LIKE=freebsd\n',
                'HOME_URL="https://nextbsd.org"\n')
      out:close()
      os.rename("/etc/os-release.new", "/etc/os-release")
    end
  end
end

-- org.nextbsd.serverd (nextbsd-userland#709) replaces the org.nextbsd.jails
-- and org.nextbsd.crashdumps-refresh boot jobs. It ships disabled and
-- serveradmin turns it on where jails or crash-dump sending are set up; a
-- computer set up before it came has either old job enabled in launchd's
-- overrides database instead. Enable serverd there, once (only while it has
-- no entry of its own, so serveradmin's later choice stands). From the
-- next boot, as with the desktop's jobs: no launchctl here.
do
  local ovr = "/var/db/launchd.db/com.apple.launchd/overrides.plist"
  local f = io.open(ovr, "r")
  if f ~= nil then
    local s = f:read("*a")
    f:close()
    local function enabled(label)
      local _, j = s:find("<key>" .. label .. "</key>", 1, true)
      if j == nil then return false end
      local d = s:match("^%s*(<dict>.-</dict>)", j + 1)
      return d ~= nil and d:find("<key>Disabled</key>%s*<false/>") ~= nil
    end
    if s:sub(1, 6) ~= "bplist" and
       not s:find("<key>org.nextbsd.serverd</key>", 1, true) and
       (enabled("org.nextbsd.jails") or enabled("org.nextbsd.crashdumps-refresh")) then
      local last, p = nil, 1
      while true do
        local a = s:find("</dict>", p, true)
        if a == nil then break end
        last, p = a, a + 1
      end
      if last ~= nil then
        s = s:sub(1, last - 1) .. "\t<key>org.nextbsd.serverd</key>\n\t<dict>\n" ..
            "\t\t<key>Disabled</key>\n\t\t<false/>\n\t</dict>\n" .. s:sub(last)
        local out = io.open(ovr .. ".new", "w")
        if out ~= nil then
          out:write(s)
          out:close()
          os.rename(ovr .. ".new", ovr)
          pkg.print_msg("NextBSD-server: serverd now starts this computer's jails and points its crash dumps; it starts at the next boot")
        end
      end
    end
  end
end
LUA
{
  echo "deps: {"
  echo "  NextBSD-freebsd-compat: { origin: \"nextbsd/NextBSD-freebsd-compat\", version: \"${VER}\" }"
  echo "  NextBSD-bootloader: { origin: \"nextbsd/NextBSD-bootloader\", version: \"${VER}\" }"
  echo "  NextBSD-overlays: { origin: \"nextbsd/NextBSD-overlays\", version: \"${VER}\" }"
  echo "  NextBSD-kernel: { origin: \"nextbsd/NextBSD-kernel\", version: \"${VER}\" }"
  echo "  NextBSD-userland: { origin: \"nextbsd/NextBSD-userland\", version: \"${VER}\" }"
  echo "  NextBSD-contrib: { origin: \"nextbsd/NextBSD-contrib\", version: \"${VER}\" }"
  echo "  pkg: { origin: \"nextbsd/pkg\", version: \"${PKGVER}\" }"
  [ "$HAVE_KEXTS" = 1 ] && echo "  NextBSD-kernel-extensions-graphics: { origin: \"nextbsd/NextBSD-kernel-extensions-graphics\", version: \"${VER}\" }"
  echo "  NextBSD-kernel-extensions: { origin: \"nextbsd/NextBSD-kernel-extensions\", version: \"${VER}\" }"
  [ "$HAVE_NVIDIA" = 1 ] && echo "  NextBSD-kernel-extensions-nvidia: { origin: \"nextbsd/NextBSD-kernel-extensions-nvidia\", version: \"${VER}\" }"
  [ "$HAVE_AUDIO" = 1 ] && echo "  NextBSD-kernel-extensions-audio: { origin: \"nextbsd/NextBSD-kernel-extensions-audio\", version: \"${VER}\" }"
  echo "}"
} | metapkg NextBSD-server "NextBSD server" \
      "Installs the NextBSD ${ARCH} server system, snapshot ${VER}: base, boot loader, kernel, kernel extensions, userland, contrib and pkg." \
      yes "$SERVERMETA" stage/server
echo "=== NextBSD-server: SystemVersion.plist ==="
$NBPKG query -F out/repo/NextBSD-server-"${VER}".pkg '%n %v: %Fp'

# --- 14b. NextBSD-everything (transitional, empty; nextbsd/nextbsd#680) ---
# Machines installed before #680 have NextBSD-everything. Its new version has
# no files and depends only on NextBSD-server, at the same snapshot version,
# so `pkg upgrade` upgrades it and installs NextBSD-server in one
# transaction, and every package the old one depended on stays: NextBSD-server
# depends on each of them. SystemVersion.plist moves from NextBSD-everything
# to NextBSD-server in that transaction: pkg finds the new NextBSD-server
# conflicting with the installed NextBSD-everything on it and splits the
# upgrade, deinstalling the old NextBSD-everything first, then installing
# NextBSD-server (whose post-install script rewrites /etc/os-release) and
# the empty NextBSD-everything last, so the plist is never deleted after
# NextBSD-server wrote it. install-test.sh upgrades from the published repo
# to check this on every run.
#
# It is not vital, as the README's retiring a vital package asks, so a user
# can `pkg delete NextBSD-everything` now; NextBSD-server and everything under
# it stay vital (pkg marks NextBSD-server automatic on an upgraded machine,
# and pkg autoremove leaves vital packages). After the transition it is
# dropped from the repo.
EVERYTHINGMETA=$(mktemp -d /tmp/everything-meta.XXXXXX)
deps NextBSD-server | metapkg NextBSD-everything "NextBSD (transitional)" \
  "Transitional package: NextBSD-everything is now NextBSD-server, which this installs. It has no files and will be removed." \
  no "$EVERYTHINGMETA" ""

# --- 14c. NextBSD-desktop-apps and NextBSD-desktop (nextbsd/nextbsd#676) ---
# nextbsd-desktop (nextbsd/nextbsd#675) cross-builds the whole desktop
# against nextbsd-gnustep's SDK and publishes nextbsd-desktop-<arch>.tar.gz,
# rooted at /:
#   /System/Library/CoreServices  WindowServer, loginwindow, Workspace, the
#                                 Dock, ScreenCaptureAgent
#   /System/Applications          Terminal, Software, Update, Installer,
#                                 XLibre (Xnextbsd); the settings apps in
#                                 its Preferences folder
#   /System/Library               InnerSpace, DockExtras, the theme, fonts,
#                                 the nextbsd GNUstep backend bundle, Tools,
#                                 the WindowServer LaunchDaemon (Disabled)
#                                 and ScreenCaptureAgent LaunchAgent, and
#                                 Preferences/org.nextbsd.WindowServer.plist,
#                                 and (nextbsd-desktop#2) the desktop's
#                                 system-wide GNUstep defaults in
#                                 Preferences/GlobalDefaults (GSTheme
#                                 NextBSD ...; plain package files)
#   /usr                          libWindowServerClient (lib, headers, .pc),
#                                 the WindowServer tools in
#                                 /usr/libexec/WindowServer
#   /etc/pam.d/loginwindow        loginwindow's PAM service, in builds
#                                 before nextbsd-desktop#2 (not packaged)
# None of these paths is shipped by another NextBSD package
# (check-ownership.sh still checks every run). It is packaged as
# NextBSD-desktop-apps; NextBSD-desktop is the meta-package the Desktop
# Preview images install: NextBSD-server, NextBSD-gnustep,
# NextBSD-desktop-apps and NextBSD-toolchain (Software.app builds apps from
# source: git clone, then gmake with clang against GNUstep's Makefiles). Until nextbsd-desktop publishes, the workflow finds
# no artifact and neither package is built.
#
# Dependencies are the artifact's ELF NEEDED entries: the compat base; the
# userland (CoreFoundation, IOKit, SystemConfiguration, liblaunch,
# libnotify, libdispatch, the blocks runtime); displayserver-support (libdrm,
# libinput, libudev, libxkbcommon, pixman, freetype, fontconfig); xlibs;
# mesa (EGL, GLESv2, gbm) and mesa-x11 (libGL); xlibre (libepoxy, for
# XLibre.app's Xnextbsd); gnustep-support (cairo, png, jpeg);
# printing-support (libcups); NextBSD-gnustep (libobjc, gnustep-base,
# gnustep-gui).
#
# Configuration, as the rest of NextBSD handles it:
#   - /etc/pam.d/loginwindow, loginwindow's PAM service, is nextbsd-overlays':
#     NextBSD-overlays adds it where it is missing. The artifact's /etc is
#     never packaged.
#   - /System/Library/Preferences/org.nextbsd.WindowServer.plist is under
#     /System, which packages own, but it holds the WindowServer's
#     system-wide settings (keyboard layout, touchpad) for the admin to
#     edit, so it is an @config file: an upgrade keeps a local change.
#   - /System/Library/Preferences/GlobalDefaults/*.plist (GSTheme NextBSD,
#     ...) are plain package files that update with the desktop: libs-base
#     merges them below each user's NSGlobalDomain, so users override them
#     in their own defaults, and an admin with a GlobalDefaults.plist beside
#     them (merged after the folder).
#
# Booting into the desktop, as pkgdemon/nextbsd-gnustep's
# enable-loginwindow.sh does it: WindowServer's LaunchDaemon ships Disabled
# and is enabled in launchd's overrides database (what `launchctl load -w`
# records); loginwindow's LaunchDaemon plist ships in loginwindow.app and
# goes into /System/Library/LaunchDaemons, where an org.nextbsd.loginwindow
# job tells getty to leave ttyv0 to the graphical login. Here the plist
# goes into /System/Library/LaunchDaemons at packaging time, as a package
# file, so pkg upgrades it and pkg delete removes it with nothing deleted by
# a script. The post-install script then enables both jobs in the overrides
# database (/var/db/launchd.db/com.apple.launchd/overrides.plist) on a first
# install only, not on upgrades, so an admin who turned the graphical login
# off (`launchctl unload -w` on both plists, which disable-loginwindow.sh
# does) keeps it off. The pre-deinstall script takes the two entries out
# again when the package is really removed. Neither script runs launchctl:
# starting the WindowServer would take the console from the terminal pkg
# runs in, so the change takes effect at the next boot (`pkg install
# NextBSD-desktop` and a reboot). Both are Lua, which pkg runs in-process
# against the install root, so they work under `pkg -r` for an image too.
if [ -f "art/nextbsd-desktop-${ARCH}.tar.gz" ]; then
  mkdir -p stage/desktop
  # Everything but /etc ...
  tar -C stage/desktop --exclude ./etc --exclude './etc/*' -xzf "art/nextbsd-desktop-${ARCH}.tar.gz"
  [ ! -e stage/desktop/etc ] || { echo "ERROR: /etc from nextbsd-desktop was not left out of the package" >&2; exit 1; }
  LWRES=stage/desktop/System/Library/CoreServices/loginwindow.app/Resources
  for f in "$LWRES/org.nextbsd.loginwindow.plist" \
           stage/desktop/System/Library/LaunchDaemons/org.nextbsd.WindowServer.plist \
           stage/desktop/System/Library/Preferences/org.nextbsd.WindowServer.plist; do
    [ -f "$f" ] || { echo "ERROR: nextbsd-desktop's artifact has no ${f#stage/desktop}" >&2; exit 1; }
  done
  cp "$LWRES/org.nextbsd.loginwindow.plist" stage/desktop/System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist
  chown 0:0 stage/desktop/System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist
  chmod 0644 stage/desktop/System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist
  DESKTOPAPPSMETA=$(mktemp -d /tmp/desktop-apps-meta.XXXXXX)

  cat > "$DESKTOPAPPSMETA/pkg-post-install.lua" <<'LUA'
-- NextBSD-desktop-apps post-install (nextbsd/nextbsd#676).
local function exists(p) return pkg.stat(p) ~= nil end
local function mkdirp(d)
  if not exists(d) then
    pkg.exec({"/bin/mkdir", "-p", pkg_rootdir .. d})
  end
end

-- Boot into the graphical login: enable org.nextbsd.WindowServer and
--    org.nextbsd.loginwindow in launchd's overrides database, as
--    `launchctl load -w` does, and disable org.nextbsd.getty.screen, the
--    text login on the screen, as `launchctl unload -w` does: on a desktop
--    the screen belongs to the graphical login, as a Mac's console getty
--    is off. A getty started on ttyv0 while WindowServer holds it revoke()s
--    the VT under it (nextbsd/nextbsd#1114). org.nextbsd.getty, the serial
--    console login (CI's, a server's), is left alone. First install only:
--    an upgrade keeps what the admin chose.
if pkg_upgrade then
  return
end
local dir = "/var/db/launchd.db/com.apple.launchd"
local ovr = dir .. "/overrides.plist"
local s = nil
local f = io.open(ovr, "r")
if f ~= nil then
  s = f:read("*a")
  f:close()
end
if s == nil or not s:find("<dict", 1, true) then
  s = '<?xml version="1.0" encoding="UTF-8"?>\n' ..
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n' ..
      '<plist version="1.0">\n<dict>\n</dict>\n</plist>\n'
end
if s:sub(1, 6) == "bplist" then
  pkg.print_msg("NextBSD-desktop-apps: " .. ovr .. " is a binary property list; enable the desktop with " ..
                "launchctl load -w /System/Library/LaunchDaemons/org.nextbsd.WindowServer.plist " ..
                "/System/Library/LaunchDaemons/org.nextbsd.loginwindow.plist")
  return
end
s = s:gsub("<dict/>", "<dict>\n</dict>", 1)
local function set_disabled(s, label, v)
  local k = "<key>" .. label .. "</key>"
  local _, j = s:find(k, 1, true)
  if j ~= nil then
    local ds, de = s:find("<dict>.-</dict>", j + 1)
    if ds ~= nil then
      local d = s:sub(ds, de)
      local nd, n = d:gsub("(<key>Disabled</key>%s*)<%a+/>", "%1<" .. v .. "/>")
      if n == 0 then
        nd = d:sub(1, -8) .. "\t<key>Disabled</key>\n\t\t<" .. v .. "/>\n\t</dict>"
      end
      return s:sub(1, ds - 1) .. nd .. s:sub(de + 1)
    end
  end
  -- A new entry before the end of the top-level dict (its last </dict>).
  local last, p = nil, 1
  while true do
    local a = s:find("</dict>", p, true)
    if a == nil then break end
    last, p = a, a + 1
  end
  return s:sub(1, last - 1) .. "\t" .. k .. "\n\t<dict>\n\t\t<key>Disabled</key>\n\t\t<" .. v .. "/>\n\t</dict>\n" .. s:sub(last)
end
s = set_disabled(s, "org.nextbsd.WindowServer", "false")
s = set_disabled(s, "org.nextbsd.loginwindow", "false")
s = set_disabled(s, "org.nextbsd.getty.screen", "true")
mkdirp(dir)
local out = io.open(ovr .. ".new", "w")
if out == nil then
  pkg.print_msg("NextBSD-desktop-apps: cannot write " .. ovr .. "; the graphical login is not enabled")
  return
end
out:write(s)
out:close()
os.rename(ovr .. ".new", ovr)
pkg.print_msg("NextBSD-desktop-apps: the graphical login starts at the next boot")
LUA
  cat > "$DESKTOPAPPSMETA/pkg-pre-deinstall.lua" <<'LUA'
-- NextBSD-desktop-apps pre-deinstall (nextbsd/nextbsd#676): take
-- org.nextbsd.WindowServer, org.nextbsd.loginwindow and
-- org.nextbsd.getty.screen out of launchd's overrides database again. Not
-- on an upgrade. Their plists go with the package, and the screen getty's
-- own plist enables it, so getty has ttyv0 back at the next boot. /etc/pam.d/loginwindow
-- stays: it is the admin's.
if pkg_upgrade then
  return
end
local ovr = "/var/db/launchd.db/com.apple.launchd/overrides.plist"
local f = io.open(ovr, "r")
if f == nil then
  return
end
local s = f:read("*a")
f:close()
if s:sub(1, 6) == "bplist" then
  return
end
local function drop(s, label)
  local i, j = s:find("<key>" .. label .. "</key>", 1, true)
  if i == nil then return s end
  local ds, de = s:find("<dict>.-</dict>", j + 1)
  if ds == nil then return s end
  while i > 1 and s:sub(i - 1, i - 1):match("[ \t]") do i = i - 1 end
  if s:sub(de + 1, de + 1) == "\n" then de = de + 1 end
  return s:sub(1, i - 1) .. s:sub(de + 1)
end
local n = drop(drop(drop(s, "org.nextbsd.WindowServer"), "org.nextbsd.loginwindow"),
               "org.nextbsd.getty.screen")
if n ~= s then
  local out = io.open(ovr .. ".new", "w")
  if out ~= nil then
    out:write(n)
    out:close()
    os.rename(ovr .. ".new", ovr)
  end
end
pkg.print_msg("NextBSD-desktop-apps: the text console comes back at the next boot")
LUA
  _mconfig=/System/Library/Preferences/org.nextbsd.WindowServer.plist
  _mscripts=$DESKTOPAPPSMETA
  mkpkg NextBSD-desktop-apps stage/desktop "NextBSD desktop apps" \
    "$(deps NextBSD-freebsd-compat NextBSD-userland NextBSD-displayserver-support NextBSD-xlibs \
            NextBSD-mesa NextBSD-mesa-x11 NextBSD-xlibre NextBSD-gnustep-support NextBSD-printing-support \
            NextBSD-gnustep NextBSD-bootloader-splash)"
  _mconfig= _mscripts=
  DESKTOPMETA=$(mktemp -d /tmp/desktop-meta.XXXXXX)
  deps NextBSD-server NextBSD-gnustep NextBSD-desktop-apps NextBSD-toolchain | metapkg NextBSD-desktop "NextBSD desktop" \
    "Installs the NextBSD ${ARCH} desktop, snapshot ${VER}: NextBSD-server, GNUstep, the desktop apps and the developer toolchain Software.app builds with (Browser and WebKit come from Software.app)." \
    yes "$DESKTOPMETA" ""
else
  echo "=== no art/nextbsd-desktop-${ARCH}.tar.gz (nextbsd-desktop has not published) — skipping NextBSD-desktop-apps and NextBSD-desktop ==="
fi

# --- Layer A (nextbsd#370): fail if any two component packages co-own a path,
#     BEFORE cataloging/publishing. Fast + deterministic; names the culprit. ---
sh scripts/check-ownership.sh

# Log each package's abi, osversion, vital flag and NextBSD origin stamp (see
# NBMARK and mkpkg).
echo "=== abi / FreeBSD_version / vital / org.nextbsd.origin ==="
for f in out/repo/*.pkg; do
  $NBPKG query -F "$f" '%n abi=%q vital=%V' | tr '\n' ' '
  $NBPKG query -F "$f" '%At=%Av' | grep '^FreeBSD_version=' | tr '\n' ' ' || true
  $NBPKG query -F "$f" '%At=%Av' | grep '^org\.nextbsd\.origin=' || echo "(no org.nextbsd.origin)"
done

# --- catalog the flat repo ---
echo "=== packages (${ARCH}) ==="; ls -lh out/repo/*.pkg
$NBPKG repo out/repo
echo "=== flat repo catalog ==="; ls -lh out/repo

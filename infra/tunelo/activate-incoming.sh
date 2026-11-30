#!/bin/bash
# Activates a tunelo-server release uploaded to /var/www/tunelo/ci-incoming/<release-id> (by CI as `tunelo-deploy`, or
# by infra/tunelo/deploy.sh). Installed as root at /usr/local/sbin/tunelo-activate-incoming by infra/tunelo/setup-server.sh;
# `tunelo-deploy` may run only this command through sudo (infra/tunelo/setup-deploy-user.sh).
#   tunelo-activate-incoming <release-id>
# One activation at a time (flock). The upload is copied (read as `tunelo-deploy`) into a fresh root-only directory
# under /var/www/tunelo/staging and the upload itself removed; the copy is rejected if it holds links or special files
# or misses a part, and only the copy is ever changed, compared or activated. A release whose files equal the running
# one is dropped without a restart, so a push that only changes Localman does not drop every tunnel. Otherwise:
# production dependencies are installed as the user `tunelo` (never as root) in a scratch directory of that user, from
# the shipped pnpm-lock.yaml (--frozen-lockfile) when the release carries one, and only node_modules comes back: root
# extracts it into an empty directory of its own, checks it (a real directory, no special files, no hard links, no
# symbolic link out of it) and moves it alone into the root-owned copy; the copy
# becomes releases/<id>, `current` points to it, pm2 recreates `tunelo` from the installed
# /var/www/tunelo/infra/ecosystem.config.cjs (it runs as `tunelo`), and /health must answer within 20 s; on failure the
# previous release comes back. /var/www/tunelo/.env stays outside the releases. Keeps the 5 newest releases.
# The release never changes the host: the pm2 ecosystem, the user `tunelo`, its Node copy and this script itself are
# installed only by infra/tunelo/setup-server.sh from an admin login (infra/tunelo/deploy.sh --setup-only). A release
# whose ecosystem.config.cjs or activate-incoming.sh differs from the installed one gets a warning, and its code is
# activated anyway.
set -euo pipefail
umask 022
# The deploy and app users' tar runs from here; root's own working directory may be closed to them.
cd /
ROOT=/var/www/tunelo
APP_USER=tunelo
DEPLOY_USER=tunelo-deploy
ECOSYSTEM="$ROOT/infra/ecosystem.config.cjs"
SHARED_NODE_BIN=/opt/node22/bin
PNPM_VERSION=11.9.0
SETUP_HINT="run infra/tunelo/deploy.sh --setup-only from an admin machine"
# The upload and node_modules are each read as one tar stream: larger or slower than this and the release is refused.
MAX_STREAM_BYTES=$((2 * 1024 * 1024 * 1024))
COPY_TIMEOUT=600
INSTALL_TIMEOUT=900
ID="${1:?usage: tunelo-activate-incoming <release-id>}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{12}$ ]] || { echo "bad release id" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

# One activation at a time: a CI deploy and a manual release from a dev machine may meet.
exec 9>/run/tunelo-activate.lock
flock -w 600 9 || { echo "another activation still holds /run/tunelo-activate.lock" >&2; exit 1; }

# Every path root works under starts at a directory only root can change.
[ -d "$ROOT" ] && [ ! -L "$ROOT" ] || { echo "$ROOT is not a directory: $SETUP_HINT" >&2; exit 1; }
chown root:root "$ROOT"
chmod 755 "$ROOT"

# sudo keeps only the secure path; pm2 lives in /usr/local/bin.
export PATH="/usr/local/bin:$PATH"

# What only the admin setup installs must already be there.
id "$APP_USER" >/dev/null 2>&1 || { echo "no system user $APP_USER: $SETUP_HINT" >&2; exit 1; }
[ -s "$ECOSYSTEM" ] || { echo "no $ECOSYSTEM: $SETUP_HINT" >&2; exit 1; }
[ -x "$ROOT/runtime/node" ] || { echo "no $ROOT/runtime/node: $SETUP_HINT" >&2; exit 1; }
[ -x "$SHARED_NODE_BIN/npx" ] || { echo "no $SHARED_NODE_BIN/npx to install the dependencies with" >&2; exit 1; }

SRC="$ROOT/ci-incoming/$ID"
STAGE="$ROOT/staging"
DST="$ROOT/releases/$ID"
[ ! -e "$DST" ] || { echo "release $ID already exists" >&2; exit 2; }
[ -d "$SRC" ] && [ ! -L "$SRC" ] || { echo "incoming release $ID missing" >&2; exit 2; }

# The upload is copied, never moved: a process of the deploy user could keep a working directory or an open
# directory inside a moved tree and swap a file for a symlink while root works on it. Its tar reads the upload with
# that user's rights (hard links stored as plain files); root only extracts, at most MAX_STREAM_BYTES within
# COPY_TIMEOUT, into a directory of its own that nobody else can enter. GNU tar creates a symlink whose target is
# absolute or climbs with '..' only after the last member, so no member is written through one; but the links it
# creates (symbolic, or hard links made through such a symlink) may still point outside the copy, so any link is
# refused before root changes a mode or reads a file of the copy.
install -d -m 700 -o root -g root "$STAGE"
NEW="$(mktemp -d "$STAGE/$ID.XXXXXXXX")"
scratch=""
modules_in=""
cleanup() {
	rm -rf "$NEW"
	if [ -n "$scratch" ]; then rm -rf "$scratch"; fi
	if [ -n "$modules_in" ]; then rm -rf "$modules_in"; fi
}
trap cleanup EXIT
reject() {
	echo "incoming release $ID $1" >&2
	exit 2
}
if ! timeout -k 10 "$COPY_TIMEOUT" runuser -u "$DEPLOY_USER" -- tar -C "$SRC" --hard-dereference -cf - . 9>&- |
	head -c "$MAX_STREAM_BYTES" |
	timeout -k 10 "$COPY_TIMEOUT" tar -C "$NEW" -xf - --no-same-owner --no-same-permissions --no-overwrite-dir; then
	rm -rf -- "$SRC"
	reject "could not be copied (tar failed, or over $MAX_STREAM_BYTES bytes or ${COPY_TIMEOUT}s)"
fi
rm -rf -- "$SRC"
[ -z "$(find "$NEW" \( \( ! -type f ! -type d \) -o \( ! -type d -links +1 \) \) -print -quit)" ] ||
	reject "has links or special files"
for part in server.mjs package.json static; do
	[ -e "$NEW/$part" ] || reject "has no $part"
done
# Dependencies come only from the install below.
rm -rf "${NEW:?}/node_modules"
chmod -R u=rwX,go=rX,ug-s "$NEW"

# Same files as the running release: nothing to restart. A shipped pnpm-lock.yaml counts (it pins what gets
# installed); pnpm-workspace.yaml is this script's own and written below.
digest() { (cd "$1" && find . -type f ! -path './node_modules/*' ! -name package-lock.json ! -name pnpm-workspace.yaml -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }
prev="$(readlink -f "$ROOT/current" 2>/dev/null || true)"
if [ -n "$prev" ] && [ -d "$prev" ] && [ "$(digest "$prev")" = "$(digest "$NEW")" ]; then
	echo "release $ID has the same files as $(basename "$prev"): nothing to activate"
	exit 0
fi

# Host files come only from the admin setup: the copies a release carries are compared, never installed.
host_drift=0
if [ -f "$NEW/ecosystem.config.cjs" ] && ! cmp -s "$NEW/ecosystem.config.cjs" "$ECOSYSTEM"; then
	echo "warning: the release's ecosystem.config.cjs differs from the installed $ECOSYSTEM (not installed)" >&2
	host_drift=1
fi
if [ -f "$NEW/activate-incoming.sh" ] && ! cmp -s "$NEW/activate-incoming.sh" "$0"; then
	echo "warning: the release's activate-incoming.sh differs from the installed $0 (not installed)" >&2
	host_drift=1
fi
if [ "$host_drift" = 1 ]; then echo "warning: $SETUP_HINT to install them" >&2; fi

echo "== production dependencies (as $APP_USER, never as root)"
# Install scripts of the dependencies run as the app user, which runs this code anyway, in a scratch directory of that
# user (never in the release, which stays root's). `node` is the server's runtime copy; npx comes from /opt/node22,
# which every user can read (root's nvm tree cannot be). systemd-run puts the install in its own unit: every process it
# leaves behind is killed when it ends, and it gets a private /tmp. pnpm 11 runs no dependency build script unless
# allowed: bcrypt (native) is the one the server needs. The list is this script's, written into root's copy only.
printf 'allowBuilds:\n  bcrypt: true\n' >"$NEW/pnpm-workspace.yaml"
chmod 644 "$NEW/pnpm-workspace.yaml"
# Versions come from the shipped lockfile when there is one; without it pnpm resolves them at install time.
if [ -s "$NEW/pnpm-lock.yaml" ]; then
	lockfile_mode=--frozen-lockfile
else
	lockfile_mode=--no-frozen-lockfile
	echo "warning: release $ID ships no pnpm-lock.yaml: dependency versions are resolved at install time, not pinned" >&2
fi
scratch="$(mktemp -d "$ROOT/.install.XXXXXXXX")"
chown "$APP_USER:$APP_USER" "$scratch"
runuser -u "$APP_USER" -- mkdir "$scratch/app" "$scratch/home" 9>&-
tar -C "$NEW" -cf - . | runuser -u "$APP_USER" -- tar -C "$scratch/app" -xf - 9>&- ||
	reject "could not be copied to the scratch directory of $APP_USER"
systemd-run --quiet --wait --pipe --collect --uid="$APP_USER" --gid="$APP_USER" -p PrivateTmp=yes \
	-p RuntimeMaxSec="$INSTALL_TIMEOUT" --working-directory="$scratch/app" -E CI=true -E HOME="$scratch/home" -E npm_config_cache="$scratch/home/npm" \
	-E PATH="$ROOT/runtime:$SHARED_NODE_BIN:/usr/bin:/bin" \
	-- "$SHARED_NODE_BIN/npx" --yes "pnpm@$PNPM_VERSION" install --prod "$lockfile_mode" --reporter=silent \
	</dev/null 9>&- || reject "production dependencies failed to install"
# Only node_modules comes back. The app user's tar reads it (hard links stored as plain files); the stream is the app
# user's to shape, so root extracts it, at most MAX_STREAM_BYTES within COPY_TIMEOUT, into an empty directory of its
# own and not into the copy: a member such as a link `node_modules -> .` can then only write into that directory.
# Only a real node_modules directory found there, with no special file, no hard link (one made through a symlink may
# point anywhere) and no symbolic link resolving outside it, is moved into the copy, and only then is a mode changed.
modules_in="$(mktemp -d "$STAGE/modules.XXXXXXXX")"
timeout -k 10 "$COPY_TIMEOUT" runuser -u "$APP_USER" -- tar -C "$scratch/app" --hard-dereference -cf - node_modules 9>&- |
	head -c "$MAX_STREAM_BYTES" |
	timeout -k 10 "$COPY_TIMEOUT" tar -C "$modules_in" -xf - --no-same-owner --no-same-permissions --no-overwrite-dir ||
	reject "node_modules could not be copied back (tar failed, or over $MAX_STREAM_BYTES bytes or ${COPY_TIMEOUT}s)"
rm -rf "$scratch"
scratch=""
[ -d "$modules_in/node_modules" ] && [ ! -L "$modules_in/node_modules" ] ||
	reject "got no node_modules directory from the install"
[ -z "$(find "$modules_in/node_modules" \( \( ! -type f ! -type d ! -type l \) -o \( ! -type d -links +1 \) \) -print -quit)" ] ||
	reject "got special files or hard links in node_modules"
# Every link in node_modules must resolve inside it (pnpm links packages within node_modules).
modules="$(realpath -e -- "$modules_in/node_modules")" || reject "node_modules does not resolve"
resolved="$(find "$modules" -type l -print0 | xargs -0 -r realpath -zm -- | tr '\0' '\n')" ||
	reject "has a link in node_modules that does not resolve"
awk -v d="$modules" '$0 != "" && index($0, d "/") != 1 && $0 != d { bad = 1 } END { exit bad }' <<<"$resolved" ||
	reject "has a link out of node_modules"
mv -T "$modules_in/node_modules" "$NEW/node_modules"
rm -rf "$modules_in"
modules_in=""
chmod -R u=rwX,go=rX,ug-s "$NEW/node_modules"
# Nothing goes live that is not root's, closed to others and free of setuid/setgid bits (a link has no mode of its own).
[ -z "$(find "$NEW" \( ! -user root -o ! -group root -o \( ! -type l -perm /022 \) -o -perm /6000 \) -print -quit)" ] ||
	reject "is not root-owned, closed to others and free of setuid/setgid bits after the install"
mkdir -p "$ROOT/releases"
mv "$NEW" "$DST"

healthy() {
	for _ in $(seq 1 20); do
		curl -fsS --max-time 3 http://127.0.0.1:3001/health >/dev/null && return 0
		sleep 1
	done
	return 1
}
# pm2 may start its daemon here; it must not inherit the lock (fd 9) or the lock would outlive this run.
start_from() {
	pm2 delete tunelo >/dev/null 2>&1 9>&- || true
	pm2 start "$1" --update-env 9>&- && pm2 save 9>&-
}

echo "== switch to $ID"
ln -sfn "$DST" "$ROOT/current.next"
mv -T "$ROOT/current.next" "$ROOT/current"
if start_from "$ECOSYSTEM" && healthy; then
	echo "health ok: tunelo-server now runs $ID"
	ls -1dt "$ROOT"/releases/*/ | tail -n +6 | xargs -r rm -rf
	exit 0
fi

pm2 logs tunelo --lines 40 --nostream 9>&- || true
# pm2 only ever starts tunelo from the installed ecosystem; with no previous release there is nothing to go back to.
if [ -n "$prev" ] && [ -d "$prev" ]; then
	echo "release $ID failed: switching back to $(basename "$prev")" >&2
	ln -sfn "$prev" "$ROOT/current.next"
	mv -T "$ROOT/current.next" "$ROOT/current"
	start_from "$ECOSYSTEM" || true
	if healthy; then echo "previous version is back and healthy" >&2; else echo "previous version is not healthy either" >&2; fi
else
	echo "release $ID failed and there is no previous release to go back to" >&2
fi
exit 1

#!/bin/bash
# Activates a Localman release uploaded to /opt/localman/ci-incoming/<release-id> (by CI as `localman-deploy`, or by
# infra/localman/deploy.sh). Installed as root at /usr/local/sbin/localman-activate-incoming; `localman-deploy` may run
# only this command through sudo (infra/localman/setup-deploy-user.sh).
#   localman-activate-incoming <release-id>
# One activation at a time (flock). The upload is copied (read as `localman-deploy`) into a fresh root-only directory
# and the upload itself removed; the copy is rejected if it holds links or special files or misses a part, and only
# the copy is ever changed, compared or activated. Its nginx/ is replaced by one built from the installed /opt/localman/infra/nginx,
# with only the CSP hashes of this build's inline scripts (computed here from web/*.html, each one checked to be a
# plain 'sha256-…' source) and the server's public IPv4 (/opt/localman/server-public-ip) filled in. The rest becomes
# releases/<id>, then the installed activate-release.sh installs, switches, checks health and rolls back on failure.
# The release never changes the host: the server scripts in /opt/localman/infra (activate-release.sh, switch-release.sh,
# setup-server.sh, ecosystem.config.cjs, the nginx sources) and this script itself are installed only by
# `infra/localman/deploy.sh --infra-only` (or a full deploy.sh) from an admin login. A release whose infra/ differs
# from the installed one gets a warning, and its code is activated anyway with the installed scripts.
set -euo pipefail
umask 022
# The deploy user's tar runs from here; root's own working directory may be closed to it.
cd /
APP_DIR=/opt/localman
DEPLOY_USER=localman-deploy
INFRA="$APP_DIR/infra"
SERVER_IP_FILE="$APP_DIR/server-public-ip"
NODE="$APP_DIR/runtime/node"
SETUP_HINT="run infra/localman/deploy.sh --infra-only from an admin machine"
# The upload is read as one tar stream: larger or slower than this and it is refused.
MAX_STREAM_BYTES=$((2 * 1024 * 1024 * 1024))
COPY_TIMEOUT=600
ID="${1:?usage: localman-activate-incoming <release-id>}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{12}$ ]] || { echo "bad release id" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

# One activation at a time: a CI deploy and a manual release from a dev machine may meet.
exec 9>/run/localman-activate.lock
flock -w 600 9 || { echo "another activation still holds /run/localman-activate.lock" >&2; exit 1; }

# Every path root works under starts at a directory only root can change.
[ -d "$APP_DIR" ] && [ ! -L "$APP_DIR" ] || { echo "$APP_DIR is not a directory: $SETUP_HINT" >&2; exit 1; }
chown root:root "$APP_DIR"
chmod 755 "$APP_DIR"

# sudo keeps only the secure path; pm2 lives in /usr/local/bin (activate-release.sh loads Node from root's nvm).
export PATH="/usr/local/bin:$PATH"

# What only the admin path installs must already be there.
for f in activate-release.sh switch-release.sh setup-server.sh csp-hashes.mjs nginx/localman-http.conf \
	nginx/localman.hoandat.com.conf nginx/localman-app.inc; do
	[ -s "$INFRA/$f" ] || { echo "no $INFRA/$f: $SETUP_HINT" >&2; exit 1; }
done
[ -s "$SERVER_IP_FILE" ] || { echo "no $SERVER_IP_FILE: $SETUP_HINT" >&2; exit 1; }
SERVER_PUBLIC_IP="$(head -n 1 "$SERVER_IP_FILE")"
[[ "$SERVER_PUBLIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "$SERVER_IP_FILE holds no IPv4 address: $SETUP_HINT" >&2; exit 1; }
[ -x "$NODE" ] || { echo "no $NODE: run $INFRA/setup-server.sh as root" >&2; exit 1; }

SRC="$APP_DIR/ci-incoming/$ID"
STAGE="$APP_DIR/staging"
DST="$APP_DIR/releases/$ID"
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
trap 'rm -rf "$NEW"' EXIT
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
for part in api/main.mjs api/package.json api/pnpm-lock.yaml web/index.html; do
	[ -s "$NEW/$part" ] || reject "has no $part"
done
chmod -R u=rwX,go=rX,ug-s "$NEW"
printf '%s\n' "$ID" >"$NEW/web/RELEASE"

# Host files come only from the admin path: the release's server scripts are compared, never installed.
if [ -d "$NEW/infra" ] && ! diff -rq "$NEW/infra" "$INFRA" >/dev/null 2>&1; then
	echo "warning: the release's infra/ differs from the installed $INFRA (not installed; the installed scripts run):" >&2
	diff -rq "$NEW/infra" "$INFRA" 2>&1 | sed "s|$NEW/||" | head -n 20 >&2 || true
	echo "warning: $SETUP_HINT to install them" >&2
fi
rm -rf "${NEW:?}/infra"

# nginx of this release: the installed sources, with the CSP hashes of this build's inline scripts. csp-hashes.mjs
# (installed) only reads the HTML; every source it prints must be a plain 'sha256-<base64>', so the upload cannot
# put anything else into the nginx config.
hashes="$("$NODE" "$INFRA/csp-hashes.mjs" "$NEW"/web/*.html 9>&-)" || reject "web/*.html: no CSP hashes"
HASH_RE="'sha256-[A-Za-z0-9+/]{43}='"
[[ "$hashes" =~ ^$HASH_RE(\ $HASH_RE){0,31}$ ]] || reject "web/*.html: unexpected CSP hash output"
rm -rf "${NEW:?}/nginx"
install -d -m 755 "$NEW/nginx"
install -m 644 "$INFRA/nginx/localman-http.conf" "$INFRA/nginx/localman-app.inc" "$NEW/nginx/"
# Base64 hashes never contain '|' or '&'.
sed -e "s|__CSP_SCRIPT_HASHES__|$hashes|" -e "s|__SERVER_PUBLIC_IP__|$SERVER_PUBLIC_IP|" \
	"$INFRA/nginx/localman.hoandat.com.conf" >"$NEW/nginx/localman.hoandat.com.conf"
chmod 644 "$NEW/nginx/localman.hoandat.com.conf"
if grep -Eq '__CSP_SCRIPT_HASHES__|__SERVER_PUBLIC_IP__' "$NEW/nginx/localman.hoandat.com.conf"; then
	reject "nginx: placeholder left in localman.hoandat.com.conf"
fi
# Everything root's and writable by root only, or nothing goes live.
[ -z "$(find "$NEW" \( ! -user root -o ! -group root -o -perm /022 -o -perm /6000 \) -print -quit)" ] ||
	reject "is not root-owned, closed to others and free of setuid/setgid bits after the copy"

mkdir -p "$APP_DIR/releases"
mv "$NEW" "$DST"
trap - EXIT

# pm2 may start its daemon here; it must not inherit the lock (fd 9) or the lock would outlive this run.
bash "$INFRA/activate-release.sh" "$ID" 9>&-

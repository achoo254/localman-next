#!/bin/bash
# Activates a tunelo-server release uploaded to /var/www/tunelo/ci-incoming/<release-id> (by CI as `tunelo-deploy`, or
# by infra/tunelo/deploy.sh). Installed as root at /usr/local/sbin/tunelo-activate-incoming by infra/tunelo/setup-server.sh;
# `tunelo-deploy` may run only this command through sudo (infra/tunelo/setup-deploy-user.sh).
#   tunelo-activate-incoming <release-id>
# One activation at a time (flock). The upload moves to a root-owned releases/<id> (rejected if it holds links or
# special files or misses a part). A release whose files equal the running one is dropped without a restart, so a
# push that only changes Localman does not drop every tunnel. Otherwise: production dependencies (installed as the
# user `tunelo`, never as root), `current` points to the new release, pm2 recreates `tunelo` from the installed
# /var/www/tunelo/infra/ecosystem.config.cjs (it runs as `tunelo`), and /health must answer within 20 s; on failure the
# previous release (or, before the first release, the old in-place files in /var/www/tunelo) comes back. /var/www/tunelo/.env stays outside the releases. Keeps the 5 newest releases.
# The release never changes the host: the pm2 ecosystem, the user `tunelo`, its Node copy and this script itself are
# installed only by infra/tunelo/setup-server.sh from an admin login (infra/tunelo/deploy.sh --setup-only). A release
# whose ecosystem.config.cjs or activate-incoming.sh differs from the installed one gets a warning, and its code is
# activated anyway.
set -euo pipefail
ROOT=/var/www/tunelo
APP_USER=tunelo
ECOSYSTEM="$ROOT/infra/ecosystem.config.cjs"
SHARED_NODE_BIN=/opt/node22/bin
PNPM_VERSION=11.9.0
SETUP_HINT="run infra/tunelo/deploy.sh --setup-only from an admin machine"
ID="${1:?usage: tunelo-activate-incoming <release-id>}"
[[ "$ID" =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{12}$ ]] || { echo "bad release id" >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

# One activation at a time: a CI deploy and a manual release from a dev machine may meet.
exec 9>/run/tunelo-activate.lock
flock -w 600 9 || { echo "another activation still holds /run/tunelo-activate.lock" >&2; exit 1; }

# sudo keeps only the secure path; pm2 lives in /usr/local/bin.
export PATH="/usr/local/bin:$PATH"

# What only the admin setup installs must already be there.
id "$APP_USER" >/dev/null 2>&1 || { echo "no system user $APP_USER: $SETUP_HINT" >&2; exit 1; }
[ -s "$ECOSYSTEM" ] || { echo "no $ECOSYSTEM: $SETUP_HINT" >&2; exit 1; }
[ -x "$ROOT/runtime/node" ] || { echo "no $ROOT/runtime/node: $SETUP_HINT" >&2; exit 1; }
[ -x "$SHARED_NODE_BIN/npx" ] || { echo "no $SHARED_NODE_BIN/npx to install the dependencies with" >&2; exit 1; }

SRC="$ROOT/ci-incoming/$ID"
DST="$ROOT/releases/$ID"
[ ! -e "$DST" ] || { echo "release $ID already exists" >&2; exit 2; }
[ -d "$SRC" ] && [ ! -L "$SRC" ] || { echo "incoming release $ID missing" >&2; exit 2; }
mkdir -p "$ROOT/releases"
mv "$SRC" "$DST"
chown -R root:root "$DST"
reject() {
	rm -rf "${DST:?}"
	echo "incoming release $ID $1" >&2
	exit 2
}
[ -z "$(find "$DST" ! -type f ! -type d -print -quit)" ] || reject "has links or special files"
for part in server.mjs package.json static; do
	[ -e "$DST/$part" ] || reject "has no $part"
done

# Same files as the running release: nothing to restart.
digest() { (cd "$1" && find . -type f ! -path './node_modules/*' ! -name pnpm-lock.yaml ! -name package-lock.json ! -name pnpm-workspace.yaml -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }
prev="$(readlink -f "$ROOT/current" 2>/dev/null || true)"
if [ -n "$prev" ] && [ -d "$prev" ] && [ "$(digest "$prev")" = "$(digest "$DST")" ]; then
	rm -rf "${DST:?}"
	echo "release $ID has the same files as $(basename "$prev"): nothing to activate"
	exit 0
fi

# Host files come only from the admin setup: the copies a release carries are compared, never installed.
host_drift=0
if [ -f "$DST/ecosystem.config.cjs" ] && ! cmp -s "$DST/ecosystem.config.cjs" "$ECOSYSTEM"; then
	echo "warning: the release's ecosystem.config.cjs differs from the installed $ECOSYSTEM (not installed)" >&2
	host_drift=1
fi
if [ -f "$DST/activate-incoming.sh" ] && ! cmp -s "$DST/activate-incoming.sh" "$0"; then
	echo "warning: the release's activate-incoming.sh differs from the installed $0 (not installed)" >&2
	host_drift=1
fi
if [ "$host_drift" = 1 ]; then echo "warning: $SETUP_HINT to install them" >&2; fi

echo "== production dependencies (as $APP_USER, never as root)"
# Install scripts of the dependencies run as the app user, which runs this code anyway, in a throwaway home. `node` is
# the server's runtime copy; npx and npm come from /opt/node22, which every user can read (root's nvm tree cannot be).
# pnpm 11 runs no dependency build script unless allowed: bcrypt (native) is the one the server needs. The list is
# this script's, not the release's.
printf 'allowBuilds:\n  bcrypt: true\n' >"$DST/pnpm-workspace.yaml"
chown -R "$APP_USER:$APP_USER" "$DST"
install_home="$(mktemp -d)"
chown "$APP_USER:$APP_USER" "$install_home"
install_ok=1
runuser -u "$APP_USER" -- env CI=true HOME="$install_home" npm_config_cache="$install_home/npm" \
	PATH="$ROOT/runtime:$SHARED_NODE_BIN:/usr/bin:/bin" \
	sh -c "cd '$DST' && { npx --yes pnpm@$PNPM_VERSION install --prod --no-frozen-lockfile --reporter=silent || npm install --omit=dev --no-audit --no-fund; }" 9>&- ||
	install_ok=0
rm -rf "$install_home"
chown -R root:root "$DST"
find "$DST" -type d -exec chmod 755 {} +
find "$DST" -type f -exec chmod go-w,a+r {} +
[ "$install_ok" = 1 ] || reject "production dependencies failed to install"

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
if [ -n "$prev" ] && [ -d "$prev" ]; then
	echo "release $ID failed: switching back to $(basename "$prev")" >&2
	ln -sfn "$prev" "$ROOT/current.next"
	mv -T "$ROOT/current.next" "$ROOT/current"
	start_from "$ECOSYSTEM" || true
elif [ -f "$ROOT/server.mjs" ] && [ -f "$ROOT/ecosystem.config.cjs" ]; then
	echo "release $ID failed: back to the in-place files of $ROOT" >&2
	rm -f "$ROOT/current"
	start_from "$ROOT/ecosystem.config.cjs" || true
fi
if healthy; then echo "previous version is back and healthy" >&2; else echo "previous version is not healthy either" >&2; fi
exit 1

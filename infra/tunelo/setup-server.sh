#!/bin/bash
# Admin setup of tunelo-server on server .65, run as root from an admin login (infra/tunelo/deploy.sh streams this
# directory over SSH; never run it from a CI upload):
#   bash setup-server.sh <dir>
# <dir> holds activate-incoming.sh and ecosystem.config.cjs from a checkout of infra/tunelo. Idempotent:
# - system user `tunelo`: pm2 (running as root, shared with the other apps) starts the server under this user through
#   `uid`/`gid`; /var/www/tunelo/.env becomes root:tunelo 640 so that user can read it;
# - a copy of root's nvm Node in /var/www/tunelo/runtime/node: /root is not traversable by other users;
# - the pm2 ecosystem in /var/www/tunelo/infra/ecosystem.config.cjs and the activation command
#   /usr/local/sbin/tunelo-activate-incoming that `tunelo-deploy` may run through sudo (setup-deploy-user.sh).
# A release cannot change these: the activation only compares the copies it carries. When the ecosystem changed and a
# release runs, pm2 recreates `tunelo` from the new file and /health must answer within 20 s; otherwise the previous
# file comes back, `tunelo` is recreated from it and the script exits 1 (with no previous file it only exits 1: pm2
# never runs the copy a release carries).
set -euo pipefail

dir="${1:?usage: setup-server.sh <dir with activate-incoming.sh and ecosystem.config.cjs>}"
ROOT=/var/www/tunelo
APP_USER=tunelo
ECOSYSTEM="$ROOT/infra/ecosystem.config.cjs"
ACTIVATE=/usr/local/sbin/tunelo-activate-incoming

die() { echo "setup-server: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root"
for f in activate-incoming.sh ecosystem.config.cjs; do
	[ -s "$dir/$f" ] || die "missing $f in $dir"
done
bash -n "$dir/activate-incoming.sh" || die "activate-incoming.sh does not parse"
# shellcheck disable=SC1091
[ -s /root/.nvm/nvm.sh ] && source /root/.nvm/nvm.sh >/dev/null
command -v node >/dev/null || die "node is not installed (nvm)"
export PATH="/usr/local/bin:$PATH"
command -v pm2 >/dev/null || die "pm2 is not installed"
node --check "$dir/ecosystem.config.cjs" || die "ecosystem.config.cjs does not parse"

if ! id "$APP_USER" >/dev/null 2>&1; then
	useradd --system --user-group --home-dir "$ROOT" --no-create-home \
		--shell "$(command -v nologin || echo /sbin/nologin)" "$APP_USER"
	echo "created system user $APP_USER"
fi
[ ! -L "$ROOT" ] || die "$ROOT is a symlink"
install -d -m 755 -o root -g root "$ROOT" "$ROOT/infra" "$ROOT/runtime"

# Node runtime for the `tunelo` user; replaced atomically when root's default nvm Node changes (a running process
# keeps the old inode).
NODE_SRC="$(command -v node)"
NODE_DEST="$ROOT/runtime/node"
if ! cmp -s "$NODE_SRC" "$NODE_DEST"; then
	cp "$NODE_SRC" "$NODE_DEST.tmp"
	chmod 755 "$NODE_DEST.tmp"
	mv -f "$NODE_DEST.tmp" "$NODE_DEST"
	echo "installed Node $("$NODE_DEST" --version) in $NODE_DEST"
fi
runuser -u "$APP_USER" -- "$NODE_DEST" --version >/dev/null || die "$APP_USER cannot run $NODE_DEST"

if [ -f "$ROOT/.env" ]; then
	chown root:"$APP_USER" "$ROOT/.env"
	chmod 640 "$ROOT/.env"
	runuser -u "$APP_USER" -- test -r "$ROOT/.env" || die "$APP_USER cannot read $ROOT/.env"
else
	echo "warning: $ROOT/.env is missing; tunelo-server will not start without MONGO_URI (docs/tunelo/deployment-guide.md)" >&2
fi

install -m 755 -o root -g root "$dir/activate-incoming.sh" "$ACTIVATE"
echo "installed $ACTIVATE"

if cmp -s "$dir/ecosystem.config.cjs" "$ECOSYSTEM"; then
	echo "pm2 ecosystem unchanged"
	echo "setup-server: done"
	exit 0
fi
rm -f "$ECOSYSTEM.prev"
[ ! -f "$ECOSYSTEM" ] || cp -p "$ECOSYSTEM" "$ECOSYSTEM.prev"
install -m 644 -o root -g root "$dir/ecosystem.config.cjs" "$ECOSYSTEM"
echo "installed $ECOSYSTEM"
if [ ! -L "$ROOT/current" ]; then
	echo "no release yet: the next activation starts tunelo from it"
	echo "setup-server: done"
	exit 0
fi

healthy() {
	for _ in $(seq 1 20); do
		curl -fsS --max-time 3 http://127.0.0.1:3001/health >/dev/null && return 0
		sleep 1
	done
	return 1
}
start_from() {
	pm2 delete tunelo >/dev/null 2>&1 || true
	pm2 start "$1" --update-env && pm2 save
}
echo "== recreate tunelo from the new ecosystem"
if start_from "$ECOSYSTEM" && healthy; then
	rm -f "$ECOSYSTEM.prev"
	echo "health ok: tunelo runs from the new ecosystem"
	echo "setup-server: done"
	exit 0
fi
pm2 logs tunelo --lines 40 --nostream || true
if [ -f "$ECOSYSTEM.prev" ]; then
	echo "tunelo is not healthy with the new ecosystem: putting the previous one back" >&2
	mv -f "$ECOSYSTEM.prev" "$ECOSYSTEM"
	start_from "$ECOSYSTEM" || true
else
	# pm2 runs as root, so it never starts tunelo from a file a release carries: with no previous installed
	# ecosystem there is nothing to go back to. Fix the ecosystem and run this setup again.
	echo "tunelo is not healthy with the new ecosystem and no previous installed one exists; fix it and rerun" >&2
fi
if healthy; then echo "previous setup is back and healthy" >&2; else echo "previous setup is not healthy either" >&2; fi
exit 1

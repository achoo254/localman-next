#!/bin/bash
# Activates a release uploaded by deploy.sh to /opt/localman/releases/<id>
# ({api,web,nginx}). Run as root on the server (deploy.sh does it):
#   bash /opt/localman/infra/activate-release.sh <release-id>
# 1. setup-server.sh (idempotent: user, dirs, Node runtime, cron, logrotate);
# 2. runtime dependencies from the shipped lockfile (--frozen-lockfile),
#    installed as the user `localman`, never as root (install scripts of a
#    dependency must not run as root), in a scratch directory of that user
#    through systemd-run; only node_modules comes back: extracted by root into
#    an empty directory of its own, checked (a real directory, no special
#    files, no hard links, no symbolic link out of it), then moved alone into
#    the root-owned release; then the release's tenant indexes built while the current release
#    still serves (create-tenant-indexes.mjs: builds every index;
#    idempotent), so the new process
#    starts within switch-release.sh's 30 seconds;
# 3. web assets of the previous release carried forward (hard links), so
#    tabs opened before the deploy still load their chunks; assets older
#    than 14 days are dropped;
# 4. switch-release.sh (nginx config + nginx -t, symlink, reloads, health);
#    on failure, switch back to the previous release and exit 1;
# 5. keep the 5 newest releases (never the current or previous one).
set -euo pipefail

APP_DIR=/opt/localman
RELEASES="$APP_DIR/releases"
INFRA="$APP_DIR/infra"
APP_USER=localman
SHARED_NODE_BIN=/opt/node22/bin
KEEP=5
ASSET_DAYS=14
PNPM_VERSION=11.9.0
# node_modules comes back as one tar stream: larger or slower than this and the release is refused.
MAX_STREAM_BYTES=$((2 * 1024 * 1024 * 1024))
COPY_TIMEOUT=600
INSTALL_TIMEOUT=900

die() { echo "activate-release: $*" >&2; exit 1; }

# True when every symbolic link under $1 resolves to a path inside $1 (pnpm links packages within node_modules).
links_stay_inside() {
	local dir resolved
	dir="$(realpath -e -- "$1")" || return 1
	resolved="$(find "$dir" -type l -print0 | xargs -0 -r realpath -zm -- | tr '\0' '\n')" || return 1
	awk -v d="$dir" '$0 != "" && index($0, d "/") != 1 && $0 != d { bad = 1 } END { exit bad }' <<<"$resolved"
}
# True when everything under $1 is root's, writable by root only and free of setuid/setgid bits (a link has no mode
# of its own).
root_only() {
	[ -z "$(find "$1" \( ! -user root -o ! -group root -o \( ! -type l -perm /022 \) -o -perm /6000 \) -print -quit)" ]
}

[ "$(id -u)" -eq 0 ] || die "run as root"
id="${1:?usage: activate-release.sh <release-id>}"
[[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || die "bad release id"
new="$RELEASES/$id"
for part in api/main.mjs api/package.json api/pnpm-lock.yaml web/index.html \
	nginx/localman-http.conf nginx/localman.hoandat.com.conf nginx/localman-app.inc; do
	[ -s "$new/$part" ] || die "upload incomplete: missing $new/$part"
done
# shellcheck disable=SC1091
source /root/.nvm/nvm.sh >/dev/null

bash "$INFRA/setup-server.sh"

previous=""
if [ -L "$APP_DIR/current" ]; then previous="$(basename "$(readlink "$APP_DIR/current")")"; fi
[ "$previous" != "$id" ] || die "$id is already the current release"

echo "== runtime dependencies (as $APP_USER, never as root)"
# Install scripts of the dependencies run as the app user, which runs this code anyway, in a scratch directory of that
# user (never in the release, which stays root's). `node` is the app's runtime copy (the Node the API runs on); npx
# comes from /opt/node22, which every user can read (root's nvm tree cannot be). systemd-run puts the install in its
# own unit: every process it leaves behind is killed when it ends, and it gets a private /tmp.
[ -x "$SHARED_NODE_BIN/npx" ] || die "no $SHARED_NODE_BIN/npx to install the dependencies with"
rm -rf "${new:?}/api/node_modules"
scratch="$(mktemp -d "$APP_DIR/.install.XXXXXXXX")"
modules_in=""
trap 'rm -rf "$scratch"; if [ -n "$modules_in" ]; then rm -rf "$modules_in"; fi' EXIT
chown "$APP_USER:$APP_USER" "$scratch"
runuser -u "$APP_USER" -- mkdir "$scratch/api" "$scratch/home"
tar -C "$new/api" -cf - . | runuser -u "$APP_USER" -- tar -C "$scratch/api" -xf - ||
	die "copying the API to $APP_USER's scratch directory failed; current release unchanged"
systemd-run --quiet --wait --pipe --collect --uid="$APP_USER" --gid="$APP_USER" -p PrivateTmp=yes \
	-p RuntimeMaxSec="$INSTALL_TIMEOUT" \
	--working-directory="$scratch/api" -E HOME="$scratch/home" -E npm_config_cache="$scratch/home/npm" \
	-E PATH="$APP_DIR/runtime:$SHARED_NODE_BIN:/usr/bin:/bin" \
	-- "$SHARED_NODE_BIN/npx" --yes "pnpm@$PNPM_VERSION" install --prod --frozen-lockfile --reporter=silent </dev/null ||
	die "installing the runtime dependencies failed; current release unchanged"
# Only node_modules comes back. The app user's tar reads it (hard links stored as plain files); the stream is the app
# user's to shape, so root extracts it, at most MAX_STREAM_BYTES within COPY_TIMEOUT, into an empty directory of its
# own and not into the release: a member such as a link `node_modules -> .` can then only write into that directory.
# Only a real node_modules directory found there, with no special file, no hard link (one made through a symlink may
# point anywhere) and no symbolic link resolving outside it, is moved into the release, and only then is a mode changed.
modules_in="$(mktemp -d "$APP_DIR/.modules.XXXXXXXX")"
timeout -k 10 "$COPY_TIMEOUT" runuser -u "$APP_USER" -- tar -C "$scratch/api" --hard-dereference -cf - node_modules |
	head -c "$MAX_STREAM_BYTES" |
	timeout -k 10 "$COPY_TIMEOUT" tar -C "$modules_in" -xf - --no-same-owner --no-same-permissions --no-overwrite-dir ||
	die "copying node_modules back failed (or over $MAX_STREAM_BYTES bytes or ${COPY_TIMEOUT}s); current release unchanged"
rm -rf "$scratch"
modules="$modules_in/node_modules"
[ -d "$modules" ] && [ ! -L "$modules" ] || die "the install left no node_modules directory; current release unchanged"
[ -z "$(find "$modules" \( \( ! -type f ! -type d ! -type l \) -o \( ! -type d -links +1 \) \) -print -quit)" ] ||
	die "node_modules holds special files or hard links; current release unchanged"
links_stay_inside "$modules" || die "node_modules holds a link out of itself; current release unchanged"
mv -T "$modules" "$new/api/node_modules"
rm -rf "$modules_in"
trap - EXIT
chmod -R u=rwX,go=rX,ug-s "$new/api/node_modules"

echo "== tenant indexes"
(cd "$new/api" && runuser -u localman -- "$APP_DIR/runtime/node" \
	--env-file="$APP_DIR/.env" create-tenant-indexes.mjs) ||
	die "building the tenant indexes failed; current release unchanged"

echo "== web assets"
prev_assets="$RELEASES/$previous/web/assets"
if [ -n "$previous" ] && [ -d "$prev_assets" ] && [ ! -L "$prev_assets" ]; then
	# Only from a previous release that is plain root-owned files: a hard link to anything else would bring a file
	# someone else can change into this release.
	if [ -n "$(find "$prev_assets" ! -type f ! -type d -print -quit)" ] || ! root_only "$prev_assets"; then
		echo "warning: $prev_assets is not plain root-owned files; its assets are not carried forward" >&2
	else
		# Hard links (--link-dest on the source itself), never overwriting this
		# build's files of the same name; portable across coreutils versions,
		# unlike `cp --no-clobber`.
		rsync -a --ignore-existing --link-dest="$prev_assets/" "$prev_assets/" "$new/web/assets/"
		find "$new/web/assets" -type f -mtime +"$ASSET_DAYS" -delete
	fi
fi
if command -v restorecon >/dev/null; then restorecon -R "$new/web"; fi
# Nothing goes live that is not root's and closed to others.
root_only "$new" || die "$new is not root-owned and closed to others; current release unchanged"

# The proxied host needs the Cloudflare real-IP rules at http level (shared
# with auth.hoandat.com, not repeated by Localman); without them every
# visitor shares the rate limits of a Cloudflare edge address.
nginx_config="$(nginx -T 2>/dev/null || true)"
if ! grep -Eq '^[[:space:]]*real_ip_header[[:space:]]+CF-Connecting-IP[[:space:]]*;' <<<"$nginx_config" ||
	! grep -Eq '^[[:space:]]*set_real_ip_from[[:space:]]+[0-9a-fA-F.:]+/[0-9]+[[:space:]]*;' <<<"$nginx_config"; then
	echo "WARNING: nginx has no Cloudflare real-IP rules (set_real_ip_from + real_ip_header CF-Connecting-IP) at http level; see docs/deployment-guide.md" >&2
fi

if ! bash "$INFRA/switch-release.sh" "$id"; then
	echo "release $id failed" >&2
	if [ -n "$previous" ]; then
		echo "== rolling back to $previous" >&2
		bash "$INFRA/switch-release.sh" "$previous" ||
			echo "ROLLBACK TO $previous FAILED: check pm2 and nginx by hand" >&2
	else
		echo "no previous release to roll back to" >&2
	fi
	exit 1
fi

echo "== prune releases (keep $KEEP)"
while IFS= read -r old; do
	if [ "$old" = "$id" ] || [ "$old" = "$previous" ]; then continue; fi
	rm -rf -- "${RELEASES:?}/$old"
	echo "removed release $old"
done < <(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | tail -n +"$((KEEP + 1))")
echo "== release $id active"

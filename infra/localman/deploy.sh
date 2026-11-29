#!/bin/bash
# Break-glass deploy of Localman to server .65; a push to main deploys through .github/workflows/deploy.yml.
# Refuses a dirty tree or a commit not on origin/main, installs the server scripts (as --infra-only below), builds here
# (infra/localman/build-release.sh), uploads to /opt/localman/ci-incoming/<id> and runs the same activation as CI
# (infra/localman/activate-incoming.sh: flock, nginx from the installed sources, then activate-release.sh: install,
# switch, health, rollback).
#   SSH_TARGET=<ssh alias or user@host> SERVER_PUBLIC_IP=<server IPv4> [SSH_OPTS="-F ssh_config"] bash infra/localman/deploy.sh
#   ... bash infra/localman/deploy.sh --infra-only   # install the server scripts only
# --infra-only is the admin path for everything a CI release cannot change: it syncs infra/localman to the root-owned
# /opt/localman/infra (the scripts the activation runs, ecosystem.config.cjs, the nginx sources), writes the server's
# public IPv4 to /opt/localman/server-public-ip (nginx lets the IdP on the same server reach /internal/) and installs
# the activation command /usr/local/sbin/localman-activate-incoming. Run it after pushing a change to infra/localman,
# then deploy.
# The server keeps /opt/localman/.env and backups/; they are never synced.
# First-time order and rollback: docs/deployment-guide.md.
set -euo pipefail
cd "$(dirname "$0")/../.."

SSH_TARGET="${SSH_TARGET:?set SSH_TARGET to the server ssh alias}"
# The server's public IPv4 is kept out of the public repository.
SERVER_PUBLIC_IP="${SERVER_PUBLIC_IP:?set SERVER_PUBLIC_IP to the server public IPv4}"
[[ "$SERVER_PUBLIC_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "SERVER_PUBLIC_IP is not an IPv4 address" >&2; exit 2; }
REMOTE_DIR=/opt/localman
# Extra ssh options, e.g. SSH_OPTS="-F /path/to/ssh_config".
SSH="ssh ${SSH_OPTS:-}"
RSYNC=(rsync -rlptz -e "$SSH")
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

sync_infra() {
	# shellcheck disable=SC2029 # REMOTE_DIR is meant to expand locally.
	$SSH "$SSH_TARGET" "mkdir -p $REMOTE_DIR/infra $REMOTE_DIR/releases"
	"${RSYNC[@]}" --delete infra/localman/ "$SSH_TARGET:$REMOTE_DIR/infra/"
	# shellcheck disable=SC2029 # The arguments are meant to expand locally.
	$SSH "$SSH_TARGET" "chown -R root:root $REMOTE_DIR/infra && chmod -R go-w $REMOTE_DIR/infra &&
		printf '%s\n' '$SERVER_PUBLIC_IP' | install -m 644 -o root -g root /dev/stdin $REMOTE_DIR/server-public-ip &&
		install -m 755 -o root -g root $REMOTE_DIR/infra/activate-incoming.sh /usr/local/sbin/localman-activate-incoming &&
		echo 'installed the server scripts and /usr/local/sbin/localman-activate-incoming'"
}

if [ "${1:-}" = "--infra-only" ]; then
	echo "== install the server scripts only"
	sync_infra
	echo "done: scripts are in $REMOTE_DIR/infra on the server"
	exit 0
fi
[ $# -eq 0 ] || { echo "usage: deploy.sh [--infra-only]" >&2; exit 2; }
# The release must be exactly a commit that is already on origin/main.
if [ -n "$(git status --porcelain)" ]; then
	echo "working tree is not clean: commit or stash first (git status)" >&2
	exit 1
fi
git fetch --quiet origin main
if ! git merge-base --is-ancestor HEAD origin/main; then
	echo "HEAD $(git rev-parse --short HEAD) is not on origin/main: push it first" >&2
	exit 1
fi

echo "== install the server scripts (admin path; a release cannot change them)"
sync_infra

# Sortable and traceable: UTC time and commit.
RELEASE="$(date -u +%Y%m%d-%H%M%S)-$(git rev-parse --short=12 HEAD)"
OUT="$STAGE/release"
echo "== build $RELEASE"
bash infra/localman/build-release.sh "$OUT"

echo "== upload (as localman-deploy, like CI)"
# ci-incoming belongs to the deploy user: root never writes there, where a link placed in advance could redirect it.
# The build travels on stdin and is unpacked by that user into a directory it creates (mkdir fails on one that
# already exists).
# shellcheck disable=SC2029 # The arguments are meant to expand locally.
COPYFILE_DISABLE=1 tar -C "$OUT" -czf - . | $SSH "$SSH_TARGET" "cd / && runuser -u localman-deploy -- sh -c \
	'umask 022 && mkdir $REMOTE_DIR/ci-incoming/$RELEASE && tar -xzf - -C $REMOTE_DIR/ci-incoming/$RELEASE'"

echo "== activate (the same step CI runs; it waits for any other activation)"
# shellcheck disable=SC2029 # The arguments are meant to expand locally.
$SSH "$SSH_TARGET" "/usr/local/sbin/localman-activate-incoming $RELEASE"
echo "== deployed $RELEASE"

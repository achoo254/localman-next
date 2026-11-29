#!/bin/bash
# Break-glass deploy of tunelo-server; a push to main deploys through .github/workflows/deploy.yml.
# Refuses a dirty tree or a commit not on origin/main, runs the admin setup (infra/tunelo/setup-server.sh, below),
# builds here (infra/tunelo/build-release.sh), uploads to /var/www/tunelo/ci-incoming/<id> and runs the same activation
# as CI (infra/tunelo/activate-incoming.sh: flock, releases/<id>, `current`, pm2, /health, previous release back on
# failure).
#   VPS_HOST=<ssh alias or root@host> bash infra/tunelo/deploy.sh
#   VPS_HOST=<ssh alias or root@host> bash infra/tunelo/deploy.sh --setup-only
# --setup-only is the admin path for everything a CI release cannot change: it runs only infra/tunelo/setup-server.sh
# (user `tunelo`, its Node copy, .env readable by it, the pm2 ecosystem, the activation command
# /usr/local/sbin/tunelo-activate-incoming). Run it after pushing a change to those files, then deploy.
# The target is never defaulted so server access details stay out of the repo.
set -euo pipefail
cd "$(dirname "$0")/../.."

VPS_HOST="${VPS_HOST:?set VPS_HOST to the server ssh alias}"
REMOTE_DIR=/var/www/tunelo
setup_only=0
case "${1:-}" in
"") ;;
--setup-only) setup_only=1 ;;
*) echo "usage: deploy.sh [--setup-only]" >&2; exit 2 ;;
esac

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

# Admin setup from this commit's infra/tunelo, in a throwaway directory on the server (not in the deploy user's
# incoming directory). The remote command is expanded on the server, hence the quoting.
echo "== admin setup (user tunelo, Node copy, pm2 ecosystem, activation command)"
COPYFILE_DISABLE=1 tar -C infra/tunelo -czf - setup-server.sh activate-incoming.sh ecosystem.config.cjs |
	ssh "$VPS_HOST" "set -e; s=\$(mktemp -d); trap 'rm -rf \"\$s\"' EXIT; tar -xzf - --no-same-owner -C \"\$s\"; bash \"\$s/setup-server.sh\" \"\$s\""
if [ "$setup_only" = 1 ]; then
	echo "== done (setup only)"
	exit 0
fi

RELEASE="$(date -u +%Y%m%d-%H%M%S)-$(git rev-parse --short=12 HEAD)"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
echo "== build $RELEASE"
bash infra/tunelo/build-release.sh "$STAGE/release"

echo "== upload (as tunelo-deploy, like CI)"
# ci-incoming belongs to the deploy user: root never writes there, where a link placed in advance could redirect it.
# The build travels on stdin and is unpacked by that user into a directory it creates (mkdir fails on one that
# already exists).
COPYFILE_DISABLE=1 tar -C "$STAGE/release" -czf - . | ssh "$VPS_HOST" "cd / && runuser -u tunelo-deploy -- sh -c \
	'umask 022 && mkdir $REMOTE_DIR/ci-incoming/$RELEASE && tar -xzf - -C $REMOTE_DIR/ci-incoming/$RELEASE'"

echo "== activate (the same step CI runs; it waits for any other activation)"
ssh "$VPS_HOST" "/usr/local/sbin/tunelo-activate-incoming $RELEASE" </dev/null

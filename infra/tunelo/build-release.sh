#!/bin/bash
# Builds a tunelo-server release into <out-dir>: the bundle, its source map, the web console (static/), the sanitized
# package.json, the pm2 ecosystem and the activation script. Used by .github/workflows/deploy.yml and by
# infra/tunelo/deploy.sh. The server only compares the last two with its installed copies (activate-incoming.sh);
# they are installed by infra/tunelo/setup-server.sh from an admin login.
#   bash infra/tunelo/build-release.sh <out-dir>
set -euo pipefail
OUT="${1:?usage: build-release.sh <out-dir>}"
cd "$(dirname "$0")/../.."
pnpm build:tunelo-server
mkdir -p "$OUT"
cp dist/tunelo-server/server.mjs dist/tunelo-server/server.mjs.map dist/tunelo-server/package.json "$OUT/"

# pnpm-lock.yaml pins the versions the workspace lockfile resolved, the ones CI tested; the server installs from it with
# --frozen-lockfile. `pnpm deploy` writes a lockfile for @tunelo/server alone; a lockfile-only install next to the
# release's package.json (which lists the npm dependencies only, workspace packages are bundled) prunes it and keeps
# every resolution, and a frozen one proves the server's install accepts it. Outside the workspace, so pnpm never
# treats the checkout as the project.
LOCK_STAGE="$(mktemp -d)"
trap 'rm -rf "$LOCK_STAGE"' EXIT
pnpm --filter @tunelo/server deploy --prod --config.inject-workspace-packages=true "$LOCK_STAGE/deploy" >/dev/null
mkdir "$LOCK_STAGE/runtime"
cp "$OUT/package.json" "$LOCK_STAGE/deploy/pnpm-lock.yaml" "$LOCK_STAGE/runtime/"
(cd "$LOCK_STAGE/runtime" && pnpm install --lockfile-only --reporter=silent &&
	pnpm install --lockfile-only --frozen-lockfile --reporter=silent)
if grep -Eq '@file:|type: directory|workspace:' "$LOCK_STAGE/runtime/pnpm-lock.yaml"; then
	echo "the tunelo runtime lockfile still references local packages" >&2
	exit 1
fi
cp "$LOCK_STAGE/runtime/pnpm-lock.yaml" "$OUT/pnpm-lock.yaml"
cp -R dist/tunelo-server/static "$OUT/static"
cp infra/tunelo/ecosystem.config.cjs infra/tunelo/activate-incoming.sh "$OUT/"

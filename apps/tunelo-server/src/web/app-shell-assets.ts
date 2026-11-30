import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";

/**
 * Files of @achoo254/app-shell the console serves under /assets/app-shell:
 * the brand's design tokens, the shared header and footer stylesheet, and
 * the script that runs the theme switch (applied before the first paint,
 * so no inline script is needed under the console's CSP).
 */
export const APP_SHELL_FILES = [
	"tokens.css",
	"app-shell.css",
	"app-shell-enhance.js",
] as const;

export const APP_SHELL_PATH = "/assets/app-shell";

/**
 * The stylesheet of @achoo254/support-card, served under
 * /assets/support-card for the support card of the signed-out home page.
 */
export const SUPPORT_CARD_FILE = "support-card.css";

export const SUPPORT_CARD_PATH = "/assets/support-card";

/**
 * Where a shared package's served files are: `static/<copied>` next to the
 * bundle, where scripts/tunelo/build-server.ts copies them, else the
 * installed package (running from src/). `file` is one of those files, as
 * the package exports it.
 */
function findPackageAssetDir(
	staticDir: string | null,
	copied: string,
	pkg: string,
	file: string,
): string | null {
	const copiedDir = staticDir ? join(staticDir, copied) : null;
	if (copiedDir && existsSync(join(copiedDir, file))) return copiedDir;
	try {
		const require = createRequire(import.meta.url);
		return dirname(require.resolve(`${pkg}/${file}`));
	} catch {
		return null;
	}
}

/** Where the files of @achoo254/app-shell are (`static/app-shell` when built). */
export function findAppShellDir(staticDir: string | null): string | null {
	return findPackageAssetDir(
		staticDir,
		"app-shell",
		"@achoo254/app-shell",
		"app-shell-enhance.js",
	);
}

/** Where support-card.css is (`static/support-card` when built). */
export function findSupportCardDir(staticDir: string | null): string | null {
	return findPackageAssetDir(
		staticDir,
		"support-card",
		"@achoo254/support-card",
		SUPPORT_CARD_FILE,
	);
}

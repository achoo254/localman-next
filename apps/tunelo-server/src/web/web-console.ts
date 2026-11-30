import express, {
	type Express,
	type NextFunction,
	type Request,
	type Response,
	Router,
} from "express";
import type pino from "pino";
import {
	APP_SHELL_FILES,
	APP_SHELL_PATH,
	SUPPORT_CARD_FILE,
	SUPPORT_CARD_PATH,
	findAppShellDir,
	findSupportCardDir,
} from "./app-shell-assets.js";
import { createAuthRouter } from "./auth-routes.js";
import { describeError } from "./oidc-errors.js";
import { createPageRouter } from "./page-routes.js";
import { findStaticDir } from "./static-dir.js";
import {
	type WebConfig,
	type WebConfigDefaults,
	loadWebConfig,
} from "./web-config.js";
import { type WebContextOptions, createWebContext } from "./web-context.js";

/**
 * Scripts: only files of this origin (the shared shell's theme switch,
 * /assets/app-shell/app-shell-enhance.js) and the Cloudflare Web Analytics
 * beacon that Cloudflare injects (cookie-less page views, as on every
 * hoandat app; Localman's privacy page says so), with its report endpoint.
 * No inline script, no event-handler attribute. Images: this origin, plus
 * the IdP account pictures (Google, GitHub) of the account menu's avatar.
 */
export const CONTENT_SECURITY_POLICY =
	"default-src 'self'; script-src 'self' https://static.cloudflareinsights.com; script-src-attr 'none'; connect-src 'self' https://cloudflareinsights.com; style-src 'self'; img-src 'self' data: https://lh3.googleusercontent.com https://avatars.githubusercontent.com; frame-ancestors 'none'";

/** `/`, `/lang`, `/auth/*`, `/assets/*`; case-insensitive like Express routes. */
const CONSOLE_PATH = /^\/(?:lang\/?|auth\/.*|assets\/.*)?$/i;

/** HTTP status of a client error raised by middleware (body too large...). */
function clientErrorStatus(error: unknown): number | null {
	const status = (error as { status?: unknown } | null)?.status;
	return typeof status === "number" && status >= 400 && status < 500
		? status
		: null;
}

function securityHeaders(_req: Request, res: Response, next: NextFunction) {
	res.set({
		"content-security-policy": CONTENT_SECURITY_POLICY,
		"x-content-type-options": "nosniff",
		"referrer-policy": "no-referrer",
	});
	next();
}

/**
 * The web console: `/`, `/lang`, `/auth/*` and `/assets/*` on the public
 * host only. Requests for other hosts (the old apex domain) and other paths
 * fall through to the routes mounted after it, unchanged.
 */
export function createWebConsole(options: WebContextOptions): Router {
	const ctx = createWebContext(options);
	const publicHost = new URL(options.config.publicUrl).host;
	const staticDir = findStaticDir();
	if (!staticDir) {
		options.logger.error("Web console assets not found; pages render unstyled");
	}
	const appShellDir = findAppShellDir(staticDir);
	if (!appShellDir) {
		options.logger.error("App shell assets not found; pages render unstyled");
	}
	const appShellFiles: ReadonlySet<string> = new Set(
		APP_SHELL_FILES.map((name) => `/${name}`),
	);
	const supportCardDir = findSupportCardDir(staticDir);
	if (!supportCardDir) {
		options.logger.error("Support card stylesheet not found; card unstyled");
	}

	const router = Router();
	router.use((req, _res, next) => {
		const mine =
			req.headers.host?.toLowerCase() === publicHost &&
			CONSOLE_PATH.test(req.path);
		next(mine ? undefined : "router");
	});
	router.use(securityHeaders);
	if (appShellDir) {
		const serve = express.static(appShellDir, { index: false, maxAge: "1h" });
		router.use(APP_SHELL_PATH, (req, res, next) => {
			if (appShellFiles.has(req.path)) serve(req, res, next);
			else next();
		});
	}
	if (supportCardDir) {
		const serve = express.static(supportCardDir, {
			index: false,
			maxAge: "1h",
		});
		router.use(SUPPORT_CARD_PATH, (req, res, next) => {
			if (req.path === `/${SUPPORT_CARD_FILE}`) serve(req, res, next);
			else next();
		});
	}
	if (staticDir) {
		router.use(
			"/assets",
			express.static(staticDir, { index: false, maxAge: "1h" }),
		);
	}
	router.use("/assets", (_req, res) => {
		res.status(404).type("text/plain").send("Not found");
	});
	router.use(createPageRouter(ctx));
	router.use(createAuthRouter(ctx));
	router.use(
		(error: unknown, _req: Request, res: Response, _next: NextFunction) => {
			if (res.headersSent) return;
			const status = clientErrorStatus(error);
			if (status !== null) {
				res.status(status).type("text/plain").send("Bad request");
				return;
			}
			ctx.logger.error({ err: describeError(error) }, "Web console error");
			res.status(500).type("text/plain").send("Something went wrong.");
		},
	);
	return router;
}

/**
 * Mounts the console on `app` when it is configured. Never throws: the console is optional, so a bad setting or a setup error is
 * logged (names, never values) and the API, relay, /login and WebSockets
 * start as before.
 */
export function mountWebConsole(
	app: Express,
	env: NodeJS.ProcessEnv,
	defaults: WebConfigDefaults,
	logger: pino.Logger,
): boolean {
	try {
		const router = webConsoleFromEnv(env, defaults, logger);
		if (!router) return false;
		app.use(router);
		return true;
	} catch (error) {
		logger.error(
			{ err: describeError(error) },
			"Web console setup failed; console disabled",
		);
		return false;
	}
}

/**
 * The console from the environment, or `null` (logged by variable name,
 * never by value) when it is not configured: the server then runs as before.
 */
export function webConsoleFromEnv(
	env: NodeJS.ProcessEnv,
	defaults: WebConfigDefaults,
	logger: pino.Logger,
): Router | null {
	const result = loadWebConfig(env, defaults);
	if (!result.enabled) {
		logger.warn(
			{ missing: result.missing, invalid: result.invalid },
			"Web console disabled",
		);
		return null;
	}
	logger.info(
		{ publicUrl: result.config.publicUrl, clientId: result.config.clientId },
		"Web console enabled",
	);
	return createWebConsole({
		config: result.config,
		logger,
		tunnelDomain: defaults.primaryDomain,
	});
}

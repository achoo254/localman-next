import { supportCardHtml } from "@achoo254/support-card/html";
import { SUPPORT_CARD_FILE, SUPPORT_CARD_PATH } from "./app-shell-assets.js";
import { brandValues } from "./brand.js";
import { gettingStarted } from "./getting-started.js";
import { SafeHtml, html } from "./html.js";
import type { Translator } from "./i18n/messages.js";
import { renderLayout, signInCard } from "./layout.js";

export interface HomePageOptions {
	readonly i18n: Translator;
	readonly tunnelDomain: string;
	readonly notice: string | null;
}

/**
 * `/` signed out: what Tunelo is, the shared sign-in card, the ecosystem's
 * support card (signed out only; its HTML is escaped by the package), how
 * to start.
 */
export function renderHomePage(options: HomePageOptions): string {
	const { i18n } = options;
	return renderLayout({
		title: i18n.t("meta.homeTitle"),
		i18n,
		account: null,
		notice: options.notice,
		stylesheets: [`${SUPPORT_CARD_PATH}/${SUPPORT_CARD_FILE}`],
		body: html`<section class="hero" data-id="home-hero">
<p class="eyebrow">${i18n.t("home.eyebrow")}</p>
<h1 class="hero-title">${i18n.t("home.title")}</h1>
<p class="lead">${i18n.t("home.lead", { domain: options.tunnelDomain, ...brandValues() })}</p>
</section>
${signInCard(i18n, { title: i18n.t("home.signInTitle"), description: i18n.t("home.signInBody") })}
${new SafeHtml(supportCardHtml({ app: "tunelo", locale: i18n.locale }))}
${gettingStarted(i18n)}`,
	});
}

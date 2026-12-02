/**
 * Names a `tunelo http` tunnel may not take. They read like the sign-in or
 * account pages of the sites that share this brand, so a customer holding one
 * could stage a convincing phishing page under the brand's domain.
 */
const RESERVED = new Set([
	"account",
	"accounts",
	"admin",
	"api",
	"auth",
	"chat",
	"home",
	"localman",
	"login",
	"oauth",
	"signin",
	"sso",
	"www",
]);

export const RESERVED_MESSAGE = "Subdomain is reserved";

export function isReservedSubdomain(name: string): boolean {
	return RESERVED.has(name);
}

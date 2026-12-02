/**
 * Cookies of a relayed app stay on the app's own host. A `Domain` attribute
 * would widen them to the whole tunnel domain: other customers' tunnels and,
 * for a parent domain, sibling sites of the same registrable domain.
 */

const DOMAIN_ATTRIBUTE = /;\s*domain\s*=[^;]*/gi;

export function hostOnlyCookie(setCookie: string): string {
	return setCookie.replace(DOMAIN_ATTRIBUTE, "");
}

/** The headers with every `Set-Cookie` made host-only; other headers are untouched. */
export function hostOnlyCookies(
	headers: Record<string, string | string[]>,
): Record<string, string | string[]> {
	const out: Record<string, string | string[]> = {};
	for (const [key, value] of Object.entries(headers)) {
		if (key.toLowerCase() !== "set-cookie") {
			out[key] = value;
			continue;
		}
		out[key] = Array.isArray(value)
			? value.map(hostOnlyCookie)
			: hostOnlyCookie(value);
	}
	return out;
}

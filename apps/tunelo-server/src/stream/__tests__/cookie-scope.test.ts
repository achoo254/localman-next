import { describe, expect, test } from "vitest";
import { hostOnlyCookie, hostOnlyCookies } from "../cookie-scope.js";

describe("hostOnlyCookie", () => {
	test("drops the Domain attribute, whatever its case or position", () => {
		expect(hostOnlyCookie("a=1; Domain=hoandat.com; Path=/; Secure")).toBe(
			"a=1; Path=/; Secure",
		);
		expect(hostOnlyCookie("a=1; Path=/; DOMAIN = .tunnel.hoandat.com")).toBe(
			"a=1; Path=/",
		);
	});

	test("leaves a cookie without Domain, and a name that is the word, alone", () => {
		expect(hostOnlyCookie("a=1; Path=/; HttpOnly")).toBe(
			"a=1; Path=/; HttpOnly",
		);
		expect(hostOnlyCookie("domain=x; Path=/")).toBe("domain=x; Path=/");
	});
});

describe("hostOnlyCookies", () => {
	test("rewrites every Set-Cookie, string or list, and keeps other headers", () => {
		const out = hostOnlyCookies({
			"Set-Cookie": ["a=1; Domain=hoandat.com", "b=2; Path=/"],
			"content-type": "text/html",
		});
		expect(out).toEqual({
			"Set-Cookie": ["a=1", "b=2; Path=/"],
			"content-type": "text/html",
		});
		expect(hostOnlyCookies({ "set-cookie": "c=3; Domain=x.com" })).toEqual({
			"set-cookie": "c=3",
		});
	});
});

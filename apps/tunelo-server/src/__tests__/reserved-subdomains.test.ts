import { describe, expect, test } from "vitest";
import { isReservedSubdomain } from "../reserved-subdomains.js";

describe("isReservedSubdomain", () => {
	test("refuses names that pass for the brand's sign-in pages", () => {
		for (const name of ["login", "auth", "chat", "admin", "www"]) {
			expect(isReservedSubdomain(name)).toBe(true);
		}
	});

	test("allows ordinary tunnel names", () => {
		for (const name of ["shop", "mail", "my-app", "m-abc123"]) {
			expect(isReservedSubdomain(name)).toBe(false);
		}
	});
});

// The page as the server streams it: the top bar's sign-in buttons sit in a
// Suspense boundary, and when it suspends the HTML carries the fallback and,
// later in the same response, the content that replaces it. React gives both
// the same useId, so their Google G's shared nine ids until the fallback got
// its own scope (HTML validation of 6 December 2026, group 3).
import { describe, it, expect, vi } from "vitest";
import { createElement, use } from "react";
import { renderToReadableStream } from "react-dom/server";

const nav = vi.hoisted(() => {
  let release = () => {};
  const ready = new Promise<void>((r) => (release = r));
  return { ready, release: () => release(), suspend: true };
});

vi.mock("next/navigation", () => ({
  usePathname: () => "/",
  useSearchParams: () => {
    if (nav.suspend) use(nav.ready);
    return new URLSearchParams("");
  },
}));

import { NavBarClient } from "@/components/nav-bar-client";
import { SignInPanel } from "@/components/signin-panel";

const gIds = (html: string) => [...html.matchAll(/ id="([^"]*1298_12516[^"]*)"/g)].map((m) => m[1]);
const svgs = (html: string) => html.match(/<svg width="20"[\s\S]*?<\/svg>/g) ?? [];
const refs = (svg: string) => new Set([...svg.matchAll(/url\(#([^)]+)\)/g)].map((m) => m[1]));
const ownIds = (svg: string) => new Set([...svg.matchAll(/ id="([^"]+)"/g)].map((m) => m[1]));

async function streamed(element: Parameters<typeof renderToReadableStream>[0]): Promise<string> {
  const stream = await renderToReadableStream(element);
  nav.release();
  return new Response(stream).text();
}

describe("Google G ids in a streamed page", () => {
  it("the fallback and the content that replaces it carry different ids", async () => {
    const html = await streamed(
      createElement("div", null, createElement(NavBarClient, { user: null }), createElement(SignInPanel, { isSignedIn: false })),
    );
    // The boundary suspended: fallback first, then the hidden content.
    expect(html).toContain("<!--$?-->");
    expect(html).toContain('<div hidden id="S:0">');
    const drawn = svgs(html);
    expect(drawn).toHaveLength(3);
    const ids = gIds(html);
    expect(ids).toHaveLength(27);
    expect(new Set(ids).size).toBe(27);
    for (const svg of drawn) expect(refs(svg)).toEqual(ownIds(svg));
    // The copy that stays (the content) has the button's own useId, unscoped.
    expect(ids.filter((id) => id.startsWith("fallback"))).toHaveLength(9);
  });
});

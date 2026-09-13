# Vendored assets

Third-party files the web demo embeds. Held to the same discipline as the
template fixtures in `test/integration/templates/`: byte-identical copies with
recorded provenance, never reformatted, never patched in place.

A digest recorded here is checked by a test in `web/page.zig`, so a file swapped
or edited without updating this table fails `zig build test` rather than the
browser.

## marked

Markdown renderer for the playground's preview pane.

| | |
| --- | --- |
| File | `marked.umd.js` |
| Version | 18.0.13 |
| Source | `https://cdn.jsdelivr.net/npm/marked@18.0.13/lib/marked.umd.js` |
| Retrieved | 2026-09-13 |
| SHA-256 | `b147274a9ce27d17276587167e49483d719f6893eeca3a3667a59797661d3556` |
| Size | 45843 bytes |
| License | MIT — `marked.LICENSE.txt` |

| | |
| --- | --- |
| File | `marked.LICENSE.txt` |
| Source | `https://cdn.jsdelivr.net/npm/marked@18.0.13/LICENSE` |
| SHA-256 | `8e3a3f82f59a60958f56ca08f445647c32a4733dc7ca6c2c46f6eb898471ab9c` |

The **UMD** build, not the ESM one: the page loads it with a plain `<script src>`
and needs the `marked` global. The package's `main` is ESM, so the file has to be
named explicitly rather than taken from the package root.

Vendored rather than loaded from a CDN so the demo works with no network — on a
plane, behind a proxy, or in an air-gapped environment, which is where someone is
most likely to be evaluating a template engine. `zig build demo` builds one
binary that is the whole demo.

### Upgrading

1. Fetch the new version's `lib/marked.umd.js` and `LICENSE` from jsdelivr.
2. Update the version, URL, retrieval date, size, and both digests above.
3. Run `zig build test` — the digest test in `web/page.zig` is what confirms the
   two agree.

A vendored dependency is still a dependency: it goes stale, and it will
eventually carry an advisory that matters to whoever runs the demo. Nothing here
automates that check. This table is what makes it visible.

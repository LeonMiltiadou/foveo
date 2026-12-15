# Security Policy

## Reporting a Vulnerability

Please report security vulnerabilities privately through [GitHub Security Advisories](https://github.com/LeonMiltiadou/foveo/security/advisories/new) instead of opening a public issue.

Include a clear description of the issue, reproduction steps, and affected component (`apps/mac`, `packages/extension`, `packages/mcp`, or `apps/web`). You can expect an initial response within a few days.

## Threat Model & Trust Boundaries

Foveo is local-first by design:

- **Zero cloud servers or telemetry:** Foveo operates no backend servers, accounts, analytics, or tracking scripts. Captures stay in your clipboard, your local `~/Pictures/Foveo` library, or the local `~/.foveo` inbox until you clear them (`clear_pins`).
- **Loopback & Tailscale Serve boundaries:** The local MCP bridge listens on `127.0.0.1` by default and requires a bearer token generated on your machine. Browser and remote pairing use single-use expiring pairing links/codes (`/pair`), and remote access is intended for private HTTPS listeners (such as Tailscale Serve) rather than the public internet.
- **Agent inbox access:** Any MCP client configured with your local bridge token can read screenshots and notes currently in your `~/.foveo` inbox. Revoke paired devices or clear resolved batches when sharing a machine.
- **Pixel-only redaction scope:** Redaction paints opaque blocks permanently over the selected region on the exported PNG bitmap before it is saved or sent. Redaction only covers image pixels - it does **not** scrub page URLs, DOM text/selectors, console logs, window titles, or your written pin notes. Always review text metadata separately before sharing.
- **Sanitized network errors:** Failed request diagnostics captured by the Chrome extension omit query strings, fragments, credentials, headers, and request/response bodies.
- **Hands is off by default and local only:** Foveo Hands (driving pages for an agent) stays off until you turn it on with the switch in the Chrome popup or run `foveo hands config --enable`. While it is off the extension makes no Hands requests and runs no background work, and agents see no `hands_*` tools. Its routes under `/v1/hands/` answer only loopback requests without proxy headers, and refuse everything while the bridge has a public URL unless you turn on "Allow Hands from paired devices" (`--allow-remote`). Any request carrying a browser `Origin` is refused, except the executor channel, which accepts only the one extension id you pinned.
- **Scoped Hands tokens:** `hands:read`, `hands:run`, `hands:decide` and `hands:executor` are separate, expire, and are stored only as hashes in `~/.foveo/hands/tokens.json` (`0600`). An MCP session gets read and run only, so an agent can never approve its own plan. Under external approval a plan that needs a decision is denied when no decider is listening or no answer arrives in time.
- **A closed step grammar:** plans use twelve fixed verbs and targets by ref, role and name, or visible text. No CSS, XPath, regular expressions or script are accepted, and unknown fields are rejected. A plan previewed and approved is bound by its `plan_hash`; if the page changes before it runs, nothing runs.
- **The extension is pinned and needs no new permissions:** turning Hands on in Chrome calls the hub with the paired admin token from a `chrome-extension://` origin. The hub records that one extension id, replaces any older executor token and returns a `hands:executor` token that expires in 30 days. Turning it off revokes the token and stops any plan. The extension keeps its existing permissions (`activeTab`, `scripting`, `storage`, `tabs`, `<all_urls>`) and never asks for `debugger`, `webNavigation` or `nativeMessaging`; it only talks to a hub on `127.0.0.1` or `localhost`.
- **Hard stops are the browser's to enforce:** before any step runs, the extension refuses browser, extension and Web Store pages, Foveo's own UI, and password, one-time code and card fields. Those fields are never read, typed into or shown: looks list them as secure, screenshots black them out, and the plan hands control back to the person. A new dialog, an unexpected address or site, an ambiguous or stale target, or a control that ignores scripted input also stops the plan.
- **The person always wins:** any real pointer movement, click, scroll or key press pauses the plan at once, Esc twice stops it, and only the person can resume, from the pill on the page. Sending, paying and deleting ask in the pill first (Allow, Skip, Stop). Hands never reads or writes the clipboard.
- **Typed text stays out of the record:** the event stream and the local audit log (`~/.foveo/hands/log.jsonl`, `0600`, kept 7 days) show typed text only as a length and never carry screenshots.


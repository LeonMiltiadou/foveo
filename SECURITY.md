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

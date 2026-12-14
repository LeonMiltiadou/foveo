# Contributing to Foveo

Thanks for helping improve Foveo. This guide covers the repository layout, local builds, tests, and pull request expectations.

## Repository Map

| Path | What lives here |
| --- | --- |
| `apps/mac` | Foveo for Mac (Swift/SwiftUI desktop capture, editor, library, and built-in MCP hub) |
| `apps/web` | Live landing page and interactive browser demo (`https://usefoveo.com`) |
| `packages/extension` | Chrome Manifest V3 extension (Pin Mode overlay, pixel redaction, popup inbox) |
| `packages/mcp` | Local MCP server, CLI (`npx foveo`), and HTTP bridge |
| `tests/e2e` | Playwright end-to-end tests against real Chromium, the unpacked extension, and live MCP |
| `tests/journeys` | User-journey QA scripts run against the built product |
| `release/` | Chrome Web Store, npm, and Mac DMG release scripts and assets |

## Prerequisites

- **Web, Extension & MCP:** Node.js 20+ (CI runs Node.js 22) and npm.
- **Foveo for Mac:** macOS 14+ with Xcode installed.
- **End-to-end tests:** Chromium via `npx playwright install --with-deps chromium` (headless Linux also needs `xvfb-run`).

## Local Build & Test

```sh
# Install dependencies and build web, extension, and MCP
npm ci
npm run build:all

# Run the real end-to-end test suite
npm test

# Run the website dev server locally
npm run dev
```

For Foveo for Mac (on macOS 14+):

```sh
cd apps/mac
swift build
swift test
```

## Pull Request Expectations

- **Keep PRs focused:** one logical change per PR.
- **Test end-to-end:** verify changes against the real built extension, MCP server, website, or Mac app rather than isolated unit mocks.
- **Show UI changes:** include screenshots or a short recording in the PR description for any visual or UX change.
- **Keep it clean:** never commit secrets, personal tokens, or build artifacts outside `release/`.

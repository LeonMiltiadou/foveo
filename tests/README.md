# Foveo Testing Architecture

Foveo tests real built artifacts end-to-end — zero isolated TypeScript unit tests, zero mocked browser APIs, and zero repetitive happy-path bloat. Every check earns its runtime by protecting a non-negotiable invariant, reproducing a real bug, or proving UX feel visually.

## Four Pillars

| Pillar | Command | What it proves |
| --- | --- | --- |
| **1. Ironclad Invariant & Regression Core** | `npm run test:e2e` | High-signal Playwright E2E suite against the built daemon, real Chromium, and unpacked MV3 extension covering privacy/redaction, hard stops, `Esc` × 2 takeover, Unified Connect/upgrade, quiet background tabs, wire contract, Eyes/MCP, and real regressions (pruned from 157 tests down to 68 non-redundant checks). |
| **2. Real Blind-Agent Gauntlet (10 Browser + 10 Mac)** | `npm run eval:check` (controls) / `npm run eval:blind` (browser) | `eval:check` validates browser fixtures and Mac schema/verifier controls; `eval:blind` runs a fresh browser agent with zero source code and only Hands MCP tools across 10 messy browser tasks (for the 10-task Mac gauntlet inside a disposable Tart VM, see [`tests/eval/README.md`](eval/README.md)). Independent verifiers grade pass rate, false `not ok`, foreground disturbances, latency, image KB, and zero secret leaks. |
| **3. Disposable Tart macOS VM Runner** | `bash scripts/tart-mac-eval.sh` | Clones a clean Apple Silicon macOS base image (`foveo-test-base`), syncs built Foveo + fixtures over SSH, executes the Mac gauntlet and/or 5-second HUD recordings inside the VM, pulls back artifacts, and deletes the clone via `trap` — zero touch to the host desktop. |
| **4. 5-Second Real UX & Live HUD Clips** | `npm run ux:clips` / `scripts/record-mac-hud-clips.sh` | Deterministic short recordings (WebM/MP4 + keyframes) of Unified Connect + `/sample`, Live HUD frosted coral pill / viewport halo / expandable drawer, and inline Pause/Steer + `Esc` × 2 takeover so flicker, focus glitches, and pacing are judged with real eyes instead of brittle layout assertions. |

## Core Invariant Map (`tests/e2e/`)

| Suite | Non-Negotiable Invariants Covered |
| --- | --- |
| `hands-hub-contract.e2e.ts` | Shared `/v1/hands/*` wire contract (`scripts/hands-hub-contract.mjs`, mirrored on Swift Hub) including hidden-tab/window filtering parity; stdio MCP forwarding, `foveo hands` CLI smoke, `allowRemote` gate, and `generate-hands --check`. |
| `hands-off-by-default.e2e.ts` | Hands off by default (zero polling, zero `hands_*` tools, Pin Mode unaffected); turning off leaves zero polling/tokens; offline missed Off retries on hub return. |
| `unified-connect.e2e.ts` | Unified Connect independent Eyes/Hands grants, `/sample` verification, truthful 4-state readiness; partial failure preserves working grant & retries only the failed leg; independent revocation + remote Eyes / local Hands coexistence + loopback-only enforcement; non-destructive diagnostics; service-worker restart recovery & in-place extension rebuild. |
| `hands-browser-safety.e2e.ts` | Promptless default vs explicit `ask_origins` + ReDoS linear regex safety; password/OTP/card/CVC/gift-card & focused-password hard stops with zero canary/typed leaks across replies, SSE, and `log.jsonl`; `confirm_risky` pill approvals (`Allow`/`Skip`/`Stop`, untrusted click ignored, pause re-asks, late-bound & `click_at` ask); unanswered pill timeout & external handoff. |
| `hands-browser-takeover.e2e.ts` | Real mouse move pauses immediately & closes gate until human Resume; `Esc` × 2 stops plan cleanly; agent pause & popup Stop. |
| `hands-browser-hud-ux.e2e.ts` | Frosted coral pill, click-through viewport halo excluded from `hands_look` captures, Dynamic-Island drawer (`Escape` collapses without stopping), drag-to-place anchor persistence, inline Pause & Skip steer notes (`user_note`) redacted in audit logs. |
| `hands-browser-look.e2e.ts` | Compact outline token budget, stable `gN:eM` refs, closed shadow DOM + cross-origin iframe acting, grapheme-safe `detail: "full"` readback; secure field withholding & pixel blackouts (including empty password, cross-origin iframe, stale crop); unstable/animated secret capture refusal & tab-switch proof discard. |
| `hands-browser-stops.e2e.ts` | Stop guards: browser confirm, unexpected vs expected modal, unexpected URL change, ambiguous target, stale ref, no-op trusted control, combobox/date/editor-readback guards, occluded/limit scroll stops. |
| `hands-browser-plan.e2e.ts` | 10-step form fill & submit + `request_id` idempotency + `open` navigation + `preview` verdict + `not_found` neighbours; precision editing (`select_text` replace vs append, lost focus stop, single-commit blur); canvas pointer verbs (`stroke`, `drag`, `click_at`), out-of-bounds & resize invalidation; `since_revision` delta look. |
| `hands-browser-background.e2e.ts` | Quiet background tab editing (`background_only: true` + default pace without focus steal, inactive-tab hiding by default), slow receiver evidence, stop leaves next edit untouched, replaced editor & no-op refusal. |
| `extension-mcp.e2e.ts`, `popup.e2e.ts`, `keybindings.e2e.ts`, `batch-routing-webhook.e2e.ts`, `desktop.e2e.ts` | Standalone Pin Mode & Copy with irreversible pixel + text redaction; 1-click `/pair#<nonce>`, Send to agent, Streamable HTTP MCP, auto-exit; multi-view capture cap & scrubbed network diagnostics; undo/redo & shortcut input safety; multi-origin batch isolation & webhook fallback; desktop stacks. |
| `cli-and-stdio.e2e.ts`, `pair-codes.e2e.ts`, `inbox.e2e.ts`, `tailscale.e2e.ts`, `release-kit.e2e.ts` | Built CLI `init --no-open`, 0600 permissions, stdio MCP & owner promotion; short pair codes & rate limits; chat device invites, revocation, 7-day retention; Tailscale Serve fail-closed identity/origin/revocation; CWS kit, npm tarball, `--version` zero side-effects, `/privacy`, and `0.1.2 -> candidate` upgrade preservation. |

## Mac Swift Tests (`apps/mac/Tests/FoveoKitTests/`)

Core Swift suites stay intact in CI across two complementary macOS runners (`mac-silent` headless/pure FoveoKit + `mac-lab` real visible windows, Calculator, HandsLabHost, browser input, session bar, and inbox renders). See `.github/workflows/ci.yml` for the exact runner partition.

## The Permanent Regression Rule

**Every real bug found by a user or a blind agent run becomes 1 permanent regression check** (either a targeted assertion inside the matching invariant file above, a new blind-eval task check, or a Swift test in `apps/mac/Tests/FoveoKitTests/`). Never add duplicate synthetic permutations of an already-tested happy path — prove the real failure mode once and keep the suite fast, honest, and easy to read.

## Manual & Agent QA Journeys

Human/agent end-to-end QA prompts live in [`tests/journeys/`](journeys/README.md). Blind-agent gauntlets and Tart VM instructions live in [`tests/eval/README.md`](eval/README.md).

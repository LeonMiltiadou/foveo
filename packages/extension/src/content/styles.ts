import studio from '../shared/studio.css';

// Pin Mode chrome. Colours, radii and motion come from the shared tokens in
// studio.css (scripts/tokens.json); this file only lays them out.
export const OVERLAY_CSS = `
${studio}
/* Shadow host declarations need inner-context priority even on pages that
   globally restyle divs. State is controlled by attributes on the host. */
:host {
  all: initial !important;
  display: block !important;
  position: fixed !important;
  inset: 0 !important;
  z-index: 2147483647 !important;
  pointer-events: none !important;
  direction: ltr !important;
}
:host([hidden]), :host::before, :host::after { display: none !important }
/* Opacity hides every child without blurring the newly focused note input. */
:host([data-capture]) { opacity: 0 !important }
.fvo-layer {
  position: fixed;
  inset: 0;
  overflow: clip;
  color: var(--ink);
  font: 13px/1.45 var(--font-sans);
  -webkit-font-smoothing: antialiased;
  user-select: none;
  --seg: color-mix(in srgb, var(--ink) 5.5%, transparent);
  --press: color-mix(in srgb, var(--ink) 9%, transparent);
  --float: 0 0 0 .5px color-mix(in srgb, var(--ink) 5%, transparent), 0 2px 6px rgb(0 0 0 / 7%), 0 14px 36px -6px rgb(0 0 0 / 18%);
}
.fvo-layer[hidden] { display: none !important }
/* After a send only the receipt stays on the page. */
.fvo-layer.is-idle > :not(.fvo-receipt) { display: none !important }
.fvo-layer:not(.is-idle) > .fvo-receipt { display: none }
*, *::before, *::after { box-sizing: border-box }
svg { display: block; flex: none }
button, textarea { font: inherit; color: inherit; border: 0; background: transparent; padding: 0; margin: 0 }
button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  font-weight: 500;
  cursor: pointer;
  transition: background-color .14s, color .14s, scale .12s, box-shadow .15s;
}
button:disabled { opacity: .45; cursor: default }
button:enabled:active { scale: .97 }
button:focus-visible { outline: 2px solid var(--coral); outline-offset: -2px }
kbd { font: 500 11px var(--mono); padding: 1px 5px; border-radius: 5px; background: var(--seg); color: var(--ink) }

/* Frosted floating chrome */
.fvo-dock, .fvo-popover, .fvo-target-menu, .fvo-pins-menu, .fvo-shortcuts-menu, .fvo-start-hint, .fvo-receipt {
  position: fixed;
  width: max-content;
  max-width: calc(100% - 16px);
  background: var(--glass);
  border: 1px solid var(--border);
  box-shadow: var(--float);
  border-radius: 14px;
  backdrop-filter: blur(20px) saturate(160%);
}
.fvo-dock, .fvo-popover, .fvo-pin, .fvo-redact-box, .fvo-pins-menu, .fvo-shortcuts-menu, .fvo-receipt { pointer-events: auto }
/* Outlines, hints and toasts never catch the mouse, even while a redaction is drawn. */
.fvo-hover-box, .fvo-hover-pill, .fvo-pin-ring, .fvo-start-hint, .fvo-toast, .fvo-redact-preview { pointer-events: none }

/* Hover: neutral ink outline. Coral is kept for what is actually pinned. */
.fvo-hover-box, .fvo-pin-ring { position: fixed; border-radius: 6px; background: transparent }
.fvo-hover-box {
  display: none;
  border: 1.5px solid var(--ink);
  box-shadow: 0 0 0 3px color-mix(in srgb, var(--surface) 55%, transparent);
}
.fvo-hover-pill {
  position: fixed;
  display: none;
  align-items: center;
  gap: 7px;
  padding: 5px 8px;
  border-radius: 7px;
  font: 500 11px/14px var(--mono);
  color: var(--on-ink);
  background: var(--ink);
  box-shadow: 0 4px 12px -4px rgb(0 0 0 / 35%);
  white-space: nowrap;
  max-width: min(440px, 100% - 16px);
}
.fvo-hover-pill span, .fvo-popover-tag, .fvo-target-option-title, .fvo-target-option-sub, .fvo-send-label,
.fvo-mt b, .fvo-mt span, .fvo-receipt-text {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.fvo-hover-pill small { opacity: .55; font: inherit }
.fvo-pin-ring { border: 1.5px solid var(--coral); animation: fade .25s ease-out; transition: border-color .42s, background-color .42s }
.fvo-region { background: var(--coral-soft); pointer-events: none }
.fvo-pin-ring.is-resolved { border-color: var(--emerald) }
.fvo-region.is-resolved { background: var(--emerald-soft) }

/* The unified 24px pin: coral disc, white ring, hairline, soft shadow, mono numeral. */
.fvo-pin, .fvo-popover-num, .fvo-mpin {
  display: grid;
  place-items: center;
  border-radius: 50%;
  background: var(--coral);
  color: var(--on-accent);
  font: 600 11.5px/1 var(--mono);
  font-variant-numeric: tabular-nums;
  box-shadow: var(--collar);
}
.fvo-pin {
  position: fixed;
  width: var(--pin-size);
  height: var(--pin-size);
  translate: -50% -50%;
  z-index: 1;
  transition: background-color .42s ease, box-shadow .42s ease, scale .18s var(--spring);
}
.fvo-pin:enabled:hover, .fvo-pin.is-active { scale: 1.12; z-index: 2 }
.fvo-pin:focus-visible { outline-offset: 3px }
.fvo-pin > * { grid-area: 1 / 1 }
.fvo-pin-n { transition: transform .25s ease, opacity .2s ease }
.fvo-pin-ck { width: 13px; height: 13px }
.fvo-pin-ck path { stroke-dasharray: 24; stroke-dashoffset: 24; transition: stroke-dashoffset .32s ease .16s }
.fvo-pin.is-resolved, .fvo-popover-num.is-resolved, .fvo-mpin.is-resolved {
  background: var(--emerald);
  box-shadow: 0 0 0 2px var(--pin-ring), 0 0 0 3px var(--pin-hairline), 0 4px 10px -1px rgb(47 168 90 / 45%), 0 1px 2px rgb(0 0 0 / 20%);
}
.fvo-pin.is-resolved .fvo-pin-n { transform: scale(.3); opacity: 0 }
.fvo-pin.is-resolved .fvo-pin-ck path { stroke-dashoffset: 0 }
.fvo-pin.is-drop { animation: drop .56s cubic-bezier(.2,.9,.3,1.25) both }

/* Note popover */
.fvo-popover {
  display: none;
  z-index: 5;
  width: 300px;
  padding: 10px;
  max-height: calc(100% - 16px);
  overflow: auto;
  overscroll-behavior: contain;
  background: var(--surface);
  animation: popin .18s cubic-bezier(.2,.9,.3,1.1);
}
.fvo-popover-head, .fvo-popover-foot, .fvo-popover-meta {
  display: flex;
  align-items: center;
  gap: 8px;
  justify-content: space-between;
  min-width: 0;
}
.fvo-popover-head { margin-bottom: 8px }
.fvo-popover-num { flex: none; width: 20px; height: 20px; font-size: 10.5px; box-shadow: 0 0 0 1.5px var(--pin-ring), 0 0 0 2.5px var(--pin-hairline) }
.fvo-popover-tag { background: var(--seg); padding: 4px 7px; color: var(--ink); border-radius: 6px; font: 500 11.5px/1 var(--mono) }
.fvo-icon-btn { color: var(--secondary); width: 26px; height: 26px; flex: none; border-radius: 7px }
.fvo-icon-btn:enabled:hover { background: var(--seg); color: var(--ink) }
.fvo-note-input {
  width: 100%;
  display: block;
  padding: 8px 10px;
  font-size: 13.5px;
  line-height: 1.4;
  min-height: 62px;
  max-height: min(38vh, 230px);
  resize: none;
  outline: none;
  user-select: text;
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 9px;
  transition: border-color .15s, box-shadow .15s;
}
.fvo-note-input:focus { border-color: var(--border-strong); box-shadow: 0 0 0 3px var(--seg) }
.fvo-note-input::placeholder { color: var(--tertiary) }
.fvo-resolution-banner {
  align-items: center;
  gap: 7px;
  padding: 7px 9px;
  margin-bottom: 8px;
  border-radius: 8px;
  background: var(--emerald-soft);
  font-size: 12.5px;
  overflow-wrap: anywhere;
  max-height: 22vh;
  overflow: auto;
}
.fvo-resolution-banner svg { color: var(--emerald) }
.fvo-popover-foot { margin-top: 8px; gap: 6px }
.fvo-hint { font-size: 11.5px; color: var(--tertiary); line-height: 1.6 }
.fvo-hint b { font: 500 11px var(--mono); padding: 1px 5px; background: var(--seg); border-radius: 5px; color: var(--ink); white-space: nowrap }
.fvo-save-btn { height: 28px; padding: 0 12px; border-radius: 8px; font-size: 12.5px; background: var(--ink); color: var(--on-ink) }
.fvo-save-btn:enabled:hover { background: color-mix(in srgb, var(--ink) 84%, var(--bg)) }

/* Toolbar: [● N pins ▾] [Pin | Redact] · [Copy] [Send to agent ▾] × */
.fvo-dock {
  z-index: 3;
  inset: auto 0 22px;
  margin: auto;
  display: flex;
  align-items: center;
  gap: 2px;
  padding: 5px;
  white-space: nowrap;
  cursor: grab;
  touch-action: none;
  transition: box-shadow .2s;
}
/* Filter only the glass: a filtered dock would trap the fixed target menu inside it. */
.fvo-dock { background: transparent; backdrop-filter: none }
.fvo-dock::before {
  content: '';
  position: absolute;
  inset: 0;
  z-index: -1;
  border-radius: inherit;
  background: var(--glass);
  backdrop-filter: blur(20px) saturate(160%);
}
.fvo-dock.is-dragging { cursor: grabbing; box-shadow: var(--float), 0 24px 50px -12px rgb(0 0 0 / 28%) }
.fvo-dock-btn {
  height: 32px;
  padding: 0 10px;
  border-radius: 9px;
  gap: 7px;
  font-size: 13px;
  color: var(--ink);
  flex: none;
}
.fvo-dock-btn:enabled:hover, .fvo-dock-btn[aria-expanded="true"] { background: var(--seg) }
.fvo-dock-btn.is-icon { width: 32px; padding: 0; color: var(--secondary) }
.fvo-dock-btn.is-icon:enabled:hover { color: var(--ink) }
.fvo-count { font-variant-numeric: tabular-nums }
.fvo-count[aria-busy=true] { opacity: .6 }
.fvo-chev { color: var(--tertiary); margin-left: -2px; display: flex }
.fvo-tools { display: flex; padding: 2px; border-radius: 10px; background: var(--seg); flex: none }
.fvo-tools .fvo-dock-btn { height: 28px; padding: 0 10px; border-radius: 8px; gap: 6px; color: var(--secondary) }
.fvo-tools .fvo-dock-btn:enabled:hover { background: transparent; color: var(--ink) }
.fvo-tools .fvo-dock-btn.is-active, .fvo-tools .fvo-dock-btn.is-active:enabled:hover {
  background: var(--surface);
  color: var(--ink);
  box-shadow: 0 1px 2px rgb(0 0 0 / 10%), 0 0 0 .5px var(--border-strong);
}
.fvo-divider { width: 1px; height: 18px; background: var(--border-strong); margin: 0 5px; flex: none }

/* Status dots: hollow queued, solid coral open, half coral read, emerald done. */
.fvo-dot, .fvo-target-option-dot {
  position: relative;
  width: 12px;
  height: 12px;
  border-radius: 50%;
  flex: none;
  display: grid;
  place-items: center;
}
.fvo-dot.is-wait { box-shadow: inset 0 0 0 1.5px var(--tertiary) }
.fvo-dot.is-open { background: var(--coral); box-shadow: 0 0 0 2.5px var(--coral-soft) }
.fvo-dot.is-read { box-shadow: inset 0 0 0 1.5px var(--coral); background: linear-gradient(90deg, var(--coral) 50%, transparent 50%) }
.fvo-dot.is-read::after { content: ''; position: absolute; inset: -3px; border-radius: 50%; border: 1.5px solid var(--coral); animation: ping 1.1s ease-out infinite }
.fvo-dot.is-done { background: var(--emerald); color: #fff }
.fvo-target-option-dot { width: 8px; height: 8px; background: var(--tertiary) }
.fvo-target-option-dot.is-live { background: var(--emerald) }
.fvo-target-option-dot.is-idle { background: transparent; box-shadow: inset 0 0 0 1.5px var(--tertiary) }

/* Send split button. Ink, never coral: coral belongs to pins. */
.fvo-send-group { display: flex; margin-left: 2px; border-radius: 9px; background: var(--ink); color: var(--on-ink); flex: none; max-width: min(280px, 46vw) }
.fvo-send-group .fvo-dock-btn { color: var(--on-ink); min-width: 0 }
.fvo-send-btn { padding: 0 11px 0 10px; border-radius: 9px; min-width: 0 }
.fvo-target-picker { display: flex }
.fvo-target-picker .fvo-target-trigger {
  width: 26px;
  padding: 0;
  border-radius: 0 9px 9px 0;
  border-left: 1px solid color-mix(in srgb, var(--on-ink) 20%, transparent);
}
.fvo-send-group:has(.fvo-target-picker) .fvo-send-btn { border-radius: 9px 0 0 9px }
.fvo-send-group .fvo-dock-btn:enabled:hover, .fvo-target-picker.is-open .fvo-target-trigger { background: color-mix(in srgb, var(--ink) 84%, var(--bg)) }
.fvo-send-group .fvo-dock-btn:disabled { opacity: .55 }
/* Sent is not resolved: the check stays ink. Emerald is kept for resolved pins. */
.fvo-send-group.is-success .fvo-send-btn:disabled { opacity: 1 }
.fvo-target-chevron { display: flex; transition: rotate .15s }
.fvo-target-picker.is-open .fvo-target-chevron { rotate: 180deg }
.fvo-send-btn[aria-busy=true]:disabled { opacity: .8 }
.fvo-spin { width: 13px; height: 13px; border: 1.5px solid color-mix(in srgb, var(--on-ink) 35%, transparent); border-top-color: var(--on-ink); border-radius: 50%; animation: spin .65s linear infinite }
.fvo-cdot { width: 12px; height: 12px; border-radius: 50%; box-shadow: inset 0 0 0 1.5px color-mix(in srgb, var(--on-ink) 60%, transparent) }

/* Menus from the toolbar */
.fvo-target-menu, .fvo-pins-menu, .fvo-shortcuts-menu {
  display: none;
  z-index: 6;
  padding: 6px;
  width: 272px;
  overflow-y: auto;
  overscroll-behavior: contain;
  text-align: left;
  color: var(--ink);
  background: var(--surface);
  cursor: default;
}
.fvo-shortcuts-menu { width: 244px; padding: 6px 8px 8px }
.fvo-target-menu.is-open, .fvo-pins-menu.is-open, .fvo-shortcuts-menu.is-open { display: block; animation: popin .16s cubic-bezier(.2,.9,.3,1.1) }
.fvo-shortcut-list { display: grid; gap: 2px }
.fvo-shortcut-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 5px 8px;
  border-radius: 7px;
  font-size: 12.5px;
  color: var(--ink);
}
.fvo-shortcut-keys { display: inline-flex; align-items: center; gap: 3px; flex: none }
.fvo-shortcut-keys kbd {
  min-width: 22px;
  text-align: center;
  padding: 2px 6px;
  box-shadow: inset 0 0 0 1px var(--border);
}
.fvo-menu-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 6px 8px;
  font-size: 11px;
  font-weight: 600;
  letter-spacing: .06em;
  text-transform: uppercase;
  color: var(--tertiary);
}
.fvo-menu-count { font-family: var(--mono); letter-spacing: 0 }
.fvo-menu-list { max-height: 248px; overflow-y: auto }
.fvo-menu-item, .fvo-target-option {
  display: flex;
  align-items: center;
  gap: 10px;
  width: 100%;
  padding: 7px 8px;
  border-radius: 9px;
  text-align: left;
  min-width: 0;
  justify-content: flex-start;
}
.fvo-menu-item:enabled:hover, .fvo-target-option:enabled:hover { background: var(--seg) }
.fvo-mpin { width: 20px; height: 20px; font-size: 10.5px; flex: none; box-shadow: 0 0 0 1.5px var(--pin-ring), 0 0 0 2.5px var(--pin-hairline) }
.fvo-mt { flex: 1; min-width: 0; display: grid }
.fvo-mt b { font-weight: 500; font-size: 13px }
.fvo-mt b.is-empty { color: var(--tertiary); font-weight: 400 }
.fvo-mt span { font: 11px var(--mono); color: var(--secondary) }
.fvo-menu-empty { padding: 12px 8px 14px; color: var(--secondary); font-size: 12.5px; white-space: normal }
.fvo-menu-foot { display: flex; gap: 6px; padding: 6px 2px 2px; margin-top: 4px; border-top: 1px solid var(--border) }
.fvo-menu-foot button { flex: 1; height: 32px; border-radius: 8px; font-size: 13px; color: var(--secondary) }
.fvo-menu-foot button:enabled:hover { background: var(--seg); color: var(--ink) }
/* Destructive stays neutral until armed, then red. Never coral. */
.fvo-menu-foot .fvo-clear-btn.is-armed, .fvo-menu-foot .fvo-clear-btn.is-armed:enabled:hover { background: var(--danger); color: #fff }
.fvo-target-option { justify-content: space-between }
.fvo-target-option.is-selected .fvo-target-option-check { color: var(--ink) }
.fvo-target-option-main { min-width: 0; flex: 1 }
.fvo-target-option-row { display: flex; gap: 8px; align-items: center; font-size: 13px }
.fvo-target-option-sub { display: block; color: var(--secondary); font-weight: 400; margin-top: 1px; font-size: 11px }
.fvo-target-menu-divider { height: 1px; background: var(--border); margin: 5px }
.fvo-target-empty { color: var(--secondary); padding: 10px 8px; overflow-wrap: anywhere; white-space: normal; font-size: 12.5px }

/* Start hint and toasts sit beside the toolbar */
.fvo-start-hint {
  z-index: 2;
  display: flex;
  align-items: center;
  gap: 4px;
  padding: 6px 11px;
  border-radius: 999px;
  font-size: 12px;
  color: var(--secondary);
  pointer-events: none;
  white-space: nowrap;
  animation: fade .2s ease-out;
}
.fvo-start-hint b { color: var(--ink); font-weight: 500 }
.fvo-start-hint[hidden] { display: none !important }
.fvo-toast {
  position: fixed;
  z-index: 4;
  display: flex;
  align-items: center;
  gap: 8px;
  max-width: calc(100% - 16px);
  padding: 7px 13px 7px 10px;
  border-radius: 999px;
  font-size: 13px;
  font-weight: 500;
  white-space: nowrap;
  color: var(--on-ink);
  background: var(--ink);
  box-shadow: var(--float);
  opacity: 0;
  translate: 0 6px;
  scale: .97;
  visibility: hidden;
  pointer-events: none;
  transition: opacity .2s, translate .25s var(--spring), scale .25s var(--spring), visibility .2s;
}
.fvo-toast.is-visible { opacity: 1; translate: 0; scale: 1; visibility: visible }
.fvo-toast::before { content: ''; width: 8px; height: 8px; flex: none; border-radius: 50%; background: var(--tertiary) }
.fvo-toast.is-success::before { background: var(--on-ink) }
.fvo-toast.is-warn::before { background: var(--coral) }

/* Post-send receipt pill */
.fvo-receipt {
  inset: auto 0 22px;
  margin: auto;
  z-index: 3;
  display: flex;
  align-items: center;
  gap: 8px;
  padding: 4px 4px 4px 11px;
  border-radius: 999px;
  font-size: 12.5px;
  font-weight: 500;
  animation: popin .22s cubic-bezier(.2,.9,.3,1.1);
}
.fvo-receipt-text { max-width: 260px; font-variant-numeric: tabular-nums }
.fvo-receipt-view { height: 26px; padding: 0 10px; border-radius: 999px; background: var(--seg); font-size: 12px }
.fvo-receipt-view:enabled:hover { background: var(--press) }
.fvo-receipt-close { width: 26px; height: 26px; border-radius: 50%; color: var(--secondary) }
.fvo-receipt-close:enabled:hover { background: var(--seg); color: var(--ink) }

/* Redaction: a solid block, the same one the screenshot gets. */
.fvo-layer.is-drawing { pointer-events: auto; cursor: crosshair }
.fvo-redact-preview, .fvo-redact-box {
  position: fixed;
  background: #000;
  border-radius: 3px;
  box-shadow: 0 0 0 1px rgb(255 255 255 / 6%);
}
.fvo-redact-preview { display: none; opacity: .82 }
.fvo-redact-box { animation: redin .28s cubic-bezier(.2,.9,.3,1.1) }
.fvo-pin-ring.fvo-region:not(.is-resolved) { border-style: solid }
.fvo-redact-label {
  position: absolute;
  inset: 0;
  display: grid;
  place-items: center;
  color: rgb(255 255 255 / 55%);
  font: 500 11px/1 var(--font-sans);
  letter-spacing: .02em;
}
.fvo-redact-remove {
  position: absolute;
  top: 4px;
  right: 4px;
  width: 20px;
  height: 20px;
  font-size: 15px;
  color: #fff;
  border-radius: 5px;
  background: rgb(255 255 255 / 14%);
  opacity: 0;
}
.fvo-redact-box:hover button, .fvo-redact-remove:focus-visible { opacity: 1 }
.fvo-redact-remove:enabled:hover { background: rgb(255 255 255 / 26%) }

@keyframes spin { to { rotate: 360deg } }
@keyframes fade { from { opacity: 0 } }
@keyframes popin { from { opacity: 0; translate: 0 4px; scale: .98 } }
@keyframes ping { from { scale: .7; opacity: .7 } to { scale: 1.5; opacity: 0 } }
@keyframes redin { from { clip-path: inset(0 100% 0 0) } to { clip-path: inset(0) } }
@keyframes drop {
  0% { transform: translateY(-18px) scale(.35); opacity: 0 }
  55% { transform: translateY(2px) scale(1.1); opacity: 1 }
  78% { transform: translateY(-1px) scale(.96) }
  100% { transform: none }
}
@media (max-width: 640px) {
  .fvo-dock .fvo-lh, .fvo-start-hint .fvo-hx { display: none }
  .fvo-tools .fvo-dock-btn { padding: 0 8px }
  .fvo-copy-btn { width: 32px; padding: 0 }
  .fvo-dock { bottom: 8px }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation: none !important; transition: none !important }
}
`;

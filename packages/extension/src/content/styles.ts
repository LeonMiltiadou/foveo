export const OVERLAY_CSS = `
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
  --accent: #38bdf8;
  --green: #67dfaf;
  --ink: #0f172a;
  --text: #f8fafc;
  --muted: #b0b0ba;
  --line: #ffffff20;
  --shadow: 0 0 0 1px #08080c55, 0 3px 8px #0003, 0 15px 38px #0004;
  position: fixed;
  inset: 0;
  overflow: clip;
  color-scheme: dark;
  color: var(--text);
  font: 13px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Arial, sans-serif;
  -webkit-font-smoothing: antialiased;
  user-select: none;
}
*, *::before, *::after { box-sizing: border-box }
button, textarea { font: inherit; color: inherit; border: 0; background: transparent; padding: 0; margin: 0 }
button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  font-weight: 600;
  cursor: pointer;
  transition: background-color .15s, color .15s, scale .15s, box-shadow .15s;
}
button:disabled { opacity: .48; cursor: default }
button:enabled:hover { background-color: #ffffff12 }
button:enabled:active { scale: .96 }
button:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px }
.fvo-dock, .fvo-popover, .fvo-target-menu, .fvo-hover-pill, .fvo-toast {
  position: fixed;
  width: max-content;
  max-width: calc(100% - 16px);
  background: #1e293b;
  border: 1px solid var(--line);
  box-shadow: var(--shadow);
  border-radius: 15px;
}
.fvo-dock, .fvo-popover, .fvo-pin, .fvo-redact-box { pointer-events: auto }
.fvo-hover-box, .fvo-pin-ring {
  position: fixed;
  border: 1.5px solid var(--accent);
  box-shadow: 0 0 0 1px #0c4a6e44;
  border-radius: 5px;
  background: #38bdf812;
}
.fvo-hover-box { display: none; background: #38bdf81a }
.fvo-hover-pill {
  display: none;
  align-items: center;
  gap: 9px;
  padding: 6px 10px;
  border-radius: 8px;
  font: 12px/16px ui-monospace, monospace;
  color: #7dd3fc;
  white-space: nowrap;
  max-width: min(440px, 100% - 16px);
}
.fvo-hover-pill span, .fvo-popover-tag, .fvo-target-label, .fvo-target-option-title, .fvo-target-option-sub {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.fvo-hover-pill small { color: #e2e2e8; font: 11px/16px system-ui; padding-left: 9px; border-left: 1px solid var(--line) }
.fvo-pin-ring { border-style: dashed; background: transparent }
.fvo-region { border-width: 2px; border-radius: 2px; background: #38bdf80d; pointer-events: none }
.fvo-pin-ring.is-resolved { border-color: var(--green) }
.fvo-pin, .fvo-popover-num {
  display: grid;
  place-items: center;
  width: 26px;
  height: 26px;
  background: var(--accent);
  color: var(--ink);
  font: 700 13px/1 Arial, sans-serif;
  border-radius: 50%;
  font-variant-numeric: tabular-nums;
}
.fvo-pin {
  position: fixed;
  translate: -50% -50%;
  box-shadow: 0 0 0 2px white, 0 0 0 3px #0f172ae6, 0 3px 9px 2px #0005;
  z-index: 1;
}
.fvo-pin.is-resolved, .fvo-popover-num.is-resolved { background: var(--green); color: #102a20 }
.fvo-pin:hover, .fvo-pin.is-active { scale: 1.12; z-index: 2 }
.fvo-pin:enabled:hover { background-color: #7dd3fc }
.fvo-pin.is-resolved:enabled:hover { background-color: #94f4cd }
.fvo-pin.is-active { box-shadow: 0 0 0 2px white, 0 0 0 3px #0f172a, 0 0 0 7px #38bdf855, 0 5px 15px #0006 }
.fvo-popover {
  display: none;
  z-index: 5;
  width: 340px;
  max-height: calc(100% - 16px);
  overflow: auto;
  overscroll-behavior: contain;
  animation: appear .14s ease-out;
}
.fvo-popover-head, .fvo-popover-foot, .fvo-popover-meta {
  display: flex;
  align-items: center;
  gap: 9px;
  justify-content: space-between;
  min-width: 0;
}
.fvo-popover-head { padding: 11px 11px 0 14px }
.fvo-popover-num { flex: none; width: 22px; height: 22px; font-size: 12px }
.fvo-popover-tag { background: #ffffff0a; padding: 3px 7px; color: #dddde5; border-radius: 5px; font: 12px/16px ui-monospace, monospace }
.fvo-icon-btn { color: var(--muted); width: 28px; height: 28px; flex: none; border-radius: 6px }
.is-danger:enabled:hover { color: #ff9d90; background: #ff686819 }
.fvo-note-input {
  width: 100%;
  display: block;
  padding: 10px 15px 14px;
  font-size: 14px;
  line-height: 21px;
  min-height: 66px;
  max-height: min(38vh, 230px);
  resize: none;
  outline: none;
  user-select: text;
}
.fvo-note-input::placeholder { color: #9999a4 }
.fvo-resolution-banner { margin: 0 14px 12px; color: var(--green); overflow-wrap: anywhere; max-height: 22vh; overflow: auto }
.fvo-popover-foot { border-top: 1px solid var(--line); padding: 9px 11px 9px 14px; gap: 6px }
.fvo-hint { font-size: 11px; color: var(--muted); line-height: 1.6 }
.fvo-hint b { font-weight: 600; color: #e7e7ec; white-space: nowrap }
.fvo-dock {
  z-index: 3;
  inset: auto 0 22px;
  margin: auto;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  flex-wrap: wrap;
  padding: 7px;
  font-size: 12px;
}
.fvo-start-hint { padding: 0 6px; color: #dbdbe3 }
.fvo-drag-handle { touch-action: none; cursor: grab; padding: 9px 5px; display: flex; color: #93939e }
.fvo-drag-handle:active { cursor: grabbing }
.fvo-status-pill {
  display: flex;
  align-items: center;
  gap: 7px;
  font-size: 12px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
  background: #ffffff0b;
  border-radius: 20px;
  padding: 6px 10px;
}
.fvo-dot, .fvo-target-option-dot { width: 7px; height: 7px; border-radius: 50%; background: #90909b; flex: none }
.is-connected, .is-live { background: var(--green); box-shadow: 0 0 0 3px #67dfaf14 }
.is-unauthorized, .is-idle { background: #ffca75 }
.fvo-divider { height: 20px; width: 1px; background: var(--line); margin: 0 4px }
.fvo-dock-btn, .fvo-save-btn { height: 34px; padding: 0 10px; white-space: nowrap; border-radius: 9px }
.fvo-dock-btn.is-icon { width: 34px; padding: 0; color: var(--muted) }
.fvo-dock-btn.is-active { background: #38bdf826; color: #7dd3fc }
.fvo-save-btn, .fvo-dock-btn.is-primary {
  background: var(--accent) linear-gradient(#ffffff16, transparent);
  color: var(--ink);
  box-shadow: inset 0 1px #ffffff38, 0 1px 3px #0003;
}
.fvo-save-btn { height: 29px; font-size: 12px }
.fvo-save-btn:enabled:hover, .fvo-dock-btn.is-primary:enabled:hover { background-color: #7dd3fc }
.fvo-save-btn:focus-visible, .fvo-dock-btn.is-primary:focus-visible { outline-color: var(--ink) }
.fvo-send-btn.is-success { background: var(--green); opacity: 1 }
.fvo-send-btn[aria-busy=true] { opacity: 1 }
.fvo-send-btn[aria-busy=true]::before {
  content: ''; width: 12px; height: 12px; border: 1.5px solid #0f172a44;
  border-top-color: currentColor; border-radius: 50%; animation: spin .65s linear infinite;
}
.fvo-done-btn, .fvo-target-trigger { background-color: #ffffff0c; border: 1px solid var(--line) }
.fvo-copy-btn { min-width: 77px }
.fvo-layer.is-redacting { pointer-events: auto; cursor: crosshair }
.fvo-redact-preview, .fvo-redact-box {
  position: fixed;
  border: 1.5px dashed #bae6fd;
  background: repeating-linear-gradient(-45deg,#0f172a 0 4px,#1e293b 4px 8px);
  box-shadow: 0 0 0 1px #0f172a99;

  border-radius: 5px;
}
.fvo-redact-preview { display: none }
.fvo-redact-label {
  position: absolute;
  inset: 0;
  display: grid;
  place-items: center;
  color: white;
  font: 600 11px/1 system-ui;
  text-shadow: 0 1px 3px black;
}
.fvo-redact-remove {
  position: absolute;
  top: -1px;
  right: -1px;
  width: 23px;
  height: 23px;
  font-size: 17px;
  background: #1e293b;
  border: 1px solid #bae6fd;
  border-radius: 6px;
  opacity: 0;
}
.fvo-redact-box:hover button, .fvo-redact-remove:focus-visible { opacity: 1; background: #1e293b }
.fvo-target-trigger { max-width: min(175px, 70vw) }
.fvo-target-trigger svg { flex: none }
.fvo-target-trigger.is-targeted, .fvo-target-picker.is-open .fvo-target-trigger { color: #7dd3fc }
.fvo-target-chevron { transition: rotate .15s }
.fvo-target-picker.is-open .fvo-target-chevron { rotate: 180deg }
.fvo-target-menu {
  display: none;
  padding: 6px;
  width: 288px;
  overflow-y: auto;
  overscroll-behavior: contain;
  text-align: left;
  border-radius: 13px;
}
.fvo-target-menu.is-open { display: block; animation: appear .14s ease-out }
.fvo-target-option {
  display: flex;
  width: 100%;
  justify-content: space-between;
  padding: 9px 10px;
  border-radius: 8px;
  text-align: left;
}
.fvo-target-option.is-selected { color: #7dd3fc; background: #38bdf810 }
.fvo-target-option-main { min-width: 0 }
.fvo-target-option-row { display: flex; gap: 8px; align-items: center; font-size: 13px }
.fvo-target-option-sub { display: block; color: var(--muted); font-weight: 400; margin-top: 2px; font-size: 11px }
.fvo-target-menu-divider { height: 1px; background: var(--line); margin: 5px }
.fvo-target-empty { color: var(--muted); padding: 10px; overflow-wrap: anywhere }
.fvo-toast {
  z-index: 4;
  display: flex;
  align-items: center;
  gap: 9px;
  font-size: 12px;
  padding: 10px 15px;
  overflow-wrap: anywhere;
  border-radius: 12px;
  opacity: 0;
  translate: 0 4px;
  visibility: hidden;
  transition: opacity .16s, translate .16s, visibility .16s;
}
.fvo-toast.is-visible { opacity: 1; translate: 0; visibility: visible }
.fvo-toast::before { content: ''; width: 7px; height: 7px; flex: none; border-radius: 50%; background: var(--accent) }
.fvo-toast.is-success::before { background: var(--green) }
@keyframes spin { to { rotate: 360deg } }
@keyframes appear { from { opacity: 0; translate: 0 3px } }
@media (max-width: 650px) {
  .fvo-dock { bottom: 8px; gap: 3px }
  .fvo-divider { display: none }
  .fvo-dock-btn { padding: 0 7px }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before { animation: none !important; transition: none !important }
}
`;

import studio from '../shared/studio.css';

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
  font: 13px/1.45 var(--studio-font);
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
  transition: scale .12s, box-shadow .15s;
}
button:disabled { opacity: .48; cursor: default }
button:enabled:hover { background-color: var(--hover) }
button:enabled:active { scale: .96 }
button:focus-visible { outline: 2px solid var(--accent); outline-offset: -2px }
.fvo-dock, .fvo-popover, .fvo-target-menu, .fvo-hover-pill, .fvo-toast, .fvo-start-hint {
  position: fixed;
  width: max-content;
  max-width: calc(100% - 16px);
  background: var(--surface);
  border: 1px solid var(--edge);
  box-shadow: var(--shadow);
  border-radius: 14px;
}
.fvo-dock, .fvo-popover, .fvo-pin, .fvo-redact-box { pointer-events: auto }
.fvo-hover-box, .fvo-pin-ring {
  position: fixed;
  border: 1.5px solid var(--accent);
  box-shadow: 0 0 0 1px #ffffff90;
  border-radius: 5px;
  background: transparent;
}
.fvo-hover-box { display: none; background: color-mix(in srgb, var(--accent) 6%, transparent) }
.fvo-hover-pill {
  display: none;
  align-items: center;
  gap: 9px;
  padding: 6px 10px;
  border-radius: 8px;
  font: 12px/16px var(--mono);
  color: var(--ink);
  white-space: nowrap;
  max-width: min(440px, 100% - 16px);
}
.fvo-hover-pill span, .fvo-popover-tag, .fvo-target-label, .fvo-target-option-title, .fvo-target-option-sub {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.fvo-hover-pill small { color: var(--muted); font: 11px/16px system-ui; padding-left: 9px; border-left: 1px solid var(--line) }
.fvo-pin-ring { border-style: dashed; border-color: var(--pin); background: transparent }
.fvo-region { border-width: 2px; border-radius: 2px; background: color-mix(in srgb, var(--pin) 4%, transparent); pointer-events: none }
.fvo-pin-ring.is-resolved { border-color: var(--green) }
.fvo-pin, .fvo-popover-num {
  display: grid;
  place-items: center;
  width: 26px;
  height: 26px;
  background: var(--pin);
  color: white;
  font: 700 13px/1 var(--studio-font);
  border-radius: 50%;
  font-variant-numeric: tabular-nums;
}
.fvo-pin {
  position: fixed;
  translate: -50% -50%;
  box-shadow: var(--collar);
  z-index: 1;
}
.fvo-pin:enabled:hover { background: var(--pin) }
.fvo-pin.is-resolved, .fvo-pin.is-resolved:enabled:hover, .fvo-popover-num.is-resolved { background: var(--green) }
.fvo-pin:hover, .fvo-pin.is-active { scale: 1.1; z-index: 2 }
.fvo-pin:focus-visible { outline-offset: 3px }
.fvo-popover {
  display: none;
  z-index: 5;
  width: 328px;
  max-height: calc(100% - 16px);
  overflow: auto;
  overscroll-behavior: contain;
  animation: appear .14s ease-out;
}
.fvo-popover-head, .fvo-popover-foot, .fvo-popover-meta {
  display: flex;
  align-items: center;
  gap: 8px;
  justify-content: space-between;
  min-width: 0;
}
.fvo-popover-head { padding: 11px 11px 0 14px }
.fvo-popover-num { flex: none; width: 22px; height: 22px; font-size: 12px }
.fvo-popover-tag { background: var(--chrome); padding: 2px 7px; color: var(--muted); border-radius: 5px; font: 11px/16px var(--mono) }
.fvo-icon-btn { color: var(--muted); width: 28px; height: 28px; flex: none; border-radius: 6px }
.is-danger:enabled:hover { color: var(--pin); background: #ff686819 }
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
.fvo-note-input::placeholder { color: var(--muted) }
.fvo-resolution-banner { margin: 0 14px 12px; color: var(--muted); overflow-wrap: anywhere; max-height: 22vh; overflow: auto }
.fvo-popover-foot { border-top: 1px solid var(--line); padding: 9px 11px 9px 14px; gap: 6px }
.fvo-hint { font-size: 11px; color: var(--muted); line-height: 1.6 }
.fvo-hint b { font: 11px var(--mono); padding: 2px 4px; background: var(--chrome); border: 1px solid var(--line); border-radius: 4px; color: var(--ink); white-space: nowrap }
/* Filter only the glass. The target menu stays fixed to the viewport. */
.fvo-dock::before {
  content: '';
  position: absolute;
  inset: 0;
  z-index: -1;
  border-radius: inherit;
  background: color-mix(in srgb, var(--surface) 90%, transparent);
  backdrop-filter: blur(20px);
}
.fvo-dock {
  background: transparent;
  z-index: 3;
  inset: auto 0 22px;
  margin: auto;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  flex-wrap: wrap;
  padding: 6px;
  font-size: 12px;
}
.fvo-mark { flex: none; margin-right: 2px }
.fvo-start-hint {
  z-index: 2;
  padding: 6px 12px;
  border-radius: 999px;
  font-size: 12px;
  font-weight: 500;
  color: var(--muted);
  background: color-mix(in srgb, var(--surface) 94%, transparent);
  backdrop-filter: blur(16px);
  pointer-events: none;
  animation: appear .16s ease-out;
}
.fvo-start-hint[hidden] { display: none !important }
.fvo-drag-handle { touch-action: none; cursor: grab; padding: 8px 4px; display: flex; color: var(--tertiary) }
.fvo-drag-handle:active { cursor: grabbing }
.fvo-status-pill {
  display: flex;
  align-items: center;
  gap: 6px;
  font-size: 12px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
  color: var(--muted);
  padding: 4px 8px 4px 4px;
}
.fvo-tools {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  padding: 2px;
  border-radius: 10px;
  background: var(--chrome);
  border: 1px solid var(--line);
}
.fvo-tools .fvo-dock-btn {
  height: 28px;
  padding: 0 9px;
  border-radius: 8px;
  color: var(--muted);
  font-weight: 550;
}
.fvo-tools .fvo-dock-btn:enabled:hover { color: var(--ink); background: transparent }
.fvo-tools .fvo-dock-btn.is-active, .fvo-tools .fvo-dock-btn.is-active:enabled:hover {
  background: light-dark(var(--surface), #2f2f35);
  color: var(--ink);
  font-weight: 600;
  box-shadow: 0 1px 2px rgb(0 0 0 / 10%), 0 0 0 0.5px var(--line);
}
.fvo-tools .fvo-dock-btn.is-active svg { color: var(--accent) }
.fvo-dot, .fvo-target-option-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--tertiary); flex: none }
.is-connected, .is-live { background: var(--green) }
.is-unauthorized, .is-idle { background: var(--queued) }
.fvo-divider { height: 18px; width: 1px; background: var(--line); margin: 0 3px }
.fvo-dock-btn, .fvo-save-btn { height: 32px; padding: 0 10px; white-space: nowrap; border-radius: 9px }
.fvo-dock-btn.is-icon { width: 32px; padding: 0; color: var(--muted) }
.fvo-dock-btn.is-subtle { color: var(--muted); font-weight: 550 }
.fvo-dock-btn.is-subtle:enabled:hover { color: var(--ink) }
.fvo-dock-btn[hidden] { display: none !important }
.fvo-save-btn, .fvo-dock-btn.is-primary {
  background: var(--ink);
  color: var(--inverse);
  box-shadow: 0 1px 2px #0001;
}
.fvo-dock-btn.is-primary:disabled {
  background: var(--hover);
  color: var(--muted);
  box-shadow: none;
  opacity: 1;
}
.fvo-save-btn { height: 29px; font-size: 12px }
.fvo-save-btn:enabled:hover, .fvo-dock-btn.is-primary:enabled:hover {
  background: color-mix(in srgb, var(--ink) 90%, var(--paper));
}
.fvo-save-btn:focus-visible, .fvo-dock-btn.is-primary:focus-visible { outline-offset: 1px }
.fvo-send-btn.is-success { opacity: 1 }
.fvo-send-btn[aria-busy=true] { opacity: 1 }
.fvo-send-btn[aria-busy=true]::before {
  content: ''; width: 12px; height: 12px; border: 1.5px solid var(--tertiary);
  border-top-color: currentColor; border-radius: 50%; animation: spin .65s linear infinite;
}
.fvo-done-btn { background: transparent; border: 1px solid var(--line); color: var(--ink); font-weight: 550 }
.fvo-target-trigger { background-color: var(--chrome); border: 1px solid var(--line) }
.fvo-copy-btn { min-width: 74px }
.fvo-layer.is-drawing { pointer-events: auto; cursor: crosshair }
.fvo-redact-preview, .fvo-redact-box {
  position: fixed;
  border: 1.5px dashed white;
  background: #1d1d1f;
  box-shadow: 0 0 0 1px #0006;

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
  background: var(--surface);
  border: 1px solid white;
  border-radius: 6px;
  opacity: 0;
}
.fvo-redact-box:hover button, .fvo-redact-remove:focus-visible { opacity: 1; background: var(--surface) }
.fvo-target-trigger { max-width: min(175px, 70vw) }
.fvo-target-trigger svg { flex: none }
.fvo-target-trigger.is-targeted, .fvo-target-picker.is-open .fvo-target-trigger { color: var(--accent) }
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
.fvo-target-option.is-selected { color: var(--accent); background: var(--chrome) }
.fvo-target-option-main { min-width: 0 }
.fvo-target-option-row { display: flex; gap: 8px; align-items: center; font-size: 13px }
.fvo-target-option-sub { display: block; color: var(--muted); font-weight: 400; margin-top: 2px; font-size: 11px }
.fvo-target-menu-divider { height: 1px; background: var(--line); margin: 5px }
.fvo-target-empty { color: var(--muted); padding: 10px; overflow-wrap: anywhere }
.fvo-toast {
  background: var(--ink);
  color: var(--inverse);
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
.fvo-toast::before { content: ''; width: 6px; height: 6px; flex: none; border-radius: 50%; background: var(--accent) }
.fvo-toast.is-success::before { background: var(--green) }
@keyframes spin { to { rotate: 360deg } }
@keyframes appear { from { opacity: 0; translate: 0 3px } }
@media (max-width: 720px) {
  .fvo-dock-btn { padding: 0 7px }
  .fvo-dock-btn[data-tool] svg { display: none }
  .fvo-status-pill { padding-inline: 4px }
}
@media (max-width: 600px) {
  .fvo-dock { bottom: 8px; gap: 3px }
  .fvo-divider, .fvo-mark { display: none }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before { animation: none !important; transition: none !important }
}
`;

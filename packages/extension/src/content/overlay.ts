import { batchPrompt } from '../../../mcp/src/prompt';
import type {
  BoundingBox,
  PlacedPin,
  ViewPosition,
  BridgeConnectionState,
  BridgeHealthResult,
  BridgeTargetsResult,
  ComponentHint,
  ConsoleErrorEntry,
  ContentMessage,
  DispatchTarget,
  LocalPin,
  RedactionBox,
  SendPinsResult,
} from '../shared/types';
import { networkErrors } from '../../../mcp/src/network';
import { currentView, takeSnapshot, canReuse, type Snapshot } from './captures';
import { regionContext, extractElementContext, formatElementPill, formatStandalonePrompt } from './domContext';
import { OVERLAY_CSS } from './styles';

interface PinWithElement extends LocalPin {
  placed: PlacedPin;
  snapshot?: Snapshot;
  domElement: Element | null;
  remoteIds: string[];
  isNew?: boolean;
}

interface OverlayWindow extends Window {
  __foveoController?: FoveoOverlay;
}

function clamp(value: number, size: number, limit: number): number {
  return Math.max(8, Math.min(value, limit - size - 8));
}

const HOST_ID = 'foveo-root';

function queryMainBridgeComponent(el: Element): ComponentHint {
  try {
    el.setAttribute('data-fvo-inspect', '1');
    el.removeAttribute('data-fvo-inspect-result');
    window.dispatchEvent(new Event('foveo:inspect'));
    const raw = el.getAttribute('data-fvo-inspect-result');
    el.removeAttribute('data-fvo-inspect');
    el.removeAttribute('data-fvo-inspect-result');
    if (raw) {
      return JSON.parse(raw) as ComponentHint;
    }
  } catch {
    el.removeAttribute('data-fvo-inspect');
    el.removeAttribute('data-fvo-inspect-result');
  }
  return {};
}

function queryMainBridgeErrors() {
  try {
    document.documentElement.removeAttribute('data-fvo-errors');
    window.dispatchEvent(new Event('foveo:get-errors'));
    const raw = document.documentElement.getAttribute('data-fvo-errors');
    document.documentElement.removeAttribute('data-fvo-errors');
    if (raw) {
      const parsed = JSON.parse(raw);
      return {
        consoleErrors: Array.isArray(parsed.errors) ? parsed.errors as ConsoleErrorEntry[] : [],
        networkErrors: networkErrors(parsed.failures),
      };
    }
  } catch {
    document.documentElement.removeAttribute('data-fvo-errors');
  }
  return { consoleErrors: [], networkErrors: [] };
}

class FoveoOverlay {
  private static readonly AUTO_EXIT_DELAY_MS = 2600;

  private active = false;
  private tool: 'pin' | 'region' | 'redact' = 'pin';
  private bridgeState: BridgeConnectionState = 'unconfigured';
  private pins: PinWithElement[] = [];
  private redactions: RedactionBox[] = [];
  private activePinId: string | null = null;
  private hoveredEl: Element | null = null;
  private hoverRaf: number | null = null;
  private syncTimer: number | null = null;
  private toastTimer: number | null = null;
  private autoExitTimer: number | null = null;
  private annotationEpoch = 0;
  private sentToBridge = false;
  private isSending = false;
  private pendingCaptures = 0;

  // Opt-in targets webhook state (inactive and unmounted by default)
  private targetsEnabled = false;
  private targets: DispatchTarget[] = [];
  private targetsError: string | undefined;
  // null means local inbox. An unreadable preference still requires a choice.
  private selectedTargetId: string | null | undefined;
  private originTargetLoaded = false;
  private targetMenuOpen = false;
  private targetPickerEl: HTMLDivElement | null = null;
  private targetTriggerBtn: HTMLButtonElement | null = null;
  private targetLabelEl: HTMLSpanElement | null = null;
  private targetMenuEl: HTMLDivElement | null = null;

  // Pin and Redact share one drag gesture.
  private dragStart: { x: number; y: number } | null = null;

  // Dock drag state
  private dockDrag: { offsetX: number; offsetY: number } | null = null;
  private dockCustomPos: { left: number; top: number } | null = null;

  // Shadow DOM nodes
  private host: HTMLDivElement | null = null;
  private shadow: ShadowRoot | null = null;
  private layer!: HTMLDivElement;
  private hoverBox!: HTMLDivElement;
  private hoverPill!: HTMLDivElement;
  private redactLayer!: HTMLDivElement;
  private dragPreview!: HTMLDivElement;
  private pinsLayer!: HTMLDivElement;
  private popover!: HTMLDivElement;
  private popoverNum!: HTMLSpanElement;
  private popoverTag!: HTMLSpanElement;
  private popoverDeleteBtn!: HTMLButtonElement;
  private noteInput!: HTMLTextAreaElement;
  private resolutionBanner!: HTMLDivElement;
  private popoverSaveBtn!: HTMLButtonElement;
  private dock!: HTMLDivElement;
  private startHintEl!: HTMLDivElement;
  private statusDot!: HTMLSpanElement;
  private pinCountLabel!: HTMLSpanElement;
  private sendBtn!: HTMLButtonElement;
  private copyBtn!: HTMLButtonElement;
  private clearBtn!: HTMLButtonElement;
  private doneBtn!: HTMLButtonElement;
  private toastEl!: HTMLDivElement;

  constructor() {
    chrome.runtime.onMessage.addListener((msg: ContentMessage, _sender, sendResponse) => {
      if (msg.type === 'TOGGLE_PIN_MODE') {
        const next = typeof msg.force === 'boolean' ? msg.force : !this.active;
        if (next) this.activate();
        else this.deactivate();
        sendResponse({ active: this.active, pinCount: this.pins.length });
        return true;
      }
      if (msg.type === 'GET_PIN_MODE_STATE') {
        sendResponse({ active: this.active, pinCount: this.pins.length });
        return true;
      }
      return false;
    });
  }

  private ensureDom(): void {
    if (this.host && document.contains(this.host)) return;

    this.host = document.createElement('div');
    this.host.id = HOST_ID;
    this.shadow = this.host.attachShadow({ mode: 'open' });

    const style = document.createElement('style');
    style.textContent = OVERLAY_CSS;
    this.shadow.appendChild(style);

    this.layer = document.createElement('div');
    this.layer.className = 'fvo-layer';

    this.hoverBox = document.createElement('div');
    this.hoverBox.className = 'fvo-hover-box';

    this.hoverPill = document.createElement('div');
    this.hoverPill.className = 'fvo-hover-pill';
    this.hoverPill.append(document.createElement('span'), document.createElement('small'));

    this.redactLayer = document.createElement('div');
    this.dragPreview = document.createElement('div');
    this.dragPreview.className = 'fvo-redact-preview';

    this.pinsLayer = document.createElement('div');

    // Compact inline note popover
    this.popover = document.createElement('div');
    this.popover.className = 'fvo-popover';
    this.popover.innerHTML = `
      <div class="fvo-popover-head">
        <div class="fvo-popover-meta">
          <span class="fvo-popover-num">1</span>
          <span class="fvo-popover-tag"></span>
        </div>
        <button type="button" class="fvo-icon-btn is-danger" title="Delete pin" aria-label="Delete pin">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>
        </button>
      </div>
      <textarea class="fvo-note-input" aria-label="Pin note" placeholder="Add a note or question"></textarea>
      <div class="fvo-resolution-banner" style="display:none"></div>
      <div class="fvo-popover-foot">
        <span class="fvo-hint"><b>Enter</b> save · <b>Esc</b> cancel</span>
        <button type="button" class="fvo-save-btn">Save</button>
      </div>
    `;

    this.popoverNum = this.popover.querySelector('.fvo-popover-num')!;
    this.popoverTag = this.popover.querySelector('.fvo-popover-tag')!;
    this.popoverDeleteBtn = this.popover.querySelector('.fvo-icon-btn')!;
    this.noteInput = this.popover.querySelector('.fvo-note-input')!;
    this.resolutionBanner = this.popover.querySelector('.fvo-resolution-banner')!;
    this.popoverSaveBtn = this.popover.querySelector('.fvo-save-btn')!;

    this.popoverDeleteBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      if (this.activePinId) {
        this.deletePin(this.activePinId);
      }
    });

    this.popoverSaveBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.commitActivePopover(false);
    });

    this.noteInput.addEventListener('input', () => {
      this.annotationEpoch++;
      this.cancelAutoExit();
      const pin = this.pins.find(p => p.id === this.activePinId);
      if (pin) this.fitNote(pin);
    });
    this.noteInput.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.isComposing) return;
      if (e.key === 'Enter' && !e.shiftKey) {
        e.preventDefault();
        this.commitActivePopover(false);
      } else if (e.key === 'Escape') {
        e.preventDefault();
        this.cancelActivePopover();
      }
    });

    // Floating command bar
    this.dock = document.createElement('div');
    this.dock.className = 'fvo-dock';
    this.dock.innerHTML = `
      <div class="fvo-drag-handle" title="Drag Foveo toolbar">
        <svg width="10" height="14" viewBox="0 0 12 14" fill="currentColor"><circle cx="3.5" cy="3" r="1.2"/><circle cx="8.5" cy="3" r="1.2"/><circle cx="3.5" cy="7" r="1.2"/><circle cx="8.5" cy="7" r="1.2"/><circle cx="3.5" cy="11" r="1.2"/><circle cx="8.5" cy="11" r="1.2"/></svg>
      </div>
      <svg class="fvo-mark" width="18" height="18" viewBox="0 0 24 24" fill="none" aria-label="Foveo" role="img">
        <circle cx="12" cy="12" r="10" stroke="currentColor" stroke-width="2"/>
        <circle cx="12" cy="12" r="6" stroke="currentColor" stroke-width="2"/>
        <circle cx="12" cy="12" r="3" fill="var(--pin)"/>
      </svg>
      <div class="fvo-status-pill" title="Local MCP bridge status">
        <span class="fvo-dot"></span>
        <span class="fvo-count">0 pins</span>
      </div>
      <div class="fvo-tools" role="group" aria-label="Tools">
        <button type="button" class="fvo-dock-btn" data-tool="pin" title="Click an element or drag a region">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"><path d="M4 3l16 9-7 1-3 7zM14 15l5 6"/></svg>
          Pin
        </button>
        <button type="button" class="fvo-dock-btn" data-tool="region" title="Drag to pin a region">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="4" width="18" height="16" rx="3" stroke-dasharray="4 2"/></svg>
          Region
        </button>
        <button type="button" data-tool="redact" class="fvo-dock-btn fvo-blur-btn" title="Drag to redact sensitive areas" aria-pressed="false">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><rect x="3" y="5" width="18" height="14" rx="3" stroke-dasharray="3 3"/><path d="M7 12h10" stroke-width="4"/></svg>
          Redact
        </button>
      </div>
      <div class="fvo-divider"></div>
      <button type="button" class="fvo-dock-btn is-primary fvo-send-btn" disabled>Send to Agent</button>
      <button type="button" class="fvo-dock-btn fvo-copy-btn" title="Copy prompt with element details" disabled>
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="8" y="8" width="13" height="13" rx="3"/><path d="M16 5V4a2 2 0 0 0-2-2H5a3 3 0 0 0-3 3v9a2 2 0 0 0 2 2h1"/></svg>
        <span>Copy</span>
      </button>
      <button type="button" class="fvo-dock-btn is-icon is-danger fvo-clear-btn" title="Clear pins" aria-label="Clear pins" hidden disabled>
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>
      </button>
      <button type="button" class="fvo-dock-btn fvo-done-btn">Done</button>
    `;

    this.startHintEl = document.createElement('div');
    this.startHintEl.className = 'fvo-start-hint';
    this.startHintEl.textContent = 'Click to pin or drag a box · Esc to exit';

    this.statusDot = this.dock.querySelector('.fvo-dot')!;
    this.pinCountLabel = this.dock.querySelector('.fvo-count')!;
    this.sendBtn = this.dock.querySelector('.fvo-send-btn')!;
    this.copyBtn = this.dock.querySelector('.fvo-copy-btn')!;
    this.clearBtn = this.dock.querySelector('.fvo-clear-btn')!;
    this.doneBtn = this.dock.querySelector('.fvo-done-btn')!;

    const dragHandle = this.dock.querySelector('.fvo-drag-handle') as HTMLDivElement;
    dragHandle.addEventListener('pointerdown', (event) => {
      if (event.button !== 0 || !event.isPrimary) return;
      event.preventDefault();
      this.annotationEpoch++;
      this.cancelAutoExit();
      // Keep the release (and resulting click) on the grip even past a clamped edge.
      dragHandle.setPointerCapture(event.pointerId);
      this.setTargetMenuOpen(false);
      const rect = this.dock.getBoundingClientRect();
      this.dockDrag = { offsetX: event.clientX - rect.left, offsetY: event.clientY - rect.top };
    });
    dragHandle.addEventListener('pointermove', (event) => {
      if (dragHandle.hasPointerCapture(event.pointerId)) this.moveDock(event.clientX, event.clientY);
    });
    dragHandle.addEventListener('lostpointercapture', () => { this.dockDrag = null; });

    for (const tool of ['pin', 'region', 'redact'] as const) {
      this.dock.querySelector(`[data-tool="${tool}"]`)!.addEventListener('click', () => {
        this.selectTool(this.tool === tool ? 'pin' : tool);
      });
    }
    this.sendBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      if (this.needsPairing) {
        window.open('https://usefoveo.com/#install', '_blank', 'noopener,noreferrer');
      } else {
        void this.handleSendToAgent();
      }
    });
    this.copyBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      void this.handleCopyPrompt();
    });
    this.clearBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.clearAll();
    });
    this.doneBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.deactivate();
    });

    this.layer.addEventListener('mousedown', (e) => {
      if (this.targetMenuOpen && this.targetPickerEl) {
        const path = typeof e.composedPath === 'function' ? e.composedPath() : [];
        if (!path.includes(this.targetPickerEl)) {
          this.setTargetMenuOpen(false);
        }
      }
    });

    this.toastEl = document.createElement('div');
    this.toastEl.className = 'fvo-toast';
    this.toastEl.setAttribute('role', 'status');

    this.layer.append(
      this.hoverBox,
      this.hoverPill,
      this.redactLayer,
      this.dragPreview,
      this.pinsLayer,
      this.popover,
      this.dock,
      this.startHintEl,
      this.toastEl,
    );
    this.shadow.appendChild(this.layer);
    document.documentElement.appendChild(this.host);
  }

  public activate(): void {
    if (this.active) return;
    this.active = true;
    this.tool = 'pin';
    this.ensureDom();
    if (this.host) {
      this.host.hidden = false;
      this.host.removeAttribute('data-capture');
    }

    document.addEventListener('mousemove', this.onMouseMove, true);
    document.addEventListener('mousedown', this.onMouseDown, true);
    document.addEventListener('mouseup', this.onMouseUp, true);
    document.addEventListener('click', this.onClick, true);
    document.addEventListener('keydown', this.onKeyDown, true);
    window.addEventListener('scroll', this.onViewportChange, true);
    window.addEventListener('resize', this.onViewportChange, true);

    this.originTargetLoaded = false;
    this.updateDockState();
    this.recomputePinPositions();
    this.renderPins();
    this.renderRedactions();
    void this.refreshBridgeHealth().then(() => {
      if (this.bridgeState === 'connected') {
        void this.refreshTargets();
      }
    });

    if (this.syncTimer !== null) window.clearInterval(this.syncTimer);
    this.syncTimer = window.setInterval(() => {
      void this.refreshBridgeHealth().then(() => {
        if (this.bridgeState === 'connected') {
          void this.refreshTargets();
        }
      });
      if (this.sentToBridge && this.pins.length > 0) {
        void this.syncResolvedFromBridge();
      }
    }, 4000);
  }

  public deactivate(): void {
    if (!this.active) return;
    const pendingPostSendExit = this.autoExitTimer !== null;
    this.cancelAutoExit(false);
    if (pendingPostSendExit) {
      this.resetAnnotations();
    }
    this.active = false;
    this.tool = 'pin';
    this.setTargetMenuOpen(false);
    this.commitActivePopover(true);
    this.hideToast();
    this.hideHover();
    this.dockDrag = null;
    this.dragStart = null;
    this.dragPreview.style.display = 'none';

    document.removeEventListener('mousemove', this.onMouseMove, true);
    document.removeEventListener('mousedown', this.onMouseDown, true);
    document.removeEventListener('mouseup', this.onMouseUp, true);
    document.removeEventListener('click', this.onClick, true);
    document.removeEventListener('keydown', this.onKeyDown, true);
    window.removeEventListener('scroll', this.onViewportChange, true);
    window.removeEventListener('resize', this.onViewportChange, true);
    this.layer.classList.remove('is-drawing');

    if (this.syncTimer !== null) {
      window.clearInterval(this.syncTimer);
      this.syncTimer = null;
    }

    if (this.host) {
      this.host.hidden = true;
    }
  }

  private isEventInsideOverlay(event: Event): boolean {
    if (!this.host) return false;
    const path = typeof event.composedPath === 'function' ? event.composedPath() : [];
    return path.includes(this.host);
  }

  private selectTool(tool: 'pin' | 'region' | 'redact'): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.commitActivePopover(true);
    this.hideHover();
    this.dragStart = null;
    this.dragPreview.style.display = 'none';
    this.tool = tool;
    if (tool === 'pin') this.hideToast();
    else this.showToast(tool === 'redact' ? 'Drag to redact · Esc to finish' : 'Drag to pin a region · Esc to finish');
    this.updateDockState();
  }

  private onMouseMove = (event: MouseEvent): void => {
    if (!this.active) return;

    if (this.dockDrag) return;

    if (this.dragStart) {
      this.updateDragPreview(event.clientX, event.clientY);
      return;
    }

    if (this.tool !== 'pin' || this.activePinId || this.targetMenuOpen || this.isEventInsideOverlay(event)) {
      this.hideHover();
      return;
    }

    const clientX = event.clientX;
    const clientY = event.clientY;
    if (this.hoverRaf !== null) cancelAnimationFrame(this.hoverRaf);
    this.hoverRaf = requestAnimationFrame(() => {
      this.hoverRaf = null;
      if (!this.active || this.tool !== 'pin' || this.activePinId) return;
      const target = this.pickTargetElement(clientX, clientY);
      if (!target) {
        this.hideHover();
        return;
      }
      this.hoveredEl = target;
      this.renderHover(target);
    });
  };

  private onMouseDown = (event: MouseEvent): void => {
    if (!this.active) return;
    if (this.isEventInsideOverlay(event) && event.composedPath()[0] !== this.layer) return;
    if (event.button !== 0) return;

    // Prevent host buttons/inputs from stealing focus when dropping a pin
    event.preventDefault();
    event.stopPropagation();

    if (!event.isTrusted || this.targetMenuOpen) return;
    this.annotationEpoch++;
    this.cancelAutoExit();
    if (this.activePinId) {
      this.commitActivePopover(true);
      return;
    }
    this.hideHover();
    this.dragPreview.className = this.tool === 'redact' ? 'fvo-redact-preview' : 'fvo-pin-ring fvo-region';
    this.dragStart = { x: event.clientX, y: event.clientY };
    this.updateDragPreview(event.clientX, event.clientY);
  };

  private onMouseUp = (event: MouseEvent): void => {
    if (!this.active || !this.dragStart || event.button !== 0 || !event.isTrusted) return;

    event.preventDefault();
    event.stopPropagation();
    const start = this.dragStart;
    this.dragStart = null;
    this.dragPreview.style.display = 'none';
    this.dragPreview.className = '';

    const x = Math.min(start.x, event.clientX);
    const y = Math.min(start.y, event.clientY);
    const width = Math.abs(event.clientX - start.x);
    const height = Math.abs(event.clientY - start.y);

    if (this.tool !== 'redact') {
      if (this.tool === 'pin' && Math.hypot(width, height) < 8) {
        const target = this.pickTargetElement(event.clientX, event.clientY);
        if (target) this.dropPin(target, event.clientX, event.clientY);
      } else if (width >= 16 && height >= 16) {
        this.dropPin({ x, y, width, height }, x, y);
      }
    } else if (width >= 10 && height >= 10) {
      this.annotationEpoch++;
      this.cancelAutoExit(false);
      this.redactions.push({
        id: `red_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
        x: x + window.scrollX,
        y: y + window.scrollY,
        width: Math.round(width),
        height: Math.round(height),
      });
      this.renderRedactions();
      this.updateDockState();
    }
  };

  private onClick = (event: MouseEvent): void => {
    if (!this.active) return;
    if (this.isEventInsideOverlay(event) && event.composedPath()[0] !== this.layer) return;
    if (event.button !== 0) return;
    // Ignore synthetic keyboard-triggered clicks (e.g. Space/Enter on a focused button)
    if (!event.isTrusted || (event.clientX === 0 && event.clientY === 0)) return;

    event.preventDefault();
    event.stopPropagation();

    // If the opt-in target menu is open, clicking outside closes it cleanly without dropping a pin
    if (this.targetMenuOpen) {
      this.setTargetMenuOpen(false);
      return;
    }
  };

  private onKeyDown = (event: KeyboardEvent): void => {
    if (!this.active) return;
    if (event.isComposing) return;
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      if (this.dragStart) {
        this.dragStart = null;
        this.dragPreview.style.display = 'none';
      } else if (this.targetMenuOpen) {
        this.setTargetMenuOpen(false);
        this.targetTriggerBtn?.focus();
      } else if (this.activePinId) {
        this.cancelActivePopover();
      } else if (this.tool !== 'pin') {
        this.selectTool('pin');
      } else {
        this.deactivate();
      }
    }
  };

  private onViewportChange = (): void => {
    if (!this.active) return;
    this.positionDock();
    this.recomputePinPositions();
    this.renderPins();
    this.renderRedactions();
    if (this.activePinId) {
      const pin = this.pins.find((p) => p.id === this.activePinId);
      if (pin) this.fitNote(pin);
    }
    if (this.hoveredEl && !this.activePinId && this.tool === 'pin') {
      this.renderHover(this.hoveredEl);
    }
  };

  private moveDock(clientX: number, clientY: number): void {
    if (!this.dockDrag) return;
    this.dockCustomPos = { left: clientX - this.dockDrag.offsetX, top: clientY - this.dockDrag.offsetY };
    this.positionDock();
  }

  private positionDock(): void {
    if (this.dockCustomPos) {
      const { left, top } = this.dockCustomPos;
      this.dock.style.inset = `${clamp(top, this.dock.offsetHeight, this.layer.clientHeight)}px auto auto ${clamp(left, this.dock.offsetWidth, this.layer.clientWidth)}px`;
    }
    if (this.targetMenuOpen && this.targetMenuEl && this.targetTriggerBtn) {
      this.positionAccessory(this.targetMenuEl, this.targetTriggerBtn);
    }
    if (this.toastEl.classList.contains('is-visible')) this.positionAccessory(this.toastEl, this.dock);
    const showHint = this.pins.length === 0 && this.tool === 'pin' && !this.targetMenuOpen && !this.toastEl.classList.contains('is-visible');
    this.startHintEl.hidden = !showHint;
    if (showHint) this.positionAccessory(this.startHintEl, this.dock);
  }

  private positionAccessory(panel: HTMLElement, anchor: HTMLElement): void {
    const dock = this.dock.getBoundingClientRect();
    const rect = anchor.getBoundingClientRect();
    const above = dock.top - 18;
    const below = this.layer.clientHeight - dock.bottom - 18;
    const up = above >= below || above >= Math.min(320, panel.scrollHeight + 2);
    panel.style.maxHeight = `${Math.max(32, Math.min(320, up ? above : below))}px`;
    panel.style.left = `${clamp(rect.left + (rect.width - panel.offsetWidth) / 2, panel.offsetWidth, this.layer.clientWidth)}px`;
    panel.style.top = `${clamp(up ? dock.top - panel.offsetHeight - 10 : dock.bottom + 10, panel.offsetHeight, this.layer.clientHeight)}px`;
  }

  private pickTargetElement(x: number, y: number): Element | null {
    const el = document.elementFromPoint(x, y);
    if (!el || el === this.host || el === document.documentElement || el === document.body) {
      return null;
    }
    return el;
  }

  private renderHover(el: Element): void {
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) {
      this.hideHover();
      return;
    }

    this.hoverBox.style.display = 'block';
    this.hoverBox.style.left = `${rect.left}px`;
    this.hoverBox.style.top = `${rect.top}px`;
    this.hoverBox.style.width = `${rect.width}px`;
    this.hoverBox.style.height = `${rect.height}px`;

    const hint = queryMainBridgeComponent(el);
    this.hoverPill.firstElementChild!.textContent = formatElementPill(el, hint.componentName);
    this.hoverPill.lastElementChild!.textContent = `${Math.round(rect.width)} × ${Math.round(rect.height)}`;
    this.hoverPill.style.display = 'flex';
    const { offsetWidth: width, offsetHeight: height } = this.hoverPill;
    const top = rect.top >= height + 15 ? rect.top - height - 7 : rect.bottom + 7;
    this.hoverPill.style.left = `${clamp(rect.left, width, this.layer.clientWidth)}px`;
    this.hoverPill.style.top = `${clamp(top, height, this.layer.clientHeight)}px`;
  }

  private hideHover(): void {
    if (this.hoverRaf !== null) cancelAnimationFrame(this.hoverRaf);
    this.hoverRaf = null;
    this.hoveredEl = null;
    if (this.hoverBox) this.hoverBox.style.display = 'none';
    if (this.hoverPill) this.hoverPill.style.display = 'none';
  }

  private updateDragPreview(curX: number, curY: number): void {
    if (!this.dragStart) return;
    const x = Math.min(this.dragStart.x, curX);
    const y = Math.min(this.dragStart.y, curY);
    const w = Math.abs(curX - this.dragStart.x);
    const h = Math.abs(curY - this.dragStart.y);
    this.dragPreview.style.display = this.tool !== 'pin' || Math.hypot(w, h) >= 8 ? 'block' : 'none';
    this.dragPreview.style.left = `${x}px`;
    this.dragPreview.style.top = `${y}px`;
    this.dragPreview.style.width = `${w}px`;
    this.dragPreview.style.height = `${h}px`;
  }

  private async capture(view: ViewPosition) {
    this.pendingCaptures++;
    this.pinCountLabel.setAttribute('aria-busy', 'true');
    try {
      return await takeSnapshot(this.host!, view);
    } finally {
      if (--this.pendingCaptures === 0) this.pinCountLabel.removeAttribute('aria-busy');
    }
  }

  private dropPin(target: Element | BoundingBox, clientX: number, clientY: number): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.hideHover();
    const context = target instanceof Element
      ? extractElementContext(target, queryMainBridgeComponent(target))
      : regionContext(target, queryMainBridgeComponent);
    const rect = context.boundingBox;
    const relX = rect.width ? (clientX - rect.x) / rect.width : 0;
    const relY = rect.height ? (clientY - rect.y) / rect.height : 0;
    const view = currentView();
    const placed: PlacedPin = {
      ...view, kind: target instanceof Element ? 'element' : 'region', x: clientX, y: clientY, element: context,
    };
    const views = new Set(this.pins.flatMap(p => p.snapshot ? [p.snapshot] : []));
    let snapshot = [...views].find(view => canReuse(view, placed));
    if (!snapshot && views.size < 4) {
      snapshot = { view, image: this.capture(view) };
    } else if (!snapshot) {
      this.showToast('Four screenshots saved. Additional views will send as notes only.');
    }

    const pinId = `pin_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
    const pin: PinWithElement = {
      id: pinId,
      remoteIds: [pinId],
      number: this.pins.length + 1,
      note: '',
      x: Math.round(clientX),
      y: Math.round(clientY),
      relX,
      relY,
      status: 'open',
      placed,
      snapshot,
      element: { ...context },
      domElement: target instanceof Element ? target : null,
      isNew: true,
    };

    this.pins.push(pin);
    this.renderPins();
    this.openPopover(pin.id);
    this.updateDockState();
  }

  private openPopover(pinId: string): void {
    const pin = this.pins.find((p) => p.id === pinId);
    if (!pin) return;

    this.annotationEpoch++;
    this.cancelAutoExit();
    this.setTargetMenuOpen(false);
    this.activePinId = pin.id;
    this.hideHover();

    this.popoverNum.textContent = String(pin.number);
    this.popoverNum.className = `fvo-popover-num${pin.status === 'resolved' ? ' is-resolved' : ''}`;
    const label = pin.element.componentName
      ? `${pin.element.componentName} · ${pin.element.tag}`
      : pin.element.selector;
    this.popoverTag.textContent = label;
    this.popoverTag.title = label;
    this.noteInput.value = pin.note;

    if (pin.status === 'resolved') {
      this.resolutionBanner.style.display = 'block';
      this.resolutionBanner.textContent = pin.resolution ? `Resolved: ${pin.resolution}` : 'Resolved by agent';
    } else {
      this.resolutionBanner.style.display = 'none';
    }

    this.popover.style.display = 'block';
    this.popover.scrollTop = 0;
    this.fitNote(pin);
    this.renderPins();

    // Focus synchronously so fast typing immediately lands in the note input
    this.noteInput.focus({ preventScroll: true });
    this.noteInput.setSelectionRange(this.noteInput.value.length, this.noteInput.value.length);
  }

  private fitNote(pin: PinWithElement): void {
    this.noteInput.style.height = '0px';
    this.noteInput.style.height = `${this.noteInput.scrollHeight}px`;
    const { offsetWidth: width, offsetHeight: height } = this.popover;
    const gap = 26;
    // Keep the selected element visible. Fall back to the pin itself for
    // full-width sections or a viewport too small to fit beside the target.
    const box = pin.element.boundingBox;
    const right = Math.max(box.x + box.width + 12, pin.x + gap);
    const leftEdge = Math.min(box.x - 12, pin.x - gap) - width;
    const below = Math.max(box.y + box.height + 12, pin.y + gap);
    const above = Math.min(box.y - 12, pin.y - gap) - height;
    const maxLeft = this.layer.clientWidth - width - 8;
    const maxTop = this.layer.clientHeight - height - 8;
    const dock = this.dock.getBoundingClientRect();
    let left = pin.x - width / 2;
    let top = pin.y - 36;
    const centeredLeft = clamp(left, width, this.layer.clientWidth);
    const hitsDockBelow = dock.width > 0
      && centeredLeft < dock.right + 8 && centeredLeft + width > dock.left - 8
      && below + height > dock.top - 8 && below < dock.bottom + 8;
    if (right <= maxLeft) left = right;
    else if (leftEdge >= 8) left = leftEdge;
    else if (below <= maxTop && (!hitsDockBelow || above < 8)) top = below;
    else if (above >= 8) top = above;
    else if (pin.x + gap <= maxLeft) left = pin.x + gap;
    else if (pin.x - gap - width >= 8) left = pin.x - gap - width;
    else top = pin.y > this.layer.clientHeight / 2 ? pin.y - gap - height : pin.y + gap;
    this.popover.style.left = `${clamp(left, width, this.layer.clientWidth)}px`;
    this.popover.style.top = `${clamp(top, height, this.layer.clientHeight)}px`;
  }

  private commitActivePopover(deleteIfEmpty: boolean): void {
    if (!this.activePinId) return;
    const pin = this.pins.find((p) => p.id === this.activePinId);
    if (!pin) {
      this.closePopover();
      return;
    }

    const trimmed = this.noteInput.value.trim();
    if (!trimmed && (pin.isNew || deleteIfEmpty)) {
      this.deletePin(pin.id);
      return;
    }

    pin.note = trimmed;
    pin.isNew = false;
    this.closePopover();
    this.renderPins();
    this.updateDockState();
  }

  private cancelActivePopover(): void {
    if (!this.activePinId) return;
    const pin = this.pins.find((p) => p.id === this.activePinId);
    if (pin && (pin.isNew || !pin.note.trim())) {
      this.deletePin(pin.id);
      return;
    }
    this.closePopover();
    this.renderPins();
  }

  private closePopover(): void {
    this.activePinId = null;
    if (this.popover) {
      this.popover.style.display = 'none';
    }
  }

  private deletePin(pinId: string): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.pins = this.pins.filter((p) => p.id !== pinId);
    this.pins.forEach((p, idx) => {
      p.number = idx + 1;
    });
    if (this.activePinId === pinId) {
      this.closePopover();
    }
    this.renderPins();
    this.updateDockState();
  }

  private resetAnnotations(): void {
    this.pins = [];
    this.redactions = [];
    this.sentToBridge = false;
    this.closePopover();
    this.renderPins();
    this.renderRedactions();
  }

  private cancelAutoExit(refreshDock = true): void {
    if (this.autoExitTimer === null) return;
    window.clearTimeout(this.autoExitTimer);
    this.autoExitTimer = null;
    if (this.sendBtn) {
      this.sendBtn.classList.remove('is-success');
      this.sendBtn.style.width = '';
      this.sendBtn.removeAttribute('aria-label');
    }
    if (refreshDock && this.active) {
      this.updateDockState();
    }
  }

  private clearAll(): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.resetAnnotations();
    this.updateDockState();
    this.showToast('Cleared pins');
  }

  private recomputePinPositions(): void {
    for (const pin of this.pins) {
      if (!pin.domElement || !document.contains(pin.domElement)) {
        const { placed } = pin;
        pin.x = placed.x + placed.scrollX - window.scrollX;
        pin.y = placed.y + placed.scrollY - window.scrollY;
        const box = placed.element.boundingBox;
        pin.element.boundingBox = { ...box, x: box.x + placed.scrollX - window.scrollX, y: box.y + placed.scrollY - window.scrollY };
      } else {
        const rect = pin.domElement.getBoundingClientRect();
        pin.x = Math.round(rect.left + rect.width * pin.relX);
        pin.y = Math.round(rect.top + rect.height * pin.relY);
        pin.element.boundingBox = {
          x: Math.round(rect.left),
          y: Math.round(rect.top),
          width: Math.round(rect.width),
          height: Math.round(rect.height),
        };
      }
    }
  }

  private renderPins(): void {
    if (!this.pinsLayer) return;
    this.pinsLayer.innerHTML = '';

    for (const pin of this.pins) {
      const box = pin.element.boundingBox;
      if (box.width > 0 && box.height > 0) {
        const ring = document.createElement('div');
        ring.className = `fvo-pin-ring${pin.status === 'resolved' ? ' is-resolved' : ''}`;
        if (pin.placed.kind === 'region') ring.classList.add('fvo-region');
        ring.style.left = `${box.x}px`;
        ring.style.top = `${box.y}px`;
        ring.style.width = `${box.width}px`;
        ring.style.height = `${box.height}px`;
        this.pinsLayer.appendChild(ring);
      }

      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `fvo-pin${pin.id === this.activePinId ? ' is-active' : ''}${pin.status === 'resolved' ? ' is-resolved' : ''}`;
      if (pin.x < 0 || pin.y < 0 || pin.x > this.layer.clientWidth || pin.y > this.layer.clientHeight) continue;
      btn.style.left = `${Math.max(17, Math.min(this.layer.clientWidth - 17, pin.x))}px`;
      btn.style.top = `${Math.max(17, Math.min(this.layer.clientHeight - 17, pin.y))}px`;
      btn.setAttribute('aria-label', `Edit pin ${pin.number}`);
      btn.textContent = pin.status === 'resolved' ? '✓' : String(pin.number);
      btn.title = pin.note ? `#${pin.number}: ${pin.note}` : `Pin #${pin.number}`;
      btn.setAttribute('data-pin-id', pin.id);
      btn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        if (this.activePinId === pin.id) {
          this.commitActivePopover(false);
        } else {
          if (this.activePinId) this.commitActivePopover(true);
          this.openPopover(pin.id);
        }
      });
      this.pinsLayer.appendChild(btn);
    }
  }

  private renderRedactions(): void {
    if (!this.redactLayer) return;
    this.redactLayer.innerHTML = '';

    for (const box of this.redactions) {
      const el = document.createElement('div');
      el.className = 'fvo-redact-box';
      el.style.left = `${box.x - window.scrollX}px`;
      el.style.top = `${box.y - window.scrollY}px`;
      el.style.width = `${box.width}px`;
      el.style.height = `${box.height}px`;

      const label = document.createElement('span');
      label.className = 'fvo-redact-label';
      label.textContent = 'Redacted';
      if (box.width > 98 && box.height > 22) el.appendChild(label);

      const rm = document.createElement('button');
      rm.type = 'button';
      rm.className = 'fvo-redact-remove';
      rm.textContent = '×';
      rm.title = 'Remove redaction';
      rm.setAttribute('aria-label', rm.title);
      rm.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.annotationEpoch++;
        this.cancelAutoExit(false);
        this.redactions = this.redactions.filter((r) => r.id !== box.id);
        this.renderRedactions();
        this.updateDockState();
      });
      el.appendChild(rm);

      this.redactLayer.appendChild(el);
    }
  }

  private get needsPairing(): boolean {
    return this.bridgeState === 'unconfigured' || this.bridgeState === 'unauthorized';
  }

  private updateDockState(): void {
    if (!this.dock) return;
    const savedPins = this.pins.filter((p) => !p.isNew || p.note.trim().length > 0);
    const resolvedCount = savedPins.filter((p) => p.status === 'resolved').length;
    const count = savedPins.length;

    if (count > 0 && resolvedCount === count) {
      this.pinCountLabel.textContent = `${count} resolved`;
    } else if (resolvedCount > 0) {
      this.pinCountLabel.textContent = `${count - resolvedCount} open · ${resolvedCount} done`;
    } else {
      this.pinCountLabel.textContent = `${count} ${count === 1 ? 'pin' : 'pins'}`;
    }

    this.statusDot.className = `fvo-dot${
      this.bridgeState === 'connected'
        ? ' is-connected'
        : this.bridgeState === 'unauthorized'
          ? ' is-unauthorized'
          : ''
    }`;

    this.statusDot.parentElement!.title = this.bridgeState === 'connected' ? 'Connected to bridge' : 'Copy available without a bridge';
    this.layer.classList.toggle('is-drawing', this.tool !== 'pin');
    this.dock.querySelectorAll<HTMLButtonElement>('[data-tool]').forEach(button => {
      button.classList.toggle('is-active', button.dataset.tool === this.tool);
      button.setAttribute('aria-pressed', String(button.dataset.tool === this.tool));
    });
    const offline = this.bridgeState === 'offline';
    this.copyBtn.disabled = count === 0;
    this.copyBtn.classList.toggle('is-primary', this.needsPairing || offline);
    this.copyBtn.querySelector('span')!.textContent = this.needsPairing ? 'Copy Prompt' : offline ? 'Copy instead' : 'Copy';
    const isEmpty = count === 0 && this.redactions.length === 0;
    this.clearBtn.disabled = isEmpty;
    this.clearBtn.hidden = isEmpty;

    if (this.bridgeState !== 'connected' && this.targetPickerEl) this.removeTargetPicker();
    if (!this.isSending && this.autoExitTimer === null) {
      this.sendBtn.style.width = '';
      this.sendBtn.removeAttribute('aria-label');
      const activeTarget = this.bridgeState === 'connected' && this.getSelectedTarget();
      this.sendBtn.disabled = (count === 0 && !this.needsPairing) ||
        (this.bridgeState === 'connected' && !this.originTargetLoaded);
      this.sendBtn.classList.toggle('is-primary', this.bridgeState === 'connected');
      this.sendBtn.classList.toggle('is-subtle', this.needsPairing || offline);
      if (this.needsPairing) {
        this.sendBtn.textContent = this.bridgeState === 'unauthorized' ? 'Reconnect MCP' : 'Connect MCP';
        this.sendBtn.title = 'Open the Foveo setup guide in a new tab';
      } else {
        this.sendBtn.textContent = activeTarget ? 'Send' : 'Send to Agent';
        this.sendBtn.title = activeTarget
          ? `Send pins directly to ${activeTarget.name}`
          : 'Send pins + annotated screenshot to your coding agent';
      }
    }

    this.positionDock();
  }

  private getSelectedTarget(): DispatchTarget | null {
    if (!this.targetsEnabled || !this.selectedTargetId) return null;
    return this.targets.find((t) => t.id === this.selectedTargetId) ?? null;
  }

  private setTargetMenuOpen(open: boolean): void {
    if (open) {
      this.annotationEpoch++;
      this.cancelAutoExit();
    }
    this.targetMenuOpen = open;
    if (this.targetPickerEl) {
      this.targetPickerEl.classList.toggle('is-open', open);
    }
    if (this.targetTriggerBtn) {
      this.targetTriggerBtn.setAttribute('aria-expanded', open ? 'true' : 'false');
    }
    if (this.targetMenuEl) {
      this.targetMenuEl.classList.toggle('is-open', open);
      if (open) {
        this.hideToast();
        this.hideHover();
        this.commitActivePopover(true);
      }
      this.positionDock();
    }
  }

  private removeTargetPicker(): void {
    this.setTargetMenuOpen(false);
    if (this.targetPickerEl) {
      this.targetPickerEl.remove();
      this.targetPickerEl = null;
      this.targetTriggerBtn = null;
      this.targetLabelEl = null;
      this.targetMenuEl = null;
    }
  }

  private ensureTargetPicker(): void {
    if (!this.dock || !this.sendBtn) return;
    if (this.targetPickerEl && this.dock.contains(this.targetPickerEl)) return;

    const picker = document.createElement('div');
    picker.className = 'fvo-target-picker';

    const trigger = document.createElement('button');
    trigger.type = 'button';
    trigger.className = 'fvo-dock-btn fvo-target-trigger';
    trigger.setAttribute('aria-haspopup', 'listbox');
    trigger.setAttribute('aria-expanded', 'false');
    trigger.title = 'Choose target agent or local inbox';
    trigger.innerHTML = `
      <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="3"/></svg>
      <span class="fvo-target-label">Local inbox</span>
      <svg class="fvo-target-chevron" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="m6 9 6 6 6-6"/></svg>
    `;

    const menu = document.createElement('div');
    menu.className = 'fvo-target-menu';
    menu.setAttribute('role', 'listbox');
    menu.setAttribute('aria-label', 'Dispatch target');

    trigger.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      this.setTargetMenuOpen(!this.targetMenuOpen);
    });

    picker.addEventListener('keydown', (event) => {
      if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
      event.preventDefault();
      event.stopPropagation();
      if (!this.targetMenuOpen) this.setTargetMenuOpen(true);
      const buttons = Array.from(menu.querySelectorAll('button'));
      const current = buttons.findIndex(btn => btn === this.shadow?.activeElement);
      const next = event.key === 'ArrowDown' ? current + 1 : current < 0 ? buttons.length - 1 : current - 1;
      buttons[(next + buttons.length) % buttons.length]?.focus();
    });
    picker.append(trigger, menu);
    this.dock.insertBefore(picker, this.sendBtn);

    this.targetPickerEl = picker;
    this.targetTriggerBtn = trigger;
    this.targetLabelEl = trigger.querySelector('.fvo-target-label');
    this.targetMenuEl = menu;
  }

  private renderTargetPicker(): void {
    if ((!this.targetsEnabled && this.selectedTargetId === null) || this.bridgeState !== 'connected') {
      this.removeTargetPicker();
      this.updateDockState();
      return;
    }

    this.ensureTargetPicker();
    if (!this.targetTriggerBtn || !this.targetLabelEl || !this.targetMenuEl) return;

    const activeTarget = this.getSelectedTarget();
    const missing = this.selectedTargetId !== null && !activeTarget;
    this.targetLabelEl.textContent = activeTarget?.name ?? (missing ? 'Choose target' : 'Local inbox');
    this.targetTriggerBtn.classList.toggle('is-targeted', Boolean(activeTarget));
    this.targetTriggerBtn.title = activeTarget
      ? `Target: ${activeTarget.name}`
      : missing ? 'Your saved target is unavailable' : 'Target: Local inbox (copy batch prompt)';

    const focused = this.targetMenuEl.querySelector<HTMLElement>(':focus')?.dataset.targetId;
    const scrollTop = this.targetMenuEl.scrollTop;
    this.targetMenuEl.innerHTML = '';

    const createOption = (opts: {
      id: string | null;
      title: string;
      subtitle?: string;
      status?: string;
      selected: boolean;
    }) => {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `fvo-target-option${opts.selected ? ' is-selected' : ''}`;
      btn.setAttribute('role', 'option');
      btn.setAttribute('aria-selected', opts.selected ? 'true' : 'false');
      btn.setAttribute('data-target-id', opts.id ?? '');

      const main = document.createElement('div');
      main.className = 'fvo-target-option-main';

      const row = document.createElement('div');
      row.className = 'fvo-target-option-row';

      if (opts.status) {
        const dot = document.createElement('span');
        const normalized = opts.status.toLowerCase();
        const dotClass =
          normalized === 'active' || normalized === 'online' || normalized === 'ready' || normalized === 'working'
            ? ' is-live'
            : normalized === 'idle' || normalized === 'waiting'
              ? ' is-idle'
              : '';
        dot.className = `fvo-target-option-dot${dotClass}`;
        row.appendChild(dot);
      }

      const title = document.createElement('span');
      title.className = 'fvo-target-option-title';
      title.textContent = opts.title;
      row.appendChild(title);
      main.appendChild(row);

      if (opts.subtitle) {
        const sub = document.createElement('span');
        sub.className = 'fvo-target-option-sub';
        sub.textContent = opts.subtitle;
        main.appendChild(sub);
      }

      btn.appendChild(main);

      if (opts.selected) {
        const check = document.createElement('span');
        check.className = 'fvo-target-option-check';
        check.textContent = '✓';
        btn.appendChild(check);
      }

      btn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        this.selectTarget(opts.id);
      });

      return btn;
    };

    if (missing) {
      const notice = document.createElement('div');
      notice.className = 'fvo-target-empty';
      notice.textContent = 'Saved target unavailable. Choose a destination to continue.';
      this.targetMenuEl.appendChild(notice);
    }

    this.targetMenuEl.appendChild(
      createOption({
        id: null,
        title: 'Local inbox (copy #id)',
        subtitle: 'Copy a Foveo batch prompt for any chat',
        selected: this.selectedTargetId === null,
      }),
    );

    if (this.targets.length > 0) {
      const divider = document.createElement('div');
      divider.className = 'fvo-target-menu-divider';
      this.targetMenuEl.appendChild(divider);

      for (const target of this.targets) {
        this.targetMenuEl.appendChild(
          createOption({
            id: target.id,
            title: target.name,
            subtitle: [target.subtitle, target.status].filter(Boolean).join(' · '),
            status: target.status,
            selected: activeTarget?.id === target.id,
          }),
        );
      }
    } else if (!missing) {
      const empty = document.createElement('div');
      empty.className = 'fvo-target-empty';
      empty.textContent = this.targetsError
        ? 'Targets unavailable. You can still use the local inbox.'
        : 'No active targets reported - using local inbox.';
      this.targetMenuEl.appendChild(empty);
    }

    this.updateDockState();
    this.targetMenuEl.scrollTop = scrollTop;
    if (focused !== undefined) {
      Array.from(this.targetMenuEl.querySelectorAll('button')).find(btn => btn.dataset.targetId === focused)?.focus();
    }
  }

  private selectTarget(targetId: string | null): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.selectedTargetId = targetId;
    this.originTargetLoaded = true;
    this.setTargetMenuOpen(false);
    this.renderTargetPicker();
    this.targetTriggerBtn?.focus();
    void chrome.runtime
      .sendMessage({
        type: 'SET_ORIGIN_TARGET',
        origin: window.location.origin,
        targetId,
      })
      .catch(() => {});
  }

  private async refreshTargets(): Promise<void> {
    if (this.bridgeState !== 'connected') return;
    const [res, saved] = await Promise.all([
      chrome.runtime.sendMessage({ type: 'GET_TARGETS' }).catch(() => undefined) as Promise<BridgeTargetsResult | undefined>,
      this.originTargetLoaded ? undefined : chrome.runtime.sendMessage({
        type: 'GET_ORIGIN_TARGET',
        origin: window.location.origin,
      }).catch(() => undefined),
    ]);
    if (!this.active || this.bridgeState !== 'connected') return;

    // A missing destination isn't consent to change where a batch goes.
    if (!this.originTargetLoaded) {
      this.selectedTargetId = saved?.targetId;
      this.originTargetLoaded = true;
    }
    this.targetsEnabled = Boolean(res?.ok && res.enabled);
    this.targetsError = res?.error;
    this.targets = this.targetsEnabled && !this.targetsError && Array.isArray(res?.targets) ? res.targets : [];
    this.renderTargetPicker();
  }

  private async copyTextToClipboard(text: string): Promise<boolean> {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      try {
        const ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        ta.style.pointerEvents = 'none';
        this.layer.appendChild(ta);
        ta.focus();
        ta.select();
        const ok = document.execCommand('copy');
        ta.remove();
        return ok;
      } catch {
        return false;
      }
    }
  }

  private async refreshBridgeHealth(): Promise<BridgeConnectionState> {
    try {
      const res = (await chrome.runtime.sendMessage({ type: 'BRIDGE_HEALTH' })) as BridgeHealthResult | undefined;
      this.bridgeState = res?.status ?? 'offline';
    } catch {
      this.bridgeState = 'offline';
    }
    if (this.bridgeState !== 'connected') {
      this.targetsEnabled = false;
      this.targets = [];
      this.originTargetLoaded = false;
    }
    this.updateDockState();
    return this.bridgeState;
  }

  private async syncResolvedFromBridge(): Promise<void> {
    try {
      const res = (await chrome.runtime.sendMessage({
        type: 'GET_BRIDGE_PINS',
        url: window.location.href,
      })) as { ok?: boolean; pins?: Array<{ id: string; status: 'open' | 'resolved'; resolution?: string }> } | undefined;
      if (!res?.ok || !Array.isArray(res.pins)) return;

      const byId = new Map(res.pins.map((p) => [p.id, p]));
      let changed = false;
      for (const localPin of this.pins) {
        const matchedRemotes = localPin.remoteIds
          .map((id) => byId.get(id))
          .filter((p): p is { id: string; status: 'open' | 'resolved'; resolution?: string } => Boolean(p));
        if (matchedRemotes.length === 0) continue;
        // Prefer the latest remote record, or resolved if any sent copy was resolved
        const resolvedRemote = [...matchedRemotes].reverse().find((r) => r.status === 'resolved');
        const effective = resolvedRemote ?? matchedRemotes[matchedRemotes.length - 1];
        if (effective.status !== localPin.status || effective.resolution !== localPin.resolution) {
          localPin.status = effective.status;
          localPin.resolution = effective.resolution;
          changed = true;
        }
      }
      if (changed) {
        this.renderPins();
        this.updateDockState();
      }
    } catch {
      // ignore background poll errors
    }
  }

  private async handleSendToAgent(): Promise<void> {
    if (this.targetMenuOpen) {
      this.setTargetMenuOpen(false);
    }
    if (this.activePinId) {
      this.commitActivePopover(false);
    }
    this.recomputePinPositions();
    if (this.pins.length === 0) return;

    if (this.isSending) return;
    if (this.bridgeState === 'offline') {
      if (await this.refreshBridgeHealth() === 'offline') {
        this.showOfflineHelp();
        return;
      }
      if (this.needsPairing || this.isSending) return;
      // Restore the picker before sending so a reconnect cannot silently reroute a batch.
      await this.refreshTargets();
      if (this.isSending || !this.active || !this.pins.length) return;
      if (this.getSelectedTarget()) {
        this.showToast('Reconnected · Check your target, then send again.');
        return;
      }
    }
    const selectedTarget = this.getSelectedTarget();
    if (this.selectedTargetId !== null && !selectedTarget) {
      this.setTargetMenuOpen(true);
      this.targetTriggerBtn?.focus();
      return;
    }

    const sentPins = [...this.pins];
    const sendAnnotationEpoch = this.annotationEpoch;
    this.cancelAutoExit(false);
    this.isSending = true;
    this.sendBtn.style.width = `${this.sendBtn.offsetWidth}px`;
    this.sendBtn.setAttribute('aria-busy', 'true');
    this.sendBtn.disabled = true;
    this.sendBtn.setAttribute('aria-label', 'Sending');
    this.sendBtn.textContent = selectedTarget ? '' : 'Sending';

    try {
      const views = new Set(sentPins.flatMap(p => p.snapshot ? [p.snapshot] : []));
      const redactions = [...this.redactions];
      const pins = sentPins.map(p => ({ ...p.placed, id: p.id, number: p.number, note: p.note }));
      const captures = [];
      for (const snapshot of views) {
        let rawDataUrl = await snapshot.image;
        if (!rawDataUrl) {
          snapshot.image = this.capture(snapshot.view);
          rawDataUrl = await snapshot.image;
        }
        if (!rawDataUrl) {
          const pin = sentPins.find(p => p.snapshot === snapshot)!;
          this.sendBtn.removeAttribute('aria-busy');
          this.isSending = false;
          this.updateDockState();
          this.showToast(`Screenshot missed. Return to pin #${pin.number} and send again, or use Copy.`);
          return;
        }
        captures.push({ ...snapshot.view, rawDataUrl });
      }
      const response: SendPinsResult = await chrome.runtime.sendMessage({
        type: 'SEND_PINS',
        payload: {
          url: window.location.href,
          title: document.title,
          viewport: currentView().viewport,
          ...queryMainBridgeErrors(),
          captures,
          pins,
          redactions,
          ...(selectedTarget ? { targetId: selectedTarget.id, targetName: selectedTarget.name } : {}),
        },
      });

      if (response?.ok) {
        // Track any newly assigned batch-scoped pin IDs returned by the bridge
        if (Array.isArray(response.pins)) {
          for (const remotePin of response.pins) {
            const localPin = sentPins[remotePin.number - 1];
            if (localPin && remotePin.id && !localPin.remoteIds.includes(remotePin.id)) {
              localPin.remoteIds.push(remotePin.id);
            }
          }
        }

        const batchId = typeof response.batchId === 'string' && response.batchId.trim() ? response.batchId.trim() : null;
        const pointer = batchId ? batchPrompt(batchId) : null;
        const copied = pointer && response.dispatched !== true ? await this.copyTextToClipboard(pointer) : false;

        this.isSending = false;
        this.sendBtn.removeAttribute('aria-busy');

        if (!this.active) {
          this.sendBtn.classList.remove('is-success');
          this.sendBtn.style.width = '';
          this.sendBtn.removeAttribute('aria-label');
          if (this.annotationEpoch === sendAnnotationEpoch) {
            this.resetAnnotations();
          }
          return;
        }

        this.sentToBridge = true;

        if (!batchId) {
          // Backwards-compatible fallback when paired to a pre-batch bridge daemon
          this.showToast(`Sent ${response.count ?? sentPins.length} pins to agent. Ask it to check your pins.`);
        } else if (response.dispatched === true) {
          const targetLabel = response.targetName || selectedTarget?.name || 'target';
          this.showToast(`Sent ${batchId} → ${targetLabel}`);
        } else if (response.dispatched === false) {
          this.showToast(
            copied
              ? `Saved as ${batchId} (dispatch failed) · Copied "${pointer}"`
              : `Saved as ${batchId} (dispatch failed) · Use "${pointer}"`,
          );
        } else {
          this.showToast(
            copied
              ? `Sent as ${batchId} · Copied "${pointer}"`
              : `Sent as ${batchId} · Tell your agent: "${pointer}"`,
          );
        }

        if (this.annotationEpoch !== sendAnnotationEpoch || this.activePinId !== null) {
          this.sendBtn.classList.remove('is-success');
          this.updateDockState();
          return;
        }

        this.sendBtn.setAttribute('aria-label', 'Sent');
        this.sendBtn.classList.add('is-success');
        this.sendBtn.textContent = selectedTarget ? '✓' : 'Sent ✓';
        this.sendBtn.disabled = true;

        this.autoExitTimer = window.setTimeout(() => {
          this.autoExitTimer = null;
          this.sendBtn.classList.remove('is-success');
          this.sendBtn.style.width = '';
          this.sendBtn.removeAttribute('aria-label');
          this.resetAnnotations();
          this.updateDockState();
          this.deactivate();
        }, FoveoOverlay.AUTO_EXIT_DELAY_MS);
        return;
      }
    } catch {
      // The service worker may have disconnected during capture or send.
    }
    this.sendBtn.removeAttribute('aria-busy');
    this.isSending = false;
    if (await this.refreshBridgeHealth() === 'offline') {
      this.showOfflineHelp();
    } else {
      this.showToast(this.needsPairing ? 'Reconnect MCP or copy your prompt.' : 'Could not send. Try again or copy your prompt.');
    }
  }

  private showOfflineHelp(): void {
    this.showToast('Open or reload your coding agent to start the bridge, or click Copy instead to paste now.');
  }

  private async handleCopyPrompt(): Promise<void> {
    this.annotationEpoch++;
    this.cancelAutoExit();
    if (this.activePinId) {
      this.commitActivePopover(false);
    }
    this.recomputePinPositions();
    if (this.pins.length === 0) return;

    const prompt = formatStandalonePrompt({
      url: window.location.href,
      title: document.title,
      viewport: {
        width: window.innerWidth,
        height: window.innerHeight,
        dpr: window.devicePixelRatio || 1,
      },
      ...queryMainBridgeErrors(),
      pins: this.pins.map((p) => ({
        number: p.number,
        note: p.note,
        element: p.placed.element,
      })),
    });

    const copied = await this.copyTextToClipboard(prompt);
    if (!copied) {
      this.showToast('Could not copy. Check clipboard access.');
    } else if (this.redactions.length > 0) {
      this.showToast('Copied text prompt (redactions apply to screenshots only)');
    } else {
      this.showToast('Copied prompt');
    }
  }

  private showToast(message: string): void {
    this.toastEl.textContent = message;
    this.toastEl.classList.toggle('is-success', /^(Sent|Copied)/.test(message));
    this.toastEl.classList.add('is-visible');
    this.positionDock();
    if (this.toastTimer !== null) window.clearTimeout(this.toastTimer);
    this.toastTimer = window.setTimeout(() => this.hideToast(), 4200);
  }

  private hideToast(): void {
    if (this.toastTimer !== null) window.clearTimeout(this.toastTimer);
    this.toastTimer = null;
    this.toastEl.classList.remove('is-visible');
    if (this.active) this.positionDock();
  }
}

const win = window as OverlayWindow;
if (!win.__foveoController) {
  win.__foveoController = new FoveoOverlay();
}

import { batchPrompt } from '../../../mcp/src/prompt';
import type {
  BatchStatusResult,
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
import { foveoRoot, showLayer } from '../shared/foveoRoot';
import {
  canVerifyRedactionsForView,
  collectCoveredPinMatches,
  collectRedactionMatches,
  detectRedactionPositioning,
  mergeRedactionCollections,
  scrubDeep,
  scrubPlacedPin,
  type RedactionCollection,
} from './redactScrub';

// Stroke icons shared by the toolbar, menus and receipt (24px grid).
const ICON = {
  pin: '<path d="M12 21s-6.5-5.6-6.5-11a6.5 6.5 0 0 1 13 0c0 5.4-6.5 11-6.5 11z"/><circle cx="12" cy="10" r="2.3"/>',
  redact: '<rect x="3" y="8" width="18" height="8" rx="1.6" fill="currentColor" stroke="none"/><path d="M3 19.5h8" opacity=".5"/>',
  copy: '<rect x="8.5" y="8.5" width="12" height="12" rx="2.5"/><path d="M15.5 8.5V6A2.5 2.5 0 0 0 13 3.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5"/>',
  send: '<path d="M5 12h13M13 6l6 6-6 6"/>',
  chev: '<path d="m6.5 9.5 5.5 5.5 5.5-5.5"/>',
  x: '<path d="M6.5 6.5l11 11M17.5 6.5l-11 11"/>',
  check: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  plug: '<path d="M9 3v4M15 3v4M7 7h10v4a5 5 0 0 1-10 0z"/><path d="M12 16v5"/>',
  trash: '<path d="M4.5 7h15M10 11v6M14 11v6M6.5 7l.8 12a2 2 0 0 0 2 1.9h5.4a2 2 0 0 0 2-1.9l.8-12M9.5 7V4.8a1 1 0 0 1 1-1h3a1 1 0 0 1 1 1V7"/>',
  help: '<circle cx="12" cy="12" r="9"/><path d="M9.5 9.2a2.6 2.6 0 0 1 5 .9c0 1.7-2.5 2.2-2.5 3.6"/><circle cx="12" cy="17.2" r=".6" fill="currentColor" stroke="none"/>',
} as const;

function icon(name: keyof typeof ICON, size = 15, stroke = 1.8): string {
  return `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="${stroke}" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICON[name]}</svg>`;
}

const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? '' : 's'}`;
const IS_MAC = typeof navigator !== 'undefined' && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent);
const MOD_LABEL = IS_MAC ? '⌘' : 'Ctrl+';
const SHIFT_MOD_LABEL = IS_MAC ? '⇧⌘' : 'Ctrl+Shift+';

interface HistorySnapshot {
  pins: PinWithElement[];
  redactions: RedactionBox[];
  redactionSecrets: Map<string, RedactionCollection>;
}

interface HistoryEntry {
  label: string;
  state: HistorySnapshot;
}

interface SentBatch {
  batchId: string;
  pins: PinWithElement[];
  redactions: RedactionBox[];
  redactionSecrets: Map<string, RedactionCollection>;
  status: 'queued' | 'read' | 'resolved';
  readBy?: string;
}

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
  private static readonly MAX_HISTORY = 50;

  private active = false;
  private tool: 'pin' | 'redact' = 'pin';
  private bridgeState: BridgeConnectionState = 'unconfigured';
  private pins: PinWithElement[] = [];
  private redactions: RedactionBox[] = [];
  private redactionSecrets = new Map<string, RedactionCollection>();
  private undoStack: HistoryEntry[] = [];
  private redoStack: HistoryEntry[] = [];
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
  private targetMenuEl: HTMLDivElement | null = null;

  // Pins menu (list, jump to a pin, two-step Clear all)
  private pinsMenuOpen = false;
  private shortcutsMenuOpen = false;
  private clearArmed = false;
  private pinNodes = new Map<string, { btn: HTMLButtonElement; ring: HTMLDivElement }>();

  // Post-send receipt: the last batch, kept after Pin Mode exits.
  private lastSent: SentBatch | null = null;
  private receiptTimer: number | null = null;
  private copiedTimer: number | null = null;

  // Pin and Redact share one drag gesture.
  private dragStart: { x: number; y: number } | null = null;

  // Dock drag state
  private dockDrag: { offsetX: number; offsetY: number } | null = null;
  private dockCustomPos: { left: number; top: number } | null = null;

  // Shadow DOM nodes
  private host: HTMLElement | null = null;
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
  private pinsBtn!: HTMLButtonElement;
  private pinsMenu!: HTMLDivElement;
  private shortcutsBtn!: HTMLButtonElement;
  private shortcutsMenu!: HTMLDivElement;
  private receiptEl!: HTMLDivElement;
  private sendBtn!: HTMLButtonElement;
  private copyBtn!: HTMLButtonElement;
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

    // Shared with the Hands pill: one Foveo host, so a capture hides both and Hands never targets either.
    ({ host: this.host, shadow: this.shadow } = foveoRoot());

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
      <div class="fvo-resolution-banner" style="display:none"></div>
      <textarea class="fvo-note-input" aria-label="Pin note" placeholder="What should change here?"></textarea>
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
      if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
        e.preventDefault();
        this.commitActivePopover(false);
        this.sendOrCopy();
      } else if (e.key === 'Enter' && !e.shiftKey) {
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
    this.dock.setAttribute('role', 'toolbar');
    this.dock.setAttribute('aria-label', 'Foveo Pin Mode');
    this.dock.innerHTML = `
      <button type="button" class="fvo-dock-btn fvo-pins-btn" aria-haspopup="menu" aria-expanded="false" title="Pins on this page">
        <span class="fvo-dot is-wait"></span><span class="fvo-count">No pins</span><span class="fvo-chev">${icon('chev', 13, 2)}</span>
      </button>
      <div class="fvo-tools" role="group" aria-label="Tool">
        <button type="button" class="fvo-dock-btn" data-tool="pin" aria-pressed="true" title="Pin (P) · click anything, or drag a region">${icon('pin')}<span class="fvo-lh">Pin</span></button>
        <button type="button" class="fvo-dock-btn fvo-blur-btn" data-tool="redact" aria-pressed="false" title="Redact (R) · drag over anything private">${icon('redact')}<span class="fvo-lh">Redact</span></button>
      </div>
      <span class="fvo-divider"></span>
      <button type="button" class="fvo-dock-btn fvo-copy-btn" title="Copy prompt and screenshot (${MOD_LABEL}C)" disabled>${icon('copy')}<span class="fvo-lh">Copy</span></button>
      <div class="fvo-send-group">
        <button type="button" class="fvo-dock-btn fvo-send-btn" disabled></button>
      </div>
      <button type="button" class="fvo-dock-btn is-icon fvo-shortcuts-btn" aria-haspopup="dialog" aria-expanded="false" title="Keyboard shortcuts (?)" aria-label="Keyboard shortcuts">${icon('help', 15, 1.9)}</button>
      <button type="button" class="fvo-dock-btn is-icon fvo-done-btn" title="Exit Pin Mode (Esc)" aria-label="Exit Pin Mode">${icon('x', 15, 2)}</button>
    `;

    this.startHintEl = document.createElement('div');
    this.startHintEl.className = 'fvo-start-hint';

    this.pinsMenu = document.createElement('div');
    this.pinsMenu.className = 'fvo-pins-menu';
    this.pinsMenu.setAttribute('role', 'menu');
    this.pinsMenu.setAttribute('aria-label', 'Pins on this page');

    this.shortcutsMenu = document.createElement('div');
    this.shortcutsMenu.className = 'fvo-shortcuts-menu';
    this.shortcutsMenu.setAttribute('role', 'dialog');
    this.shortcutsMenu.setAttribute('aria-label', 'Keyboard shortcuts');
    const shortcuts: Array<[string, string[]]> = [
      ['Pin tool', ['P']],
      ['Redact tool', ['R']],
      ['Undo', [`${MOD_LABEL}Z`]],
      ['Redo', [`${SHIFT_MOD_LABEL}Z`]],
      ['Copy prompt', [`${MOD_LABEL}C`]],
      ['Send to agent', [`${MOD_LABEL}↩`]],
      ['Delete focused pin', ['Del']],
      ['Exit / close', ['Esc']],
      ['Shortcuts', ['?']],
    ];
    this.shortcutsMenu.innerHTML = `
      <div class="fvo-menu-head"><span>Keyboard shortcuts</span></div>
      <div class="fvo-shortcut-list">${shortcuts.map(([label, keys]) =>
        `<div class="fvo-shortcut-row"><span>${label}</span><span class="fvo-shortcut-keys">${keys.map(k => `<kbd>${k}</kbd>`).join('')}</span></div>`
      ).join('')}</div>
    `;

    this.receiptEl = document.createElement('div');
    this.receiptEl.className = 'fvo-receipt';
    this.receiptEl.setAttribute('role', 'status');
    this.receiptEl.innerHTML = `
      <span class="fvo-dot is-wait"></span>
      <span class="fvo-receipt-text"></span>
      <button type="button" class="fvo-receipt-view">View</button>
      <button type="button" class="fvo-receipt-close" aria-label="Dismiss">${icon('x', 13, 2)}</button>
    `;
    this.receiptEl.querySelector('.fvo-receipt-view')!.addEventListener('click', (e) => {
      e.stopPropagation();
      this.reviewLastSent();
    });
    this.receiptEl.querySelector('.fvo-receipt-close')!.addEventListener('click', (e) => {
      e.stopPropagation();
      this.dismissReceipt();
    });

    this.statusDot = this.dock.querySelector('.fvo-dot')!;
    this.pinCountLabel = this.dock.querySelector('.fvo-count')!;
    this.pinsBtn = this.dock.querySelector('.fvo-pins-btn')!;
    this.sendBtn = this.dock.querySelector('.fvo-send-btn')!;
    this.copyBtn = this.dock.querySelector('.fvo-copy-btn')!;
    this.shortcutsBtn = this.dock.querySelector('.fvo-shortcuts-btn')!;
    this.doneBtn = this.dock.querySelector('.fvo-done-btn')!;

    // Drag the toolbar by its background: any spot that isn't a control.
    this.dock.addEventListener('pointerdown', (event) => {
      if (event.button !== 0 || !event.isPrimary) return;
      if ((event.target as Element).closest('button, .fvo-target-menu')) return;
      event.preventDefault();
      this.annotationEpoch++;
      this.cancelAutoExit();
      // Keep the release (and resulting click) on the toolbar even past a clamped edge.
      this.dock.setPointerCapture(event.pointerId);
      this.dock.classList.add('is-dragging');
      this.closeMenus();
      const rect = this.dock.getBoundingClientRect();
      this.dockDrag = { offsetX: event.clientX - rect.left, offsetY: event.clientY - rect.top };
    });
    this.dock.addEventListener('pointermove', (event) => {
      if (this.dockDrag && this.dock.hasPointerCapture(event.pointerId)) this.moveDock(event.clientX, event.clientY);
    });
    this.dock.addEventListener('lostpointercapture', () => {
      this.dockDrag = null;
      this.dock.classList.remove('is-dragging');
    });

    this.pinsBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.setPinsMenuOpen(!this.pinsMenuOpen);
    });
    for (const tool of ['pin', 'redact'] as const) {
      this.dock.querySelector(`[data-tool="${tool}"]`)!.addEventListener('click', () => {
        this.selectTool(this.tool === tool ? 'pin' : tool);
      });
    }
    this.sendBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      if (this.needsPairing) this.openConnect();
      else void this.handleSendToAgent();
    });
    this.copyBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      void this.handleCopyPrompt();
    });
    this.shortcutsBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.setShortcutsMenuOpen(!this.shortcutsMenuOpen);
    });
    this.doneBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.deactivate();
    });

    this.layer.addEventListener('mousedown', (e) => {
      const path = typeof e.composedPath === 'function' ? e.composedPath() : [];
      if (this.targetMenuOpen && this.targetPickerEl && !path.includes(this.targetPickerEl)) {
        this.setTargetMenuOpen(false);
      }
      if (this.pinsMenuOpen && !path.includes(this.pinsMenu) && !path.includes(this.pinsBtn)) {
        this.setPinsMenuOpen(false);
      }
      if (this.shortcutsMenuOpen && !path.includes(this.shortcutsMenu) && !path.includes(this.shortcutsBtn)) {
        this.setShortcutsMenuOpen(false);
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
      this.pinsMenu,
      this.shortcutsMenu,
      this.startHintEl,
      this.toastEl,
      this.receiptEl,
    );
    this.shadow.appendChild(this.layer);
  }

  public activate(): void {
    if (this.active) return;
    this.active = true;
    this.tool = 'pin';
    this.ensureDom();
    if (this.host) {
      showLayer(this.layer, true);
      this.host.removeAttribute('data-capture');
    }
    this.layer.classList.remove('is-idle');
    this.stopReceiptPoll();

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
    this.closeMenus();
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

    // After a send, a small receipt stays so the batch can be followed and reopened.
    if (this.lastSent && this.host) {
      this.layer.classList.add('is-idle');
      this.renderReceipt();
      this.startReceiptPoll();
    } else if (this.host) {
      showLayer(this.layer, false);
    }
  }

  private isEventInsideOverlay(event: Event): boolean {
    if (!this.host) return false;
    const path = typeof event.composedPath === 'function' ? event.composedPath() : [];
    return path.includes(this.host);
  }

  private selectTool(tool: 'pin' | 'redact'): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.commitActivePopover(true);
    this.hideHover();
    this.dragStart = null;
    this.dragPreview.style.display = 'none';
    this.tool = tool;
    this.closeMenus();
    if (tool === 'pin') this.hideToast();
    else this.showToast('Drag to redact · Esc to finish');
    this.updateDockState();
  }

  private onMouseMove = (event: MouseEvent): void => {
    if (!this.active) return;

    if (this.dockDrag) return;

    if (this.dragStart) {
      this.updateDragPreview(event.clientX, event.clientY);
      return;
    }

    if (this.tool !== 'pin' || this.activePinId || this.menuOpen || this.isEventInsideOverlay(event)) {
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

    if (!event.isTrusted || this.menuOpen) return;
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
      if (Math.hypot(width, height) < 8) {
        const target = this.pickTargetElement(event.clientX, event.clientY);
        if (target) this.dropPin(target, event.clientX, event.clientY);
      } else if (width >= 16 && height >= 16) {
        this.dropPin({ x, y, width, height }, x, y);
      }
    } else if (width >= 10 && height >= 10) {
      this.annotationEpoch++;
      this.cancelAutoExit(false);
      this.pushHistory('redaction');
      const box: RedactionBox = {
        id: `red_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
        x: x + window.scrollX,
        y: y + window.scrollY,
        width: Math.round(width),
        height: Math.round(height),
        positioning: detectRedactionPositioning(x, y, width, height, this.host),
        viewportX: Math.round(x),
        viewportY: Math.round(y),
        drawnView: currentView(),
      };
      this.redactionSecrets.set(
        box.id,
        mergeRedactionCollections(
          collectRedactionMatches([box], this.host),
          collectCoveredPinMatches(this.pins, [box]),
        ),
      );
      this.redactions.push(box);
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

    // An open menu closes on an outside click without dropping a pin
    if (this.menuOpen) {
      this.closeMenus();
      return;
    }
  };

  private isEditableElement(el: EventTarget | null | undefined): boolean {
    if (!(el instanceof HTMLElement)) return false;
    return el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName);
  }

  private onKeyDown = (event: KeyboardEvent): void => {
    if (!this.active) return;
    if (event.isComposing) return;
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      if (this.dragStart) {
        this.dragStart = null;
        this.dragPreview.style.display = 'none';
      } else if (this.shortcutsMenuOpen) {
        this.setShortcutsMenuOpen(false);
        this.shortcutsBtn.focus();
      } else if (this.targetMenuOpen) {
        this.setTargetMenuOpen(false);
        this.targetTriggerBtn?.focus();
      } else if (this.pinsMenuOpen) {
        this.setPinsMenuOpen(false);
        this.pinsBtn.focus();
      } else if (this.activePinId) {
        this.cancelActivePopover();
      } else if (this.tool !== 'pin') {
        this.selectTool('pin');
      } else {
        this.deactivate();
      }
      return;
    }
    // Never intercept shortcuts while typing in the pin note or any host editable field.
    const origin = event.composedPath()[0];
    if (this.isEditableElement(origin) || event.altKey || this.activePinId) return;

    const mod = event.metaKey || event.ctrlKey;
    const key = event.key.toLowerCase();

    if ((mod && event.shiftKey && key === 'z') || (event.ctrlKey && !event.metaKey && !event.shiftKey && key === 'y')) {
      event.preventDefault();
      event.stopPropagation();
      this.redo();
      return;
    }
    if (mod && !event.shiftKey && key === 'z') {
      event.preventDefault();
      event.stopPropagation();
      this.undo();
      return;
    }
    if (mod && !event.shiftKey && key === 'c') {
      const hasSelection = Boolean(window.getSelection()?.toString());
      if (this.pins.length > 0 && !hasSelection) {
        event.preventDefault();
        event.stopPropagation();
        void this.handleCopyPrompt();
      }
      return;
    }
    if (!mod && !event.shiftKey && (event.key === 'Delete' || event.key === 'Backspace')) {
      const activeEl = this.shadow?.activeElement;
      const focusedPinBtn = (activeEl instanceof HTMLElement && activeEl.classList.contains('fvo-pin'))
        ? activeEl
        : (origin instanceof HTMLElement && origin.classList.contains('fvo-pin') ? origin : null);
      if (focusedPinBtn?.dataset.pinId) {
        event.preventDefault();
        event.stopPropagation();
        this.deletePin(focusedPinBtn.dataset.pinId);
      } else if (event.key === 'Backspace') {
        // Prevent accidental browser Back navigation while annotating.
        event.preventDefault();
      }
      return;
    }
    if (!mod && event.key === '?') {
      event.preventDefault();
      event.stopPropagation();
      this.setShortcutsMenuOpen(!this.shortcutsMenuOpen);
      return;
    }
    if (mod && event.key === 'Enter') {
      event.preventDefault();
      event.stopPropagation();
      this.sendOrCopy();
    } else if (!mod && !event.shiftKey && (key === 'p' || key === 'r')) {
      event.preventDefault();
      event.stopPropagation();
      this.selectTool(key === 'p' ? 'pin' : 'redact');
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
      this.positionAccessory(this.targetMenuEl, this.sendBtn.parentElement as HTMLElement, 'end');
    }
    if (this.pinsMenuOpen) this.positionAccessory(this.pinsMenu, this.pinsBtn, 'start');
    if (this.shortcutsMenuOpen) this.positionAccessory(this.shortcutsMenu, this.shortcutsBtn, 'end');
    if (this.toastEl.classList.contains('is-visible')) this.positionAccessory(this.toastEl, this.dock);
    const showHint = this.pins.length === 0 && this.redactions.length === 0 && !this.menuOpen &&
      !this.toastEl.classList.contains('is-visible');
    this.startHintEl.hidden = !showHint;
    if (showHint) {
      this.startHintEl.innerHTML = this.tool === 'pin'
        ? '<b>Click</b> to pin<span class="fvo-hx"> · <b>drag</b> for a region · <kbd>Esc</kbd> to exit</span>'
        : '<b>Drag</b> over anything private';
      this.positionAccessory(this.startHintEl, this.dock);
    }
  }

  private positionAccessory(panel: HTMLElement, anchor: HTMLElement, align: 'center' | 'start' | 'end' = 'center'): void {
    const dock = this.dock.getBoundingClientRect();
    const rect = anchor.getBoundingClientRect();
    const above = dock.top - 18;
    const below = this.layer.clientHeight - dock.bottom - 18;
    const up = above >= below || above >= Math.min(320, panel.scrollHeight + 2);
    panel.style.maxHeight = `${Math.max(32, Math.min(320, up ? above : below))}px`;
    const left = align === 'start' ? rect.left - 5
      : align === 'end' ? rect.right - panel.offsetWidth + 5
        : rect.left + (rect.width - panel.offsetWidth) / 2;
    panel.style.left = `${clamp(left, panel.offsetWidth, this.layer.clientWidth)}px`;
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

  private async capture(view: ViewPosition, aligned = () => true) {
    this.pendingCaptures++;
    this.pinCountLabel.setAttribute('aria-busy', 'true');
    try {
      return await takeSnapshot(this.host!, view, aligned);
    } finally {
      if (--this.pendingCaptures === 0) this.pinCountLabel.removeAttribute('aria-busy');
    }
  }

  // If previously covered text moved out of a mask, reusing that rectangle on fresh
  // pixels could expose it. The original secrets stay in the isolated script.
  private redactionsStillCovered(pins: PinWithElement[]): boolean {
    return this.redactions.every(box => {
      const prior = this.redactionSecrets.get(box.id);
      if (!prior) return false;
      const covered = mergeRedactionCollections(
        collectRedactionMatches([box], this.host), collectCoveredPinMatches(pins, [box]),
      );
      return prior.global.every(text => covered.global.includes(text))
        && prior.short.every(text => covered.short.includes(text));
    });
  }

  // Share an in-flight recovery between Copy and Send. A later screenshot is useful only
  // if the original page, viewport and pinned elements still line up.
  private async readSnapshot(snapshot: Snapshot, pins: PinWithElement[]) {
    const epoch = this.annotationEpoch;
    const pending = snapshot.image;
    const original = await pending;
    if (location.href !== snapshot.href) return;
    if (original) return original;
    if (snapshot.image !== pending) return snapshot.image;
    const aligned = () => this.active && epoch === this.annotationEpoch && location.href === snapshot.href
      && this.redactionsStillCovered(pins) && pins.every(pin => {
        if (pin.snapshot !== snapshot || pin.placed.kind === 'region') return true;
        if (!pin.domElement?.isConnected) return false;
        const at = document.elementsFromPoint(pin.placed.x + pin.placed.scrollX - snapshot.view.scrollX,
          pin.placed.y + pin.placed.scrollY - snapshot.view.scrollY).find(el => el !== this.host);
        if (at !== pin.domElement) return false;
        const rect = pin.domElement.getBoundingClientRect();
        const box = pin.placed.element.boundingBox;
        return Math.round(rect.left) === box.x + pin.placed.scrollX - snapshot.view.scrollX
          && Math.round(rect.top) === box.y + pin.placed.scrollY - snapshot.view.scrollY
          && Math.round(rect.width) === box.width && Math.round(rect.height) === box.height;
      });
    snapshot.image = this.capture(snapshot.view, aligned);
    const image = await snapshot.image;
    snapshot.missed = !image;
    return image;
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
    let snapshot = [...views].find(view => view.href === location.href && canReuse(view, placed));
    if (!snapshot && views.size < 4) {
      snapshot = { view, href: location.href, image: this.capture(view) };
    } else if (!snapshot) {
      this.showToast('Later views send notes only');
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
    this.closeMenus();
    this.activePinId = pin.id;
    this.hideHover();

    this.popoverNum.textContent = String(pin.number);
    this.popoverNum.className = `fvo-popover-num${pin.status === 'resolved' ? ' is-resolved' : ''}`;
    const label = pin.element.componentName
      ? `<${pin.element.componentName} /> ${pin.element.tag}`
      : pin.element.selector;
    this.popoverTag.textContent = label;
    this.popoverTag.title = label;
    this.noteInput.value = pin.note;

    if (pin.status === 'resolved') {
      this.resolutionBanner.style.display = 'flex';
      this.resolutionBanner.innerHTML = icon('check', 14, 2.4);
      this.resolutionBanner.append(pin.resolution ? `Resolved: ${pin.resolution}` : 'Resolved by your agent');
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

    if (pin.isNew) {
      this.pushHistory('pin', this.snapshotState(pin.id));
    } else if (trimmed !== pin.note) {
      this.pushHistory('note');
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
    if (this.noteInput && this.shadow?.activeElement === this.noteInput) {
      this.noteInput.blur();
    }
    if (this.popover) {
      this.popover.style.display = 'none';
    }
  }

  private deletePin(pinId: string): void {
    const pin = this.pins.find((p) => p.id === pinId);
    if (!pin) return;
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    if (!pin.isNew) {
      this.pushHistory('delete');
    }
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

  private snapshotState(excludePinId?: string): HistorySnapshot {
    const pins = this.pins
      .filter((p) => p.id !== excludePinId && !p.isNew)
      .map((p, idx) => ({
        ...p,
        number: idx + 1,
        remoteIds: [...p.remoteIds],
        element: { ...p.element, boundingBox: { ...p.element.boundingBox } },
        isNew: false,
      }));
    const redactions = this.redactions.map((r) => ({ ...r }));
    return {
      pins,
      redactions,
      redactionSecrets: new Map(this.redactionSecrets),
    };
  }

  private pushHistory(label: string, state: HistorySnapshot = this.snapshotState()): void {
    this.undoStack.push({ label, state });
    if (this.undoStack.length > FoveoOverlay.MAX_HISTORY) {
      this.undoStack.shift();
    }
    this.redoStack = [];
  }

  private applySnapshot(state: HistorySnapshot): void {
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    this.closeMenus();
    this.closePopover();
    this.pins = state.pins.map((p, idx) => ({
      ...p,
      number: idx + 1,
      remoteIds: [...p.remoteIds],
      element: { ...p.element, boundingBox: { ...p.element.boundingBox } },
      isNew: false,
    }));
    this.redactions = state.redactions.map((r) => ({ ...r }));
    this.redactionSecrets = new Map(state.redactionSecrets);
    this.recomputePinPositions();
    this.renderPins();
    this.renderRedactions();
    this.updateDockState();
  }

  private undo(): void {
    const entry = this.undoStack.pop();
    if (!entry) return;
    this.redoStack.push({ label: entry.label, state: this.snapshotState() });
    if (this.redoStack.length > FoveoOverlay.MAX_HISTORY) {
      this.redoStack.shift();
    }
    this.applySnapshot(entry.state);
    this.showToast(`Undid ${entry.label}`);
  }

  private redo(): void {
    const entry = this.redoStack.pop();
    if (!entry) return;
    this.undoStack.push({ label: entry.label, state: this.snapshotState() });
    if (this.undoStack.length > FoveoOverlay.MAX_HISTORY) {
      this.undoStack.shift();
    }
    this.applySnapshot(entry.state);
    this.showToast(`Redid ${entry.label}`);
  }

  private resetAnnotations(clearHistory = true): void {
    this.pins = [];
    this.redactions = [];
    this.redactionSecrets.clear();
    if (clearHistory) {
      this.undoStack = [];
      this.redoStack = [];
    }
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
      this.sendBtn.parentElement?.classList.remove('is-success');
      this.sendBtn.style.width = '';
      this.sendBtn.removeAttribute('aria-label');
    }
    if (refreshDock && this.active) {
      this.updateDockState();
    }
  }

  private clearAll(): void {
    const marks = this.pins.length + this.redactions.length;
    this.annotationEpoch++;
    this.cancelAutoExit(false);
    if (marks > 0) {
      this.pushHistory('clear');
    }
    this.resetAnnotations(false);
    this.updateDockState();
    this.showToast(`Cleared ${plural(marks, 'mark')}`);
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
    // Nodes persist so the drop and resolve animations play once, not on every redraw.
    const keep = new Set<string>();
    for (const pin of this.pins) {
      keep.add(pin.id);
      let node = this.pinNodes.get(pin.id);
      if (!node) {
        const ring = document.createElement('div');
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'fvo-pin is-drop';
        btn.setAttribute('data-pin-id', pin.id);
        btn.innerHTML = `<span class="fvo-pin-n"></span><svg class="fvo-pin-ck" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg>`;
        window.setTimeout(() => btn.classList.remove('is-drop'), 700);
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
        node = { btn, ring };
        this.pinNodes.set(pin.id, node);
      }
      const { btn, ring } = node;
      const resolved = pin.status === 'resolved';
      const box = pin.element.boundingBox;
      if (box.width > 0 && box.height > 0) {
        ring.className = `fvo-pin-ring${pin.placed.kind === 'region' ? ' fvo-region' : ''}${resolved ? ' is-resolved' : ''}`;
        ring.style.left = `${box.x}px`;
        ring.style.top = `${box.y}px`;
        ring.style.width = `${box.width}px`;
        ring.style.height = `${box.height}px`;
        if (!ring.isConnected) this.pinsLayer.prepend(ring);
      } else {
        ring.remove();
      }

      // Off-screen pins leave the layer until they scroll back into view.
      if (pin.x < 0 || pin.y < 0 || pin.x > this.layer.clientWidth || pin.y > this.layer.clientHeight) {
        btn.remove();
        continue;
      }
      btn.classList.toggle('is-active', pin.id === this.activePinId);
      btn.classList.toggle('is-resolved', resolved);
      btn.style.left = `${Math.max(16, Math.min(this.layer.clientWidth - 16, pin.x))}px`;
      btn.style.top = `${Math.max(16, Math.min(this.layer.clientHeight - 16, pin.y))}px`;
      btn.firstElementChild!.textContent = String(pin.number);
      btn.setAttribute('aria-label', `${resolved ? 'Resolved pin' : 'Edit pin'} ${pin.number}`);
      btn.title = pin.note ? `#${pin.number}: ${pin.note}` : `Pin #${pin.number}`;
      if (!btn.isConnected) {
        let nextConnected: HTMLButtonElement | null = null;
        for (let i = this.pins.indexOf(pin) + 1; i < this.pins.length; i++) {
          const candidate = this.pinNodes.get(this.pins[i].id)?.btn;
          if (candidate?.isConnected) {
            nextConnected = candidate;
            break;
          }
        }
        if (nextConnected) this.pinsLayer.insertBefore(btn, nextConnected);
        else this.pinsLayer.appendChild(btn);
      }
    }
    for (const [id, node] of this.pinNodes) {
      if (keep.has(id)) continue;
      node.btn.remove();
      node.ring.remove();
      this.pinNodes.delete(id);
    }
    if (this.pinsMenuOpen) this.renderPinsMenu();
  }

  private renderRedactions(): void {
    if (!this.redactLayer) return;
    this.redactLayer.innerHTML = '';

    for (const box of this.redactions) {
      const el = document.createElement('div');
      el.className = 'fvo-redact-box';
      const left = box.positioning === 'fixed' && box.viewportX !== undefined ? box.viewportX : box.x - window.scrollX;
      const top = box.positioning === 'fixed' && box.viewportY !== undefined ? box.viewportY : box.y - window.scrollY;
      el.style.left = `${left}px`;
      el.style.top = `${top}px`;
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
        this.pushHistory('redaction');
        this.redactions = this.redactions.filter((r) => r.id !== box.id);
        this.redactionSecrets.delete(box.id);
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
    const open = count - resolvedCount;

    this.pinCountLabel.textContent = count === 0 ? 'No pins'
      : open === 0 ? `${count} resolved`
        : resolvedCount ? `${open} open · ${resolvedCount} done` : plural(count, 'pin');
    this.statusDot.className = `fvo-dot ${count === 0 ? 'is-wait' : open === 0 ? 'is-done' : 'is-open'}`;
    this.statusDot.innerHTML = count > 0 && open === 0 ? icon('check', 8, 3.2) : '';

    this.dock.dataset.bridge = this.bridgeState;
    this.layer.classList.toggle('is-drawing', this.tool !== 'pin');
    this.dock.querySelectorAll<HTMLButtonElement>('[data-tool]').forEach(button => {
      button.classList.toggle('is-active', button.dataset.tool === this.tool);
      button.setAttribute('aria-pressed', String(button.dataset.tool === this.tool));
    });
    this.copyBtn.disabled = count === 0;

    if (this.bridgeState !== 'connected' && this.targetPickerEl) this.removeTargetPicker();
    if (!this.isSending && this.autoExitTimer === null) {
      const group = this.sendBtn.parentElement!;
      this.sendBtn.style.width = '';
      this.sendBtn.removeAttribute('aria-label');
      const connect = this.needsPairing || this.bridgeState === 'offline';
      group.classList.toggle('is-connect', connect);
      if (connect) {
        // No hub to send to: the primary action becomes the way to connect one.
        this.sendBtn.disabled = false;
        this.setSendContent(this.bridgeState === 'offline' ? 'offline' : 'plug',
          this.bridgeState === 'unauthorized' ? 'Pair again' : 'Connect agent');
        this.sendBtn.title = this.bridgeState === 'offline'
          ? 'Foveo hub is offline. Copy still works.'
          : 'Connect a coding agent to send pins directly. Copy works now.';
      } else {
        const activeTarget = this.getSelectedTarget();
        const missing = this.originTargetLoaded && this.selectedTargetId !== null && !activeTarget;
        this.sendBtn.disabled = count === 0 || !this.originTargetLoaded;
        this.setSendContent('send', activeTarget ? `Send to ${activeTarget.name}` : missing ? 'Choose target' : 'Send to agent');
        this.sendBtn.title = activeTarget
          ? `Send pins to ${activeTarget.name} (${MOD_LABEL}↩)`
          : `Send pins and the annotated screenshot to your coding agent (${MOD_LABEL}↩)`;
      }
    }
    if (this.pinsMenuOpen) this.renderPinsMenu();
    this.positionDock();
  }

  private setSendContent(kind: 'send' | 'plug' | 'offline' | 'check' | 'busy', label: string): void {
    const lead = kind === 'busy' ? '<span class="fvo-spin"></span>'
      : kind === 'offline' ? '<span class="fvo-cdot"></span>'
        : icon(kind, 15, kind === 'check' ? 2.4 : 2);
    this.sendBtn.innerHTML = lead;
    const text = document.createElement('span');
    text.className = 'fvo-send-label';
    text.textContent = label;
    this.sendBtn.append(text);
  }

  private get menuOpen(): boolean {
    return this.targetMenuOpen || this.pinsMenuOpen || this.shortcutsMenuOpen;
  }

  private closeMenus(): void {
    if (this.targetMenuOpen) this.setTargetMenuOpen(false);
    if (this.pinsMenuOpen) this.setPinsMenuOpen(false);
    if (this.shortcutsMenuOpen) this.setShortcutsMenuOpen(false);
  }

  private setShortcutsMenuOpen(open: boolean): void {
    if (open) {
      this.annotationEpoch++;
      this.cancelAutoExit();
      if (this.targetMenuOpen) this.setTargetMenuOpen(false);
      if (this.pinsMenuOpen) this.setPinsMenuOpen(false);
      this.commitActivePopover(true);
      this.hideToast();
      this.hideHover();
    }
    this.shortcutsMenuOpen = open;
    this.shortcutsBtn.setAttribute('aria-expanded', String(open));
    this.shortcutsMenu.classList.toggle('is-open', open);
    this.positionDock();
  }

  private setPinsMenuOpen(open: boolean): void {
    if (open) {
      this.annotationEpoch++;
      this.cancelAutoExit();
      this.setTargetMenuOpen(false);
      if (this.shortcutsMenuOpen) this.setShortcutsMenuOpen(false);
      this.commitActivePopover(true);
      this.hideToast();
      this.hideHover();
    }
    this.pinsMenuOpen = open;
    this.clearArmed = false;
    this.pinsBtn.setAttribute('aria-expanded', String(open));
    this.pinsMenu.classList.toggle('is-open', open);
    if (open) this.renderPinsMenu();
    this.positionDock();
  }

  private renderPinsMenu(): void {
    const pins = this.pins.filter((p) => !p.isNew || p.note.trim().length > 0);
    const marks = pins.length + this.redactions.length;
    const head = document.createElement('div');
    head.className = 'fvo-menu-head';
    head.innerHTML = '<span>Pins on this page</span><span class="fvo-menu-count"></span>';
    head.lastElementChild!.textContent = `${pins.length}${this.redactions.length ? ` · ${this.redactions.length} redacted` : ''}`;
    this.pinsMenu.replaceChildren(head);

    if (!pins.length) {
      const empty = document.createElement('div');
      empty.className = 'fvo-menu-empty';
      empty.textContent = 'Nothing yet. Click anything on the page to drop a pin.';
      this.pinsMenu.append(empty);
    } else {
      const list = document.createElement('div');
      list.className = 'fvo-menu-list';
      for (const pin of pins) {
        const row = document.createElement('button');
        row.type = 'button';
        row.className = 'fvo-menu-item';
        row.setAttribute('role', 'menuitem');
        const resolved = pin.status === 'resolved';
        row.innerHTML = `<span class="fvo-mpin${resolved ? ' is-resolved' : ''}">${resolved ? icon('check', 10, 3) : pin.number}</span><span class="fvo-mt"><b></b><span></span></span>`;
        const title = row.querySelector('b')!;
        title.textContent = pin.note || 'No note';
        title.classList.toggle('is-empty', !pin.note);
        row.querySelector('.fvo-mt > span')!.textContent = pin.placed.kind === 'region'
          ? 'Region'
          : pin.element.componentName ? `<${pin.element.componentName} />` : `<${pin.element.tag} />`;
        row.addEventListener('click', (e) => {
          e.stopPropagation();
          this.setPinsMenuOpen(false);
          this.jumpToPin(pin.id);
        });
        list.append(row);
      }
      this.pinsMenu.append(list);
    }

    if (marks > 0) {
      // Destructive and two-step: neutral first, red only once armed.
      const foot = document.createElement('div');
      foot.className = 'fvo-menu-foot';
      if (this.clearArmed) {
        const cancel = document.createElement('button');
        cancel.type = 'button';
        cancel.className = 'fvo-clear-cancel';
        cancel.textContent = 'Cancel';
        cancel.addEventListener('click', (e) => {
          e.stopPropagation();
          this.clearArmed = false;
          this.renderPinsMenu();
        });
        foot.append(cancel);
      }
      const clear = document.createElement('button');
      clear.type = 'button';
      clear.className = `fvo-clear-btn${this.clearArmed ? ' is-armed' : ''}`;
      clear.innerHTML = icon('trash', 14);
      clear.append(this.clearArmed ? `Clear ${plural(marks, 'mark')}` : 'Clear all');
      clear.addEventListener('click', (e) => {
        e.stopPropagation();
        if (!this.clearArmed) {
          this.clearArmed = true;
          this.renderPinsMenu();
          return;
        }
        this.setPinsMenuOpen(false);
        this.clearAll();
      });
      foot.append(clear);
      this.pinsMenu.append(foot);
    }
  }

  private jumpToPin(pinId: string): void {
    const pin = this.pins.find((p) => p.id === pinId);
    if (!pin) return;
    this.recomputePinPositions();
    const missed = pin.snapshot?.missed && location.href === pin.snapshot.href ? pin.snapshot.view : undefined;
    if (missed || pin.y < 40 || pin.y > this.layer.clientHeight - 120) {
      // Only a deliberate jump from the Pins menu scrolls. Copy itself never moves the page.
      if (missed) window.scrollTo({ left: missed.scrollX, top: missed.scrollY, behavior: 'instant' });
      else window.scrollBy({ top: pin.y - this.layer.clientHeight / 2.6, behavior: 'instant' });
      this.recomputePinPositions();
      this.renderPins();
      this.renderRedactions();
    }
    this.openPopover(pin.id);
  }

  private sendOrCopy(): void {
    if (this.bridgeState === 'connected') void this.handleSendToAgent();
    else void this.handleCopyPrompt();
  }

  private openConnect(): void {
    this.closeMenus();
    void chrome.runtime.sendMessage({ type: 'OPEN_CONNECT' }).catch(() => {
      window.open('https://usefoveo.com/#install', '_blank', 'noopener,noreferrer');
    });
  }

  private getSelectedTarget(): DispatchTarget | null {
    if (!this.targetsEnabled || !this.selectedTargetId) return null;
    return this.targets.find((t) => t.id === this.selectedTargetId) ?? null;
  }

  private setTargetMenuOpen(open: boolean): void {
    if (open) {
      this.annotationEpoch++;
      this.cancelAutoExit();
      if (this.pinsMenuOpen) this.setPinsMenuOpen(false);
      if (this.shortcutsMenuOpen) this.setShortcutsMenuOpen(false);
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
    trigger.setAttribute('aria-label', 'Choose where to send');
    trigger.title = 'Choose where to send';
    trigger.innerHTML = `<span class="fvo-target-chevron">${icon('chev', 14, 2)}</span>`;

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
    this.sendBtn.parentElement!.append(picker);

    this.targetPickerEl = picker;
    this.targetTriggerBtn = trigger;
    this.targetMenuEl = menu;
  }

  private renderTargetPicker(): void {
    if ((!this.targetsEnabled && this.selectedTargetId === null) || this.bridgeState !== 'connected') {
      this.removeTargetPicker();
      this.updateDockState();
      return;
    }

    this.ensureTargetPicker();
    if (!this.targetTriggerBtn || !this.targetMenuEl) return;

    const activeTarget = this.getSelectedTarget();
    const missing = this.selectedTargetId !== null && !activeTarget;
    this.targetTriggerBtn.classList.toggle('is-targeted', Boolean(activeTarget));
    this.targetTriggerBtn.title = activeTarget
      ? `Sending to ${activeTarget.name}`
      : missing ? 'Your saved target is unavailable' : 'Sending to the local inbox';

    const focused = this.targetMenuEl.querySelector<HTMLElement>(':focus')?.dataset.targetId;
    const scrollTop = this.targetMenuEl.scrollTop;
    this.targetMenuEl.innerHTML = '<div class="fvo-menu-head"><span>Send to</span></div>';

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
        check.innerHTML = icon('check', 15, 2.2);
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
      notice.textContent = 'Your saved target is gone. Choose where to send.';
      this.targetMenuEl.appendChild(notice);
    }

    const local = createOption({
      id: null,
      title: 'Local inbox',
      subtitle: 'Copies a short prompt for any agent',
      selected: this.selectedTargetId === null,
    });
    this.targetMenuEl.appendChild(local);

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
      // Whoever sends to a target finds the targets first.
      if (activeTarget) this.targetMenuEl.append(divider, local);
    } else if (!missing) {
      const empty = document.createElement('div');
      empty.className = 'fvo-target-empty';
      empty.textContent = this.targetsError
        ? 'Targets unavailable. The local inbox still works.'
        : 'No other targets right now.';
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
    this.sendBtn.focus();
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
    if (this.pins.length === 0 && this.bridgeState !== 'offline') return;

    if (this.isSending) return;
    if (this.bridgeState === 'offline') {
      if (await this.refreshBridgeHealth() === 'offline') {
        this.showOfflineHelp();
        this.openConnect();
        return;
      }
      if (this.needsPairing || this.isSending) return;
      // Restore the picker before sending so a reconnect cannot silently reroute a batch.
      await this.refreshTargets();
      if (this.isSending || !this.active || !this.pins.length) return;
      if (this.getSelectedTarget()) {
        this.showToast('Reconnected · Check target, resend');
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
    this.setSendContent('busy', 'Sending');

    try {
      const redactions = [...this.redactions];
      const views = [...new Set(sentPins.flatMap(p => p.snapshot ? [p.snapshot] : []))]
        .filter(snapshot => canVerifyRedactionsForView(snapshot.view, redactions));
      // What a redaction box hides on screen (then or now) is also hidden from the text.
      const collection = this.collectAllRedactionSecrets(redactions, sentPins);
      const pins = sentPins.map(p => ({ ...scrubPlacedPin(p.placed, redactions, collection), id: p.id, number: p.number, note: p.note }));
      const captures = [];
      for (const snapshot of views) {
        const rawDataUrl = await this.readSnapshot(snapshot, sentPins);
        if (!rawDataUrl) {
          const pin = sentPins.find(p => p.snapshot === snapshot)!;
          this.sendBtn.removeAttribute('aria-busy');
          this.isSending = false;
          this.updateDockState();
          this.showToast(`Screenshot missed · Revisit #${pin.number}`);
          return;
        }
        captures.push({ ...snapshot.view, rawDataUrl });
      }
      const response: SendPinsResult = await chrome.runtime.sendMessage({
        type: 'SEND_PINS',
        payload: {
          ...scrubDeep({ url: window.location.href, title: document.title, ...queryMainBridgeErrors() }, collection.global),
          viewport: currentView().viewport,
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

        if (batchId) {
          this.lastSent = { batchId, pins: sentPins, redactions, redactionSecrets: new Map(this.redactionSecrets), status: 'queued' };
        }

        if (!this.active) {
          this.sendBtn.parentElement?.classList.remove('is-success');
          this.sendBtn.style.width = '';
          this.sendBtn.removeAttribute('aria-label');
          if (this.annotationEpoch === sendAnnotationEpoch) {
            this.resetAnnotations();
          }
          return;
        }

        this.sentToBridge = true;

        // Six words or fewer: the batch, where it went, and what is on the clipboard.
        if (!batchId) {
          // Backwards-compatible fallback when paired to a pre-batch bridge daemon
          this.showToast(`Sent ${plural(response.count ?? sentPins.length, 'pin')}`);
        } else if (response.dispatched === true) {
          const targetLabel = response.targetName || selectedTarget?.name || 'target';
          this.showToast(`Sent ${batchId} → ${targetLabel}`);
        } else if (response.dispatched === false) {
          // The target's own reason, when it gives one, says what to do next.
          const why = response.dispatchReason ?? 'Target failed';
          this.showToast(`Saved ${batchId} · ${why}${copied ? ' · Copied' : ''}`, 'warn');
        } else {
          this.showToast(copied ? `Sent ${batchId} · Prompt copied` : `Sent ${batchId} · Ask your agent`);
        }

        if (this.annotationEpoch !== sendAnnotationEpoch || this.activePinId !== null) {
          this.sendBtn.parentElement?.classList.remove('is-success');
          this.updateDockState();
          return;
        }

        this.sendBtn.setAttribute('aria-label', 'Sent');
        this.sendBtn.parentElement?.classList.add('is-success');
        this.setSendContent('check', 'Sent');
        this.sendBtn.disabled = true;

        this.autoExitTimer = window.setTimeout(() => {
          this.autoExitTimer = null;
          this.sendBtn.parentElement?.classList.remove('is-success');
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
      this.showToast(this.needsPairing ? 'Pair again · Copy still works' : 'Couldn’t send · Try again', 'warn');
    }
  }

  private showOfflineHelp(): void {
    this.showToast('Hub offline · Copy still works', 'warn');
  }

  private async handleCopyPrompt(): Promise<void> {
    this.annotationEpoch++;
    this.cancelAutoExit();
    if (this.activePinId) {
      this.commitActivePopover(false);
    }
    this.recomputePinPositions();
    if (this.pins.length === 0) return;

    const redactions = [...this.redactions];
    const collection = this.collectAllRedactionSecrets(redactions, this.pins);
    const copiedPins = [...this.pins];
    const views = [...new Set(copiedPins.flatMap(p => p.snapshot ? [p.snapshot] : []))]
      .filter(snapshot => canVerifyRedactionsForView(snapshot.view, redactions));
    const scrubbedPlaced = this.pins.map(p => scrubPlacedPin(p.placed, redactions, collection));
    // Scrub the page's words, never the person's own notes.
    const input = {
      ...scrubDeep({
        url: window.location.href,
        title: document.title,
        viewport: { width: window.innerWidth, height: window.innerHeight, dpr: window.devicePixelRatio || 1 },
        ...queryMainBridgeErrors(),
      }, collection.global),
      pins: this.pins.map((p, index) => ({ number: p.number, note: p.note, element: scrubbedPlaced[index].element })),
    };
    const promptFor = (screenshotAttached: boolean) =>
      formatStandalonePrompt({ ...input, redactedAreas: redactions.length, screenshotAttached });

    // Start the clipboard write inside the click: the image follows as a promise.
    let copied = false;
    let withImage = false;
    let missed: PinWithElement | undefined;
    if (views.length && typeof ClipboardItem !== 'undefined' && navigator.clipboard?.write) {
      const pins = this.pins.map((p, index) => ({ ...scrubbedPlaced[index], id: p.id, number: p.number, note: p.note }));
      const image = (async () => {
        const captures = [];
        for (const snapshot of views) {
          const rawDataUrl = await this.readSnapshot(snapshot, copiedPins);
          if (!rawDataUrl) missed ??= copiedPins.find(pin => pin.snapshot === snapshot);
          if (rawDataUrl) captures.push({ ...snapshot.view, rawDataUrl });
        }
        const res = captures.length
          ? await chrome.runtime.sendMessage({ type: 'COMPOSITE_CAPTURES', captures, pins, redactions }) as { ok?: boolean; dataUrl?: string }
          : undefined;
        if (!res?.dataUrl) throw new Error('No screenshot');
        return await (await fetch(res.dataUrl)).blob();
      })();
      // Chrome can read the image late or reject the write without reading it.
      // Observe rejection now. ClipboardItem still needs the original promise to fail.
      void image.catch(() => undefined);
      try {
        await navigator.clipboard.write([new ClipboardItem({
          'text/plain': new Blob([promptFor(true)], { type: 'text/plain' }),
          'image/png': image,
        })]);
        copied = withImage = true;
      } catch {
        copied = false;
      }
    }
    if (!copied) copied = await this.copyTextToClipboard(promptFor(false));

    if (!copied) {
      this.showToast('Couldn’t copy · Check clipboard access', 'warn');
      return;
    }
    if (withImage) this.showToast(missed ? 'Copied prompt + partial screenshot' : 'Copied prompt + screenshot');
    else if (missed?.snapshot?.missed && (scrollX !== missed.snapshot.view.scrollX || scrollY !== missed.snapshot.view.scrollY)) {
      this.showToast(`Copied text only · Open pin ${missed.number}, then Copy`, 'warn');
    }
    else this.showToast('Copied text only · Screenshot unavailable', 'warn');
    this.copyBtn.innerHTML = `${icon('check', 15, 2.2)}<span class="fvo-lh">Copied</span>`;
    if (this.copiedTimer !== null) window.clearTimeout(this.copiedTimer);
    this.copiedTimer = window.setTimeout(() => {
      this.copiedTimer = null;
      this.copyBtn.innerHTML = `${icon('copy')}<span class="fvo-lh">Copy</span>`;
    }, 1500);
  }

  // ── Post-send receipt ─────────────────────────────────────────────

  private renderReceipt(): void {
    const sent = this.lastSent;
    if (!sent || !this.receiptEl) return;
    const total = sent.pins.length;
    const done = sent.pins.filter(p => p.status === 'resolved').length;
    const status = done === total && total > 0 ? 'resolved' : sent.status;
    const dot = this.receiptEl.querySelector('.fvo-dot')!;
    dot.className = `fvo-dot ${status === 'resolved' ? 'is-done' : status === 'read' ? 'is-read' : 'is-wait'}`;
    dot.innerHTML = status === 'resolved' ? icon('check', 8, 3.2) : '';
    this.receiptEl.querySelector('.fvo-receipt-text')!.textContent = status === 'resolved'
      ? `${sent.batchId} resolved`
      : done > 0 ? `${sent.batchId} · ${done} of ${total} resolved`
        : status === 'read' ? `${sent.readBy || 'Agent'} is reading ${sent.batchId}`
          : `${sent.batchId} sent · Waiting for agent`;
    this.receiptEl.dataset.status = status;
  }

  private startReceiptPoll(): void {
    this.stopReceiptPoll();
    const poll = async () => {
      const sent = this.lastSent;
      if (!sent || this.active) return this.stopReceiptPoll();
      const res = await chrome.runtime.sendMessage({ type: 'BATCH_STATUS', batchId: sent.batchId })
        .catch(() => undefined) as BatchStatusResult | undefined;
      if (!res?.ok || this.lastSent !== sent) return;
      sent.status = res.status ?? sent.status;
      sent.readBy = res.readBy;
      for (const remote of res.pins ?? []) {
        const local = sent.pins.find(p => p.number === remote.number);
        if (local) local.status = remote.status;
      }
      this.renderReceipt();
      if (sent.status === 'resolved') this.stopReceiptPoll();
    };
    void poll();
    this.receiptTimer = window.setInterval(() => void poll(), 4000);
  }

  private stopReceiptPoll(): void {
    if (this.receiptTimer !== null) window.clearInterval(this.receiptTimer);
    this.receiptTimer = null;
  }

  /** Reopen Pin Mode on the sent pins so resolved checks can be reviewed in place. */
  private reviewLastSent(): void {
    const sent = this.lastSent;
    if (!sent) return;
    if (!this.pins.length) {
      this.pins = sent.pins.map(p => ({ ...p, isNew: false }));
      this.redactions = [...sent.redactions];
      this.redactionSecrets = new Map(sent.redactionSecrets);
      this.undoStack = [];
      this.redoStack = [];
      this.sentToBridge = true;
    }
    this.activate();
    void this.syncResolvedFromBridge();
  }

  private collectAllRedactionSecrets(redactions: RedactionBox[], pins: PinWithElement[]): RedactionCollection {
    if (!redactions.length) return { global: [], short: [] };
    const stored = redactions.flatMap(box => {
      const col = this.redactionSecrets.get(box.id);
      return col ? [col] : [];
    });
    return mergeRedactionCollections(
      ...stored,
      collectRedactionMatches(redactions, this.host),
      collectCoveredPinMatches(pins, redactions),
    );
  }

  private dismissReceipt(): void {
    this.lastSent = null;
    this.stopReceiptPoll();
    if (!this.active && this.host) showLayer(this.layer, false);
  }

  private showToast(message: string, tone?: 'warn'): void {
    this.toastEl.textContent = message;
    this.toastEl.classList.toggle('is-success', !tone && /^(Sent|Copied)/.test(message));
    this.toastEl.classList.toggle('is-warn', tone === 'warn');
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

import type { NetworkErrorEntry } from '../../../mcp/src/network';

export const DEFAULT_BRIDGE_URL = 'http://127.0.0.1:47832';

export interface ExtensionSettings {
  serverUrl: string;
  token: string;
}

export type BridgeConnectionState = 'connected' | 'unauthorized' | 'offline' | 'unconfigured';

export interface BridgeHealthResult {
  status: BridgeConnectionState;
  serverUrl: string;
  /** Hub version advertised on /health for mismatch diagnostics. */
  hubVersion?: string;
  handsEnabled?: boolean;
  handsBrowserConnected?: boolean;
  /** Timestamp (ms) when local sample verification passed for this Hub. */
  samplePassedAt?: number;
  openBatchCount?: number;
  resolvedBatchCount?: number;
  openCount: number;
  resolvedCount: number;
  /** Agents seen on the hub in the last half hour, by handshake name. */
  clients?: string[];
  error?: string;
}

export interface BoundingBox {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface DebugSource {
  fileName?: string;
  lineNumber?: number;
  columnNumber?: number;
}

export interface ComponentHint {
  componentName?: string;
  debugSource?: DebugSource;
}

export interface ElementContext {
  elements?: Array<Pick<ElementContext, 'selector' | 'componentName' | 'text'>>;
  selector: string;
  tag: string;
  id?: string;
  classes: string[];
  text: string;
  outerHtml: string;
  boundingBox: BoundingBox;
  componentName?: string;
  debugSource?: DebugSource;
  computedStyles: Record<string, string>;
}

export interface ConsoleErrorEntry {
  type: 'error' | 'unhandledrejection';
  message: string;
  timestamp: string;
}

export interface ViewportInfo {
  width: number;
  height: number;
  dpr: number;
}

export interface RedactionBox {
  id: string;
  x: number;
  y: number;
  width: number;
  height: number;
  positioning?: 'document' | 'fixed' | 'sticky';
  viewportX?: number;
  viewportY?: number;
  drawnView?: ViewPosition;
}

export interface ViewPosition {
  scrollX: number;
  scrollY: number;
  viewport: ViewportInfo;
}

export interface PlacedPin extends ViewPosition {
  kind: 'region' | 'element';
  x: number;
  y: number;
  element: ElementContext;
}

export interface LocalPin {
  id: string;
  number: number;
  note: string;
  /** Viewport x/y where badge sits */
  x: number;
  y: number;
  /** Offset ratio within element for smooth scroll/resize tracking */
  relX: number;
  relY: number;
  status: 'open' | 'resolved';
  resolution?: string;
  element: ElementContext;
}

export interface DispatchTarget {
  id: string;
  name: string;
  subtitle?: string;
  status?: string;
}

export interface BridgeTargetsResult {
  ok: boolean;
  enabled: boolean;
  targets: DispatchTarget[];
  error?: string;
}

export interface SendPinsResult {
  ok: boolean;
  batchId?: string;
  origin?: string;
  count?: number;
  captureId?: string;
  pins?: Array<{ id: string; number: number; batchId?: string }>;
  dispatched?: boolean;
  targetName?: string;
  dispatchError?: string;
  dispatchReason?: string;
  error?: string;
}

export interface SendPinsPayload {
  url: string;
  title: string;
  viewport: ViewportInfo;
  consoleErrors: ConsoleErrorEntry[];
  networkErrors: NetworkErrorEntry[];
  captures: Array<ViewPosition & { rawDataUrl: string }>;
  pins: Array<PlacedPin & {
    id: string;
    number: number;
    note: string;
  }>;
  redactions: RedactionBox[];
  targetId?: string;
  targetName?: string;
}

export type RuntimeMessage =
  | { type: 'TOGGLE_ACTIVE_TAB' }
  | { type: 'GET_ACTIVE_TAB_STATE' }
  | { type: 'GET_BRIDGE_URL' }
  | { type: 'SAVE_SETTINGS'; settings: ExtensionSettings }
  | { type: 'BRIDGE_HEALTH'; settings?: ExtensionSettings }
  | { type: 'RECENT_BATCHES' }
  | { type: 'GET_TARGETS' }
  | { type: 'GET_ORIGIN_TARGET'; origin: string }
  | { type: 'SET_ORIGIN_TARGET'; origin: string; targetId: string | null }
  | { type: 'PAIR_WITH_TAILSCALE'; bridgeUrl: string }
  | { type: 'PAIR_WITH_CODE'; bridgeUrl: string; code: string }
  | { type: 'PAIR_WITH_NONCE'; bridgeUrl: string; nonce: string }
  | { type: 'CAPTURE_VIEWPORT' }
  | { type: 'SEND_PINS'; payload: SendPinsPayload }
  | { type: 'GET_BRIDGE_PINS'; url?: string }
  | { type: 'CLEAR_BRIDGE_PINS' }
  | { type: 'OPEN_CONNECT' }
  | { type: 'BATCH_STATUS'; batchId: string }
  | { type: 'BATCH_THUMBNAIL'; batchId: string }
  | { type: 'COMPOSITE_CAPTURES'; captures: SendPinsPayload['captures']; pins: SendPinsPayload['pins']; redactions: SendPinsPayload['redactions'] }
  | { type: 'CLOSE_PAIR_TAB' }
  | { type: 'DISCONNECT' }
  | { type: 'HANDS_DELAY'; ms: number }
  | { type: 'HANDS_STATE' }
  | { type: 'HANDS_SET'; enabled: boolean }
  | { type: 'HANDS_CONNECT'; bridgeUrl: string; nonce: string }
  | { type: 'HANDS_STOP' }
  | { type: 'OPEN_SAMPLE' }
  | { type: 'VERIFY_SAMPLE' };

/** What the post-send pill needs from the hub about one batch. */
export interface BatchStatusResult {
  ok: boolean;
  status?: 'queued' | 'read' | 'resolved';
  readBy?: string;
  pins?: Array<{ id: string; number: number; status: 'open' | 'resolved' }>;
}

/** Opening the connect choices from Pin Mode marks the popup's first view. */
export const OPEN_CONNECT_KEY = 'foveoOpenConnect';

export type ContentMessage =
  | { type: 'TOGGLE_PIN_MODE'; force?: boolean }
  | { type: 'GET_PIN_MODE_STATE' };

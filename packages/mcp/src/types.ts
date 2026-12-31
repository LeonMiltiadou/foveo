import type { DesktopPlacement, DesktopSubmission } from './desktop.js';
import type { NetworkErrorEntry } from './network.js';

export type PinStatus = 'open' | 'resolved';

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

export interface ViewportInfo {
  width: number;
  height: number;
  dpr: number;
}

export interface ConsoleErrorEntry {
  type: 'error' | 'unhandledrejection';
  message: string;
  timestamp: string;
}

interface Placement extends DesktopPlacement {
  kind?: 'region' | 'element';
  scrollX?: number;
  scrollY?: number;
}

export interface PinRecord extends Placement {
  id: string;
  batchId?: string;
  number: number;
  note: string;
  status: PinStatus;
  resolution?: string;
  resolvedAt?: string;
  createdAt: string;
  url: string;
  title: string;
  viewport: ViewportInfo;
  source?: 'browser' | 'desktop';
  element?: ElementContext;
  consoleErrors: ConsoleErrorEntry[];
  networkErrors?: NetworkErrorEntry[];
  captureIds?: string[];
  captureId?: string;
}

export interface BatchRecord {
  readBy?: string;
  readAt?: string;
  source?: 'browser' | 'desktop';
  appName?: string;
  windowTitle?: string;
  batchNote?: string;
  captureIds?: string[];
  // A shot without pins can still be resolved as a batch.
  shotStatus?: PinStatus;
  resolution?: string;
  resolvedAt?: string;
  id: string;
  number: number;
  origin: string;
  url: string;
  title: string;
  createdAt: string;
  captureId?: string;
  targetId?: string;
  targetName?: string;
}

export interface BatchSummary extends Pick<BatchRecord, 'readBy' | 'readAt'> {
  source?: 'browser' | 'desktop';
  shotStatus?: PinStatus;
  id: string;
  number: number;
  origin: string;
  url: string;
  title: string;
  createdAt: string;
  openCount: number;
  resolvedCount: number;
  totalCount: number;
  previewNote: string;
  targetId?: string;
  targetName?: string;
}

export interface RecentBatchPinItem {
  id: string;
  number: number;
  note: string;
  status: PinStatus;
}

export interface RecentBatchItem {
  batchId: string;
  status: 'queued' | 'read' | 'resolved';
  readBy?: string;
  readAt?: string;
  prompt: string;
  pinCount: number;
  createdAt: string;
  title: string;
  source: 'browser' | 'desktop';
  sourceLabel: string;
  pageUrl?: string;
  note?: string;
  targetName?: string;
  resolvedAt?: string;
  hasThumbnail: boolean;
  pins: RecentBatchPinItem[];
}

export interface PruneExpiredBatchesResult {
  deletedBatches: number;
  deletedPins: number;
  archivedBatches: number;
  deletedCaptures: number;
}

interface CaptureInfo {
  pinNumbers: number[];
  viewport?: ViewportInfo;
  scrollX?: number;
  scrollY?: number;
}

export interface CaptureRecord extends Partial<CaptureInfo> {
  batchId?: string;
  id: string;
  url: string;
  title: string;
  createdAt: string;
  fileName: string;
  mimeType: 'image/png';
}

export interface PinStoreData {
  version: 1;
  nextBatchNumber: number;
  batches: Record<string, BatchRecord>;
  pins: PinRecord[];
  captures: Record<string, CaptureRecord>;
}

export interface PinInput extends Placement {
  viewport?: ViewportInfo;
  id?: string;
  number: number;
  note: string;
  element?: ElementContext;
}

export interface IncomingPinInput extends PinInput {
  element: ElementContext;
}

export type PinSubmissionInput = BrowserSubmission | DesktopSubmission;

export interface BrowserSubmission {
  source?: 'browser';
  url: string;
  title: string;
  viewport: ViewportInfo;
  pins: IncomingPinInput[];
  batchNote?: string;
  note?: string;
  consoleErrors?: ConsoleErrorEntry[];
  networkErrors?: NetworkErrorEntry[];
  screenshotDataUrl?: string;
  captures?: Array<CaptureInfo & { screenshotDataUrl: string }>;
  targetId?: string;
  targetName?: string;
}

export interface DispatchTarget {
  id: string;
  name: string;
  subtitle?: string;
  status?: string;
}

export interface TargetsResponse {
  enabled: boolean;
  targets: DispatchTarget[];
  error?: string;
}

export interface DispatchWebhookPayload {
  batchId: string;
  targetId: string;
  targetName?: string;
  url: string;
  origin: string;
  title: string;
  /** With `batchId`, what tells one send from another. */
  createdAt: string;
  /** The note on the whole batch. */
  note?: string;
  pinCount: number;
  /** PNG data URLs, annotated and redacted. Only for a webhook whose `GET /targets` says it `accepts` "pictures". */
  pictures?: string[];
  pins: Array<{
    number: number;
    note: string;
    selector?: string;
    componentName?: string;
    /** Which of `pictures` it is on, from 0. */
    picture?: number;
    /** Where it sits, as fractions of that picture. A point has no size. */
    place?: BoundingBox;
  }>;
}

export interface BridgeConfig {
  token: string;
  createdAt: string;
}

export interface RuntimePaths {
  baseDir: string;
  configPath: string;
  storePath: string;
  capturesDir: string;
  lockPath: string;
  logsDir: string;
  logPath: string;
}

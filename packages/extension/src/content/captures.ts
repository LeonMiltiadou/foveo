import type { PlacedPin, ViewPosition } from '../shared/types';

export function currentView(): ViewPosition {
  return {
    scrollX: window.scrollX,
    scrollY: window.scrollY,
    viewport: { width: innerWidth, height: innerHeight, dpr: devicePixelRatio },
  };
}

function matches(a: ViewPosition, b: ViewPosition, tolerance = 0): boolean {
  return a.viewport.width === b.viewport.width && a.viewport.height === b.viewport.height &&
    a.viewport.dpr === b.viewport.dpr && Math.abs(a.scrollX - b.scrollX) <= tolerance &&
    Math.abs(a.scrollY - b.scrollY) <= tolerance;
}

export interface Snapshot {
  view: ViewPosition;
  image: Promise<string | undefined>;
}

export function canReuse({ view }: Snapshot, pin: PlacedPin): boolean {
  const x = pin.x + pin.scrollX - view.scrollX;
  const y = pin.y + pin.scrollY - view.scrollY;
  return matches(view, pin, 40) && x >= 0 && y >= 0 && x < view.viewport.width && y < view.viewport.height;
}

// Keep unannotated pixels only in the isolated content script, as long as a pin
// references this view. The service worker can sleep between placement and Send.
export async function takeSnapshot(host: HTMLElement, view: ViewPosition): Promise<string | undefined> {
  const sameView = () => !document.hidden && matches(currentView(), view);
  for (let attempt = 0; attempt < 2 && sameView(); attempt++) {
    host.setAttribute('data-capture', '');
    try {
      await new Promise<void>(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
      if (!sameView()) return;
      const response = await chrome.runtime.sendMessage({ type: 'CAPTURE_VIEWPORT' });
      if (response?.rawDataUrl && sameView()) return response.rawDataUrl;
      if (!response?.retry) return;
    } catch {
      return;
    } finally {
      host.removeAttribute('data-capture');
    }
    // Chrome limits captureVisibleTab to two calls per second.
    await new Promise(resolve => setTimeout(resolve, 1050));
  }
}

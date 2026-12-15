// One Foveo host per document: Pin Mode and the Hands pill both live in #foveo-root's shadow root,
// so every capture hides both with one attribute and Hands can never act on either.

export const FOVEO_ROOT_ID = 'foveo-root';

export interface FoveoRoot {
  host: HTMLElement;
  shadow: ShadowRoot;
}

// Marks the host as ours. Pin Mode and Hands share this extension's isolated world, so both see the
// mark; the page cannot, so a page element that happens to use the same id is never mistaken for it.
const OWNED = Symbol.for('foveo.root');

/** True only for the host this extension created, never for a page element with the same id. */
export function isFoveoHost(node: Node | null): node is HTMLElement {
  return node instanceof HTMLElement && (node as unknown as Record<symbol, unknown>)[OWNED] === true;
}

/** The live #foveo-root and its shadow root, created on first use and re-attached if a page removed it. */
export function foveoRoot(): FoveoRoot {
  for (const el of document.querySelectorAll(`#${FOVEO_ROOT_ID}`)) {
    if (isFoveoHost(el) && el.isConnected && el.shadowRoot) return { host: el, shadow: el.shadowRoot };
  }
  const host = document.createElement('div');
  host.id = FOVEO_ROOT_ID;
  (host as unknown as Record<symbol, unknown>)[OWNED] = true;
  const shadow = host.attachShadow({ mode: 'open' });
  document.documentElement.appendChild(host);
  return { host, shadow };
}

/** The extension's host if it exists, without creating one. */
export function existingFoveoRoot(): HTMLElement | undefined {
  for (const el of document.querySelectorAll(`#${FOVEO_ROOT_ID}`)) if (isFoveoHost(el)) return el;
  return undefined;
}

/**
 * Shows or hides one Foveo layer, and hides #foveo-root itself whenever no layer is showing, so a
 * page without Pin Mode or a Hands pill on screen carries a hidden host, as before Hands existed.
 */
export function showLayer(layer: HTMLElement, on: boolean): void {
  layer.hidden = !on;
  const host = layer.getRootNode() instanceof ShadowRoot ? (layer.getRootNode() as ShadowRoot).host as HTMLElement : null;
  if (!host) return;
  host.hidden = ![...host.shadowRoot!.children].some((el) => el.classList.contains('fvo-layer') && !(el as HTMLElement).hidden);
}

/** True when the node is Foveo's host or anything inside its shadow tree. */
export function insideFoveo(node: Node | null): boolean {
  for (let n: Node | null = node; n; ) {
    if (isFoveoHost(n)) return true;
    const parent: Node | null = n.parentNode;
    n = parent instanceof ShadowRoot ? parent.host : parent;
  }
  return false;
}

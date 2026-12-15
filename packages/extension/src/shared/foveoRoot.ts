// One Foveo host per document: Pin Mode and the Hands pill both live in #foveo-root's shadow root,
// so every capture hides both with one attribute and Hands can never act on either.

export const FOVEO_ROOT_ID = 'foveo-root';

export interface FoveoRoot {
  host: HTMLElement;
  shadow: ShadowRoot;
}

/** The live #foveo-root and its shadow root, created on first use and re-attached if a page removed it. */
export function foveoRoot(): FoveoRoot {
  const existing = document.getElementById(FOVEO_ROOT_ID);
  if (existing?.shadowRoot && existing.isConnected) return { host: existing, shadow: existing.shadowRoot };
  const host = document.createElement('div');
  host.id = FOVEO_ROOT_ID;
  const shadow = host.attachShadow({ mode: 'open' });
  document.documentElement.appendChild(host);
  return { host, shadow };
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

/** True when the node is #foveo-root or anything inside its shadow tree. */
export function insideFoveo(node: Node | null): boolean {
  for (let n: Node | null = node; n; ) {
    if (n instanceof HTMLElement && n.id === FOVEO_ROOT_ID) return true;
    const parent: Node | null = n.parentNode;
    n = parent instanceof ShadowRoot ? parent.host : parent;
  }
  return false;
}

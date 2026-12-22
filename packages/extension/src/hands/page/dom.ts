// Reading the page for Hands: roles, accessible names, visibility and secure fields.
// Nothing here writes to the page. Values of secure fields are never read.

import { isFoveoHost } from '../../shared/foveoRoot';

/** Open and closed shadow roots. chrome.dom reaches closed ones from an extension's isolated world. */
export function shadowOf(el: Element, strict = false): ShadowRoot | null {
  try {
    const dom = (globalThis as { chrome?: { dom?: { openOrClosedShadowRoot?: (e: HTMLElement) => ShadowRoot | null } } }).chrome?.dom;
    if (dom?.openOrClosedShadowRoot && el instanceof HTMLElement) return dom.openOrClosedShadowRoot(el) ?? null;
    if (strict && el instanceof HTMLElement) throw new Error('Shadow inspection unavailable');
  } catch (error) {
    if (strict) throw error;
    // Fall back to open roots only for outlines.
  }
  return el.shadowRoot;
}

/** Children in the composed tree: a shadow host's shadow content, else its light children. */
export function composedChildren(el: Element | ShadowRoot | Document, inspectRoot?: (root: ShadowRoot) => void): Element[] {
  if (el instanceof Element) {
    const root = shadowOf(el, !!inspectRoot);
    if (root) {
      inspectRoot?.(root);
      // Slotted light children render through slots; walk the shadow tree and expand slots.
      return Array.from(root.children);
    }
    if (el instanceof HTMLSlotElement) {
      const assigned = el.assignedElements({ flatten: true });
      return assigned.length ? assigned : Array.from(el.children);
    }
  }
  return Array.from((el as ParentNode).children);
}

export function composedParent(el: Element): Element | null {
  if (el.assignedSlot) return el.assignedSlot;
  const parent = el.parentNode;
  if (parent instanceof ShadowRoot) return parent.host;
  return parent instanceof Element ? parent : null;
}

export function isFoveo(el: Element): boolean {
  for (let n: Element | null = el; n; n = composedParent(n)) {
    if (isFoveoHost(n)) return true;
  }
  return false;
}

/** Deepest active element, through shadow roots and same-document focus. */
export function deepActive(): Element | null {
  let active: Element | null = document.activeElement;
  while (active) {
    const root = shadowOf(active);
    if (!root?.activeElement) break;
    active = root.activeElement;
  }
  return active;
}

const INPUT_ROLES: Record<string, string> = {
  button: 'button', submit: 'button', reset: 'button', image: 'button',
  checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox',
};

// :disabled accounts for fieldset inheritance and the first legend exception.
export function isDisabled(el: Element): boolean {
  return el.matches(':disabled') || el.getAttribute('aria-disabled') === 'true';
}

export function roleOf(el: Element): string {
  const explicit = el.getAttribute('role')?.trim().split(/\s+/)[0];
  if (explicit && explicit !== 'presentation' && explicit !== 'none') return explicit.toLowerCase();
  const tag = el.tagName.toLowerCase();
  switch (tag) {
    case 'a': case 'area': return el.hasAttribute('href') ? 'link' : '';
    case 'button': return 'button';
    case 'summary': return 'button';
    case 'input': {
      const type = (el.getAttribute('type') ?? 'text').toLowerCase();
      if (type === 'hidden') return '';
      if (INPUT_ROLES[type]) return INPUT_ROLES[type];
      return el.hasAttribute('list') ? 'combobox' : 'textbox';
    }
    case 'textarea': return 'textbox';
    case 'select': return (el as HTMLSelectElement).multiple || (el as HTMLSelectElement).size > 1 ? 'listbox' : 'combobox';
    case 'option': return 'option';
    case 'img': return el.getAttribute('alt') ? 'img' : '';
    case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading';
    case 'nav': return 'navigation';
    case 'main': return 'main';
    case 'form': return 'form';
    case 'dialog': return 'dialog';
    case 'iframe': case 'frame': return 'iframe';
    case 'output': return 'status';
    case 'label': return 'label';
    default:
      if ((el as HTMLElement).isContentEditable && !(composedParent(el) as HTMLElement | null)?.isContentEditable) return 'textbox';
      return '';
  }
}

const AUTHOR_NAMED = new Set(['form', 'navigation', 'main', 'region', 'group', 'radiogroup', 'menu', 'listbox', 'tabpanel', 'dialog', 'alertdialog', 'tablist', 'toolbar']);

export const INTERACTIVE = new Set([
  'button', 'link', 'textbox', 'searchbox', 'checkbox', 'radio', 'switch', 'combobox', 'listbox', 'option',
  'menuitem', 'menuitemcheckbox', 'menuitemradio', 'tab', 'slider', 'spinbutton', 'treeitem', 'iframe',
]);
export const CONTEXT = new Set(['heading', 'dialog', 'alertdialog', 'alert', 'status', 'form', 'navigation', 'main', 'region', 'tabpanel', 'menu', 'listbox', 'radiogroup', 'group']);

export function isVisible(el: Element): boolean {
  if (!el.isConnected) return false;
  if (el.closest('[aria-hidden="true"], [inert]')) return false;
  return isPainted(el);
}

/** Whether the element can show up in a screenshot: has a box and is not hidden by CSS. */
export function isPainted(el: Element): boolean {
  if (!el.isConnected) return false;
  const html = el as HTMLElement;
  if (typeof html.checkVisibility === 'function' && !html.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true } as CheckVisibilityOptions)) {
    return false;
  }
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

const SECURE_AUTOCOMPLETE = /\b(current-password|new-password|one-time-code|cc-number|cc-csc|cc-exp|cc-exp-month|cc-exp-year)\b/i;
// A word list cannot know every site, so it errs on the side of handing a field back.
const SECURE_WORDS = /(pass(word|code|phrase)|\botp\b|one[-_ ]?time|2fa|totp|verification[-_ ]?code|security[-_ ]?code|\bcvc\b|\bcvv\b|\bcsc\b|\bcard\b|card[-_ ]?(number|no\b)|cardnumber|cc[-_]?(num|number)|\bpin\b|\biban\b|\bssn\b)/i;

/** Password, one-time code and payment card fields. Hands never reads or types them. */
export function isSecure(el: Element): boolean {
  if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) return false;
  if (el instanceof HTMLInputElement && el.type.toLowerCase() === 'password') return true;
  if (SECURE_AUTOCOMPLETE.test(el.getAttribute('autocomplete') ?? '')) return true;
  const labelledBy = el.getAttribute('aria-labelledby');
  const hints = [el.getAttribute('name'), el.id, el.getAttribute('aria-label'), el.getAttribute('placeholder'),
    labelText(el), labelledBy ? idText(el, labelledBy) : ''].filter(Boolean).join(' ');
  return SECURE_WORDS.test(hints);
}

function idText(el: Element, ids: string): string {
  const root = el.getRootNode() as Document | ShadowRoot;
  return ids.split(/\s+/).map((id) => {
    const target = root.getElementById?.(id) ?? document.getElementById(id);
    return target ? textOf(target, 120) : '';
  }).filter(Boolean).join(' ');
}

function labelText(el: Element): string {
  const labels = (el as HTMLInputElement).labels;
  if (labels?.length) return Array.from(labels).map((l) => textOf(l, 120, el)).join(' ').trim();
  return '';
}

/** Rendered text in the composed tree, skipping hidden subtrees and form values. */
export function textOf(el: Element, max = 120, skip?: Element): string {
  let out = '';
  const walk = (node: Node) => {
    if (out.length > max * 2) return;
    if (node.nodeType === Node.TEXT_NODE) {
      out += node.textContent ?? '';
      return;
    }
    if (!(node instanceof Element) || node === skip) return;
    const tag = node.tagName;
    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'TEMPLATE' || tag === 'NOSCRIPT' || tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
    if (isFoveoHost(node)) return;
    if (node instanceof HTMLElement && node.hidden) return;
    if (node.getAttribute('aria-hidden') === 'true') return;
    const root = shadowOf(node);
    const kids: Node[] = root ? Array.from(root.childNodes) : node instanceof HTMLSlotElement && node.assignedNodes({ flatten: true }).length
      ? node.assignedNodes({ flatten: true }) : Array.from(node.childNodes);
    const block = /^(DIV|P|LI|TR|BR|H[1-6]|SECTION|ARTICLE)$/.test(tag);
    if (block) out += ' ';
    for (const kid of kids) walk(kid);
    if (block) out += ' ';
  };
  walk(el);
  return clean(out, max);
}

export function clean(text: string, max = 120): string {
  const flat = text.replace(/\s+/g, ' ').trim();
  return flat.length > max ? `${flat.slice(0, max - 1)}…` : flat;
}

/** A practical accessible name: labelledby, label, aria-label, alt, title, placeholder, then text. Never a secure value. */
export function nameOf(el: Element, max = 80): string {
  const labelledby = el.getAttribute('aria-labelledby');
  if (labelledby) {
    const text = idText(el, labelledby);
    if (text) return clean(text, max);
  }
  const aria = el.getAttribute('aria-label');
  if (aria?.trim()) return clean(aria, max);
  if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement) {
    const label = labelText(el);
    if (label) return clean(label, max);
    if (el instanceof HTMLInputElement && ['button', 'submit', 'reset'].includes(el.type)) {
      return clean(el.value || (el.type === 'submit' ? 'Submit' : el.type === 'reset' ? 'Reset' : ''), max);
    }
    if (el instanceof HTMLInputElement && el.type === 'image') return clean(el.alt || 'Submit', max);
    const hint = el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || '';
    return clean(hint, max);
  }
  if (el instanceof HTMLImageElement) return clean(el.alt, max);
  if (el instanceof HTMLIFrameElement) return clean(el.title || el.name || '', max);
  // Landmarks and containers are named by their author only, never by everything inside them.
  if (AUTHOR_NAMED.has(roleOf(el))) return clean(el.getAttribute('title') ?? '', max);
  const text = textOf(el, max);
  if (text) return text;
  return clean(el.getAttribute('title') ?? '', max);
}

/** Checked state for checkboxes, radios and switches, or undefined. */
export function checkedOf(el: Element): boolean | undefined {
  if (el instanceof HTMLInputElement && (el.type === 'checkbox' || el.type === 'radio')) return el.checked;
  const aria = el.getAttribute('aria-checked') ?? el.getAttribute('aria-pressed');
  if (aria === 'true') return true;
  if (aria === 'false') return false;
  return undefined;
}

/** A short identity for ref re-checks. Changes when the element's role, name or kind changes. */
export function fingerprint(el: Element): string {
  const raw = [roleOf(el), nameOf(el, 60), el.tagName, el.id, el.getAttribute('type') ?? '', el.getAttribute('name') ?? ''].join('|');
  let hash = 5381;
  for (let i = 0; i < raw.length; i += 1) hash = ((hash << 5) + hash + raw.charCodeAt(i)) >>> 0;
  return `${roleOf(el) || el.tagName.toLowerCase()}:${hash.toString(16)}`;
}

/**
 * Deterministic hash of exposed (non-secure) form control values surrounding `el`.
 * Never reads secure/password/card/OTP fields. Used after Allow to verify that the
 * visible form state did not silently mutate while the approval pill was open.
 */
export function formStateOf(el: Element): string {
  const form = ('form' in el && (el as HTMLButtonElement).form) || el.closest('form');
  if (!form) return '';
  const parts: string[] = [];
  const controls = Array.from(form.elements).filter(
    (n) => n instanceof HTMLInputElement || n instanceof HTMLSelectElement || n instanceof HTMLTextAreaElement,
  );
  for (const node of controls) {
    if (isFoveo(node)) continue;
    const tag = node.tagName;
    const type = node.getAttribute('type') ?? '';
    const name = node.getAttribute('name') ?? '';
    if (isSecure(node)) {
      parts.push(`${tag}|${type}|${name}|[secure]`);
      continue;
    }
    const val = node instanceof HTMLSelectElement && node.multiple
      ? Array.from(node.selectedOptions).map((o) => o.value).join('\u001e')
      : node.value;
    parts.push(`${tag}|${type}|${name}|${checkedOf(node) ?? ''}|${val}`);
  }
  const raw = parts.join('\u001f');
  let h1 = 5381;
  let h2 = 2166136261;
  for (let i = 0; i < raw.length; i += 1) {
    const c = raw.charCodeAt(i);
    h1 = ((h1 << 5) + h1 + c) >>> 0;
    h2 = Math.imul(h2 ^ c, 16777619) >>> 0;
  }
  return `${h1.toString(16)}:${h2.toString(16)}`;
}

/** Every element in the composed tree, in document order, skipping Foveo's own UI. */
export function* walk(root: Element | Document | ShadowRoot, inspectRoot?: (root: ShadowRoot) => void,
                     parents?: WeakMap<Element, Element>): Generator<Element> {
  const stack: Element[] = composedChildren(root, inspectRoot).reverse();
  while (stack.length) {
    const el = stack.pop()!;
    if (isFoveoHost(el)) continue;
    yield el;
    const kids = composedChildren(el, inspectRoot);
    for (let i = kids.length - 1; i >= 0; i -= 1) {
      // assignedSlot alone cannot identify a slot inside a closed shadow root.
      parents?.set(kids[i], el);
      stack.push(kids[i]);
    }
  }
}

export function isModal(el: Element): boolean {
  if (el instanceof HTMLDialogElement) return el.open && isVisible(el);
  const role = el.getAttribute('role');
  return (role === 'dialog' || role === 'alertdialog' || el.getAttribute('aria-modal') === 'true') && isVisible(el);
}

export function openModals(): Set<Element> {
  const found = new Set<Element>();
  for (const el of walk(document)) if (isModal(el)) found.add(el);
  return found;
}

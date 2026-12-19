import type { ComponentHint, ConsoleErrorEntry, ElementContext, ViewportInfo } from '../shared/types';

const STYLE_KEYS = [
  'display',
  'position',
  'width',
  'height',
  'fontSize',
  'fontWeight',
  'fontFamily',
  'lineHeight',
  'color',
  'backgroundColor',
  'padding',
  'margin',
  'borderRadius',
  'gap',
  'zIndex',
] as const;

const SECRET_PATTERN =
  /\b(?:sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{16,}|Bearer\s+[A-Za-z0-9._-]{12,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})\b/g;

function escapeCssIdent(ident: string): string {
  if (typeof CSS !== 'undefined' && typeof CSS.escape === 'function') {
    return CSS.escape(ident);
  }
  return ident.replace(/([^a-zA-Z0-9_-])/g, '\\$1');
}

function isUniqueSelector(selector: string, el: Element, doc: Document): boolean {
  try {
    const matches = doc.querySelectorAll(selector);
    return matches.length === 1 && matches[0] === el;
  } catch {
    return false;
  }
}

export function getElementClasses(el: Element): string[] {
  if (el.classList && el.classList.length > 0) {
    return Array.from(el.classList).filter((c) => c.trim().length > 0);
  }
  const attr = el.getAttribute('class') || '';
  return attr
    .split(/\s+/)
    .map((s) => s.trim())
    .filter(Boolean);
}

export function buildUniqueSelector(el: Element, doc: Document = el.ownerDocument || document): string {
  const tag = el.tagName.toLowerCase();

  if (el.id) {
    const byId = `#${escapeCssIdent(el.id)}`;
    if (isUniqueSelector(byId, el, doc)) {
      return byId;
    }
  }

  for (const attr of ['data-testid', 'data-test-id', 'data-cy', 'name', 'aria-label']) {
    const value = el.getAttribute(attr);
    if (value && value.length <= 80 && !value.includes('"')) {
      const candidate = `${tag}[${attr}="${value}"]`;
      if (isUniqueSelector(candidate, el, doc)) {
        return candidate;
      }
    }
  }

  const segments: string[] = [];
  let current: Element | null = el;

  while (current && current.nodeType === 1 && current.tagName.toLowerCase() !== 'html') {
    const curTag = current.tagName.toLowerCase();
    if (current.id) {
      const idSeg = `#${escapeCssIdent(current.id)}`;
      const candidate = [idSeg, ...segments].join(' > ');
      if (isUniqueSelector(candidate, el, doc)) {
        return candidate;
      }
    }

    const classes = getElementClasses(current)
      .filter((c) => !c.startsWith('fvo-') && c.length <= 40)
      .slice(0, 2);

    let seg = curTag;
    if (classes.length > 0) {
      seg += classes.map((c) => `.${escapeCssIdent(c)}`).join('');
    }

    const parent: Element | null = current.parentElement;
    if (parent) {
      const sameTagSiblings = Array.from(parent.children).filter(
        (child) => child.tagName.toLowerCase() === curTag,
      );
      if (sameTagSiblings.length > 1) {
        const idx = sameTagSiblings.indexOf(current) + 1;
        seg = `${seg}:nth-of-type(${idx})`;
      }
    }

    segments.unshift(seg);
    const candidate = segments.join(' > ');
    if (isUniqueSelector(candidate, el, doc)) {
      return candidate;
    }

    current = parent;
  }

  return segments.join(' > ') || tag;
}

export function redactSecretsInText(input: string): string {
  return input.replace(SECRET_PATTERN, '[REDACTED]');
}

export function extractVisibleText(el: Element, maxLen = 220): string {
  const inputType = el.tagName.toLowerCase() === 'input' ? (el.getAttribute('type') || '').toLowerCase() : '';
  if (inputType === 'password') {
    return '[password input]';
  }
  const raw = (el.textContent || '').replace(/\s+/g, ' ').trim();
  const safe = redactSecretsInText(raw);
  if (safe.length <= maxLen) return safe;
  return `${safe.slice(0, maxLen - 1).trimEnd()}…`;
}

export function sanitizeOuterHtml(el: Element, maxLen = 520): string {
  const clone = el.cloneNode(true) as Element;

  // Strip executable/style tags inside the snippet
  for (const node of Array.from(clone.querySelectorAll('script, style, noscript, template'))) {
    node.remove();
  }

  // Strip internal extension attributes, huge data URLs, and sensitive input values
  const walk = [clone, ...Array.from(clone.querySelectorAll('*'))];
  for (const node of walk) {
    for (const attr of Array.from(node.attributes)) {
      const name = attr.name.toLowerCase();
      if (name.startsWith('data-fvo-') || name.startsWith('on')) {
        node.removeAttribute(attr.name);
        continue;
      }
      if (attr.value.startsWith('data:') && attr.value.length > 80) {
        node.setAttribute(attr.name, 'data:[omitted]');
        continue;
      }
      if (name === 'value' && node.tagName.toLowerCase() === 'input') {
        const t = (node.getAttribute('type') || '').toLowerCase();
        if (t === 'password' || t === 'hidden') {
          node.setAttribute('value', '[REDACTED]');
          continue;
        }
      }
      if (SECRET_PATTERN.test(attr.value)) {
        node.setAttribute(attr.name, redactSecretsInText(attr.value));
      }
    }
  }

  const compact = redactSecretsInText(clone.outerHTML.replace(/\s+/g, ' ').trim());
  if (compact.length <= maxLen) return compact;
  return `${compact.slice(0, maxLen - 3)}...`;
}

export function extractComputedStyles(el: Element, win: Window = window): Record<string, string> {
  if (typeof win.getComputedStyle !== 'function') return {};
  const computed = win.getComputedStyle(el);
  const styles: Record<string, string> = {};

  for (const key of STYLE_KEYS) {
    const val = computed[key];
    if (!val) continue;
    // Skip noisy default values to keep prompts clean
    if (key === 'zIndex' && val === 'auto') continue;
    if (key === 'gap' && (val === 'normal' || val === '0px')) continue;
    if (key === 'borderRadius' && val === '0px') continue;
    if (key === 'position' && val === 'static') continue;
    styles[key] = val;
  }

  return styles;
}

export function extractElementContext(el: Element, componentHint?: ComponentHint): ElementContext {
  const rect = el.getBoundingClientRect();
  const tag = el.tagName.toLowerCase();
  const classes = getElementClasses(el).filter((c) => !c.startsWith('fvo-'));
  const doc = el.ownerDocument || document;
  const win = doc.defaultView || window;

  return {
    selector: buildUniqueSelector(el, doc),
    tag,
    ...(el.id ? { id: el.id } : {}),
    classes,
    text: extractVisibleText(el),
    outerHtml: sanitizeOuterHtml(el),
    boundingBox: {
      x: Math.round(rect.left),
      y: Math.round(rect.top),
      width: Math.round(rect.width),
      height: Math.round(rect.height),
    },
    ...(componentHint?.componentName ? { componentName: componentHint.componentName } : {}),
    ...(componentHint?.debugSource ? { debugSource: componentHint.debugSource } : {}),
    computedStyles: extractComputedStyles(el, win),
  };
}

export function formatElementPill(el: Element, componentName?: string): string {
  const tag = el.tagName.toLowerCase();
  const idPart = el.id ? `#${el.id}` : '';
  const cls = getElementClasses(el)
    .filter((c) => !c.startsWith('fvo-'))
    .slice(0, 2)
    .map((c) => `.${c}`)
    .join('');
  const domLabel = `${tag}${idPart || cls}`;
  return componentName ? `<${componentName} /> ${domLabel}` : domLabel;
}

export interface StandalonePromptInput {
  url: string;
  title: string;
  viewport: ViewportInfo;
  consoleErrors: ConsoleErrorEntry[];
  pins: Array<{
    number: number;
    note: string;
    element: ElementContext;
  }>;
  /** Areas the person blacked out; their text is already [REDACTED] here. */
  redactedAreas?: number;
  /** The annotated, redacted screenshot rides along on the clipboard. */
  screenshotAttached?: boolean;
}

export function formatStandalonePrompt(input: StandalonePromptInput): string {
  const lines: string[] = [];
  lines.push(`# Foveo Pins`);
  lines.push(`Page: ${input.title ? `${input.title} (${input.url})` : input.url}`);
  lines.push(`Viewport: ${input.viewport.width}x${input.viewport.height} @ ${input.viewport.dpr}x DPR`);
  if (input.screenshotAttached) lines.push('Screenshot: attached (numbered pins, redactions blacked out)');
  else if (input.screenshotAttached === false) lines.push('Screenshot: unavailable (text only)');
  if (input.redactedAreas) {
    lines.push(`Redacted: ${input.redactedAreas} ${input.redactedAreas === 1 ? 'area' : 'areas'} (hidden text shows as [REDACTED])`);
  }

  if (input.consoleErrors.length > 0) {
    lines.push('');
    lines.push('## Console Errors');
    for (const err of input.consoleErrors.slice(-10)) {
      lines.push(`- [${err.type}] ${err.message}`);
    }
  }

  lines.push('');
  lines.push('## Pin Notes');

  const sorted = [...input.pins].sort((a, b) => a.number - b.number);
  for (const pin of sorted) {
    const el = pin.element;
    lines.push('');
    lines.push(`${pin.number}. **${pin.note || '(no note)'}**`);
    for (const item of el.elements ?? []) {
      lines.push(`   - In region: ${item.selector} ${item.componentName || ''} ${JSON.stringify(item.text)}`);
    }
    lines.push(`   - Selector: \`${el.selector}\``);
    if (el.componentName) {
      const loc = el.debugSource?.fileName
        ? ` (${el.debugSource.fileName}${el.debugSource.lineNumber ? `:${el.debugSource.lineNumber}` : ''})`
        : '';
      lines.push(`   - Component: \`${el.componentName}\`${loc}`);
    }
    if (el.text) {
      lines.push(`   - Text: ${JSON.stringify(el.text)}`);
    }
    lines.push(
      `   - Box: x=${el.boundingBox.x}, y=${el.boundingBox.y}, w=${el.boundingBox.width}, h=${el.boundingBox.height}`,
    );
    const styleEntries = Object.entries(el.computedStyles);
    if (styleEntries.length > 0) {
      lines.push(`   - Styles: ${styleEntries.map(([k, v]) => `${k}: ${v}`).join('; ')}`);
    }
  }

  return lines.join('\n');
}

export function regionContext(
  box: ElementContext['boundingBox'],
  inspect: (el: Element) => ComponentHint,
): ElementContext {
  const elements: NonNullable<ElementContext['elements']> = [];
  for (const el of document.body.querySelectorAll<HTMLElement>('*')) {
    if (!el.matches('button,a,input,select,textarea,img,svg,[role]') &&
        !Array.from(el.childNodes).some(node => node.nodeType === Node.TEXT_NODE && node.textContent?.trim())) continue;
    const rect = el.getBoundingClientRect();
    const left = Math.max(box.x, rect.left);
    const top = Math.max(box.y, rect.top);
    const right = Math.min(box.x + box.width, rect.right);
    const bottom = Math.min(box.y + box.height, rect.bottom);
    if (left >= right || top >= bottom || !el.checkVisibility({ checkOpacity: true })) continue;
    const hit = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
    if (!el.contains(hit)) continue;
    const { componentName } = inspect(el);
    const text = redactSecretsInText((el.innerText || '').replace(/\s+/g, ' ').trim()).slice(0, 80);
    elements.push({
      selector: buildUniqueSelector(el), text,
      ...(componentName && !/^\$?\u2060?[a-z]{1,2}$/.test(componentName) ? { componentName } : {}),
    });
    if (elements.length === 5) break;
  }
  return {
    selector: `Region · ${box.width} × ${box.height}`, tag: 'region', boundingBox: box,
    elements, classes: [], text: '', outerHtml: '', computedStyles: {},
  };
}

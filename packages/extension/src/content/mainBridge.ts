import { requestPath, type NetworkErrorEntry } from '../../../mcp/src/network';

// Runs in world: "MAIN" (CSP-safe via chrome.scripting.executeScript)
// Captures React/Vue/Svelte component hints and recent page console errors for Foveo.

interface MainBridgeConsoleEntry {
  type: 'error' | 'unhandledrejection';
  message: string;
  timestamp: string;
}

interface MainBridgeWindow extends Window {
  __foveoMainBridgeLoaded?: boolean;
}

(function initFoveoMainBridge() {
  const win = window as MainBridgeWindow;
  if (win.__foveoMainBridgeLoaded) return;
  win.__foveoMainBridgeLoaded = true;

  const MAX_ERRORS = 20;
  const errors: MainBridgeConsoleEntry[] = [];

  function pushError(type: 'error' | 'unhandledrejection', raw: unknown) {
    const message = formatUnknown(raw).slice(0, 500);
    if (!message) return;
    errors.push({
      type,
      message,
      timestamp: new Date().toISOString(),
    });
    if (errors.length > MAX_ERRORS) {
      errors.splice(0, errors.length - MAX_ERRORS);
    }
  }

  function formatUnknown(val: unknown): string {
    if (typeof val === 'string') return val;
    if (val instanceof Error) return val.message || val.name;
    try {
      return JSON.stringify(val);
    } catch {
      return String(val);
    }
  }

  const origConsoleError = console.error.bind(console);
  console.error = (...args: unknown[]) => {
    try {
      pushError('error', args.map(formatUnknown).join(' '));
    } catch {
      // ignore
    }
    return origConsoleError(...args);
  };

  window.addEventListener('error', (event) => {
    const msg = event.error ? formatUnknown(event.error) : event.message;
    pushError('error', msg);
  });

  window.addEventListener('unhandledrejection', (event) => {
    pushError('unhandledrejection', event.reason);
  });

  const failures: NetworkErrorEntry[] = [];
  function record(method: string, urlPath: string | undefined, status: number) {
    if (!urlPath || (status !== 0 && status < 400)) return;
    failures.push({ method, urlPath, status, timestamp: new Date().toISOString() });
    if (failures.length > 5) failures.shift();
  }

  const originalFetch = window.fetch;
  window.fetch = function (...args) {
    const result = originalFetch.apply(this, args);
    try {
      const [input, init] = args;
      const request = input instanceof Request ? input : undefined;
      const url = request?.url ?? (input instanceof URL ? input.href : input);
      // Avoid coercing user objects or invoking a method getter twice.
      const descriptor = init && Object.getOwnPropertyDescriptor(init, 'method');
      const method = descriptor ? descriptor.value : request?.method ?? 'GET';
      if (typeof url === 'string' && typeof method === 'string') {
        const path = requestPath(url, document.baseURI);
        void result.then(
          response => { if (response.status >= 400) record(method, path, response.status); },
          () => record(method, path, 0),
        ).catch(() => {});
      }
    } catch {
      // Observation must never replace a page's promise or its rejection.
    }
    return result;
  };

  const originalOpen = XMLHttpRequest.prototype.open;
  const requests = new WeakMap<XMLHttpRequest, { method: string; path: string }>();
  function onRequestEnd(this: XMLHttpRequest) {
    const request = requests.get(this);
    if (request) record(request.method, request.path, this.status);
  }
  XMLHttpRequest.prototype.open = function (this: XMLHttpRequest, ...args: Parameters<typeof originalOpen>) {
    const result = originalOpen.apply(this, args);
    try {
      requests.delete(this);
      const [method, url] = args;
      const raw = url instanceof URL ? url.href : url;
      const path = typeof raw === 'string' && requestPath(raw, document.baseURI);
      if (path && typeof method === 'string') {
        requests.set(this, { method, path });
        this.addEventListener('loadend', onRequestEnd);
      }
    } catch {
      // Leave the original request alone.
    }
    return result;
  } as typeof originalOpen;

  function inspectFrameworkComponent(el: Element): {
    componentName?: string;
    debugSource?: { fileName?: string; lineNumber?: number; columnNumber?: number };
  } {
    const rec = el as unknown as Record<string, unknown>;

    // 1. React (__reactFiber$ or __reactInternalInstance$)
    const keys = Object.keys(rec);
    const reactKey = keys.find(
      (k) => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$'),
    );
    if (reactKey) {
      let fiber = rec[reactKey] as Record<string, unknown> | null | undefined;
      let steps = 0;
      while (fiber && steps < 30) {
        steps += 1;
        const type = fiber.type as
          | string
          | { displayName?: string; name?: string; render?: { displayName?: string; name?: string } }
          | undefined;
        if (type && typeof type !== 'string') {
          const name = type.displayName || type.name || type.render?.displayName || type.render?.name;
          const minified = /^\$?\u2060?[a-z]{1,2}$/.test(name ?? '');
          if (name && !minified && !name.startsWith('_') && name !== 'Fragment' && name !== 'Suspense') {
            const src = fiber._debugSource as
              | { fileName?: string; lineNumber?: number; columnNumber?: number }
              | undefined;
            return {
              componentName: name,
              ...(src?.fileName
                ? {
                    debugSource: {
                      fileName: src.fileName,
                      lineNumber: src.lineNumber,
                      columnNumber: src.columnNumber,
                    },
                  }
                : {}),
            };
          }
        }
        fiber = fiber.return as Record<string, unknown> | null | undefined;
      }
    }

    // 2. Vue 3 (__vueParentComponent) / Vue 2 (__vue__)
    const vueComp = (rec.__vueParentComponent || rec.__vue__) as
      | { type?: { name?: string; __name?: string; __file?: string }; $options?: { name?: string; __file?: string } }
      | undefined;
    if (vueComp) {
      const name = vueComp.type?.name || vueComp.type?.__name || vueComp.$options?.name;
      const file = vueComp.type?.__file || vueComp.$options?.__file;
      if (name || file) {
        return {
          ...(name ? { componentName: name } : {}),
          ...(file ? { debugSource: { fileName: file } } : {}),
        };
      }
    }

    // 3. Svelte dev builds (__svelte_meta)
    const svelteMeta = rec.__svelte_meta as
      | { loc?: { file?: string; line?: number; column?: number } }
      | undefined;
    if (svelteMeta?.loc?.file) {
      const base = svelteMeta.loc.file.split('/').pop()?.replace(/\.svelte$/, '');
      return {
        ...(base ? { componentName: base } : {}),
        debugSource: {
          fileName: svelteMeta.loc.file,
          lineNumber: svelteMeta.loc.line,
          columnNumber: svelteMeta.loc.column,
        },
      };
    }

    return {};
  }

  window.addEventListener('foveo:inspect', () => {
    const target = document.querySelector('[data-fvo-inspect="1"]');
    if (!target) return;
    try {
      const info = inspectFrameworkComponent(target);
      target.setAttribute('data-fvo-inspect-result', JSON.stringify(info));
    } catch {
      target.setAttribute('data-fvo-inspect-result', '{}');
    }
  });

  window.addEventListener('foveo:get-errors', () => {
    try {
      document.documentElement.setAttribute('data-fvo-errors', JSON.stringify({ errors, failures }));
    } catch {
      document.documentElement.setAttribute('data-fvo-errors', '[]');
    }
  });
})();

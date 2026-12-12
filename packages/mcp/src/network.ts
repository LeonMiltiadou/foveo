// Shared by the browser bundle and the store. Never forward a raw URL, server
// reason phrase, error message or an arbitrary object from the page.
export interface NetworkErrorEntry {
  method: string;
  urlPath: string;
  status: number;
  timestamp: string;
}

export function requestPath(raw: string, base?: string): string | undefined {
  try {
    const url = new URL(raw, base);
    if (url.protocol === 'http:' || url.protocol === 'https:') return url.origin + url.pathname;
  } catch {
    // Invalid URLs have no safe path to report.
  }
}

export function networkErrors(value: unknown): NetworkErrorEntry[] {
  if (!Array.isArray(value)) return [];
  const entries: NetworkErrorEntry[] = [];
  for (const item of value.slice(-5)) {
    if (!item || typeof item.urlPath !== 'string' || typeof item.method !== 'string') continue;
    const urlPath = requestPath(item.urlPath);
    const { status, timestamp } = item;
    if (!urlPath || !/^[a-z]{1,24}$/i.test(item.method)) continue;
    if (!Number.isInteger(status) || (status !== 0 && (status < 400 || status > 599))) continue;
    if (typeof timestamp !== 'string' || !Number.isFinite(Date.parse(timestamp))) continue;
    entries.push({ method: item.method.toUpperCase(), urlPath, status, timestamp: new Date(timestamp).toISOString() });
  }
  return entries;
}

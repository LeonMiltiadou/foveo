import { DEFAULT_BRIDGE_URL } from './types';

function isLoopbackHost(hostname: string): boolean {
  return hostname === '127.0.0.1' || hostname === 'localhost' || hostname === '[::1]';
}

export function normalizeServerUrl(url: string | undefined): string {
  const trimmed = (url || DEFAULT_BRIDGE_URL).trim().replace(/\/+$/, '');
  if (!trimmed) return DEFAULT_BRIDGE_URL;
  try {
    const parsed = new URL(trimmed);
    if (!parsed.hostname) {
      return DEFAULT_BRIDGE_URL;
    }
    if (parsed.protocol === 'http:') {
      if (!isLoopbackHost(parsed.hostname)) {
        return DEFAULT_BRIDGE_URL;
      }
    } else if (parsed.protocol !== 'https:') {
      return DEFAULT_BRIDGE_URL;
    }
    const cleanPath = parsed.pathname === '/' ? '' : parsed.pathname.replace(/\/+$/, '');
    return `${parsed.protocol}//${parsed.host}${cleanPath}`;
  } catch {
    return DEFAULT_BRIDGE_URL;
  }
}

export function isLoopbackBridgeUrl(url: string | undefined): boolean {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== 'http:') return false;
    return isLoopbackHost(parsed.hostname);
  } catch {
    return false;
  }
}

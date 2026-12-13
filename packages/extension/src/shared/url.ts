import { DEFAULT_BRIDGE_URL } from './types';

function isLoopbackHost(hostname: string): boolean {
  return hostname === '127.0.0.1' || hostname === 'localhost' || hostname === '[::1]';
}

export function parseServerUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    if (parsed.port === '0' || parsed.username || parsed.password || parsed.search || parsed.hash) return null;
    if (parsed.protocol !== 'https:' &&
        !(parsed.protocol === 'http:' && isLoopbackHost(parsed.hostname))) return null;
    return parsed.origin + parsed.pathname.replace(/\/+$/, '');
  } catch {
    return null;
  }
}

export function normalizeServerUrl(url: string | undefined): string {
  return parseServerUrl(url ?? '') ?? DEFAULT_BRIDGE_URL;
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

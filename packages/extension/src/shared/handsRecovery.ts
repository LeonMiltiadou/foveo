// The popup and Connect tab can be newer than an unpacked extension's running worker.
export const CONNECT_FROM_MAC = 'Click Connect next to Foveo for Chrome in Foveo for Mac → Hands.';
export const RELOAD_HANDS = 'Reload Foveo in your browser’s extensions, then try again. ' + CONNECT_FROM_MAC;
export const HANDS_OFF = 'Hands is off in Foveo. Open Studio → Hands and turn it on.';
export const LOCAL_ONLY = 'Connect links work only on this computer. ' + CONNECT_FROM_MAC;
export const CONNECT_LOCAL_ONLY = 'Unified Connect with Hands works only on this computer. Pair Eyes separately for a remote Hub.';

export function recoveryHint(error?: string): string | undefined {
  return error === 'The hub did not turn Hands on.' || error === 'Foveo did not turn Hands on.' ? RELOAD_HANDS : error;
}

/** Compares major.minor between the extension and the connected Hub without invalidating working Eyes pairing. */
export function versionMismatchHint(extensionVersion: string, hubVersion?: string): string | undefined {
  if (!hubVersion) return undefined;
  const parse = (v: string) => v.trim().replace(/^v/i, '').split('.').slice(0, 2).join('.');
  const ext = parse(extensionVersion);
  const hub = parse(hubVersion);
  if (!ext || !hub || ext === hub) return undefined;
  return `Version mismatch: extension is v${extensionVersion}, Hub is v${hubVersion}. Reload Foveo in extensions or update the Hub; your Eyes pairing stays saved.`;
}

/** Explains offline vs token-mismatch clearly so users don't unnecessarily re-pair Eyes. */
export function eyesRecoveryHint(status: 'offline' | 'unauthorized', serverUrl: string): string {
  let host = serverUrl;
  try { host = new URL(serverUrl).host; } catch { /* keep raw url */ }
  if (status === 'offline') {
    return `Hub at ${host} is offline. Start your agent or open Foveo (no need to pair again). Copy still works.`;
  }
  return `${host} rejected this browser’s Eyes token (different machine or reset Hub). Pair Eyes again below; Hands stays separate.`;
}

// An older worker can leave an unknown message unanswered instead of rejecting it.
export async function handsReply<T>(message: object, timeout = 12_000): Promise<T | undefined> {
  let timer: number | undefined;
  try {
    return await Promise.race([
      chrome.runtime.sendMessage(message) as Promise<T>,
      new Promise<undefined>(resolve => { timer = window.setTimeout(resolve, timeout); }),
    ]);
  } catch {
    return undefined;
  } finally {
    window.clearTimeout(timer);
  }
}

// The popup and Connect tab can be newer than an unpacked extension's running worker.
export const CONNECT_FROM_MAC = 'Click Connect next to Foveo for Chrome in Foveo for Mac → Hands.';
export const RELOAD_HANDS = 'Reload Foveo in your browser’s extensions, then try again. ' + CONNECT_FROM_MAC;
export const HANDS_OFF = 'Hands is off in Foveo. Open Studio → Hands and turn it on.';
export const LOCAL_ONLY = 'Connect links work only on this computer. ' + CONNECT_FROM_MAC;

export function recoveryHint(error?: string): string | undefined {
  return error === 'The hub did not turn Hands on.' || error === 'Foveo did not turn Hands on.' ? RELOAD_HANDS : error;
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

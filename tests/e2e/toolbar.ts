import { writeFileSync } from 'node:fs';
import { test, expect, type CDPSession } from '@playwright/test';

async function attach(cdp: CDPSession, targetId: string) {
  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId });
  let id = 0;
  async function send(method: string, params = {}) {
    const requestId = ++id;
    const message = JSON.stringify({ id: requestId, method, params });
    const reply = new Promise<any>((resolve, reject) => {
      function receive(event: { sessionId: string; message: string }) {
        if (event.sessionId !== sessionId) return;
        const response = JSON.parse(event.message);
        if (response.id !== requestId) return;
        cdp.off('Target.receivedMessageFromTarget', receive);
        if (response.error) reject(new Error(response.error.message));
        else resolve(response.result);
      }
      cdp.on('Target.receivedMessageFromTarget', receive);
    });
    await cdp.send('Target.sendMessageToTarget', { sessionId, message });
    return reply;
  }
  return { send, detach: () => cdp.send('Target.detachFromTarget', { sessionId }) };
}

// Pause the real worker as in DevTools. The popup must handle unanswered
// messages without treating an unresponsive worker as a lost pairing.
export async function pauseWorker(cdp: CDPSession, extensionId: string) {
  const { targetInfos } = await cdp.send('Target.getTargets');
  const target = targetInfos.find(t => t.type === 'service_worker' && t.url.startsWith(`chrome-extension://${extensionId}/`))!;
  const { send, detach } = await attach(cdp, target.targetId);
  await send('Debugger.enable');
  await send('Debugger.pause');
  return detach;
}

// Chrome hosts the toolbar popup outside the tab list. Inspect that actual view
// so a tall test tab cannot hide a scrollbar or a clipped final button.
export async function inspectPopup(cdp: CDPSession, extensionId: string) {
  const { targetInfos } = await cdp.send('Target.getTargets');
  const target = targetInfos.find(t => t.url === `chrome-extension://${extensionId}/popup.html`)!;
  const { send } = await attach(cdp, target.targetId);
  async function evaluate(expression: string) {
    const response = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (response.exceptionDetails) throw new Error('Popup interaction failed');
    return response.result.value;
  }
  return {
    evaluate,
    // Inspect the toolbar's own accessibility tree, including Chrome's computed names.
    async accessible(role: string, name: string, focused = false) {
      const { nodes } = await send('Accessibility.getFullAXTree');
      return nodes.some((node: { role?: { value: string }; name?: { value: string };
        properties?: { name: string; value: { value: boolean } }[] }) =>
        node.role?.value === role && node.name?.value === name &&
        (!focused || node.properties?.some(p => p.name === 'focused' && p.value.value)));
    },
    async press(key: 'Tab' | 'Enter' | 'Escape', closesPopup = false) {
      const windowsVirtualKeyCode = { Tab: 9, Enter: 13, Escape: 27 }[key];
      const event = { key, code: key, windowsVirtualKeyCode };
      await send('Input.dispatchKeyEvent', { ...event, type: 'keyDown', text: key === 'Enter' ? '\r' : '' });
      // Enter can open a Chrome tab and destroy the popup before keyup.
      if (!closesPopup) await send('Input.dispatchKeyEvent', { ...event, type: 'keyUp' });
    },
    async fits(name: string) {
      await expect.poll(() => evaluate(`(() => {
        const root = document.documentElement;
        const fits = [...document.querySelectorAll('button, summary, input, code, a, h1')].every(el => {
          const r = el.getBoundingClientRect();
          return !el.checkVisibility() || !r.width || (r.left >= 0 && r.right <= innerWidth && r.top >= 0 && r.bottom <= innerHeight);
        });
        return fits && innerWidth >= 340 && innerWidth <= 360 && innerHeight < 460 &&
          root.scrollWidth === root.clientWidth && root.scrollHeight === root.clientHeight;
      })()`)).toBe(true);
      await evaluate('Promise.all(document.getAnimations().map(a => a.finished)).then(() => true)');
      const [width, height] = await evaluate('[innerWidth, innerHeight]');
      const { data } = await send('Page.captureScreenshot', {
        format: 'png', clip: { x: 0, y: 0, width, height, scale: 1 },
      });
      writeFileSync(test.info().outputPath(name + '.png'), Buffer.from(data, 'base64'));
    },
  };
}

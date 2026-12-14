import { siteUrl } from './links';

// One toast for the whole page, and a clipboard write that reports whether it worked.
let hideTimer = 0;

export function toast(message: string): void {
  let el = document.querySelector<HTMLElement>('.toast');
  if (!el) {
    el = document.createElement('div');
    el.className = 'toast';
    el.setAttribute('role', 'status');
    el.innerHTML = '<span class="tk"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 12.5l4 4 8-9"/></svg></span><span class="tt"></span>';
    document.body.appendChild(el);
  }
  el.querySelector('.tt')!.textContent = message;
  // Reflow so a repeated message animates in again.
  el.classList.remove('on');
  void el.offsetWidth;
  el.classList.add('on');
  window.clearTimeout(hideTimer);
  hideTimer = window.setTimeout(() => el!.classList.remove('on'), 2400);
}

export async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const area = document.createElement('textarea');
    area.value = text;
    area.setAttribute('readonly', '');
    area.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0';
    document.body.appendChild(area);
    area.select();
    let ok = false;
    try { ok = document.execCommand('copy'); } catch {}
    area.remove();
    return ok;
  }
}

export function copyDesktopLink(): void {
  void copyText(siteUrl).then(ok => toast(ok ? 'Link copied. Open it on your Mac or PC.' : 'Couldn’t copy · ' + siteUrl));
}

import { getEditorInstallLinks } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { I } from './icons';
import { extensionZip, macDownload, macMeta, macShortcut, npmPackage, repo, setupCommand } from './links';
import { copyDesktopLink, copyText } from './toast';

type Os = 'macos' | 'linux' | 'mobile';
const osChoices: { os: Os; label: string; icon: 'monitor' | 'linux' | 'phone' }[] = [
  { os: 'macos', label: 'macOS', icon: 'monitor' },
  { os: 'linux', label: 'Linux / Windows', icon: 'linux' },
  { os: 'mobile', label: 'Mobile', icon: 'phone' },
];
// The Mac app ships its own MCP relay; everywhere else the CLI does.
const macLinks = getEditorInstallLinks(true);
const cliLinks = getEditorInstallLinks(false);

function useOs(): [Os, (os: Os) => void] {
  const root = document.documentElement;
  const [os, setOsState] = useState<Os>(() => (root.dataset.os as Os) || 'linux');
  const setOs = (next: Os) => { root.dataset.os = next; setOsState(next); };
  return [os, setOs];
}

// Foveo has no content script on this site, so the only honest signal is the extension's own
// Pin Mode toolbar appearing here: present once someone opens it, paired when its hub is up.
type Presence = 'absent' | 'present' | 'offline' | 'paired';
function useExtensionPresence(): Presence {
  const [presence, setPresence] = useState<Presence>('absent');
  useEffect(() => {
    let inner: MutationObserver | undefined;
    let watched: ShadowRoot | null = null;
    const read = () => {
      const shadow = document.getElementById('foveo-root')?.shadowRoot ?? null;
      if (!shadow) {
        inner?.disconnect();
        watched = null;
        setPresence(previous => previous === 'absent' ? 'absent' : 'present');
        return;
      }
      const dock = shadow.querySelector<HTMLElement>('.fvo-dock');
      const state = dock?.dataset.bridge;
      setPresence(state === 'connected' ? 'paired' : state === 'offline' ? 'offline' : 'present');
      if (shadow !== watched) {
        inner?.disconnect();
        watched = shadow;
        inner = new MutationObserver(read);
        inner.observe(shadow, { subtree: true, childList: true, attributes: true, attributeFilter: ['data-bridge'] });
      }
    };
    const outer = new MutationObserver(read);
    outer.observe(document.documentElement, { childList: true, subtree: true });
    read();
    return () => { outer.disconnect(); inner?.disconnect(); };
  }, []);
  return presence;
}

function Fold({ summary, children }: { summary: ReactNode; children: ReactNode }) {
  return <details className="fold">
    <summary>{summary}<I name="chev" className="chev"/></summary>
    <div className="fb">{children}</div>
  </details>;
}

function Step({ n, done, title, children }: { n: number; done?: boolean; title: string; children: ReactNode }) {
  return <div className={'step' + (done ? ' ok' : '')}>
    <span className="sn">{done ? <I name="check"/> : n}</span>
    <h3>{title}</h3>
    {children}
  </div>;
}

function EditorLinks({ links, className }: { links: typeof macLinks; className: string }) {
  return <p className={'meta editor-links ' + className}>
    Or add Foveo to <a href={links.cursorInstall}>Cursor<I name="ur"/></a> · <a href={links.vscodeInstall}>VS Code<I name="ur"/></a>
  </p>;
}

function CopyCommand() {
  const [label, setLabel] = useState('Copy');
  const timer = useRef<number>();
  const pre = useRef<HTMLPreElement>(null);
  useEffect(() => () => window.clearTimeout(timer.current), []);
  async function copy() {
    const ok = await copyText(setupCommand);
    if (!ok) window.getSelection()?.selectAllChildren(pre.current!);
    setLabel(ok ? 'Copied' : 'Copy manually');
    window.clearTimeout(timer.current);
    timer.current = window.setTimeout(() => setLabel('Copy'), 2200);
  }
  return <div className="cmd">
    <span className="pr" aria-hidden="true">$</span>
    <pre ref={pre}>{setupCommand}</pre>
    <button type="button" onClick={copy} aria-label="Copy setup command" className={label === 'Copied' ? 'ok' : ''}>
      <I name={label === 'Copied' ? 'check' : 'copy'}/><span role="status">{label}</span>
    </button>
  </div>;
}

export function Install() {
  const [os, setOs] = useOs();
  const presence = useExtensionPresence();
  const status = {
    absent: { text: 'Try Pin Mode on this page', cls: '' },
    present: { text: 'Extension detected · Copy is ready', cls: 'half' },
    offline: { text: 'Hub offline · Copy still works', cls: 'half' },
    paired: { text: 'Extension detected · paired', cls: 'ok' },
  }[presence];

  const osSwitch = <div className="seg os-switch" role="group" aria-label="Show steps for">
    {osChoices.map(choice => <button type="button" key={choice.os} aria-pressed={os === choice.os} onClick={() => setOs(choice.os)}>
      <I name={choice.icon}/>{choice.label}
    </button>)}
  </div>;

  return <section className="sec" id="install" aria-label="Install Foveo">
    <div className="wrap">
      <div className="sec-h">
        <div>
          <div className="eyebrow"><i/>Install</div>
          <h2>Copy your first <em>screenshot.</em></h2>
          <p className="os-mac">Use Chrome for web pages or the Mac app for your whole screen. Both work without an agent.</p>
          <p className="os-linux">Start with Chrome. No account, Node.js or agent needed for Copy.</p>
          <p className="os-mobile">Try the demo here, then open Foveo on a desktop to capture a page.</p>
        </div>
        {osSwitch}
      </div>

      {os !== 'mobile' && <div className="chrome-setup">
        <div className="steps">
          <Step n={1} done={presence !== 'absent'} title="Add Foveo to Chrome">
            <p>Unzip and keep the folder. In <code>chrome://extensions</code>, turn on <b>Developer mode</b>. Choose <b>Load unpacked</b> and select the folder with <code>manifest.json</code>.</p>
            <div className="act">
              <a className="btn btn-primary" href={extensionZip} download="foveo-extension.zip">
                <I name="down"/>Get the Chrome extension
              </a>
              <span className="meta">ZIP · No account required</span>
            </div>
          </Step>
          <Step n={2} title="Pin a note">
            <p>On a regular web page, open Foveo and choose <b>Start Pin Mode</b>. Click an element, type a note and press Enter.</p>
            <p>Want a shortcut? Set one in <code>chrome://extensions/shortcuts</code>.</p>
            <div className="act">
              <div className={'status ' + status.cls} role="status"><span className="d"/><span className="st">{status.text}</span></div>
            </div>
          </Step>
          <Step n={3} title="Copy and paste">
            <p>Cover private details with <b>Redact</b>, then choose <b>Copy</b>. Paste into your chat or document.</p>
            <p>Look for <b>Copied prompt + screenshot</b>. Text only? On an HTTPS page, pin again and copy before scrolling.</p>
          </Step>
        </div>
      </div>}

      <div className="track os-linux cli-setup">
        <Fold summary={<><I name="send"/>Optional · Send directly to a coding agent</>}>
          <div className="pair-steps">
            <div>
              <p>With Node.js 20 or later, run this in a terminal to set up detected agents using <a href={npmPackage}>foveo</a> from npm.</p>
              <CopyCommand/>
            </div>
            <div>
              <p>Open the private link in this Chrome profile within 5 minutes. Restart your agent to start the hub. No agent detected? Add the printed MCP entry to your client first.</p>
              <EditorLinks links={cliLinks} className="cli-links"/>
            </div>
          </div>
        </Fold>
      </div>

      <div className="track os-mac mac-setup">
        <div className="steps">
          <Step n={1} title="Capture your Mac screen">
            <p>Drag Foveo to Applications and open it. Allow Screen Recording when prompted.</p>
            <div className="act">
              <a className="btn btn-primary" href={macDownload}><I name="down"/>Download for Mac</a>
              <span className="meta">{macMeta} · macOS 14+</span>
            </div>
          </Step>
          <Step n={2} title="Capture and pin">
            <p>Select a region, click a spot and type a note. Press Return to save it.</p>
            <div className="act">
              <div className="keys" aria-label="Control Shift A">{macShortcut.map(k => <kbd className="k" key={k}>{k}</kbd>)}</div>
              <span className="meta">Capture &amp; Pin · change it in Settings</span>
            </div>
          </Step>
          <Step n={3} title="Optional · Connect an agent">
            <p>Built-in local MCP hub - no Node or CLI required. In <b>Settings → Connections</b>, enable your agent and restart it. For Chrome, choose <b>Pair Browser</b>.</p>
            <EditorLinks links={macLinks} className="mac-links"/>
          </Step>
        </div>
      </div>

      <div className="track os-mobile">
        <div className="steps">
          <Step n={1} title="Try it right here">
            <p>Tap a problem on the sample checkout and copy a text prompt.</p>
            <div className="act"><a className="btn btn-primary" href="#demo"><I name="play"/>Play the demo</a></div>
          </Step>
          <Step n={2} title="Send it to your desktop">
            <p>Open the link in Chrome on your Mac, Linux or Windows computer.</p>
            <div className="act"><button type="button" className="btn btn-ghost" onClick={copyDesktopLink}><I name="link"/>Copy desktop link</button></div>
          </Step>
          <Step n={3} title="Choose your desktop">
            <p>Use Chrome on any desktop, or the Mac app for desktop capture.</p>
            <div className="act row">
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setOs('macos')}>Mac steps</button>
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setOs('linux')}>Linux / Windows steps</button>
            </div>
          </Step>
        </div>
      </div>

      <div className="steps-foot">
        <span>Foveo v0.2.0: Unified Connect, Promptless Hands (Confirm risky &amp; Strict modes in Studio), quiet background tabs/AX, and the frosted coral Live HUD. Signed Mac DMG currently ships 0.1.2 until v0.2.0 cuts.</span>
        <a href={repo + '#foveo-hands'} target="_blank" rel="noopener">Hands &amp; compatibility<I name="ur"/></a>
      </div>
    </div>
  </section>;
}

import { getEditorInstallLinks } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { I } from './icons';
import { chromeShortcut, extensionZip, macDownload, macMeta, macShortcut, npmPackage, repo, setupCommand } from './links';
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
type Presence = 'absent' | 'present' | 'paired';
function useExtensionPresence(): Presence {
  const [presence, setPresence] = useState<Presence>('absent');
  useEffect(() => {
    let inner: MutationObserver | undefined;
    let watched: ShadowRoot | null = null;
    const read = () => {
      const shadow = document.getElementById('foveo-root')?.shadowRoot ?? null;
      if (!shadow) return;
      const dock = shadow.querySelector<HTMLElement>('.fvo-dock');
      setPresence(p => dock?.dataset.bridge === 'connected' ? 'paired' : p === 'paired' ? p : 'present');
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

function Fold({ summary, children, className = '' }: { summary: ReactNode; children: ReactNode; className?: string }) {
  return <details className={'fold ' + className}>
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
  const [downloaded, setDownloaded] = useState({ mac: false, zip: false, cmd: false, link: false });
  const mark = (key: keyof typeof downloaded) => setDownloaded(d => ({ ...d, [key]: true }));
  const status = {
    absent: { text: `Press ${chromeShortcut.other} on this page to check`, cls: '' },
    present: { text: 'Extension detected · not paired yet', cls: 'half' },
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
          <h2>Running in <em>60 seconds.</em></h2>
          <p className="os-mac">One app with a built-in MCP hub. Your agent sees your pins the moment you send them.</p>
          <p className="os-linux">The Chrome extension plus one command. The CLI finds your agents and pairs them.</p>
          <p className="os-mobile">Foveo pins things on desktop screens. Play with the demo here, then send yourself the link.</p>
        </div>
        {osSwitch}
      </div>

      <div className="track os-mac mac-setup">
        <div className="steps">
          <Step n={1} done={downloaded.mac} title="Download Foveo for Mac">
            <p>Drag it to Applications and open it. Foveo lives in your menu bar.</p>
            <div className="act">
              <a className="btn btn-primary" href={macDownload} onClick={() => mark('mac')}><I name="down"/>Download for Mac</a>
              <span className="meta">{macMeta} · macOS 14+</span>
            </div>
          </Step>
          <Step n={2} title="Switch on your agent">
            <p>Built-in local MCP hub - no Node or CLI required. In <b>Settings → Connections</b>, switch on your agents and Foveo writes their MCP config.</p>
            <div className="act">
              <div className="toggles" aria-hidden="true">
                {[['CC', 'Claude Code', true], ['Cu', 'Cursor', true], ['VS', 'VS Code', false]].map(([ab, name, on]) =>
                  <div className="tg" key={name as string} data-on={on}><span className="ai">{ab}</span>{name}<span className="sw"/></div>)}
              </div>
              <EditorLinks links={macLinks} className="mac-links"/>
            </div>
          </Step>
          <Step n={3} title="Press it, point at it">
            <p>Capture any window or region, pin what's wrong, hit Send.</p>
            <div className="act">
              <div className="keys" aria-label="Control Shift A">{macShortcut.map(k => <kbd className="k" key={k}>{k}</kbd>)}</div>
              <span className="meta">Capture &amp; Pin · change it in Settings</span>
            </div>
          </Step>
        </div>
        <Fold summary={<><I name="ext"/>Want pins on web pages too? Add the Chrome extension <span className="pend">Chrome Web Store review pending</span></>}>
          <ol>
            <li>Download the extension and unzip it. Keep the folder where it is.</li>
            <li>Open <code>chrome://extensions</code> and turn on <b>Developer mode</b>.</li>
            <li>Choose <b>Load unpacked</b>, pick the folder, then press <code>{chromeShortcut.mac}</code> on any page.</li>
          </ol>
          <a className="btn btn-ghost btn-sm" href={extensionZip} download="foveo-extension.zip"><I name="down"/>foveo-extension.zip</a>
        </Fold>
      </div>

      <div className="track os-linux cli-setup">
        <div className="steps">
          <Step n={1} done={downloaded.zip || presence !== 'absent'} title="Add the Chrome extension">
            <p>Pin elements or drag across any page. <b>Copy</b> works on its own, no pairing.</p>
            <div className="act">
              <a className="btn btn-primary" href={extensionZip} download="foveo-extension.zip" onClick={() => mark('zip')}>
                <I name="down"/>Get the Chrome extension
              </a>
              <Fold className="inline" summary={<span className="pend">Chrome Web Store review pending</span>}>
                <ol>
                  <li>Unzip it and keep the folder in place.</li>
                  <li>Open <code>chrome://extensions</code>, turn on <b>Developer mode</b>.</li>
                  <li><b>Load unpacked</b> and pick the folder.</li>
                </ol>
              </Fold>
            </div>
          </Step>
          <Step n={2} done={downloaded.cmd} title="Run one command">
            <p>Needs Node.js 20 or later. It finds Claude Code, Cursor, VS Code, Codex and more, and sets them up. <a className="pkg" href={npmPackage}>foveo</a> on npm.</p>
            <div className="act" onClick={e => { if ((e.target as Element).closest('.cmd button')) mark('cmd'); }}>
              <CopyCommand/>
              <span className="meta">Local only · nothing leaves your machine</span>
              <EditorLinks links={cliLinks} className="cli-links"/>
            </div>
          </Step>
          <Step n={3} done={presence === 'paired'} title="Pair and point">
            <p>Open the printed link in this Chrome profile within 5 minutes, then press <code>{chromeShortcut.other}</code> on any page.</p>
            <div className="act">
              <div className={'status ' + status.cls} role="status"><span className="d"/><span className="st">{status.text}</span></div>
            </div>
          </Step>
        </div>
      </div>

      <div className="track os-mobile">
        <div className="steps">
          <Step n={1} title="Try it right here">
            <p>The demo above is the real thing. Tap anything on the checkout page.</p>
            <div className="act"><a className="btn btn-primary" href="#demo"><I name="play"/>Play the demo</a></div>
          </Step>
          <Step n={2} done={downloaded.link} title="Send it to your desktop">
            <p>Foveo pins things on your Mac, Linux or Windows screen.</p>
            <div className="act"><button type="button" className="btn btn-ghost" onClick={() => { copyDesktopLink(); mark('link'); }}><I name="link"/>Copy desktop link</button></div>
          </Step>
          <Step n={3} title="Install there in a minute">
            <p>The Mac app, or the Chrome extension plus one command on Linux and Windows.</p>
            <div className="act row">
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setOs('macos')}>Mac steps</button>
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setOs('linux')}>Linux / Windows steps</button>
            </div>
          </Step>
        </div>
      </div>

      <div className="steps-foot">
        <span>Stuck? Setup and pairing help lives in the README.</span>
        <a href={repo + '#local-setup'} target="_blank" rel="noopener">Setup help<I name="ur"/></a>
      </div>
    </div>
  </section>;
}

import { getEditorInstallLinks, isMacOS } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState } from 'react';
import { ArrowDownToLine, ArrowUpRight, Check, ChevronDown, Chrome, Copy, Github, Terminal, Monitor } from 'lucide-react';
import extensionZip from '../../../packages/extension/foveo-extension.zip?url';
import { Demo } from './Demo';

const repo = 'https://github.com/LeonMiltiadou/foveo';
const macDownload = 'https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.1/Foveo-0.1.1.dmg';
const npmPackage = 'https://www.npmjs.com/package/foveo';
const command = 'npx foveo init';

function Setup() {
  const mac = isMacOS();
  const { cursorInstall, vscodeInstall } = getEditorInstallLinks(mac);
  const [result, setResult] = useState('Copy');
  const resetTimer = useRef<number>();
  useEffect(() => () => window.clearTimeout(resetTimer.current), []);

  async function copy() {
    try {
      await navigator.clipboard.writeText(command);
      setResult('Copied');
    } catch {
      window.getSelection()?.selectAllChildren(document.getElementById('command')!);
      setResult('Copy manually');
    }
    window.clearTimeout(resetTimer.current);
    resetTimer.current = window.setTimeout(() => setResult('Copy'), 2500);
  }

  const chromeCard = (
    <article className="chrome-setup">
      <h3><Chrome/> Foveo for Chrome <kbd>{mac ? 'Option+Shift+P' : 'Alt+Shift+P'}</kbd></h3>
      <p>Pin an element or drag across a page. Copy Prompt works without pairing and includes page details.</p>
      <a className={mac ? 'button' : 'button primary'} href={extensionZip} download="foveo-extension.zip">
        Get the Chrome extension <ArrowDownToLine size={16}/>
      </a>
      <p className="trust-note">Chrome Web Store review in progress - keep the unzipped folder in place after loading.</p>
      <ol>
        <li>Unzip the file. Open <code>chrome://extensions</code> and turn on <b>Developer mode</b>.</li>
        <li>Choose <b>Load unpacked</b> and select the folder. On any site, open Foveo and click <b>Start Pin Mode</b>.</li>
      </ol>
    </article>
  );

  const cliBody = <>
    <p>Connect Chrome to a local MCP inbox to send screenshots and see when your agent reads or resolves a note.</p>
    <p>Requires Node.js 20 or later. Configure detected agents and pair with <a href={npmPackage}>foveo</a> on npm:</p>
    <div className="commands">
      <pre id="command">{command}</pre>
      <button onClick={copy} aria-label="Copy setup command">
        {result === 'Copied' ? <Check size={15}/> : <Copy size={15}/>}
        <span role="status">{result}</span>
      </button>
    </div>
    <p>Open the printed link in this Chrome profile within 5 minutes. Reload your agent, click <b>Send to Agent</b> and paste the copied prompt into chat.</p>
  </>;

  return <section id="install" aria-label="Install Foveo">
    <h2>Get Foveo</h2>
    <p className="install-subtitle">Mac app = desktop capture + built-in MCP hub. Chrome extension = webpage pinning, works standalone via Copy or paired with Mac / CLI.</p>
    {mac ? (
      <>
        <div className="platforms">
          <article className="mac-setup">
            <h3><Monitor/> Foveo for Mac <kbd>⇧⌘A</kbd></h3>
            <p>Capture any window or region. Mark up a single shot or send a stack with numbered notes.</p>
            <a className="button primary" href={macDownload}>
              Download for Mac <ArrowDownToLine size={16}/>
            </a>
            <p>Built-in local MCP hub - no Node or CLI required. macOS 14+ · Universal · Signed &amp; Notarized · 5 MB. Drag to Applications, open Foveo, and toggle your AI apps inside <b>Settings &rarr; Connections</b>.</p>
            <div className="editors">
              <a href={cursorInstall}>Add to Cursor <ArrowUpRight size={14}/></a>
              <a href={vscodeInstall}>Add to VS Code <ArrowUpRight size={14}/></a>
              <a href={repo + '#mac'}>Build from source <ArrowUpRight size={14}/></a>
            </div>
          </article>
          {chromeCard}
        </div>
        <details>
          <summary><Terminal size={16}/> Using Linux, Windows, or Chrome only? <ChevronDown size={15}/></summary>
          {cliBody}
          <a className="source" href={repo + '#local-setup'}>Setup and pairing help <ArrowUpRight size={14}/></a>
        </details>
      </>
    ) : (
      <>
        <div className="platforms">
          {chromeCard}
          <article className="cli-setup">
            <h3><Terminal/> Pair an agent (CLI &amp; MCP)</h3>
            {cliBody}
            <div className="editors">
              <a href={cursorInstall}>Add to Cursor <ArrowUpRight size={14}/></a>
              <a href={vscodeInstall}>Add to VS Code <ArrowUpRight size={14}/></a>
              <a href={repo + '#local-setup'}>Setup help <ArrowUpRight size={14}/></a>
            </div>
          </article>
        </div>
        <details className="mac-setup">
          <summary><Monitor size={16}/> Using macOS? <ChevronDown size={15}/></summary>
          <p>Foveo for Mac captures any desktop window or region and includes a built-in local MCP hub - no Node or CLI required.</p>
          <p>macOS 14+ · Universal · Signed &amp; Notarized · 5 MB. Drag to Applications, open Foveo, and toggle your AI apps inside <b>Settings &rarr; Connections</b>.</p>
          <a className="button" href={macDownload} style={{ marginTop: 14 }}>
            Download for Mac <ArrowDownToLine size={16}/>
          </a>
        </details>
      </>
    )}
  </section>;
}

export default function App() {
  return <>
    <header>
      <strong><img src="/favicon.svg" width="32" height="32" alt=""/>Foveo</strong>
      <nav>
        <a href={repo + '#install'}>Docs</a>
        <a href={repo}><Github size={16}/> GitHub <ArrowUpRight size={14}/></a>
      </nav>
    </header>
    <main>
      <Demo/>
      <Setup/>
    </main>
    <footer>
      <span>Foveo</span>
      <a href="/privacy">Privacy</a>
      <a href={repo + '/blob/main/LICENSE'}>MIT license</a>
      <a href={repo + '#what-gets-shared'}>What gets shared <ArrowUpRight size={14}/></a>
    </footer>
  </>;
}

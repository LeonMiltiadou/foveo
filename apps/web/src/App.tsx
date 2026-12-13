import { cursorInstall, vscodeInstall } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState } from 'react';
import { ArrowDownToLine, ArrowUpRight, Check, ChevronDown, Chrome, Copy, Github, Terminal, Monitor, Inbox, Scan } from 'lucide-react';
import extensionZip from '../../../packages/extension/foveo-extension.zip?url';
import { Demo } from './Demo';

const repo = 'https://github.com/LeonMiltiadou/foveo';
const commands = [
  'npm ci',
  'npm run build:mcp',
  'node packages/mcp/dist/cli.js init --local --no-open',
].join('\n');

function Setup() {
  const [result, setResult] = useState('Copy');
  const resetTimer = useRef<number>();
  useEffect(() => () => window.clearTimeout(resetTimer.current), []);

  async function copy() {
    try {
      await navigator.clipboard.writeText(commands);
      setResult('Copied');
    } catch {
      window.getSelection()?.selectAllChildren(document.getElementById('command')!);
      setResult('Copy manually');
    }
    window.clearTimeout(resetTimer.current);
    resetTimer.current = window.setTimeout(() => setResult('Copy'), 2500);
  }

  return <section id="install" aria-label="Install Foveo">
    <a className="download" href={extensionZip} download="foveo-extension.zip">
      <Chrome size={21}/> Get the Chrome extension <ArrowDownToLine size={18}/>
    </a>
    <ol>
      <li>Unzip the download. Open <code>chrome://extensions</code>, turn on <b>Developer mode</b> and choose <b>Load unpacked</b>. Select the unzipped folder.</li>
      <li>On a web page, open Foveo and click <b>Start Pin Mode</b>. Click an element, type a note and press Enter. <b>Copy Prompt</b> works without pairing.</li>
    </ol>
    <div className="mac-setup">
      <b>Foveo for Mac</b> · <a href={repo + '#mac'}>Build from source</a>
      <p>Once installed in Applications, connect your editor without opening Terminal.</p>
      <div>
        <a href={cursorInstall}>Add to Cursor <ArrowUpRight size={15}/></a>
        <a href={vscodeInstall}>Add to VS Code <ArrowUpRight size={15}/></a>
      </div>
    </div>
    <details>
      <summary><Terminal size={16}/> Pair an agent from source <ChevronDown size={15}/></summary>
      <p>Install Node.js 22 with npm. Download the <a href={repo + '/archive/refs/heads/main.zip'}>Foveo source ZIP</a> and unzip it. Keep this folder for your agent.</p>
      <p>In the source folder containing the root <code>package.json</code>, run these commands to configure detected agents.</p>
      <div className="commands">
        <pre id="command">{commands}</pre>
        <button onClick={copy} aria-label="Copy setup commands">
          {result === 'Copied' ? <Check size={15}/> : <Copy size={15}/>}
          <span role="status">{result}</span>
        </button>
      </div>
      <p>Open the terminal link in this Chrome profile within 60 seconds. Reload your agent, click <b>Send to Agent</b> and paste the copied prompt into chat.</p>
      <a className="source" href={repo + '#local-setup'}>Setup and pairing help <ArrowUpRight size={14}/></a>
    </details>
  </section>;
}

export default function App() {
  return <>
    <header>
      <strong><img src="/favicon.svg" width="36" height="36" alt=""/>Foveo</strong>
      <nav>
        <a href={repo + '#install'}>Docs</a>
        <a href={repo}><Github size={17}/> GitHub <ArrowUpRight size={14}/></a>
      </nav>
    </header>
    <main>
      <section className="intro">
        <div className="label"><Scan size={17}/> Visual context for humans and AI agents</div>
        <h1>Show exactly<br/><em>what to fix.</em></h1>
        <p>Capture your Mac screen or pin a bug in Chrome. Give your agent the screenshot, your notes and the code behind the page.</p>
      </section>
      <Demo/>
      <Setup/>
    </main>
    <section className="tools" aria-label="How Foveo works">
      <article>
        <h2><Monitor/> Foveo for Mac</h2>
        <p>Freeze the screen, stack shots and redact with solid blocks. Add numbered notes and send the stack to AI.</p>
        <a href={repo + '#mac'}>Mac source <ArrowUpRight size={14}/></a>
      </article>
      <article>
        <h2><Chrome/> Foveo for Chrome</h2>
        <p>Pin elements or box a region across scrolls. Include DOM, React, CSS, console errors and failed 4xx/5xx requests.</p>
        <a href="#install">Install for Chrome <ArrowUpRight size={14}/></a>
      </article>
      <article>
        <h2><Inbox/> One local MCP inbox</h2>
        <p>Ask your agent to pair a device. See when it reads your feedback and marks it resolved.</p>
        <a href={repo + '#local-setup'}>Connect your agent <ArrowUpRight size={14}/></a>
      </article>
    </section>
    <footer>Free and open source <span>·</span> <a href={repo + '/blob/main/LICENSE'}>MIT license</a></footer>
  </>;
}

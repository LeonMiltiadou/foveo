import { cursorInstall, vscodeInstall } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState } from 'react';
import { ArrowDownToLine, ArrowUpRight, Check, ChevronDown, Chrome, Copy, Github, Terminal, Monitor } from 'lucide-react';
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
    <h2>Get Foveo</h2>
    <div className="platforms">
      <article className="mac-setup">
        <h3><Monitor/> Foveo for Mac <kbd>⇧⌘A</kbd></h3>
        <p>Capture any window or region. Mark up a single shot or send a stack with numbered notes.</p>
        <a className="button" href={repo + '#mac'}>Build from source <ArrowUpRight size={16}/></a>
        <p>Requires macOS 14 or later and Xcode. Once Foveo is in Applications, connect your editor.</p>
        <div className="editors">
          <a href={cursorInstall}>Add to Cursor <ArrowUpRight size={14}/></a>
          <a href={vscodeInstall}>Add to VS Code <ArrowUpRight size={14}/></a>
        </div>
      </article>
      <article>
        <h3><Chrome/> Foveo for Chrome <kbd>Alt+Shift+P</kbd></h3>
        <p>Pin an element or drag across a page. Copy Prompt works without pairing and includes page details.</p>
        <a className="button" href={extensionZip} download="foveo-extension.zip">
          Get the Chrome extension <ArrowDownToLine size={16}/>
        </a>
        <ol>
          <li>Unzip the file. Open <code>chrome://extensions</code> and turn on <b>Developer mode</b>.</li>
          <li>Choose <b>Load unpacked</b> and select the folder. On any site, open Foveo and click <b>Start Pin Mode</b>.</li>
        </ol>
      </article>
    </div>
    <details>
      <summary><Terminal size={16}/> Pair an agent from source <ChevronDown size={15}/></summary>
      <p>Connect Chrome to a local MCP inbox to send screenshots and see when your agent reads or resolves a note.</p>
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
      <a href={repo + '/blob/main/LICENSE'}>MIT license</a>
      <a href={repo + '#what-gets-shared'}>What gets shared <ArrowUpRight size={14}/></a>
    </footer>
  </>;
}

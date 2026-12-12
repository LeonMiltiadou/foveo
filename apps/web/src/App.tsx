import { useEffect, useRef, useState } from 'react';
import { ArrowDownToLine, ArrowUpRight, Check, ChevronDown, Chrome, Copy, Github, Terminal, Monitor, Inbox, Scan } from 'lucide-react';
import extensionZip from '../../../packages/extension/foveo-extension.zip?url';
import { Demo } from './Demo';

const repo = 'https://github.com/LeonMiltiadou/foveo';
const command = 'npx -y foveo init';

function Setup() {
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

  return <section id="install" aria-label="Install Foveo">
    <a className="download" href={extensionZip} download="foveo-extension.zip">
      <Chrome size={21}/> Get the Chrome extension <ArrowDownToLine size={18}/>
    </a>
    <div className="release">CLI preview · available after npm release</div>
    <button className="command" onClick={copy} aria-label="Copy setup command">
      <Terminal size={17}/><code id="command">{command}</code>
      {result === 'Copied' ? <Check size={17}/> : <Copy size={17}/>}
      <span role="status" className={result === 'Copy' ? 'idle' : ''}>{result}</span>
    </button>
    <details>
      <summary>Install steps <ChevronDown size={14}/></summary>
      <ol>
        <li>Unzip. In <code>chrome://extensions</code>, turn on Developer mode and load the unpacked folder.</li>
        <li>Copy works immediately. For pairing before the npm release, follow the source setup with Node.js 20+.</li>
      </ol>
    </details>
    <a className="source" href={repo + '#local-setup'}>Build from source <ArrowUpRight size={14}/></a>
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
        <p>Freeze the screen, stack shots, mark up and redact with solid blocks. Record video too.</p>
        <a href={repo + '/tree/main/apps/mac'}>Mac source <ArrowUpRight size={14}/></a>
        <p className="future">Coming next · Numbered pins and Send to AI</p>
      </article>
      <article>
        <h2><Chrome/> Foveo for Chrome</h2>
        <p>Pin elements or box a region across scrolls. Include DOM, React, CSS, console errors and failed 4xx/5xx requests.</p>
        <a href="#install">Install for Chrome <ArrowUpRight size={14}/></a>
      </article>
      <article>
        <h2><Inbox/> One local MCP inbox</h2>
        <p>Open the same batch in Claude Code, Codex, Gemini, Cursor, Windsurf, Claude Desktop or Pi.</p>
        <a href={repo + '/tree/main/packages/mcp'}>Connect your agent <ArrowUpRight size={14}/></a>
      </article>
    </section>
    <footer>Free and open source <span>·</span> <a href={repo + '/blob/main/LICENSE'}>MIT license</a></footer>
  </>;
}

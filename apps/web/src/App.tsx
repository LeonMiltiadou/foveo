import { useEffect, useState } from 'react';
import { Demo } from './Demo';
import { I, Mark, Sprite } from './icons';
import { Install } from './Install';
import { macDownload, repo } from './links';
import { MacShowcase } from './MacShowcase';
import { copyDesktopLink } from './toast';

function Nav() {
  const [scrolled, setScrolled] = useState(false);
  useEffect(() => {
    const onScroll = () => setScrolled(scrollY > 40);
    onScroll();
    addEventListener('scroll', onScroll, { passive: true });
    return () => removeEventListener('scroll', onScroll);
  }, []);
  return <header className={'nav' + (scrolled ? ' scrolled' : '')}>
    <div className="wrap">
      <a className="brand" href="#top" aria-label="Foveo home"><Mark/>Foveo</a>
      <nav className="nav-links" aria-label="Primary">
        <a href="#demo">Demo</a>
        <a href="#mac">Mac app</a>
        <a href="#install">Install</a>
        <a href={repo} target="_blank" rel="noopener">GitHub<I name="ur"/></a>
      </nav>
      <div className="nav-r">
        <button type="button" className="icon-btn theme-btn" data-theme-toggle aria-label="Switch light or dark" title="Switch light or dark">
          <I name="sun" className="i-sun"/><I name="moon" className="i-moon"/>
        </button>
        <a className="btn btn-primary btn-sm os-mac" href={macDownload}><I name="down"/>Download<span className="lg">&nbsp;for Mac</span></a>
        <a className="btn btn-primary btn-sm os-linux" href="#install">Get started</a>
        <a className="btn btn-primary btn-sm os-mobile" href="#demo">Try demo</a>
      </div>
    </div>
  </header>;
}

function Hero() {
  const [pinned, setPinned] = useState(false);
  const [done, setDone] = useState(false);
  useEffect(() => {
    const t = window.setTimeout(() => setPinned(true), matchMedia('(prefers-reduced-motion: reduce)').matches ? 0 : 650);
    return () => window.clearTimeout(t);
  }, []);
  return <section className="hero">
    <div className="wrap">
      <a className="eyebrow-chip" href="#mac"><b>v0.2.0</b>Visual pins + effortless agent driving across Mac &amp; Chrome<I name="send"/></a>
      <h1>
        {/* A toy pin on the headline: click it to resolve it. Decorative: screen readers skip it and its
            number is drawn by CSS, so the heading's text stays "Point at it." */}
        Point at <span className="it">it<span className={'pin hero-pin' + (pinned ? ' in' : '') + (done ? ' done' : '')}
          aria-hidden="true" onClick={() => setDone(!done)}>
          <span className="n" data-n="1"/><svg className="ck" viewBox="0 0 24 24"><path d="M7 12.5l3.3 3.3L17.2 9"/></svg>
        </span></span>.{' '}
        <span className="l2">Your agent gets the code.</span>
      </h1>
      <p className="sub">Show exactly what you <em>mean</em>.</p>
      <p className="lede">Pin a note on any web page or Mac screen, or let your agent drive tabs and apps smoothly with Foveo Hands. Copy with zero setup or pair over MCP - with silent secret redaction and Esc twice takeover built in.</p>

      <div className="cta-row os-mac">
        <a className="btn btn-primary" href={macDownload}><I name="down"/>Download for Mac</a>
        <a className="btn btn-ghost" href="#install"><I name="ext"/>Chrome extension</a>
        <a className="btn-link" href="#demo">Try it below<I name="arrow-dn"/></a>
      </div>
      <div className="cta-row os-linux">
        <a className="btn btn-primary" href="#install"><I name="ext"/>Get Foveo for Chrome</a>
        <a className="btn-link" href="#demo">Try it below<I name="arrow-dn"/></a>
      </div>
      <div className="cta-row os-mobile">
        <a className="btn btn-primary" href="#demo"><I name="play"/>Try interactive demo</a>
        <button type="button" className="btn btn-ghost" onClick={copyDesktopLink}><I name="link"/>Copy desktop link</button>
      </div>

      <div className="trust os-mac"><span>macOS 14+</span><span>Universal</span><span>Signed &amp; Notarized</span><span>7 MB</span><span>Free &amp; open source</span></div>
      <div className="trust os-linux"><span>No agent or Node.js required</span><span>Linux, Windows &amp; macOS</span><span>Free &amp; open source</span></div>
      <div className="trust os-mobile"><span>Foveo runs on your desktop</span><span>macOS, Linux &amp; Windows</span><span>Free &amp; open source</span></div>
    </div>
  </section>;
}

export default function App() {
  return <>
    <Sprite/>
    <Nav/>
    <main id="top">
      <Hero/>
      <Demo/>
      <MacShowcase/>
      <Install/>
    </main>
    <footer className="site-foot">
      <div className="wrap">
        <a className="brand" href="#top"><Mark/>Foveo</a>
        <span className="tl">Point, don't <em>explain</em>.</span>
        <nav aria-label="Footer">
          <a href="/privacy">Privacy</a>
          <a href={repo + '#what-gets-shared'} target="_blank" rel="noopener">What gets shared<I name="ur"/></a>
          <a href={repo} target="_blank" rel="noopener">GitHub<I name="ur"/></a>
          <a href={repo + '/blob/main/LICENSE'} target="_blank" rel="noopener">MIT license</a>
        </nav>
      </div>
    </footer>
  </>;
}

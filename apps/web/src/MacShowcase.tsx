import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { I, Mark } from './icons';
import { macDownload } from './links';

const SCENE_W = 1040, SCENE_H = 640;
const tabs = [
  { title: 'Capture & Pin', text: '⌃⇧A, drag a region, drop numbered pins.', app: 'Browser' },
  { title: 'Redact & Annotate', text: 'Boxes, arrows, and redactions burned into pixels.', app: 'Foveo' },
  { title: 'Inbox Zero', text: 'Watch your agent read and resolve every note.', app: 'Foveo' },
];
const rows = [
  { title: 'Checkout button label is clipped', who: 'Claude Code · read 1m ago · ', file: 'CheckoutButton.tsx', chip: 'Read', dot: { left: 44, top: 26 } },
  { title: 'Legend covers the revenue line', who: 'Cursor · read 3m ago · ', file: 'ChartLegend.tsx', chip: 'Read', dot: { left: 16, top: 10 } },
  { title: 'Mask live token in the API table', who: 'Claude Code · sent 4m ago · ', file: 'TokenRow.tsx', chip: 'Sent', dot: { left: 50, top: 12 } },
];
const check = <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 12.5l4 4 8-9"/></svg>;

function CaptureView() {
  return <>
    <div className="mw" style={{ left: 60, top: 22, width: 900, height: 500 }}>
      <div className="mw-tb"><div className="dots"><i/><i/><i/></div><div className="u">analytics.acme.dev/overview</div><div style={{ width: 52 }}/></div>
      <div className="dash">
        <aside><div className="lg"><i/>acme</div><span className="on">Overview</span><span>Revenue</span><span>Customers</span><span>Churn</span><span>Reports</span><span>Settings</span></aside>
        <div className="dmain">
          <div className="dh"><b>Overview</b><span>Last 30 days</span></div>
          <div className="kpis">
            <div className="kpi"><span>Revenue</span><b>$48.2k</b><small>+12.4% vs Nov</small></div>
            <div className="kpi"><span>Active users</span><b>3,914</b><small>+318</small></div>
            <div className="kpi"><span>Churn</span><b>1.84%</b><small>-0.3 pts</small></div>
          </div>
          <div className="chart">
            <div className="ct">Revenue by week</div>
            <svg viewBox="0 0 600 150" preserveAspectRatio="none">
              <g className="bars">
                {[[10, 80], [70, 66], [130, 90], [190, 58], [250, 70], [310, 46], [370, 54], [430, 34], [490, 40], [550, 22]].map(([x, y]) =>
                  <rect key={x} x={x} y={y} width="34" height={150 - y} rx="4"/>)}
              </g>
              <path className="line" d="M27 96 L87 82 L147 100 L207 70 L267 78 L327 52 L387 60 L447 36 L507 44 L567 18" vectorEffect="non-scaling-stroke"/>
            </svg>
            <div className="legend"><span><i/>Revenue</span><span><i className="b"/>Forecast</span></div>
          </div>
          <div className="trows"><div/><div style={{ width: '86%' }}/><div style={{ width: '72%' }}/></div>
        </div>
      </div>
    </div>
    <div className="selr"><span className="c c1"/><span className="c c2"/><span className="c c3"/><span className="c c4"/><span className="sz">706 × 336</span></div>
    <div className="pin d1" style={{ left: 736, top: 295 }}><span className="n">1</span></div>
    <div className="nb d1" style={{ left: 564, top: 274 }}><code>&lt;ChartLegend /&gt;</code>Legend covers the line</div>
    <div className="pin d2" style={{ left: 793, top: 164 }}><span className="n">2</span></div>
    <div className="nb d2" style={{ left: 808, top: 148 }}><code>&lt;KpiCard /&gt;</code>Use 1 decimal here</div>
    <div className="hud">
      <span className="on"><I name="region"/>Region</span>
      <span><I name="window"/>Window</span>
      <span><I name="monitor"/>Screen</span>
      <span className="sp"/>
      <span><I name="timer"/>Off</span>
      <span className="sp"/>
      <span><kbd>⌃⇧A</kbd></span>
      <span className="go"><I name="pin"/>Capture &amp; pin</span>
    </div>
  </>;
}

function EditorView() {
  return <div className="mw" style={{ left: 40, top: 20, width: 960, height: 540 }}>
    <div className="mw-tb"><div className="dots"><i/><i/><i/></div><div className="ttl">Capture · API tokens · 14:02</div></div>
    <div className="ed-body">
      <div className="rail">
        <span><I name="pin"/></span><span><I name="box"/></span><span><I name="arrow"/></span><span><I name="text"/></span>
        <hr/>
        <span className="on"><I name="redact"/></span><span><I name="crop"/></span>
      </div>
      <div className="canvas">
        <div className="shot">
          <h4>API tokens</h4>
          <div className="sd">Tokens can read and write billing data.</div>
          <div className="tok">
            <div className="tr"><span>Name</span><span>Token</span><span>Created</span><span/></div>
            <div className="tr"><span>Production</span><code>sk_live_51Hx9QdE2k…<i className="rbar d1"/></code><span>Nov 2</span><span className="rv">Revoke</span></div>
            <div className="tr"><span>Staging</span><code>sk_test_4eC39HqL…</code><span>Oct 18</span><span className="rv">Revoke</span></div>
            <div className="tr"><span>CI runner</span><code>sk_test_7a1Pz0m…</code><span>Sep 9</span><span className="rv">Revoke</span></div>
          </div>
          <div className="em"><span>Owner: <span style={{ position: 'relative' }}>billing@acme.dev<i className="rbar d2"/></span></span><span>3 tokens</span></div>
          {/* Placed by measuring the table, so they line up whatever the font. */}
          <div className="abox" style={{ left: 404, top: 146, width: 84, height: 44 }}/>
          <div className="pin d2" style={{ left: 488, top: 146 }}><span className="n">2</span></div>
          <div className="pin d1" style={{ left: 236, top: 92 }}><span className="n">1</span></div>
          <svg className="arr" style={{ left: 300, top: 250, width: 120, height: 80 }} viewBox="0 0 120 80"><path d="M10 70 C 40 70, 90 60, 112 8"/><path className="hd" d="M98 12 L112 8 L114 22"/></svg>
        </div>
      </div>
      <div className="side">
        <h5>Notes · 2</h5>
        <div className="ni"><span className="mp">1</span><div>Live token shows in full. Mask all but the last 4.<code>&lt;TokenRow /&gt; · TokenTable.tsx:31</code></div></div>
        <div className="ni"><span className="mp">2</span><div>Revoke button sits 9px low on staging rows.<code>&lt;RevokeButton /&gt; · TokenRow.tsx:12</code></div></div>
        <h5 style={{ marginTop: 6 }}>Privacy</h5>
        <div className="rd"><I name="lock"/>2 redactions, burned into pixels</div>
        <div className="rd"><I name="box"/>1 box · 1 arrow</div>
        <div className="sbtn"><I name="send"/>Send to Claude Code</div>
      </div>
    </div>
  </div>;
}

function InboxView({ playing, reduced }: { playing: boolean; reduced: boolean }) {
  const [state, setState] = useState(() => rows.map(() => ({ res: reduced, gone: reduced })));
  const [notice, setNotice] = useState<string>();
  const [zero, setZero] = useState(reduced);
  useEffect(() => {
    if (reduced) {
      setState(rows.map(() => ({ res: true, gone: true })));
      setZero(true);
      setNotice(undefined);
      return;
    }
    setState(rows.map(() => ({ res: false, gone: false })));
    setZero(false);
    setNotice(undefined);
    if (!playing) return;
    const timers: number[] = [];
    const at = (ms: number, fn: () => void) => timers.push(window.setTimeout(fn, ms));
    rows.forEach((row, i) => {
      at(900 + i * 1050, () => {
        setState(s => s.map((r, j) => j === i ? { ...r, res: true } : r));
        if (i < 2) setNotice(row.title);
      });
      at(1500 + i * 1050, () => setState(s => s.map((r, j) => j === i ? { ...r, gone: true } : r)));
    });
    at(1500 + 2 * 1050 + 300, () => setZero(true));
    at(1500 + 2 * 1050 + 1400, () => setNotice(undefined));
    return () => timers.forEach(clearTimeout);
  }, [playing, reduced]);
  const open = state.filter(r => !r.gone).length;

  return <>
    <div className="mw" style={{ left: 120, top: 24, width: 800, height: 520 }}>
      <div className="mw-tb"><div className="dots"><i/><i/><i/></div><div className="ttl">Foveo · AI Inbox</div></div>
      <div className="ib-body">
        <div className="ib-side">
          <span className="on"><I name="inbox"/>AI Inbox<em>{open}</em></span>
          <span><I name="sent"/>Sent</span>
          <span><I name="check"/>Resolved<em>{41 + rows.length - open}</em></span>
          <h6>Connections</h6>
          <span className="ag c"><I name="term"/>Claude Code<i/></span>
          <span className="ag c"><I name="term"/>Cursor<i/></span>
          <span className="ag"><I name="term"/>VS Code<i/></span>
        </div>
        <div className="ib-main">
          <div className="ib-h"><b>AI Inbox</b><span className="ct">{open} open</span><span className="mut">Synced via local MCP</span></div>
          <div>
            {rows.map((row, i) => <div key={row.title} className={'irow' + (state[i].res ? ' res' : '') + (state[i].gone ? ' gone' : '')}>
              <div className="ith"><i style={row.dot}/></div>
              <div className="itx"><b>{row.title}</b><span>{row.who}</span><code>{row.file}</code></div>
              <span className="chip">{state[i].res ? <>{check}Resolved</> : row.chip}</span>
            </div>)}
          </div>
          <div className={'zero' + (zero ? ' on' : '')}><div><div className="zk">{check}</div><h4>Inbox zero.</h4><p>Every pin resolved by your agents.</p></div></div>
        </div>
      </div>
    </div>
    <div className={'notif' + (notice ? ' on' : '')}><div className="ic"><Mark/></div><div><b>Claude Code resolved 2 pins</b><span>{notice ?? rows[0].title}</span></div></div>
  </>;
}

export function MacShowcase() {
  const wrap = useRef<HTMLDivElement>(null);
  const scene = useRef<HTMLDivElement>(null);
  const [scale, setScale] = useState(1);
  const [active, setActive] = useState(0);
  const [reduced, setReduced] = useState(() =>
    typeof window !== 'undefined' && window.matchMedia('(prefers-reduced-motion: reduce)').matches,
  );
  const [auto, setAuto] = useState(() => !reduced);
  const [play, setPlay] = useState(0);
  const [menu, setMenu] = useState(false);

  useEffect(() => {
    const mq = window.matchMedia('(prefers-reduced-motion: reduce)');
    const sync = () => {
      setReduced(mq.matches);
      if (mq.matches) setAuto(false);
    };
    sync();
    mq.addEventListener('change', sync);
    return () => mq.removeEventListener('change', sync);
  }, []);

  useLayoutEffect(() => {
    const el = wrap.current!;
    const fit = () => setScale(el.clientWidth / SCENE_W);
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  // Line the editor's box, arrow and pins up with the token table as it actually laid out.
  useLayoutEffect(() => {
    const shot = scene.current?.querySelector<HTMLElement>('.shot');
    if (!shot || !scale) return;
    const sb = shot.getBoundingClientRect();
    const r = (el: Element) => { const a = el.getBoundingClientRect(); return { x: (a.left - sb.left) / scale, y: (a.top - sb.top) / scale, w: a.width / scale, h: a.height / scale }; };
    const tr = shot.querySelectorAll('.tok .tr');
    const rv = r(tr[2].querySelector('.rv')!), tk = r(tr[1].querySelector('code')!);
    const set = (sel: string, css: Partial<CSSStyleDeclaration>) => Object.assign(shot.querySelector<HTMLElement>(sel)!.style, css);
    set('.abox', { left: rv.x - 7 + 'px', top: rv.y - 7 + 'px', width: rv.w + 14 + 'px', height: rv.h + 14 + 'px' });
    set('.pin.d2', { left: rv.x + rv.w + 7 + 'px', top: rv.y - 7 + 'px' });
    set('.pin.d1', { left: tk.x + tk.w + 2 + 'px', top: tk.y - 2 + 'px' });
    set('.arr', { left: rv.x - 125 + 'px', top: rv.y + rv.h + 3 + 'px' });
  }, [scale, play]);

  // Start playing once the scene scrolls into view.
  useEffect(() => {
    const io = new IntersectionObserver(entries => {
      if (!entries.some(e => e.isIntersecting)) return;
      io.disconnect();
      setPlay(1);
    }, { threshold: .3 });
    io.observe(wrap.current!);
    return () => io.disconnect();
  }, []);

  useEffect(() => {
    if (!menu) return;
    const close = (e: PointerEvent) => { if (!(e.target as Element).closest('.mb-menu,.mb-foveo')) setMenu(false); };
    document.addEventListener('pointerdown', close);
    return () => document.removeEventListener('pointerdown', close);
  }, [menu]);

  const show = (i: number, manual: boolean) => {
    if (manual) setAuto(false);
    setActive(i);
    setPlay(p => p + 1);
  };
  const isPlaying = reduced || play > 0;
  const isAuto = !reduced && auto && play > 0;

  return <section className="sec" id="mac">
    <div className="wrap">
      <div className="sec-h">
        <div>
          <div className="eyebrow"><i/>Foveo for Mac</div>
          <h2>Not just the browser. <em>Anything</em> on screen.</h2>
          <p>Capture any window or region, mark it up, and hand it to your agent through the built-in MCP hub. No Node, no CLI.</p>
        </div>
        <a className="btn btn-ghost btn-sm" href={macDownload}><I name="down"/>Download for Mac</a>
      </div>

      <div className="tabs" role="tablist" aria-label="Foveo for Mac">
        {tabs.map((tab, i) => <button type="button" key={tab.title} role="tab" id={'mac-tab-' + i} aria-controls="mac-scene"
          aria-selected={active === i} className={'tab' + (isAuto && active === i ? ' auto' : '')} onClick={() => show(i, true)}>
          <span className="tn">0{i + 1}</span><h3>{tab.title}</h3><p>{tab.text}</p>
          <span className="pb"><i key={play} onAnimationEnd={() => { if (!reduced && auto && active === i) show((i + 1) % tabs.length, false); }}/></span>
        </button>)}
      </div>

      <div className="scene-wrap" ref={wrap} style={{ height: Math.round(SCENE_H * scale) }} id="mac-scene" role="tabpanel"
        aria-labelledby={'mac-tab-' + active}>
        <div className="scene" ref={scene} style={{ transform: `scale(${scale})` }}>
          <div className="menubar">
            <span className="app">{tabs[active].app}</span><span className="m">File</span><span className="m">Edit</span><span className="m">View</span><span className="m">Window</span><span className="m">Help</span>
            <div className="rt">
              <button type="button" className={'mb-foveo' + (menu ? ' on' : '')} aria-label="Foveo menu" aria-expanded={menu} onClick={() => setMenu(!menu)}><Mark/></button>
              <I name="wifi"/><I name="batt"/><I name="search"/>
              <span className="mono clock">Mon 14 Dec 14:02</span>
            </div>
          </div>
          <div className="mb-menu" hidden={!menu}>
            <div className="st"><i/>MCP hub running · 2 agents connected</div>
            <hr/>
            <div className="r">Capture &amp; Pin<kbd>⌃⇧A</kbd></div>
            <div className="r">Capture window<kbd>⇧⌘8</kbd></div>
            <div className="r">Capture screen<kbd>⇧⌘9</kbd></div>
            <hr/>
            <div className="r">AI Inbox<kbd>3</kbd></div>
            <div className="r">Studio<kbd>⌘L</kbd></div>
            <div className="r">Settings…<kbd>⌘,</kbd></div>
          </div>
          {[<CaptureView key="c"/>, <EditorView key="e"/>, <InboxView key="i" playing={active === 2 && isPlaying} reduced={reduced}/>].map((view, i) =>
            <div key={i + (active === i && !reduced ? '-' + play : '')} className={'view' + (active === i ? ' on' : '') + (active === i && isPlaying ? ' play' : '')}
              aria-hidden={active !== i}>{view}</div>)}
        </div>
      </div>
    </div>
  </section>;
}

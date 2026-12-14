import { batchPrompt } from '../../../packages/mcp/src/prompt';
import { isMacOS } from '../../../packages/extension/src/shared/install';
import { useEffect, useRef, useState, type ComponentProps } from 'react';
import { ArrowDownToLine, Check, ChevronDown, Copy, CornerDownLeft, Disc3, LockKeyhole, MousePointer2, RotateCcw, Send, ShoppingBag, X } from 'lucide-react';
import { extractElementContext } from '../../../packages/extension/src/content/domContext';
import { RecordSleeve } from './Record';

const prompt = batchPrompt('#1');
const macDownload = 'https://github.com/LeonMiltiadou/foveo/releases/download/v0.1.0/Foveo-0.1.0.dmg';

function CheckoutButton(props: ComponentProps<'button'>) {
  return <button {...props}>Checkout</button>;
}
function Price(props: ComponentProps<'button'>) {
  return <button {...props}>$28.00</button>;
}
function EditionBadge(props: ComponentProps<'button'>) {
  return <button {...props}>Limited</button>;
}
CheckoutButton.displayName = 'CheckoutButton';
Price.displayName = 'Price';
EditionBadge.displayName = 'EditionBadge';

const targets = {
  checkout: { Button: CheckoutButton, note: 'Widen this button.' },
  price: { Button: Price, note: 'Darken the price.' },
  edition: { Button: EditionBadge, note: 'Move the badge up.' },
};

type Target = keyof typeof targets;
type Pin = { id: Target; note: string };
type DemoPin = { number: number; note: string; element: ReturnType<typeof extractElementContext> };

function Note({ pin, save, close }: { pin: Pin; save: (pin: Pin) => void; close: () => void }) {
  const [note, setNote] = useState(pin.note);
  return <form className="note" onSubmit={event => {
    event.preventDefault();
    if (note.trim()) save({ ...pin, note: note.trim() });
  }} onKeyDown={event => {
    if (event.key === 'Escape') close();
  }} onMouseDown={event => {
    // Keep focus in the editor when tapping a button in browsers that blur on press.
    if ((event.target as Element).closest('button')) event.preventDefault();
  }} onBlur={event => {
    if (!event.currentTarget.contains(event.relatedTarget)) close();
  }}>
    <div><code>&lt;{targets[pin.id].Button.displayName} /&gt;</code>
      <button type="button" onClick={close} aria-label="Cancel note"><X size={15}/></button>
    </div>
    <div className="note-field">
      <input autoFocus onFocus={event => event.target.select()} aria-label="Pin note"
        value={note} onChange={event => setNote(event.target.value)}/>
      <button className="save" disabled={!note.trim()} aria-label="Save pin"><CornerDownLeft size={15}/></button>
    </div>
  </form>;
}

function PixelMask() {
  return <svg role="img" aria-label="Redacted" width="104" height="16" viewBox="0 0 26 4">
    {Array.from({ length: 104 }, (_, i) =>
      <rect key={i} x={i % 26} y={Math.floor(i / 26)} width="1" height="1" opacity={0.25 + (i * 13 % 21) / 30}/>
    )}
  </svg>;
}

export function Demo() {
  const mac = isMacOS();
  const [pins, setPins] = useState<Pin[]>([]);
  const [draft, setDraft] = useState<Pin>();
  const [redacted, setRedacted] = useState(false);
  const [sent, setSent] = useState<DemoPin[]>();
  const [resolved, setResolved] = useState(0);
  const [copied, setCopied] = useState(false);
  const [standaloneCopied, setStandaloneCopied] = useState(false);
  const copyTimer = useRef<number>();
  const [hover, setHover] = useState<Target>();
  const [size, setSize] = useState('');
  const pinCount = pins.length + (draft && !pins.some(pin => pin.id === draft.id) ? 1 : 0);

  useEffect(() => () => window.clearTimeout(copyTimer.current), []);

  useEffect(() => {
    if (!hover) return;
    const observer = new ResizeObserver(([entry]) => {
      const { width, height } = entry.target.getBoundingClientRect();
      setSize(Math.round(width) + ' × ' + Math.round(height));
    });
    observer.observe(document.getElementById(hover)!);
    return () => observer.disconnect();
  }, [hover]);

  useEffect(() => {
    if (!sent || resolved === sent.length) return;
    const timer = window.setTimeout(() => setResolved(resolved + 1), resolved ? 550 : 850);
    return () => window.clearTimeout(timer);
  }, [sent, resolved]);

  function reset() {
    setDraft(undefined);
    setPins([]);
    setHover(undefined);
    setSent(undefined);
    setResolved(0);
    setRedacted(false);
    setCopied(false);
    setStandaloneCopied(false);
  }

  function copyStandalone() {
    const lines = [
      'UI feedback for needle.example/cart:',
      ...pins.map((pin, index) => `${index + 1}. <${targets[pin.id].Button.displayName} /> - ${pin.note}`),
    ];
    navigator.clipboard?.writeText(lines.join('\n')).then(() => {
      setStandaloneCopied(true);
      window.clearTimeout(copyTimer.current);
      copyTimer.current = window.setTimeout(() => setStandaloneCopied(false), 2000);
    }, () => {
      setStandaloneCopied(false);
    });
  }

  function start() {
    if (sent) {
      reset();
      setDraft({ id: 'checkout', note: targets.checkout.note });
    } else {
      edit('checkout');
    }
    document.getElementById('demo')?.scrollIntoView({ block: 'center' });
  }

  function send() {
    setSent(pins.map(({ id, note }, index) => ({
      number: index + 1, note,
      element: extractElementContext(document.getElementById(id)!, { componentName: targets[id].Button.displayName }),
    })));
    navigator.clipboard?.writeText(prompt).then(() => setCopied(true), () => setCopied(false));
  }

  function finish(pin?: Pin) {
    if (pin) setPins(pins.some(p => p.id === pin.id)
      ? pins.map(p => p.id === pin.id ? pin : p)
      : [...pins, pin]);
    setDraft(undefined);
    if (draft) document.getElementById(draft.id)?.focus({ preventScroll: true });
  }

  function edit(id: Target) {
    setDraft(pins.find(pin => pin.id === id) ?? { id, note: targets[id].note });
  }

  function target(id: Target) {
    const { Button } = targets[id];
    const index = pins.findIndex(p => p.id === id);
    const editing = draft?.id === id;
    const pinned = index >= 0 || editing;
    const fixed = index >= 0 && index < resolved;
    const inspect = hover === id && !draft && !sent;
    const hint = id === 'checkout' && !pins.length && !draft && (!hover || hover === id) && !redacted;

    return <div className={'target ' + id} data-fixed={fixed} data-highlight={inspect || pinned || hint}>
      <Button id={id} disabled={!!sent}
        onPointerEnter={event => { if (event.pointerType !== 'touch') setHover(id); }}
        onPointerLeave={() => setHover(undefined)}
        onClick={() => edit(id)}/>
      {hint && <button className="cue" aria-label="Pin Checkout" onClick={() => edit(id)}>+</button>}
      {inspect && <code className="pill">&lt;{Button.displayName} /&gt; <span>{size}</span></code>}
      {pinned && <span className="pin" aria-label={fixed ? 'Resolved' : undefined}>
        {fixed ? <Check size={16} strokeWidth={3}/> : index >= 0 ? index + 1 : pins.length + 1}
      </span>}
      {editing && <Note pin={draft} save={finish} close={() => finish()}/>}
    </div>;
  }

  return <div className="hero">
    <section className="intro">
      <h1>Show exactly<br/>what you mean.</h1>
      <p>Pin a note to a screenshot or a web page. Ask a teammate or an AI agent a question, review a design or flag a bug.</p>
      <div className="actions">
        {mac ? (
          <a className="button primary" href={macDownload}>Download for Mac <ArrowDownToLine size={16}/></a>
        ) : (
          <a className="button primary" href="#install">Get Chrome &amp; CLI <ArrowDownToLine size={16}/></a>
        )}
        <button className="button" onClick={start}>
          <MousePointer2 size={16}/> Try the demo
        </button>
      </div>
      {mac ? (
        <small>macOS 14+ · Universal · Signed &amp; Notarized, 5 MB · Built-in local MCP hub. <a href="#install">Chrome &amp; CLI</a></small>
      ) : (
        <small>Free &amp; open source · Chrome extension + <code>npx foveo init</code>. <a href="#install">Also on macOS</a></small>
      )}
    </section>
    <section id="demo" className="demo" aria-label="Interactive demo">
      <div className="demo-heading">
        <span><i/> Live demo</span>
        <button data-dirty={Boolean(pins.length || draft || redacted || sent)} onClick={() => {
          reset();
          requestAnimationFrame(() => document.getElementById('checkout')?.focus({ preventScroll: true }));
        }}><RotateCcw size={14}/> Reset</button>
      </div>
      <div className="browser">
        <div className="bar">
          <span className="lights" aria-hidden="true"><i/><i/><i/></span>
          <code><LockKeyhole size={11}/>needle.example/cart</code>
        </div>
        <div className="shop">
          <div className="store"><b><Disc3 size={24}/> Needle</b><span><ShoppingBag size={16}/> Cart (1)</span></div>
          <div className="album">
            <RecordSleeve/>
            <div className="info">
              <strong>Blue Hour</strong>
              <span>Luna Vale · 12″ vinyl</span>
              {target('edition')}
              {target('price')}
            </div>
          </div>
          <div className="checkout-row">
            <div className="key">Private note{redacted ? <PixelMask/> : <code>SAMPLE ONLY</code>}</div>
            {target('checkout')}
          </div>
        </div>
        {!sent && pins.length > 0 && <div className="notes">
          {pins.map((pin, index) => <button key={pin.id} onClick={() => edit(pin.id)}>
            <b>{index + 1}</b><span>{pin.note}</span> Edit
          </button>)}
        </div>}
        <div className="toolbar">
          {!sent ? <>
            <span className="mode" role="status"><MousePointer2 size={16} fill="currentColor"/>
              {pinCount ? pinCount + (pinCount === 1 ? ' pin' : ' pins') : 'Pin mode'}
            </span>
            <button className="redact" aria-pressed={redacted} onClick={() => {
              setRedacted(!redacted);
            }}><i/> Redact</button>
            <button className="demo-copy" disabled={!pins.length || !!draft} onClick={copyStandalone}
              title="Copy Markdown notes without MCP">
              {standaloneCopied ? <Check size={14}/> : <Copy size={14}/>}
              {standaloneCopied ? 'Copied' : 'Copy'}
            </button>
            <button className="send" disabled={!pins.length || !!draft} onClick={send}>Send to Agent <Send size={15}/></button>
          </> : <>
            <span role="status" className={resolved === sent.length ? 'done' : 'reading'}>
              {resolved === sent.length
                ? <><Check size={17}/> {resolved} Resolved</>
                : resolved ? 'Reviewing pin ' + (resolved + 1) + '…' : 'Reading pins…'}
            </span>
            <small>Simulated response</small>
          </>}
        </div>
        {sent && <div className="result">
          <span>{copied ? 'Prompt copied' : 'Copy this prompt'}</span>
          <code>{prompt}</code>
          <details>
            <summary>MCP payload <ChevronDown size={14}/></summary>
            <pre>{JSON.stringify({ redacted, pins: sent }, null, 2)}</pre>
          </details>
        </div>}
      </div>
      {!sent && <p className="guide" aria-live="polite">
        {draft ? 'Edit the note, then press Enter to save.' : pins.length
          ? 'Send to Agent simulates an MCP reply, or Copy to paste notes without MCP.'
          : 'Try clicking Checkout, the price or the Limited badge.'}
      </p>}
    </section>
  </div>;
}

Demo.displayName = 'Demo';

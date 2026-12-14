import { useEffect, useRef, type ComponentProps } from 'react';
import { I, Mark } from './icons';
import { mountDemo } from './demo/engine';

// The three bugs are real React components, so Foveo's own inspector (and the Chrome extension,
// if you open it on this page) reads the same component names an agent would.
function CheckoutButton(props: ComponentProps<'button'>) {
  return <button type="button" {...props}>Checkout · $24/mo</button>;
}
function PriceTag(props: ComponentProps<'span'>) {
  return <span {...props}>$24</span>;
}
function PlanBadge(props: ComponentProps<'span'>) {
  return <span {...props}>Most popular</span>;
}
// Production builds drop function names; these keep the component names readable.
CheckoutButton.displayName = 'CheckoutButton';
PriceTag.displayName = 'PriceTag';
PlanBadge.displayName = 'PlanBadge';

function CheckoutPage() {
  return <div className="pg" data-mode="pin">
    <div className="pg-top">
      <div className="pg-logo" id="acme-logo" data-fv="AcmeLogo" data-file="src/components/Logo.tsx:4"><span className="sq"/>acme</div>
      <div className="pg-nav" id="app-nav" data-fv="AppNav" data-file="src/components/AppNav.tsx:11">
        <span>Overview</span><span className="on">Billing</span><span>Team</span>
      </div>
      <div className="pg-av" id="avatar" data-fv="Avatar" data-file="src/components/Avatar.tsx:7">AL</div>
    </div>
    <div className="pg-head">
      <div>
        <div className="pg-crumb">Billing / Upgrade</div>
        <div className="pg-h" id="page-title" data-fv="PageTitle" data-file="src/billing/Checkout.tsx:18">Checkout</div>
      </div>
      <div className="pg-step" id="steps" data-fv="StepIndicator" data-file="src/billing/Steps.tsx:9">Step 2 of 2</div>
    </div>
    <div className="pg-grid">
      <div className="pg-card" id="plan-card" data-fv="PlanCard" data-file="src/billing/PlanCard.tsx:12">
        <div className="plan-title">
          <span id="plan-name" data-fv="PlanName" data-file="src/billing/PlanCard.tsx:16">Pro plan</span>
          <PlanBadge id="edition" className="badge" data-fv="PlanBadge" data-file="src/billing/PlanCard.tsx:18"
            data-css="position: absolute; left: 58px; top: -9px" role="button" tabIndex={0}/>
        </div>
        <div className="price">
          <PriceTag id="price" className="amt" data-fv="PriceTag" data-file="src/billing/PriceTag.tsx:9"
            data-css="color: #CFCFCF (contrast 1.6:1 on white)" role="button" tabIndex={0}/>
          <span className="per">/ month, billed monthly</span>
        </div>
        <ul className="feat" id="features" data-fv="FeatureList" data-file="src/billing/PlanCard.tsx:24">
          <li>Unlimited projects</li><li>10 seats included</li><li>Priority support</li>
        </ul>
      </div>
      <div className="pg-card" id="account" data-fv="AccountDetails" data-file="src/billing/Account.tsx:8">
        <div className="fld" id="billing-email" data-fv="BillingEmail" data-file="src/billing/Account.tsx:14">
          <label>Billing email</label><div className="val" data-pii="">alex@acme.dev</div>
        </div>
        <div className="fld" id="api-key" data-fv="ApiKey" data-file="src/billing/Account.tsx:21">
          <label>API key · live</label><div className="val key" data-secret="">sk_live_94f8a2c1e0b7d3</div>
        </div>
        <div className="fld" id="payment" data-fv="PaymentMethod" data-file="src/billing/Account.tsx:29">
          <label>Payment</label><div className="val">Visa •••• 4242<span className="dim">12/28</span></div>
        </div>
      </div>
    </div>
    <div className="pg-foot" id="summary" data-fv="OrderSummary" data-file="src/billing/Summary.tsx:6">
      <div className="tot"><span>Total today</span><b>$24.00</b></div>
      <CheckoutButton id="checkout" className="cta" data-fv="CheckoutButton" data-file="src/billing/Checkout.tsx:42"
        data-css="max-width: 84px; overflow: hidden; text-overflow: ellipsis"/>
    </div>
    <div className="ovl">
      <div className="hov"><b/></div>
      <div className="pop" hidden role="dialog" aria-label="Pin note editor">
        <div className="pop-h"><span className="mp">1</span><code/></div>
        <textarea aria-label="Pin note" placeholder="What's wrong here?" rows={2}/>
        <div className="pop-f">
          <button type="button" className="del">Delete</button>
          <button type="button" className="save" aria-label="Save pin">Save <kbd>↵</kbd></button>
        </div>
      </div>
    </div>
  </div>;
}

const agents = [
  { name: 'Claude Code', cmd: 'claude' },
  { name: 'Cursor', cmd: 'cursor-agent' },
  { name: 'Codex', cmd: 'codex' },
];

function Toolbar() {
  return <>
    {/* [● N pins ▾] [Pin | Redact] · [Copy] [Send to agent ▾] × */}
    <div className="tb" role="toolbar" aria-label="Foveo toolbar">
      <button type="button" className="tb-count zero" aria-haspopup="menu" aria-label="Pins on this page">
        <span className="dot"/><b className="tb-n">0</b><span className="lg tb-nl">pins</span><I name="chev"/>
      </button>
      <div className="seg" role="group" aria-label="Tool">
        <button type="button" className="m-pin" aria-pressed="true"><I name="pin"/><span className="sl">Pin</span></button>
        <button type="button" className="m-red" aria-pressed="false"><I name="redact"/><span className="sl">Redact</span></button>
      </div>
      <span className="sep"/>
      <button type="button" className="tb-copy" title="Copy prompt"><I name="copy"/><span className="lg tb-copy-l">Copy</span></button>
      <div className="split">
        <button type="button" className="send"><span className="spin"/><I name="send"/>
          <span className="send-l"><span className="lg">Send to agent</span><span className="sm">Send</span></span>
        </button>
        <button type="button" className="caret" aria-label="Choose agent" aria-haspopup="menu"><I name="chev"/></button>
      </div>
      <button type="button" className="x" aria-label="Close Foveo"><I name="x"/></button>
      <div className="menu l menu-pins" hidden role="menu"/>
      <div className="menu r menu-agent" hidden role="menu">
        <div className="mh">Send to</div>
        {agents.map((agent, i) => <button type="button" key={agent.cmd} role="menuitemradio" data-agent={agent.name}
          data-cmd={agent.cmd} aria-checked={i === 0}><I name="check" className="ck"/>{agent.name}<span className="sub">MCP</span></button>)}
        <hr/>
        <button type="button" className="agent-copy" role="menuitem"><I name="copy"/>Copy as prompt instead</button>
      </div>
    </div>
    <div className="guard" hidden role="alertdialog" aria-label="Live secret on screen">
      <p><b>A live secret is on screen.</b> <code>sk_live_94f8…</code> would be in the screenshot. Black it out before sending?</p>
      <div className="row">
        <button type="button" className="ghost g-any">Send anyway</button>
        <button type="button" className="go g-red">Redact &amp; send</button>
      </div>
    </div>
    <button type="button" className="launcher" hidden aria-label="Open Foveo" title="Open Foveo"><Mark/></button>
  </>;
}

export function Demo() {
  const stage = useRef<HTMLDivElement>(null);
  useEffect(() => mountDemo(stage.current!), []);

  return <section className="sec demo-sec" id="demo" aria-label="Interactive demo">
    <div className="wrap" ref={stage}>
      <div className="sec-h">
        <div>
          <div className="eyebrow"><i/>Live demo</div>
          <h2>Pin it. Black it out. <em>Send it.</em></h2>
          <p>A checkout page with three real bugs and one live key. Click what's wrong, redact the secret, send it to your agent.</p>
        </div>
        <div className="demo-ctl">
          <button type="button" className="btn btn-ghost btn-sm replay"><I name="replay"/>Replay</button>
          <button type="button" className="btn btn-ghost btn-sm reset"><I name="reset"/>Reset</button>
        </div>
      </div>

      <div className="hint" aria-live="polite">
        <div className="hint-chip"><span className="dot"/><span className="ht">Click anything on the page to drop a pin</span><span className="bar"><i/></span></div>
      </div>

      <div className="stage">
        <div className="bw">
          <div className="bw-bar">
            <div className="dots" aria-hidden="true"><i/><i/><i/></div>
            <div className="url"><I name="lock"/><b>app.acme.dev</b>/billing/checkout</div>
            <div className="ext" title="Foveo is on"><Mark/></div>
          </div>
          <div className="bw-body">
            <CheckoutPage/>
            <Toolbar/>
          </div>
        </div>

        <div className="term">
          <div className="term-bar">
            <div className="dots" aria-hidden="true"><i/><i/><i/></div>
            <div className="term-title">claude - ~/acme/web</div>
            <div className="mcp"><i/>foveo mcp</div>
          </div>
          <div className="term-body" role="log" aria-label="Agent terminal"/>
        </div>

        <div className="ghost-cur" aria-hidden="true">
          <svg viewBox="0 0 24 24"><path d="M5 3l14 7.6-6.2 1.6L9.6 18z" fill="#141416" stroke="#fff" strokeWidth="1.6" strokeLinejoin="round"/></svg>
        </div>
      </div>
      <p className="works">Simulated agent, real Foveo context. Works with <b>Claude Code</b> · <b>Cursor</b> · <b>Codex</b> · <b>VS Code</b> · any MCP client</p>
    </div>
  </section>;
}

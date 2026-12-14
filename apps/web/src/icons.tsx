// One inline sprite for the page: each icon is drawn once and reused with <I name="..."/>.
const paths = {
  pin: <><path d="M12 21s-6.5-5.6-6.5-11a6.5 6.5 0 0 1 13 0c0 5.4-6.5 11-6.5 11z"/><circle cx="12" cy="10" r="2.3"/></>,
  redact: <><rect x="3.5" y="6" width="17" height="12" rx="2.5"/><rect x="7" y="10" width="10" height="4" rx="1" fill="currentColor" stroke="none"/></>,
  copy: <><rect x="8.5" y="8.5" width="12" height="12" rx="2.5"/><path d="M15.5 8.5V6a2.5 2.5 0 0 0-2.5-2.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5"/></>,
  send: <path d="M5 12h14M13 6l6 6-6 6"/>,
  chev: <path d="M6.5 9.5l5.5 5.5 5.5-5.5"/>,
  x: <path d="M6.5 6.5l11 11M17.5 6.5l-11 11"/>,
  down: <path d="M12 4v11.5M7 10.5l5 5 5-5M5 20h14"/>,
  ur: <path d="M7.5 16.5l9-9M9 7.5h7.5V15"/>,
  'arrow-dn': <path d="M12 5v14M6.5 13.5L12 19l5.5-5.5"/>,
  check: <path d="M5.5 12.5l4.2 4.2L18.5 8"/>,
  sun: <><circle cx="12" cy="12" r="4"/><path d="M12 2.5v2M12 19.5v2M4.6 4.6l1.4 1.4M18 18l1.4 1.4M2.5 12h2M19.5 12h2M4.6 19.4L6 18M18 6l1.4-1.4"/></>,
  moon: <path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z"/>,
  replay: <path d="M4 12a8 8 0 1 0 2.4-5.7M4 4.5v4h4"/>,
  reset: <path d="M3.5 12a8.5 8.5 0 1 1 2.5 6M3.5 19v-4.5H8"/>,
  lock: <><rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/></>,
  term: <><rect x="3" y="4.5" width="18" height="15" rx="2.5"/><path d="M7 9.5l3 2.5-3 2.5M13 15h4"/></>,
  ext: <path d="M9 4.5h3a1.5 1.5 0 0 1 3 0h3.5V9a1.5 1.5 0 0 1 0 3v6.5H15a1.5 1.5 0 0 0-3 0H5.5V15a1.5 1.5 0 0 0 0-3V4.5z"/>,
  monitor: <><rect x="3" y="4" width="18" height="12.5" rx="2"/><path d="M9 20h6M12 16.5V20"/></>,
  phone: <><rect x="6.5" y="2.5" width="11" height="19" rx="2.5"/><path d="M10.5 18.5h3"/></>,
  linux: <><rect x="3" y="4.5" width="18" height="15" rx="2.5"/><path d="M3 8.5h18"/></>,
  box: <rect x="4" y="5" width="16" height="14" rx="2"/>,
  arrow: <path d="M5 19L19 5M10 5h9v9"/>,
  text: <path d="M5 6V4.5h14V6M12 4.5v15M9 19.5h6"/>,
  crop: <path d="M6 2.5V18h15.5M2.5 6H18v15.5"/>,
  region: <path d="M4 8V5a1 1 0 0 1 1-1h3M16 4h3a1 1 0 0 1 1 1v3M20 16v3a1 1 0 0 1-1 1h-3M8 20H5a1 1 0 0 1-1-1v-3"/>,
  window: <><rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 9h18"/></>,
  timer: <><circle cx="12" cy="13" r="8"/><path d="M12 9v4l2.5 2M9.5 2.5h5"/></>,
  inbox: <><path d="M3.5 13.5l2.5-8h12l2.5 8V19a1.5 1.5 0 0 1-1.5 1.5H5A1.5 1.5 0 0 1 3.5 19z"/><path d="M3.5 13.5H8l1.5 2.5h5l1.5-2.5h4.5"/></>,
  sent: <path d="M20.5 3.5l-7 17-3.5-7.5L2.5 9.5z"/>,
  wifi: <><path d="M2.5 9a14 14 0 0 1 19 0M5.5 12.5a9.5 9.5 0 0 1 13 0M8.5 16a5 5 0 0 1 7 0"/><circle cx="12" cy="19.2" r=".9" fill="currentColor"/></>,
  batt: <><rect x="2.5" y="7.5" width="17" height="9" rx="2.5"/><rect x="4.5" y="9.5" width="10" height="5" rx="1" fill="currentColor" stroke="none"/><path d="M21.5 10.5v3"/></>,
  search: <><circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/></>,
  link: <path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1"/>,
  play: <path d="M8 5.5v13l10.5-6.5z"/>,
};

export type IconName = keyof typeof paths;

export function Sprite() {
  return <svg width="0" height="0" style={{ position: 'absolute' }} aria-hidden="true" focusable="false">
    <defs>
      <symbol id="mark" viewBox="0 0 64 64">
        <path d="M6 21V13Q6 6 13 6H21M43 6H51Q58 6 58 13V21M58 43V51Q58 58 51 58H43M21 58H13Q6 58 6 51V43"
          fill="none" stroke="currentColor" strokeWidth="5.5" strokeLinecap="round" strokeLinejoin="round"/>
        <circle cx="32" cy="32" r="13" fill="#fff"/>
        <circle cx="32" cy="32" r="10.5" fill="#E0523C"/>
      </symbol>
      {Object.entries(paths).map(([name, body]) => <symbol key={name} id={'i-' + name} viewBox="0 0 24 24">{body}</symbol>)}
    </defs>
  </svg>;
}

export function I({ name, className }: { name: IconName; className?: string }) {
  return <svg className={'i' + (className ? ' ' + className : '')} aria-hidden="true"><use href={'#i-' + name}/></svg>;
}

export function Mark() {
  return <svg aria-hidden="true"><use href="#mark"/></svg>;
}

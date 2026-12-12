export function RecordSleeve() {
  return <div className="record" aria-hidden="true">
    <div className="vinyl"/>
    <svg viewBox="0 0 200 200">
      <defs>
        <filter id="grain">
          <feTurbulence type="fractalNoise" baseFrequency=".7" numOctaves="3" stitchTiles="stitch"/>
        </filter>
        <pattern id="water" width="55" height="7" patternUnits="userSpaceOnUse">
          <path d="M0 0h41M8 3h47M0 5h14m13 0h6" stroke="#1f6196" strokeWidth="1.1"/>
        </pattern>
      </defs>
      <rect width="200" height="200" fill="#356ea9"/>
      <circle cx="117" cy="102" r="61" fill="#f6f7df"/>
      <path fill="#99ddee" d="M0 87 27 94 49 81 67 91 103 83 117 88 159 69 200 86V200H0Z"/>
      <path fill="#378ab9" d="M0 69 15 77 25 76 41 92 64 95 95 111 128 104 172 82 184 84 200 74V200H0Z"/>
      <path fill="#145387" d="M0 88 21 91 55 113 86 119 95 124 200 92V200H0Z"/>
      <path fill="#62c8eb" d="M0 127H200V200H0Z"/>
      <path fill="url(#water)" d="M0 128H200V200H0Z"/>
      <path fill="#122846" d="M0 101 23 111 31 119 48 123 67 132 22 136 89 144 129 157 200 159V200H0ZM200 88 184 99 175 99 147 115 108 126 86 129 200 135Z"/>
      <path fill="#0f172a" d="M0 145 79 174 200 140V200H0Z"/>
      <path d="M138 65q5-2 8 3 2-6 7-6m-31 13q3-1 6 2 1-4 4-4m23-17q3-1 5 1 1-3 5-4" stroke="#122846" fill="none" strokeWidth="1.6"/>
      <text x="10" y="46" fontFamily="Instrument Serif" fontStyle="italic" fill="#f8fafc" fontSize="49" letterSpacing="-2">Blue Hour</text>
      <text x="13" y="188" fontSize="9" fontWeight="600" letterSpacing="3" fill="#f8fafc">LUNA VALE</text>
      <rect width="200" height="200" filter="url(#grain)" opacity=".34" style={{ mixBlendMode: 'overlay' }}/>
    </svg>
  </div>;
}

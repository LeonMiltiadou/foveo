// Display records only. The page's ref registry remains the sole authority
// for resolving a target. Removals have no actionable ref.
export type Row = { id: string; parent: string; text: string; line: string };
export type Snapshot = { rows: Row[]; scope: string; outline: string; partial: boolean };

export function changes(previous: Snapshot | undefined, current: Snapshot): string | undefined {
  if (!previous || previous.partial || current.partial || previous.scope !== current.scope) return;
  const old = new Map(previous.rows.map(r => [r.id, r]));
  const live = new Map(current.rows.map(r => [r.id, r]));
  if (old.size !== previous.rows.length || live.size !== current.rows.length) return;
  const lines: string[] = [];
  let lastParent: string | undefined;
  const show = (row: Row, op: string, from: Map<string, Row>) => {
    if (row.parent && lastParent !== row.parent) {
      const ancestors = [];
      for (let p = from.get(row.parent); p; p = from.get(p.parent)) {
        ancestors.unshift(live.get(p.id)?.line ?? p.text);
      }
      lines.push(...ancestors);
    }
    lastParent = row.parent;
    lines.push(op + ' ' + (op === '-' ? row.text : row.line).trimStart());
  };
  const predecessors = (rows: Row[], other: Map<string, Row>) => {
    const last = new Map<string, string>();
    const result = new Map<string, string | undefined>();
    for (const r of rows) if (other.get(r.id)?.parent === r.parent) {
      result.set(r.id, last.get(r.parent));
      last.set(r.parent, r.id);
    }
    return result;
  };
  const prior = predecessors(previous.rows, live);
  const next = predecessors(current.rows, old);
  for (const r of previous.rows) if (live.get(r.id)?.parent !== r.parent) show(r, '-', old);
  for (const r of current.rows) {
    const before = old.get(r.id);
    if (before?.parent !== r.parent) show(r, '+', live);
    else if (before.text !== r.text || prior.get(r.id) !== next.get(r.id)) show(r, '~', live);
  }
  const text = lines.length ? 'Changed on the page:\n' + lines.join('\n') : 'No visible change in the outline.';
  return text.length < current.outline.length ? text : undefined;
}

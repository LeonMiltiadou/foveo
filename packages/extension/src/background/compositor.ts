import type { SendPinsPayload } from '../shared/types';

function arrayBufferToBase64(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer);
  const chunkSize = 0x8000;
  let binary = '';
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
    binary += String.fromCharCode(...slice);
  }
  return btoa(binary);
}

export async function compositeAnnotatedScreenshot(
  { rawDataUrl, viewport, scrollX, scrollY }: SendPinsPayload['captures'][number],
  placed: SendPinsPayload['pins'],
  redactions: SendPinsPayload['redactions'],
) {
  const pins = placed.flatMap(pin => {
    const dx = pin.scrollX - scrollX;
    const dy = pin.scrollY - scrollY;
    const x = pin.x + dx;
    const y = pin.y + dy;
    const box = pin.element.boundingBox;
    if (x < 0 || y < 0 || x >= viewport.width || y >= viewport.height) return [];
    return [{ number: pin.number, kind: pin.kind, x, y,
      boundingBox: { ...box, x: box.x + dx, y: box.y + dy } }];
  });
  const response = await fetch(rawDataUrl);
  const blob = await response.blob();
  const bitmap = await createImageBitmap(blob);

  try {
    const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
    const ctx = canvas.getContext('2d');
    if (!ctx) throw new Error('Could not annotate screenshot. Nothing sent.');

    ctx.drawImage(bitmap, 0, 0);

    const scaleX = viewport.width > 0 ? bitmap.width / viewport.width : viewport.dpr || 1;
    const scaleY = viewport.height > 0 ? bitmap.height / viewport.height : viewport.dpr || 1;
    const scale = (scaleX + scaleY) / 2;

    // 1. Replace the entire selected area with opaque pixels before annotation
    for (const box of redactions) {
      const left = box.x - scrollX;
      const top = box.y - scrollY;
      const rx = Math.max(0, Math.floor(left * scaleX));
      const ry = Math.max(0, Math.floor(top * scaleY));
      const rw = Math.min(bitmap.width, Math.ceil((left + box.width) * scaleX)) - rx;
      const rh = Math.min(bitmap.height, Math.ceil((top + box.height) * scaleY)) - ry;
      if (rw <= 0 || rh <= 0) continue;

      ctx.save();
      ctx.fillStyle = '#0f172a';
      ctx.fillRect(rx, ry, rw, rh);
      ctx.strokeStyle = 'rgba(245, 158, 11, 0.9)';
      ctx.lineWidth = Math.max(2, Math.round(2 * scale));
      ctx.strokeRect(rx, ry, rw, rh);
      ctx.restore();
    }

    // 2. Subtle bounding box highlight around each pinned element
    for (const pin of pins) {
      const b = pin.boundingBox;
      if (b.width <= 0 || b.height <= 0) continue;
      const bx = b.x * scaleX;
      const by = b.y * scaleY;
      const bw = b.width * scaleX;
      const bh = b.height * scaleY;

      ctx.save();
      ctx.strokeStyle = pin.kind === 'region' ? '#38bdf8' : 'rgba(14, 165, 233, 0.9)';
      ctx.lineWidth = Math.max(2, Math.round(2 * scale));
      ctx.setLineDash([6 * scale, 4 * scale]);
      ctx.strokeRect(bx, by, bw, bh);
      ctx.restore();
    }

    // 3. Crisp numbered circular badges (high contrast on light & dark backgrounds)
    const radius = Math.round(13 * scale);
    const outer = radius + Math.round(3 * scale);
    for (const pin of pins) {
      const cx = Math.min(bitmap.width - outer, Math.max(outer, Math.round(pin.x * scaleX)));
      const cy = Math.min(bitmap.height - outer, Math.max(outer, Math.round(pin.y * scaleY)));
      ctx.save();
      ctx.shadowColor = '#0005';
      ctx.shadowBlur = 9 * scale;
      ctx.shadowOffsetY = 3 * scale;
      const circle = (r: number, color: string) => {
        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.fillStyle = color;
        ctx.fill();
      };
      circle(outer, '#0f172a');
      ctx.shadowColor = 'transparent';
      circle(radius + Math.round(2 * scale), '#fff');
      circle(radius, '#38bdf8');

      ctx.fillStyle = '#0f172a';
      ctx.font = `700 ${Math.round(13 * scale)}px Arial, sans-serif`;
      ctx.textAlign = 'center';
      const text = String(pin.number);
      const metrics = ctx.measureText(text);
      const baseline = cy + (metrics.actualBoundingBoxAscent - metrics.actualBoundingBoxDescent) / 2;
      ctx.fillText(text, cx, Math.round(baseline), radius * 1.65);
      ctx.restore();
    }

    const outBlob = await canvas.convertToBlob({ type: 'image/png' });
    const outBuf = await outBlob.arrayBuffer();
    return {
      screenshotDataUrl: `data:image/png;base64,${arrayBufferToBase64(outBuf)}`,
      pinNumbers: pins.map(pin => pin.number),
      scrollX, scrollY, viewport,
    };
  } finally {
    bitmap.close();
  }
}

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
    return [{ number: pin.number, x, y,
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
      const left = box.positioning === 'fixed' && box.viewportX !== undefined ? box.viewportX : box.x - scrollX;
      const top = box.positioning === 'fixed' && box.viewportY !== undefined ? box.viewportY : box.y - scrollY;
      const rx = Math.max(0, Math.floor(left * scaleX));
      const ry = Math.max(0, Math.floor(top * scaleY));
      const rw = Math.min(bitmap.width, Math.ceil((left + box.width) * scaleX)) - rx;
      const rh = Math.min(bitmap.height, Math.ceil((top + box.height) * scaleY)) - ry;
      if (rw <= 0 || rh <= 0) continue;

      // Solid ink, the same block the page shows: nothing of the secret survives.
      ctx.save();
      ctx.fillStyle = '#141416';
      ctx.fillRect(rx, ry, rw, rh);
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
      ctx.fillStyle = 'rgba(224, 82, 60, 0.08)';
      ctx.strokeStyle = '#E0523C';
      // Whole device pixels keep the outline crisp at any zoom.
      ctx.lineWidth = Math.max(2, Math.round(2 * scale));
      ctx.beginPath();
      ctx.roundRect(bx, by, bw, bh, 6 * scale);
      ctx.fill();
      ctx.stroke();
      ctx.restore();
    }

    // 3. The unified 24px pin: coral disc, 2px white ring, hairline, soft shadow, mono numeral.
    const radius = Math.round(12 * scale);
    const ring = Math.round(2 * scale);
    const outer = radius + ring + Math.max(1, Math.round(scale));
    for (const pin of pins) {
      const cx = Math.min(bitmap.width - outer, Math.max(outer, Math.round(pin.x * scaleX)));
      const cy = Math.min(bitmap.height - outer, Math.max(outer, Math.round(pin.y * scaleY)));
      ctx.save();
      const circle = (r: number, color: string) => {
        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.fillStyle = color;
        ctx.fill();
      };
      ctx.shadowColor = 'rgba(224, 82, 60, 0.45)';
      ctx.shadowBlur = 10 * scale;
      ctx.shadowOffsetY = 4 * scale;
      circle(outer, 'rgba(0, 0, 0, 0.22)');
      ctx.shadowColor = 'transparent';
      circle(radius + ring, '#FFFFFF');
      circle(radius, '#E0523C');

      ctx.fillStyle = '#FFFFFF';
      ctx.font = `600 ${Math.round(11.5 * scale)}px ui-monospace, "SF Mono", Menlo, monospace`;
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

/** Stack several annotated views into one PNG for the clipboard. */
export async function stackScreenshots(dataUrls: string[]): Promise<string> {
  if (dataUrls.length === 1) return dataUrls[0];
  const bitmaps = await Promise.all(dataUrls.map(async url => createImageBitmap(await (await fetch(url)).blob())));
  try {
    const gap = 16;
    const width = Math.max(...bitmaps.map(b => b.width));
    const height = bitmaps.reduce((sum, b) => sum + b.height, 0) + gap * (bitmaps.length - 1);
    const canvas = new OffscreenCanvas(width, height);
    const ctx = canvas.getContext('2d');
    if (!ctx) return dataUrls[0];
    ctx.fillStyle = '#FAF9F7';
    ctx.fillRect(0, 0, width, height);
    let y = 0;
    for (const bitmap of bitmaps) {
      ctx.drawImage(bitmap, 0, y);
      y += bitmap.height + gap;
    }
    const blob = await canvas.convertToBlob({ type: 'image/png' });
    return `data:image/png;base64,${arrayBufferToBase64(await blob.arrayBuffer())}`;
  } finally {
    for (const bitmap of bitmaps) bitmap.close();
  }
}

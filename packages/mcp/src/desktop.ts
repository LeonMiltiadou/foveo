import { z } from 'zod';

const point = z.object({ x: z.number().finite(), y: z.number().finite() });
const pin = point.partial().extend({
  number: z.number().int().positive(),
  note: z.string(),
  bounds: point.extend({ width: z.number().finite().nonnegative(), height: z.number().finite().nonnegative() }).optional(),
  captureIndex: z.number().int().nonnegative().optional(),
});

const submission = z.object({
  source: z.literal('desktop'),
  appName: z.string().trim().optional(),
  windowTitle: z.string().optional(),
  batchNote: z.string().optional(),
  note: z.string().optional(),
  url: z.string().trim().optional(),
  targetId: z.string().optional(),
  targetName: z.string().optional(),
  captures: z.array(z.object({ screenshotDataUrl: z.string().min(1) })).min(1),
  pins: z.array(pin).default([]),
});

export type DesktopSubmission = z.input<typeof submission>;
export type DesktopPlacement = Omit<z.infer<typeof pin>, 'number' | 'note'>;

export function parseDesktop(value: DesktopSubmission) {
  const input = submission.parse(value);
  const numbers = new Set<number>();
  const captures = input.captures.map(image => ({ ...image, pinNumbers: [] as number[] }));
  const pins = input.pins.map(({ captureIndex = 0, ...item }) => {
    if (!captures[captureIndex]) throw new Error('captureIndex must reference a screenshot (starting at 0)');
    if (numbers.has(item.number)) throw new Error('Pin numbers must be unique within a batch');
    numbers.add(item.number);
    captures[captureIndex].pinNumbers.push(item.number);
    return { ...item, captureIndex };
  });
  return {
    ...input,
    ...(input.batchNote === undefined && input.note !== undefined ? { batchNote: input.note } : {}),
    captures,
    pins,
    url: input.url || 'desktop://' + encodeURIComponent(input.appName || 'mac'),
    title: input.windowTitle || input.appName || 'Mac',
  };
}

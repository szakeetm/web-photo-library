import { describe, expect, it } from 'vitest';
import { clampPan, fitted, pinch, zoomAt } from './zoom';

const vw = 1000, vh = 800;
const fit = fitted({ w: 4000, h: 3000 }, vw, vh); // 1000 × 750, letterboxed

describe('viewer zoom', () => {
	it('fits a picture into the viewport', () => {
		expect(fit).toEqual({ x: 0, y: 25, w: 1000, h: 750 });
	});

	it('keeps the point under the cursor in place', () => {
		const v = zoomAt({ scale: 1, tx: 0, ty: 0 }, 2, 750, 400, fit, vw, vh);
		expect(v.scale).toBe(2);
		// the point 250 px right of centre stays 250 px right of centre: (250 - tx) / 2 = 250 - 250 / 2…
		expect(v.tx).toBe(-250);
		expect(zoomAt(v, 1, 0, 0, fit, vw, vh)).toEqual({ scale: 1, tx: 0, ty: 0 });
	});

	it("never pans past the picture's edges, and centres an axis it doesn't fill", () => {
		expect(clampPan({ scale: 2, tx: 5000, ty: 5000 }, fit, vw, vh)).toEqual({ scale: 2, tx: 500, ty: 350 });
		const v = clampPan({ scale: 1, tx: 40, ty: -40 }, fit, vw, vh);
		expect([v.tx + 0, v.ty + 0]).toEqual([0, 0]); // (+0 or -0)
	});

	it('clamps zoom between 1× and 6×', () => {
		expect(zoomAt({ scale: 1, tx: 0, ty: 0 }, 20, 500, 400, fit, vw, vh).scale).toBe(6);
		expect(pinch({ scale: 2, tx: 0, ty: 0, cx: 500, cy: 400, dist: 100 }, { x: 500, y: 400 }, 10, fit, vw, vh).scale).toBe(1);
	});
});

// Zoom and pan maths of the viewer and the editor (their pointer handlers keep the gesture state).
// A picture is fitted into the viewport, then scaled by `scale` (1–`max`, 6 by default) about the
// viewport's centre and moved by (tx, ty).

export const MAX_ZOOM = 6;

export type View = { scale: number; tx: number; ty: number };
export type Size = { w: number; h: number };

/** Where a picture of size `img` sits when fitted into a `vw` × `vh` viewport. */
export function fitted(img: Size, vw: number, vh: number): { x: number; y: number; w: number; h: number } {
	const s = Math.min(vw / img.w, vh / img.h);
	const w = img.w * s;
	const h = img.h * s;
	return { x: (vw - w) / 2, y: (vh - h) / 2, w, h };
}

/** The pan kept within the picture: it can't be dragged past its edges, and is centred along an axis it doesn't fill. */
export function clampPan(v: View, fit: Size, vw: number, vh: number): View {
	const maxX = Math.max(0, (fit.w * v.scale - vw) / 2);
	const maxY = Math.max(0, (fit.h * v.scale - vh) / 2);
	return { scale: v.scale, tx: Math.max(-maxX, Math.min(maxX, v.tx)), ty: Math.max(-maxY, Math.min(maxY, v.ty)) };
}

/** Zoom to `next` (clamped to 1–max) keeping the screen point (px, py) where it is. */
export function zoomAt(v: View, next: number, px: number, py: number, fit: Size, vw: number, vh: number, max = MAX_ZOOM): View {
	next = Math.max(1, Math.min(max, next));
	if (next === 1) return { scale: 1, tx: 0, ty: 0 };
	const ox = px - vw / 2;
	const oy = py - vh / 2;
	return clampPan({ scale: next, tx: ox - ((ox - v.tx) * next) / v.scale, ty: oy - ((oy - v.ty) * next) / v.scale }, fit, vw, vh);
}

/** A two-finger pinch: `start` is the view and the fingers' centre and distance when it began. */
export function pinch(
	start: View & { cx: number; cy: number; dist: number },
	center: { x: number; y: number },
	dist: number,
	fit: Size,
	vw: number,
	vh: number,
	max = MAX_ZOOM
): View {
	const next = Math.max(1, Math.min(max, (start.scale * dist) / start.dist));
	const ox = start.cx - vw / 2;
	const oy = start.cy - vh / 2;
	return clampPan(
		{
			scale: next,
			tx: ox - ((ox - start.tx) * next) / start.scale + (center.x - start.cx),
			ty: oy - ((oy - start.ty) * next) / start.scale + (center.y - start.cy)
		},
		fit,
		vw,
		vh
	);
}

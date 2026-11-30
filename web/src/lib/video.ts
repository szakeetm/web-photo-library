/** "m:ss" (or "h:mm:ss" from an hour up); fractions of a second are dropped. */
export function formatDuration(seconds: number): string {
	const total = Math.max(0, Math.floor(seconds));
	const h = Math.floor(total / 3600);
	const m = Math.floor((total % 3600) / 60);
	const s = String(total % 60).padStart(2, '0');
	return h > 0 ? `${h}:${String(m).padStart(2, '0')}:${s}` : `${m}:${s}`;
}

/** Large, range-requested media the service worker must leave to the browser (never stored, never wrapped). */
export function isStreamedMedia(pathname: string): boolean {
	return /^\/api\/assets\/[^/]+\/(video|motion|original)$/.test(pathname);
}

/** Display name of a probed codec ("h264" → "H.264"). */
export function codecLabel(codec: string): string {
	const names: Record<string, string> = {
		h264: 'H.264', hevc: 'HEVC', vp8: 'VP8', vp9: 'VP9', av1: 'AV1', mpeg4: 'MPEG-4', mp4v: 'MPEG-4', prores: 'ProRes',
		h263: 'H.263', jpeg: 'MJPEG', mjpeg: 'MJPEG', dmb1: 'MJPEG (OpenDML)'
	};
	return names[codec.toLowerCase()] ?? codec.toUpperCase();
}

/** The total length from a `Content-Range: bytes 0-0/12345` header; null when absent or unknown ("*"). */
export function contentRangeTotal(header: string | null): number | null {
	const m = header?.match(/\/(\d+)\s*$/);
	return m ? Number(m[1]) : null;
}

export { formatBytes } from './format';

// The viewer's full-resolution original: downloaded and decoded off-screen while the zoomed preview
// stays up, and only handed over once decoded, so painting it can't stall zooming (a 48 MP photo takes
// a while).
import { api, originalUrl } from './api';

/** fetching: the Mac is getting the original from an rclone remote (`remote`) before it can send it;
 *  loading: the original is coming from the Mac to this device; decoding: it is here. */
export type OriginalStatus = { phase: 'fetching' | 'loading' | 'decoding'; received: number; total: number; remote?: string };

/** Starts loading the original of `id`. `onStatus` hears the progress (null once done or given up:
 *  the preview stays); `onReady` gets a blob URL of the decoded image. `stop()` cancels, and frees the
 *  URL a moment later (after the <img> using it is gone). */
export function loadOriginal(id: string, onStatus: (s: OriginalStatus | null) => void, onReady: (url: string) => void) {
	const ctl = new AbortController();
	let url: string | null = null;
	let stopped = false;
	onStatus({ phase: 'loading', received: 0, total: 0 });
	(async () => {
		// on a remote source, the Mac first fetches the original (seconds to minutes): say so
		const where = await api.originalWhere(id, ctl.signal);
		if (where && !where.onMac && !stopped) onStatus({ phase: 'fetching', received: 0, total: 0, remote: where.remote ?? undefined });
		const res = await fetch(originalUrl(id), { signal: ctl.signal });
		if (!stopped) onStatus({ phase: 'loading', received: 0, total: Number(res.headers.get('content-length')) || 0 });
		if (!res.ok || !res.body) throw new Error(`HTTP ${res.status}`);
		const total = Number(res.headers.get('content-length')) || 0;
		const reader = res.body.getReader();
		const chunks: Uint8Array[] = [];
		let received = 0;
		let shown = 0;
		for (;;) {
			const { done, value } = await reader.read();
			if (done) break;
			chunks.push(value);
			received += value.length;
			// a few updates per MB are plenty
			if (received - shown > 256 * 1024) {
				shown = received;
				onStatus({ phase: 'loading', received, total });
			}
		}
		if (stopped) return;
		url = URL.createObjectURL(new Blob(chunks as BlobPart[], { type: res.headers.get('content-type') ?? '' }));
		onStatus({ phase: 'decoding', received, total });
		const img = new Image();
		img.decoding = 'async';
		img.src = url;
		await img.decode();
		if (stopped) return;
		onReady(url);
		onStatus(null);
	})().catch(() => {
		if (!stopped) onStatus(null); // keep the preview
	});
	return {
		stop() {
			stopped = true;
			ctl.abort();
			const u = url;
			if (u) setTimeout(() => URL.revokeObjectURL(u), 1000);
		}
	};
}

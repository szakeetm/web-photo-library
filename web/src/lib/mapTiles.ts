// The maps' files (styles, tiles, fonts, icons) for the service worker: what this device has is shown at
// once and refreshed behind it when old, so a map doesn't wait for a bad connection.

/** When a stored file was fetched (ms), on the stored copy. */
const KEPT = 'x-kept';
const DAY = 86_400_000;
/** Tiles, fonts and icons older than this are fetched again, after the stored one was shown. */
const TILE_AGE = 7 * DAY;
/** A style or tile list newer than this is used as it is. */
const DOC_AGE = DAY;
/** An older one waits this long for the server's: it names the tiles' current address, and tiles under
 *  one that is long gone can't be fetched. */
const DOC_WAIT_MS = 2000;

/** The key a file is stored under: its address without the build a tile belongs to
 *  (/planet/20261220_080001_pt/7/66/45.pbf). A new build comes out every few days, and with it every
 *  tile stored so far would be out of reach. */
export function tileKey(url: string): string {
	return url.replace(/\/\d{8}_\d{6}[^/]*(?=\/\d+\/\d+\/\d+)/, '');
}

/** A style or a list of tiles (these name other addresses), not a tile, font or icon. */
export function isMapDocument(url: string): boolean {
	const path = new URL(url).pathname;
	return !/\/\d+\/\d+\/\d+(@\dx)?(\.\w+)?$/.test(path) && !/\/(fonts?|glyphs|sprites?)\b/.test(path) && !/\.(pbf|png|jpe?g|webp)$/.test(path);
}

export interface TileStore {
	match(key: string): Promise<Response | undefined>;
	put(key: string, res: Response): Promise<void>;
}

/** Answers a map request. `later` keeps the worker alive for work that goes on after the answer. */
export async function mapFile(request: Request, store: TileStore, fetcher: (r: Request) => Promise<Response>, later: (p: Promise<unknown>) => void): Promise<Response> {
	const key = tileKey(request.url);
	// (copies stored by earlier versions are under their full address)
	const hit = (await store.match(key).catch(() => undefined)) ?? (key === request.url ? undefined : await store.match(request.url).catch(() => undefined));

	const load = async () => {
		const res = await fetcher(request);
		if (res.ok) {
			const copy = res.clone();
			later(
				copy
					.blob()
					.then((body) =>
						store.put(key, new Response(body, { headers: { 'content-type': copy.headers.get('content-type') ?? body.type, [KEPT]: String(Date.now()) } }))
					)
					.catch(() => {}) // a file that can't be kept (storage full) is still a file
			);
		}
		return res;
	};
	if (!hit) return load().catch(() => new Response(null, { status: 504, statusText: 'Offline' }));

	const age = Date.now() - (Number(hit.headers.get(KEPT)) || 0);
	const doc = isMapDocument(request.url);
	if (age < (doc ? DOC_AGE : TILE_AGE)) return hit;
	const fresh = load().then(
		(res) => (res.ok ? res : null),
		() => null
	);
	later(fresh);
	if (!doc) return hit;
	return (await Promise.race([fresh, new Promise<null>((r) => setTimeout(() => r(null), DOC_WAIT_MS))])) ?? hit;
}

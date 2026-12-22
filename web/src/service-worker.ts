/// <reference types="@sveltejs/kit" />
/// <reference no-default-lib="true"/>
/// <reference lib="esnext" />
/// <reference lib="webworker" />
// Offline support: the app shell is precached so the app launches without a network; thumbnails and
// previews are cached as they are viewed (and by downloaded albums). Everything else under /api goes
// to the network. A new worker waits until the app's "Update now" activates it.
import { immutable, assets } from '$app/manifest';
import { version } from '$app/env';
import { LEGACY_IMAGE_CACHE, imageKey, isCacheableImage, cachedImage, storeImage, touchImages, evictToLimit, getLimit } from '#lib/imageCache.ts';
import { mapFile } from '#lib/mapTiles.ts';
import { isStreamedMedia } from '#lib/video.ts';
import { db } from '#lib/db.ts';

const sw = self as unknown as ServiceWorkerGlobalScope;
const SHELL = `shell-${version}`;
const SHELL_FILES = ['/', ...immutable.map((f) => `/${f.path}`), ...assets.map((f) => `/${f.path}`)];
const shellSet = new Set(SHELL_FILES);
/** Map tiles/styles/fonts already seen stay available offline (capped). */
const TILES = 'tiles-v1';
// the map styles offered in Settings → Map (a custom style's tiles aren't kept offline)
const TILE_HOSTS = [
	'tiles.openfreemap.org',
	'tiles.versatiles.org',
	'basemaps.cartocdn.com',
	'tiles.basemaps.cartocdn.com',
	...['a', 'b', 'c', 'd'].map((x) => `tiles-${x}.basemaps.cartocdn.com`)
];
const MAX_TILES = 4000;

sw.addEventListener('install', (event) => {
	event.waitUntil(caches.open(SHELL).then((c) => c.addAll(SHELL_FILES)));
});

sw.addEventListener('activate', (event) => {
	event.waitUntil(
		(async () => {
			for (const key of await caches.keys()) {
				if (key.startsWith('shell-') && key !== SHELL) await caches.delete(key);
				// images are kept in IndexedDB now (see imageCache.ts)
				if (key === LEGACY_IMAGE_CACHE) await caches.delete(key);
			}
			await sw.clients.claim();
		})()
	);
});

// Local mode (the app runs on the server's Mac): images come straight from the server's disk, so
// none are cached here. The page sends changes; the last value is kept in IndexedDB for restarts.
let localMode = false;
db()
	.then((d) => d.get('meta', 'localMode'))
	.then((v) => (localMode = v === true))
	.catch(() => {});

/** Puts back any app shell file that is missing from the cache (storage cleared under pressure, an
 *  interrupted write), so the next launch without a network still opens. */
async function ensureShell() {
	const cache = await caches.open(SHELL);
	const have = new Set((await cache.keys()).map((r) => new URL(r.url).pathname));
	const missing = SHELL_FILES.filter((f) => !have.has(f));
	if (missing.length) await cache.addAll(missing);
}

sw.addEventListener('message', (event) => {
	if (event.data === 'skipWaiting') sw.skipWaiting();
	else if (event.data === 'ensureShell') event.waitUntil(ensureShell().catch(() => {}));
	else if (event.data?.type === 'localMode') localMode = event.data.on === true;
});

// Last-access updates are batched: grids request hundreds of thumbnails at once.
const touched = new Set<string>();
let flushTimer: ReturnType<typeof setTimeout> | undefined;
function touch(key: string) {
	touched.add(key);
	flushTimer ??= setTimeout(() => {
		flushTimer = undefined;
		const keys = [...touched];
		touched.clear();
		touchImages(keys).catch(() => {});
	}, 2000);
}

// Browsing fills the cache: trim it to the limit a few seconds after images stop arriving.
let trimTimer: ReturnType<typeof setTimeout> | undefined;
function scheduleTrim() {
	clearTimeout(trimTimer);
	trimTimer = setTimeout(() => {
		getLimit()
			.then(evictToLimit)
			.catch(() => {});
	}, 5000);
}

async function image(request: Request, event: FetchEvent): Promise<Response> {
	const key = imageKey(request.url);
	const hit = await cachedImage(key).catch(() => null);
	if (hit) {
		touch(key);
		return hit;
	}
	try {
		const res = await fetch(request);
		if (res.ok) {
			// Answered at once (the page gets bytes as they arrive); the copy is stored once it's all
			// here, and waitUntil keeps the worker alive for that (iOS stops idle workers quickly).
			const type = res.headers.get('content-type') ?? '';
			event.waitUntil(
				res
					.clone()
					.blob()
					.then((body) => storeImage(key, body.type ? body : new Blob([body], { type })))
					.then(scheduleTrim, () => {})
			);
		}
		return res;
	} catch {
		return new Response(null, { status: 504, statusText: 'Offline' });
	}
}

/** Shown instead of the browser's error page when the app can't be opened at all. */
const OFFLINE_PAGE = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Photos</title><style>body{font:17px -apple-system,system-ui,sans-serif;display:grid;place-items:center;min-height:90vh;margin:0;padding:0 24px;text-align:center;color:#6e6e73}
@media(prefers-color-scheme:dark){body{background:#000;color:#98989d}}button{font:inherit;margin-top:16px;padding:8px 20px;border-radius:999px;border:0;background:#0071e3;color:#fff}</style>
<div><p>Photos isn't stored on this device right now, so it needs the server once to open.</p><p>Connect and try again.</p><button onclick="location.reload()">Try again</button></div>`;

/** Pages: the cached shell at once (the app opens without waiting for the server; a new build is
 *  noticed by the app's sync check and installed by "Update now"). If the stored copy is gone (iOS
 *  can clear it), the network, which also stores it again; failing that, a page that says so. */
async function navigate(request: Request): Promise<Response> {
	const cached = await (await caches.open(SHELL)).match('/');
	if (cached) return cached;
	try {
		const res = await fetch(request);
		ensureShell().catch(() => {});
		return res;
	} catch {
		return new Response(OFFLINE_PAGE, { status: 503, headers: { 'content-type': 'text/html; charset=utf-8' } });
	}
}

/** A file of the app shell (scripts, styles, icons): the cached copy, else the network. */
async function shellFile(request: Request): Promise<Response> {
	const hit = await (await caches.open(SHELL)).match(request);
	return hit ?? fetch(request);
}

let tileWrites = 0;
/** Map files: this device's copy at once, refreshed behind it when old (see mapTiles.ts). */
async function tile(request: Request, event: FetchEvent): Promise<Response> {
	const cache = await caches.open(TILES);
	const store = {
		match: (key: string) => cache.match(key),
		put: async (key: string, res: Response) => {
			await cache.put(key, res);
			// trim now and then: oldest entries first (Cache Storage keeps insertion order). Counted
			// from 1 so a worker that is stopped before 200 writes (iOS) still trims.
			if (tileWrites++ % 200 === 0) {
				const keys = await cache.keys();
				for (const k of keys.slice(0, Math.max(0, keys.length - MAX_TILES))) await cache.delete(k);
			}
		}
	};
	return mapFile(request, store, (r) => fetch(r), (p) => event.waitUntil(p));
}

sw.addEventListener('fetch', (event) => {
	const { request } = event;
	if (request.method !== 'GET') return;
	const url = new URL(request.url);
	if (isStreamedMedia(url.pathname)) return;
	if (TILE_HOSTS.includes(url.hostname)) {
		event.respondWith(tile(request, event));
		return;
	}
	if (url.origin !== sw.location.origin) return;

	if (request.mode === 'navigate') {
		// An API URL opened as a page (an export link in a new tab) is that file, not the app.
		if (url.pathname.startsWith('/api/')) return;
		event.respondWith(navigate(request));
	} else if (isCacheableImage(url.pathname)) {
		// Downloads made by the page manage the cache themselves.
		if (request.headers.has('X-Client-Cache') || localMode) return;
		event.respondWith(image(request, event));
	} else if (shellSet.has(url.pathname) && url.pathname !== '/') {
		// From the shell's own cache: caches.match() would search the older caches first (tens of
		// thousands of thumbnails), which on a cold launch on iOS kept the app black for seconds.
		event.respondWith(shellFile(request));
	}
	// Everything else (API, version.json) goes straight to the network.
});

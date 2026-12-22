// Device image cache, in an IndexedDB database of its own (imagesDb): the bytes in `blobs`, the
// bookkeeping (size, last access, pins) in `images`. Used by both the service worker (caching what the app views) and the page (downloads,
// eviction). Not Cache Storage: WebKit loads the index of every cache before answering the first
// lookup, so with tens of thousands of thumbnails a cold launch stayed black for many seconds.
import type { IDBPTransaction } from 'idb';
import { db, imagesDb, type ImageEntry, type ImagesSchema } from './db';
import { serverDown } from './http';

/** Where image bytes were kept before (Cache Storage): deleted by the service worker. */
export const LEGACY_IMAGE_CACHE = 'images-v1';
/** Size limits offered (decimal, as sizes are shown everywhere). */
export const CACHE_LIMIT_CHOICES = [0.5, 1, 2, 5, 10, 20].map((gb) => gb * 1e9);
export const DEFAULT_LIMIT = 2e9;

/** Thumbnails and previews are cacheable; originals and exports are not. */
export function isCacheableImage(pathname: string) {
	return pathname.startsWith('/api/thumb/') || pathname.startsWith('/api/preview/') || /^\/api\/faces\/\d+\/thumb$/.test(pathname);
}

/** Index key for a request URL: path + query, origin dropped. */
export function imageKey(url: string | URL) {
	const u = typeof url === 'string' ? new URL(url, 'http://x') : url;
	return u.pathname + u.search;
}

/** The server is still preparing this file (a video being converted): try again later. */
export class NotReadyError extends Error {
	constructor() {
		super('Not ready yet.');
	}
}

/** The server couldn't be reached (as opposed to refusing one photo). */
export class NetworkError extends Error {
	constructor() {
		super('The server is unreachable.');
	}
}

export type CacheKind = 'thumb' | 'preview' | 'clip' | 'video';
export const kindOf = (key: string): CacheKind =>
	key.startsWith('/api/thumb/') || key.startsWith('/api/faces/')
		? 'thumb'
		: key.endsWith('/motion')
			? 'clip'
			: /^\/api\/assets\/[^/]+\/video(\?|$)/.test(key)
				? 'video'
				: 'preview';

/** Bytes per kind, kept up to date with every change so checking the limit needs no full read. */
export type CacheTotals = Record<CacheKind, number>;
const TOTALS = 'cacheTotals';
/** The pinned part of TOTALS: eviction can't drop those, so it plans against the rest. */
const PINNED = 'cachePinned';
const zero = (): CacheTotals => ({ thumb: 0, preview: 0, clip: 0, video: 0 });
interface Totals {
	all: CacheTotals;
	pinned: CacheTotals;
}

type ImagesTx = IDBPTransaction<ImagesSchema, ('images' | 'meta' | 'blobs')[], 'readwrite'>;
/** The stored totals; read them before changing entries in the same transaction. */
async function loadTotals(tx: ImagesTx): Promise<Totals> {
	const meta = tx.objectStore('meta');
	const all = (await meta.get(TOTALS)) as CacheTotals | undefined;
	const pinned = (await meta.get(PINNED)) as CacheTotals | undefined;
	// (stored before videos were kept: their total starts at 0)
	return all && pinned ? { all: { ...zero(), ...all }, pinned: { ...zero(), ...pinned } } : await countTotals(tx);
}

/** Applies entry changes (before → after; undefined when absent) to the totals and stores them. */
async function saveTotals(tx: ImagesTx, t: Totals, changes: [ImageEntry | undefined, ImageEntry | undefined][] = []) {
	for (const [before, after] of changes) {
		const delta = { all: zero(), pinned: zero() };
		for (const [e, sign] of [[before, -1], [after, 1]] as const) {
			if (!e) continue;
			delta.all[kindOf(e.url)] += sign * e.bytes;
			if (e.pins.length) delta.pinned[kindOf(e.url)] += sign * e.bytes;
		}
		for (const which of ['all', 'pinned'] as const)
			for (const k of Object.keys(delta[which]) as CacheKind[]) t[which][k] = Math.max(0, t[which][k] + delta[which][k]);
	}
	await tx.objectStore('meta').put(t.all, TOTALS);
	await tx.objectStore('meta').put(t.pinned, PINNED);
}

/** Totals from scratch (first use after an update): one full read. */
async function countTotals(tx: ImagesTx): Promise<Totals> {
	const t = { all: zero(), pinned: zero() };
	for (const e of await tx.objectStore('images').getAll()) {
		t.all[kindOf(e.url)] += e.bytes;
		if (e.pins.length) t.pinned[kindOf(e.url)] += e.bytes;
	}
	return t;
}

async function storedTotals(): Promise<Totals> {
	const d = await imagesDb();
	const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
	const t = await loadTotals(tx);
	await saveTotals(tx, t);
	await tx.done;
	return t;
}

export async function cacheTotals(): Promise<CacheTotals> {
	return (await storedTotals()).all;
}

/** Keeps an image on the device (keeps existing pins). */
export async function storeImage(key: string, blob: Blob, pin?: number) {
	await recordImage(key, blob.size, pin, blob);
}

/** The cached image as a response, or null (doesn't mark it as used). */
export async function cachedImage(key: string): Promise<Response | null> {
	const blob = await (await imagesDb()).get('blobs', key);
	return blob ? new Response(blob, { headers: { 'content-type': blob.type } }) : null;
}

/** Records a cached image, with its bytes when given (keeps existing pins). */
export async function recordImage(key: string, bytes: number, pin?: number, blob?: Blob) {
	const d = await imagesDb();
	const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
	const store = tx.objectStore('images');
	if (blob) await tx.objectStore('blobs').put(blob, key);
	const totals = await loadTotals(tx);
	const prev = await store.get(key);
	const pins = new Set(prev?.pins ?? []);
	if (pin != null) pins.add(pin);
	const next = { url: key, bytes, lastAccess: Date.now(), pins: [...pins] };
	await store.put(next);
	await saveTotals(tx, totals, [[prev, next]]);
	await tx.done;
}

/** Marks images as just used. */
export async function touchImages(keys: Iterable<string>) {
	const d = await imagesDb();
	const tx = d.transaction('images', 'readwrite');
	const now = Date.now();
	for (const key of keys) {
		const e = await tx.store.get(key);
		if (e) tx.store.put({ ...e, lastAccess: now });
	}
	await tx.done;
}

/**
 * Fetches `key` into the cache (unless already there) and pins it to `albumId`.
 * Returns the image's size, or throws when the network fails.
 */
export async function cacheAndPin(key: string, albumId: number, url = key): Promise<number> {
	const bytes = await pinExisting(key, albumId);
	if (bytes != null) return bytes;
	let res: Response;
	try {
		res = await fetch(url, { headers: { 'X-Client-Cache': 'pin' } });
	} catch {
		throw new NetworkError();
	}
	if (serverDown(res)) throw new NetworkError();
	// a video the server is still converting for this device (that request queued it)
	if (res.status === 202) {
		res.body?.cancel();
		throw new NotReadyError();
	}
	if (!res.ok) throw Object.assign(new Error(`HTTP ${res.status}`), { status: res.status });
	const body = await res.blob();
	const blob = body.type ? body : new Blob([body], { type: res.headers.get('content-type') ?? '' });
	await storeImage(key, blob, albumId);
	return blob.size;
}

/** Pins `key` if its bytes are cached, and returns its size; one transaction, so an eviction can't
 *  drop the bytes between the check and the pin. */
async function pinExisting(key: string, albumId: number): Promise<number | null> {
	const d = await imagesDb();
	const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
	const store = tx.objectStore('images');
	const existing = await store.get(key);
	if (!existing || (await tx.objectStore('blobs').getKey(key)) == null) {
		await tx.done;
		return null;
	}
	if (!existing.pins.includes(albumId)) {
		const totals = await loadTotals(tx);
		const next = { ...existing, pins: [...existing.pins, albumId] };
		await store.put(next);
		await saveTotals(tx, totals, [[existing, next]]);
	}
	await tx.done;
	return existing.bytes;
}

/** The images a download holds, with their sizes. One read that locks nothing: while a write to these
 *  stores runs, no thumbnail can be read (walking them all in one kept a launch blurred for seconds). */
export async function pinnedBy(albumId: number): Promise<Map<string, number>> {
	const all = await (await imagesDb()).getAll('images');
	return new Map(all.filter((e) => e.pins.includes(albumId)).map((e) => [e.url, e.bytes]));
}

/** Removes `albumId` from these images; returns the ones it was removed from. */
export async function unpin(albumId: number, keys: string[]): Promise<string[]> {
	const out: string[] = [];
	const d = await imagesDb();
	// in batches, so thumbnails can be read in between
	for (let i = 0; i < keys.length; i += 200) {
		const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
		const store = tx.objectStore('images');
		const totals = await loadTotals(tx);
		const changes: [ImageEntry, ImageEntry][] = [];
		for (const e of await Promise.all(keys.slice(i, i + 200).map((k) => store.get(k)))) {
			if (!e?.pins.includes(albumId)) continue;
			const next = { ...e, pins: e.pins.filter((p) => p !== albumId) };
			store.put(next);
			changes.push([e, next]);
			out.push(e.url);
		}
		await saveTotals(tx, totals, changes);
		await tx.done;
	}
	return out;
}

/** Removes `albumId` from every image; returns the keys it was removed from. */
export async function releasePins(albumId: number): Promise<string[]> {
	return unpin(albumId, [...(await pinnedBy(albumId)).keys()]);
}

// Eviction budgets, as parts of the limit. Live Photo clips may use at most CLIP_SHARE (a few clips
// mustn't push out thousands of thumbnails); thumbnails, which make scrolling fast, are only evicted
// once previews and clips are gone or thumbnails use more than THUMB_SHARE. Trimming goes a little
// below the limit (SLACK) so it doesn't run again on every new image.
// Downloads (pinned) count toward the limit but can't be evicted, so the rest gets what they leave,
// and at least BROWSE_SHARE of the limit: with downloads above the limit, browsing still has a cache.
const CLIP_SHARE = 0.15;
const THUMB_SHARE = 0.5;
const SLACK = 0.9;
const BROWSE_SHARE = 0.2;

/** Decides, entry by entry from the least recently used, what to drop to fit `limit`. */
export class EvictionPlan {
	private clipNeed: number;
	private need: number;
	private thumbs: number;
	readonly protectedThumbs: number;
	constructor(totals: CacheTotals, limit: number, pinned: CacheTotals = zero()) {
		const sum = (t: CacheTotals) => t.thumb + t.preview + t.clip + t.video;
		const budget = Math.max(limit - sum(pinned), BROWSE_SHARE * limit);
		const clips = totals.clip - pinned.clip;
		const total = sum(totals) - sum(pinned);
		this.clipNeed = clips > CLIP_SHARE * budget ? clips - CLIP_SHARE * SLACK * budget : 0;
		this.need = total > budget ? total - SLACK * budget : 0;
		this.thumbs = totals.thumb - pinned.thumb;
		this.protectedThumbs = THUMB_SHARE * budget;
	}
	get done() {
		return this.clipNeed <= 0 && this.need <= 0;
	}
	/** Whether to drop this entry; `thumbsToo` lifts the thumbnail protection (second pass). */
	take(e: ImageEntry, thumbsToo = false): boolean {
		if (e.pins.length) return false;
		const kind = kindOf(e.url);
		const drop =
			(kind === 'clip' && this.clipNeed > 0) ||
			(this.need > 0 && (kind !== 'thumb' || thumbsToo || this.thumbs > this.protectedThumbs));
		if (!drop) return false;
		this.need -= e.bytes;
		if (kind === 'clip') this.clipNeed -= e.bytes;
		if (kind === 'thumb') this.thumbs -= e.bytes;
		return true;
	}
	/** Something is still over budget after a pass that kept thumbnails. */
	get needsThumbs() {
		return this.need > 0;
	}
}

/** Which entries to drop to fit `limit` (pure version of evictToLimit, for tests). */
export function chooseEvictions(entries: ImageEntry[], limit: number): string[] {
	const totals = zero();
	const pinned = zero();
	for (const e of entries) {
		totals[kindOf(e.url)] += e.bytes;
		if (e.pins.length) pinned[kindOf(e.url)] += e.bytes;
	}
	const plan = new EvictionPlan(totals, limit, pinned);
	const lru = entries.slice().sort((a, b) => a.lastAccess - b.lastAccess);
	const out = new Set<string>();
	for (const e of lru) {
		if (plan.done) break;
		if (plan.take(e)) out.add(e.url);
	}
	for (const e of lru) {
		if (!plan.needsThumbs) break;
		if (!out.has(e.url) && plan.take(e, true)) out.add(e.url);
	}
	return [...out];
}

/** Deletes unpinned entries among `keys` (pins are re-checked: an album may have pinned one meanwhile). */
async function deleteEntries(keys: string[]) {
	if (!keys.length) return;
	const d = await imagesDb();
	const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
	const store = tx.objectStore('images');
	const blobs = tx.objectStore('blobs');
	const totals = await loadTotals(tx);
	const changes: [ImageEntry, undefined][] = [];
	for (const k of keys) {
		const e = await store.get(k);
		if (e && e.pins.length === 0) {
			store.delete(k);
			blobs.delete(k);
			changes.push([e, undefined]);
		}
	}
	await saveTotals(tx, totals, changes);
	await tx.done;
}

/** Trims the cache to `limit`: O(1) when under it, else walks entries from the least recently used. */
export async function evictToLimit(limit: number) {
	const t = await storedTotals();
	const plan = new EvictionPlan(t.all, limit, t.pinned);
	if (plan.done) return 0;
	const d = await imagesDb();
	const victims = new Set<string>();
	for (const thumbsToo of [false, true]) {
		if (thumbsToo ? !plan.needsThumbs : plan.done) continue;
		let cursor = await d.transaction('images').store.index('lastAccess').openCursor();
		while (cursor && !(thumbsToo ? !plan.needsThumbs : plan.done)) {
			if (!victims.has(cursor.value.url) && plan.take(cursor.value, thumbsToo)) victims.add(cursor.value.url);
			cursor = await cursor.continue();
		}
	}
	// in batches, so other cache users aren't blocked for long
	const list = [...victims];
	for (let i = 0; i < list.length; i += 500) await deleteEntries(list.slice(i, i + 500));
	return list.length;
}

// ---- Live Photo motion clips ----------------------------------------------------------------------
// Kept in the same cache, under the same size limit and eviction, as thumbnails and previews. Fetched
// only when the user holds a Live Photo (LiveOverlay), so replays and offline plays need no network.

/** Cache key of a Live Photo's motion clip (asset ids are content hashes, so it never goes stale). */
export const motionKey = (id: string) => `/api/assets/${id}/motion`;

/** Whether the clip is cached (doesn't read it). */
export async function hasClip(key: string): Promise<boolean> {
	return (await (await imagesDb()).getKey('blobs', key)) != null;
}

/** The cached clip, or null (marks it as just used). */
export async function cachedClip(key: string): Promise<Blob | null> {
	const blob = await (await imagesDb()).get('blobs', key);
	if (!blob) return null;
	touchImages([key]).catch(() => {});
	return blob;
}

/** Keeps a downloaded clip on the device, then trims the cache to its limit. */
export async function storeClip(key: string, blob: Blob) {
	await storeImage(key, blob.type ? blob : new Blob([blob], { type: 'video/quicktime' }));
	await evictToLimit(await getLimit());
}

export interface CacheUsage {
	total: number;
	thumbs: number;
	previews: number;
	/** Live Photo motion clips */
	clips: number;
	/** videos kept for offline playback */
	videos: number;
	pinned: number;
	count: number;
	byAlbum: Map<number, number>;
}

export function summarize(entries: ImageEntry[]): CacheUsage {
	const u: CacheUsage = { total: 0, thumbs: 0, previews: 0, clips: 0, videos: 0, pinned: 0, count: entries.length, byAlbum: new Map() };
	for (const e of entries) {
		u.total += e.bytes;
		// the same kinds eviction uses (face crops count as thumbnails)
		const kind = kindOf(e.url);
		if (kind === 'thumb') u.thumbs += e.bytes;
		else if (kind === 'clip') u.clips += e.bytes;
		else if (kind === 'video') u.videos += e.bytes;
		else u.previews += e.bytes;
		if (e.pins.length) u.pinned += e.bytes;
		for (const p of e.pins) u.byAlbum.set(p, (u.byAlbum.get(p) ?? 0) + e.bytes);
	}
	return u;
}

export async function usage(): Promise<CacheUsage> {
	return summarize(await (await imagesDb()).getAll('images'));
}

/** Keys of the images some download (album or folder) holds. */
export async function pinnedKeys(): Promise<string[]> {
	return (await (await imagesDb()).getAll('images')).filter((e) => e.pins.length > 0).map((e) => e.url);
}

/** Deletes these images unless a download still holds them. */
export async function deleteImages(keys: string[]) {
	for (let i = 0; i < keys.length; i += 500) await deleteEntries(keys.slice(i, i + 500));
}

/** Empties the cache; with `keepPinned`, downloaded albums stay. */
export async function clearImages(keepPinned: boolean) {
	const d = await imagesDb();
	if (!keepPinned) {
		const tx = d.transaction(['images', 'meta', 'blobs'], 'readwrite');
		await tx.objectStore('images').clear();
		await tx.objectStore('blobs').clear();
		await saveTotals(tx, { all: zero(), pinned: zero() });
		await tx.done;
		return;
	}
	await deleteEntries((await d.getAll('images')).filter((e) => e.pins.length === 0).map((e) => e.url));
}

export async function getLimit(): Promise<number> {
	const stored = (await (await db()).get('meta', 'cacheLimit')) as number | undefined;
	return stored == null ? DEFAULT_LIMIT : decimalLimit(stored);
}

/** Limits were once chosen in binary units (2 GiB): the same choice in the decimal units now offered. */
export function decimalLimit(n: number): number {
	const gib = n / 1024 ** 3;
	return CACHE_LIMIT_CHOICES.includes(gib * 1e9) ? gib * 1e9 : n;
}

export async function setLimit(bytes: number) {
	await (await db()).put('meta', bytes, 'cacheLimit');
}

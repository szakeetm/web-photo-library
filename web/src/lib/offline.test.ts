import 'fake-indexeddb/auto';
import { beforeEach, describe, expect, it } from 'vitest';
import type { CatalogAsset, CatalogSnapshot } from './api';
import { blockDb, db, imagesDb, resetDbForTests } from './db';
import { blockDue, buildBlock, readBlock } from './libraryBlock';
import { cacheAndPin, cachedImage, cacheTotals, chooseEvictions, clearImages, deleteImages, evictToLimit, imageKey, isCacheableImage, pinnedBy, recordImage, releasePins, storeImage, summarize, unpin } from './imageCache';
import { catchUp, loadReplica, mergeAlbums, mergeAssets, saveDelta, saveSnapshot } from './replica';

const asset = (id: string, ev = 0, fav = false): CatalogAsset => ({
	id,
	w: 4,
	h: 3,
	t: '2024-01-01T00:00:00Z',
	tz: 0,
	fav,
	bh: null,
	ev,
	folders: [1],
	name: `${id}.jpg`
});

beforeEach(async () => {
	await resetDbForTests();
	for (const name of ['photos', 'photos-images', 'photos-block'])
		await new Promise((r) => {
			const req = indexedDB.deleteDatabase(name);
			req.onsuccess = req.onerror = r;
		});
});

describe('replica', () => {
	const snap: CatalogSnapshot = {
		format: 3,
		catalogId: 'c1',
		seq: 10,
		assets: [asset('a'), asset('b')],
		folders: [],
		albums: [{ id: 1, title: 'Trip', coverId: null, source: 'user', assetIds: ['a'] }],
		people: [{ id: 5, name: 'Anna', coverFaceId: 9, count: 1, hidden: false }],
		places: [],
		hashes: { folders: 'f', people: 'p', places: 'pl' }
	};

	it('round-trips a snapshot and ignores other formats', async () => {
		await saveSnapshot(snap);
		const r = await loadReplica(3);
		expect(r?.meta).toEqual({ format: 3, catalogId: 'c1', seq: 10, hashes: { folders: 'f', people: 'p', places: 'pl' } });
		expect(r?.assets.map((a) => a.id).sort()).toEqual(['a', 'b']);
		expect(r?.albums[0].title).toBe('Trip');
		expect(r?.people[0].name).toBe('Anna');
		expect(await loadReplica(4)).toBeNull();
	});

	it('applies deltas: upserts, deletes, lists, seq', async () => {
		await saveSnapshot(snap);
		const delta = { format: 3, catalogId: 'c1', seq: 12, reset: false, assets: [asset('a', 1), asset('c')], deleted: ['b'], albums: [], deletedAlbums: [1] };
		expect(await saveDelta(delta, mergeAlbums(snap.albums, delta), snap)).toBe(true);
		const r = await loadReplica(3);
		expect(r?.meta.seq).toBe(12);
		expect(r?.assets.map((a) => [a.id, a.ev]).sort()).toEqual([['a', 1], ['c', 0]]);
		expect(r?.albums).toEqual([]);
		expect(r?.people[0].name).toBe('Anna'); // lists left out of a delta are kept
	});

	it('a delta on top of one that was never stored is refused, and the copy catches up', async () => {
		const delta = (seq: number, assets: CatalogAsset[]) => ({ format: 3, catalogId: 'c1', seq, reset: false, assets, deleted: [], albums: [], deletedAlbums: [] });
		// nothing stored at all (the first download couldn't be saved)
		expect(await saveDelta(delta(12, [asset('c')]), [], { catalogId: 'c1', seq: 11 })).toBe(false);
		expect(await loadReplica(3)).toBeNull();
		// 10 → 11 (photo c) failed to save, 11 → 12 (photo d) comes next
		await saveSnapshot(snap);
		expect(await saveDelta(delta(12, [asset('d')]), snap.albums, { catalogId: 'c1', seq: 11 })).toBe(false);
		expect((await loadReplica(3))?.meta.seq).toBe(10);
		const asked: number[] = [];
		expect(await catchUp(async (m) => (asked.push(m.seq), delta(12, [asset('c'), asset('d')])))).toBe(true);
		expect(asked).toEqual([10]);
		const r = await loadReplica(3);
		expect(r?.meta.seq).toBe(12);
		expect(r?.assets.map((a) => a.id).sort()).toEqual(['a', 'b', 'c', 'd']);
		expect(r?.albums[0].title).toBe('Trip');
	});

	it('two tabs: an older state never replaces a newer one, and left-out lists keep their own digest', async () => {
		await saveSnapshot(snap);
		const base = { catalogId: 'c1', seq: 10 };
		const d = (seq: number, ev: number, extra = {}) => ({ format: 3, catalogId: 'c1', seq, reset: false, assets: [asset('a', ev)], deleted: [], ...extra });
		expect(await saveDelta(d(14, 2, { hashes: { folders: 'f2', people: 'p', places: 'pl' }, folders: [] }), snap.albums, base)).toBe(true);
		expect(await saveDelta(d(12, 1), snap.albums, base)).toBe(true);
		expect((await loadReplica(3))?.assets.find((a) => a.id === 'a')?.ev).toBe(2);
		expect((await loadReplica(3))?.meta.seq).toBe(14);
		// the folders are as at 10 again: left out for this tab, but the stored ones are 14's
		await saveDelta(d(16, 3, { hashes: { folders: 'f', people: 'p', places: 'pl' } }), snap.albums, base);
		expect((await loadReplica(3))?.meta).toMatchObject({ seq: 16, hashes: { folders: 'f2' } });
	});

	it('reads the photo list from the single block, with what changed since', async () => {
		await saveSnapshot(snap);
		expect(await blockDue(1)).toBe(true);
		expect(await buildBlock()).toBe(true);
		expect(await blockDue(1)).toBe(false);
		const read = async () => (await loadReplica(3))!.assets.map((a) => [a.id, a.ev]).sort();
		const meta = async () => (await loadReplica(3))!.meta;
		expect((await readBlock(await meta()))?.map((a) => a.id)).toEqual(['a', 'b']);
		const delta = (seq: number, assets: CatalogAsset[], deleted: string[] = []) =>
			saveDelta({ format: 3, catalogId: 'c1', seq, reset: false, assets, deleted, albums: [], deletedAlbums: [] }, [], { catalogId: 'c1', seq: 10 });
		await delta(12, [asset('a', 1), asset('c')], ['b']);
		await delta(13, []); // nothing about photos: the block still counts
		expect((await readBlock(await meta()))?.map((a) => [a.id, a.ev]).sort()).toEqual([['a', 1], ['c', 0]]);
		expect(await read()).toEqual([['a', 1], ['c', 0]]);
		// a write the block wasn't told of (an older app version), or another block: the records are read
		await (await db()).put('meta', { ...(await meta()), seq: 14 }, 'catalog');
		expect(await readBlock(await meta())).toBeNull();
		expect(await read()).toEqual([['a', 1], ['c', 0]]);
		await buildBlock();
		expect(await readBlock(await meta())).toHaveLength(2);
		await (await blockDb()).put('block', { id: 'other', assets: [] }, 'library');
		expect(await readBlock(await meta())).toBeNull();
		expect(await read()).toHaveLength(2);
		// a new full download makes the old block useless
		await buildBlock();
		await saveSnapshot(snap);
		expect(await readBlock(await meta())).toBeNull();
	});

	it('merges changed and deleted albums', () => {
		const al = (id: number, title: string) => ({ id, title, coverId: null, source: 'user' as const, assetIds: [] });
		const cur = [al(1, 'A'), al(2, 'B'), al(3, 'C')];
		const out = mergeAlbums(cur, { albums: [al(2, 'B2'), al(4, 'D')], deletedAlbums: [1] });
		expect(out.map((a) => a.title)).toEqual(['B2', 'C', 'D']);
		expect(mergeAlbums(cur, { albums: [], deletedAlbums: [] })).toBe(cur);
	});

	it('merges deltas in memory', () => {
		const out = mergeAssets([asset('a'), asset('b')], { assets: [asset('b', 2)], deleted: ['a'] });
		expect(out.map((a) => [a.id, a.ev])).toEqual([['b', 2]]);
		const same = [asset('a')];
		expect(mergeAssets(same, { assets: [], deleted: [] })).toBe(same);
	});
});

describe('image cache bookkeeping', () => {
	it('evicts least recently used unpinned images until under the limit', () => {
		const e = (url: string, bytes: number, lastAccess: number, pins: number[] = []) => ({ url, bytes, lastAccess, pins });
		const entries = [e('old', 40, 1), e('pinned', 50, 0, [7]), e('mid', 30, 2), e('new', 20, 3)];
		expect(chooseEvictions(entries, 200)).toEqual([]);
		expect(chooseEvictions(entries, 90)).toEqual(['old', 'mid']);
		// pinned images are never chosen, even if the limit can't be met
		expect(chooseEvictions(entries, 10)).toEqual(['old', 'mid', 'new']);
	});

	it('summarizes by kind and album', () => {
		const u = summarize([
			{ url: '/api/thumb/a?e=0&fmt=heic', bytes: 10, lastAccess: 0, pins: [1] },
			{ url: '/api/preview/a?e=0&fmt=heic', bytes: 100, lastAccess: 0, pins: [1, 2] },
			{ url: '/api/preview/b?e=0&fmt=heic', bytes: 50, lastAccess: 0, pins: [] }
		]);
		expect(u).toMatchObject({ total: 160, thumbs: 10, previews: 150, clips: 0, pinned: 110, count: 3 });
		expect([...u.byAlbum]).toEqual([[1, 110], [2, 100]]);
	});

	it('keys and cacheability', () => {
		expect(imageKey('https://mac.ts.net/api/thumb/x?e=1&fmt=jpeg')).toBe('/api/thumb/x?e=1&fmt=jpeg');
		expect(isCacheableImage('/api/preview/x')).toBe(true);
		expect(isCacheableImage('/api/assets/x/original')).toBe(false);
	});

	it('records images and releases pins except the ones still wanted', async () => {
		await recordImage('/api/thumb/a?e=0', 5, 1);
		await recordImage('/api/thumb/a?e=0', 5, 2);
		await recordImage('/api/thumb/b?e=0', 7, 1);
		await recordImage('/api/thumb/c?e=0', 9);
		expect(await unpin(1, [...(await pinnedBy(1)).keys()].filter((k) => k !== '/api/thumb/b?e=0'))).toEqual(['/api/thumb/a?e=0']);
		const all = await (await imagesDb()).getAll('images');
		const pinsOf = Object.fromEntries(all.map((e) => [e.url, e.pins]));
		expect(pinsOf).toEqual({ '/api/thumb/a?e=0': [2], '/api/thumb/b?e=0': [1], '/api/thumb/c?e=0': [] });
	});
});

describe('image bytes in IndexedDB', () => {
	it('stores, reads back, and deletes them with their entries', async () => {
		await storeImage('/api/thumb/a', new Blob(['abc'], { type: 'image/jpeg' }));
		await storeImage('/api/thumb/b', new Blob(['de'], { type: 'image/heic' }), 7);
		const hit = await cachedImage('/api/thumb/a');
		expect(hit?.headers.get('content-type')).toBe('image/jpeg');
		expect(await hit?.text()).toBe('abc');
		expect((await cacheTotals()).thumb).toBe(5);
		// a pinned one stays
		await deleteImages(['/api/thumb/a', '/api/thumb/b']);
		expect(await cachedImage('/api/thumb/a')).toBeNull();
		expect(await cachedImage('/api/thumb/b')).not.toBeNull();
		expect((await cacheTotals()).thumb).toBe(2);
		await clearImages(false);
		expect(await cachedImage('/api/thumb/b')).toBeNull();
		expect((await cacheTotals()).thumb).toBe(0);
	});

	it('upgrading from version 1 drops the old index (its bytes were in Cache Storage)', async () => {
		await resetDbForTests();
		await new Promise((r) => {
			const req = indexedDB.open('photos', 1);
			req.onupgradeneeded = () => {
				const d = req.result;
				d.createObjectStore('meta');
				d.createObjectStore('assets', { keyPath: 'id' });
				d.createObjectStore('images', { keyPath: 'url' }).createIndex('lastAccess', 'lastAccess');
				d.createObjectStore('pins', { keyPath: 'albumId' });
				req.transaction!.objectStore('images').put({ url: '/api/thumb/old', bytes: 9, lastAccess: 1, pins: [3] });
				req.transaction!.objectStore('meta').put({ thumb: 9, preview: 0, clip: 0 }, 'cacheTotals');
			};
			req.onsuccess = () => {
				req.result.close();
				r(null);
			};
		});
		const d = await db();
		expect([...d.objectStoreNames].sort()).toEqual(['assets', 'meta', 'pins']);
		expect(await d.get('meta', 'cacheTotals')).toBeUndefined();
		expect((await cacheTotals()).thumb).toBe(0);
	});
});

describe('cache budgets', () => {
	const e = (url: string, bytes: number, lastAccess: number) => ({ url, bytes, lastAccess, pins: [] as number[] });
	it('caps Live Photo clips and protects thumbnails', () => {
		const entries = [
			e('/api/assets/a/motion', 30, 1),
			e('/api/thumb/t1', 40, 0),
			e('/api/preview/p1', 20, 2),
			e('/api/assets/b/motion', 10, 3)
		];
		// limit 100: total 100 fits, but clips (40) exceed 15 → oldest clips go first
		expect(chooseEvictions(entries, 100)).toEqual(['/api/assets/a/motion']);
		// the oldest entry is a thumbnail, but within half the limit it is kept: a newer preview goes
		const mixed = [e('/api/thumb/t', 30, 0), e('/api/preview/p', 30, 1), e('/api/preview/q', 30, 2)];
		expect(chooseEvictions(mixed, 80)).toEqual(['/api/preview/p']);
		// limit 20: nothing else left, so thumbnails go too
		expect(chooseEvictions(entries, 20)).toContain('/api/thumb/t1');
	});

	it('plans against unpinned bytes, so downloads above the limit leave a browsing cache', () => {
		const pinned = { url: '/api/preview/dl', bytes: 500, lastAccess: 0, pins: [1] };
		const entries = [pinned, e('/api/thumb/a', 5, 1), e('/api/preview/b', 12, 2), e('/api/thumb/c', 5, 3)];
		// limit 100: downloads use 500, browsing still gets 20 → the preview goes, the thumbnails stay
		expect(chooseEvictions(entries, 100)).toEqual(['/api/preview/b']);
	});

	it('pins a cached image in place and keeps it through eviction', async () => {
		await storeImage('/api/preview/p', new Blob(['x'.repeat(50)]));
		await storeImage('/api/thumb/t', new Blob(['y'.repeat(10)]));
		expect(await cacheAndPin('/api/preview/p', 4)).toBe(50);
		await evictToLimit(55);
		// the pinned preview stays, and the thumbnail fits in the share browsing keeps
		expect(await cachedImage('/api/preview/p')).not.toBeNull();
		expect(await cachedImage('/api/thumb/t')).not.toBeNull();
		// released, the preview counts as browsing again and goes
		await releasePins(4);
		await evictToLimit(55);
		expect(await cachedImage('/api/preview/p')).toBeNull();
	});

	it('keeps running totals in step with records and deletions', async () => {
		await recordImage('/api/thumb/a', 5);
		await recordImage('/api/preview/a', 50);
		await recordImage('/api/preview/a', 40); // re-recorded smaller
		await recordImage('/api/assets/x/motion', 30);
		expect(await cacheTotals()).toEqual({ thumb: 5, preview: 40, clip: 30, video: 0 });
	});
});

import { describe, expect, it, vi } from 'vitest';
import type { PinRecord } from './db';

vi.mock('$app/env', () => ({ version: 'test' }));
const stored = new Map<number, PinRecord>();
vi.mock('./db', () => ({
	db: async () => ({
		getAll: async () => [...stored.values()],
		put: async (_: string, p: PinRecord) => void stored.set(p.albumId, p),
		delete: async (_: string, id: number) => void stored.delete(id)
	})
}));
const cache = vi.hoisted(() => ({ held: new Map<string, number>(), fetched: [] as string[] }));
vi.mock('./imageCache', () => ({
	cacheAndPin: async (url: string) => (cache.fetched.push(url), 10),
	evictToLimit: async () => {},
	getLimit: async () => 1e9,
	releasePins: async () => [],
	unpin: async () => [],
	pinnedBy: async () => cache.held,
	deleteImages: async () => {},
	kindOf: (k: string) => (k.includes('/video') ? 'video' : k.endsWith('/motion') ? 'clip' : 'preview'),
	motionKey: (id: string) => `/api/assets/${id}/motion`,
	NetworkError: class extends Error {},
	NotReadyError: class extends Error {}
}));
vi.mock('./net.svelte', () => ({ net: { online: true, check() {} } }));
const app = vi.hoisted(() => ({
	loaded: true,
	albums: [] as { id: number; title: string; assetIds: string[] }[],
	folders: [] as { id: number; parentId: number | null; root: string; relPath: string }[],
	byId: new Map(),
	index: { byFolder: new Map() },
	fmt: 'jpeg'
}));
vi.mock('./state.svelte', () => ({ app, onSynced: () => {} }));

const { pins } = await import('./pins.svelte');

const rec = (albumId: number, extra: Partial<PinRecord> = {}): PinRecord => ({
	albumId, title: 'T', state: 'done', total: 0, done: 0, bytes: 0, updatedAt: 0, ...extra
});

describe('reconciling downloads', () => {
	it('drops a download whose album is gone without waiting on itself, and keeps working', async () => {
		stored.set(7, rec(7));
		pins.records = { 7: rec(7) };
		const first = pins.reconcile();
		const done = await Promise.race([first.then(() => 'done'), new Promise((r) => setTimeout(() => r('hung'), 1000))]);
		expect(done).toBe('done');
		expect(pins.has(7)).toBe(false);
		// later downloads still run
		app.albums = [{ id: 8, title: 'New', assetIds: [] }];
		stored.set(8, rec(8, { state: 'downloading' }));
		pins.records = { 8: rec(8, { state: 'downloading' }) };
		await pins.reconcile();
		expect(pins.records[8]?.state).toBe('done');
	});

	it('only asks for the images that are not on the device yet', async () => {
		app.albums = [{ id: 9, title: 'Trip', assetIds: ['a'] }];
		app.byId = new Map([['a', { id: 'a', ev: 0 }]]);
		pins.records = { 9: rec(9) };
		await pins.reconcile();
		const all = [...cache.fetched];
		expect(all).toHaveLength(2); // thumbnail and preview
		cache.fetched.length = 0;
		cache.held = new Map([[all[0], 5]]);
		pins.records = { 9: rec(9, { state: 'downloading' }) };
		await pins.reconcile();
		expect(cache.fetched).toEqual([all[1]]);
		expect(pins.records[9]).toMatchObject({ state: 'done', total: 2, done: 2, bytes: 15 });
		cache.held = new Map();
	});

	it('moves a folder download to the folder’s new id without losing it', async () => {
		app.folders = [{ id: 12, parentId: null, root: 'library', relPath: 'Trips' }];
		const old = rec(-3, { folder: { root: 'library', relPath: 'Trips' } });
		stored.set(-3, old);
		pins.records = { [-3]: old };
		await pins.reconcile();
		expect(pins.has(-3)).toBe(false);
		expect(pins.records[-12]?.folder?.relPath).toBe('Trips');
		expect(stored.has(-12)).toBe(true);
	});
});

describe('recent photos', async () => {
	const { recentAssets, recentImageUrls, recentCutoff, recentExtras } = await import('./pins.svelte');
	const now = new Date('2026-12-17T12:00:00');
	const asset = (id: string, t: string, extra = {}) => ({ id, t, ev: 0, folders: [], ...extra }) as never;
	const lib = [asset('old', '2026-06-01T10:00:00Z'), asset('new', '2026-12-10T10:00:00Z'), asset('mid', '2026-10-01T10:00:00Z', { dur: 5 }), asset('live', '2026-12-01T10:00:00Z', { live: true })];

	it('keeps the photos of the window, newest first', () => {
		expect(recentCutoff(1, now)).toBe(new Date('2026-11-17T00:00:00').getTime());
		expect(recentAssets(lib, 1, now).map((a) => a.id)).toEqual(['new', 'live']);
		expect(recentAssets(lib, 3, now).map((a) => a.id)).toEqual(['new', 'live', 'mid']);
		expect(recentAssets(lib, 12, now)).toHaveLength(4);
	});

	it('adds videos and Live Photo motion only when asked', () => {
		const assets = recentAssets(lib, 3, now);
		expect(recentImageUrls(assets, 'jpeg', { videos: false, motion: false }).some((u) => u.includes('/video') || u.endsWith('/motion'))).toBe(false);
		const withVideos = recentImageUrls(assets, 'jpeg', { videos: true, motion: true });
		const some = (x: { videos: boolean; motion: boolean }, end: RegExp) => recentImageUrls(assets, 'jpeg', x).some((u) => end.test(u));
		expect(some({ videos: true, motion: false }, /\/motion$/)).toBe(false);
		expect(some({ videos: true, motion: false }, /\/video/)).toBe(true);
		expect(some({ videos: false, motion: true }, /\/video/)).toBe(false);
		expect(some({ videos: false, motion: true }, /\/motion$/)).toBe(true);
		// chosen when both were one setting
		expect(recentExtras({ months: 1, videos: true })).toEqual({ videos: true, motion: true });
		expect(withVideos.filter((u) => u.startsWith('/api/assets/mid/video'))).toHaveLength(1);
		expect(withVideos).toContain('/api/assets/live/motion');
		expect(withVideos.some((u) => u.startsWith('/api/assets/new/'))).toBe(false);
	});
});

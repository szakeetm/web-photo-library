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
vi.mock('./imageCache', () => ({
	cacheAndPin: async () => 10,
	evictToLimit: async () => {},
	getLimit: async () => 1e9,
	releasePins: async () => {},
	NetworkError: class extends Error {}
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

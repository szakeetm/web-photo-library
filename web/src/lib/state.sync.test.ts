// The app's own sync and changes (state.svelte.ts), against a small server made of a list of changes.
import 'fake-indexeddb/auto';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { CatalogAsset, CatalogDelta, CatalogSnapshot, ServerInfo } from './api';

vi.mock('$app/env', () => ({ version: 'test' }));
vi.mock('./heic', () => ({ supportsHeic: async () => true }));
vi.mock('./platform', () => ({ playsHevc: true, isFirefox: false }));
vi.mock('./libraryBlock', async (original) => ({ ...(await original<typeof import('./libraryBlock')>()), keepBlock: () => {} }));
/** Which saves fail (no space left). */
const failing = vi.hoisted(() => ({ delta: 0, snapshot: 0 }));
vi.mock('./replica', async (original) => {
	const real = await original<typeof import('./replica')>();
	return {
		...real,
		saveDelta: (...a: Parameters<typeof real.saveDelta>) => (failing.delta-- > 0 ? Promise.reject(new Error('QuotaExceededError')) : real.saveDelta(...a)),
		saveSnapshot: (...a: Parameters<typeof real.saveSnapshot>) => (failing.snapshot-- > 0 ? Promise.reject(new Error('QuotaExceededError')) : real.saveSnapshot(...a))
	};
});

const asset = (id: string, extra: Partial<CatalogAsset> = {}): CatalogAsset => ({
	id, w: 4, h: 3, t: '2024-01-01T00:00:00Z', tz: 0, fav: false, bh: null, ev: 0, folders: [1], name: `${id}.jpg`, ...extra
});

/** The server: its photos, and which changed at which `seq`. */
class Server {
	photos = new Map<string, CatalogAsset>([['a', asset('a')], ['b', asset('b')]]);
	log: string[] = ['a', 'b'];
	up = true;
	refuse = 0;
	put(a: CatalogAsset) {
		this.photos.set(a.id, a);
		this.log.push(a.id);
	}
	remove(id: string) {
		this.photos.delete(id);
		this.log.push(id);
	}
	get seq() {
		return this.log.length;
	}
}
let server: Server;
const hashes = { folders: 'f', people: 'p', places: 'pl' };

type Module = typeof import('./state.svelte');
type Api = typeof import('./api');
let api: Api;

/** The app as after a launch: fresh modules, the same device storage. */
async function launch(): Promise<Module> {
	await (await import('./db')).resetDbForTests();
	vi.resetModules();
	api = await import('./api');
	const reach = () => {
		if (!server.up) throw new TypeError('Failed to fetch');
	};
	Object.assign(api.api, {
		health: async () => {
			reach();
			return { ok: true, apiVersion: api.CLIENT_API_VERSION, webVersion: 'test', libraryConfigured: true, uploadsConfigured: true, mapStyleURL: '', local: false } as ServerInfo;
		},
		trash: async () => [],
		catalog: async (): Promise<CatalogSnapshot> => {
			reach();
			return { format: api.CATALOG_FORMAT, catalogId: 'c', seq: server.seq, assets: [...server.photos.values()], folders: [], albums: [], people: [], places: [], hashes };
		},
		changes: async (since: number): Promise<CatalogDelta> => {
			reach();
			const ids = [...new Set(server.log.slice(since))];
			return {
				format: api.CATALOG_FORMAT, catalogId: 'c', seq: server.seq, reset: false, hashes, albums: [], deletedAlbums: [],
				assets: ids.flatMap((i) => server.photos.get(i) ?? []),
				deleted: ids.filter((i) => !server.photos.has(i))
			};
		},
		setFavorite: async (ids: string[], fav: boolean) => {
			reach();
			if (server.refuse-- > 0) throw new api.ApiError(400, 'no');
			for (const id of ids) server.put({ ...server.photos.get(id)!, fav });
		},
		deletePhotos: async (ids: string[]) => {
			reach();
			if (server.refuse-- > 0) throw new api.ApiError(400, 'no');
			for (const id of ids) server.remove(id);
		}
	});
	const m = await import('./state.svelte');
	await (await m.app.init()).synced;
	return m;
}
const ids = (m: Module) => m.app.assets.map((a) => a.id).sort();
const fav = (m: Module, id: string) => m.app.byId.get(id)?.fav;

beforeEach(async () => {
	server = new Server();
	failing.delta = failing.snapshot = 0;
	const target = () => ({ addEventListener() {}, removeEventListener() {} });
	vi.stubGlobal('window', target());
	vi.stubGlobal('document', { ...target(), visibilityState: 'visible' });
	vi.stubGlobal('setInterval', () => 0);
	vi.stubGlobal('navigator', {}); // no Web Locks: an earlier launch's tab would look still open
	// every test starts on an empty device
	await (await import('./db')).resetDbForTests();
	for (const name of ['photos', 'photos-images', 'photos-block'])
		await new Promise((r) => {
			const req = indexedDB.deleteDatabase(name);
			req.onsuccess = req.onerror = r;
		});
});

describe('syncing', () => {
	it('downloads everything once, then follows changes, and opens without the server', async () => {
		let m = await launch();
		expect(ids(m)).toEqual(['a', 'b']);
		server.put(asset('c'));
		server.remove('a');
		await m.app.reload();
		expect(ids(m)).toEqual(['b', 'c']);
		server.up = false;
		m = await launch();
		expect(ids(m)).toEqual(['b', 'c']);
	});

	it('a change whose save failed is not lost at the next launch', async () => {
		let m = await launch();
		failing.delta = 1;
		server.put(asset('c'));
		await m.app.reload();
		expect(ids(m)).toEqual(['a', 'b', 'c']);
		server.put(asset('d'));
		await m.app.reload();
		m = await launch();
		expect(ids(m)).toEqual(['a', 'b', 'c', 'd']);
		server.up = false;
		m = await launch();
		expect(ids(m)).toEqual(['a', 'b', 'c', 'd']);
	});

	it('a first download that could not be saved does not leave only the later changes', async () => {
		failing.snapshot = 1;
		let m = await launch();
		server.put(asset('c'));
		await m.app.reload();
		m = await launch();
		expect(ids(m)).toEqual(['a', 'b', 'c']);
	});
});

describe('changes', () => {
	it('made offline are kept over a launch, shown, and sent once the server is back', async () => {
		let m = await launch();
		server.up = false;
		await m.app.reload();
		await m.setFavorite(['a'], true);
		await m.deletePhotos(['b']);
		expect(fav(m, 'a')).toBe(true);
		m = await launch();
		expect(ids(m)).toEqual(['a']);
		expect(fav(m, 'a')).toBe(true);
		expect(server.photos.get('a')?.fav).toBe(false);
		server.up = true;
		m = await launch();
		expect(server.photos.get('a')?.fav).toBe(true);
		expect(server.photos.has('b')).toBe(false);
		expect(ids(m)).toEqual(['a']);
	});

	it('the server refuses go back to what it has', async () => {
		const m = await launch();
		server.refuse = 1;
		await expect(m.setFavorite(['a'], true)).rejects.toThrow();
		expect(fav(m, 'a')).toBe(false);
		server.refuse = 1;
		await expect(m.deletePhotos(['b'])).rejects.toThrow();
		expect(ids(m)).toEqual(['a', 'b']);
	});

	it('kept offline and refused later are undone, without losing what else changed', async () => {
		const m = await launch();
		failing.delta = 1; // the device copy falls behind…
		server.put(asset('c'));
		await m.app.reload();
		server.up = false;
		await m.app.reload();
		await m.setFavorite(['a'], true);
		server.up = true;
		server.refuse = 1; // …and the screen is reset from it
		await m.app.reload();
		await m.app.reload();
		expect(fav(m, 'a')).toBe(false);
		expect(ids(m)).toEqual(['a', 'b', 'c']);
	});
});

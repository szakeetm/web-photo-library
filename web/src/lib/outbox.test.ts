import { describe, expect, it } from 'vitest';
import { applyToAlbums, applyToAssets, coalesce, outbox, type Entry, type Op } from './outbox.svelte';
import type { CatalogAlbum, CatalogAsset } from './api';

const asset = (id: string, extra: Partial<CatalogAsset> = {}) => ({ id, fav: false, ...extra }) as CatalogAsset;
const album = (id: number, assetIds: string[], title = `A${id}`) => ({ id, title, coverId: null, source: 'user', assetIds }) as CatalogAlbum;
const build = (ops: Op[]) => ops.reduce<Entry[]>((list, op, i) => coalesce(list, op, i + 1), []);

describe('coalescing waiting changes', () => {
	it('keeps only the last value set on a photo', () => {
		const list = build([
			{ kind: 'fav', ids: ['a', 'b'], value: true },
			{ kind: 'fav', ids: ['a'], value: false }
		]);
		expect(list.map((e) => [e.kind, 'ids' in e && e.ids, 'value' in e && e.value])).toEqual([
			['fav', ['b'], true],
			['fav', ['a'], false]
		]);
	});

	it('an add then a remove of the same photo in an album leaves only the remove', () => {
		const list = build([
			{ kind: 'albumAdd', albumId: 1, ids: ['a'] },
			{ kind: 'albumRemove', albumId: 1, ids: ['a'] }
		]);
		expect(list).toHaveLength(1);
		expect(list[0].kind).toBe('albumRemove');
	});

	it('deleting an album drops what was waiting for it, not for other albums', () => {
		const list = build([
			{ kind: 'albumAdd', albumId: 1, ids: ['a'] },
			{ kind: 'albumRename', albumId: 1, title: 'X' },
			{ kind: 'albumAdd', albumId: 2, ids: ['a'] },
			{ kind: 'albumDelete', albumId: 1 }
		]);
		expect(list.map((e) => e.kind)).toEqual(['albumAdd', 'albumDelete']);
	});

	it('leaves the change being sent alone', () => {
		const first = coalesce([], { kind: 'fav', ids: ['a'], value: true }, 1);
		const list = coalesce(first, { kind: 'fav', ids: ['a'], value: false }, 2, new Set([1]));
		expect(list).toHaveLength(2);
	});
});

describe('showing waiting changes', () => {
	it('applies flags and deletions in order', () => {
		const assets = [asset('a'), asset('b', { live: true }), asset('c')];
		const out = applyToAssets(assets, [
			{ kind: 'fav', ids: ['a'], value: true },
			{ kind: 'arc', ids: ['a'], value: true },
			{ kind: 'still', ids: ['b', 'c'], value: true },
			{ kind: 'delete', ids: ['c'] }
		]);
		expect(out.map((a) => a.id)).toEqual(['a', 'b']);
		expect(out[0]).toMatchObject({ fav: true, arc: true });
		expect(out[1]).toMatchObject({ st: true, live: undefined });
	});

	it('applies album changes', () => {
		const albums = [album(1, ['a']), album(2, ['a', 'b'])];
		const out = applyToAlbums(albums, [
			{ kind: 'albumAdd', albumId: 1, ids: ['a', 'c'] },
			{ kind: 'albumRemove', albumId: 2, ids: ['a'] },
			{ kind: 'albumRename', albumId: 2, title: 'New' },
			{ kind: 'albumDelete', albumId: 3 }
		]);
		expect(out).toEqual([album(1, ['a', 'c']), album(2, ['b'], 'New')]);
		expect(applyToAlbums(albums, [{ kind: 'albumDelete', albumId: 1 }]).map((a) => a.id)).toEqual([2]);
	});
});

describe('sending', () => {
	it('sends in order, waits on a lost connection, drops a refused change', async () => {
		let stored: Entry[] = [];
		await outbox.load({ get: async () => [], put: async (l) => void (stored = l) });
		await outbox.add({ kind: 'fav', ids: ['a'], value: true });
		await outbox.add({ kind: 'albumDelete', albumId: 9 });
		await outbox.add({ kind: 'arc', ids: ['b'], value: true });
		const sent: string[] = [];
		const dropped: string[] = [];
		const lost = new Error('lost');
		let offline = true;
		const send = async (op: Op) => {
			if (offline && op.kind === 'arc') throw lost;
			if (op.kind === 'albumDelete') throw new Error('404');
			sent.push(op.kind);
		};
		await outbox.flush(send, (e) => e === lost, (op) => dropped.push(op.kind));
		expect(sent).toEqual(['fav']);
		expect(dropped).toEqual(['albumDelete']);
		expect(outbox.entries.map((e) => e.kind)).toEqual(['arc']);
		expect(stored.map((e) => e.kind)).toEqual(['arc']);
		offline = false;
		await outbox.flush(send, (e) => e === lost, () => {});
		expect(sent).toEqual(['fav', 'arc']);
		expect(outbox.count).toBe(0);
	});

	it('an Undo takes photos out of a waiting deletion', async () => {
		await outbox.add({ kind: 'delete', ids: ['a', 'b'] });
		expect(await outbox.undelete(['a', 'z'])).toEqual(['a']);
		expect(outbox.entries).toMatchObject([{ kind: 'delete', ids: ['b'] }]);
		await outbox.undelete(['b']);
		expect(outbox.count).toBe(0);
	});
});

describe('waiting rotations', () => {
	it('add up in place, and a full turn leaves nothing', () => {
		const list = build([
			{ kind: 'rotate', ids: ['a'], turns: 1 },
			{ kind: 'fav', ids: ['b'], value: true },
			{ kind: 'rotate', ids: ['a'], turns: 1 }
		]);
		expect(list.map((e) => e.kind)).toEqual(['rotate', 'fav']);
		expect(list[0]).toMatchObject({ turns: 2 });
		const none = build([
			{ kind: 'rotate', ids: ['a'], turns: 1 },
			{ kind: 'rotate', ids: ['a'], turns: -1 }
		]);
		expect(none).toEqual([]);
	});

	it('the one being sent is not changed: a new turn waits after it', () => {
		const first = coalesce([], { kind: 'rotate', ids: ['a'], turns: 1 }, 1);
		const list = coalesce(first, { kind: 'rotate', ids: ['a'], turns: 1 }, 2, new Set([1]));
		expect(list.map((e) => (e as { turns: number }).turns)).toEqual([1, 1]);
	});
});

describe('changes sent at once', () => {
	it('are kept until the server confirms them, and wait when it was not reached', async () => {
		let stored: Entry[] = [];
		await outbox.load({ get: async () => [], put: async (l) => void (stored = l) });
		const n = outbox.begin({ kind: 'fav', ids: ['a'], value: true });
		await Promise.resolve();
		expect(stored).toMatchObject([{ kind: 'fav', ids: ['a'] }]);
		expect(outbox.count).toBe(0); // not said to be waiting
		await outbox.done(n);
		expect(stored).toEqual([]);

		const a = outbox.begin({ kind: 'fav', ids: ['a'], value: true });
		const b = outbox.begin({ kind: 'fav', ids: ['a'], value: false });
		expect(outbox.blocked(b)).toBe(false);
		outbox.release(a);
		expect(outbox.count).toBe(1);
		expect(outbox.blocked(b)).toBe(true); // the older one goes first, so the newer value wins
		outbox.release(b);
		const sent: unknown[] = [];
		await outbox.flush(async (op) => void sent.push((op as { value: boolean }).value), () => false, () => {});
		expect(sent).toEqual([true, false]);
		expect(stored).toEqual([]);
	});

	it('a rotation that may have arrived keeps its goal: a new turn waits after it', async () => {
		const n = outbox.begin({ kind: 'rotate', ids: ['a'], turns: 1 });
		await outbox.setGoal(n, 1);
		outbox.release(n);
		await outbox.add({ kind: 'rotate', ids: ['a'], turns: 1 });
		expect(outbox.entries).toMatchObject([{ turns: 1, goal: 1 }, { turns: 1 }]);
		expect(outbox.goal(n)).toBe(1);
		await outbox.flush(async () => {}, () => false, () => {});
	});
});

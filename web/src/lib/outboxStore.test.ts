import 'fake-indexeddb/auto';
import { expect, it } from 'vitest';
import { db } from './db';
import { openOutboxStore } from './outboxStore';
import type { Entry } from './outbox.svelte';

const fav = (id: string) => ({ n: 1, kind: 'fav', ids: [id], value: true }) as Entry;
const keys = async () => (await (await db()).getAllKeys('meta')).filter((k) => k.startsWith('outbox'));

it('takes over what a closed app left, but not the list of a tab that is still open', async () => {
	await (await db()).put('meta', [fav('old')], 'outbox'); // before each tab had its own
	await (await db()).put('meta', [fav('left')], 'outbox:1-gone');
	const a = await openOutboxStore(() => {});
	expect((await a.get()).map((e) => 'ids' in e && e.ids[0])).toEqual(['old', 'left']);
	expect(await keys()).toHaveLength(1); // moved into this tab's list
	const b = await openOutboxStore(() => {});
	expect(await b.get()).toEqual([]); // a is open: its changes are its own
	await b.put([fav('b')]);
	expect(await keys()).toHaveLength(2);
	await a.put([]);
	expect(await keys()).toHaveLength(1);
});

it('hears of the changes of a tab that closes later', async () => {
	let close!: () => void;
	const held = new Promise<void>((r) => (close = r));
	await new Promise<void>((got) => void navigator.locks.request('outbox:2-open', () => (got(), held)));
	await (await db()).put('meta', [fav('late')], 'outbox:2-open');
	const left = new Promise<Entry[]>((r) => void openOutboxStore(r).then((s) => s.get()));
	await new Promise((r) => setTimeout(r, 20));
	close();
	expect(await left).toMatchObject([{ ids: ['late'] }]);
});

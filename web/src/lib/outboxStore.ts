// Where the outbox is kept: one list per open tab (IndexedDB `meta`, key `outbox:<session>`), so two
// tabs don't send each other's changes or overwrite them. A tab holds a Web Lock named like its list;
// when the lock is free the tab is gone (closed, or the app ended), and its list is taken over.
import { db } from './db';
import type { Entry } from './outbox.svelte';

/** Before each tab had its own list. */
const OLD_KEY = 'outbox';
const PREFIX = 'outbox:';

/** Moves another list into this tab's (in one step: no other tab takes it too). */
async function takeOver(key: string, mine: string): Promise<Entry[]> {
	const tx = (await db()).transaction('meta', 'readwrite');
	const list = ((await tx.store.get(key)) ?? []) as Entry[];
	if (list.length) {
		const have = ((await tx.store.get(mine)) ?? []) as Entry[];
		await tx.store.put([...list, ...have], mine);
	}
	await tx.store.delete(key);
	await tx.done;
	return list;
}

/** `onLeft` hears the changes of a tab that was still open now and closes later. */
export async function openOutboxStore(onLeft: (list: Entry[]) => void) {
	const mine = `${PREFIX}${Date.now()}-${Math.random().toString(36).slice(2)}`;
	const locks = globalThis.navigator?.locks; // (only over https and on localhost)
	if (locks) await new Promise<void>((held) => void locks.request(mine, () => new Promise<never>(() => held())).catch(() => held()));
	return {
		async get(): Promise<Entry[]> {
			const keys = (await (await db()).getAllKeys('meta')).filter((k) => k === OLD_KEY || (k.startsWith(PREFIX) && k !== mine)).sort();
			const out: Entry[] = [];
			for (const key of keys) {
				if (!locks || key === OLD_KEY) {
					out.push(...(await takeOver(key, mine)));
					continue;
				}
				const free = await locks.request(key, { ifAvailable: true }, async (lock) => {
					if (lock) out.push(...(await takeOver(key, mine)));
					return !!lock;
				});
				if (!free) {
					locks
						.request(key, async () => {
							const left = await takeOver(key, mine);
							if (left.length) onLeft(left);
						})
						.catch(() => {});
				}
			}
			return out;
		},
		async put(list: Entry[]) {
			const d = await db();
			if (list.length) await d.put('meta', list, mine);
			else await d.delete('meta', mine);
		}
	};
}

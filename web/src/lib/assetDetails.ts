// The details of photos looked at (camera, files, faces…), kept on the device: the info panel shows them at
// once the next time, also offline, while the server is asked again.
import type { AssetDetail } from './api';
import { db } from './db';

/** Photos whose details are kept (the ones seen last; about 1 KB each). */
export const KEEP_DETAILS = 1000;
const INDEX = 'detailIds';
const keyOf = (id: string) => `detail:${id}`;

export async function keptDetail(id: string): Promise<AssetDetail | null> {
	try {
		return ((await (await db()).get('meta', keyOf(id))) as AssetDetail | undefined) ?? null;
	} catch {
		return null; // no IndexedDB (private mode)
	}
}

export async function keepDetail(id: string, detail: AssetDetail, limit = KEEP_DETAILS): Promise<void> {
	try {
		const tx = (await db()).transaction('meta', 'readwrite');
		const ids = ((await tx.store.get(INDEX)) as string[] | undefined) ?? [];
		const next = [...ids.filter((x) => x !== id), id];
		for (const old of next.splice(0, Math.max(0, next.length - limit))) tx.store.delete(keyOf(old));
		tx.store.put(detail, keyOf(id));
		tx.store.put(next, INDEX);
		await tx.done;
	} catch {
		/* not kept: asked again next time */
	}
}

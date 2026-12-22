// The device copy's photo list once more as one record ("block"), only to open the app faster: reading
// 80,000 records one by one takes several times longer. The records (`assets`) stay the copy that counts.
// A stamp in the same database as the records says which block belongs to them and which photos changed
// since it was written (updated in the same transaction as the records); those are read one by one. No
// stamp, or one for another block: all records are read, as without a block.
import { blockDb, db, type CatalogMeta } from './db';
import type { CatalogAsset, CatalogDelta } from './api';
import { sortByLocalTime } from './dates';

export const BLOCK_FOR = 'blockFor';
const KEY = 'library';
/** More photos changed than this: the block is written again. */
const REWRITE_AT = 200;
/** More than this (a big import): the block is given up until then. */
const MAX_CHANGED = 2000;
/** Smaller libraries are read fast enough without. */
const MIN_PHOTOS = 2000;
const DELAY_MS = 5000;

export interface BlockStamp {
	/** the block's id */
	id: string;
	catalogId: string;
	/** the state of the records it goes with */
	seq: number;
	/** photos changed, added or deleted since the block was written */
	changed: string[];
}

const goesWith = (s: BlockStamp | undefined, m: CatalogMeta | undefined): s is BlockStamp =>
	!!s && !!m && s.catalogId === m.catalogId && s.seq === m.seq;

/** The stamp once `delta` is stored on top of `meta` (undefined: the block can't be used any more). */
export function stampAfter(stamp: BlockStamp | undefined, meta: CatalogMeta | undefined, delta: Pick<CatalogDelta, 'catalogId' | 'seq' | 'assets' | 'deleted'>): BlockStamp | undefined {
	if (!goesWith(stamp, meta) || delta.catalogId !== stamp.catalogId) return undefined;
	const changed = [...new Set([...stamp.changed, ...delta.assets.map((a) => a.id), ...delta.deleted])];
	return changed.length > MAX_CHANGED ? undefined : { ...stamp, seq: delta.seq, changed };
}

/** The photos from the block, brought up to date; null when it can't be used. */
export async function readBlock(meta: CatalogMeta): Promise<CatalogAsset[] | null> {
	const tx = (await db()).transaction(['meta', 'assets']);
	const stamp = (await tx.objectStore('meta').get(BLOCK_FOR)) as BlockStamp | undefined;
	if (!goesWith(stamp, meta)) return null;
	const now = await Promise.all(stamp.changed.map((id) => tx.objectStore('assets').get(id)));
	const block = await (await blockDb()).get('block', KEY);
	if (!block || block.id !== stamp.id) return null;
	if (!stamp.changed.length) return block.assets;
	const changed = new Set(stamp.changed);
	return [...block.assets.filter((a) => !changed.has(a.id)), ...now.filter((a): a is CatalogAsset => !!a)];
}

/** Writes the block from the records (in a worker: it takes a moment). False when they changed meanwhile. */
export async function buildBlock(): Promise<boolean> {
	const d = await db();
	const read = d.transaction(['meta', 'assets']);
	const [meta, assets] = await Promise.all([
		read.objectStore('meta').get('catalog') as Promise<CatalogMeta | undefined>,
		read.objectStore('assets').getAll()
	]);
	if (!meta) return false;
	const id = `${Date.now()}-${Math.random().toString(36).slice(2)}`;
	await (await blockDb()).put('block', { id, assets: sortByLocalTime(assets) }, KEY);
	const tx = d.transaction('meta', 'readwrite');
	const now = (await tx.store.get('catalog')) as CatalogMeta | undefined;
	const same = now?.catalogId === meta.catalogId && now.seq === meta.seq;
	if (same) await tx.store.put({ id, catalogId: meta.catalogId, seq: meta.seq, changed: [] } satisfies BlockStamp, BLOCK_FOR);
	await tx.done;
	return same;
}

/** Whether the block should be written (again). */
export async function blockDue(minPhotos = MIN_PHOTOS): Promise<boolean> {
	const d = await db();
	const [meta, stamp] = (await Promise.all([d.get('meta', 'catalog'), d.get('meta', BLOCK_FOR)])) as [CatalogMeta | undefined, BlockStamp | undefined];
	if (!meta || (goesWith(stamp, meta) && stamp.changed.length <= REWRITE_AT)) return false;
	return (await d.count('assets')) >= minPhotos;
}

let timer: ReturnType<typeof setTimeout> | undefined;
let writing = false;

/** Writes the block a little later, away from the page, if it is due. */
export function keepBlock() {
	if (typeof Worker === 'undefined') return;
	clearTimeout(timer);
	timer = setTimeout(async () => {
		if (writing || !(await blockDue().catch(() => false))) return;
		writing = true;
		const worker = new Worker(new URL('./libraryBlock.worker.ts', import.meta.url), { type: 'module' });
		worker.onmessage = worker.onerror = () => {
			writing = false;
			worker.terminate();
		};
	}, DELAY_MS);
}

// Changes made while the server can't be reached (favourite, archive, Live on/off, delete, rotate,
// album photos, album rename and delete). They are kept on the device (IndexedDB), shown on top of the
// device copy of the library every time it loads, and sent in the order they were made once the
// server is back (before the next sync asks for its changes). Setting a value twice keeps only the
// last one. A change the server refuses (an album deleted on another device) is dropped and said so.
import type { CatalogAlbum, CatalogAsset } from './api';

export type Op =
	| { kind: 'fav' | 'arc' | 'still'; ids: string[]; value: boolean }
	| { kind: 'delete'; ids: string[] }
	/** quarter turns of one photo, clockwise + (shown turned on screen until sent) */
	| { kind: 'rotate'; ids: [string]; turns: number }
	| { kind: 'albumAdd' | 'albumRemove'; albumId: number; ids: string[] }
	| { kind: 'albumRename'; albumId: number; title: string }
	| { kind: 'albumDelete'; albumId: number };

/** An op as stored: `n` orders them (and tells the one being sent apart). */
export type Entry = Op & { n: number };

const KEY = 'outbox';

/** Photos an op changes (album rename and delete: none). */
export const opIds = (op: Op): string[] => ('ids' in op ? op.ids : []);

/** `list` with `op` added: earlier waiting changes it makes pointless are trimmed (`busy`: the entry
 *  being sent, left alone). */
export function coalesce(list: Entry[], op: Op, n: number, busy?: number): Entry[] {
	// one waiting rotation per photo, where it was first given: the turns add up (a full turn is none)
	if (op.kind === 'rotate') {
		const id = op.ids[0];
		const i = list.findIndex((e) => e.kind === 'rotate' && e.ids[0] === id && e.n !== busy);
		if (i >= 0) {
			const e = list[i] as Entry & { kind: 'rotate' };
			const turns = e.turns + op.turns;
			return turns % 4 === 0 ? list.filter((_, j) => j !== i) : list.map((x, j) => (j === i ? { ...e, turns } : x));
		}
	}
	const out: Entry[] = [];
	const ids = new Set(opIds(op));
	for (const e of list) {
		if (e.n === busy) {
			out.push(e);
			continue;
		}
		let keep: Entry | null = e;
		if ((op.kind === 'fav' || op.kind === 'arc' || op.kind === 'still') && e.kind === op.kind) {
			keep = { ...e, ids: e.ids.filter((i) => !ids.has(i)) };
		} else if ((op.kind === 'albumAdd' || op.kind === 'albumRemove') && (e.kind === 'albumAdd' || e.kind === 'albumRemove') && e.albumId === op.albumId) {
			keep = { ...e, ids: e.ids.filter((i) => !ids.has(i)) };
		} else if (op.kind === 'albumRename' && e.kind === 'albumRename' && e.albumId === op.albumId) {
			keep = null;
		} else if (op.kind === 'albumDelete' && 'albumId' in e && e.albumId === op.albumId) {
			keep = null; // nothing done to it matters any more
		}
		if (keep && (!('ids' in keep) || keep.ids.length)) out.push(keep);
	}
	if (!('ids' in op) || op.ids.length) out.push({ ...op, n } as Entry);
	return out;
}

/** The photos as the waiting changes leave them. */
export function applyToAssets(assets: CatalogAsset[], ops: Op[]): CatalogAsset[] {
	if (!ops.some((o) => o.kind === 'fav' || o.kind === 'arc' || o.kind === 'still' || o.kind === 'delete')) return assets;
	const patch = new Map<string, Partial<CatalogAsset>>();
	const gone = new Set<string>();
	const add = (id: string, p: Partial<CatalogAsset>) => patch.set(id, { ...patch.get(id), ...p });
	const byId = new Map(assets.map((a) => [a.id, a]));
	for (const op of ops) {
		if (op.kind === 'fav') for (const i of op.ids) add(i, { fav: op.value });
		else if (op.kind === 'arc') for (const i of op.ids) add(i, { arc: op.value || undefined });
		else if (op.kind === 'still')
			for (const i of op.ids) {
				const a = byId.get(i);
				if (a && (a.live || a.st)) add(i, op.value ? { st: true, live: undefined } : { live: true, st: undefined });
			}
		else if (op.kind === 'delete') for (const i of op.ids) gone.add(i);
	}
	const out: CatalogAsset[] = [];
	for (const a of assets) {
		if (gone.has(a.id)) continue;
		const p = patch.get(a.id);
		out.push(p ? { ...a, ...p } : a);
	}
	return out;
}

/** The albums as the waiting changes leave them. */
export function applyToAlbums(albums: CatalogAlbum[], ops: Op[]): CatalogAlbum[] {
	if (!ops.some((o) => o.kind.startsWith('album'))) return albums;
	let out = albums;
	for (const op of ops) {
		if (op.kind === 'albumDelete') out = out.filter((al) => al.id !== op.albumId);
		else if (op.kind === 'albumRename') out = out.map((al) => (al.id === op.albumId ? { ...al, title: op.title } : al));
		else if (op.kind === 'albumAdd')
			out = out.map((al) => {
				if (al.id !== op.albumId) return al;
				const have = new Set(al.assetIds);
				return { ...al, assetIds: [...al.assetIds, ...op.ids.filter((i) => !have.has(i))] };
			});
		else if (op.kind === 'albumRemove') {
			const ids = new Set(op.ids);
			out = out.map((al) => (al.id === op.albumId ? { ...al, assetIds: al.assetIds.filter((i) => !ids.has(i)) } : al));
		}
	}
	return out;
}

/** What sends one change to the server (given by the app, which knows the API and the change queue). */
export type Sender = (op: Op) => Promise<void>;
/** Whether an error means the server wasn't reached (the change waits) rather than refused it. */
export type LostCheck = (e: unknown) => boolean;

class Outbox {
	/** Changes not yet on the server, oldest first. */
	entries = $state<Entry[]>([]);
	private next = 1;
	private sending: number | undefined;
	private flushing: Promise<boolean> | null = null;
	private store: { get(): Promise<Entry[] | undefined>; put(list: Entry[]): Promise<void> } | null = null;

	get count() {
		return this.entries.length;
	}

	/** Reads the waiting changes kept on the device. */
	async load(store: NonNullable<Outbox['store']>) {
		this.store = store;
		try {
			const list = (await store.get()) ?? [];
			// changes made in this session before loading finished stay after the stored ones
			this.entries = [...list, ...this.entries];
			this.next = Math.max(0, ...this.entries.map((e) => e.n)) + 1;
		} catch {
			/* no IndexedDB (private mode): kept in memory only */
		}
	}

	private async save() {
		await this.store?.put($state.snapshot(this.entries) as Entry[]).catch(() => {});
	}

	/** Keeps a change to send later. */
	async add(op: Op) {
		this.entries = coalesce(this.entries, op, this.next++, this.sending);
		await this.save();
	}

	/** Takes photos out of waiting deletions (an Undo before they reached the server); returns those
	 *  that were waiting. */
	async undelete(ids: string[]): Promise<string[]> {
		const want = new Set(ids);
		const found: string[] = [];
		this.entries = this.entries.flatMap((e) => {
			if (e.kind !== 'delete' || e.n === this.sending) return [e];
			const rest = e.ids.filter((i) => {
				if (!want.has(i)) return true;
				found.push(i);
				return false;
			});
			return rest.length ? [{ ...e, ids: rest }] : [];
		});
		if (found.length) await this.save();
		return found;
	}

	/** Sends the waiting changes in order; stops at the first that can't reach the server. Resolves to
	 *  whether anything was sent or dropped. `onDropped` hears refused changes. */
	flush(send: Sender, lost: LostCheck, onDropped: (op: Op, e: unknown) => void): Promise<boolean> {
		this.flushing ??= (async () => {
			let changed = false;
			try {
				while (this.entries.length) {
					const e = this.entries[0];
					this.sending = e.n;
					try {
						await send(e);
					} catch (err) {
						if (lost(err)) break;
						onDropped(e, err);
					} finally {
						this.sending = undefined;
					}
					this.entries = this.entries.filter((x) => x.n !== e.n);
					changed = true;
					await this.save();
				}
			} finally {
				this.flushing = null;
			}
			return changed;
		})();
		return this.flushing;
	}
}

export const outbox = new Outbox();
export { KEY as OUTBOX_KEY };

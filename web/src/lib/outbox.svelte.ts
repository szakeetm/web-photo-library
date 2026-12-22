// Changes the server hasn't confirmed yet (favourite, archive, Live on/off, delete, rotate, album
// photos, album rename and delete). Every one is kept on the device (IndexedDB) before it is sent, so
// closing the app while a slow server hasn't answered loses nothing. They are shown on top of the
// device copy of the library every time it loads. Online, a change is sent at once ("direct"); one
// that can't reach the server waits, and waiting ones are sent in the order they were made once it is
// back (before the next sync asks for its changes). Setting a value twice keeps only the last one. A
// change the server refuses (an album deleted on another device) is dropped and said so.
// A change may reach the server twice (applied, but the app closed before the answer): all of them
// end the same then; a rotation keeps its `goal` for that.
import type { CatalogAlbum, CatalogAsset } from './api';
import type { Recipe } from './editor/recipe';

export type Op =
	| { kind: 'fav' | 'arc' | 'still'; ids: string[]; value: boolean }
	| { kind: 'delete'; ids: string[] }
	/** quarter turns of one photo, clockwise + (shown turned on screen until sent) */
	| { kind: 'rotate'; ids: [string]; turns: number; goal?: Goal }
	| { kind: 'albumAdd' | 'albumRemove'; albumId: number; ids: string[] }
	| { kind: 'albumRename'; albumId: number; title: string }
	| { kind: 'albumDelete'; albumId: number };

/** What a rotation leads to, kept just before it is sent: a photo's recipe, a video's quarter turns. */
export type Goal = Recipe | number;

/** An op as stored: `n` orders them (and tells the one being sent apart). */
export type Entry = Op & { n: number };

/** Photos an op changes (album rename and delete: none). */
export const opIds = (op: Op): string[] => ('ids' in op ? op.ids : []);

/** What an op's order matters for: changes to the same photo or album go one after another. */
export const opKeys = (op: Op): string[] => ('albumId' in op ? [...opIds(op), `album:${op.albumId}`] : opIds(op));

/** `list` with `op` added: earlier waiting changes it makes pointless are trimmed (`busy`: the entries
 *  being sent, left alone). */
export function coalesce(list: Entry[], op: Op, n: number, busy: ReadonlySet<number> = new Set()): Entry[] {
	// one waiting rotation per photo, where it was first given: the turns add up (a full turn is none)
	if (op.kind === 'rotate') {
		const id = op.ids[0];
		// (not into one that was sent before and may have arrived: it has its goal)
		const i = list.findIndex((e) => e.kind === 'rotate' && e.ids[0] === id && !busy.has(e.n) && e.goal === undefined);
		if (i >= 0) {
			const e = list[i] as Entry & { kind: 'rotate' };
			const turns = e.turns + op.turns;
			return turns % 4 === 0 ? list.filter((_, j) => j !== i) : list.map((x, j) => (j === i ? { ...e, turns } : x));
		}
	}
	const out: Entry[] = [];
	const ids = new Set(opIds(op));
	for (const e of list) {
		if (busy.has(e.n)) {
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
export type Sender = (op: Entry) => Promise<void>;
/** Whether an error means the server wasn't reached (the change waits) rather than refused it. */
export type LostCheck = (e: unknown) => boolean;

class Outbox {
	/** Changes the server hasn't confirmed, oldest first. */
	entries = $state<Entry[]>([]);
	/** Those being sent as they were made (the others wait for the server). */
	private direct = $state.raw<ReadonlySet<number>>(new Set());
	private next = 1;
	private sending: number | undefined;
	private flushing: Promise<boolean> | null = null;
	private store: { get(): Promise<Entry[] | undefined>; put(list: Entry[]): Promise<void> } | null = null;

	/** How many wait for the server (not those just being sent). */
	get count() {
		return this.entries.filter((e) => !this.direct.has(e.n)).length;
	}

	private get busy(): ReadonlySet<number> {
		return this.sending === undefined ? this.direct : new Set([...this.direct, this.sending]);
	}

	/** Reads the waiting changes kept on the device. */
	async load(store: NonNullable<Outbox['store']>) {
		this.store = store;
		try {
			// changes made in this session before loading finished stay after the stored ones
			this.adopt((await store.get()) ?? []);
		} catch {
			/* no IndexedDB (private mode): kept in memory only */
		}
	}

	/** Takes over changes an earlier session (or a closed tab) left: they come before this one's. */
	adopt(list: Entry[]) {
		this.entries = [...list.map((e) => ({ ...e, n: this.next++ })), ...this.entries];
	}

	private async save() {
		await this.store?.put($state.snapshot(this.entries) as Entry[]).catch(() => {});
	}

	/** Keeps a change to send later. */
	async add(op: Op) {
		this.entries = coalesce(this.entries, op, this.next++, this.busy);
		await this.save();
	}

	/** Keeps a change that is being sent now, until `done` (or `release`: it waits). Returns its number. */
	begin(op: Op): number {
		const n = this.next++;
		this.direct = new Set([...this.direct, n]);
		this.entries = coalesce(this.entries, op, n, this.busy);
		void this.save();
		return n;
	}

	/** The server has the change (or refused it). */
	async done(n: number) {
		const had = this.entries.length;
		this.entries = this.entries.filter((e) => e.n !== n);
		this.release(n);
		if (this.entries.length !== had) await this.save();
	}

	/** The change being sent didn't get through: it waits with the others. */
	release(n: number) {
		if (this.direct.has(n)) this.direct = new Set([...this.direct].filter((x) => x !== n));
	}

	/** Whether an earlier change to the same photos or album waits (it goes first). */
	blocked(n: number): boolean {
		const at = this.entries.findIndex((e) => e.n === n);
		if (at < 0) return false;
		const keys = new Set(opKeys(this.entries[at]));
		return this.entries.slice(0, at).some((e) => !this.direct.has(e.n) && opKeys(e).some((k) => keys.has(k)));
	}

	goal(n: number): Goal | undefined {
		const e = this.entries.find((x) => x.n === n);
		return e?.kind === 'rotate' ? ($state.snapshot(e.goal) as Goal | undefined) : undefined;
	}

	/** Keeps what a rotation leads to, before it is sent. */
	async setGoal(n: number, goal: Goal) {
		this.entries = this.entries.map((e) => (e.n === n && e.kind === 'rotate' ? { ...e, goal } : e));
		await this.save();
	}

	/** Takes photos out of waiting deletions (an Undo before they reached the server); returns those
	 *  that were waiting. */
	async undelete(ids: string[]): Promise<string[]> {
		const want = new Set(ids);
		const found: string[] = [];
		const busy = this.busy;
		this.entries = this.entries.flatMap((e) => {
			if (e.kind !== 'delete' || busy.has(e.n)) return [e];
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
				for (;;) {
					const e = this.entries.find((x) => !this.direct.has(x.n));
					if (!e) break;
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

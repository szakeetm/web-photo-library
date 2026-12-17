// Keep a whole Live Photos category as still, or make it all Live again (the batch buttons of
// Live Photos › Objects and › Kept still), with an Undo afterwards. Only the database changes, so
// everything stays reversible; Undo reverts exactly the photos the batch changed.
import { setStill } from './state.svelte.ts';
import { mayChange, onChangeGiven, reportError } from './changeQueue.svelte.ts';
import { hint } from './hint.svelte.ts';

/** Photos per request: a few thousand go in a few requests, not one huge one. */
const CHUNK = 500;

class StillBatch {
	/** A batch in progress. */
	busy = $state<{ done: number; total: number; still: boolean } | null>(null);
	/** The Undo bar after a batch: until something else is changed. */
	undo = $state<{ text: string; ids: string[]; still: boolean } | null>(null);

	constructor() {
		onChangeGiven(() => {
			if (!this.busy) this.undo = null;
		});
	}

	/** Changes `ids` in chunks; resolves with the ids changed (all of them unless it failed midway). */
	private async apply(ids: string[], still: boolean): Promise<string[]> {
		const done: string[] = [];
		this.busy = { done: 0, total: ids.length, still };
		try {
			for (let i = 0; i < ids.length; i += CHUNK) {
				const part = ids.slice(i, i + CHUNK);
				await setStill(part, still);
				done.push(...part);
				this.busy = { done: done.length, total: ids.length, still };
			}
		} catch (e) {
			reportError(e, still ? "Couldn't keep them all as still: " : "Couldn't make them all Live again: ");
		} finally {
			this.busy = null;
		}
		return done;
	}

	/** After asking: keeps all of `ids` as still (`still`) or makes them Live again. */
	async run(ids: string[], still: boolean) {
		if (!ids.length || this.busy) return;
		const n = ids.length.toLocaleString();
		const what = ids.length === 1 ? 'this Live Photo' : `these ${n} Live Photos`;
		const question = still
			? `Keep ${what} as still?\n\nThey show as still photos and exports leave their movie out. The original files aren't changed, and Undo or Kept still makes them Live again.`
			: `Make ${what} Live again?\n\nThey play again and exports include their movie.`;
		if (!confirm(question) || !mayChange(ids, true)) return;
		const done = await this.apply(ids, still);
		if (!done.length) return;
		const m = done.length.toLocaleString();
		this.undo = {
			text: still ? `Kept ${m} Live Photo${done.length === 1 ? '' : 's'} as still` : `Made ${m} Live Photo${done.length === 1 ? '' : 's'} Live again`,
			ids: done,
			still
		};
	}

	async undoLast() {
		const u = this.undo;
		if (!u || this.busy) return;
		this.undo = null;
		const back = await this.apply(u.ids, !u.still);
		if (back.length) hint.show('Undone');
		// what couldn't be undone (the server is unreachable) can still be
		if (back.length < u.ids.length) {
			const done = new Set(back);
			this.undo = { ...u, ids: u.ids.filter((i) => !done.has(i)) };
		}
	}

	dismiss() {
		this.undo = null;
	}
}

export const stillBatch = new StillBatch();

// The text in photos and their descriptions, kept on the device so search finds it at once and offline
// and the info panel can show it (a few MB, downloaded after the catalog; then only what changed).
import { api } from './api';
import { db } from './db';
import { spaced } from './localSearch';
import { net } from './net.svelte';
import { app, onSynced } from './state.svelte';

// (textsMeta and texts, the first version's, held only the words to search)
const META = 'textsMeta2';
const TEXTS = 'texts2';
interface TextsMeta {
	catalogId: string;
	seq: number;
}

class PhotoTexts {
	/** By photo id, prepared for matching; null until loaded (`load`) or when not on this device yet. */
	texts = $state.raw<ReadonlyMap<string, string> | null>(null);
	/** Search was opened: keep them in memory from then on (not before: launching stays quick). */
	private wanted = false;
	/** As the server sent them, by photo id (once something needed them). */
	private raw: Map<string, string> | null = null;
	private syncing = false;
	private started = false;

	start() {
		if (this.started) return;
		this.started = true;
		onSynced(() => void this.sync());
		void this.sync(); // the launch's own sync may be over already
	}

	async load() {
		if (this.wanted) return;
		this.wanted = true;
		try {
			const raw = await this.stored();
			this.texts ??= raw && new Map([...raw].map(([id, t]) => [id, spaced(t)]));
		} catch {
			this.wanted = false; // no IndexedDB (private mode): the server searches the text
		}
	}

	private async stored() {
		return (this.raw ??= ((await (await db()).get('meta', TEXTS)) as Map<string, string> | undefined) ?? null);
	}

	/** A photo's description and the text in it; null when it has none or they aren't on this device. */
	async of(id: string): Promise<{ description: string; text: string } | null> {
		const t = (await this.stored().catch(() => null))?.get(id);
		if (!t) return null;
		const at = t.indexOf('\x1f');
		return { description: t.slice(0, Math.max(0, at)), text: t.slice(at + 1) };
	}

	/** After each catalog sync: brings the stored texts to the same state. */
	async sync() {
		// on the server's Mac nothing more is kept: its search answers at once
		if (this.syncing || app.local || !net.online || !app.version) return;
		// a few MB the first time: not on a connection that is slow already
		if (net.slow) return;
		this.syncing = true;
		try {
			const d = await db();
			const had = (await d.get('meta', META)) as TextsMeta | undefined;
			if (had && had.catalogId === app.version.catalogId && had.seq >= app.version.seq) return;
			const delta = await api.texts(had?.seq ?? -1, had?.catalogId ?? '');
			const changed = delta.reset || delta.gone.length > 0 || Object.keys(delta.texts).length > 0;
			const tx = d.transaction('meta', 'readwrite');
			const now = (await tx.store.get(META)) as TextsMeta | undefined;
			// another tab stored something meanwhile: this delta doesn't follow from it
			if (now?.seq !== had?.seq || now?.catalogId !== had?.catalogId) return;
			if (changed) {
				const map = delta.reset ? new Map<string, string>() : (((await tx.store.get(TEXTS)) as Map<string, string> | undefined) ?? new Map());
				for (const id of delta.gone) map.delete(id);
				for (const [id, t] of Object.entries(delta.texts)) map.set(id, t);
				tx.store.put(map, TEXTS);
				for (const old of ['texts', 'textsMeta']) tx.store.delete(old);
				tx.store.put({ catalogId: delta.catalogId, seq: delta.seq } satisfies TextsMeta, META);
				await tx.done;
				if (this.raw || this.wanted) this.raw = map;
				if (this.wanted) {
					// (null: still being loaded, or none until now)
					const all = delta.reset || !this.texts;
					const words = new Map(all ? [] : this.texts);
					for (const id of delta.gone) words.delete(id);
					for (const [id, t] of all ? map : Object.entries(delta.texts)) words.set(id, spaced(t));
					this.texts = words;
				}
			} else {
				tx.store.put({ catalogId: delta.catalogId, seq: delta.seq } satisfies TextsMeta, META);
				await tx.done;
			}
		} catch {
			/* offline, or nowhere to store them: the next sync tries again */
		} finally {
			this.syncing = false;
		}
	}
}

export const photoTexts = new PhotoTexts();

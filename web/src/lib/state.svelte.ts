import { version } from '$app/env';
import { SvelteMap } from 'svelte/reactivity';
import { api, ApiError, thumbUrl, previewUrl, onServerApiVersion, CLIENT_API_VERSION, CATALOG_FORMAT, type CatalogAsset, type DateChange, type CatalogAlbum, type CatalogPerson, type CatalogPlace, type FolderNode, type ImageFmt, type ServerInfo, type TrashItem, type DownloadProgress } from './api';
import { supportsHeic } from './heic';
import { isFirefox } from './platform';
import { sortByLocalTime } from './dates';
import { buildIndex } from './assetIndex';
import { net } from './net.svelte';
import { OfflineError, queued } from './changeQueue.svelte';
import { outbox, applyToAlbums, applyToAssets, OUTBOX_KEY, type Entry, type Op } from './outbox.svelte';
import { hint } from './hint.svelte';
export { mayChange, isChanging, queued, changesSettled, reportError, pendingOps, OfflineError } from './changeQueue.svelte';
import { loadReplica, mergeAlbums, mergeAssets, saveDelta, saveSnapshot } from './replica';
import { db, type CatalogMeta } from './db';
import { emptyRecipe, isIdentity, normalize } from './editor/recipe';
import { rotateClockwise, rotateCounterClockwise } from './editor/geometry';

/** Listeners run after every successful sync (e.g. downloaded albums re-check their photos). */
const afterSync = new Set<() => void>();
export function onSynced(fn: () => void) {
	afterSync.add(fn);
	return () => afterSync.delete(fn);
}

class AppState {
	/** All photos, oldest first (Photos-style: newest at the bottom). */
	assets = $state.raw<CatalogAsset[]>([]);
	folders = $state.raw<FolderNode[]>([]);
	albums = $state.raw<CatalogAlbum[]>([]);
	/** People with at least one photo (named first); hidden ones included (flag). */
	people = $state.raw<CatalogPerson[]>([]);
	places = $state.raw<CatalogPlace[]>([]);
	placeById = $derived(new Map(this.places.map((p) => [p.id, p])));
	personById = $derived(new Map(this.people.map((p) => [p.id, p])));
	uploadsConfigured = $state(false);
	byId = $derived(new Map(this.assets.map((a) => [a.id, a])));
	/** Favourites, videos, photos per folder/place/person…: built once per catalog change. */
	index = $derived(buildIndex(this.assets));
	folderById = $derived(new Map(this.folders.map((f) => [f.id, f])));
	/** Deleted uploads (most recent first); loaded from the server, not kept offline. */
	trash = $state.raw<TrashItem[]>([]);
	trashById = $derived(new Map(this.trash.map((t) => [t.asset.id, t.asset])));

	/** A photo in the library or in the Trash (thumbnails and the viewer show both). */
	lookup(id: string): CatalogAsset | undefined {
		return this.byId.get(id) ?? this.trashById.get(id);
	}

	async loadTrash() {
		if (!net.online) return;
		try {
			this.trash = await api.trash();
		} catch {
			// keep the last list
		}
	}

	/** An uploaded photo: every copy of it is in the uploads folder (only those can be deleted). */
	isUpload(id: string): boolean {
		const a = this.byId.get(id);
		return !!a && a.folders.length > 0 && a.folders.every((f) => this.folderById.get(f)?.root === 'uploads');
	}
	fmt = $state<ImageFmt>('jpeg');
	loaded = $state(false);
	/** The server says this browser runs on its own Mac. */
	serverLocal = $state(false);
	/** Settings switch for testing: behave like a remote device even on the server's Mac. */
	forceRemote = $state(typeof localStorage !== 'undefined' && localStorage.getItem('photos.forceRemote') === '1');
	/**
	 * Local mode (on the server's Mac): photos and videos come straight from its disk, so the app keeps no
	 * cache or offline downloads of its own, plays videos from the original and offers Reveal in Finder.
	 */
	local = $derived(this.serverLocal && !this.forceRemote);

	/** The map style chosen in Settings: the last one heard of until the server answers. */
	private lastMapStyle = $state(typeof localStorage !== 'undefined' ? localStorage.getItem('photos.mapStyle') : null);
	get mapStyle(): string {
		return this.server?.mapStyleURL ?? this.lastMapStyle ?? 'https://tiles.openfreemap.org/styles/liberty';
	}
	private rememberMapStyle(url: string | null | undefined) {
		if (!url || url === this.lastMapStyle) return;
		this.lastMapStyle = url;
		try {
			localStorage.setItem('photos.mapStyle', url);
		} catch {
			/* private mode */
		}
	}

	setForceRemote(on: boolean) {
		this.forceRemote = on;
		if (on) localStorage.setItem('photos.forceRemote', '1');
		else localStorage.removeItem('photos.forceRemote');
		syncLocalMode(this.local);
	}
	/** The full catalog download in progress (first install, or after a reset), else null. */
	download = $state<DownloadProgress | null>(null);
	error = $state<string | null>(null);
	libraryConfigured = $state(true);
	server = $state<ServerInfo | null>(null);
	readonly clientVersion = version;
	/** True when this app doesn't match the server (API or payload format): the user must update. */
	updateRequired = $state(false);
	/** The server has a newer web app than this one (found by the sync check, so it is noticed when
	 *  the app comes back on screen instead of only by SvelteKit's 5-minute check). */
	newWebVersion = $state(false);
	/** A sync the user should see (launch, back on screen, every half minute, back online): 'reaching'
	 *  while the server is asked whether it is there, 'updating' while the changes are fetched. */
	sync = $state<'reaching' | 'updating' | null>(null);
	/** What such a sync brought from the server (shown briefly at the top). */
	synced = $state<{ added: number; removed: number; changed: number; at: number } | null>(null);

	constructor() {
		onServerApiVersion((serverApi, refused) => {
			if (refused || serverApi !== CLIENT_API_VERSION) this.updateRequired = true;
		});
	}
	private started = false;
	private meta: CatalogMeta | null = null;
	/** Which state of which database the catalog shown is. */
	get version(): { catalogId: string; seq: number } | null {
		return this.meta;
	}
	/** The albums as the server has them; `albums` shows them with the changes still waiting (outbox). */
	private serverAlbums: CatalogAlbum[] = [];
	private syncing: Promise<void> | null = null;
	private again = false;
	private announce = false;
	private checking = false;

	/** Opens the device copy; `synced` settles when the first sync with the server is over. Nothing the
	 *  app shows waits for that one: a server that is reached can still take a minute to answer. */
	async init(): Promise<{ synced: Promise<void> }> {
		if (this.started) return { synced: this.syncing ?? Promise.resolve() };
		this.started = true;
		net.start();
		// Ask the browser not to clear the device copy and image cache under storage pressure. Safari and
		// Chrome decide on their own; Firefox would ask the user, unprompted, so there it waits for a
		// download for offline use or Settings → Keep on this device.
		if (!isFirefox) navigator.storage?.persist?.()?.catch(() => {});
		// Not when the sync's own health check found the server again: that sync goes on to fetch the
		// changes, and another one queued behind it would ask for them twice.
		net.onReconnect(() => {
			if (!this.checking) this.reload(true);
		});
		// Changes made on another device: the server is asked for what changed (a small delta) when
		// the app comes back to the screen (iOS resumes a Home Screen app instead of restarting it)
		// and every half minute while it is on screen.
		let lastSync = Date.now();
		const refresh = (minAge: number) => {
			if (document.visibilityState !== 'visible' || !net.online || Date.now() - lastSync < minAge) return;
			lastSync = Date.now();
			this.reload(true);
		};
		document.addEventListener('visibilitychange', () => refresh(2_000));
		window.addEventListener('focus', () => refresh(2_000));
		window.addEventListener('pageshow', () => refresh(2_000));
		setInterval(() => refresh(25_000), 30_000);
		// Show the device copy immediately (works offline), then bring it up to date.
		const [heic, replica] = await Promise.all([
			supportsHeic(),
			loadReplica(CATALOG_FORMAT).catch(() => null), // no IndexedDB (private mode): online only
			loadOutbox()
		]);
		this.fmt = heic ? 'heic' : 'jpeg';
		if (replica) {
			this.meta = replica.meta;
			this.assets = withPending(sortByLocalTime(replica.assets));
			this.folders = replica.folders;
			this.serverAlbums = replica.albums;
			this.albums = applyToAlbums(replica.albums, outbox.entries);
			this.people = replica.people;
			this.places = replica.places;
			this.loaded = true;
		}
		return { synced: this.reload(true) };
	}

	/** Brings the catalog up to date with the server (delta when possible). Concurrent calls coalesce.
	 *  `announce`: show it at the top (a sync the user didn't cause; after their own changes it stays quiet). */
	reload(announce = false): Promise<void> {
		if (announce) this.announce = true;
		if (this.syncing) {
			this.again = true;
			return this.syncing;
		}
		this.syncing = (async () => {
			do {
				this.again = false;
				const shown = this.announce;
				this.announce = false;
				await this.syncOnce(shown);
			} while (this.again);
		})().finally(() => (this.syncing = null));
		return this.syncing;
	}

	private async syncOnce(shown: boolean) {
		try {
			if (shown) this.sync = 'reaching';
			this.checking = true;
			const health = await net.check().finally(() => (this.checking = false));
			if (!health) {
				// Offline: keep showing the device copy.
				this.error = this.meta ? null : "Can't reach the server.";
				return;
			}
			this.server = health;
			this.rememberMapStyle(health.mapStyleURL);
			if (health.webVersion && health.webVersion !== this.clientVersion) this.newWebVersion = true;
			this.libraryConfigured = health.libraryConfigured;
			this.uploadsConfigured = health.uploadsConfigured;
			if (this.serverLocal !== (health.local === true)) {
				this.serverLocal = health.local === true;
				syncLocalMode(this.local);
			}
			if (health.apiVersion !== CLIENT_API_VERSION) {
				this.updateRequired = true;
				return;
			}
			// changes made offline go first, so the changes asked for next include them
			if (outbox.count) await flushOutbox();
			if (shown) this.sync = 'updating';
			const delta = this.meta ? await api.changes(this.meta.seq, this.meta.catalogId, this.meta.hashes) : null;
			if (delta && !delta.reset) {
				if (delta.format !== CATALOG_FORMAT) {
					this.updateRequired = true;
					return;
				}
				if (delta.seq !== this.meta!.seq || delta.assets.length || delta.deleted.length) {
					if (shown) {
						const had = this.byId;
						const n = { added: 0, removed: 0, changed: 0, at: Date.now() };
						for (const a of delta.assets) {
							if (had.has(a.id)) n.changed++;
							else n.added++;
						}
						for (const id of delta.deleted) if (had.has(id)) n.removed++;
						if (n.added || n.removed || n.changed) this.synced = n;
					}
					if (delta.assets.length || delta.deleted.length) this.assets = withPending(sortByLocalTime(mergeAssets(this.assets, delta)));
					if (delta.folders) this.folders = delta.folders;
					const albums = mergeAlbums(this.serverAlbums, delta);
					this.serverAlbums = albums;
					this.albums = applyToAlbums(albums, outbox.entries);
					if (delta.people) this.people = delta.people;
					if (delta.places) this.places = delta.places;
					this.meta = { format: delta.format, catalogId: delta.catalogId, seq: delta.seq, hashes: delta.hashes ?? this.meta!.hashes };
					await saveDelta(delta, albums).catch(() => {});
				}
			} else {
				this.download = { received: 0, total: 0 };
				let snap;
				try {
					snap = await api.catalog((p) => (this.download = p));
				} finally {
					this.download = null;
				}
				if (snap.format !== CATALOG_FORMAT) {
					this.updateRequired = true;
					return;
				}
				// downloaded over many seconds: changes made meanwhile and not yet saved stay shown
				this.assets = withPending(sortByLocalTime(snap.assets));
				this.folders = snap.folders;
				this.serverAlbums = snap.albums;
				this.albums = applyToAlbums(snap.albums, outbox.entries);
				this.people = snap.people;
				this.places = snap.places;
				this.meta = { format: snap.format, catalogId: snap.catalogId, seq: snap.seq, hashes: snap.hashes };
				await saveSnapshot(snap).catch(() => {});
			}
			this.error = null;
			this.loadTrash();
			for (const fn of afterSync) fn();
		} catch (e) {
			if (net.online) this.error = e instanceof Error ? e.message : String(e);
		} finally {
			if (shown) this.sync = null;
			this.loaded = true;
		}
	}

	/** Shows the albums again as the server has them plus the changes still waiting. */
	showAlbums() {
		this.albums = applyToAlbums(this.serverAlbums, outbox.entries);
	}

	/** After waiting changes were refused: the photos as the device copy has them plus those still waiting. */
	async resetFromReplica() {
		const replica = await loadReplica(CATALOG_FORMAT).catch(() => null);
		if (replica) this.assets = withPending(sortByLocalTime(replica.assets));
		this.showAlbums();
	}

	/** Replaces one asset in memory (e.g. right after an edit), ahead of the next sync. */
	patchAsset(a: CatalogAsset) {
		this.assets = this.assets.map((x) => (x.id === a.id ? a : x));
	}
}

/** Sets a field of some photos in memory (an optimistic update or its undoing). */
function patchAssets(ids: string[], patch: Partial<CatalogAsset>) {
	const set = new Set(ids);
	app.assets = app.assets.map((a) => (set.has(a.id) ? { ...a, ...patch } : a));
}

/** Changes shown before the server has them (a patch, or null: deleted), so a catalog that arrives
 *  meanwhile (a full download takes seconds) doesn't undo them on screen. The newest change per photo wins. */
const pending = new Map<string, { patch: Partial<CatalogAsset> | null; token: symbol }>();

function withPending(list: CatalogAsset[]): CatalogAsset[] {
	list = applyToAssets(list, outbox.entries);
	if (!pending.size) return list;
	const out: CatalogAsset[] = [];
	for (const a of list) {
		const p = pending.get(a.id);
		if (!p) out.push(a);
		else if (p.patch) out.push({ ...a, ...p.patch });
	}
	return out;
}

/** Shows `patch` (null: hides) on `ids` while `op` runs. */
async function whilePending<T>(ids: string[], patch: Partial<CatalogAsset> | null, op: () => Promise<T>): Promise<T> {
	const token = Symbol();
	for (const id of ids) pending.set(id, { patch, token });
	try {
		return await op();
	} finally {
		for (const id of ids) if (pending.get(id)?.token === token) pending.delete(id);
	}
}

// ---- Changes that also work offline (kept in the outbox until the server is back) ----------------

async function loadOutbox() {
	await outbox.load({
		get: async () => (await (await db()).get('meta', OUTBOX_KEY)) as Entry[] | undefined,
		put: async (list) => void (await (await db()).put('meta', list, OUTBOX_KEY))
	});
	// rotations made offline in an earlier session: shown turned until they are sent
	for (const e of outbox.entries) if (e.kind === 'rotate') addTurn(e.ids[0], e.turns);
}

/** The server wasn't reached (or didn't answer): the change can wait and be sent again. */
export function isLost(e: unknown): boolean {
	return (
		e instanceof OfflineError ||
		e instanceof TypeError ||
		(e instanceof DOMException && (e.name === 'TimeoutError' || e.name === 'NetworkError')) ||
		(e instanceof ApiError && e.status >= 502 && e.status <= 504)
	);
}

/** Sends one waiting change (after earlier changes to the same photos). */
function sendOp(op: Op): Promise<unknown> {
	switch (op.kind) {
		case 'fav':
			return queued(op.ids, () => api.setFavorite(op.ids, op.value));
		case 'arc':
			return queued(op.ids, () => api.setArchived(op.ids, op.value));
		case 'still':
			return queued(op.ids, () => api.setStill(op.ids, op.value));
		case 'delete':
			return queued(op.ids, () => api.deletePhotos(op.ids));
		case 'albumAdd':
			return queued(op.ids, () => api.albumAssets(op.albumId, { add: op.ids }));
		case 'albumRemove':
			return queued(op.ids, () => api.albumAssets(op.albumId, { remove: op.ids }));
		case 'albumRename':
			return api.updateAlbum(op.albumId, { title: op.title });
		case 'albumDelete':
			return api.deleteAlbum(op.albumId);
		case 'rotate': {
			const [id] = op.ids;
			return queued([id], async () => {
				const { asset } = await turnPhotoBy(id, op.turns);
				await swapTurned(id, asset, op.turns, true);
			});
		}
	}
}

/** Sends the changes made offline; one the server refuses is dropped (and said so), and the screen
 *  goes back to what the server has for it. */
async function flushOutbox() {
	let dropped = 0;
	await outbox.flush(
		async (op) => void (await sendOp(op)),
		isLost,
		(op) => {
			dropped++;
			if (op.kind === 'rotate') addTurn(op.ids[0], -op.turns); // back as the server has it
		}
	);
	if (dropped) {
		hint.show(`${dropped === 1 ? 'A change' : `${dropped} changes`} made offline couldn't be saved (changed on another device meanwhile?).`, 6000);
		await app.resetFromReplica();
	}
}

/** Sends a change now; or keeps it for later when the server can't be reached, or when changes made
 *  offline are still waiting (they go first). True when the server has it now. */
async function deliver(op: Op, now: () => Promise<unknown>): Promise<boolean> {
	if (!net.online || outbox.count) {
		await outbox.add(op);
		if (net.online) void app.reload();
		return false;
	}
	try {
		await now();
		return true;
	} catch (e) {
		if (!isLost(e)) throw e;
		await outbox.add(op);
		return false;
	}
}

/** Favourite / unfavourite: shown at once, saved in turn (later when offline). */
export async function setFavorite(ids: string[], favorite: boolean) {
	const was = new Map(ids.map((i) => [i, app.byId.get(i)?.fav ?? false]));
	patchAssets(ids, { fav: favorite });
	try {
		const now = await deliver({ kind: 'fav', ids, value: favorite }, () =>
			whilePending(ids, { fav: favorite }, () => queued(ids, () => api.setFavorite(ids, favorite)))
		);
		if (!now) return;
	} catch (e) {
		// only these photos go back (other changes made meanwhile stay)
		const byId = app.byId;
		for (const f of [true, false]) patchAssets([...was].filter(([i, w]) => w === f && byId.get(i)?.fav === favorite).map(([i]) => i), { fav: f });
		throw e;
	}
	app.reload(); // persist to the device copy
}

/** Keep Live Photos as stills, or make them Live again: shown at once, saved in turn. Only photos
 *  that have a movie change. */
export async function setStill(ids: string[], still: boolean) {
	const chosen = ids.filter((i) => {
		const a = app.byId.get(i);
		return a && (still ? a.live : a.st);
	});
	if (!chosen.length) return;
	const flags = (s: boolean) => ({ live: s ? undefined : true, st: s ? true : undefined });
	patchAssets(chosen, flags(still));
	try {
		const now = await deliver({ kind: 'still', ids: chosen, value: still }, () =>
			whilePending(chosen, flags(still), () => queued(chosen, () => api.setStill(chosen, still)))
		);
		if (!now) return;
	} catch (e) {
		const byId = app.byId;
		patchAssets(chosen.filter((i) => !!byId.get(i)?.st === still), flags(!still));
		throw e;
	}
	app.reload();
}

/** Archive / unarchive (out of the Library view only): shown at once, saved in turn. */
export async function setArchived(ids: string[], archived: boolean) {
	const was = new Map(ids.map((i) => [i, app.byId.get(i)?.arc ?? false]));
	patchAssets(ids, { arc: archived || undefined });
	try {
		const now = await deliver({ kind: 'arc', ids, value: archived }, () =>
			whilePending(ids, { arc: archived || undefined }, () => queued(ids, () => api.setArchived(ids, archived)))
		);
		if (!now) return;
	} catch (e) {
		const byId = app.byId;
		for (const f of [true, false]) {
			patchAssets([...was].filter(([i, w]) => w === f && (byId.get(i)?.arc ?? false) === archived).map(([i]) => i), { arc: f || undefined });
		}
		throw e;
	}
	app.reload();
}

/** Quarter turns (clockwise +) shown on screen ahead of the server: the thumbnail and the viewer
 *  turn the picture they have at once, and the turn is dropped when the new rendition is loaded. */
export const pendingTurns = new SvelteMap<string, number>();
const addTurn = (id: string, d: number) => {
	const n = (pendingTurns.get(id) ?? 0) + d;
	if (n) pendingTurns.set(id, n);
	else pendingTurns.delete(id);
};

/** A thumbnail's previous picture (turned on the client), kept on top while its new rendition loads. */
export const thumbGhosts = new SvelteMap<string, { src: string; turn: number }>();

/** Loads an image into the browser's cache (errors ignored). */
function preload(url: string) {
	return new Promise<void>((resolve) => {
		const img = new Image();
		img.onload = () => img.decode().catch(() => {}).finally(resolve);
		img.onerror = () => resolve();
		img.src = url;
	});
}

/** Turns photos a quarter turn without opening the editor: the current edit (crop included) turns
 * with the image and is saved as a new edit version. A video's rotation is kept on the server (applied
 * when playing and exporting) and its poster turned. A few are saved at
 * once; the first error is thrown after the rest are done. The picture turns on screen at once;
 * `preview`: also load the viewer's rendition before showing the saved one; `beforeSwap` runs just
 * before a photo's new rendition replaces the turned picture. */
async function turnPhoto(id: string, clockwise: boolean) {
	return turnPhotoBy(id, clockwise ? 1 : -1);
}

/** Turns a photo by `turns` quarter turns (clockwise +) in one saved edit (a video: one call each). */
async function turnPhotoBy(id: string, turns: number): Promise<{ asset: CatalogAsset }> {
	const n = ((turns % 4) + 4) % 4;
	const steps = n === 3 ? [false] : Array.from({ length: n }, () => true);
	if (app.byId.get(id)?.dur != null) {
		let last: { asset: CatalogAsset } | undefined;
		for (const cw of steps) last = await api.rotateVideo(id, cw);
		return last ?? { asset: app.byId.get(id)! };
	}
	const h = await api.edits(id);
	let turned = h.versions.find((v) => v.version === h.current)?.recipe ?? emptyRecipe();
	for (const cw of steps) turned = cw ? rotateClockwise(turned) : rotateCounterClockwise(turned);
	turned = normalize(turned);
	return isIdentity(turned) ? api.revertEdit(id) : api.saveEdit(id, turned);
}

/** Puts a turned photo's new rendition in place of the picture turned on screen: loaded first, then
 *  swapped in together with dropping its `turns` (an old thumbnail stays on top for a moment). */
async function swapTurned(id: string, asset: CatalogAsset, turns: number, preview: boolean, beforeSwap?: (id: string) => void) {
	await Promise.all([preload(thumbUrl(asset.id, asset.ev, app.fmt)), preview ? preload(previewUrl(asset.id, asset.ev, app.fmt)) : null]);
	beforeSwap?.(id);
	const old = app.byId.get(id);
	if (old) {
		const g = { src: thumbUrl(old.id, old.ev, app.fmt), turn: pendingTurns.get(id) ?? 0 };
		thumbGhosts.set(id, g);
		setTimeout(() => thumbGhosts.get(id) === g && thumbGhosts.delete(id), 4000); // never stuck
	}
	app.patchAsset(asset);
	addTurn(id, -turns);
}

export async function rotatePhotos(
	ids: string[],
	clockwise: boolean,
	{ preview = false, beforeSwap }: { preview?: boolean; beforeSwap?: (id: string) => void } = {}
) {
	const photos = ids.filter((i) => app.byId.has(i));
	const d = clockwise ? 1 : -1;
	for (const id of photos) addTurn(id, d);
	let failed: unknown = null;
	const one = async (id: string) => {
		// offline (or earlier offline changes still waiting): the turn stays on screen until it's sent
		const op: Op = { kind: 'rotate', ids: [id], turns: d };
		if (!net.online || outbox.count) {
			await outbox.add(op);
			return;
		}
		const next = queued([id], async () => {
				const { asset } = await turnPhoto(id, clockwise);
				// swap in the new rendition only once it is loaded, together with dropping this turn
				await swapTurned(id, asset, d, preview, beforeSwap);
			}).catch(async (e) => {
				if (isLost(e)) return void (await outbox.add(op));
				addTurn(id, -d);
				throw e;
			});
		return next.catch((e) => (failed ??= e));
	};
	const queue = [...photos];
	await Promise.all(Array.from({ length: Math.min(3, queue.length) }, async () => {
		while (queue.length) await one(queue.shift()!);
	}));
	app.reload(); // persist to the device copy (and send what waits, when online)
	if (failed) throw failed;
	return photos.length;
}

/** Changes the dates of photos (database only; exports write them into the copies). */
export async function changeDates(ids: string[], change: DateChange) {
	applyAssets(await queued(ids, () => api.changeDates(ids, change)));
}

/** Back to the dates read from the files. */
export async function revertDates(ids: string[]) {
	applyAssets(await queued(ids, () => api.revertDates(ids)));
}

function applyAssets(list: CatalogAsset[]) {
	const byId = new Map(list.map((a) => [a.id, a]));
	app.assets = sortByLocalTime(app.assets.map((a) => byId.get(a.id) ?? a));
	app.reload(); // persist to the device copy
}

/** The Trash: deleted uploads (deleted from disk only by hand) and hidden photos (restorable). */
/** Puts photos in the Trash: uploads are moved there, the others only hidden (their files stay). */
export async function deletePhotos(ids: string[]) {
	const set = new Set(ids);
	const removed = app.assets.filter((a) => set.has(a.id));
	app.assets = app.assets.filter((a) => !set.has(a.id));
	try {
		// a sync meanwhile (a rotation's own app.reload()) mustn't bring them back
		const now = await deliver({ kind: 'delete', ids }, () =>
			whilePending(ids, null, () =>
				queued(ids, () => {
					app.assets = app.assets.filter((a) => !set.has(a.id));
					return api.deletePhotos(ids);
				})
			)
		);
		if (!now) return;
	} catch (e) {
		// only these photos come back (other changes made meanwhile stay)
		const have = new Set(app.assets.map((a) => a.id));
		app.assets = sortByLocalTime([...app.assets, ...removed.filter((a) => !have.has(a.id))]);
		throw e;
	}
	await app.reload();
}

export async function restoreFromTrash(ids: string[]) {
	// deleted offline and not sent yet: they just come back
	const back = await outbox.undelete(ids);
	if (back.length) {
		const d = await db();
		const found = (await Promise.all(back.map((i) => d.get('assets', i)))).filter((a): a is CatalogAsset => !!a);
		const have = new Set(app.assets.map((a) => a.id));
		app.assets = sortByLocalTime([...app.assets, ...applyToAssets(found.filter((a) => !have.has(a.id)), outbox.entries)]);
		ids = ids.filter((i) => !back.includes(i));
		if (!ids.length) return;
	}
	const set = new Set(ids);
	const removed = app.trash.filter((t) => set.has(t.asset.id));
	app.trash = app.trash.filter((t) => !set.has(t.asset.id));
	try {
		await queued(ids, () => api.restoreTrash(ids));
	} catch (e) {
		const have = new Set(app.trash.map((t) => t.asset.id));
		app.trash = [...app.trash, ...removed.filter((t) => !have.has(t.asset.id))].sort((a, b) => b.trashedAt.localeCompare(a.trashedAt));
		throw e;
	}
	await app.reload();
}

/** Deletes Trash uploads for good (all of them without ids); hidden photos stay in the Trash. */
export async function deleteForever(ids?: string[]) {
	const set = ids && new Set(ids);
	// only uploads are deleted for good; hidden photos stay in the Trash
	const gone = app.trash.filter((t) => !t.virtual && (set ? set.has(t.asset.id) : true));
	const goneIds = new Set(gone.map((t) => t.asset.id));
	app.trash = app.trash.filter((t) => !goneIds.has(t.asset.id));
	try {
		// all of them: after every change given so far to any photo in the Trash
		await queued(ids ?? gone.map((t) => t.asset.id), () => api.deleteForever(ids));
	} catch (e) {
		const have = new Set(app.trash.map((t) => t.asset.id));
		app.trash = [...app.trash, ...gone.filter((t) => !have.has(t.asset.id))].sort((a, b) => b.trashedAt.localeCompare(a.trashedAt));
		throw e;
	}
	await app.reload();
}

/** Album changes are shown at once and saved in turn (later when offline); a refused one goes back
 *  to what the server has. */
async function changeAlbum(op: Op, now: () => Promise<unknown>) {
	app.albums = applyToAlbums(app.albums, [op]);
	try {
		if (!(await deliver(op, now))) return;
	} catch (e) {
		app.showAlbums();
		throw e;
	}
	await app.reload();
}

export function addToAlbum(albumId: number, ids: string[]) {
	return changeAlbum({ kind: 'albumAdd', albumId, ids }, () => queued(ids, () => api.albumAssets(albumId, { add: ids })));
}

export function removeFromAlbum(albumId: number, ids: string[]) {
	return changeAlbum({ kind: 'albumRemove', albumId, ids }, () => queued(ids, () => api.albumAssets(albumId, { remove: ids })));
}

export function renameAlbum(albumId: number, title: string) {
	return changeAlbum({ kind: 'albumRename', albumId, title }, () => api.updateAlbum(albumId, { title }));
}

/** Deletes albums (not their photos). */
export async function deleteAlbums(albumIds: number[]) {
	for (const albumId of albumIds) await changeAlbum({ kind: 'albumDelete', albumId }, () => api.deleteAlbum(albumId));
}

export async function createAlbum(title: string, ids: string[] = []) {
	const album = await api.createAlbum(title, ids);
	await app.reload();
	return album;
}

/** Tells the service worker (which caches images) whether local mode is on; it remembers it in IndexedDB. */
function syncLocalMode(on: boolean) {
	db()
		.then((d) => d.put('meta', on, 'localMode'))
		.catch(() => {});
	navigator.serviceWorker?.controller?.postMessage({ type: 'localMode', on });
}

export const app = new AppState();

// Downloaded albums and folders: their thumbnails and previews (current edit version, this device's
// format) are pinned in the image cache so they work offline. A folder download covers its subfolders.
// Downloads continue only while the app is open and resume on the next launch; a re-edited photo gets
// its new images pinned and the old ones released. Pin ids: an album's id, −id for a folder, 0 for
// recent photos (a rolling window: photos that leave it are released, unless an album or folder
// download also holds them; their videos are deleted).
import { inFolders, type AssetIndex } from './assetIndex';
import { motionUrl, previewUrl, thumbUrl, videoUrl, type CatalogAlbum, type CatalogAsset, type FolderNode, type ImageFmt } from './api';
import { db, type PinRecord } from './db';
import { cacheAndPin, deleteImages, evictToLimit, getLimit, kindOf, motionKey, NetworkError, NotReadyError, pinnedBy, releasePins, unpin } from './imageCache';
import { net } from './net.svelte';
import { formatBytes } from './format';
import { app, onSynced } from './state.svelte';

/** Every image a downloaded album needs on this device. */
export function albumImageUrls(album: CatalogAlbum, byId: Map<string, CatalogAsset>, fmt: ImageFmt): string[] {
	return imageUrls(album.assetIds, byId, fmt);
}

function imageUrls(ids: Iterable<string>, byId: Map<string, CatalogAsset>, fmt: ImageFmt): string[] {
	const out: string[] = [];
	for (const id of ids) {
		const a = byId.get(id);
		if (!a) continue;
		out.push(thumbUrl(a.id, a.ev, fmt), previewUrl(a.id, a.ev, fmt));
	}
	return out;
}

/** Pin id of the recent photos download. */
export const RECENT_PIN = 0;
/** Windows offered for recent photos, in months. */
export const RECENT_MONTHS = [1, 3, 6, 12];

/** Start of the day `months` months before `now`. */
export function recentCutoff(months: number, now = new Date()): number {
	const d = new Date(now);
	d.setMonth(d.getMonth() - months);
	d.setHours(0, 0, 0, 0);
	return d.getTime();
}

/** Library photos (not archived) taken in the last `months`, newest first. */
export function recentAssets(library: CatalogAsset[], months: number, now = new Date()): CatalogAsset[] {
	const cutoff = recentCutoff(months, now);
	return library.filter((a) => Date.parse(a.t) >= cutoff).sort((a, b) => Date.parse(b.t) - Date.parse(a.t));
}

/** Which extras of the recent photos are kept. */
export interface RecentExtras {
	videos: boolean;
	/** Live Photo motion */
	motion: boolean;
}
export const recentExtras = (r: NonNullable<PinRecord['recent']>): RecentExtras => ({ videos: r.videos, motion: r.motion ?? r.videos });

/** What recent photos keep: thumbnails and previews; with `videos` the playable videos, with `motion`
 *  the Live Photo motion (all of the newest photos first, so the newest are offline soonest). */
export function recentImageUrls(assets: CatalogAsset[], fmt: ImageFmt, { videos, motion }: RecentExtras): string[] {
	const out = imageUrls(assets.map((a) => a.id), new Map(assets.map((a) => [a.id, a])), fmt);
	for (const a of assets) {
		if (a.dur != null) {
			if (videos) out.push(videoUrl(a.id));
		} else if (a.live && motion) out.push(motionKey(a.id));
	}
	return out;
}

/** Where a cache key is fetched from: a motion clip is kept under one key for every browser, but
 *  fetched as this browser plays it. */
const fetchUrl = (key: string) => (key.endsWith('/motion') ? motionUrl(key.split('/')[3]) : key);

/** `folder` and all folders below it. */
export function folderSubtree(folder: FolderNode, folders: FolderNode[]): Set<number> {
	const children = new Map<number, number[]>();
	for (const f of folders) if (f.parentId != null) children.set(f.parentId, [...(children.get(f.parentId) ?? []), f.id]);
	const out = new Set<number>();
	const stack = [folder.id];
	while (stack.length) {
		const id = stack.pop()!;
		if (out.has(id)) continue;
		out.add(id);
		stack.push(...(children.get(id) ?? []));
	}
	return out;
}

/** Ids of the photos in `folder` and its subfolders. */
export function folderAssetIds(folder: FolderNode, folders: FolderNode[], ix: AssetIndex): string[] {
	return inFolders(ix, folderSubtree(folder, folders)).map((a) => a.id);
}

/** Downloads above this many photos ask first. */
export const LARGE_DOWNLOAD = 500;
/** Rough device space per photo (thumbnail + 2048 px preview). */
const BYTES_PER_PHOTO = 0.45e6;

/** Asks before a large download; true to go ahead. */
export function confirmDownload(title: string, photos: number, nested = false): boolean {
	if (photos <= LARGE_DOWNLOAD) return true;
	const size = photos * BYTES_PER_PHOTO;
	const approx = formatBytes(size);
	return confirm(
		`“${title}” has ${photos.toLocaleString()} photos${nested ? ' (including subfolders)' : ''}.\n` +
			`Downloading keeps about ${approx} on this device, and takes a while: keep the app open until it finishes.\n\nDownload?`
	);
}

export const folderPinId = (folder: FolderNode) => -folder.id;

/** Share of a download done, 0…1 (images, i.e. thumbnails and previews). */
export const pinProgress = (p: PinRecord) => (p.state === 'done' ? 1 : p.total ? Math.min(1, p.done / p.total) : 0);


/** "Downloading 42%", "Download paused 42%" (offline) or "Downloaded (120 MB)". */
export function pinStatus(p: PinRecord, online: boolean): string {
	if (p.state === 'downloading') return `${online ? 'Downloading' : 'Download paused'} ${Math.floor(pinProgress(p) * 100)}%`;
	return `Downloaded${p.bytes ? ` (${formatBytes(p.bytes)})` : ''}`;
}

const CONCURRENCY = 4;
const LAUNCH_DELAY_MS = 8000;

class Pins {
	/** Downloaded (or downloading) albums by id. */
	records = $state<Record<number, PinRecord>>({});
	private running: Promise<void> | null = null;
	private rerun = false;
	private started = false;
	/** What each finished download covered when it was last checked in full (this session). */
	private verified = new Map<number, string[]>();

	async start() {
		if (this.started) return;
		this.started = true;
		try {
			const all = await (await db()).getAll('pins');
			this.records = Object.fromEntries(all.map((p) => [p.albumId, p]));
		} catch {
			return;
		}
		// Not while the app opens: the check uses the database the first thumbnails are read from.
		setTimeout(() => {
			onSynced(() => this.reconcile());
			this.reconcile();
		}, LAUNCH_DELAY_MS);
	}

	has(albumId: number) {
		return albumId in this.records;
	}

	async download(album: CatalogAlbum) {
		await this.begin(album.id, album.title);
	}

	/** The recent photos download, or undefined when off. */
	get recent(): PinRecord | undefined {
		return this.records[RECENT_PIN];
	}

	/** Keeps the photos of the last `months` on this device (with the extras chosen);
	 *  null turns it off. */
	async setRecent(months: number | null, { videos, motion }: RecentExtras) {
		if (months == null) return this.remove(RECENT_PIN);
		const prev = this.recent;
		if (prev?.recent?.months === months) {
			const had = recentExtras(prev.recent);
			if (had.videos === videos && had.motion === motion) return;
		}
		navigator.storage?.persist?.().catch(() => {});
		await this.save({
			albumId: RECENT_PIN,
			title: 'Recent photos',
			recent: { months, videos, motion },
			state: 'downloading',
			total: 0,
			done: 0,
			bytes: 0,
			updatedAt: Date.now()
		});
		this.verified.delete(RECENT_PIN);
		this.reconcile();
	}

	async downloadFolder(folder: FolderNode, title: string) {
		await this.begin(folderPinId(folder), title, { root: folder.root, relPath: folder.relPath });
	}

	private async begin(pinId: number, title: string, folder?: PinRecord['folder']) {
		// Ask the browser not to evict our storage (best effort).
		navigator.storage?.persist?.().catch(() => {});
		await this.save({ albumId: pinId, folder, title, state: 'downloading', total: 0, done: 0, bytes: 0, updatedAt: Date.now() });
		this.reconcile();
	}

	/** The download covering `folder`: its own, or a parent folder's (which includes subfolders). */
	folderPin(folder: FolderNode): PinRecord | undefined {
		const own = this.records[folderPinId(folder)];
		if (own) return own;
		return Object.values(this.records).find(
			(r) =>
				r.folder &&
				r.folder.root === folder.root &&
				(r.folder.relPath === '' || folder.relPath.startsWith(r.folder.relPath + '/'))
		);
	}

	async remove(albumId: number) {
		await this.forget(albumId);
		// Downloads already in flight may pin a few more images: release again once they stop.
		if (this.running) {
			await this.running;
			await releasePins(albumId);
		}
		await evictToLimit(await getLimit());
	}

	/** Drops a download and releases its images. Never waits for `running`: reconcileOnce calls it
	 *  from inside that run (its own workers have stopped by then). */
	private async forget(albumId: number) {
		const next = { ...this.records };
		delete next[albumId];
		this.records = next;
		this.verified.delete(albumId);
		await (await db()).delete('pins', albumId);
		await dropVideos(await releasePins(albumId));
	}

	private async save(p: PinRecord) {
		this.records = { ...this.records, [p.albumId]: p };
		await (await db()).put('pins', $state.snapshot(p) as PinRecord);
	}

	/** Brings every downloaded album in line with the catalog. Safe to call often. */
	async reconcile() {
		if (this.running) {
			this.rerun = true;
			return;
		}
		this.running = (async () => {
			try {
				do {
					this.rerun = false;
					await this.reconcileOnce();
				} while (this.rerun);
			} catch {
				/* storage full or similar; retried after the next sync */
			}
		})();
		try {
			await this.running;
		} finally {
			this.running = null;
		}
		await evictToLimit(await getLimit()).catch(() => {});
	}

	private async reconcileOnce() {
		if (!app.loaded) return;
		for (let rec of Object.values(this.records)) {
			// removed while an earlier download of this pass was running: saving it below would bring it back
			if (!this.has(rec.albumId)) continue;
			const target = this.resolve(rec);
			if (!target) {
				// The album or folder is gone on the server.
				await this.forget(rec.albumId);
				continue;
			}
			if (target.pinId !== rec.albumId) {
				// The folder was re-created by a scan (new id, same path): move the download over. Saved
				// first, so the download never disappears; its images are pinned again under the new id below.
				const moved = { ...rec, albumId: target.pinId };
				await this.save(moved);
				await this.forget(rec.albumId);
				rec = moved;
			}
			const album = { id: target.pinId, title: target.title };
			const urls = target.urls;
			// A finished download whose photos are the ones checked last time has nothing to do: syncs
			// arrive every half minute, and a check reads every image's record.
			const before = this.verified.get(album.id);
			if (rec.state === 'done' && before && before.length === urls.length && before.every((u, i) => u === urls[i])) continue;
			this.verified.delete(album.id);
			// photos that left the window (recent photos) or the album: no longer downloaded
			const have = await pinnedBy(album.id);
			const wanted = new Set(urls);
			await dropVideos(await unpin(album.id, [...have.keys()].filter((k) => !wanted.has(k))));
			if (!this.has(album.id)) continue; // removed meanwhile
			if (!net.online) continue;
			// what is here already needs nothing more (an image and its record are stored together)
			const missing = urls.filter((u) => !have.has(u));
			let done = urls.length - missing.length;
			let bytes = urls.reduce((n, u) => n + (have.get(u) ?? 0), 0);
			let failed = false;
			let pending = false; // videos the server is still converting: finished on a later pass
			let next = 0;
			// A finished album is re-checked quietly (it only fetches what changed).
			if (rec.state !== 'done') await this.save({ ...rec, title: album.title, state: 'downloading', total: urls.length, done });
			const worker = async () => {
				while (next < missing.length && !failed && this.has(album.id)) {
					const url = missing[next++];
					try {
						const n = await cacheAndPin(url, album.id, fetchUrl(url)); // not `bytes += await …`: workers run concurrently
						bytes += n;
						done++;
						const rec = this.records[album.id];
						if (rec && (done % 10 === 0 || done === urls.length)) {
							this.records = { ...this.records, [album.id]: { ...rec, done, total: urls.length } };
						}
					} catch (e) {
						if (e instanceof NotReadyError) {
							pending = true;
						} else if (e instanceof NetworkError || !net.online) {
							// Stop and stay "downloading": resumes when the server is back.
							failed = true;
							if (e instanceof NetworkError) net.check();
						} else if (typeof (e as { status?: unknown }).status === 'number') {
							done++; // a photo the server can't render must not block the album
						} else {
							failed = true; // storage is full or unavailable: not downloaded, tried again later
						}
					}
				}
			};
			await Promise.all(Array.from({ length: CONCURRENCY }, worker));
			const current = this.records[album.id];
			if (!current) continue; // removed meanwhile
			// recent photos changed meanwhile (another window, videos on): the next pass does the rest
			const changed = JSON.stringify(current.recent) !== JSON.stringify(rec.recent);
			if (!failed && !pending && !changed) this.verified.set(album.id, urls);
			await this.save({
				...current,
				title: album.title,
				state: failed || pending || changed ? 'downloading' : 'done',
				total: urls.length,
				done,
				bytes,
				updatedAt: Date.now()
			});
		}
	}

	/** What a download currently covers; null when its album or folder no longer exists. */
	private resolve(rec: PinRecord): { pinId: number; title: string; urls: string[] } | null {
		if (rec.recent) {
			const { months } = rec.recent;
			return { pinId: RECENT_PIN, title: rec.title, urls: recentImageUrls(recentAssets(app.index.library, months), app.fmt, recentExtras(rec.recent)) };
		}
		if (rec.folder) {
			const { root, relPath } = rec.folder;
			const folder =
				app.folders.find((f) => -f.id === rec.albumId && f.root === root && f.relPath === relPath) ??
				app.folders.find((f) => f.root === root && f.relPath === relPath);
			if (!folder) return null;
			return { pinId: folderPinId(folder), title: rec.title, urls: imageUrls(folderAssetIds(folder, app.folders, app.index), app.byId, app.fmt) };
		}
		const album = app.albums.find((a) => a.id === rec.albumId);
		return album ? { pinId: album.id, title: album.title, urls: albumImageUrls(album, app.byId, app.fmt) } : null;
	}
}

/** Released videos and motion clips are deleted (unless another download holds them): kept as
 *  browsing cache, a few would push out thousands of thumbnails. */
async function dropVideos(keys: string[]) {
	await deleteImages(keys.filter((k) => kindOf(k) === 'video' || kindOf(k) === 'clip'));
}

export const pins = new Pins();

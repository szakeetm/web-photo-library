// Lookups over the whole library, built in one pass whenever the catalog changes (once per sync),
// so views don't each filter 100k photos again.
import type { CatalogAsset } from './api';

export interface AssetIndex {
	/** The Library view: every photo but the archived ones. */
	library: CatalogAsset[];
	archived: CatalogAsset[];
	favorites: CatalogAsset[];
	edited: CatalogAsset[];
	videos: CatalogAsset[];
	live: CatalogAsset[];
	screenshots: CatalogAsset[];
	selfies: CatalogAsset[];
	portraits: CatalogAsset[];
	/** HDR photos (a gain map, PQ or HLG) and HDR videos */
	hdr: CatalogAsset[];
	located: CatalogAsset[];
	/** Photos of each place, folder and person (in library order). */
	byPlace: Map<number, CatalogAsset[]>;
	byFolder: Map<number, CatalogAsset[]>;
	byPerson: Map<number, CatalogAsset[]>;
	/** Position of each photo in the library order. */
	pos: Map<string, number>;
}

function push<K>(map: Map<K, CatalogAsset[]>, key: K, a: CatalogAsset) {
	const list = map.get(key);
	if (list) list.push(a);
	else map.set(key, [a]);
}

export function buildIndex(assets: CatalogAsset[]): AssetIndex {
	const ix: AssetIndex = {
		library: [],
		archived: [],
		favorites: [],
		edited: [],
		videos: [],
		live: [],
		screenshots: [],
		selfies: [],
		portraits: [],
		hdr: [],
		located: [],
		byPlace: new Map(),
		byFolder: new Map(),
		byPerson: new Map(),
		pos: new Map()
	};
	for (const a of assets) {
		ix.pos.set(a.id, ix.pos.size);
		if (a.arc) ix.archived.push(a);
		else ix.library.push(a);
		if (a.fav) ix.favorites.push(a);
		if (a.ev > 0 || a.md || a.tr) ix.edited.push(a);
		if (a.mf) {
			if (a.mf & 1) ix.screenshots.push(a);
			if (a.mf & 2) ix.selfies.push(a);
			if (a.mf & 4) ix.portraits.push(a);
			if (a.mf & 8) ix.hdr.push(a);
		}
		if (a.dur != null) ix.videos.push(a);
		if (a.live || a.st) ix.live.push(a); // kept-still ones too: they still have their movie
		if (a.loc) ix.located.push(a);
		if (a.pl != null) push(ix.byPlace, a.pl, a);
		for (const f of a.folders) push(ix.byFolder, f, a);
		for (const p of a.pp ?? []) push(ix.byPerson, p, a);
	}
	return ix;
}

/** Photos in any of these folders, each once, in library order. */
export function inFolders(ix: AssetIndex, folderIds: Iterable<number>): CatalogAsset[] {
	const lists = [...folderIds].map((f) => ix.byFolder.get(f) ?? []).filter((l) => l.length);
	if (lists.length <= 1) return lists[0] ?? [];
	const seen = new Set<string>();
	const out: CatalogAsset[] = [];
	for (const l of lists) for (const a of l) if (!seen.has(a.id)) (seen.add(a.id), out.push(a));
	return out.sort((x, y) => ix.pos.get(x.id)! - ix.pos.get(y.id)!);
}

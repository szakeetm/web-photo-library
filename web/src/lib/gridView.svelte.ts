// Filter and sort for photo grids. One grid is shown at a time: its PhotoBrowser registers here and
// the title bar shows the menu. Both are kept per page for the browser session; a page with an order
// of its own (`SortPolicy`) opens with it in a new session, or with the one remembered on the device.
import type { CatalogAsset } from './api';
import { codecLabel } from './video';
import { groupByMonth, localTime, monthLabel } from './dates';
import type { Section } from './gridLayout';

export type BaseFilter = 'all' | 'favorites' | 'photos' | 'videos' | 'live' | 'edited' | 'screenshots' | 'selfies' | 'portraits' | 'hdr';
/** Videos by codec (`vcodec:hevc`, `vcodec:unknown`) or by size class (`vsize:fhd`): the desktop sidebar's Videos subcategories. */
/** Live Photos by category (`live:p` people & animals, `live:s` scenes, `live:o` objects, `live:still`
 *  kept as still, `live:new` not sorted yet): the desktop sidebar's Live Photos subcategories. */
export type ViewFilter = BaseFilter | `vcodec:${string}` | `vsize:${string}` | `live:${string}`;
export type ViewSort = 'newest' | 'oldest' | 'added' | 'longest' | 'largest';

export const MF_SCREENSHOT = 1;
export const MF_SELFIE = 2;
export const MF_PORTRAIT = 4;
/** HDR: a photo with a gain map or PQ/HLG pixels, or an HDR video */
export const MF_HDR = 8;

export const FILTERS: { key: BaseFilter; label: string }[] = [
	{ key: 'all', label: 'All Items' },
	{ key: 'favorites', label: 'Favourites' },
	{ key: 'photos', label: 'Photos' },
	{ key: 'videos', label: 'Videos' },
	{ key: 'live', label: 'Live Photos' },
	{ key: 'edited', label: 'Edited' },
	{ key: 'screenshots', label: 'Screenshots' },
	{ key: 'selfies', label: 'Selfies' },
	{ key: 'portraits', label: 'Portraits' },
	{ key: 'hdr', label: 'HDR' }
];

/** `video`: offered only for videos (the Videos collection, or a Videos filter). */
export const SORTS: { key: ViewSort; label: string; video?: boolean }[] = [
	{ key: 'newest', label: 'Newest First' },
	{ key: 'oldest', label: 'Oldest First' },
	{ key: 'added', label: 'Recently Added' },
	{ key: 'longest', label: 'Longest First', video: true },
	{ key: 'largest', label: 'Largest First', video: true }
];

export const isVideoSort = (s: ViewSort | null) => s === 'longest' || s === 'largest';

/** Videos, a codec or a size class. */
export const isVideoFilter = (f: ViewFilter) => f === 'videos' || f.startsWith('vcodec:') || f.startsWith('vsize:');

/** How long a video plays: its trimmed length when trimmed. */
export const playLength = (a: CatalogAsset) => (a.tr ? a.tr[1] - a.tr[0] : (a.dur ?? 0));

/** Video size classes by the long side, so portrait and landscape fall in the same class. */
export const VIDEO_SIZES: { key: string; label: string; min: number }[] = [
	{ key: '4k', label: '4K', min: 3840 },
	{ key: '2.7k', label: '2.7K', min: 2560 },
	{ key: 'fhd', label: 'Full HD', min: 1900 },
	{ key: 'hd', label: 'HD', min: 1280 },
	{ key: 'sd', label: 'SD', min: 640 },
	{ key: 'low', label: 'Low', min: 0 }
];

export function videoSizeKey(a: CatalogAsset): string {
	const long = Math.max(a.w, a.h);
	return (VIDEO_SIZES.find((s) => long >= s.min) ?? VIDEO_SIZES[VIDEO_SIZES.length - 1]).key;
}

/** The Live Photos categories (Live Photo analysis), in sidebar order. */
export const LIVE_GROUPS: { key: string; label: string }[] = [
	{ key: 'p', label: 'People & animals' },
	{ key: 's', label: 'Scenes' },
	{ key: 'o', label: 'Objects' },
	{ key: 'still', label: 'Kept still' },
	{ key: 'new', label: 'Not sorted yet' }
];

/** Whether a photo is in a Live Photos category: the three sorted ones hold Live Photos still Live;
 *  Kept still holds every one kept as still, whatever its category. */
export function inLiveGroup(a: CatalogAsset, key: string): boolean {
	if (key === 'still') return a.st === true;
	if (key === 'new') return a.live === true && !a.lc;
	return a.live === true && a.lc === key;
}

/** "Videos · HEVC", "Videos · Full HD", "Live Photos · Objects", or a plain filter's name. */
export function filterLabel(f: ViewFilter): string {
	if (f.startsWith('vcodec:')) {
		const c = f.slice(7);
		return `Videos · ${c === 'unknown' ? 'Unknown codec' : codecLabel(c)}`;
	}
	if (f.startsWith('vsize:')) return `Videos · ${VIDEO_SIZES.find((s) => s.key === f.slice(6))?.label ?? f.slice(6)}`;
	if (f.startsWith('live:')) return `Live Photos · ${LIVE_GROUPS.find((g) => g.key === f.slice(5))?.label ?? f.slice(5)}`;
	return FILTERS.find((x) => x.key === f)?.label ?? f;
}

/** Edited in any way: pixels, the date, or a video trim. */
export const isEdited = (a: CatalogAsset) => a.ev > 0 || a.md === true || a.tr != null;

export function matches(a: CatalogAsset, f: ViewFilter): boolean {
	if (f.startsWith('vcodec:')) return a.dur != null && (a.vc ?? 'unknown') === f.slice(7);
	if (f.startsWith('vsize:')) return a.dur != null && videoSizeKey(a) === f.slice(6);
	if (f.startsWith('live:')) return inLiveGroup(a, f.slice(5));
	switch (f as BaseFilter) {
		case 'all':
			return true;
		case 'favorites':
			return a.fav;
		case 'photos':
			return a.dur == null;
		case 'videos':
			return a.dur != null;
		case 'live':
			return a.live === true || a.st === true;
		case 'edited':
			return isEdited(a);
		case 'screenshots':
			return ((a.mf ?? 0) & MF_SCREENSHOT) !== 0;
		case 'selfies':
			return ((a.mf ?? 0) & MF_SELFIE) !== 0;
		case 'portraits':
			return ((a.mf ?? 0) & MF_PORTRAIT) !== 0;
		case 'hdr':
			return ((a.mf ?? 0) & MF_HDR) !== 0;
	}
}

/** The page's own order: newest or oldest first (from its first and last photos). */
export function naturalOrder(sections: Section[], byId: Map<string, CatalogAsset>): 'newest' | 'oldest' {
	const ids = sections.flatMap((s) => s.items);
	const first = byId.get(ids[0]);
	const last = byId.get(ids[ids.length - 1]);
	return first && last && localTime(first) < localTime(last) ? 'oldest' : 'newest';
}

/** Month key of the date added (in this device's time zone). */
function addedKey(a: CatalogAsset): string {
	const d = new Date((a.ad ?? Date.parse(a.t) / 1000) * 1000);
	return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}`;
}

/** The sections to show: filtered, and regrouped when a sort other than the page's own is chosen. */
export function applyView(
	sections: Section[],
	byId: Map<string, CatalogAsset>,
	filter: ViewFilter,
	sort: ViewSort | null
): Section[] {
	const keep = (id: string) => {
		const a = byId.get(id);
		return a != null && matches(a, filter);
	};
	const natural = naturalOrder(sections, byId);
	if (sort == null || sort === natural) {
		if (filter === 'all') return sections;
		return sections.map((s) => ({ ...s, items: s.items.filter(keep) })).filter((s) => s.items.length > 0);
	}
	const assets = sections
		.flatMap((s) => s.items)
		.filter(keep)
		.map((id) => byId.get(id)!);
	// by length or size: one grid without headings, the biggest first (ties newest first)
	if (sort === 'longest' || sort === 'largest') {
		const by = sort === 'longest' ? playLength : (a: CatalogAsset) => a.sz ?? 0;
		const sorted = assets.slice().sort((x, y) => by(y) - by(x) || localTime(y) - localTime(x));
		return [{ key: `by-${sort}`, label: null, items: sorted.map((a) => a.id) }];
	}
	// one grid without headings (an album, a folder) stays one, just turned around
	if (sort !== 'added' && sections.length === 1 && sections[0].label == null) {
		const sorted = assets.slice().sort((x, y) => localTime(x) - localTime(y));
		if (sort === 'newest') sorted.reverse();
		return [{ ...sections[0], items: sorted.map((a) => a.id) }];
	}
	if (sort === 'added') {
		const sorted = assets.slice().sort((x, y) => (y.ad ?? 0) - (x.ad ?? 0) || localTime(y) - localTime(x));
		const groups = new Map<string, string[]>();
		for (const a of sorted) {
			const k = addedKey(a);
			const g = groups.get(k);
			if (g) g.push(a.id);
			else groups.set(k, [a.id]);
		}
		return [...groups].map(([k, items]) => ({ key: `added-${k}`, label: `Added ${monthLabel(k)}`, items }));
	}
	const sorted = assets.slice().sort((x, y) => localTime(x) - localTime(y));
	if (sort === 'newest') sorted.reverse();
	return groupByMonth(sorted).map((g) => ({ key: g.key, label: monthLabel(g.key), items: g.items.map((a) => a.id) }));
}

interface Saved {
	filter: ViewFilter;
	sort: ViewSort | null;
}

/** A page's own order: what it opens with in a new session, and whether a change is also remembered on
 *  this device for good (under `remember`, shared by every page given the same name). */
export interface SortPolicy {
	initial: ViewSort;
	remember?: string;
}

export class GridView {
	/** A grid is on screen that can be filtered. */
	enabled = $state(false);
	/** Its order can be changed (not in albums: always oldest to newest). */
	sortable = $state(true);
	natural = $state<'newest' | 'oldest'>('newest');
	filter = $state<ViewFilter>('all');
	sort = $state<ViewSort | null>(null);
	/** The page's own order, when it has one. */
	policy = $state<SortPolicy | null>(null);
	/** The page holds only videos (the Videos collection). */
	videoPage = $state(false);
	private key = '';

	/** What the page shows without a choice: its own order, or the order its photos come in. */
	get baseline(): ViewSort {
		return this.policy?.initial ?? this.natural;
	}

	/** Called by the grid's PhotoBrowser; returns the cleanup. */
	attach(key: string, sortable: boolean, policy: SortPolicy | null = null, videoPage = false): () => void {
		this.key = key;
		this.videoPage = videoPage;
		this.sortable = sortable;
		this.policy = sortable ? policy : null;
		let saved: Saved | null = null;
		try {
			saved = JSON.parse(sessionStorage.getItem(`view:${key}`) ?? 'null');
		} catch {
			/* ignore */
		}
		this.filter = saved?.filter ?? 'all';
		if (!sortable) this.sort = null;
		else if (policy?.remember) this.sort = rememberedSort(policy.remember) ?? saved?.sort ?? policy.initial;
		else if (policy) this.sort = saved?.sort ?? policy.initial;
		else this.sort = saved?.sort ?? null;
		if (isVideoSort(this.sort) && !this.videoSorts) this.sort = null;
		this.enabled = true;
		return () => {
			if (this.key === key) this.enabled = false;
		};
	}

	set(filter: ViewFilter, sort: ViewSort | null) {
		// by length or size makes no sense once photos are back in
		if (isVideoSort(sort) && !this.videoPage && !isVideoFilter(filter)) sort = null;
		this.filter = filter;
		this.sort = sort;
		try {
			// a page with an order of its own keeps the actual choice ("none" would mean its own order)
			const kept = this.policy ? (sort ?? this.natural) : sort;
			sessionStorage.setItem(`view:${this.key}`, JSON.stringify({ filter, sort: kept } satisfies Saved));
			if (this.policy?.remember) localStorage.setItem(`sort:${this.policy.remember}`, kept!);
		} catch {
			/* private mode */
		}
	}

	/** Videos only on screen: the length and size orders are offered. */
	get videoSorts() {
		return this.videoPage || isVideoFilter(this.filter);
	}

	get active() {
		return this.filter !== 'all' || (this.sort ?? this.natural) !== this.baseline;
	}
}

function rememberedSort(name: string): ViewSort | null {
	try {
		const v = localStorage.getItem(`sort:${name}`);
		return SORTS.some((s) => s.key === v) ? (v as ViewSort) : null;
	} catch {
		return null;
	}
}

export const gridView = new GridView();

/** Thumbnail size of the grid on screen, for the title bar's zoom control (desktop). 0 = smallest. */
export const gridZoom = $state({
	enabled: false,
	level: 0,
	max: 0,
	set: (_level: number) => {}
});

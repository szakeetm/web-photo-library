// Totals for a set of photos and videos: the selection's info and the Videos views' sizes.
import type { CatalogAsset } from './api';
import { localParts } from './dates';
import { formatBytes } from './video';

export interface Summary {
	photos: number;
	videos: number;
	bytes: number;
	/** how many have no size in the catalog (an older server): `bytes` leaves them out */
	unsized: number;
	/** local capture dates, "2021-07-04" */
	first: string | null;
	last: string | null;
}

const day = (a: CatalogAsset) => {
	const p = localParts(a.t, a.tz);
	return `${p.year}-${String(p.month).padStart(2, '0')}-${String(p.day).padStart(2, '0')}`;
};

export function summarize(assets: Iterable<CatalogAsset | undefined>): Summary {
	const s: Summary = { photos: 0, videos: 0, bytes: 0, unsized: 0, first: null, last: null };
	let lo = Infinity, hi = -Infinity;
	let loA: CatalogAsset | null = null, hiA: CatalogAsset | null = null;
	for (const a of assets) {
		if (!a) continue;
		if (a.dur != null) s.videos++;
		else s.photos++;
		if (a.sz != null) s.bytes += a.sz;
		else s.unsized++;
		const t = Date.parse(a.t) + (a.tz ?? 0) * 1000;
		if (t < lo) (lo = t), (loA = a);
		if (t > hi) (hi = t), (hiA = a);
	}
	s.first = loA && day(loA);
	s.last = hiA && day(hiA);
	return s;
}

/** Total size, or "" when nothing has a size (an older server). */
export function sizeLabel(s: Summary): string {
	if (s.unsized === s.photos + s.videos) return '';
	return (s.unsized ? '≥ ' : '') + formatBytes(s.bytes);
}

/** "2021-07-04 – 2024-03-15", or one day. */
export function dateRangeLabel(s: Summary): string {
	if (!s.first || !s.last) return '';
	return s.first === s.last ? s.first : `${s.first} – ${s.last}`;
}

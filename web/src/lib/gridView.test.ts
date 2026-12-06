import { beforeEach, describe, expect, it } from 'vitest';
import type { CatalogAsset } from './api';
import { applyView, filterLabel, GridView, matches, naturalOrder, videoSizeKey } from './gridView.svelte';

const mk = (id: string, t: string, extra: Partial<CatalogAsset> = {}): CatalogAsset => ({
	id,
	w: 1,
	h: 1,
	t,
	tz: 0,
	fav: false,
	bh: null,
	ev: 0,
	folders: [],
	name: id,
	...extra
});

const a = mk('a', '2024-01-05T10:00:00Z', { fav: true, ad: Date.parse('2024-06-01T00:00:00Z') / 1000 });
const b = mk('b', '2024-02-05T10:00:00Z', { dur: 3, ad: Date.parse('2024-03-01T00:00:00Z') / 1000 });
const c = mk('c', '2024-02-07T10:00:00Z', { mf: 1, md: true, ad: Date.parse('2024-06-02T00:00:00Z') / 1000 });
const byId = new Map([a, b, c].map((x) => [x.id, x]));
// newest first, like the Library
const sections = [
	{ key: '2024-02', label: 'February 2024', items: ['c', 'b'] },
	{ key: '2024-01', label: 'January 2024', items: ['a'] }
];

describe('grid view', () => {
	it('matches filters', () => {
		expect(matches(a, 'favorites')).toBe(true);
		expect(matches(b, 'photos')).toBe(false);
		expect(matches(b, 'videos')).toBe(true);
		expect(matches(c, 'screenshots')).toBe(true);
		expect(matches(c, 'selfies')).toBe(false);
		expect(matches(c, 'edited')).toBe(true); // date adjusted counts as edited
	});
	it('detects the page order', () => {
		expect(naturalOrder(sections, byId)).toBe('newest');
		expect(naturalOrder([{ key: 'x', label: null, items: ['a', 'c'] }], byId)).toBe('oldest');
	});
	it('filters within sections and drops empty ones', () => {
		expect(applyView(sections, byId, 'videos', null)).toEqual([{ key: '2024-02', label: 'February 2024', items: ['b'] }]);
		expect(applyView(sections, byId, 'all', 'newest')).toBe(sections);
	});
	it('re-sorts oldest first by month', () => {
		const v = applyView(sections, byId, 'all', 'oldest');
		expect(v.map((s) => s.items)).toEqual([['a'], ['b', 'c']]);
	});
	it('groups by date added, most recent first', () => {
		const v = applyView(sections, byId, 'photos', 'added');
		expect(v.map((s) => s.items)).toEqual([['c', 'a']]);
		expect(v[0].label).toMatch(/^Added /);
	});
});

describe('page orders', () => {
	const storage = () => {
		const m = new Map<string, string>();
		return { getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v), removeItem: (k: string) => void m.delete(k) };
	};
	beforeEach(() => {
		Object.assign(globalThis, { localStorage: storage(), sessionStorage: storage() });
	});

	it('turns a grid without headings around as one grid', () => {
		const album = [{ key: 'album-1', label: null, items: ['a', 'b', 'c'] }];
		expect(applyView(album, byId, 'all', 'newest')).toEqual([{ key: 'album-1', label: null, items: ['c', 'b', 'a'] }]);
	});

	it('albums open oldest first and remember a change on this device', () => {
		const v = new GridView();
		v.natural = 'oldest';
		v.attach('/albums/1', true, { initial: 'oldest', remember: 'albums' })();
		expect(v.sort).toBe('oldest');
		expect(v.active).toBe(false);
		v.set('all', 'newest');
		// another album, later
		const w = new GridView();
		w.natural = 'oldest';
		w.attach('/albums/2', true, { initial: 'oldest', remember: 'albums' });
		expect(w.sort).toBe('newest');
		expect(w.active).toBe(true);
	});

	it('folders, people and places keep a change for the session only', () => {
		const v = new GridView();
		v.natural = 'oldest';
		v.attach('/people/1', true, { initial: 'newest' })();
		expect(v.sort).toBe('newest');
		expect(v.active).toBe(false); // newest first is this page's normal order
		v.set('all', null); // oldest first (the photos' own order)
		const again = new GridView();
		again.natural = 'oldest';
		again.attach('/people/1', true, { initial: 'newest' });
		expect(again.sort).toBe('oldest'); // same session
		expect(localStorage.getItem('sort:people')).toBeNull(); // nothing kept for good

		// a new session (fresh sessionStorage) opens with the page's order
		Object.assign(globalThis, { sessionStorage: (() => { const m = new Map<string, string>(); return { getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v) }; })() });
		const later = new GridView();
		later.attach('/people/1', true, { initial: 'newest' });
		expect(later.sort).toBe('newest');

		const f = new GridView();
		f.natural = 'oldest';
		f.attach('/folders/x', true, { initial: 'oldest' })();
		f.set('all', 'newest');
		const f2 = new GridView();
		f2.attach('/folders/x', true, { initial: 'oldest' });
		expect(f2.sort).toBe('newest');
		const otherFolder = new GridView();
		otherFolder.attach('/folders/y', true, { initial: 'oldest' });
		expect(otherFolder.sort).toBe('oldest');
	});

	it('albums remember a change for good, across sessions', () => {
		const v = new GridView();
		v.natural = 'oldest';
		v.attach('/albums/1', true, { initial: 'oldest', remember: 'albums' })();
		v.set('all', 'newest');
		Object.assign(globalThis, { sessionStorage: (() => { const m = new Map<string, string>(); return { getItem: (k: string) => m.get(k) ?? null, setItem: (k: string, v: string) => void m.set(k, v) }; })() });
		const w = new GridView();
		w.attach('/albums/3', true, { initial: 'oldest', remember: 'albums' });
		expect(w.sort).toBe('newest');
	});

	it('other pages keep the choice for the session', () => {
		const v = new GridView();
		v.attach('/favorites', true)();
		v.set('all', 'oldest');
		const w = new GridView();
		w.attach('/favorites', true);
		expect(w.sort).toBe('oldest');
	});
});

describe('video subcategories', () => {
	const portrait = mk('p', '2024-01-01T00:00:00Z', { dur: 5, w: 1080, h: 1920, vc: 'hevc' });
	const landscape = mk('l', '2024-01-01T00:00:00Z', { dur: 5, w: 1920, h: 1080, vc: 'h264' });
	const tiny = mk('t', '2024-01-01T00:00:00Z', { dur: 5, w: 320, h: 240 });
	const photo = mk('x', '2024-01-01T00:00:00Z', { w: 4032, h: 3024 });

	it('sorts sizes by the long side, so orientation does not matter', () => {
		expect(videoSizeKey(portrait)).toBe('fhd');
		expect(videoSizeKey(landscape)).toBe('fhd');
		expect(videoSizeKey(tiny)).toBe('low');
		expect(matches(portrait, 'vsize:fhd') && matches(landscape, 'vsize:fhd')).toBe(true);
		expect(matches(photo, 'vsize:4k')).toBe(false); // photos are never in a video subcategory
	});

	it('filters by codec, unknown included', () => {
		expect(matches(portrait, 'vcodec:hevc')).toBe(true);
		expect(matches(landscape, 'vcodec:hevc')).toBe(false);
		expect(matches(tiny, 'vcodec:unknown')).toBe(true);
		expect(filterLabel('vcodec:hevc')).toBe('Videos · HEVC');
		expect(filterLabel('vsize:fhd')).toBe('Videos · Full HD');
		expect(filterLabel('videos')).toBe('Videos');
	});
});

describe('Live Photos categories', () => {
	const people = mk('p', '2024-01-01T00:00:00Z', { live: true, lc: 'p' });
	const object = mk('o', '2024-01-01T00:00:00Z', { live: true, lc: 'o' });
	const stilled = mk('s', '2024-01-01T00:00:00Z', { st: true, lc: 'o' });
	const unsorted = mk('n', '2024-01-01T00:00:00Z', { live: true });

	it('sorts Live Photos still Live by category; Kept still takes every one kept as still', () => {
		expect(matches(people, 'live:p')).toBe(true);
		expect(matches(object, 'live:o')).toBe(true);
		expect(matches(stilled, 'live:o')).toBe(false); // already kept still: only in Kept still
		expect(matches(stilled, 'live:still')).toBe(true);
		expect(matches(unsorted, 'live:new')).toBe(true);
		expect(matches(object, 'live:new')).toBe(false);
		expect(filterLabel('live:o')).toBe('Live Photos · Objects');
	});
});

describe('video sorts', () => {
	const v1 = mk('v1', '2024-01-01T10:00:00Z', { dur: 10, sz: 500 });
	const v2 = mk('v2', '2024-02-01T10:00:00Z', { dur: 60, sz: 100, tr: [0, 5] }); // trimmed to 5 s
	const v3 = mk('v3', '2024-03-01T10:00:00Z', { dur: 30, sz: 900 });
	const vById = new Map([v1, v2, v3].map((x) => [x.id, x]));
	const vSections = [
		{ key: '2024-03', label: 'March 2024', items: ['v3'] },
		{ key: '2024-02', label: 'February 2024', items: ['v2'] },
		{ key: '2024-01', label: 'January 2024', items: ['v1'] }
	];
	it('sorts by played length, longest first, in one grid', () => {
		const v = applyView(vSections, vById, 'videos', 'longest');
		expect(v).toEqual([{ key: 'by-longest', label: null, items: ['v3', 'v1', 'v2'] }]);
	});
	it('sorts by size, largest first', () => {
		expect(applyView(vSections, vById, 'all', 'largest')[0].items).toEqual(['v3', 'v1', 'v2']);
	});
});

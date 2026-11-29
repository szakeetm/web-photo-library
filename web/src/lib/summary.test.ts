import { describe, expect, it } from 'vitest';
import type { CatalogAsset } from './api';
import { dateRangeLabel, sizeLabel, summarize } from './summary';

const mk = (id: string, t: string, extra: Partial<CatalogAsset> = {}): CatalogAsset => ({
	id, w: 100, h: 100, t, tz: null, fav: false, bh: null, ev: 0, folders: [], name: id, ...extra
});

describe('summarize', () => {
	it('counts photos and videos, adds sizes and finds the date range', () => {
		const s = summarize([
			mk('a', '2024-03-15T10:00:00Z', { sz: 2_000_000 }),
			mk('b', '2021-07-04T23:30:00Z', { sz: 1_000_000_000, dur: 12, tz: 3600 }), // local: 5 July
			undefined,
			mk('c', '2022-01-01T00:00:00Z', { sz: 500_000 })
		]);
		expect(s.photos).toBe(2);
		expect(s.videos).toBe(1);
		expect(s.bytes).toBe(1_002_500_000);
		expect(sizeLabel(s)).toBe('1.00 GB');
		expect(dateRangeLabel(s)).toBe('2021-07-05 – 2024-03-15');
	});

	it('marks a partial total and hides a missing one', () => {
		expect(sizeLabel(summarize([mk('a', '2024-01-01T00:00:00Z', { sz: 5_000_000 }), mk('b', '2024-01-01T00:00:00Z')]))).toBe('≥ 5.0 MB');
		expect(sizeLabel(summarize([mk('a', '2024-01-01T00:00:00Z')]))).toBe('');
		expect(dateRangeLabel(summarize([mk('a', '2024-01-01T08:00:00Z')]))).toBe('2024-01-01');
	});
});

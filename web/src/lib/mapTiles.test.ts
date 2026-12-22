import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { isMapDocument, mapFile, tileKey, type TileStore } from './mapTiles';

const TILE = 'https://tiles.openfreemap.org/planet/20261220_080001_pt/7/66/45.pbf';
const NEXT = 'https://tiles.openfreemap.org/planet/20261227_080001_pt/7/66/45.pbf';
const LIST = 'https://tiles.openfreemap.org/planet';
const DAY = 86_400_000;

function setup() {
	const kept = new Map<string, Response>();
	const store: TileStore = { match: async (k) => kept.get(k)?.clone(), put: async (k, r) => void kept.set(k, r) };
	const work: Promise<unknown>[] = [];
	const fetcher = vi.fn<(r: Request) => Promise<Response>>();
	const get = (url: string) => mapFile(new Request(url), store, fetcher, (p) => work.push(p));
	const settle = async () => { while (work.length) await work.pop(); };
	return { kept, fetcher, get, settle };
}
const hang = () => new Promise<Response>(() => {});

describe('map files on the device', () => {
	beforeEach(() => void vi.useFakeTimers({ toFake: ['Date', 'setTimeout', 'clearTimeout'] }));
	afterEach(() => void vi.useRealTimers());

	it('tells tiles from the documents that name them', () => {
		expect(tileKey(TILE)).toBe('https://tiles.openfreemap.org/planet/7/66/45.pbf');
		expect(tileKey(NEXT)).toBe(tileKey(TILE));
		expect(tileKey(LIST)).toBe(LIST);
		for (const u of [LIST, 'https://tiles.openfreemap.org/styles/liberty', 'https://basemaps.cartocdn.com/gl/voyager-gl-style/style.json']) expect(isMapDocument(u)).toBe(true);
		for (const u of [TILE, 'https://a.basemaps.cartocdn.com/x/3/4/5@2x.png', 'https://tiles.openfreemap.org/fonts/Noto%20Sans/0-255.pbf', 'https://tiles.openfreemap.org/sprites/ofm_f384/ofm.json'])
			expect(isMapDocument(u)).toBe(false);
	});

	it('shows a kept tile at once, also one of an earlier build, without asking the server', async () => {
		const t = setup();
		t.fetcher.mockResolvedValueOnce(new Response('a'));
		expect(await (await t.get(TILE)).text()).toBe('a');
		await t.settle();
		expect(await (await t.get(NEXT)).text()).toBe('a');
		expect(t.fetcher).toHaveBeenCalledTimes(1);
	});

	it('an old tile is shown first, then fetched for the next time', async () => {
		const t = setup();
		t.fetcher.mockResolvedValueOnce(new Response('a'));
		await t.get(TILE);
		await t.settle();
		vi.setSystemTime(Date.now() + 8 * DAY);
		t.fetcher.mockResolvedValueOnce(new Response('b'));
		expect(await (await t.get(NEXT)).text()).toBe('a');
		await t.settle();
		await t.settle();
		expect(await (await t.get(NEXT)).text()).toBe('b');
	});

	it('an old tile list waits for the server a moment, then the kept one is used', async () => {
		const t = setup();
		t.fetcher.mockResolvedValueOnce(new Response('old'));
		await t.get(LIST);
		await t.settle();
		vi.setSystemTime(Date.now() + 2 * DAY);
		t.fetcher.mockImplementationOnce(hang);
		const answer = t.get(LIST);
		await vi.advanceTimersByTimeAsync(2100);
		expect(await (await answer).text()).toBe('old');
		t.fetcher.mockResolvedValueOnce(new Response('new'));
		expect(await (await t.get(LIST)).text()).toBe('new');
	});

	it('keeps what it has when the server fails; says offline when it has nothing', async () => {
		const t = setup();
		t.fetcher.mockRejectedValueOnce(new TypeError('Load failed'));
		expect((await t.get(TILE)).status).toBe(504);
		t.kept.set(TILE, new Response('earlier version')); // stored under its full address
		t.fetcher.mockResolvedValueOnce(new Response('gone', { status: 404 }));
		expect(await (await t.get(TILE)).text()).toBe('earlier version');
		await t.settle();
		expect(t.kept.size).toBe(1);
	});
});

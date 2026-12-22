import 'fake-indexeddb/auto';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { TextDelta } from './api';

const h = vi.hoisted(() => ({
	app: { local: false, version: { catalogId: 'c', seq: 5 } },
	net: { online: true, slow: false },
	texts: vi.fn()
}));
vi.mock('./state.svelte', () => ({ app: h.app, onSynced: () => {} }));
vi.mock('./net.svelte', () => ({ net: h.net }));
vi.mock('./api', () => ({ api: { texts: h.texts } }));

const { photoTexts } = await import('./photoTexts.svelte');
const delta = (seq: number, reset: boolean, texts: Record<string, string>, gone: string[] = []): TextDelta => ({ catalogId: 'c', seq, reset, texts, gone });

describe('text in photos on the device', () => {
	beforeEach(() => h.texts.mockReset());

	it('downloads all of it once, then what changed', async () => {
		h.texts.mockResolvedValueOnce(delta(5, true, { a: 'Pizza\nNapoli', b: 'Été\x1fMenu du jour' }));
		await photoTexts.sync();
		expect(h.texts).toHaveBeenLastCalledWith(-1, '');
		expect(photoTexts.texts).toBeNull(); // in memory only once search is opened
		await photoTexts.load();
		expect([...photoTexts.texts!]).toEqual([['a', ' pizza napoli'], ['b', ' ete menu du jour']]);
		expect(await photoTexts.of('a')).toEqual({ description: '', text: 'Pizza\nNapoli' });
		expect(await photoTexts.of('b')).toEqual({ description: 'Été', text: 'Menu du jour' });
		expect(await photoTexts.of('x')).toBeNull();

		await photoTexts.sync(); // nothing new in the catalog: not asked again
		expect(h.texts).toHaveBeenCalledTimes(1);

		h.app.version.seq = 8;
		h.texts.mockResolvedValueOnce(delta(8, false, { c: 'Menu' }, ['a']));
		await photoTexts.sync();
		expect(h.texts).toHaveBeenLastCalledWith(5, 'c');
		expect([...photoTexts.texts!.keys()]).toEqual(['b', 'c']);
		expect((await photoTexts.of('c'))?.text).toBe('Menu');
		expect(await photoTexts.of('a')).toBeNull();
	});

	it('waits for a better connection', async () => {
		h.app.version.seq = 9;
		h.net.slow = true;
		await photoTexts.sync();
		expect(h.texts).not.toHaveBeenCalled();
		h.net.slow = false;
	});

	it('keeps what it has when the server cannot be reached, and tries again', async () => {
		h.app.version.seq = 9;
		h.texts.mockRejectedValueOnce(new TypeError('Load failed'));
		await photoTexts.sync();
		expect(photoTexts.texts!.size).toBe(2);
		h.texts.mockResolvedValueOnce(delta(9, false, {}));
		await photoTexts.sync();
		expect(h.texts).toHaveBeenLastCalledWith(8, 'c');
	});
});

import { describe, expect, it } from 'vitest';
import type { CatalogAsset, FolderNode } from './api';
import { matchesWords, searchCatalog, spaced, wordsOf, type SearchCatalog } from './localSearch';

const a = (id: string, name: string, extra: Partial<CatalogAsset> = {}): CatalogAsset => ({
	id, w: 1, h: 1, t: '2020-01-01T00:00:00Z', tz: null, fav: false, bh: null, ev: 0, folders: [], name, ...extra
});
const folder = (id: number, relPath: string): FolderNode => ({
	id, root: 'uploads', parentId: null, name: relPath.split('/').pop()!, relPath, count: 1, coverId: null
});
const place = (id: number, name: string, region: string, country: string) => ({ id, name, region, country, cc: 'XX', lat: 0, lon: 0 });
const person = (id: number, name: string | null, hidden = false) => ({ id, name, coverFaceId: null, count: 1, hidden });

const c: SearchCatalog = {
	assets: [
		a('1', 'IMG_1234.HEIC', { folders: [10], pl: 5, pp: [7] }),
		a('2', 'louvre.jpg', { folders: [10], pp: [8] }),
		a('3', 'Pizza night.jpg', { pl: 6 }),
		a('4', 'IMG_9.jpg', { pl: 5 })
	],
	folders: [folder(10, 'Trips/Paris 2008')],
	albums: [{ id: 1, title: 'Pizzeria tour', coverId: null, source: 'user', assetIds: ['2', '4'] }],
	people: [person(7, 'Zoë'), person(8, 'Hidden One', true), person(9, null)],
	places: [place(5, 'Pomáz', 'Pest', 'Hungary'), place(6, 'Naples', 'Campania', 'Italy')]
};

describe('search on the device', () => {
	it('finds names, folders, albums, places and people, newest first', () => {
		expect(searchCatalog('pizz', c)).toEqual(['4', '3', '2']); // a file name and an album
		expect(searchCatalog('paris', c)).toEqual(['2', '1']);
		expect(searchCatalog('trips', c)).toEqual(['2', '1']);
		expect(searchCatalog('hungary', c)).toEqual(['4', '1']);
		expect(searchCatalog('zoe', c)).toEqual(['1']);
	});
	it('needs every word, each anywhere, from the start of a word', () => {
		expect(searchCatalog('pomaz ZOE', c)).toEqual(['1']);
		expect(searchCatalog('paris pizz', c)).toEqual(['2']);
		expect(searchCatalog('izza', c)).toEqual([]);
	});
	it('splits punctuation like the server', () => {
		expect(searchCatalog('IMG_1234', c)).toEqual(['1']);
		expect(searchCatalog('louvre.jpg', c)).toEqual(['2']);
		expect(searchCatalog(' ._ ', c)).toEqual([]);
	});
	it('finds text in photos, together with the rest', () => {
		const texts = new Map([['1', spaced('Menu:\nPIZZA Margherita')]]);
		expect(searchCatalog('pizza', c, texts)).toEqual(['3', '1']);
		expect(searchCatalog('pizza paris', c, texts)).toEqual(['1']);
	});
	it('leaves hidden people out', () => {
		expect(searchCatalog('hidden', c)).toEqual([]);
	});
	it('ignores accents and case', () => {
		expect(wordsOf('Pomáz, ÉTÉ')).toEqual(['pomaz', 'ete']);
		expect(matchesWords('Saint-Genis-Pouilly', ['pou', 'saint'])).toBe(true);
		expect(matchesWords('Saint-Genis-Pouilly', ['enis'])).toBe(false);
	});
});

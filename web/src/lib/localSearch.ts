// Search over the catalog on the device: instant, and works offline. It matches like the server's search
// (every word, from the start of a word, accents and case ignored) in file names, folders, albums, places
// people, and the text in photos
// and descriptions (`photoTexts`, once downloaded).
import type { CatalogAlbum, CatalogAsset, CatalogPerson, CatalogPlace, FolderNode } from './api';

export interface SearchCatalog {
	/** in library order (oldest first) */
	assets: CatalogAsset[];
	folders: FolderNode[];
	albums: CatalogAlbum[];
	people: CatalogPerson[];
	places: CatalogPlace[];
}

/** Text in photos and descriptions by photo id, prepared with `spaced`. */
export type Texts = ReadonlyMap<string, string>;

/** The words of a text as the server's index has them: lower case, without accents, split at anything
 *  that isn't a letter or digit. */
export function wordsOf(text: string): string[] {
	return text.normalize('NFD').replace(/\p{M}+/gu, '').toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
}

/** The text's words, each after a space: `includes(' ' + w)` finds the ones starting with w. */
export const spaced = (text: string) => ' ' + wordsOf(text).join(' ');

/** Every one of `words` (from `wordsOf`) starts a word of `text`. */
export function matchesWords(text: string, words: string[]): boolean {
	const s = spaced(text);
	return words.every((w) => s.includes(' ' + w));
}

/** File names prepared for matching, kept per photo: 80,000 of them on every letter typed would be slow. */
const names = new WeakMap<CatalogAsset, string>();
function nameOf(a: CatalogAsset): string {
	let s = names.get(a);
	if (s === undefined) names.set(a, (s = spaced(a.name)));
	return s;
}

/** Photos matching every word, newest first (the server's order). */
export function searchCatalog(query: string, c: SearchCatalog, texts?: Texts | null): string[] {
	const words = wordsOf(query);
	if (!words.length) return [];
	const matching = <T>(list: T[], text: (x: T) => string) => {
		const prepared = list.map((x) => [x, spaced(text(x))] as const);
		return (w: string) => prepared.filter(([, s]) => s.includes(' ' + w)).map(([x]) => x);
	};
	const folders = matching(c.folders, (f) => f.relPath);
	const albums = matching(c.albums, (a) => a.title);
	const people = matching(c.people.filter((p) => !p.hidden && p.name), (p) => p.name!);
	const places = matching(c.places, (p) => `${p.name} ${p.region ?? ''} ${p.country}`);
	// Per word, what it matches besides file names; a photo needs every word, each found anywhere.
	const tests = words.map((w) => ({
		start: ' ' + w,
		folders: new Set(folders(w).map((f) => f.id)),
		people: new Set(people(w).map((p) => p.id)),
		places: new Set(places(w).map((p) => p.id)),
		inAlbums: new Set(albums(w).flatMap((a) => a.assetIds))
	}));
	const out: string[] = [];
	for (let i = c.assets.length - 1; i >= 0; i--) {
		const a = c.assets[i];
		const hit = tests.every(
			(t) =>
				(a.pl != null && t.places.has(a.pl)) ||
				(t.folders.size > 0 && a.folders.some((f) => t.folders.has(f))) ||
				(t.people.size > 0 && !!a.pp?.some((p) => t.people.has(p))) ||
				t.inAlbums.has(a.id) ||
				nameOf(a).includes(t.start) ||
				!!texts?.get(a.id)?.includes(t.start)
		);
		if (hit) out.push(a.id);
	}
	return out;
}

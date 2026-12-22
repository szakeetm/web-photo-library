<script lang="ts">
	import { untrack } from 'svelte';
	import { page } from '$app/state';
	import { replaceState } from '$app/navigation';
	import { api } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { photoTexts } from '#lib/photoTexts.svelte.ts';
	import { matchesWords, searchCatalog, wordsOf } from '#lib/localSearch.ts';
	import { Selection } from '#lib/selection.svelte.ts';
	import PhotoBrowser from '#lib/components/PhotoBrowser.svelte';
	import TitleBar from '#lib/components/TitleBar.svelte';
	import SelectButton from '#lib/components/SelectButton.svelte';
	import Icon from '#lib/components/Icon.svelte';
	import { folderHref } from '#lib/sources.ts';

	const selection = new Selection();
	let q = $state(page.url.searchParams.get('q') ?? '');
	/** What the server found (it also reads text in photos and descriptions); null until it answers. */
	let found = $state.raw<{ query: string; ids: string[]; more: number } | null>(null);
	/** What the catalog on this device finds: there at once, also offline. */
	const local = $derived(found || !q.trim() ? [] : searchCatalog(q, app, photoTexts.texts));
	/** (the server's are shown once the catalog, still loading on a fresh start, has them) */
	const ids = $derived(found ? found.ids.filter((i) => app.byId.has(i)) : local);
	/** The server is searching (from the moment the query changes until its results are in). */
	let searching = $state(false);
	/** Why the last search on the server failed (not aborted, and not for want of a connection). */
	let failed = $state<string | null>(null);
	/** While typing, the last query's results stay this long for the server to answer: on a good
	 *  connection they are replaced once, not by this device's and then by the server's. */
	const HOLD_MS = 500;
	let input: HTMLInputElement;
	void photoTexts.load();

	$effect(() => {
		const query = q.trim();
		const online = net.online; // back online: ask the server then
		failed = null;
		searching = false;
		const had = untrack(() => found);
		if (!query) {
			found = null;
			return;
		}
		const answered = had?.query === query;
		if (!online && !answered) found = null;
		const ask = online && !answered;
		searching = ask;
		const c = new AbortController();
		const hold = ask && had ? setTimeout(() => (found = null), HOLD_MS) : undefined;
		const t = setTimeout(async () => {
			const url = new URL(location.href);
			url.searchParams.set('q', query);
			replaceState(url, page.state);
			if (!ask) return;
			try {
				const r = await api.search(query, c.signal);
				if (c.signal.aborted) return;
				const here = new Set(searchCatalog(query, app, photoTexts.texts));
				found = { query, ids: r.ids, more: r.ids.filter((i) => app.byId.has(i) && !here.has(i)).length };
			} catch (e) {
				// aborted by a newer query (which is searching now), by going offline or by leaving the
				// page; otherwise it failed, and this device's results stay
				if (c.signal.aborted) return;
				found = null;
				failed = e instanceof Error ? e.message : String(e);
			}
			clearTimeout(hold);
			searching = false;
		}, 200);
		return () => {
			clearTimeout(t);
			clearTimeout(hold);
			// leaving mid-search: its results must not land
			c.abort();
		};
	});
	// a new search keeps only the selected photos it still shows
	$effect(() => {
		const shown = new Set(ids);
		untrack(() => {
			if ([...selection.ids].some((i) => !shown.has(i))) selection.ids = new Set([...selection.ids].filter((i) => shown.has(i)));
		});
	});
	const status = $derived.by(() => {
		const n = local.length;
		const here = `${n.toLocaleString()} ${n === 1 ? 'result' : 'results'} from this device`;
		if (!app.loaded) return 'Opening the library…';
		if (searching) {
			if (found) return 'Searching…'; // the last query's results, about to be replaced
			return n ? `${here}. Searching for more results on the server…` : 'Nothing found on this device yet. Searching on the server…';
		}
		if (found) return found.more ? `${found.more.toLocaleString()} more found on the server` : 'Server searched too: nothing more found';
		if (!net.online) return `Offline: ${here}.${photoTexts.texts ? '' : " Text in photos isn't on this device yet; it is searched when the server is back."}`;
		return failed ? `${here}. The server's search failed: ${failed}` : here;
	});
	const sections = $derived([{ key: 'results', label: null, items: ids }]);

	// ---- suggestions: what the search can find, from the library itself (most photos first)

	type Kind = 'people' | 'places' | 'albums' | 'folders';
	const kinds: { key: Kind; label: string; icon: string }[] = [
		{ key: 'people', label: 'People', icon: 'people' },
		{ key: 'places', label: 'Places', icon: 'map' },
		{ key: 'albums', label: 'Albums', icon: 'albums' },
		{ key: 'folders', label: 'Folders', icon: 'folder' }
	];

	/** Every suggestion per kind, most photos first, names unique. */
	const all = $derived.by(() => {
		const rank = (m: Map<string, number>) => [...m].sort((a, b) => b[1] - a[1]).map(([n]) => n);
		const add = (m: Map<string, number>, name: string | null | undefined, n: number) => {
			const s = name?.trim();
			if (s) m.set(s, (m.get(s) ?? 0) + n);
		};
		const people = new Map<string, number>();
		for (const p of app.people) if (!p.hidden) add(people, p.name, p.count);
		const places = new Map<string, number>();
		for (const p of app.places) add(places, p.name, perPlace.get(p.id) ?? 0);
		const albums = new Map<string, number>();
		for (const a of app.albums) add(albums, a.title, a.assetIds.length);
		const folders = new Map<string, number>();
		for (const f of app.folders) if (f.parentId != null) add(folders, f.name, f.count);
		return { people: rank(people), places: rank(places), albums: rank(albums), folders: rank(folders) } as Record<Kind, string[]>;
	});

	/** Photos per place. */
	const perPlace = $derived.by(() => {
		const m = new Map<number, number>();
		for (const a of app.assets) if (a.pl != null) m.set(a.pl, (m.get(a.pl) ?? 0) + 1);
		return m;
	});

	/** Where a chip goes: the person's, place's, album's or folder's own page (the one with the most
	 *  photos when several share the name). */
	const pages = $derived.by(() => {
		const out: Partial<Record<Kind, Map<string, { href: string; n: number }>>> = {};
		const add = (k: Kind, name: string | null | undefined, href: string, n: number) => {
			const s = name?.trim();
			if (!s) return;
			const m = (out[k] ??= new Map());
			const had = m.get(s);
			if (!had || n > had.n) m.set(s, { href, n });
		};
		for (const p of app.people) if (!p.hidden) add('people', p.name, `/people/${p.id}`, p.count);
		for (const p of app.places) add('places', p.name, `/places/${p.id}`, perPlace.get(p.id) ?? 0);
		for (const a of app.albums) add('albums', a.title, `/albums/${a.id}`, a.assetIds.length);
		for (const f of app.folders) if (f.parentId != null) add('folders', f.name, folderHref(f.root, f.relPath), f.count);
		return out;
	});

	const typing = $derived(!!q.trim());
	/** Every word typed (a name matches when each starts one of its words, like the search). */
	const words = $derived(wordsOf(q));
	/** Chips shown per kind while typing, until its "+N more" is tapped. */
	const FIRST = 8;
	let expanded = $state<Set<Kind>>(new Set());
	$effect(() => {
		void q;
		expanded = new Set();
	});

	/** Rows to show: examples while empty; while typing, the people, places, albums and folders matching
	 *  every word, each kind a section of its own (what's searched for most: they open their pages). */
	const rows = $derived(
		kinds
			.map((k) => {
				const matching = typing ? all[k.key].filter((n) => matchesWords(n, words)) : all[k.key];
				const limit = typing ? (expanded.has(k.key) ? Infinity : FIRST) : 12;
				return { ...k, total: matching.length, items: matching.slice(0, limit) };
			})
			.filter((r) => r.items.length)
	);

	function pick(name: string) {
		q = (q.replace(/\S*$/, '') + name).trimStart() + ' ';
		input?.focus();
	}
</script>

<TitleBar title="Search" subtitle={searching && !ids.length ? 'Searching…' : typing && app.loaded ? `${ids.length} ${ids.length === 1 ? 'photo' : 'photos'}` : undefined}>
	{#snippet actions()}
		{#if ids.length}
			<SelectButton {selection} />
		{/if}
	{/snippet}
</TitleBar>
<div class="box">
	<!-- svelte-ignore a11y_autofocus -->
	<input type="search" placeholder="People, places, albums, folders, text in photos" bind:value={q} bind:this={input} autofocus
		autocapitalize="off" spellcheck="false" enterkeyhint="search" />
</div>

{#if !q.trim()}
	<p class="hint muted">
		Every word has to match, and words match from their start: <b>bea</b> finds beach. Combine them:
		<b>{all.people[0] ?? 'Anna'} {all.places[0] ?? 'Paris'}</b>. Text in photos and file names work too (<b>IMG_1234</b>).
	</p>
{/if}
{#if rows.length}
	<div class="rows" class:typing>
		{#each rows as r (r.key)}
			<div class="row">
				<div class="label muted">{r.label}{#if typing}{` · ${r.total}`}{/if}</div>
				<div class="chips">
					{#each r.items as name (name)}
						{@const to = pages[r.key]?.get(name)}
						{#if to}
							<a class="chip" href={to.href}><Icon name={r.icon} size={15} /><span class="name">{name}</span></a>
						{:else}
							<button class="chip" onclick={() => pick(name)}><Icon name={r.icon} size={15} /><span class="name">{name}</span></button>
						{/if}
					{/each}
					{#if typing && r.items.length < r.total}
						<button class="chip more" onclick={() => (expanded = new Set([...expanded, r.key]))}>+{r.total - r.items.length} more</button>
					{/if}
				</div>
			</div>
		{/each}
	</div>
{/if}

{#if typing}
	<!-- where the results come from, and whether more may follow: always one line, so the photos stay put -->
	<div class="status muted" class:error={!!failed && net.online} role="status" aria-live="polite">
		{#if searching}<span class="spin"></span>{/if}
		<span>{status}</span>
	</div>
{/if}
{#if typing && app.loaded && ids.length === 0 && !searching}
	<p class="empty muted">No photos match “{q.trim()}”.</p>
{:else if ids.length}
	{#if typing && rows.length}<div class="label muted photos">Photos · {ids.length}</div>{/if}
	<PhotoBrowser {sections} {selection} />
{/if}

<style>
	.box {
		padding: 4px 14px 12px;
	}
	input {
		width: 100%;
		border: none;
		background: var(--bg-elevated);
		border-radius: 10px;
		padding: 10px 12px;
		font: inherit;
		font-size: 16px;
		color: inherit;
	}
	.hint {
		margin: 0 14px 14px;
		font-size: 13px;
		line-height: 1.45;
	}
	.hint b {
		font-weight: 600;
		color: var(--fg);
	}
	.rows {
		display: flex;
		flex-direction: column;
		gap: 12px;
		margin-bottom: 14px;
	}
	/* while typing: the matches wrap onto as many lines as they need, long names cut short */
	.rows.typing .chips {
		flex-wrap: wrap;
		overflow-x: visible;
	}
	.rows.typing .chip {
		max-width: 100%;
	}
	.rows.typing .chip > :global(svg) {
		flex: none;
	}
	.chip .name {
		overflow: hidden;
		text-overflow: ellipsis;
	}
	.chip.more {
		color: var(--accent);
	}
	.label.photos {
		padding-top: 2px;
	}
	.label {
		font-size: 12px;
		font-weight: 600;
		text-transform: uppercase;
		letter-spacing: 0.04em;
		padding: 0 14px 6px;
	}
	.chips {
		display: flex;
		gap: 8px;
		overflow-x: auto;
		padding: 0 14px;
		scrollbar-width: none;
	}
	.chips::-webkit-scrollbar {
		display: none;
	}
	.chip {
		flex: none;
		display: flex;
		align-items: center;
		gap: 6px;
		border: none;
		border-radius: 999px;
		padding: 6px 12px;
		background: var(--bg-elevated);
		color: inherit;
		font: inherit;
		font-size: 14px;
		white-space: nowrap;
		cursor: pointer;
		text-decoration: none;
	}
	.chip :global(svg) {
		opacity: 0.6;
	}
	.chip:hover {
		background: var(--separator);
	}
	.empty {
		text-align: center;
		padding: 60px 20px;
	}
	.status.error {
		color: var(--danger);
	}
	.status {
		display: flex;
		align-items: center;
		gap: 8px;
		padding: 0 14px 12px;
		font-size: 13px;
		line-height: 1.35;
	}
	.spin {
		flex: none;
		width: 14px;
		height: 14px;
		border: 2px solid currentColor;
		border-right-color: transparent;
		border-radius: 50%;
		animation: spin 0.8s linear infinite;
	}
	@keyframes spin {
		to {
			transform: rotate(360deg);
		}
	}
</style>

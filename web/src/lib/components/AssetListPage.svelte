<script lang="ts">
	// A page that is just a list of photos by month (Favourites, Videos, a place…): the title bar with
	// Select, the photos, and what to say when there are none.
	import type { CatalogAsset } from '#lib/api.ts';
	import type { SortPolicy } from '#lib/gridView.svelte.ts';
	import { app } from '#lib/state.svelte.ts';
	import { groupByMonth, monthLabel } from '#lib/dates.ts';
	import { Selection } from '#lib/selection.svelte.ts';
	import PhotoBrowser from './PhotoBrowser.svelte';
	import TitleBar from './TitleBar.svelte';
	import SelectButton from './SelectButton.svelte';

	let {
		title,
		subtitle,
		back,
		assets,
		empty,
		newestFirst = false,
		key = '',
		order = null,
		videos = false
	}: {
		title: string;
		/** default: how many */
		subtitle?: string;
		back?: string;
		/** oldest first */
		assets: CatalogAsset[];
		/** said when there are none */
		empty: string;
		/** months newest first (like the Library) */
		newestFirst?: boolean;
		/** which place, kind… the page shows: SvelteKit reuses the page, so a new one starts unselected */
		key?: string | number;
		order?: SortPolicy | null;
		/** only videos (sortable by length and size too) */
		videos?: boolean;
	} = $props();

	const selection = new Selection();
	const sections = $derived(
		groupByMonth(newestFirst ? assets.toReversed() : assets).map((g) => ({
			key: key === '' ? g.key : `${key}-${g.key}`,
			label: monthLabel(g.key),
			items: g.items.map((a) => a.id)
		}))
	);
	$effect(() => {
		void key;
		selection.clear();
	});
</script>

<TitleBar {title} subtitle={subtitle ?? String(assets.length)} {back}>
	{#snippet actions()}
		{#if assets.length}<SelectButton {selection} />{/if}
	{/snippet}
</TitleBar>

{#if app.loaded && assets.length === 0}
	<p class="empty muted">{empty}</p>
{:else}
	<PhotoBrowser {sections} {selection} {order} {videos} />
{/if}

<style>
	.empty {
		text-align: center;
		padding: 80px 20px;
		max-width: 520px;
		margin: 0 auto;
	}
</style>

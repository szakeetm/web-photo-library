<script lang="ts">
	// Grid + selection + viewer. The open photo lives in history state, so Back closes the viewer.
	import { pushState, replaceState } from '$app/navigation';
	import { page } from '$app/state';
	import type { Section } from '#lib/gridLayout.ts';
	import { applyView, filterLabel as nameOfFilter, gridView, isVideoFilter, naturalOrder, SORTS, type SortPolicy } from '#lib/gridView.svelte.ts';
	import { app } from '#lib/state.svelte.ts';
	import { Selection, SELECT_ALL_MAX, selectAllRefused } from '#lib/selection.svelte.ts';
	import { hint } from '#lib/hint.svelte.ts';
	import { stillBatch } from '#lib/stillBatch.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { dialogOpen, forField } from '#lib/keys.ts';
	import ActionBar from './ActionBar.svelte';
	import Grid from './Grid.svelte';
	import Viewer from './Viewer.svelte';
	import Icon from './Icon.svelte';
	import { sizeLabel, summarize } from '#lib/summary.ts';

	let {
		sections,
		startAtEnd = false,
		albumId,
		selection = new Selection(),
		trash = false,
		sortable = true,
		order = null,
		videos = false
	}: {
		sections: Section[];
		startAtEnd?: boolean;
		albumId?: number;
		selection?: Selection;
		trash?: boolean;
		/** the order can be changed */
		sortable?: boolean;
		/** the page's own order (see SortPolicy); otherwise the choice is kept for the session */
		order?: SortPolicy | null;
		/** only videos: they can also be sorted by length and size */
		videos?: boolean;
	} = $props();

	// Filter and sort (title bar menu); not in the Trash.
	$effect(() => {
		if (trash) return;
		return gridView.attach(page.url.pathname, sortable, order, videos);
	});
	$effect(() => {
		gridView.natural = naturalOrder(sections, app.byId);
	});
	const filtered = $derived(!trash && gridView.enabled ? applyView(sections, app.byId, gridView.filter, gridView.sort) : sections);
	const ids = $derived(filtered.flatMap((s) => s.items));
	/** Live Photos views (the collection, or the Live Photos filter): thumbnails mark the ones kept as still. */
	const stillMarks = $derived(
		page.url.pathname === '/live' || (!trash && gridView.enabled && (gridView.filter === 'live' || gridView.filter.startsWith('live:')))
	);
	/** Live Photos › Objects and › Kept still have a button for their whole list. */
	const batch = $derived(
		trash || !gridView.enabled || !ids.length ? null : gridView.filter === 'live:o' ? true : gridView.filter === 'live:still' ? false : null
	);
	const filterLabel = $derived(
		[
			gridView.filter !== 'all' ? nameOfFilter(gridView.filter) : '',
			(gridView.sort ?? gridView.natural) !== gridView.baseline ? SORTS.find((s) => s.key === (gridView.sort ?? gridView.natural))?.label : ''
		]
			.filter(Boolean)
			.join(' · ')
	);
	/** Videos filters (Videos, a codec, a size class) also show the total size. */
	const videoFilter = $derived(isVideoFilter(gridView.filter));
	const filteredSize = $derived(!trash && gridView.enabled && videoFilter ? sizeLabel(summarize(ids.map((i) => app.byId.get(i)))) : '');
	const open = $derived(page.state.viewer && ids.includes(page.state.viewer) ? page.state.viewer : null);

	// The open photo left this list (unfavourited in Favourites, kept still under a Live filter, synced
	// away…): its neighbour shows, or the viewer closes through history, so Back isn't left on a stale
	// entry and the photo coming back (a failed request) doesn't reopen it.
	let shownIds: string[] = [];
	/** The viewer is closing (history.back() pending) for this photo: don't close twice. */
	let closingFor: string | null = null;
	function closeViewer() {
		closingFor = page.state.viewer ?? null;
		history.back();
	}
	$effect(() => {
		const now = ids;
		const before = shownIds;
		shownIds = now;
		const v = page.state.viewer;
		if (!v) closingFor = null;
		if (!v || v === closingFor || now.includes(v)) return;
		const at = before.indexOf(v);
		if (at < 0) return; // not in the list yet (the catalog still loading)
		const left = new Set(now);
		const next = before.slice(at + 1).find((i) => left.has(i)) ?? before.slice(0, at).findLast((i) => left.has(i));
		if (next) replaceState('', { viewer: next });
		else closeViewer();
	});

	// Desktop (Photos on the Mac): a click selects that photo; a click on the selected photo (so also a
	// double-click) or Space opens it,
	// ⌘/Ctrl-click adds and removes, shift-click selects a range; the action bar shows from two photos on.
	// Phones: a tap opens the photo; Select or a long press start selecting, and taps add and remove.
	const desktop = typeof matchMedia !== 'undefined' && matchMedia('(hover: hover) and (pointer: fine)').matches;

	function activate(id: string, e: MouseEvent) {
		if (e.shiftKey) {
			// a range from the last clicked photo
			if (!desktop) selection.start();
			if (selection.anchor && selection.ids.size) selection.extendTo(ids, id);
			else selection.toggle(id);
		} else if (e.metaKey || e.ctrlKey) {
			if (!desktop) selection.start();
			selection.toggle(id);
			// unselecting the last one ends selecting
			if (selection.count === 0) selection.clear();
		} else if (desktop && !selection.explicit) {
			// a click selects just that photo; a second click on it opens it (closing the viewer leaves it selected)
			if (selection.count === 1 && selection.ids.has(id)) pushState('', { viewer: id });
			else selection.only(id);
		} else if (selection.active) {
			selection.toggle(id);
		} else {
			pushState('', { viewer: id });
		}
	}

	// Desktop: the photo last open in the viewer stays selected (unless Select was pressed), so Space
	// opens it again and the arrow keys move on from it.
	let lastOpen: string | null = null;
	$effect(() => {
		if (open) lastOpen = open;
		else if (lastOpen) {
			if (desktop && !selection.explicit && ids.includes(lastOpen)) selection.only(lastOpen);
			lastOpen = null;
		}
	});
	// photos that left this list (deleted, filtered out) leave the selection
	$effect(() => {
		const shown = new Set(ids);
		if ([...selection.ids].some((i) => !shown.has(i))) {
			const keep = [...selection.ids].filter((i) => shown.has(i));
			if (keep.length) selection.ids = new Set(keep);
			else selection.clear();
		}
	});

	$effect(() => {
		const onKey = (e: KeyboardEvent) => {
			if (open || forField(e)) return;
			if ((e.metaKey || e.ctrlKey) && e.key === 'a') {
				e.preventDefault(); // not the page's text either
				if (ids.length <= SELECT_ALL_MAX) selection.selectAll(ids);
				else hint.show(selectAllRefused(ids.length));
			} else if (e.key === 'Escape' && (selection.count || selection.explicit)) selection.clear();
			else if (e.key === ' ' && !e.metaKey && !e.ctrlKey && !e.altKey && !dialogOpen()) {
				// one selected photo opens; several: nothing; none: Space scrolls the page
				if (!selection.count) return;
				e.preventDefault();
				const target = selection.count === 1 ? selection.cursor : null;
				if (target && ids.includes(target)) pushState('', { viewer: target });
			}
		};
		window.addEventListener('keydown', onKey);
		return () => window.removeEventListener('keydown', onKey);
	});
</script>

{#if !trash && gridView.enabled && gridView.active}
	<div class="viewrow">
		<div class="viewchip">
			<span>{filterLabel}</span>
			{#if gridView.filter !== 'all'}<span class="count" title="Matching this filter">{ids.length.toLocaleString()}{filteredSize ? ` · ${filteredSize}` : ''}</span>{/if}
			<button class="icon-btn" aria-label="Show all" title="Show all" onclick={() => gridView.set('all', null)}><Icon name="close" size={14} /></button>
		</div>
		{#if batch != null}
			{#if stillBatch.busy}
				<span class="batchnote muted"
					>{stillBatch.busy.still ? 'Keeping as still' : 'Making Live again'}… {stillBatch.busy.done.toLocaleString()} of {stillBatch.busy.total.toLocaleString()}</span
				>
			{:else}
				<button class="batchbtn" disabled={!net.online} onclick={() => stillBatch.run([...ids], batch)}
					>{batch ? `Keep all ${ids.length.toLocaleString()} as still…` : `Make all ${ids.length.toLocaleString()} Live again…`}</button
				>
			{/if}
		{/if}
	</div>
	{#if ids.length === 0 && sections.some((s) => s.items.length)}
		<p class="nomatch muted">Nothing here matches “{filterLabel}”.</p>
	{/if}
{/if}
<Grid sections={filtered} {startAtEnd} {selection} {stillMarks} onFocusMove={desktop ? (id) => selection.only(id) : undefined} onActivate={activate} onLongPress={(id) => selection.start(id)} />
<!-- one photo selected on a desktop: no bar (open it to act on it), but its keys (⌫, L/R) work -->
{#if selection.active || selection.count}
	<ActionBar {selection} order={ids} {albumId} {trash} hidden={!selection.active} />
{/if}
{#if stillBatch.undo}
	<div class="undo" role="status" aria-live="polite">
		<span>{stillBatch.undo.text}</span>
		<button class="link" onclick={() => stillBatch.undoLast()}>Undo</button>
		<button class="close" aria-label="Dismiss" onclick={() => stillBatch.dismiss()}>×</button>
	</div>
{/if}
{#if open}
	<Viewer {ids} id={open} onChange={(id) => replaceState('', { viewer: id })} onClose={closeViewer} {trash} />
{/if}

<style>
	.viewrow {
		display: flex;
		align-items: center;
		flex-wrap: wrap;
		gap: 4px 10px;
		margin: 2px 12px 6px;
	}
	.viewrow .viewchip {
		margin: 0;
	}
	/* a whole Live Photos category at once: at the right end, clear of the month label floating in the middle */
	.batchbtn,
	.batchnote {
		margin-left: auto;
	}
	.batchbtn {
		padding: 4px 12px;
		border: none;
		border-radius: 999px;
		font: inherit;
		font-size: 13px;
		font-weight: 600;
		color: white;
		background: var(--accent);
		cursor: pointer;
	}
	.batchbtn:disabled {
		opacity: 0.5;
		cursor: default;
	}
	.batchnote {
		font-size: 13px;
	}
	/* Undo after a batch (as after a deletion) */
	.undo {
		position: fixed;
		z-index: 302;
		left: 50%;
		bottom: calc(var(--tabbar-h, 0px) + 20px + env(safe-area-inset-bottom));
		transform: translateX(-50%);
		display: flex;
		align-items: center;
		gap: 14px;
		padding: 10px 12px 10px 16px;
		border-radius: 12px;
		background: rgba(30, 30, 30, 0.92);
		color: white;
		font-size: 14px;
		box-shadow: 0 8px 30px rgba(0, 0, 0, 0.3);
	}
	.undo .link {
		border: none;
		background: none;
		color: #4da3ff;
		font: inherit;
		font-weight: 600;
		cursor: pointer;
		padding: 4px;
	}
	.undo .close {
		border: none;
		background: none;
		color: rgba(255, 255, 255, 0.7);
		font-size: 18px;
		cursor: pointer;
		padding: 0 4px;
	}
	@media (min-width: 768px) {
		.undo {
			left: calc(50% + var(--sidebar-w) / 2);
			bottom: 24px;
		}
	}
	.viewchip {
		display: flex;
		align-items: center;
		gap: 2px;
		width: fit-content;
		margin: 2px 12px 6px;
		padding: 2px 4px 2px 12px;
		border-radius: 999px;
		font-size: 13px;
		font-weight: 600;
		color: var(--accent);
		background: color-mix(in srgb, var(--accent) 14%, transparent);
	}
	/* how many match the filter (the title bar keeps the whole view's count) */
	.viewchip .count {
		margin-left: 6px;
		padding: 0 7px;
		border-radius: 999px;
		font-weight: 500;
		font-variant-numeric: tabular-nums;
		background: color-mix(in srgb, var(--accent) 16%, transparent);
	}
	.viewchip .icon-btn {
		padding: 4px;
		color: inherit;
	}
	.nomatch {
		text-align: center;
		padding: 40px 20px;
	}
</style>

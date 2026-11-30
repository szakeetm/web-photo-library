<script lang="ts">
	import { goto } from '$app/navigation';
	import { page } from '$app/state';
	import { api } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { sortByLocalTime } from '#lib/dates.ts';
	import { net } from '#lib/net.svelte.ts';
	import { confirmDownload, pins, pinStatus } from '#lib/pins.svelte.ts';
	import DownloadBar from '#lib/components/DownloadBar.svelte';
	import MultiExportSheet from '#lib/components/MultiExportSheet.svelte';
	import { Selection } from '#lib/selection.svelte.ts';
	import PhotoBrowser from '#lib/components/PhotoBrowser.svelte';
	import TitleBar from '#lib/components/TitleBar.svelte';
	import SelectButton from '#lib/components/SelectButton.svelte';
	import Icon from '#lib/components/Icon.svelte';

	let menu = $state(false);
	let exporting = $state(false);

	const selection = new Selection();
	const id = $derived(Number(page.params.id));
	// SvelteKit reuses this page between albums: never carry a selection over.
	$effect(() => {
		void id;
		selection.clear();
		menu = false;
	});
	const album = $derived(app.albums.find((a) => a.id === id));
	// Always oldest to newest (by the date shown, including adjusted dates); no sort control.
	const items = $derived(
		album ? sortByLocalTime(album.assetIds.map((i) => app.byId.get(i)).filter((a) => a != null)).map((a) => a.id) : []
	);
	const sections = $derived([{ key: `album-${id}`, label: null, items }]);
	const pin = $derived(pins.records[id]);

	async function toggleDownload() {
		if (!album) return;
		if (pin) {
			await pins.remove(album.id);
		} else if (confirmDownload(album.title, items.length)) {
			await pins.download(album);
		}
	}

	async function rename() {
		if (!album) return;
		const title = prompt('Album name', album.title);
		if (!title?.trim() || title.trim() === album.title) return;
		try {
			await api.updateAlbum(album.id, { title: title.trim() });
			await app.reload();
		} catch (e) {
			alert((e as Error).message);
		}
	}
	async function remove() {
		if (!album || !confirm(`Delete the album “${album.title}”?\nThe photos themselves are not deleted.`)) return;
		try {
			await api.deleteAlbum(album.id);
		} catch (e) {
			alert((e as Error).message);
			return;
		}
		await app.reload();
		goto('/albums');
	}
</script>

<TitleBar
	title={album?.title ?? 'Album'}
	subtitle={album ? `${items.length}` + (pin ? ` · ${pinStatus(pin, net.online)}` : '') : undefined}
	back="/albums"
>
	{#snippet actions()}
		{#if album}
			{#if items.length}
				<SelectButton {selection} />
			{/if}
			<div class="menuwrap">
				<button class="icon-btn" aria-label="More" aria-expanded={menu} onclick={() => (menu = !menu)}><Icon name="more" /></button>
				{#if menu}
					<div class="menu" role="menu">
						{#if !app.local || pin}
							<button role="menuitem" disabled={!pin && !net.online} onclick={() => { menu = false; toggleDownload(); }}
								>{pin ? 'Remove Download' : 'Download to This Device'}</button>
						{/if}
						<button role="menuitem" disabled={!net.online || !items.length} onclick={() => { menu = false; exporting = true; }}>Export Album…</button>
						<button role="menuitem" disabled={!net.online} onclick={() => { menu = false; rename(); }}>Rename</button>
						<button role="menuitem" class="danger" disabled={!net.online} onclick={() => { menu = false; remove(); }}>Delete Album</button>
					</div>
				{/if}
			</div>
		{/if}
	{/snippet}
</TitleBar>

<DownloadBar {pin} />
{#if exporting && album}
	<MultiExportSheet albums={[album.id]} onClose={() => (exporting = false)} />
{/if}

{#if app.loaded && !album}
	<p class="empty muted">Album not found.</p>
{:else if album && items.length === 0}
	<p class="empty muted">No photos yet. Select photos in the Library and choose “Add to album”.</p>
{:else}
	<PhotoBrowser {sections} {selection} albumId={id} order={{ initial: 'oldest', remember: 'albums' }} />
{/if}

<style>
	.menuwrap {
		position: relative;
	}
	.menu {
		position: absolute;
		right: 0;
		top: 36px;
		min-width: 170px;
		background: var(--bg);
		border-radius: 10px;
		box-shadow: 0 8px 30px rgba(0, 0, 0, 0.2);
		border: 0.5px solid var(--separator);
		padding: 4px;
		z-index: 40;
	}
	.menu button {
		display: block;
		width: 100%;
		text-align: left;
		border: none;
		background: none;
		padding: 9px 12px;
		border-radius: 7px;
		cursor: pointer;
	}
	.menu button:hover {
		background: var(--bg-elevated);
	}
	.menu button:disabled {
		opacity: 0.4;
	}
	.menu .danger {
		color: var(--danger);
	}
	.empty {
		text-align: center;
		padding: 80px 20px;
	}
</style>

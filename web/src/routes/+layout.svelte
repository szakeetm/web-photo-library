<script lang="ts">
	import { outbox } from '#lib/outbox.svelte.ts';
	const changes = (n: number) => (n === 1 ? '1 change' : `${n.toLocaleString()} changes`);
	import { focusTrap } from '#lib/focusTrap.ts';
	import '../app.css';
	import { onMount } from 'svelte';
	import { afterNavigate, goto, replaceState } from '$app/navigation';
	import { page, updated } from '$app/state';
	import Icon from '#lib/components/Icon.svelte';
	import { app } from '#lib/state.svelte.ts';
	import { gridView, inLiveGroup, LIVE_GROUPS, VIDEO_SIZES, videoSizeKey, type ViewFilter } from '#lib/gridView.svelte.ts';
	import { codecLabel } from '#lib/video.ts';
	import { net } from '#lib/net.svelte.ts';
	import { pins } from '#lib/pins.svelte.ts';
	import { photoTexts } from '#lib/photoTexts.svelte.ts';
	import { applyUpdate, registerServiceWorker } from '#lib/sw.ts';
	import { uploads } from '#lib/uploadsInstance.svelte.ts';
	import DropZone from '#lib/components/DropZone.svelte';
	import UploadSheet from '#lib/components/UploadSheet.svelte';
	import DeleteFlow from '#lib/components/DeleteFlow.svelte';
	import LibraryDownload from '#lib/components/LibraryDownload.svelte';
	import SyncStatus from '#lib/components/SyncStatus.svelte';
	import ShortcutsSheet from '#lib/components/ShortcutsSheet.svelte';
	import Hint from '#lib/components/Hint.svelte';
	import type { LayoutProps } from './$types';
	import type { FolderNode } from '#lib/api.ts';
	import { isFlat, kindIcon, sources } from '#lib/sources.ts';
	import { sidebarTree } from '#lib/sidebarTree.svelte.ts';
	import SidebarFolder from '#lib/components/SidebarFolder.svelte';

	// Remember, in each new history entry, which page it was opened from (see App.PageState.from).
	afterNavigate((nav) => {
		if (nav.type === 'enter' || nav.type === 'popstate' || !nav.from || nav.from.url.origin !== location.origin) return;
		const from = nav.from.url.pathname + nav.from.url.search;
		if (page.state.from !== from) replaceState('', { ...page.state, from });
	});

	let { children }: LayoutProps = $props();

	const tabs = [
		{ href: '/', label: 'Library', icon: 'photos' },
		{ href: '/albums', label: 'Collections', icon: 'collections' },
		{ href: '/search', label: 'Search', icon: 'search' },
		{ href: '/settings', label: 'Settings', icon: 'settings' }
	];
	// Albums, favourites, folders, uploads, people and places all live under Collections on the phone.
	const albumsSection = ['/albums', '/favorites', '/edited', '/archive', '/videos', '/live', '/folders', '/uploads', '/people', '/places', '/trash'];
	const active = (href: string) =>
		href === '/'
			? page.url.pathname === '/'
			: href === '/albums'
				? albumsSection.some((p) => page.url.pathname.startsWith(p)) || collectionTab != null
				: page.url.pathname.startsWith(href);
	// On the phone, Collections has its own tabs (a second bar above the main one); the ones that
	// don't fit are under More, a menu that opens above it.
	type SubTab = { href: string; label: string; icon: string; also: string[] };
	const collectionTabs: SubTab[] = [
		{ href: '/albums', label: 'Albums', icon: 'albums', also: ['/edited', '/live', '/media'] },
		{ href: '/folders', label: 'Folders', icon: 'folder', also: ['/uploads', '/sources'] },
		{ href: '/archive', label: 'Archive', icon: 'archive', also: [] }
	];
	/** last, after More */
	const trashTab: SubTab = { href: '/trash', label: 'Trash', icon: 'trash', also: [] };
	const moreTabs: SubTab[] = [
		{ href: '/people', label: 'People', icon: 'people', also: [] },
		{ href: '/places', label: 'Places', icon: 'map', also: [] },
		{ href: '/duplicates', label: 'Duplicates', icon: 'duplicate', also: [] },
		{ href: '/favorites', label: 'Favourites', icon: 'heart', also: [] },
		{ href: '/videos', label: 'Videos', icon: 'video', also: [] }
	];
	const under = (p: string) => page.url.pathname === p || page.url.pathname.startsWith(p + '/');
	const collectionTab = $derived([...collectionTabs, trashTab, ...moreTabs].find((t) => [t.href, ...t.also].some(under)));
	/** the open page when it is one under More (the More tab then shows it) */
	const moreTab = $derived(collectionTab && moreTabs.includes(collectionTab) ? collectionTab : null);
	let moreOpen = $state(false);
	$effect(() => {
		void page.url.pathname;
		moreOpen = false;
	});
	const exact = (href: string) => page.url.pathname === href || page.url.pathname.startsWith(href + '/');
	/** Desktop sidebar filters: each shows the Library filtered (media types only when there are any). */
	const filterLinks = $derived(
		[
			{ f: 'favorites' as ViewFilter, label: 'Favourites', icon: 'heart', show: true },
			{ f: 'edited' as ViewFilter, label: 'Edited', icon: 'edit', show: true },
			{ f: 'videos' as ViewFilter, label: 'Videos', icon: 'video', show: true },
			{ f: 'live' as ViewFilter, label: 'Live Photos', icon: 'live', show: true },
			{ f: 'selfies' as ViewFilter, label: 'Selfies', icon: 'photos', show: app.index.selfies.length > 0 },
			{ f: 'portraits' as ViewFilter, label: 'Portraits', icon: 'photos', show: app.index.portraits.length > 0 },
			{ f: 'screenshots' as ViewFilter, label: 'Screenshots', icon: 'photos', show: app.index.screenshots.length > 0 },
			{ f: 'hdr' as ViewFilter, label: 'HDR', icon: 'photos', show: app.index.hdr.length > 0 }
		].filter((l) => l.show)
	);
	/** The sidebar's Videos subcategories: by codec (most videos first) and by size class, with counts. */
	const videoGroups = $derived.by(() => {
		const codecs = new Map<string, number>();
		const sizes = new Map<string, number>();
		for (const a of app.index.videos) {
			const c = a.vc ?? 'unknown';
			codecs.set(c, (codecs.get(c) ?? 0) + 1);
			const s = videoSizeKey(a);
			sizes.set(s, (sizes.get(s) ?? 0) + 1);
		}
		return [
			{
				key: 'videos:codec',
				label: 'By codec',
				items: [...codecs]
					.sort((x, y) => y[1] - x[1])
					.map(([c, n]) => ({ f: `vcodec:${c}` as ViewFilter, label: c === 'unknown' ? 'Unknown' : codecLabel(c), n }))
			},
			{
				key: 'videos:size',
				label: 'By size',
				items: VIDEO_SIZES.filter((s) => sizes.has(s.key)).map((s) => ({ f: `vsize:${s.key}` as ViewFilter, label: s.label, n: sizes.get(s.key)! }))
			}
		];
	});
	/** The sidebar's Live Photos categories (Live Photo analysis), with counts; Not sorted yet only while some are. */
	const liveGroups = $derived.by(() => {
		const n = new Map<string, number>();
		for (const a of app.index.live) for (const g of LIVE_GROUPS) if (inLiveGroup(a, g.key)) n.set(g.key, (n.get(g.key) ?? 0) + 1);
		return LIVE_GROUPS.filter((g) => g.key !== 'new' || n.has('new')).map((g) => ({ f: `live:${g.key}` as ViewFilter, label: g.label, n: n.get(g.key) ?? 0 }));
	});
	const onLibrary = $derived(page.url.pathname === '/');
	const libraryFilter = $derived(onLibrary && gridView.enabled ? gridView.filter : 'all');

	/** Shows the Library with this filter (keeping its sort). */
	function showLibrary(f: ViewFilter, e: MouseEvent) {
		if (e.metaKey || e.ctrlKey || e.shiftKey) return; // new tab/window: plain link
		e.preventDefault();
		if (onLibrary && gridView.enabled) return gridView.set(f, gridView.sort);
		let sort = null;
		try {
			sort = JSON.parse(sessionStorage.getItem('view:/') ?? 'null')?.sort ?? null;
			sessionStorage.setItem('view:/', JSON.stringify({ filter: f, sort }));
		} catch {
			/* private mode */
		}
		goto('/');
	}
	const sidebarAlbums = $derived(app.albums.slice().sort((a, b) => a.title.localeCompare(b.title)));

	let updating = $state(false);
	/** "Later" on an update that can wait: not asked again for an hour. */
	let updateLater = $state(false);
	let laterTimer: ReturnType<typeof setTimeout> | undefined;
	function later() {
		updateLater = true;
		clearTimeout(laterTimer);
		laterTimer = setTimeout(() => (updateLater = false), 60 * 60_000);
	}
	/** The keyboard shortcuts list is open (sidebar info button, or ?). */
	let shortcuts = $state(false);
	function onShortcutKey(e: KeyboardEvent) {
		if (e.key !== '?' || e.metaKey || e.ctrlKey || e.altKey) return;
		if ((e.target as HTMLElement).closest?.('input, select, textarea, [contenteditable]')) return;
		shortcuts = !shortcuts;
	}

	onMount(async () => {
		registerServiceWorker();
		// (what follows works from the device copy; only the last step needs the server's answer)
		const { synced } = await app.init();
		pins.start();
		photoTexts.start();
		uploads.resume();
		await synced;
		if (!app.libraryConfigured && !page.url.pathname.startsWith('/settings')) goto('/settings');
	});

	/** Sources shown under Folders: more folders on the Mac, Photos libraries, rclone folders. */
	/** Sources (the library folder, more folders on the Mac, Photos libraries, rclone folders) and the folder tree. */
	const sidebarSources = $derived(sources(app.folders));
	const childrenOf = $derived.by(() => {
		const m = new Map<number, FolderNode[]>();
		for (const f of app.folders) if (f.parentId != null) m.set(f.parentId, [...(m.get(f.parentId) ?? []), f]);
		for (const l of m.values()) l.sort((a, b) => a.name.localeCompare(b.name));
		return m;
	});

	// ---- resizable sidebar (desktop): dragged by its edge, remembered on this device
	const SIDEBAR_KEY = 'sidebarWidth';
	const SIDEBAR_MIN = 180;
	const SIDEBAR_MAX = 480;
	function setSidebarWidth(w: number | null) {
		if (w == null) document.documentElement.style.removeProperty('--sidebar-w');
		else document.documentElement.style.setProperty('--sidebar-w', `${Math.round(Math.min(SIDEBAR_MAX, Math.max(SIDEBAR_MIN, w)))}px`);
	}
	onMount(() => {
		const saved = Number(localStorage.getItem(SIDEBAR_KEY));
		if (saved) setSidebarWidth(saved);
	});
	let resizing = $state(false);
	function startResize(e: PointerEvent) {
		e.preventDefault();
		resizing = true;
		const handle = e.currentTarget as HTMLElement;
		handle.setPointerCapture(e.pointerId);
		const move = (ev: PointerEvent) => setSidebarWidth(ev.clientX);
		const up = (ev: PointerEvent) => {
			resizing = false;
			handle.removeEventListener('pointermove', move);
			handle.removeEventListener('pointerup', up);
			handle.removeEventListener('pointercancel', up);
			const w = Math.min(SIDEBAR_MAX, Math.max(SIDEBAR_MIN, ev.clientX));
			localStorage.setItem(SIDEBAR_KEY, String(Math.round(w)));
		};
		handle.addEventListener('pointermove', move);
		handle.addEventListener('pointerup', up);
		handle.addEventListener('pointercancel', up);
	}
	function resetSidebar() {
		localStorage.removeItem(SIDEBAR_KEY);
		setSidebarWidth(null);
	}
</script>


{#if app.updateRequired || ((updated.current || app.newWebVersion) && !updateLater)}
	<!-- A server that changed its API can't serve this app any more: then updating is the only way on.
	     A new build of the app alone can wait (an edit in progress, say): Later asks again in an hour. -->
	<div class="update" role="alertdialog" aria-modal="true" aria-labelledby="update-title" {@attach focusTrap}>
		<div class="update-card">
			<h2 id="update-title">{app.updateRequired ? 'Update required' : 'Update available'}</h2>
			<p class="muted">
				A new version of Photos is installed on the server.{app.updateRequired ? ' Update to continue.' : ''}
			</p>
			<div class="update-actions">
				{#if !app.updateRequired}
					<button class="btn" disabled={updating} onclick={later}>Later</button>
				{/if}
				<button class="btn primary" disabled={updating} onclick={() => { updating = true; applyUpdate(); }}
					>{updating ? 'Updating…' : 'Update now'}</button>
			</div>
		</div>
	</div>
{/if}

<svelte:window onkeydown={onShortcutKey} />
{#if shortcuts}
	<ShortcutsSheet onClose={() => (shortcuts = false)} />
{/if}

<DropZone />
<UploadSheet />
<DeleteFlow />
<Hint />
<LibraryDownload />
<SyncStatus />

<div class="shell" class:with-subtabs={collectionTab != null}>
	<nav class="sidebar" aria-label="Sections">
		<div class="brand">
			<span class="name"><img class="logo" src="/icons/icon-192.png" alt="" width="28" height="28" />Photos</span>
			<span class="brand-actions">
				<button class="cog" onclick={() => (shortcuts = true)} aria-label="Keyboard shortcuts" title="Keyboard shortcuts (?)"
					><Icon name="info" size={20} /></button
				>
				<a class="cog" href="/settings" class:active={exact('/settings')} aria-label="Settings" title="Settings"
					><Icon name="settings" size={20} /></a
				>
			</span>
		</div>
		<a href="/" class:active={onLibrary && libraryFilter === 'all'} onclick={(e) => showLibrary('all', e)}
			><Icon name="photos" size={20} /> Library</a
		>
		<a href="/people" class:active={exact('/people')}><Icon name="people" size={20} /> People</a>
		<a href="/places" class:active={exact('/places')}><Icon name="map" size={20} /> Places</a>
		<a href="/duplicates" class:active={exact('/duplicates')}><Icon name="duplicate" size={20} /> Duplicates</a>
		<a href="/search" class:active={exact('/search')}><Icon name="search" size={20} /> Search</a>
		{#if app.index.archived.length}
			<a href="/archive" class:active={exact('/archive')}><Icon name="archive" size={20} /> Archive</a>
		{/if}
		<a href="/trash" class:active={exact('/trash')}
			><Icon name="trash" size={20} /> Trash{#if app.trash.length}<span class="badge">{app.trash.length}</span>{/if}</a
		>
		{#snippet groupHead(group: 'filters' | 'albums' | 'folders', href: string | null, label: string)}
			<div class="group">
				<button
					class="twisty"
					class:open={sidebarTree[group]}
					aria-label={sidebarTree[group] ? `Collapse ${label}` : `Expand ${label}`}
					aria-expanded={sidebarTree[group]}
					onclick={() => sidebarTree.toggleGroup(group)}><Icon name="chevron" size={11} /></button
				>
				{#if href}
					<a class="grouplink" {href} class:active={exact(href)}>{label}</a>
				{:else}
					<button class="grouplink" aria-expanded={sidebarTree[group]} onclick={() => sidebarTree.toggleGroup(group)}>{label}</button>
				{/if}
			</div>
		{/snippet}
		{@render groupHead('filters', null, 'Filters')}
		{#if sidebarTree.filters}
			{#each filterLinks as l (l.f)}
				{#if l.f === 'videos' && app.index.videos.length}
					{@const vOpen = sidebarTree.isSubOpen('videos')}
					<div class="subrow">
						<a href="/" class:active={libraryFilter === l.f} onclick={(e) => showLibrary(l.f, e)}
							><Icon name={l.icon} size={20} /> {l.label}</a
						>
						<button class="twisty" class:open={vOpen} aria-expanded={vOpen} aria-label={vOpen ? 'Collapse Videos' : 'Expand Videos'}
							onclick={() => sidebarTree.toggleSub('videos')}><Icon name="chevron" size={11} /></button
						>
					</div>
					{#if vOpen}
						{#each videoGroups as g (g.key)}
							{@const gOpen = sidebarTree.isSubOpen(g.key)}
							<button class="subhead" aria-expanded={gOpen} onclick={() => sidebarTree.toggleSub(g.key)}
								><span class="twisty" class:open={gOpen}><Icon name="chevron" size={10} /></span>{g.label}</button
							>
							{#if gOpen}
								{#each g.items as it (it.f)}
									<a class="leaf" href="/" class:active={libraryFilter === it.f} onclick={(e) => showLibrary(it.f, e)}
										><span>{it.label}</span><span class="badge">{it.n.toLocaleString()}</span></a
									>
								{/each}
							{/if}
						{/each}
					{/if}
				{:else if l.f === 'live' && app.index.live.length}
					{@const lOpen = sidebarTree.isSubOpen('live')}
					<div class="subrow">
						<a href="/" class:active={libraryFilter === l.f} onclick={(e) => showLibrary(l.f, e)}
							><Icon name={l.icon} size={20} /> {l.label}</a
						>
						<button class="twisty" class:open={lOpen} aria-expanded={lOpen} aria-label={lOpen ? 'Collapse Live Photos' : 'Expand Live Photos'}
							onclick={() => sidebarTree.toggleSub('live')}><Icon name="chevron" size={11} /></button
						>
					</div>
					{#if lOpen}
						{#each liveGroups as it (it.f)}
							<a class="leaf live" href="/" class:active={libraryFilter === it.f} onclick={(e) => showLibrary(it.f, e)}
								><span>{it.label}</span><span class="badge">{it.n.toLocaleString()}</span></a
							>
						{/each}
					{/if}
				{:else}
					<a href="/" class:active={libraryFilter === l.f} onclick={(e) => showLibrary(l.f, e)}
						><Icon name={l.icon} size={20} /> {l.label}</a
					>
				{/if}
			{/each}
		{/if}
		{@render groupHead('albums', '/albums', 'Albums')}
		{#if sidebarTree.albums}
			<div class="albumlist">
				{#each sidebarAlbums as al (al.id)}
					<a href="/albums/{al.id}" class:active={page.url.pathname === `/albums/${al.id}`}><Icon name="albums" size={18} /> <span>{al.title}</span></a>
				{/each}
			</div>
		{/if}
		{@render groupHead('folders', '/folders', 'Folders')}
		{#if sidebarTree.folders}
			<div class="tree">
				{#each sidebarSources as src (src.root)}
					<SidebarFolder folder={src.folder} title={src.title} icon={kindIcon[src.kind]} {childrenOf} flat={isFlat(src)} />
				{/each}
			</div>
		{/if}
		<!-- svelte-ignore a11y_no_static_element_interactions -->
		<div
			class="resizer"
			class:resizing
			title="Drag to resize (double-click to reset)"
			onpointerdown={startResize}
			ondblclick={resetSidebar}
		></div>
	</nav>
	<main>
		{#if !net.online}
			<div class="banner offline" role="status">
				Offline — showing what's saved on this device.
				{#if outbox.count}
					<strong>{changes(outbox.count)} waiting to be uploaded</strong>: sent when the server is back.
				{:else}
					Favourites, archiving, rotating, deleting and album changes are kept and uploaded when the server is back; editing
					needs it.
				{/if}
			</div>
		{:else if outbox.count}
			<div class="banner offline" role="status">Uploading {changes(outbox.count)} kept on this device…</div>
		{:else if app.error}
			<div class="banner">Can't reach the server: {app.error}</div>
		{/if}
		{@render children()}
	</main>
	{#if collectionTab}
		<nav class="subtabs" aria-label="Collections">
			{#snippet subtab(t: SubTab)}
				<a href={t.href} class:active={collectionTab === t} aria-current={collectionTab === t ? 'page' : undefined}
					><Icon name={t.icon} size={20} /><span>{t.label}</span></a
				>
			{/snippet}
			{#each collectionTabs as t (t.href)}{@render subtab(t)}{/each}
			<button class="more" class:active={moreTab != null} aria-haspopup="menu" aria-expanded={moreOpen}
				onclick={() => (moreOpen = !moreOpen)}><Icon name={moreTab?.icon ?? 'more'} size={20} /><span
					>{moreTab?.label ?? 'More'}{#if moreTab}<span class="switch" class:open={moreOpen}><Icon name="chevron" size={10} /></span>{/if}</span
				></button
			>
			{@render subtab(trashTab)}
		</nav>
		{#if moreOpen}
			<button class="more-backdrop" aria-label="Close" onclick={() => (moreOpen = false)}></button>
			<div class="more-menu" role="menu">
				{#each moreTabs as t (t.href)}
					<a role="menuitem" href={t.href} class:active={collectionTab === t} aria-current={collectionTab === t ? 'page' : undefined}
						onclick={() => (moreOpen = false)}><Icon name={t.icon} size={20} /><span>{t.label}</span></a
					>
				{/each}
			</div>
		{/if}
	{/if}
	<nav class="tabbar" aria-label="Sections">
		{#each tabs as t (t.href)}
			<a href={t.href} class:active={active(t.href)}><Icon name={t.icon} size={24} /><span>{t.label}</span></a>
		{/each}
	</nav>
</div>

<style>
	.shell {
		min-height: 100dvh;
	}
	/* Everything that keeps clear of the bottom bars (selection bar, scrubber, Places map…) uses
	   --tabbar-h, so on the phone it grows by the Collections tabs while they show. */
	.shell.with-subtabs {
		--tabbar-h: calc(var(--tabbar-base) + var(--subtabs-h));
	}
	.subtabs {
		position: fixed;
		z-index: 20;
		left: 0;
		right: 0;
		bottom: calc(var(--tabbar-base) + env(safe-area-inset-bottom));
		height: var(--subtabs-h);
		display: flex;
		background: var(--bg-bar);
		backdrop-filter: saturate(180%) blur(20px);
		-webkit-backdrop-filter: saturate(180%) blur(20px);
		border-top: 0.5px solid var(--separator);
	}
	.subtabs a,
	.subtabs .more {
		flex: 1;
		min-width: 0;
		display: flex;
		flex-direction: column;
		align-items: center;
		justify-content: center;
		gap: 1px;
		font-size: 10px;
		color: var(--fg-secondary);
	}
	.subtabs a.active,
	.subtabs .more.active {
		color: var(--accent);
	}
	.subtabs .more {
		border: 0;
		padding: 0;
		background: none;
		font: inherit;
		font-size: 10px;
	}
	/* one of More's pages is open: the arrow says the tab opens the menu to switch */
	.subtabs .more .switch {
		display: inline-flex;
		margin-left: 2px;
		vertical-align: -1px;
		transform: rotate(-90deg);
		transition: transform 0.15s;
	}
	.subtabs .more .switch.open {
		transform: rotate(90deg);
	}
	.more-backdrop {
		position: fixed;
		inset: 0;
		z-index: 29;
		border: 0;
		padding: 0;
		background: transparent;
	}
	.more-menu {
		position: fixed;
		z-index: 30;
		right: 8px;
		bottom: calc(var(--tabbar-h) + env(safe-area-inset-bottom) + 6px);
		min-width: 190px;
		padding: 6px 0;
		display: flex;
		flex-direction: column;
		background: var(--bg-elevated);
		border-radius: 14px;
		box-shadow: 0 10px 40px rgba(0, 0, 0, 0.3);
		border: 0.5px solid var(--separator);
	}
	.more-menu a {
		display: flex;
		align-items: center;
		gap: 12px;
		padding: 11px 16px;
		font-size: 16px;
		color: var(--fg);
	}
	.more-menu a + a {
		border-top: 0.5px solid var(--separator);
	}
	.more-menu a.active {
		color: var(--accent);
	}
	main {
		min-height: 100dvh;
		padding-bottom: calc(var(--tabbar-h) + env(safe-area-inset-bottom));
	}
	.sidebar {
		display: none;
	}
	.tabbar {
		position: fixed;
		z-index: 20;
		left: 0;
		right: 0;
		bottom: 0;
		height: calc(var(--tabbar-base) + env(safe-area-inset-bottom));
		padding-bottom: env(safe-area-inset-bottom);
		display: flex;
		background: var(--bg-bar);
		backdrop-filter: saturate(180%) blur(20px);
		-webkit-backdrop-filter: saturate(180%) blur(20px);
		border-top: 0.5px solid var(--separator);
	}
	.tabbar a {
		flex: 1;
		display: flex;
		flex-direction: column;
		align-items: center;
		justify-content: center;
		gap: 2px;
		font-size: 10px;
		color: var(--fg-secondary);
	}
	.tabbar a.active {
		color: var(--accent);
	}
	.update {
		position: fixed;
		inset: 0;
		z-index: 1000;
		display: flex;
		align-items: center;
		justify-content: center;
		padding: 24px;
		background: rgba(0, 0, 0, 0.45);
		backdrop-filter: blur(8px);
		-webkit-backdrop-filter: blur(8px);
	}
	.update-card {
		background: var(--bg);
		border-radius: 14px;
		padding: 22px;
		max-width: 340px;
		text-align: center;
		box-shadow: 0 20px 60px rgba(0, 0, 0, 0.35);
	}
	.update-card h2 {
		margin: 0 0 8px;
		font-size: 18px;
	}
	.update-actions {
		display: flex;
		gap: 8px;
		justify-content: center;
	}
	.banner {
		background: #ff9f0a;
		color: black;
		padding: 8px 16px;
		font-size: 13px;
	}
	.banner.offline {
		position: sticky;
		top: 0;
		z-index: 25;
		background: var(--bg-elevated);
		color: var(--fg-secondary);
		border-bottom: 0.5px solid var(--separator);
		padding-top: calc(8px + env(safe-area-inset-top));
	}
	@media (min-width: 768px) {
		.tabbar,
		.subtabs {
			display: none;
		}
		.shell.with-subtabs {
			--tabbar-h: var(--tabbar-base);
		}
		main {
			margin-left: var(--sidebar-w);
			padding-bottom: 0;
		}
		.sidebar {
			display: flex;
			flex-direction: column;
			gap: 2px;
			position: fixed;
			top: 0;
			bottom: 0;
			left: 0;
			width: var(--sidebar-w);
			padding: 16px 10px;
			background: var(--bg-elevated);
			border-right: 0.5px solid var(--separator);
			/* the whole sidebar scrolls when it's taller than the window */
			overflow-y: auto;
			overscroll-behavior: contain;
		}
		.resizer {
			position: fixed;
			top: 0;
			bottom: 0;
			left: calc(var(--sidebar-w) - 3px);
			width: 6px;
			cursor: col-resize;
			z-index: 30;
		}
		.resizer:hover,
		.resizer.resizing {
			background: color-mix(in srgb, var(--accent) 35%, transparent);
		}
		.brand {
			display: flex;
			align-items: center;
			justify-content: space-between;
			font-weight: 700;
			font-size: 20px;
			padding: 6px 4px 14px 10px;
			/* stays at the top while the sidebar scrolls; the negative margin covers the sidebar's top padding */
			position: sticky;
			top: -16px;
			z-index: 2;
			margin: -16px -10px 0;
			padding: 22px 14px 14px 20px;
			background: var(--bg-elevated);
		}
		.brand .name {
			display: flex;
			align-items: center;
			gap: 10px;
		}
		.brand .logo {
			width: 28px;
			height: 28px;
			border-radius: 7px;
		}
		.sidebar .brand .cog {
			padding: 5px;
			border-radius: 8px;
		}
		.brand-actions {
			display: flex;
			align-items: center;
			gap: 2px;
		}
		.sidebar .brand button.cog {
			display: flex;
			border: none;
			background: none;
			color: var(--accent);
			cursor: pointer;
		}
		.sidebar a {
			display: flex;
			align-items: center;
			gap: 10px;
			padding: 7px 10px;
			border-radius: 8px;
			color: var(--fg);
		}
		.sidebar a :global(svg) {
			color: var(--accent);
		}
		.sidebar a.active {
			background: rgba(127, 127, 127, 0.18);
		}
		.sidebar a .badge {
			margin-left: auto;
			font-size: 12px;
			color: var(--fg-secondary);
		}
		.sidebar a span {
			white-space: nowrap;
			overflow: hidden;
			text-overflow: ellipsis;
		}
		.group {
			display: flex;
			align-items: center;
			margin: 14px 10px 2px 0;
			font-size: 12px;
			font-weight: 600;
			color: var(--fg-secondary);
		}
		.group:not(:has(.twisty)) {
			margin-left: 10px;
		}
		.sidebar .grouplink {
			padding: 0;
			color: inherit;
		}
		button.grouplink {
			border: 0;
			background: none;
			font: inherit;
			cursor: pointer;
		}
		.sidebar .grouplink.active {
			background: none;
			color: var(--fg);
		}
		/* Videos and its subcategories (By codec / By size, then the codecs and size classes) */
		.subrow {
			display: flex;
			align-items: center;
		}
		.subrow a {
			flex: 1;
			min-width: 0;
		}
		.subrow .twisty {
			margin-right: 6px;
		}
		.subhead {
			display: flex;
			align-items: center;
			gap: 2px;
			width: 100%;
			padding: 4px 10px 4px 26px;
			border: none;
			background: none;
			font: inherit;
			font-size: 13px;
			color: var(--fg-secondary);
			text-align: left;
			cursor: pointer;
		}
		.subhead .twisty {
			width: 16px;
			height: 16px;
		}
		.sidebar a.leaf {
			padding: 5px 10px 5px 50px;
			font-size: 13px;
		}
		.sidebar a.leaf.live {
			padding-left: 40px;
		}
		.twisty {
			width: 20px;
			height: 20px;
			display: flex;
			align-items: center;
			justify-content: center;
			border: none;
			background: none;
			padding: 0;
			color: var(--fg-secondary);
			cursor: pointer;
		}
		.twisty :global(svg) {
			transition: transform 0.15s;
		}
		.twisty.open :global(svg) {
			transform: rotate(90deg);
		}
		.tree {
			display: flex;
			flex-direction: column;
			gap: 1px;
			padding-bottom: 12px;
		}
		.albumlist {
			display: flex;
			flex-direction: column;
			gap: 2px;
		}

	}
</style>

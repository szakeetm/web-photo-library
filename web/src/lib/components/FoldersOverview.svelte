<script lang="ts">
	// The Folders page: a section per source (the library folder, more folders on the Mac, Apple Photos
	// libraries, rclone folders), each with its top-level folders.
	import type { FolderNode } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { folderHref, isFlat, kindIcon, kindLabel, sources } from '#lib/sources.ts';
	import TitleBar from './TitleBar.svelte';
	import Icon from './Icon.svelte';
	import FolderCard from './FolderCard.svelte';
	import { FolderTree } from '#lib/folderTree.ts';

	const list = $derived(sources(app.folders));
	const tree = $derived(new FolderTree(app.folders));
	const total = (f: FolderNode) => tree.total(f);
	const all = $derived(list.reduce((n, s) => n + total(s.folder), 0));
</script>

<TitleBar title="Folders" subtitle={`${all.toLocaleString()} photos · ${list.length} ${list.length === 1 ? 'source' : 'sources'}`} />

{#if app.loaded && !list.length}
	<p class="empty muted">{app.libraryConfigured ? 'No folders yet.' : 'No folders yet: add one, or choose an uploads folder, in Settings.'}</p>
{/if}

{#each list as s (s.root)}
	{@const kids = isFlat(s) ? [] : (tree.childrenOf.get(s.folder.id) ?? [])}
	<section>
		<h2>
			<a href={folderHref(s.root, '')}><Icon name={kindIcon[s.kind]} size={20} /> {s.title}</a>
			<span class="muted">{total(s.folder).toLocaleString()} · {kindLabel[s.kind]}</span>
		</h2>
		<div class="folders">
			{#each kids as c (c.id)}<FolderCard coverId={tree.cover(c)} name={c.name} href={folderHref(c.root, c.relPath)} count={total(c)} />{/each}
			<!-- photos not in a subfolder (or all of a Photos library) -->
			{#if !kids.length || s.folder.count > 0}
				<FolderCard
					coverId={s.folder.coverId ?? (kids.length ? null : tree.cover(s.folder))}
					name={kids.length ? `Photos in ${s.title}` : s.title}
					href={folderHref(s.root, '')}
					count={kids.length ? s.folder.count : total(s.folder)}
				/>
			{/if}
		</div>
	</section>
{/each}

<style>
	section {
		margin-bottom: 8px;
	}
	h2 {
		display: flex;
		align-items: baseline;
		gap: 10px;
		flex-wrap: wrap;
		font-size: 19px;
		margin: 14px 16px 0;
	}
	h2 a {
		display: inline-flex;
		align-items: center;
		gap: 8px;
		color: var(--fg);
	}
	h2 a :global(svg) {
		color: var(--accent);
		align-self: center;
	}
	h2 .muted {
		font-size: 13px;
		font-weight: 400;
	}
	.empty {
		padding: 40px 16px;
		text-align: center;
	}
	.folders {
		display: grid;
		grid-template-columns: repeat(auto-fill, minmax(150px, 1fr));
		gap: 18px 14px;
		padding: 12px 14px 14px;
	}
	@media (max-width: 500px) {
		.folders {
			grid-template-columns: repeat(2, 1fr);
		}
	}
</style>

<script lang="ts">
	// A folder in a grid of folders: its cover (or a folder icon), name and count.
	import type { Snippet } from 'svelte';
	import { thumbUrl } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import Icon from './Icon.svelte';

	let {
		coverId,
		name,
		href,
		count,
		picked = false,
		dimmed = false,
		onclick,
		children
	}: {
		coverId: string | null;
		name: string;
		href: string;
		count: number;
		picked?: boolean;
		dimmed?: boolean;
		onclick?: (e: MouseEvent) => void;
		/** after the count (a download's progress) */
		children?: Snippet;
	} = $props();
	const ca = $derived(coverId ? app.byId.get(coverId) : undefined);
</script>

<a class="card" class:picked class:dimmed {href} aria-current={picked ? 'true' : undefined} {onclick}>
	<div class="cover">
		{#if ca}<img src={thumbUrl(ca.id, ca.ev, app.fmt)} alt="" loading="lazy" />{:else}<Icon name="folder" size={40} />{/if}
	</div>
	<div class="name">{name}</div>
	<div class="count muted">{count.toLocaleString()} {@render children?.()}</div>
</a>

<style>
	.card {
		color: var(--fg);
		min-width: 0;
	}
	.card.picked .cover {
		outline: 3px solid var(--accent);
		outline-offset: 2px;
	}
	.card.dimmed {
		opacity: 0.35;
		pointer-events: none;
	}
	.cover {
		aspect-ratio: 1;
		border-radius: 10px;
		overflow: hidden;
		background: var(--bg-elevated);
		display: flex;
		align-items: center;
		justify-content: center;
		color: var(--fg-secondary);
	}
	.cover img {
		width: 100%;
		height: 100%;
		object-fit: cover;
	}
	.name {
		margin-top: 6px;
		font-weight: 500;
		font-size: 14px;
		white-space: nowrap;
		overflow: hidden;
		text-overflow: ellipsis;
	}
	.count {
		font-size: 13px;
	}
</style>

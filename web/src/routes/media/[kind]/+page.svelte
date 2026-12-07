<script lang="ts">
	// Selfies, Portraits, Screenshots and HDR (recognised when the library is scanned).
	import { page } from '$app/state';
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';

	const KINDS = {
		selfies: { title: 'Selfies', empty: 'Photos taken with the front camera show up here.' },
		portraits: { title: 'Portraits', empty: 'iPhone Portrait mode photos show up here.' },
		screenshots: { title: 'Screenshots', empty: 'Screenshots show up here.' },
		hdr: { title: 'HDR', empty: 'HDR photos and videos show up here.' }
	} as const;
	type Kind = keyof typeof KINDS;

	const kind = $derived((page.params.kind ?? '') in KINDS ? (page.params.kind as Kind) : 'screenshots');
</script>

<!-- newest first, like the Library -->
<AssetListPage title={KINDS[kind].title} back="/albums" assets={app.index[kind]} newestFirst key={kind} empty={KINDS[kind].empty} />

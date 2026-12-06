<script lang="ts">
	import { app } from '#lib/state.svelte.ts';
	import { sizeLabel, summarize } from '#lib/summary.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';

	const videos = $derived(app.index.videos);
	const size = $derived(sizeLabel(summarize(videos)));
</script>

<AssetListPage
	title="Videos"
	subtitle={[videos.length.toLocaleString(), size].filter(Boolean).join(' · ')}
	assets={videos}
	empty="Videos in your library show up here."
	videos
/>

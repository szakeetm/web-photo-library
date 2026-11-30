<script lang="ts">
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';
</script>

<AssetListPage title="Live Photos" assets={app.index.live} empty="Live Photos in your library show up here." />

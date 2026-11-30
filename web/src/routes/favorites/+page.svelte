<script lang="ts">
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';
</script>

<AssetListPage title="Favourites" assets={app.index.favorites} empty="Tap ♥ in a photo to add it to your favourites." />

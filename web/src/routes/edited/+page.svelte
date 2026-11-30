<script lang="ts">
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';
</script>

<AssetListPage title="Edited" assets={app.index.edited} empty="Photos you edit show up here." />

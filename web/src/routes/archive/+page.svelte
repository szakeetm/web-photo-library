<script lang="ts">
	// Archived photos: not in the Library, still in albums, folders, search and the other collections.
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';
</script>

<AssetListPage
	title="Archive"
	assets={app.index.archived}
	newestFirst
	empty="Archive photos to keep them out of the Library. They stay in their albums and folders, and search still finds them."
/>

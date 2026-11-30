<script lang="ts">
	import { page } from '$app/state';
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';

	const id = $derived(Number(page.params.id));
	const place = $derived(app.placeById.get(id));
	const photos = $derived(app.index.byPlace.get(id) ?? []);
</script>

<AssetListPage
	title={place?.name ?? 'Place'}
	subtitle={place ? `${[place.region, place.country].filter(Boolean).join(', ')} · ${photos.length}` : ''}
	back="/places"
	assets={photos}
	key={id}
	order={{ initial: 'newest' }}
	empty="No photos here any more."
/>

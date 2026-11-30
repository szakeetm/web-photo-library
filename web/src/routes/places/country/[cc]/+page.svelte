<script lang="ts">
	import { page } from '$app/state';
	import { app } from '#lib/state.svelte.ts';
	import AssetListPage from '#lib/components/AssetListPage.svelte';

	const cc = $derived(page.params.cc ?? '');
	const ids = $derived(new Set(app.places.filter((p) => p.cc === cc).map((p) => p.id)));
	const country = $derived(app.places.find((p) => p.cc === cc)?.country ?? cc);
	const photos = $derived([...ids].flatMap((p) => app.index.byPlace.get(p) ?? []).sort((x, y) => app.index.pos.get(x.id)! - app.index.pos.get(y.id)!));
</script>

<AssetListPage title={country} back="/places" assets={photos} key={cc} order={{ initial: 'newest' }} empty="No photos here any more." />

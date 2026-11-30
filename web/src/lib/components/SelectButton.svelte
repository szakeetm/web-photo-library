<script lang="ts">
	// The title bar's Select / Cancel button for a page of photos.
	import type { Selection } from '#lib/selection.svelte.ts';

	let { selection }: { selection: Selection } = $props();
</script>

<button class="btn" onclick={() => (selection.active ? selection.clear() : selection.start())}>
	{selection.active ? 'Cancel' : 'Select'}
</button>

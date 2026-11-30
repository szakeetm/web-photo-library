<script lang="ts">
	// The Live Photo mark (rings round a dot), struck through when the photo is kept as a still.
	let { size = 16, off = false, stroke = 1.6 }: { size?: number; off?: boolean; stroke?: number } = $props();
</script>

<svg viewBox="0 0 24 24" width={size} height={size} aria-hidden="true" fill="none" stroke="currentColor" stroke-width={stroke}>
	<circle cx="12" cy="12" r="3" fill="currentColor" stroke="none" />
	<circle cx="12" cy="12" r="6" />
	<circle cx="12" cy="12" r="9.5" stroke-dasharray="1.4 2" />
	{#if off}<path d="M4 20L20 4" stroke-width={stroke + 0.2} stroke-linecap="round" />{/if}
</svg>

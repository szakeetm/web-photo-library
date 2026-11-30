<script lang="ts">
	// Settings → Map: the map style (any MapLibre style URL).
	import { api } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);

	/** Map styles offered (free, no key); "custom" is any other style URL. */
	const MAP_STYLES = [
		{ url: 'https://tiles.openfreemap.org/styles/liberty', label: 'OpenFreeMap Liberty (default)' },
		{ url: 'https://tiles.openfreemap.org/styles/bright', label: 'OpenFreeMap Bright' },
		{ url: 'https://tiles.openfreemap.org/styles/positron', label: 'OpenFreeMap Positron (light)' },
		{ url: 'https://tiles.openfreemap.org/styles/dark', label: 'OpenFreeMap Dark' },
		{ url: 'https://tiles.openfreemap.org/styles/fiord', label: 'OpenFreeMap Fiord (dark blue)' },
		{ url: 'https://tiles.versatiles.org/assets/styles/colorful/style.json', label: 'VersaTiles Colorful' },
		{ url: 'https://basemaps.cartocdn.com/gl/voyager-gl-style/style.json', label: 'CARTO Voyager' },
		{ url: 'https://basemaps.cartocdn.com/gl/positron-gl-style/style.json', label: 'CARTO Positron (light)' },
		{ url: 'https://basemaps.cartocdn.com/gl/dark-matter-gl-style/style.json', label: 'CARTO Dark Matter' }
	];
	let mapStyle = $state('');
	// copied when the server's value changes, not on every reload of the settings (that would wipe what is typed)
	const savedStyle = $derived(settings ? (settings.mapStyleURL ?? '') : null);
	$effect(() => {
		if (savedStyle !== null) mapStyle = savedStyle;
	});
	let customMap = $state(false);
	const currentMap = $derived(settings?.mapStyleURL || settings?.defaultMapStyleURL || MAP_STYLES[0].url);
	const mapChoice = $derived(customMap || !MAP_STYLES.some((m) => m.url === currentMap) ? 'custom' : currentMap);
	async function pickMapStyle(v: string) {
		if (v === 'custom') {
			customMap = true;
			return;
		}
		customMap = false;
		mapStyle = v === settings?.defaultMapStyleURL ? '' : v;
		await saveMapStyle();
	}
	async function saveMapStyle() {
		await page.attempt(async () => {
			page.settings = await api.saveSettings({ mapStyleURL: mapStyle.trim() });
			await app.reload();
			page.message = { text: 'Map style saved.' };
		});
	}
</script>

<section>
	<h3>Map</h3>
	<div class="row">
		<div class="label">
			<div>Map style</div>
			<div class="muted small">
				Photo locations are turned into place names on the server. The map itself loads its tiles from the style's
				provider; tiles you have seen keep working offline. Custom: any MapLibre style URL.
			</div>
		</div>
		<select value={mapChoice} onchange={(e) => pickMapStyle((e.target as HTMLSelectElement).value)}>
			{#each MAP_STYLES as m (m.url)}<option value={m.url}>{m.label}</option>{/each}
			<option value="custom">Custom…</option>
		</select>
	</div>
	{#if mapChoice === 'custom'}
		<form
			class="row"
			onsubmit={(e) => {
				e.preventDefault();
				saveMapStyle();
			}}
		>
			<input class="text" placeholder="https://…/style.json" bind:value={mapStyle} autocapitalize="off" spellcheck="false" />
			<button class="btn">Save</button>
		</form>
	{/if}
</section>

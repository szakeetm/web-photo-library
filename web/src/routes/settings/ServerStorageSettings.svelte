<script lang="ts">
	// Settings → Storage on the server: the data location (and moving it), caches, originals kept from rclone folders.
	import { api } from '#lib/api.ts';
	import { formatBytes } from '#lib/format.ts';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);
	const current = $derived(page.current);
	const moving = $derived(page.moving);
	let trimming = $state(false);
	async function trimOriginals() {
		trimming = true;
		try {
			await page.attempt(async () => {
				page.settings = await api.trimOriginals();
			});
		} finally {
			trimming = false;
		}
	}
	async function setCacheGB(gb: number) {
		await page.attempt(async () => {
			page.settings = await api.saveSettings({ originalsCacheGB: gb });
		});
	}
	/** Names of the cache's folders on the server. */
	const cacheLabels: Record<string, string> = {
		thumb: 'Thumbnails',
		preview: 'Previews',
		video: 'Videos',
		frames: 'Video frames',
		gainmap: 'HDR gain maps',
		faces: 'Faces',
		exports: 'Exports'
	};
	const cacheLabel = (name: string) => cacheLabels[name] ?? (name === 'other' ? 'Other' : name);
</script>

<section>
	<h3>Storage on the server</h3>
	<div class="row">
		<div class="label">
			<div>Data location <span class="muted">(database, caches and face model)</span></div>
			<div class="muted path">{settings?.dataDir ?? ''}</div>
			{#if settings}
				<div class="muted small">
					Database {formatBytes(settings.databaseBytes)} · Caches {formatBytes(settings.cacheBytes)}
				</div>
				{#if settings.cacheParts?.length}
					<div class="muted small">
						{settings.cacheParts.map((c) => `${cacheLabel(c.name)} ${formatBytes(c.bytes)}`).join(' · ')}
					</div>
				{/if}
			{/if}
		</div>
		<button class="btn" disabled={moving || !!current} onclick={() => (page.picker = 'data')}
			>{moving ? 'Moving…' : 'Move…'}</button
		>
	</div>
	{#if settings?.remoteSources.length}
		<div class="row">
			<div class="label">
				<div>Originals kept on the server</div>
				<div class="muted small">
					The most recently used originals from rclone folders stay on the server, up to this size: {formatBytes(settings.originalsCacheBytes)} now.
				</div>
				{#if settings.originalsCacheBytes > settings.originalsCacheGB * 1e9}
					<div class="small warn over">
						Over the limit: the least recently used originals are removed at the next download from a cloud folder, or now with
						Trim Now. Only copies go; they are fetched again when needed.
						<button class="btn small" disabled={trimming} onclick={trimOriginals}>{trimming ? 'Trimming…' : 'Trim Now'}</button>
					</div>
				{/if}
			</div>
			<label class="gb"
				><input type="number" min="1" max="10000" step="1" value={settings.originalsCacheGB}
					onchange={(e) => {
						const v = Math.round(Number((e.target as HTMLInputElement).value));
						if (v >= 1 && v <= 10000) setCacheGB(v);
						else (e.target as HTMLInputElement).value = String(settings?.originalsCacheGB ?? '');
					}} /> GB</label
			>
		</div>
	{/if}
</section>

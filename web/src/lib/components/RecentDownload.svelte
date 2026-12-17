<script lang="ts">
	// Settings → This device → Offline: keep the photos of the last 1, 3, 6 or 12 months downloaded,
	// optionally with their videos. Photos that get older than that are let go, unless a downloaded
	// album or folder also has them.
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { confirmDownload, pins, pinStatus, recentAssets, RECENT_MONTHS } from '#lib/pins.svelte.ts';

	const rec = $derived(pins.recent);
	const months = $derived(rec?.recent?.months ?? 0);
	const videos = $derived(rec?.recent?.videos ?? false);
	// what the current (or, when off, the smallest) window holds, for the description
	const inWindow = $derived(months ? recentAssets(app.index.library, months) : []);
	const videoCount = $derived(inWindow.filter((a) => a.dur != null).length);
	const label = (m: number) => (m === 1 ? 'Last month' : m === 12 ? 'Last year' : `Last ${m} months`);

	async function choose(e: Event) {
		const m = Number((e.currentTarget as HTMLSelectElement).value);
		if (m && m > months) {
			const n = recentAssets(app.index.library, m).length;
			if (!confirmDownload(label(m), n)) {
				(e.currentTarget as HTMLSelectElement).value = String(months);
				return;
			}
		}
		await pins.setRecent(m || null, videos);
	}

	async function toggleVideos(e: Event) {
		await pins.setRecent(months, (e.currentTarget as HTMLInputElement).checked);
	}
</script>

<div class="row">
	<div class="label">
		<div>Keep recent photos</div>
		<div class="muted small">
			Download thumbnails and previews of the photos taken in this period, so they open without a connection. As photos
			get older than that they are removed again, unless a downloaded album or folder has them.
		</div>
		{#if rec}
			<div class="muted small">
				{inWindow.length.toLocaleString()} photos{#if videos && videoCount} including {videoCount.toLocaleString()} videos{/if}
				· {pinStatus(rec, net.online)}
			</div>
		{/if}
	</div>
	<select class="select" aria-label="Keep recent photos" value={months} onchange={choose}>
		<option value={0}>Off</option>
		{#each RECENT_MONTHS as m (m)}<option value={m}>{label(m)}</option>{/each}
	</select>
</div>
<div class="row" class:unavailable={!rec}>
	<div class="label">
		<div>Include videos</div>
		<div class="muted small">
			Also keep the videos and Live Photo motion of those photos, so they play offline. Videos can take a lot of space.
		</div>
	</div>
	<label class="switch">
		<input type="checkbox" disabled={!rec} checked={videos} onchange={toggleVideos} />
		<span>On</span>
	</label>
</div>

<style>
	.select {
		font: inherit;
		padding: 5px 8px;
		border-radius: 8px;
		border: 0.5px solid var(--separator);
		background: var(--bg-elevated);
		color: var(--fg);
		align-self: center;
	}
	.unavailable {
		opacity: 0.5;
	}
</style>

<script lang="ts">
	// Settings → This device → Offline: keep the photos of the last 1, 3, 6 or 12 months downloaded,
	// optionally with their videos and with their Live Photo motion. Photos that get older than that are let go, unless a downloaded
	// album or folder also has them.
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { confirmDownload, pins, pinStatus, recentExtras, recentAssets, RECENT_MONTHS } from '#lib/pins.svelte.ts';

	const rec = $derived(pins.recent);
	const months = $derived(rec?.recent?.months ?? 0);
	const extras = $derived(rec?.recent ? recentExtras(rec.recent) : { videos: false, motion: false });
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
		await pins.setRecent(m || null, extras);
	}

	async function toggle(which: 'videos' | 'motion', e: Event) {
		await pins.setRecent(months, { ...extras, [which]: (e.currentTarget as HTMLInputElement).checked });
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
				{inWindow.length.toLocaleString()} photos{extras.videos && videoCount ? `, ${videoCount.toLocaleString()} of them videos` : ''} · {pinStatus(rec, net.online)}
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
			Also keep the videos of that period, so they play offline.
		</div>
	</div>
	<label class="switch">
		<input type="checkbox" disabled={!rec} checked={extras.videos} onchange={(e) => toggle('videos', e)} />
		<span>On</span>
	</label>
</div>
<div class="row" class:unavailable={!rec}>
	<div class="label">
		<div>Include Live Photo motion</div>
		<div class="muted small">
			Also keep the moving part of Live Photos, so they play offline. Often takes several times the space of the photos.
		</div>
	</div>
	<label class="switch">
		<input type="checkbox" disabled={!rec} checked={extras.motion} onchange={(e) => toggle('motion', e)} />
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

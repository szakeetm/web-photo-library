<script lang="ts">
	// Settings → Videos: converting the videos browsers can't play, and how long conversions are kept.
	import { onMount } from 'svelte';
	import { api, type ConvertAllState } from '#lib/api.ts';
	import { repeat } from '#lib/repeat.ts';
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { formatBytes } from '#lib/format.ts';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();

	let vid = $state<ConvertAllState | null>(null);
	const videoTotal = $derived(app.index.videos.length);
	async function loadVideos() {
		if (!net.online) return;
		try {
			vid = await api.videos();
		} catch {
			/* server restarting */
		}
	}
	async function videoAction(fn: () => Promise<ConvertAllState>) {
		await page.attempt(async () => {
			vid = await fn();
		});
	}
	onMount(loadVideos);
	const videosRunning = $derived(vid?.state === 'running');
	$effect(() => {
		if (!videosRunning) return;
		return repeat(loadVideos, 2000);
	});
</script>

<section>
	<h3>Videos</h3>
	{#if vid}
		<div class="row">
			<div class="label">
				<div>{videoTotal} videos · {vid.needed} need a preview · {vid.converted} converted ({formatBytes(vid.bytes)})</div>
				{#if !vid.ffmpeg}
					<div class="muted small">ffmpeg not found — install with brew install ffmpeg (VP9 videos can't play without it; 4K videos play full size). Restart the server after installing.</div>
				{:else if vid.state === 'running'}
					<div class="muted small">
						Converting {vid.done} of {vid.total}{#if vid.current} · {vid.current}{/if}{#if vid.progress != null} {Math.round(vid.progress * 100)}%{/if}
					</div>
				{:else if vid.state === 'paused'}
					<div class="muted small">Paused · {vid.done} of {vid.total} done</div>
				{/if}
			</div>
			{#if vid.ffmpeg}
				{#if vid.state === 'running'}
					<button class="btn" onclick={() => videoAction(api.pauseConversion)}>Pause</button>
				{:else if vid.state === 'paused'}
					<button class="btn" onclick={() => videoAction(api.convertAll)}>Resume</button>
				{:else if vid.needed > 0}
					<button class="btn" onclick={() => videoAction(api.convertAll)}>Convert all {vid.needed}</button>
				{/if}
			{/if}
		</div>
		{#if vid.ffmpeg}
			<div class="row">
				<div class="label">
					<div>Delete conversions not played for</div>
					<div class="muted small">Keeps the server's cache small; a deleted conversion is made again when the video is played. Convert all turns this off.</div>
				</div>
				<select
					value={vid.keepDays ?? 0}
					onchange={(e) => {
						const v = Number((e.target as HTMLSelectElement).value);
						videoAction(() => api.setVideoCache(v || null));
					}}
				>
					<option value={0}>Never</option>
					<option value={1}>1 day</option>
					<option value={7}>7 days</option>
					<option value={30}>30 days</option>
					<option value={90}>90 days</option>
				</select>
			</div>
		{/if}
	{/if}
</section>

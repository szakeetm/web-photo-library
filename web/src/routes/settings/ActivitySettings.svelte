<script lang="ts">
	// Settings → Server: the running job, recent jobs, and importing Takeout albums.
	import { api, type Job } from '#lib/api.ts';
	import { isoDateTime } from '#lib/dates.ts';
	import TakeoutImportSheet from '#lib/components/TakeoutImportSheet.svelte';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);
	const current = $derived(page.current);
	const recent = $derived(page.recent);
	const hasSources = $derived(page.hasSources);
	const jobName = (j: Job) => page.jobName(j);
	const phaseLabel = (p: string | null) => page.phaseLabel(p);
	const pct = (j: Job) => (j.total ? Math.round((j.progress / j.total) * 100) : 0);
	const when = (s: string | null) => (s ? isoDateTime(s) : '');
	/** The Import Takeout albums list is open. */
	let takeoutOpen = $state(false);
</script>

{#if current || recent.length}
	<section>
		<h3>Activity</h3>
		{#if current}
			<div class="job">
				<div class="jobhead">
					<strong>{jobName(current)}</strong>
					<span class="muted"
						>{current.state === 'queued' ? 'Waiting…' : phaseLabel(current.phase)}
						{#if current.total}· {current.progress} / {current.total}{/if}</span
					>
					<button class="btn" onclick={() => current && api.cancelJob(current.id)}>Cancel</button>
				</div>
				<div class="bar"><div style="width: {pct(current)}%"></div></div>
			</div>
		{/if}
		{#if recent.length}
			<details>
				<summary class="muted">Recent jobs</summary>
				<ul class="jobs">
					{#each recent as j (j.id)}
						<li>
							<span class="state {j.state}">{j.state}</span>
							<strong>{jobName(j)}</strong>
							<span class="muted">{when(j.endedAt ?? j.startedAt)}</span>
							{#if j.error}<pre class="error">{j.error}</pre>{/if}
							{#if j.message}<pre>{j.message}</pre>{/if}
						</li>
					{/each}
				</ul>
			</details>
		{/if}
	</section>
{/if}

<section>
	<h3>Albums</h3>
	<div class="row actions">
		<button class="btn" disabled={!hasSources} onclick={() => (takeoutOpen = true)}>Import Takeout albums…</button>
		<span class="muted small"
			>Lists the Google Takeout album folders (with a metadata.json) in every source, rclone ones included, to choose
			which become albums. Safe to run again.</span
		>
		{#if takeoutOpen}<TakeoutImportSheet onClose={() => (takeoutOpen = false)} />{/if}
	</div>
</section>

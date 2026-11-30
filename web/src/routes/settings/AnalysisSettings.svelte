<script lang="ts">
	// Settings → Photo analysis: faces, text and duplicates, Live Photo sorting.
	import { api, type JobKind } from '#lib/api.ts';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);
	const current = $derived(page.current);
	const recent = $derived(page.recent);
	const hasSources = $derived(page.hasSources);
	const start = (kind: JobKind) => page.start(kind);

	async function setAnalysis(change: { facesEnabled?: boolean; objectsEnabled?: boolean; liveAnalysisEnabled?: boolean }) {
		await page.attempt(async () => {
			page.settings = await api.saveSettings(change);
			page.poll();
		});
	}

	/** The Analyse photos job, when it is running or waiting its turn. */
	const analysisJob = $derived(
		current?.kind === 'objects' ? current : (recent.find((r) => r.kind === 'objects' && r.state === 'queued') ?? null)
	);
	const analysisStatus = $derived.by(() => {
		const n = (x: number) => x.toLocaleString();
		const j = analysisJob;
		if (j?.state === 'running') return j.total > 0 ? `Analysing… ${n(j.progress)} of ${n(j.total)}` : 'Analysing…';
		if (j?.state === 'queued') return 'Waiting for the current job to finish';
		if (!settings) return '';
		if (settings.analysisTotal === 0) return 'No photos yet';
		if (settings.analysisPending === 0) return `All ${n(settings.analysisTotal)} analysed`;
		const done = settings.analysisTotal - settings.analysisPending;
		const left = settings.objectsEnabled
			? `${n(settings.analysisPending)} not analysed yet`
			: `turned off, so the other ${n(settings.analysisPending)} aren't analysed`;
		return `${n(done)} of ${n(settings.analysisTotal)} analysed · ${left}`;
	});

	/** Live Photo analysis: running, waiting, or how far it got (paused while turned off). */
	const liveJob = $derived(
		current?.kind === 'live-analysis' ? current : (recent.find((r) => r.kind === 'live-analysis' && r.state === 'queued') ?? null)
	);
	const liveStatus = $derived.by(() => {
		const n = (x: number) => x.toLocaleString();
		const j = liveJob;
		if (j?.state === 'running') {
			const what = j.detail ?? 'Sorting Live Photos';
			return j.total > 0 ? `${what}… ${n(j.progress)} of ${n(j.total)} (${Math.floor((j.progress / j.total) * 100)}%)` : `${what}…`;
		}
		if (j?.state === 'queued') return 'Waiting for the current job to finish';
		if (!settings) return '';
		const { liveAnalysisDone: done, liveAnalysisTotal: total } = settings;
		if (total === 0) return 'No Live Photos yet';
		if (done >= total) return `All ${n(total)} Live Photos sorted`;
		return settings.liveAnalysisEnabled
			? `${n(done)} of ${n(total)} sorted · ${n(total - done)} to go`
			: `Paused at ${n(done)} of ${n(total)} sorted · turn it on to carry on`;
	});
</script>

<section>
	<h3>Photo analysis</h3>
	<div class="row">
		<div class="label">
			<div class="muted small">
				Done on the server (Apple Vision and the Neural Engine) after each scan; nothing leaves it. Turning one off
				stops it right away (what it found stays), so sources can be removed or located without waiting for it.
			</div>
		</div>
	</div>
	<div class="row">
		<div class="label">
			<div>Faces</div>
			<div class="muted small">Finds faces and groups them into people.</div>
			{#if settings && !settings.faceModelInstalled}
				<div class="muted small warn">
					The recognition model isn't installed. On the server run <code>tools/face-model/make.sh</code> (once), then Find faces.
				</div>
			{/if}
		</div>
		<label class="switch">
			<input type="checkbox" checked={settings?.facesEnabled ?? true} onchange={(e) => setAnalysis({ facesEnabled: (e.target as HTMLInputElement).checked })} />
			<span>On</span>
		</label>
	</div>
	<div class="row actions">
		<button class="btn" disabled={!settings?.faceModelInstalled || !settings?.facesEnabled} onclick={() => start('faces')}>Find faces</button>
		<button class="btn" disabled={!settings?.faceModelInstalled} onclick={() => start('recluster')}>Regroup faces</button>
		<span class="muted small">Regroup rebuilds unnamed groups; names and your corrections stay.</span>
	</div>
	<div class="row">
		<div class="label">
			<div>Text and duplicates</div>
			<div class="muted small">
				Reads text in photos for search, and fingerprints photos to find duplicates. Browse them in Collections
				(Duplicates), or search for text.
			</div>
		</div>
		<label class="switch">
			<input type="checkbox" checked={settings?.objectsEnabled ?? true} onchange={(e) => setAnalysis({ objectsEnabled: (e.target as HTMLInputElement).checked })} />
			<span>On</span>
		</label>
	</div>
	<div class="row actions">
		<button
			class="btn"
			disabled={!hasSources || !settings?.objectsEnabled || !!analysisJob || settings?.analysisPending === 0}
			onclick={() => start('objects')}>Analyse photos</button
		>
		<span class="small" class:muted={!analysisJob}>{analysisStatus}</span>
	</div>
	<div class="row">
		<div class="label">
			<div>Live Photos</div>
			<div class="muted small">
				Looks at each Live Photo's movie (people, animals, hands, outdoor scenes, water…) and sorts them in the sidebar under
				Live Photos: People &amp; animals, Scenes, and Objects, the ones worth keeping as still. Movies on remote sources are
				downloaded for it. Turning it off pauses it; turning it on again carries on where it stopped.
			</div>
		</div>
		<label class="switch">
			<input type="checkbox" checked={settings?.liveAnalysisEnabled ?? true}
				onchange={(e) => setAnalysis({ liveAnalysisEnabled: (e.target as HTMLInputElement).checked })} />
			<span>On</span>
		</label>
	</div>
	<div class="row actions">
		<span class="small" class:muted={!liveJob}>{liveStatus}</span>
	</div>
</section>

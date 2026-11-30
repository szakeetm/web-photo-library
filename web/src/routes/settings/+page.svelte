<script lang="ts">
	// Settings: About, then this device's settings, then the server's (sources and the rest), each
	// section its own component sharing one SettingsPage (settings, jobs, messages, pickers).
	import { onMount } from 'svelte';
	import { api } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { applyUpdate } from '#lib/sw.ts';
	import { isoDateTime } from '#lib/dates.ts';
	import { installedApp as installed } from '#lib/platform.ts';
	import Icon from '#lib/components/Icon.svelte';
	import FolderPicker from '#lib/components/FolderPicker.svelte';
	import { SettingsPage } from './settingsPage.svelte.ts';
	import DeviceSettings from './DeviceSettings.svelte';
	import SourceSettings from './SourceSettings.svelte';
	import ActivitySettings from './ActivitySettings.svelte';
	import AnalysisSettings from './AnalysisSettings.svelte';
	import VideoSettings from './VideoSettings.svelte';
	import ServerStorageSettings from './ServerStorageSettings.svelte';
	import BackupSettings from './BackupSettings.svelte';
	import AccessSettings from './AccessSettings.svelte';
	import MapSettings from './MapSettings.svelte';
	import MaintenanceSettings from './MaintenanceSettings.svelte';

	const page = new SettingsPage();
	const settings = $derived(page.settings);
	const closePicker = () => (page.picker = null);

	onMount(() => {
		page.loadSettings().catch((e) => net.online && page.fail(e));
		return page.startPolling();
	});

	/** "abc1234 · 25 Nov 2026, 15:20" (+ a note when built from uncommitted changes). */
	function buildLabel(commit: string | null | undefined, date: string | null | undefined, dirty: boolean | undefined) {
		if (!commit) return 'unknown build';
		const when = date ? isoDateTime(date) : '';
		return [commit + (dirty ? ' + local changes' : ''), when].filter(Boolean).join(' · ');
	}
	const appBuild = buildLabel(__APP_COMMIT__, __APP_COMMIT_DATE__, __APP_DIRTY__);

	let checking = $state(false);
	let updateNote = $state<string | null>(null);

	/** Asks the server for its current web app now (instead of waiting for the 5-minute check). */
	async function checkForUpdate() {
		checking = true;
		updateNote = null;
		try {
			const info = await net.check();
			if (!info) {
				updateNote = "Can't reach the server.";
			} else if (info.webVersion && info.webVersion !== app.clientVersion) {
				updateNote = 'Updating…';
				await applyUpdate();
			} else {
				updateNote = 'This is the latest version.';
			}
		} finally {
			checking = false;
		}
	}
</script>

<div class="page">
	<h1>Settings</h1>

	{#if !app.libraryConfigured}
		<div class="welcome">
			<h2>Welcome</h2>
			<p>Add a folder on the server that holds your photos. It is only ever read, never modified.</p>
			<button class="btn primary" onclick={() => (page.picker = 'folder')}>Add folder…</button>
			<p class="muted small">
				No photos on the server yet? Choose an uploads folder instead and upload from your devices, or add an Apple Photos
				library or an rclone folder below.
			</p>
			<button class="btn" onclick={() => (page.picker = 'uploads')}>Choose uploads folder…</button>
		</div>
	{/if}

	{#if settings?.dataLocationMissing}
		<div class="msg error">
			The data location <strong>{settings.dataDir}</strong> is not available — is its drive connected? Connect it and
			restart the server, or start over with an empty library in the default location.
			<div style="margin-top: 8px">
				<button class="btn danger" onclick={async () => {
					if (!confirm('Start over in the default location? The photos on the missing drive are not deleted.')) return;
					await page.attempt(async () => {
						await api.resetDataLocation();
						setTimeout(() => location.reload(), 2500);
					});
				}}>Use default location</button>
			</div>
		</div>
	{/if}

	{#if page.message}
		<p class="msg" class:error={page.message.error}>{page.message.text}</p>
	{/if}

	<div class="part">
		<h2><Icon name="info" size={20} /> About</h2>
	</div>

	<section>
		<h3>Versions</h3>
		<div class="row">
			<div class="label">
				<div>App {appBuild}</div>
				<div class="muted small">
					Server {app.server ? buildLabel(app.server.commit, app.server.commitDate, app.server.dirty) : '?'} · API {app.server?.apiVersion ?? '?'}
				</div>
				{#if updateNote}<div class="muted small">{updateNote}</div>{/if}
			</div>
		</div>
		<div class="row actions">
			<button class="btn" disabled={checking} onclick={checkForUpdate}>{checking ? 'Checking…' : 'Check for Update'}</button>
			<button class="btn" onclick={() => applyUpdate()}>Reload</button>
			<span class="muted small">The app also checks on its own every 5 minutes and when you switch back to it.</span>
		</div>
	</section>

	<div class="part">
		<h2><Icon name="device" size={20} /> This device</h2>
		<p class="muted">Only this {installed ? 'app' : 'browser'} on this device. Nothing here changes the server or the library.</p>
	</div>

	<DeviceSettings />

	{#if !net.online}
		<p class="msg">The server can't be reached, so its settings are hidden. This device's settings are above.</p>
	{:else}
	<SourceSettings {page} />

	<div class="part">
		<h2><Icon name="server" size={20} /> Server</h2>
		<p class="muted">What the server does with the photos, where it keeps its data, and its upkeep.</p>
	</div>

	<ActivitySettings {page} />

	<AnalysisSettings {page} />

	<VideoSettings {page} />

	<ServerStorageSettings {page} />

	<BackupSettings {page} />

	<AccessSettings {page} />

	<MapSettings {page} />

	<MaintenanceSettings {page} />
	{/if}
</div>

{#if page.picker === 'folder'}
	<FolderPicker title="Add a folder of photos" start={settings?.libraryPath} onPick={(p) => page.addLocalFolder(p)} onCancel={closePicker} />
{:else if page.picker === 'photos'}
	<FolderPicker title="Choose a Photos library (.photoslibrary)" start={'/Volumes'} onPick={(p) => page.addPhotosLibrary(p)} onCancel={closePicker} />
{:else if page.picker === 'uploads'}
	<FolderPicker
		title="Choose uploads folder"
		start={settings?.uploadsPath ?? settings?.libraryPath}
		allowCreate
		onPick={(p) => page.setUploads(p)}
		onCancel={closePicker}
	/>
{:else if page.picker === 'data'}
	<FolderPicker title="Move data to…" start={settings?.dataDir} allowCreate onPick={(p) => page.moveData(p)} onCancel={closePicker} />
{/if}

<style>
	.page {
		max-width: 760px;
		margin: 0 auto;
		padding: max(16px, env(safe-area-inset-top)) 16px 32px;
	}
	h1 {
		font-size: 30px;
		margin: 12px 0 18px;
	}
	/* shared by the section components (they render inside .page) */
	.page :global {
		.btns {
			display: flex;
			gap: 8px;
			flex-shrink: 0;
		}
		.part {
			margin: 30px 2px 10px;
			padding-top: 14px;
			border-top: 1px solid var(--separator);
		}
		.part:first-of-type {
			margin-top: 8px;
			border-top: none;
			padding-top: 0;
		}
		.part h2 {
			display: flex;
			align-items: center;
			gap: 8px;
			font-size: 21px;
			margin: 0 0 2px;
		}
		.part h2 svg {
			color: var(--accent);
		}
		.part p {
			margin: 0;
			font-size: 13px;
		}
		section {
			background: var(--bg-elevated);
			border-radius: var(--radius);
			padding: 6px 16px 12px;
			margin-bottom: 22px;
		}
		h3 {
			font-size: 13px;
			text-transform: uppercase;
			letter-spacing: 0.04em;
			color: var(--fg-secondary);
			font-weight: 500;
			margin: 10px 0 4px;
		}
		.row {
			display: flex;
			align-items: center;
			gap: 12px;
			padding: 10px 0;
			border-bottom: 0.5px solid var(--separator);
		}
		.row:last-child {
			border-bottom: none;
		}
		.label {
			flex: 1;
			min-width: 0;
		}
		.path {
			font-size: 13px;
			word-break: break-all;
			margin-top: 2px;
		}
		.small {
			font-size: 12px;
			margin-top: 2px;
		}
		.actions {
			flex-wrap: wrap;
			gap: 8px;
		}
		.actions .btn {
			background: var(--bg);
		}
		.hint {
			font-size: 12px;
			line-height: 1.45;
		}
		.job {
			background: var(--bg);
			border-radius: 8px;
			padding: 10px 12px;
			margin: 8px 0;
		}
		.jobhead {
			display: flex;
			gap: 10px;
			align-items: center;
			margin-bottom: 8px;
		}
		.jobhead .muted {
			flex: 1;
			font-size: 13px;
		}
		.bar {
			height: 6px;
			background: var(--separator);
			border-radius: 3px;
			overflow: hidden;
		}
		.detail {
			overflow-wrap: anywhere;
		}
		.srcbar {
			margin-top: 4px;
			max-width: 320px;
		}
		.bar div {
			height: 100%;
			background: var(--accent);
			transition: width 0.3s;
		}
		.jobs {
			list-style: none;
			padding: 0;
			margin: 6px 0;
			font-size: 13px;
		}
		.jobs li {
			padding: 6px 0;
			border-bottom: 0.5px solid var(--separator);
		}
		.jobs pre {
			white-space: pre-wrap;
			font-size: 12px;
			margin: 4px 0 0;
			max-height: 140px;
			overflow: auto;
			color: var(--fg-secondary);
		}
		.jobs pre.error {
			color: var(--danger);
		}
		.state {
			font-size: 11px;
			text-transform: uppercase;
			padding: 1px 6px;
			border-radius: 4px;
			background: var(--separator);
			margin-right: 6px;
		}
		.state.done {
			background: rgba(52, 199, 89, 0.25);
		}
		.state.failed {
			background: rgba(255, 59, 48, 0.25);
		}
		summary {
			cursor: pointer;
			font-size: 13px;
			padding: 6px 0;
		}
		.msg {
			padding: 10px 14px;
			border-radius: 8px;
			background: rgba(10, 132, 255, 0.12);
		}
		.msg.error {
			background: rgba(255, 59, 48, 0.14);
			color: var(--danger);
		}
		.welcome {
			background: var(--bg-elevated);
			border-radius: var(--radius);
			padding: 18px;
			margin-bottom: 22px;
		}
		.welcome h2 {
			margin: 0 0 6px;
		}
		input.text {
			flex: 1;
			min-width: 0;
			border: 0.5px solid var(--separator);
			background: var(--bg);
			border-radius: 8px;
			padding: 7px 10px;
			font: inherit;
			color: inherit;
		}
		.switch {
			display: inline-flex;
			align-items: center;
			gap: 6px;
			cursor: pointer;
		}
		.warn {
			color: #ff9f0a;
			margin-top: 4px;
		}
		.btn.restart {
			flex: none;
		}
		/* a source's Refresh button and auto-refresh interval */
		.refresh {
			display: flex;
			flex-wrap: wrap;
			align-items: center;
			gap: 6px 12px;
			margin-top: 6px;
		}
		.refresh .btn.small {
			padding: 3px 10px;
			font-size: 13px;
		}
		.refresh select {
			margin-left: 4px;
			font: inherit;
			color: var(--fg);
			background: var(--bg-elevated);
			border: 1px solid var(--separator);
			border-radius: 6px;
			padding: 2px 4px;
		}
		.gb input {
			width: 6em;
			font: inherit;
			color: var(--fg);
			background: var(--bg-elevated);
			border: 1px solid var(--separator);
			border-radius: 6px;
			padding: 4px 6px;
			text-align: right;
		}
		.over .btn.small {
			margin-left: 6px;
			padding: 2px 10px;
			font-size: 13px;
		}
	}
</style>

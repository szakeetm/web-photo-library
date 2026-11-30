<script lang="ts">
	// Settings → Backup: the database and uploads to an rclone destination; restoring one.
	import { onMount } from 'svelte';
	import { api, type BackupStatus } from '#lib/api.ts';
	import { repeat } from '#lib/repeat.ts';
	import { net } from '#lib/net.svelte.ts';
	import { formatBytes } from '#lib/format.ts';
	import { isoDateTime } from '#lib/dates.ts';
	import RemotePicker from '#lib/components/RemotePicker.svelte';
	import RestoreSheet from '#lib/components/RestoreSheet.svelte';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);

	let backup = $state<BackupStatus | null>(null);
	let backupError = $state('');
	let pickingDestination = $state(false);
	let restoring = $state(false);
	async function loadBackup() {
		if (!net.online) return;
		try {
			backup = await api.backup();
			backupError = '';
		} catch (e) {
			// a restarting server is retried; anything else is shown
			if (net.online) backupError = (e as Error).message;
		}
	}
	async function backupAction(fn: () => Promise<BackupStatus>) {
		await page.attempt(async () => {
			backup = await fn();
		});
	}
	onMount(loadBackup);
	const backupRunning = $derived(!!backup?.activity);
	$effect(() => {
		if (!backupRunning) return;
		return repeat(loadBackup, 1500);
	});
	const intervals: [number, string][] = [
		[6, 'Every 6 hours'],
		[12, 'Every 12 hours'],
		[24, 'Every day'],
		[48, 'Every 2 days'],
		[168, 'Every week']
	];
	const ago = (iso: string) => {
		const s = (Date.now() - new Date(iso).getTime()) / 1000;
		if (s < 90) return 'just now';
		if (s < 5400) return `${Math.round(s / 60)} minutes ago`;
		if (s < 86400 * 1.5) return `${Math.round(s / 3600)} hours ago`;
		return `${Math.round(s / 86400)} days ago`;
	};
	const took = (a: string, b: string) => {
		const s = Math.max(0, (new Date(b).getTime() - new Date(a).getTime()) / 1000);
		return s < 90 ? `${Math.round(s)} s` : `${Math.round(s / 60)} min`;
	};
</script>

<section>
	<h3>Backup</h3>
	{#if settings && !settings.rclone}
		<div class="row"><div class="label"><div class="small warn">Backups use rclone, which isn't installed: see Photo sources → Cloud folders.</div></div></div>
	{/if}
	<div class="row">
		<div class="label">
			<div>Back up the database and uploads</div>
			<div class="muted small">
				What can't be rebuilt: the database (albums, edits, adjusted dates, people, places…) and the photos uploaded from
				devices (kept the same as the uploads folder: deleted uploads are removed from the backup too). Thumbnails,
				previews and the library itself aren't copied. The same files are replaced each time; a
				destination that keeps versions (like pCloud's 30-day rewind) keeps the earlier backups.
			</div>
		</div>
		<label class="switch">
			<input
				type="checkbox"
				checked={backup?.enabled ?? false}
				disabled={!backup?.rclone}
				onchange={(e) => backupAction(() => api.setBackup({ enabled: (e.target as HTMLInputElement).checked }))}
			/>
			<span>On</span>
		</label>
	</div>
	{#if backupError && !backup}
		<div class="row"><div class="label"><div class="small warn">Backup status can't be shown: {backupError}</div></div></div>
	{/if}
	{#if backup}
		<div class="row">
			<div class="label">
				<div>Destination</div>
				<div class="muted path">{backup.destination}</div>
			</div>
			<button class="btn" disabled={!backup.rclone} onclick={() => (pickingDestination = true)}>Choose…</button>
		</div>
		<div class="row">
			<div class="label">
				<div>How often</div>
				{#if backup.enabled && backup.nextAt && !backup.activity}
					<div class="muted small">Next backup {new Date(backup.nextAt) <= new Date() ? 'within a few minutes' : isoDateTime(backup.nextAt)}</div>
				{/if}
			</div>
			<select
				value={backup.intervalHours}
				onchange={(e) => backupAction(() => api.setBackup({ intervalHours: Number((e.target as HTMLSelectElement).value) }))}
			>
				{#each intervals as [h, label] (h)}<option value={h}>{label}</option>{/each}
				{#if !intervals.some(([h]) => h === backup?.intervalHours)}
					<option value={backup.intervalHours}>Every {backup.intervalHours} hours</option>
				{/if}
			</select>
		</div>
		<div class="row">
			<div class="label">
				<div>To back up now</div>
				<div class="muted small">
					Database {formatBytes(backup.local.databaseBytes)} · {backup.local.assets.toLocaleString()} photos and videos · {backup.local.albums.toLocaleString()}
					{backup.local.albums === 1 ? 'album' : 'albums'}
				</div>
				<div class="muted small">
					Uploads {formatBytes(backup.local.uploadsBytes)} · {backup.local.uploadsFiles.toLocaleString()}
					{backup.local.uploadsFiles === 1 ? 'file' : 'files'}{#if !settings?.uploadsPath} (no uploads folder){/if}
				</div>
			</div>
		</div>
		<div class="row">
			<div class="label">
				<div>Last backup</div>
				{#if backup.activity?.kind === 'backup'}
					<div class="small">
						Backing up… {backup.activity.phase}{#if backup.activity.files}: {backup.activity.files.toLocaleString()} files{/if}
					</div>
				{:else if backup.activity?.kind === 'restore'}
					<div class="small">Restoring… {backup.activity.phase}</div>
				{/if}
				{#if backup.last}
					{@const l = backup.last}
					<div class="small" class:warn={!l.ok}>
						{l.ok ? 'Done' : 'Failed'}
						{ago(l.finishedAt)} ({isoDateTime(l.finishedAt)}, took {took(l.startedAt, l.finishedAt)}){#if l.ok && l.verified}{` · verified (${l.verified === 'size' ? 'by size' : l.verified})`}{/if}
					</div>
					{#if l.ok}
						<div class="muted small">
							Database {formatBytes(l.databaseBytes)}{#if l.databaseStoredBytes}{`, ${formatBytes(l.databaseStoredBytes)} compressed`}{/if} ({l.assets.toLocaleString()} photos and videos, {l.albums.toLocaleString()}
							{l.albums === 1 ? 'album' : 'albums'}) · uploads {formatBytes(l.uploadsBytes)} ({l.uploadsFiles.toLocaleString()}
							{l.uploadsFiles === 1 ? 'file' : 'files'}, {l.uploadsCopied.toLocaleString()} new{#if l.uploadsDeleted}, {l.uploadsDeleted.toLocaleString()} removed{/if} this time)
						</div>
						<div class="muted small path">To {l.destination}</div>
					{:else}
						<div class="muted small">{l.error}</div>
						<div class="muted small">Tried again in an hour.</div>
					{/if}
				{:else if !backup.activity}
					<div class="muted small">Never</div>
				{/if}
			</div>
		</div>
		<div class="row actions">
			<button class="btn" disabled={!backup.rclone || !!backup.activity} onclick={() => backupAction(api.runBackup)}>Back Up Now</button>
			<button class="btn" disabled={!backup.rclone || !!backup.activity} onclick={() => (restoring = true)}>Restore…</button>
			<span class="muted small">Restore checks the backup first: that this server can open it and that the library folders are still where they were.</span>
		</div>
	{/if}
</section>

{#if pickingDestination && backup}
<RemotePicker
	title="Back up to…"
	start={backup.destination}
	chooseLabel="Back Up Here"
	onPick={(p) => {
		pickingDestination = false;
		backupAction(() => api.setBackup({ destination: p }));
	}}
	onCancel={() => (pickingDestination = false)}
/>
{/if}
{#if restoring && backup}
<RestoreSheet start={backup.last?.destination ?? backup.destination} onClose={() => (restoring = false)} />
{/if}

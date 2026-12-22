<script lang="ts">
	import { modal } from '#lib/focusTrap.ts';
	import { formatBytes } from '#lib/format.ts';
	// Restoring a backup: choose where it is (any rclone location), see what it holds and whether
	// it can be restored here (the database opens with this server; library folders that aren't where
	// they were are warned about), then restore — the server downloads it and restarts with it.
	import { onDestroy } from 'svelte';
	import { api, type BackupInspection, type BackupStatus } from '#lib/api.ts';
	import { repeat } from '#lib/repeat.ts';
	import RemotePicker from './RemotePicker.svelte';
	import { isoDateTime } from '#lib/dates.ts';

	let { start, onClose }: { start: string; onClose: () => void } = $props();

	// svelte-ignore state_referenced_locally
	let location = $state(start);
	let picking = $state(false);
	let inspection = $state<BackupInspection | null>(null);
	let checking = $state(false);
	let error = $state('');
	let phase = $state<'choose' | 'restoring' | 'restarting'>('choose');
	let status = $state<BackupStatus | null>(null);
	let confirmText = $state('');
	/** Sources that aren't where they were: restoring goes on without them once this is ticked. */
	const away = $derived(inspection?.checks.some((c) => c.warning) ?? false);
	let goWithout = $state(false);
	let stop: (() => void) | undefined;
	onDestroy(() => stop?.());

	const when = (iso: string) => isoDateTime(iso);

	let inspectSeq = 0;
	async function inspect() {
		// only the answer for the location shown counts (an earlier, slower one must not replace it)
		const seq = ++inspectSeq;
		checking = true;
		error = '';
		inspection = null;
		goWithout = false;
		try {
			const found = await api.inspectBackup(location);
			if (seq === inspectSeq) inspection = found;
		} catch (e) {
			if (seq === inspectSeq) error = (e as Error).message;
		} finally {
			if (seq === inspectSeq) checking = false;
		}
	}
	$effect(() => {
		if (location) inspect();
	});

	let starting = false;
	async function restore() {
		if (starting) return;
		starting = true;
		error = '';
		try {
			status = await api.restoreBackup(location, away && goWithout);
			phase = 'restoring';
			watch();
		} catch (e) {
			error = (e as Error).message;
		} finally {
			starting = false;
		}
	}

	function watch() {
		stop = repeat(async () => {
			try {
				const s = await api.backup();
				status = s;
				if (s.restoreError) {
					error = s.restoreError;
					phase = 'choose';
					return true;
				}
				if (!s.activity || s.activity.kind !== 'restore') phase = 'restarting';
			} catch {
				// the server is restarting with the restored database
				phase = 'restarting';
			}
			if (phase !== 'restarting') return false;
			waitForServer();
			return true;
		}, 1000);
	}

	function waitForServer() {
		stop = repeat(async () => {
			try {
				const r = await fetch('/api/health', { cache: 'no-store', signal: AbortSignal.timeout(3000) });
				if (r.ok) {
					// everything shown so far came from the old database
					window.location.reload();
					return true;
				}
			} catch {
				/* still restarting */
			}
		}, 1500);
	}
</script>

<div class="scrim" role="presentation" onclick={phase === 'choose' ? onClose : undefined}></div>
<div class="sheet" role="dialog" aria-modal="true" aria-label="Restore a backup" {@attach modal(() => phase === 'choose' && onClose())}>
	{#if phase === 'choose'}
		<h3>Restore a backup</h3>
		<div class="where">
			<div>
				<div class="muted small">From</div>
				<div class="path">{location}</div>
			</div>
			<button class="btn" onclick={() => (picking = true)}>Choose…</button>
		</div>
		{#if checking}
			<p class="muted">Looking at the backup…</p>
		{:else if inspection}
			{#if inspection.manifest}
				{@const m = inspection.manifest}
				<p class="summary">
					Made {when(m.createdAt)}: {m.assets.toLocaleString()} photos and videos, {m.albums} albums, database {formatBytes(inspection.databaseBytes)},
					{inspection.uploadsFiles.toLocaleString()} uploads ({formatBytes(inspection.uploadsBytes)}).
				</p>
			{/if}
			<ul class="checks">
				{#each inspection.checks as c (c.title + c.detail)}
					<li class:bad={!c.ok && !c.warning} class:away={c.warning}>
						<span class="mark">{c.ok ? '✓' : c.warning ? '!' : '✗'}</span>
						<div><strong>{c.title}</strong> <span class="muted">{c.detail}</span></div>
					</li>
				{/each}
			</ul>
			{#if inspection.canRestore}
				<p class="warn">
					The server's current database (albums, edits, people…) is replaced by this backup and kept next to it as a
					<code>.pre-restore</code> copy. Uploads in the backup are copied back; nothing is deleted. The server restarts, then scans the
					library for changes made since.
				</p>
				{#if away}
					<label class="confirm">
						<input type="checkbox" bind:checked={goWithout} />
						<span
							>Restore without the photo sources marked “!”. Albums, edits and uploads come back; the photos in those sources can't be
							opened until you connect them again or, for a moved folder, choose its new place in Settings → Photo sources on server.</span
						>
					</label>
				{/if}
				<label class="confirm"
					>Type <strong>restore</strong> to confirm
					<input bind:value={confirmText} autocapitalize="off" spellcheck="false" />
				</label>
			{/if}
		{/if}
		{#if error}<p class="error">{error}</p>{/if}
		<div class="buttons">
			<button class="btn" onclick={onClose}>Cancel</button>
			<button class="btn danger" disabled={!inspection?.canRestore || (away && !goWithout) || confirmText.trim().toLowerCase() !== 'restore'} onclick={restore}
				>Restore</button
			>
		</div>
	{:else if phase === 'restoring'}
		<h3>Restoring…</h3>
		<p class="muted">
			{status?.activity?.phase ?? 'Starting'}{#if status?.activity?.files}: {status.activity.files.toLocaleString()} files{/if}
		</p>
		<p class="muted small">Keep this page open; the server restarts when it's done.</p>
	{:else}
		<h3>Restarting the server…</h3>
		<p class="muted">The app reloads when it's back.</p>
	{/if}
</div>

{#if picking}
	<RemotePicker
		title="Restore from…"
		start={location}
		chooseLabel="Use This Folder"
		onPick={(p) => {
			picking = false;
			confirmText = '';
			location = p;
		}}
		onCancel={() => (picking = false)}
	/>
{/if}

<style>
	.scrim {
		position: fixed;
		inset: 0;
		z-index: 150;
		background: rgba(0, 0, 0, 0.4);
	}
	.sheet {
		position: fixed;
		z-index: 151;
		left: 50%;
		top: 50%;
		transform: translate(-50%, -50%);
		width: min(520px, calc(100vw - 24px));
		max-height: calc(100dvh - 32px);
		overflow: auto;
		background: var(--bg);
		color: var(--fg);
		border-radius: 14px;
		padding: 16px;
		display: flex;
		flex-direction: column;
		gap: 10px;
		box-shadow: 0 20px 60px rgba(0, 0, 0, 0.35);
	}
	h3 {
		margin: 0;
		font-size: 17px;
	}
	p {
		margin: 0;
		font-size: 14px;
	}
	.small {
		font-size: 12px;
	}
	.where {
		display: flex;
		align-items: center;
		gap: 10px;
		background: var(--bg-elevated);
		border-radius: 10px;
		padding: 8px 10px;
	}
	.where > div {
		flex: 1;
		min-width: 0;
	}
	.path {
		word-break: break-all;
		font-size: 14px;
	}
	.summary {
		font-size: 13px;
	}
	.checks {
		list-style: none;
		margin: 0;
		padding: 0;
		font-size: 13px;
		display: flex;
		flex-direction: column;
		gap: 6px;
	}
	.checks li {
		display: flex;
		gap: 8px;
	}
	.mark {
		color: var(--accent);
		font-weight: 600;
	}
	.checks li.bad .mark,
	.checks li.bad strong {
		color: var(--danger);
	}
	.checks li.away .mark {
		color: var(--fg);
	}
	.confirm input[type='checkbox'] {
		flex: none;
	}
	.warn {
		font-size: 13px;
		background: var(--bg-elevated);
		border-radius: 10px;
		padding: 8px 10px;
	}
	.confirm {
		display: flex;
		align-items: center;
		gap: 8px;
		font-size: 13px;
	}
	.confirm input {
		flex: 1;
		min-width: 0;
		border: 0.5px solid var(--separator);
		background: var(--bg-elevated);
		border-radius: 8px;
		padding: 6px 8px;
		font: inherit;
		color: inherit;
	}
	.error {
		color: var(--danger);
		font-size: 13px;
	}
	.buttons {
		display: flex;
		justify-content: flex-end;
		gap: 8px;
	}
	.btn.danger:not(:disabled) {
		background: var(--danger);
		color: white;
	}
</style>

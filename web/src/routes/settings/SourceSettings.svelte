<script lang="ts">
	// Settings → Photo sources on server: folders, uploads, Photos libraries and rclone folders; refreshing,
	// locating a moved one, removing one.
	import { api, type JobKind, type SourceScan } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { formatBytes } from '#lib/format.ts';
	import { isoDateTime } from '#lib/dates.ts';
	import Icon from '#lib/components/Icon.svelte';
	import FolderPicker from '#lib/components/FolderPicker.svelte';
	import RemotePicker from '#lib/components/RemotePicker.svelte';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const settings = $derived(page.settings);
	const current = $derived(page.current);
	const recent = $derived(page.recent);
	const busyTitle = $derived(page.busyTitle);
	const hasSources = $derived(page.hasSources);
	const scanQueued = (root: string) => page.scanQueued(root);
	const start = (kind: JobKind) => page.start(kind);

	/** A source whose folder was moved, being pointed at its new place. */
	let relocating = $state<{ kind: 'library' | 'folder' | 'remote'; id: number; path: string } | null>(null);
	let pickingSource = $state(false);
	let removing = $state<number | null>(null);

	/** What removing a source does, said plainly. */
	function removeWarning(name: string, untouched: string) {
		return (
			`Remove ${name}?\n\n` +
			'Its photos and videos (those not also in another source) are removed from the library permanently, ' +
			'with everything done to them here: edits, adjusted dates, video trims, favourites, descriptions, album memberships, ' +
			'people and faces, and deletions (they leave the Trash). Adding the source again later starts from scratch.\n\n' +
			untouched
		);
	}

	/** Removes a source after asking; the catalog follows. */
	async function remove(question: string, work: () => Promise<typeof page.settings>) {
		if (!confirm(question)) return;
		await page.attempt(async () => {
			page.settings = await work();
			await app.reload();
		});
	}
	const removeLocalFolder = (id: number, path: string) =>
		remove(removeWarning(path, 'Nothing in the folder is touched.'), () => api.removeLocalFolder(id));
	const removeLibraryFolder = (path: string) =>
		remove(removeWarning(path, 'Nothing in the folder is touched.'), () => api.removeLibraryFolder());
	const removePhotosLibrary = (id: number, title: string) =>
		remove(removeWarning(title, 'Albums imported from it stay (without its photos). Nothing in the Photos library is touched.'), () =>
			api.removePhotosLibrary(id)
		);
	async function removeSource(id: number, path: string, stopsScan = false) {
		const what = 'Its originals kept on the server are deleted. Nothing on the remote is touched.';
		removing = id;
		try {
			await remove(removeWarning(path, stopsScan ? `Its scan is stopped first. ${what}` : what), () => api.removeSource(id));
		} finally {
			removing = null;
		}
	}

	async function relocate(path: string) {
		const r = relocating;
		relocating = null;
		if (!r || path === r.path) return;
		await page.attempt(async () => {
			page.settings =
				r.kind === 'library'
					? await api.relocateLibraryFolder(path)
					: r.kind === 'folder'
						? await api.relocateLocalFolder(r.id, path)
						: await api.relocateSource(r.id, path);
			page.message = { text: `Now reading ${r.path.split('/').filter(Boolean).pop()} from ${path}. Scanning…` };
			page.poll();
		});
	}

	async function addSource(path: string) {
		pickingSource = false;
		await page.attempt(async () => {
			page.settings = await api.addSource(path);
			page.message = { text: `${path} added. Scanning…` };
			app.libraryConfigured = true;
			page.poll();
		});
	}

	async function setRefresh(root: string, value: string) {
		await page.attempt(async () => {
			page.settings = await api.saveSettings({ sourceRefresh: { root, minutes: value ? Number(value) : null } });
		});
	}

	function every(minutes: number) {
		if (minutes < 60) return `Every ${minutes} min`;
		if (minutes === 60) return 'Every hour';
		if (minutes < 1440) return `Every ${minutes / 60} hours`;
		if (minutes === 1440) return 'Every day';
		if (minutes === 10080) return 'Every week';
		return `Every ${minutes / 1440} days`;
	}

	/** "N photo and video files · size"; until a first scan finishes these are only what is in so far, and while it
	 * runs the scan's remaining work gives an estimate of the whole folder. */
	function filesLine(root: string, lastScan: SourceScan | null, files: number, bytes: number): string {
		const counted = `${files.toLocaleString()} photo and video files · ${formatBytes(bytes)}`;
		if (lastScan) return counted;
		const scanningThis = current?.state === 'running' && current.kind === 'detect-changes' && !!current.phase?.endsWith(':' + root);
		if (scanningThis && current && current.total > 0) {
			const all = files + Math.max(0, current.total - current.progress);
			return `${files.toLocaleString()} of about ${all.toLocaleString()} photo and video files in so far · ${formatBytes(bytes)}`;
		}
		return files > 0 ? `${counted} in so far` : counted;
	}

	/** What a source is doing, or how its last scan went. */
	function sourceStatus(
		root: string,
		lastScan: SourceScan | null,
		files = 0
	): { text: string; busy?: boolean; progress?: number; error?: boolean; detail?: string | null; jobId?: number } {
		const scanning = current?.state === 'running' && (current.kind === 'detect-changes' || current.kind === 'reindex');
		if (scanning && current?.phase?.endsWith(':' + root)) {
			const p = current.total > 0 ? ` ${current.progress.toLocaleString()} of ${current.total.toLocaleString()}` : '…';
			return {
				text: `${current.phase.startsWith('photos') ? 'Scanning' : 'Fetching new and changed files'}${p}`,
				busy: true,
				progress: current.total ? current.progress / current.total : undefined,
				detail: current.detail,
				jobId: current.id
			};
		}
		const waiting = (scanning && !lastScan) || (!lastScan && recent.some((r) => r.kind === 'detect-changes' && r.state === 'queued'));
		if (waiting) return { text: 'Waiting to be scanned…', busy: true };
		// A first scan that was stopped (or interrupted) has no result yet, but some photos are in.
		if (!lastScan && files > 0)
			return { text: `First scan not finished: ${files.toLocaleString()} photos and videos are in so far. Scan to continue.` };
		if (!lastScan) return { text: 'Not scanned yet' };
		const when = isoDateTime(lastScan.at);
		if (!lastScan.ok) return { text: `Last scan failed (${when}): ${lastScan.note ?? ''}`, error: true };
		const parts = [
			lastScan.added && `${lastScan.added.toLocaleString()} added`,
			lastScan.updated && `${lastScan.updated.toLocaleString()} updated`,
			lastScan.removed && `${lastScan.removed.toLocaleString()} removed`,
			lastScan.problems && `${lastScan.problems.toLocaleString()} problems (see Recent jobs)`
		].filter(Boolean);
		return { text: `Scanned ${when}: ${parts.length ? parts.join(', ') : 'nothing new'}`, error: lastScan.problems > 0 };
	}
</script>

{#snippet refresh(root: string)}
	<div class="refresh">
		<button class="btn small" disabled={scanQueued(root)} onclick={() => page.refreshSource(root)}
			title="Look for new and changed photos in this source now">{scanQueued(root) ? 'Refreshing…' : 'Refresh'}</button>
		<label class="small muted"
			title={settings?.sourceRefreshMinutes?.[root] === 0
				? 'Changes are picked up about 20 seconds after they stop (at most 2 minutes while they keep coming), with a daily check in case one was missed.'
				: undefined}>Auto-refresh
			<select value={String(settings?.sourceRefreshMinutes?.[root] ?? '')} onchange={(e) => setRefresh(root, (e.target as HTMLSelectElement).value)}>
				<option value="">Off</option>
				{#if settings?.watchableSources?.includes(root)}<option value="0">Immediate</option>{/if}
				{#each settings?.refreshChoices ?? [] as m (m)}<option value={String(m)}>{every(m)}</option>{/each}
			</select></label
		>
	</div>
{/snippet}
{#snippet status(root: string, lastScan: SourceScan | null, files = 0)}
	{#each [sourceStatus(root, lastScan, files)] as st, i (i)}
		<div class="small" class:muted={!st.busy} class:warn={st.error}>{st.text}</div>
		{#if st.detail}<div class="small muted detail">{st.detail}</div>{/if}
		{#if st.progress != null}<div class="bar srcbar"><div style:width={`${st.progress * 100}%`}></div></div>{/if}
	{/each}
{/snippet}

<div class="part">
	<h2><Icon name="folder" size={20} /> Photo sources on server</h2>
	<p class="muted">
		Where the photos come from, on the server (these settings apply to every device). Each source is
		read where it is and never changed. Refresh one to pick up what changed in it, or turn on its auto-refresh.
	</p>
</div>

<section>
	<h3>All sources</h3>
	<div class="row">
		<div class="label">
			<div>Refresh all sources</div>
			<div class="muted small">
				Looks for new, changed and removed photos in every source below, one after the other: the same as pressing
				each one's Refresh. Photos already in are skipped, so it is quick when little changed.
			</div>
		</div>
		<button class="btn" disabled={!hasSources || scanQueued('*')} onclick={() => start('detect-changes')}
			>{scanQueued('*') ? 'Refreshing…' : 'Refresh All'}</button
		>
	</div>
</section>

<section>
	<h3>Folders on the server</h3>
	{#if settings?.libraryPath}
		<div class="row">
			<div class="label">
				<div>{settings.libraryPath.split('/').filter(Boolean).pop()}</div>
				<div class="muted path">{settings.libraryPath}</div>
				<div class="muted small">{settings.libraryFiles.toLocaleString()} photo and video files</div>
				{@render status('library', settings.libraryLastScan)}
				{@render refresh('library')}
			</div>
			<div class="btns">
				<button class="btn" disabled={!!current} title={busyTitle} onclick={() => (relocating = { kind: 'library', id: 0, path: settings!.libraryPath! })}>Locate…</button>
				<button class="btn" disabled={!!current} title={busyTitle} onclick={() => removeLibraryFolder(settings!.libraryPath!)}>Remove</button>
			</div>
		</div>
	{/if}
	{#each settings?.localFolders ?? [] as f (f.id)}
		<div class="row">
			<div class="label">
				<div>{f.title}</div>
				<div class="muted path">{f.path}</div>
				<div class="muted small">{f.files.toLocaleString()} photo and video files · {formatBytes(f.bytes)}</div>
				{@render status(f.root, f.lastScan)}
				{@render refresh(f.root)}
			</div>
			<div class="btns">
				<button class="btn" disabled={!!current} title={busyTitle} onclick={() => (relocating = { kind: 'folder', id: f.id, path: f.path })}>Locate…</button>
				<button class="btn" disabled={!!current} title={busyTitle} onclick={() => removeLocalFolder(f.id, f.path)}>Remove</button>
			</div>
		</div>
	{/each}
	<div class="row">
		<div class="label">
			<div class="muted small">
				Folders of photos and videos on the server or its drives, read where they are (never changed). Add as many as you
				like, or none. The same photo in several folders is shown once. Moved a folder? Locate… points the app at its new
				place, keeping everything done to its photos.
			</div>
		</div>
		<button class="btn" onclick={() => (page.picker = 'folder')}>Add Folder…</button>
	</div>
</section>

<section>
	<h3>Uploads</h3>
	<div class="row">
		<div class="label">
			<div>Uploads</div>
			<div class="muted path">{settings?.uploadsPath ?? 'Not set: uploading is off'}</div>
			{#if settings?.uploadsPath}
				<div class="muted small">{settings.uploadsFiles.toLocaleString()} photo and video files · {formatBytes(settings.uploadsBytes)}</div>
				{@render status('uploads', settings.uploadsLastScan)}
				{@render refresh('uploads')}
			{/if}
			<div class="muted small">
				Photos uploaded from your devices go here (phone-uploads/, desktop-uploads/), never into the other folders. It is
				always a source: what is in it shows under Folders, even with no other folder set.
			</div>
		</div>
		<button class="btn" onclick={() => (page.picker = 'uploads')}>{settings?.uploadsPath ? 'Change…' : 'Choose…'}</button>
	</div>
</section>

<section>
	<h3>Apple Photos libraries</h3>
	{#each settings?.photosLibraries ?? [] as lib (lib.id)}
		<div class="row">
			<div class="label">
				<div>{lib.title}</div>
				<div class="muted path">{lib.path}</div>
				{#if lib.stats}
					<div class="muted small">
						{lib.stats.onDisk.toLocaleString()} of {lib.stats.items.toLocaleString()} photos and videos on the server{#if lib.stats.onDisk < lib.stats.items}
							(the rest have no original in the library){/if} · {lib.stats.albums} albums · {formatBytes(lib.bytes)}
					</div>
				{/if}
				{@render status(lib.root, lib.lastScan)}
				{@render refresh(lib.root)}
			</div>
			<button class="btn" disabled={!!current} title={busyTitle} onclick={() => removePhotosLibrary(lib.id, lib.title)}>Remove</button>
		</div>
	{/each}
	<div class="row">
		<div class="label">
			<div class="muted small">
				Your own photos and videos in a Photos library, read where they are (never changed), with their original names and
				your albums. Photos edited in Photos come as Photos shows them (edits made here go on top). Shared albums aren't
				read yet.
			</div>
		</div>
		<button class="btn" onclick={() => (page.picker = 'photos')}>Add Photos Library…</button>
	</div>
</section>

<section>
	<h3>Cloud folders (rclone)</h3>
	<div class="row">
		<div class="label">
			<div>rclone</div>
			{#if settings?.rclone}
				<div class="muted small">{settings.rclone.version} · {settings.rclone.path}</div>
			{:else if settings}
				<div class="muted small warn">
					Not found. On the server run <code>brew install rclone</code>, then set up your cloud storage with <code>rclone config</code>.
				</div>
			{/if}
		</div>
	</div>
	{#each settings?.remoteSources ?? [] as src (src.id)}
		{@const scanningThis = current?.state === 'running' && !!current.phase?.endsWith(':' + src.root)}
		<div class="row">
			<div class="label">
				<div>{src.title}</div>
				<div class="muted path">{src.path}</div>
				<div class="muted small">{filesLine(src.root, src.lastScan, src.files, src.bytes)}</div>
				{@render status(src.root, src.lastScan, src.files)}
				{@render refresh(src.root)}
			</div>
			<div class="btns">
				{#if scanningThis && current}
					<button class="btn" onclick={() => page.stopJob(current!.id)} title="Stop this scan; what was fetched stays">Stop</button>
				{/if}
				<button class="btn" disabled={!!current} title={busyTitle} onclick={() => (relocating = { kind: 'remote', id: src.id, path: src.path })}>Locate…</button>
				<button class="btn" disabled={!!current && !scanningThis} title={scanningThis ? 'Stop the scan and remove this folder' : busyTitle}
					onclick={() => removeSource(src.id, src.path, scanningThis)}>{removing === src.id ? 'Removing…' : 'Remove'}</button>
			</div>
		</div>
	{/each}
	<div class="row">
		<div class="label">
			<div class="muted small">
				Folders on pCloud or any other rclone remote, read-only. Scans list them in one go and fetch new photos (many at a
				time) to make their thumbnails and previews; originals are fetched again when needed — to zoom, edit, play or
				export. Moved one? Locate… points the app at its new place, keeping everything.{#if !settings?.rclone} Needs rclone on the server (above).{/if}
			</div>
		</div>
		<button class="btn" disabled={!settings?.rclone} onclick={() => (pickingSource = true)}>Add rclone Folder…</button>
	</div>
</section>

{#if relocating?.kind === 'remote'}
<RemotePicker
	title={`Where is ${relocating.path} now?`}
	start={relocating.path}
	chooseLabel="It's Here"
	onPick={relocate}
	onCancel={() => (relocating = null)}
/>
{:else if relocating}
<FolderPicker
	title={`Where is ${relocating.path.split('/').filter(Boolean).pop()} now?`}
	start={relocating.path.split('/').slice(0, -1).join('/') || '/'}
	onPick={relocate}
	onCancel={() => (relocating = null)}
/>
{/if}
{#if pickingSource}
<RemotePicker title="Add a library folder" chooseLabel="Add This Folder" onPick={addSource} onCancel={() => (pickingSource = false)} />
{/if}

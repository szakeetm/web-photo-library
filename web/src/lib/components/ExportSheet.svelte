<script lang="ts">
	import { modal } from '#lib/focusTrap.ts';
	// Export: original, the edit rendered at full resolution on the Mac, or (videos that needed one) the
	// converted copy. Phones get the share sheet (needs a fresh tap once the file is ready); desktops
	// download. Videos download as links (they can be hundreds of MB), except in an iOS Home Screen app,
	// where any download traps the app: there they are read into memory for the share sheet too.
	import { api, CLIENT_API_VERSION, convertsToJPEG, exportUrl, jpegUrl, originalUrl, videoDownloadUrl, type CatalogAsset, type ConvertedInfo } from '#lib/api.ts';
	import { ensureOk, iosStandalone, isIOS, responseFile, saveBlob } from '#lib/download.ts';
	import { formatBytes } from '#lib/format.ts';
	import { codecLabel } from '#lib/video.ts';
	import { onDestroy } from 'svelte';

	let { asset, onClose }: { asset: CatalogAsset; onClose: () => void } = $props();

	// Saving goes through: waiting (the Mac answers; for an edit it renders it first), downloading (bytes
	// arrive on this device), assembling (the pieces become one file in memory), ready (Share…).
	let phase = $state<'choose' | 'waiting' | 'downloading' | 'assembling' | 'ready' | 'error'>('choose');
	/** The chosen file is an edit the Mac renders before sending it. */
	let rendering = $state(false);
	/** The chosen file is the original the Mac converts to JPEG before sending it. */
	let converting = $state(false);
	/** The Mac first gets the original from this rclone remote (e.g. "pcloud"); null when it has it. */
	let fetchingFrom = $state<string | null>(null);
	let file = $state<File | null>(null);
	let error = $state('');
	let controller: AbortController | null = null;
	// Closed some other way (Back, the viewer going away): a download still running must not turn up later.
	onDestroy(() => controller?.abort());
	/** iPhone/iPad: the share sheet (Save Image, Save to Files); everything else downloads. */
	const touch = isIOS;
	const isVideo = $derived(asset.dur != null);
	/** "trimmed and rotated", "adjusted date"… */
	const videoEdits = $derived(
		[asset.tr ? 'trimmed' : '', asset.ro ? 'rotated' : ''].filter(Boolean).join(' and ') ||
			(asset.md ? 'adjusted date' : 'date from Photos')
	);
	// a date that is not the file's: the user's, or Apple Photos' (written into the exported file)
	const dated = $derived(asset.md === true || asset.pd === true);
	/** Bytes received / expected while preparing (null when the size isn't known). */
	let received = $state(0);
	let expected = $state<number | null>(null);
	/** The video's converted copy: false when there is none, null when it exists but the server doesn't describe it. */
	let converted = $state<ConvertedInfo | null | false>(false);

	$effect(() => {
		if (asset.dur == null) return;
		const id = asset.id;
		api.videoConverted(id).then((c) => { if (id === asset.id) converted = c; }).catch(() => {});
	});

	const convertedName = $derived(asset.name.replace(/\.[^.]*$/, '') + '-converted.mp4');
	const fraction = $derived(expected ? Math.min(1, received / expected) : null);
	const mb = formatBytes;
	/** "HEVC · 3840×2160 · 412 MB", leaving out what isn't known. */
	function details(codec: string | undefined, w: number, h: number, bytes: number | undefined) {
		return [
			codec ? codecLabel(codec) : null,
			w > 0 && h > 0 ? `${w}×${h}` : null,
			bytes ? formatBytes(bytes) : null,
		].filter(Boolean).join(' · ');
	}
	const originalDetails = $derived(details(asset.vc, asset.w, asset.h, asset.sz));
	const convertedDetails = $derived(converted ? details(converted.codec, converted.w, converted.h, converted.size) : '');

	async function prepare(url: string, fallback: string, render: boolean | 'convert' = false) {
		rendering = render === true;
		converting = render === 'convert';
		received = 0;
		expected = null;
		fetchingFrom = null;
		phase = 'waiting';
		controller = new AbortController();
		try {
			// the original (or the export made from it) may first have to come from a remote source
			if (url !== videoDownloadUrl(asset.id)) {
				const where = await api.originalWhere(asset.id, controller.signal);
				if (where && !where.onMac) fetchingFrom = where.remote ?? 'the remote';
			}
			const res = await ensureOk(
				await fetch(url, { signal: controller.signal, headers: { 'X-Client-API-Version': String(CLIENT_API_VERSION) } })
			);
			expected = Number(res.headers.get('content-length')) || null;
			fetchingFrom = null;
			phase = 'downloading';
			file = await responseFile(res, fallback, {
				onBytes: (n) => (received = n),
				beforeJoin: async () => {
					phase = 'assembling';
					await new Promise((r) => setTimeout(r, 50)); // let the step show before the (blocking) join
				}
			});
			if ((touch || iosStandalone) && navigator.canShare?.({ files: [file] })) {
				phase = 'ready';
			} else if (iosStandalone) {
				// A download would trap the Home Screen app in iOS's file preview.
				throw new Error("This file can't be shared from here.");
			} else {
				saveBlob(file);
				onClose();
			}
		} catch (e) {
			if ((e as Error).name === 'AbortError') return;
			error = (e as Error).message;
			phase = 'error';
		}
	}

	async function share() {
		if (!file) return;
		try {
			await navigator.share({ files: [file] });
			onClose();
		} catch (e) {
			if ((e as Error).name !== 'AbortError') {
				error = (e as Error).message;
				phase = 'error';
			}
		}
	}

	function cancel() {
		controller?.abort();
		onClose();
	}
</script>

<div class="scrim" role="presentation" onclick={cancel}></div>
<div class="sheet" role="dialog" aria-modal="true" aria-label="Export" {@attach modal(onClose)}>
	{#if phase === 'choose'}
		<h3>Export</h3>
		{#if isVideo && (asset.tr || asset.ro || dated)}
			{#if iosStandalone}
				<button class="opt" onclick={() => prepare(exportUrl(asset.id, 'jpeg'), asset.name, true)}>
					With edits <span>{videoEdits}, not re-encoded</span>
				</button>
			{:else}
				<a class="opt" href={exportUrl(asset.id, 'jpeg')} download={asset.name} onclick={onClose}>
					With edits <span>{videoEdits}, not re-encoded</span>
				</a>
			{/if}
		{/if}
		{#if !isVideo && dated && asset.ev === 0}
			<button class="opt" onclick={() => prepare(exportUrl(asset.id, 'jpeg'), asset.name, true)}>
				With {asset.md ? 'adjusted date' : 'the date from Photos'} <span>same file, {asset.md ? 'new date' : 'date written in'}</span>
			</button>
		{/if}
		{#if asset.ev > 0 && !isVideo}
			<button class="opt" onclick={() => prepare(exportUrl(asset.id, 'jpeg'), `${asset.name}-edited.jpg`, true)}>
				Edited photo <span>JPEG, full resolution</span>
			</button>
			<button class="opt" onclick={() => prepare(exportUrl(asset.id, 'heic'), `${asset.name}-edited.heic`, true)}>
				Edited photo <span>HEIC, smaller file</span>
			</button>
		{/if}
		{#if isVideo && !iosStandalone}
			<!-- Videos can be hundreds of MB: let the browser download them instead of reading them into memory. -->
			<a class="opt" href={originalUrl(asset.id)} download={asset.name} onclick={onClose}>
				Original <span>unchanged file</span>
				{#if originalDetails}<span class="info">{originalDetails}</span>{/if}
			</a>
			{#if converted !== false}
				<a class="opt" href={videoDownloadUrl(asset.id)} download={convertedName} onclick={onClose}>
					Converted <span>MP4, for Apple devices, phones and most PCs</span>
					{#if convertedDetails}<span class="info">{convertedDetails}</span>{/if}
				</a>
			{/if}
		{:else if isVideo}
			<button class="opt" onclick={() => prepare(originalUrl(asset.id), asset.name)}>
				Original <span>unchanged file</span>
				{#if originalDetails}<span class="info">{originalDetails}</span>{/if}
			</button>
			{#if converted !== false}
				<button class="opt" onclick={() => prepare(videoDownloadUrl(asset.id), convertedName)}>
					Converted <span>MP4, for Apple devices, phones and most PCs</span>
					{#if convertedDetails}<span class="info">{convertedDetails}</span>{/if}
				</button>
			{/if}
		{:else}
			<button class="opt" onclick={() => prepare(originalUrl(asset.id), asset.name)}>
				Original <span>unchanged file{asset.ev > 0 || asset.md ? ', without edits' : asset.pd ? ', without the date from Photos' : ''}</span>
			</button>
			{#if asset.ev === 0 && convertsToJPEG(asset)}
				<!-- HEIC, PNG, RAW…: Windows and many apps want a JPEG. The Mac keeps the gain map, so HDR stays HDR. -->
				<button class="opt" onclick={() => prepare(jpegUrl(asset.id), asset.name.replace(/\.[^.]*$/, '') + '.jpg', 'convert')}>
					JPEG <span>converted, for Windows and most apps; HDR is kept{dated ? `, ${asset.md ? 'adjusted date' : 'date from Photos'} written in` : ''}</span>
				</button>
			{/if}
		{/if}
		<button class="btn cancel" onclick={cancel}>Cancel</button>
	{:else if phase === 'waiting'}
		<h3>{fetchingFrom ? `Getting it from ${fetchingFrom}…` : rendering ? 'Rendering…' : converting ? 'Converting…' : 'Requesting…'}</h3>
		<p class="muted">
			{fetchingFrom
				? `The original isn't on the Mac yet: the Mac is downloading it from ${fetchingFrom}${rendering ? ', then applies your changes' : converting ? ', then converts it' : ''}. This can take from seconds to a few minutes; the download to this device starts after that.`
				: rendering
					? 'The Mac is applying your edits to the full-resolution original. This takes a few seconds.'
					: converting
						? 'The Mac is saving the full-resolution original as a JPEG. This takes a moment.'
						: 'Asking the Mac for the file.'}
		</p>
		<div class="bar indeterminate"><div></div></div>
		<button class="btn cancel" onclick={cancel}>Cancel</button>
	{:else if phase === 'downloading'}
		<h3>Downloading… {fraction != null ? `${Math.round(fraction * 100)}%` : ''}</h3>
		<p class="muted">
			Copying {isVideo ? 'the video' : 'the photo'} from the Mac to this device:
			{expected ? `${mb(received)} of ${mb(expected)}` : mb(received)}.
			{#if iosStandalone || touch}<br />It is kept in memory until you share it; nothing is saved yet.{/if}
		</p>
		<div class="bar" class:indeterminate={fraction == null}><div style:width={fraction != null ? `${fraction * 100}%` : null}></div></div>
		<button class="btn cancel" onclick={cancel}>Cancel</button>
	{:else if phase === 'assembling'}
		<h3>Preparing the file…</h3>
		<p class="muted">Putting the downloaded {mb(received)} together into one file on this device.</p>
		<div class="bar indeterminate"><div></div></div>
	{:else if phase === 'ready'}
		<h3>Ready</h3>
		<p class="muted">{file?.name}{file ? ` (${mb(file.size)})` : ''}</p>
		<p class="muted">Tap Share… and choose {isVideo ? 'Save Video' : 'Save Image'} (Photos) or Save to Files.</p>
		<button class="btn primary" onclick={share}>Share…</button>
		{#if !iosStandalone}
			<button class="btn cancel" onclick={() => file && saveBlob(file)}>Save to Files</button>
		{/if}
		<button class="btn cancel" onclick={cancel}>Close</button>
	{:else}
		<h3>Export failed</h3>
		<p class="muted">{error}</p>
		<button class="btn cancel" onclick={cancel}>Close</button>
	{/if}
</div>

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
		bottom: calc(16px + env(safe-area-inset-bottom));
		transform: translateX(-50%);
		width: min(380px, calc(100vw - 24px));
		background: var(--bg);
		color: var(--fg);
		border-radius: 14px;
		padding: 16px;
		display: flex;
		flex-direction: column;
		gap: 8px;
		box-shadow: 0 20px 60px rgba(0, 0, 0, 0.35);
	}
	h3 {
		margin: 0 0 4px;
		font-size: 16px;
		text-align: center;
	}
	p {
		margin: 0 0 6px;
		text-align: center;
		font-size: 13px;
		overflow-wrap: anywhere;
	}
	.opt {
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 2px;
		border: none;
		background: var(--bg-elevated);
		border-radius: 10px;
		padding: 10px 14px;
		font: inherit;
		font-weight: 500;
		cursor: pointer;
		text-align: left;
		color: inherit;
		text-decoration: none;
	}
	.opt span {
		font-weight: 400;
		font-size: 12px;
		color: var(--fg-secondary);
	}
	.opt span.info {
		font-variant-numeric: tabular-nums;
	}
	.bar {
		height: 4px;
		border-radius: 2px;
		background: var(--bg-elevated);
		overflow: hidden;
		margin: 0 0 6px;
	}
	.bar > div {
		height: 100%;
		width: 0;
		background: var(--accent, #0a84ff);
		transition: width 0.15s linear;
	}
	.bar.indeterminate > div {
		width: 30%;
		animation: slide 1.2s ease-in-out infinite;
	}
	@keyframes slide {
		from {
			transform: translateX(-100%);
		}
		to {
			transform: translateX(340%);
		}
	}
	.cancel {
		width: 100%;
	}
	.btn.primary {
		width: 100%;
	}
</style>

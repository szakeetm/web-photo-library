<script lang="ts">
	// The viewer's info pane: what is known about the open photo or video, its people, albums, folders,
	// files and place. On a phone it is a bottom sheet (swipe it down to close; the viewer moves it while
	// the photo itself is swiped, so its position is the viewer's); from 768 px a side panel.
	import { api, isPhotosRoot, refreshDetail, type AssetDetail, type CatalogAsset, type HDRInfo } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { net } from '#lib/net.svelte.ts';
	import { photoTexts } from '#lib/photoTexts.svelte.ts';
	import { captureLabel, isoDateTime } from '#lib/dates.ts';
	import { codecLabel, formatDuration } from '#lib/video.ts';
	import { formatBytes } from '#lib/format.ts';
	import { folderHref, LOCAL_FOLDERS } from '#lib/sources.ts';
	import Icon from './Icon.svelte';
	import FaceAvatar from './FaceAvatar.svelte';
	import MiniMap from './MiniMap.svelte';

	let {
		asset,
		detail = $bindable(),
		detailFrom,
		trash = false,
		sheetY = $bindable(0),
		sheetDragging = $bindable(false),
		sheetEl = $bindable(),
		onClose,
		onAdjustDate,
		onToggleStill
	}: {
		asset: CatalogAsset;
		detail: AssetDetail | null;
		/** whether `detail` is the server's, being asked for, or couldn't be had */
		detailFrom: 'asking' | 'server' | 'failed';
		trash?: boolean;
		sheetY?: number;
		sheetDragging?: boolean;
		sheetEl?: HTMLElement;
		onClose: () => void;
		onAdjustDate: () => void;
		onToggleStill: () => void;
	} = $props();

	const isVideo = $derived(asset.dur != null);
	const narrow = () => window.innerWidth < 768;

	// A downward pull on the sheet (its content scrolled to the top) moves it; far or fast enough closes it.
	$effect(() => {
		const el = sheetEl;
		if (!el) return;
		let startY = 0;
		let startT = 0;
		let pulling = false;
		const onStart = (e: TouchEvent) => {
			if (!narrow() || e.touches.length !== 1) return;
			startY = e.touches[0].clientY;
			startT = performance.now();
			pulling = false;
		};
		const onMove = (e: TouchEvent) => {
			if (!narrow() || e.touches.length !== 1) return;
			const d = e.touches[0].clientY - startY;
			// only a downward pull that starts with the content at its top moves the sheet
			if (!pulling && (d <= 4 || el.scrollTop > 0)) return;
			pulling = true;
			sheetDragging = true;
			e.preventDefault();
			sheetY = Math.max(0, d);
		};
		const onEnd = () => {
			if (!pulling) return;
			pulling = false;
			sheetDragging = false;
			const v = sheetY / Math.max(1, performance.now() - startT);
			if (sheetY > 90 || v > 0.5) onClose();
			else sheetY = 0;
		};
		el.addEventListener('touchstart', onStart, { passive: true });
		el.addEventListener('touchmove', onMove, { passive: false });
		el.addEventListener('touchend', onEnd);
		el.addEventListener('touchcancel', onEnd);
		return () => {
			el.removeEventListener('touchstart', onStart);
			el.removeEventListener('touchmove', onMove);
			el.removeEventListener('touchend', onEnd);
			el.removeEventListener('touchcancel', onEnd);
		};
	});

	/** When the open photo's current edit was saved (shown in the info panel). */
	let editedAt = $state<string | null>(null);
	$effect(() => {
		const current = asset.id;
		editedAt = null;
		if (asset.ev === 0 || asset.dur != null) return; // a video's version is its rotation
		api.edits(current)
			.then((h) => {
				if (current === asset.id) editedAt = h.versions.find((v) => v.version === h.current)?.createdAt ?? null;
			})
			.catch(() => {});
	});

	/** The open photo's HDR, read from its file on the Mac (undefined while asking, null when unknown). */
	let hdr = $state<HDRInfo | null | undefined>(undefined);
	$effect(() => {
		const current = asset.id;
		hdr = undefined;
		if (isVideo || !net.online) return void (hdr = null);
		const ctl = new AbortController();
		api.hdr(current, ctl.signal)
			.then((h) => {
				if (current === asset.id) hdr = h;
			})
			.catch(() => {
				if (current === asset.id) hdr = null;
			});
		return () => ctl.abort();
	});
	const hdrKind = { gainMap: 'Gain map', pq: 'PQ', hlg: 'HLG', extended: 'Floating point' } as const;
	/** "Gain map (Apple + ISO) · up to 4.1× SDR white", leaving out what isn't known. */
	const hdrDetails = $derived.by(() => {
		if (!hdr?.kind) return '';
		const maps = hdr.gainMaps.map((m) => (m === 'iso' ? 'ISO' : 'Apple')).join(' + ');
		return [
			hdrKind[hdr.kind] + (maps ? ` (${maps})` : ''),
			hdr.headroom ? `up to ${hdr.headroom.toFixed(1)}× SDR white` : ''
		]
			.filter(Boolean)
			.join(' · ');
	});

	/** Description and text in the photo: the server's, or this device's copy until it answers. */
	let kept = $state.raw<{ description: string; text: string } | null>(null);
	$effect(() => {
		const current = asset.id;
		kept = null;
		if (app.local) return;
		photoTexts.of(current).then((t) => {
			if (current === asset.id) kept = t;
		});
	});
	const description = $derived(detail ? detail.asset.description : kept?.description);
	const text = $derived(detail ? detail.text : kept?.text);
	const place = $derived(detail?.place ?? (asset.pl != null ? app.placeById.get(asset.pl) : undefined));
	const codec = $derived(detail?.asset.videoCodec ?? asset.vc);
	/** The media flag the catalog has for HDR photos and videos. */
	const isHdr = $derived(((asset.mf ?? 0) & 8) !== 0);

	/** Says where the details come from while the server's aren't in: only once it takes a moment, so
	 *  nothing flashes on a good connection. */
	let slow = $state(false);
	$effect(() => {
		void asset.id;
		slow = false;
		if (detailFrom !== 'asking') return;
		const t = setTimeout(() => (slow = true), 400);
		return () => clearTimeout(t);
	});
	const status = $derived(
		detailFrom === 'server'
			? ''
			: detailFrom === 'asking'
				? slow
					? detail
						? 'Details from this device. Checking the server…'
						: 'Getting the camera and file details from the server…'
					: ''
				: (net.online ? "The server didn't send the details" : 'Offline') +
					(detail ? ': shown as last seen on this device.' : ": the camera and file details aren't on this device yet.")
	);

	/** Folders holding the open photo (a Takeout copy can sit in several), with links to them. */
	const folderLinks = $derived(
		(asset.folders ?? [])
			.map((fid) => app.folders.find((f) => f.id === fid))
			.filter((f): f is NonNullable<typeof f> => !!f)
			.map((f) => {
				const top = app.folders.find((r) => r.root === f.root && r.relPath === '');
				const source = f.root === 'uploads' ? 'Uploads' : f.root === 'library' ? LOCAL_FOLDERS : top?.name || 'Source';
				// a Photos library is shown as one (its folders are 0…F)
				if (isPhotosRoot(f.root)) return { id: f.id, href: folderHref(f.root, ''), name: source };
				return { id: f.id, href: folderHref(f.root, f.relPath), name: f.relPath ? `${source}/${f.relPath}` : source };
			})
	);
	const albumLinks = $derived(app.albums.filter((al) => al.assetIds.includes(asset.id)));

	/** Faces in the open photo (people hidden from People are left out). */
	const faces = $derived(
		(detail?.faces ?? []).filter((f) => f.personId == null || !app.personById.get(f.personId)?.hidden)
	);

	/** Names a face nobody was recognised in: joins an existing person with that name, or creates one. */
	async function nameFace(faceId: number) {
		const name = prompt('Who is this?')?.trim();
		if (!name) return;
		try {
			const same = app.people.find((p) => p.name?.toLowerCase() === name.toLowerCase());
			if (same) await api.assignFace(faceId, same.id);
			else await api.createPerson(name, [faceId]);
			await refreshDetail(asset.id, () => asset.id, (d) => (detail = d));
			app.reload();
		} catch (e) {
			alert((e as Error).message);
		}
	}

	/** Takes a wrongly recognised person off a face: that face is never matched to them again. */	async function removeFaceFromPerson(faceId: number, name: string | null) {
		if (!confirm(name ? `This isn't ${name}?` : "This isn't the same person?")) return;
		try {
			await api.assignFace(faceId, null);
			await refreshDetail(asset.id, () => asset.id, (d) => (detail = d));
			app.reload();
		} catch (e) {
			alert((e as Error).message);
		}
	}

	/** Where it was taken: the catalog has it at once, so paging photos keeps the same small map
	 *  (moved) instead of building a new one each time the details are fetched again. */
	const where = $derived.by((): [number, number] | null => {
		const d = detail?.asset;
		return d?.id === asset.id && d.lat != null && d.lon != null ? [d.lat, d.lon] : (asset.loc ?? null);
	});

	const fmtExposure = (s: number | null) => (s == null ? '' : s >= 1 ? `${s}s` : `1/${Math.round(1 / s)}s`);
	const camera = $derived(
		detail ? [detail.asset.cameraMake, detail.asset.cameraModel].filter(Boolean).join(' ').trim() : ''
	);
</script>

	<aside
		class="info"
		class:dragging={sheetDragging}
		bind:this={sheetEl}
		style:transform={sheetY ? `translateY(${sheetY}px)` : undefined}
	>
		<div class="grabber" aria-hidden="true"></div>
		<button class="icon-btn info-close" onclick={onClose} aria-label="Close info" title="Close (Esc)"
			><Icon name="close" /></button>
		<h3>{asset.name}</h3>
		{#if status}
			<p class="status muted" role="status">{#if detailFrom === 'asking'}<span class="spin"></span>{/if}{status}</p>
		{/if}
		<dl>
			<dt>Taken</dt>
			<dd>
				{captureLabel(asset.t, asset.tz)}
				<span class="muted">{asset.tz == null ? 'time zone unknown (shown as UTC)' : ''}{asset.tz == null && detail && !asset.md ? ' · ' : ''}{detail && !asset.md ? `from ${detail.asset.dateSource}` : ''}</span>
				{#if asset.md}
					<div class="muted">
						Date adjusted{detail?.asset.fileTakenAt
							? ` · originally ${captureLabel(detail.asset.fileTakenAt, detail.asset.fileTzOffset ?? null)}`
							: ''}
					</div>
				{/if}
				{#if net.online && !trash}
					<button class="link adjust" onclick={onAdjustDate}>Adjust…</button>
				{/if}
			</dd>
			{#if camera}
				<dt>Camera</dt>
				<dd>
					{camera}
					{#if detail?.asset.lens}<div class="muted">{detail.asset.lens}</div>{/if}
					<div class="muted">
						{[
							detail?.asset.aperture ? `ƒ/${+detail.asset.aperture.toFixed(1)}` : '',
							fmtExposure(detail?.asset.shutter ?? null),
							detail?.asset.iso ? `ISO ${detail.asset.iso}` : '',
							detail?.asset.focal ? `${Math.round(detail.asset.focal)} mm` : ''
						]
							.filter(Boolean)
							.join(' · ')}
					</div>
				</dd>
			{/if}
			{#if asset.dur != null}
				<dt>Duration</dt>
				<dd>
					{formatDuration(asset.tr ? asset.tr[1] - asset.tr[0] : asset.dur)}
					{#if asset.tr}<span class="muted">· trimmed from {formatDuration(asset.dur)}</span>{/if}
				</dd>
				<dt>Resolution</dt>
				<dd>{asset.w} × {asset.h}</dd>
				{#if codec}
					<dt>Codec</dt>
					<dd>{codecLabel(codec)}</dd>
				{/if}
				{#if detail?.asset.videoHDR || isHdr}
					<dt>HDR</dt>
					<dd>HLG or PQ</dd>
				{/if}
				{#if asset.sz != null}
					<dt>File size</dt>
					<dd class="muted">{formatBytes(asset.sz)}</dd>
				{/if}
			{:else}
				<dt>Size</dt>
				<dd>{asset.w} × {asset.h} <span class="muted">({((asset.w * asset.h) / 1e6).toFixed(1)} MP)</span></dd>
				{#if hdr?.kind}
					<dt>HDR</dt>
					<dd>{hdrDetails}</dd>
				{:else if isHdr && !hdr}
					<dt>HDR</dt>
					<dd>Yes</dd>
				{/if}
				{#if detail?.size != null}
					<dt>File size</dt>
					<dd>
						<span class="muted"
							>{formatBytes(detail.size)}{#if detail.motionSize != null}{#if asset.st}&nbsp;photo · Live Photo movie ({formatBytes(
										detail.motionSize
									)}) left out{:else}&nbsp;photo + {formatBytes(detail.motionSize)}&nbsp;Live Photo movie{/if}{/if}</span
						>
						{#if detail.motionSize != null && (asset.live || asset.st) && net.online}
							<button class="link adjust" onclick={onToggleStill}
								title={asset.st
									? 'Show and export it as a Live Photo again'
									: 'Show and export it as a still photo, without the movie. The original files are not changed.'}
								>{asset.st ? 'Make Live again' : 'Keep as still'}</button
							>
						{/if}
					</dd>
				{:else if asset.sz != null}
					<dt>File size</dt>
					<dd class="muted">{formatBytes(asset.sz)}{asset.live || asset.st ? ' with the Live Photo movie' : ''}</dd>
				{/if}
			{/if}
			{#if asset.ev > 0}
				<dt>Edited</dt>
				<dd>
					{asset.ro ? `Rotated ${asset.ro === 2 ? '180°' : asset.ro === 1 ? '90° right' : '90° left'}` : 'Yes'}
					{#if editedAt}<span class="muted"
							>· {isoDateTime(editedAt)}</span
						>{/if}
				</dd>
			{/if}
			{#if faces.length}
				<dt>People</dt>
				<dd class="faces">
					{#each faces as f (f.id)}
						{@const p = f.personId != null ? app.personById.get(f.personId) : undefined}
						{#if p}
							<div class="face-wrap">
								<a class="face" href="/people/{p.id}" title="All photos of {p.name ?? 'this person'}">
									<FaceAvatar faceId={f.id} size={56} />
									<span class:unnamed={!p.name}>{p.name ?? 'Unnamed'}</span>
								</a>
								<button
									class="face-remove"
									disabled={!net.online}
									onclick={() => removeFaceFromPerson(f.id, p.name)}
									title={p.name ? `Not ${p.name}` : 'Not this person'}
									aria-label={p.name ? `Not ${p.name}` : 'Not this person'}><Icon name="close" size={12} /></button
								>
							</div>
						{:else}
							<button class="face" disabled={!net.online} onclick={() => nameFace(f.id)} title="Name this person">
								<FaceAvatar faceId={f.id} size={56} />
								<span class="unnamed">Add Name</span>
							</button>
						{/if}
					{/each}
				</dd>
			{:else if asset.pp?.length}
				<dt>People</dt>
				<dd class="people">
					{#each asset.pp as pid (pid)}
						{@const p = app.personById.get(pid)}
						{#if p}<a href="/people/{pid}">{p.name ?? 'Unnamed person'}</a>{/if}
					{/each}
				</dd>
			{/if}
			{#if description}
				<dt>Description</dt>
				<dd>{description}</dd>
			{/if}
			{#if albumLinks.length}
				<dt>{albumLinks.length > 1 ? 'Albums' : 'Album'}</dt>
				<dd class="links">
					{#each albumLinks as al (al.id)}<a href="/albums/{al.id}">{al.title}</a>{/each}
				</dd>
			{/if}
			{#if folderLinks.length}
				<dt>{folderLinks.length > 1 ? 'Folders' : 'Folder'}</dt>
				<dd class="links">
					{#each folderLinks as f (f.id)}<a href={f.href}>{f.name}</a>{/each}
				</dd>
			{/if}
			{#if detail}
				<dt>{detail.files.length > 1 ? 'Files' : 'File'}</dt>
				{#each detail.files as f (f)}
					<dd class="file">{f}</dd>
				{/each}
			{/if}
		</dl>
		{#if text}
			<details class="text">
				<summary>Text in photo</summary>
				<pre>{text}</pre>
				<button class="link adjust" onclick={() => navigator.clipboard?.writeText(text ?? '')}>Copy</button>
			</details>
		{/if}
		{#if where}
			<!-- where it was taken, last: the place, a small map, and the Places map or Google Maps for more -->
			<div class="where">
				<dl>
					<dt>Location</dt>
					<dd>
						{#if place}
							<a href="/places/{place.id}">{place.name}</a>
							<span class="muted">{[place.region, place.country].filter((x) => x && x !== place.name).join(', ')}</span>
							<br />
						{/if}
						<span class="muted">{where[0].toFixed(5)}, {where[1].toFixed(5)}</span>
					</dd>
				</dl>
				<MiniMap lat={where[0]} lon={where[1]} />
			</div>
		{/if}
	</aside>

<style>
	.info {
		position: absolute;
		left: 0;
		right: 0;
		bottom: 0;
		max-height: 55dvh;
		overflow: auto;
		background: var(--bg-elevated);
		border-radius: 14px 14px 0 0;
		padding: 16px 18px calc(16px + env(safe-area-inset-bottom));
		box-shadow: 0 -4px 30px rgba(0, 0, 0, 0.2);
		-webkit-user-select: text;
		user-select: text;
		transition: transform 0.22s ease-out;
		animation: sheet-up 0.25s ease-out;
		overscroll-behavior: contain;
	}
	.info.dragging {
		transition: none;
	}
	.status {
		display: flex;
		align-items: center;
		gap: 8px;
		margin: 0 0 10px;
		font-size: 13px;
	}
	.spin {
		flex: none;
		width: 12px;
		height: 12px;
		border: 2px solid currentColor;
		border-right-color: transparent;
		border-radius: 50%;
		animation: spin 0.8s linear infinite;
	}
	@keyframes spin {
		to {
			transform: rotate(360deg);
		}
	}
	.grabber {
		width: 36px;
		height: 5px;
		border-radius: 3px;
		background: var(--separator);
		margin: -8px auto 10px;
	}
	@keyframes sheet-up {
		from {
			transform: translateY(100%);
		}
	}
	@media (min-width: 768px) {
		.grabber {
			display: none;
		}
		.info {
			animation: none;
			left: auto;
			top: 0;
			width: 340px;
			max-height: none;
			border-radius: 0;
			padding-top: calc(env(safe-area-inset-top) + 64px);
		}
		.info-close {
			top: calc(env(safe-area-inset-top) + 56px);
		}
	}
	.info-close {
		position: absolute;
		top: 10px;
		right: 10px;
	}
	.faces {
		display: flex;
		flex-wrap: wrap;
		gap: 10px 12px;
		margin-top: 4px;
	}
	.face {
		display: flex;
		flex-direction: column;
		align-items: center;
		gap: 3px;
		width: 64px;
		border: none;
		background: none;
		padding: 0;
		font: inherit;
		font-size: 12px;
		color: var(--fg);
		cursor: pointer;
		text-align: center;
	}
	.face-wrap {
		position: relative;
	}
	.face-remove {
		position: absolute;
		top: -4px;
		right: -2px;
		width: 22px;
		height: 22px;
		display: grid;
		place-items: center;
		padding: 0;
		border-radius: 50%;
		border: 1px solid var(--separator);
		background: var(--bg);
		color: var(--fg);
		cursor: pointer;
		opacity: 0.85;
	}
	.face-remove:hover:not(:disabled) {
		opacity: 1;
		color: var(--danger);
	}
	.face-remove:disabled {
		opacity: 0.4;
		cursor: default;
	}
	.face span {
		max-width: 100%;
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}
	.face .unnamed {
		color: var(--accent);
	}
	.links {
		display: flex;
		flex-direction: column;
		gap: 2px;
		word-break: break-word;
	}
	.people {
		display: flex;
		flex-wrap: wrap;
		gap: 4px 12px;
	}
	.info h3 {
		margin: 0 40px 12px 0;
		font-size: 16px;
		word-break: break-all;
	}
	dl {
		margin: 0;
		font-size: 14px;
	}
	dt {
		font-size: 12px;
		color: var(--fg-secondary);
		margin-top: 12px;
	}
	dd {
		margin: 2px 0 0;
	}
	dd .muted {
		font-size: 13px;
	}
	.file {
		font-size: 12px;
		word-break: break-all;
		color: var(--fg-secondary);
	}
	.link.adjust {
		border: none;
		background: none;
		padding: 2px 0;
		color: var(--accent);
		cursor: pointer;
		font: inherit;
	}
	.text {
		margin: 10px 0 0;
		font-size: 14px;
	}
	.text summary {
		cursor: pointer;
		color: var(--text-secondary, gray);
	}
	.text pre {
		white-space: pre-wrap;
		font: inherit;
		margin: 6px 0;
		max-height: 200px;
		overflow: auto;
		user-select: text;
	}
	.where {
		margin-top: 14px;
		padding-top: 12px;
		border-top: 0.5px solid var(--separator);
	}
</style>

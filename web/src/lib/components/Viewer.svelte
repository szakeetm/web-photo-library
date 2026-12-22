<script lang="ts">
	import { focusTrap } from '#lib/focusTrap.ts';
	import { reveal } from '#lib/reveal.ts';
	// Full-screen photo viewer: swipe/arrow navigation, swipe-down/Esc to close,
	// pinch / double-tap / ctrl+wheel zoom, info panel, download original. Videos play over their
	// poster (VideoPlayer) and are never zoomed or edited. Live Photos play their motion while the photo
	// is pressed and held (LiveOverlay).
	import { onMount, untrack } from 'svelte';
	import { gestureDebug } from '#lib/gestureDebug.svelte.ts';
	import GestureDebug from './GestureDebug.svelte';
	import { api, originalUrl, previewUrl, thumbUrl, type AssetDetail, type CatalogAsset } from '#lib/api.ts';
	import { captureLabel } from '#lib/dates.ts';
	import { app, setFavorite, setArchived, setStill, rotatePhotos, pendingTurns, deletePhotos, restoreFromTrash, deleteForever, mayChange, pendingOps, queued, reportError } from '#lib/state.svelte.ts';
	import { hint } from '#lib/hint.svelte.ts';
	import { liveNotice } from '#lib/liveNotice.svelte.ts';
	import { page } from '$app/state';
	import { deleteFlow, deleteKey } from '#lib/deleteFlow.svelte.ts';
	import { forField, questionOpen } from '#lib/keys.ts';
	import { net } from '#lib/net.svelte.ts';
	import Icon from './Icon.svelte';
	import ExportSheet from './ExportSheet.svelte';
	import AdjustDateSheet from './AdjustDateSheet.svelte';
	import TrimBar from './TrimBar.svelte';
	import Editor from '#lib/editor/Editor.svelte';
	import VideoPlayer from './VideoPlayer.svelte';
	import LiveOverlay from './LiveOverlay.svelte';
	import { formatBytes } from '#lib/format.ts';
	import { keepDetail, keptDetail } from '#lib/assetDetails.ts';
	import InfoPanel from './InfoPanel.svelte';
	import { loadOriginal, type OriginalStatus } from '#lib/originalLoader.ts';
	import { clampPan as clampPanTo, fitted, pinch, zoomAt as zoomAround, type View } from '#lib/zoom.ts';

	let {
		ids,
		id,
		onChange,
		onClose,
		trash = false
	}: { ids: string[]; id: string; onChange: (id: string) => void; onClose: () => void; trash?: boolean } = $props();

	const index = $derived(Math.max(0, ids.indexOf(id)));
	const asset = $derived(app.lookup(id));
	const isVideo = $derived(asset?.dur != null);
	let player = $state<ReturnType<typeof VideoPlayer>>();

	let vw = $state(window.innerWidth);
	let vh = $state(window.innerHeight);
	let chrome = $state(true);
	let infoOpen = $state(false);
	// Phone layout: the info pane is a bottom sheet. Swipe up on the photo opens it, swipe down
	// (on the photo, or on the sheet when it is scrolled to the top) puts it away.
	/** How far the sheet is dragged down (px); 0 when resting. */
	let sheetY = $state(0);
	let sheetDragging = $state(false);
	let sheetEl = $state<HTMLElement>();
	const narrow = () => window.innerWidth < 768;

	function closeSheet() {
		if (!narrow() || !sheetEl) {
			infoOpen = false;
			return;
		}
		sheetDragging = false;
		sheetY = sheetEl.offsetHeight;
		setTimeout(() => {
			infoOpen = false;
			sheetY = 0;
		}, 220);
	}

	let detail = $state<AssetDetail | null>(null);
	/** Whether `detail` is the server's, or (being asked, or out of reach) at best what this device kept. */
	let detailFrom = $state<'asking' | 'server' | 'failed'>('asking');
	let animating = $state(false);
	let closing = $state(false);
	let editing = $state(false);
	let exporting = $state(false);
	let adjustingDate = $state(false);
	/** The trim editor is open for the current video (draft range in seconds). */
	let trimming = $state(false);
	let trimStart = $state(0);
	let trimEnd = $state(0);
	let trimBusy = $state(false);

	function openTrim() {
		if (!asset || asset.dur == null || asset.live) return;
		trimStart = asset.tr?.[0] ?? 0;
		trimEnd = asset.tr?.[1] ?? asset.dur;
		trimming = true;
		infoOpen = false;
	}

	async function trimCall(work: () => Promise<{ asset: CatalogAsset }>, after?: (a: CatalogAsset) => void) {
		if (!asset || trimBusy || !mayChange([asset.id])) return;
		trimBusy = true;
		try {
			const r = await queued([asset.id], work);
			if (after) after(r.asset);
			else app.patchAsset(r.asset);
			trimming = false;
			app.reload();
		} catch (e) {
			reportError(e, "Couldn't trim the video: ");
		} finally {
			trimBusy = false;
		}
	}
	const canEdit = typeof navigator !== 'undefined' && 'gpu' in navigator;
	/** Displayed pixel size of loaded previews (an edit's crop changes the aspect). */
	let dims = $state(new Map<string, { w: number; h: number }>());

	// gesture state
	let dx = $state(0);
	let dy = $state(0);
	let scale = $state(1);
	let tx = $state(0);
	let ty = $state(0);
	let fullRes = $state(false);
	/** Previews that finished loading (their blurred placeholder is hidden). */
	let ready = $state(new Set<string>());

	const SLIDE_GAP = 24;
	const pitch = $derived(vw + SLIDE_GAP);
	/** The slides only get GPU layers of their own while they move: a layer kept at rest is drawn from
	 *  raster tiles, and Chromium on Windows can leave faint seams between them (fixed lines across the
	 *  photo until the window is resized). */
	const moving = $derived(dx !== 0 || dy !== 0 || animating || closing);
	const dismissProgress = $derived(scale === 1 ? Math.min(1, Math.max(0, dy) / 300) : 0);

	const displayable = ['public.jpeg', 'public.png', 'org.webmproject.webp', 'com.compuserve.gif'];
	const originalShowable = $derived(
		!!detail && (displayable.includes(detail.asset.mime) || (detail.asset.mime === 'public.heic' && app.fmt === 'heic'))
	);

	// Another photo: start over. Only `id` counts here: the catalog changes all the time (a favourite,
	// a sync from another device) and must not drop the full-resolution original or blank the info panel.
	$effect(() => {
		void id;
		void ev; // a saved edit: the original (unedited) must not stay swapped in
		detail = null;
		fullRes = false;
		trimming = false; // a draft range belongs to the video it was made on
		untrack(() => {
			// prefetch neighbours
			for (const n of [ids[index - 1], ids[index + 1]]) {
				const a = n && app.lookup(n);
				if (a) new Image().src = previewUrl(a.id, a.ev, app.fmt);
			}
		});
	});
	/** The open photo's catalog entry by value: changes only when this photo changes. */
	const assetSig = $derived(asset ? JSON.stringify(asset) : '');
	// The details, again whenever the photo itself changed (an adjusted date, its place named…).
	$effect(() => {
		void assetSig;
		const of = id;
		let current = true;
		const asking = net.online; // again when the server is back
		detailFrom = asking ? 'asking' : 'failed';
		// what this device kept from the last time, until the server's are in
		if (!app.local)
			keptDetail(of).then((d) => {
				if (d && current && untrack(() => !detail)) detail = d;
			});
		if (asking)
			api.asset(of)
				.then((d) => {
					if (!app.local) keepDetail(of, d);
					if (!current) return;
					detail = d;
					detailFrom = 'server';
				})
				.catch(() => current && (detailFrom = 'failed'));
		return () => (current = false);
	});

	const ev = $derived(asset?.ev ?? 0);

	$effect(() => {
		// The original would hide an edit: deep zoom only swaps in the original for unedited photos.
		// Local mode: the original comes off this Mac's disk, so it is loaded at the first zoom step.
		if (scale >= (app.local ? 1.05 : 1.6) && originalShowable && asset?.ev === 0 && !isVideo) fullRes = true;
	});

	// Zoomed in far enough: the original, decoded off-screen (originalLoader), replaces the preview.
	/** Blob URL of the decoded original, once ready. */
	let fullSrc = $state<string | null>(null);
	let fullStatus = $state<OriginalStatus | null>(null);
	$effect(() => {
		if (!fullRes) return;
		const job = loadOriginal(id, (s) => (fullStatus = s), (url) => (fullSrc = url));
		return () => {
			job.stop();
			fullStatus = null;
			fullSrc = null;
		};
	});




	function openEditor() {
		if (!asset || !net.online || !canEdit || isVideo) return;
		if (changing) return hint.show('Waiting for the changes to this photo to be saved…');
		deleteFlow.dismissUndo();
		resetZoom();
		editing = true;
	}

	/** The shown photo has changes still being saved (rotations, a favourite, a trim…). */
	const changing = $derived(!!asset && pendingOps.has(asset.id));
	/** One click instead of edit → rotate → done: the current edit turns with the photo. A video's
	 *  rotation is kept on the server and applied when playing and exporting. */
	function rotate(clockwise: boolean) {
		if (!asset || trimming || !mayChange([asset.id], true)) return;
		resetZoom();
		rotatePhotos([asset.id], clockwise, {
			preview: true,
			beforeSwap: (pid) => {
				const a = app.byId.get(pid);
				if (!a || a.id !== asset?.id) return;
				const src = previewUrl(a.id, a.ev, app.fmt);
				ghost = { id: a.id, src, style: `transform: translate(${tx}px, ${ty}px) scale(${scale})${turnTransform(a)}` };
				setTimeout(() => ghost?.src === src && (ghost = null), 4000); // never stuck
			}
		})
			.catch((e) => reportError(e, isVideo ? "Couldn't rotate the video: " : "Couldn't rotate the photo: "));
	}

	/** Archive / unarchive. When that takes the photo out of this view (archiving in the Library,
	 *  unarchiving in the Archive), the next photo shows, as for a deletion. */
	function toggleArchive() {
		if (!asset || !mayChange([asset.id], true)) return;
		const next = !asset.arc;
		const path = page.url.pathname;
		if ((next && path === '/') || (!next && path === '/archive')) {
			void leave((x) => setArchived([x], next));
			if (next) hint.show('Archived: it is no longer in the Library. Find it in Collections → Archive.');
		} else setArchived([asset.id], next).catch((e) => reportError(e));
	}

	/** Keep a Live Photo as a still, or make it Live again (database only; exports follow). The photo
	 *  stays where it is (also in the Live Photos collection) and can still be played. */
	function toggleStill() {
		if (!asset || !(asset.live || asset.st) || !mayChange([asset.id], true)) return;
		const next = !asset.st;
		setStill([asset.id], next).catch((e) => reportError(e));
		liveNotice.show(asset.id, next); // said next to the badge
	}

	function toggleFavorite() {
		if (asset && mayChange([asset.id], true)) setFavorite([asset.id], !asset.fav).catch((e) => reportError(e));
	}

	/** Takes the shown photo out of this list (delete, restore…), then shows its neighbour or closes.
	 *  False when it failed (and said so). */
	async function leave(work: (id: string) => Promise<unknown>): Promise<boolean> {
		if (!asset) return false;
		const gone = asset.id;
		const neighbour = ids[index + 1] ?? ids[index - 1];
		try {
			stopLive();
			resetZoom();
			if (neighbour) onChange(neighbour);
			// closing (the last photo) doesn't wait for the server
			if (!neighbour) onClose();
			await work(gone);
			return true;
		} catch (e) {
			// back to it, unless another photo was opened meanwhile
			if (neighbour && id === neighbour) onChange(gone);
			reportError(e);
			return false;
		}
	}

	/** `immediate` (⌘⌫ / Ctrl+Delete): no question, Undo instead. */
	function removeUpload(immediate = false) {
		if (!asset || !mayChange([asset.id], true)) return;
		const id = asset.id;
		const msg = app.isUpload(id)
			? "It stays in the Trash until you delete it there (then it's deleted from disk)."
			: 'Its file stays where it is (it is never deleted): it is only hidden here. Restore it from the Trash any time.';
		deleteFlow
			.remove([id], app.isUpload(id) ? 'Delete this uploaded photo?' : 'Hide this photo?', msg, () => leave((x) => deletePhotos([x])), immediate)
			.catch((e) => reportError(e));
	}

	function deletePermanently() {
		if (!asset || !mayChange([asset.id])) return;
		if (!confirm("Delete this photo permanently? The file is deleted from disk; this can't be undone.")) return;
		leave((id) => deleteForever([id]));
	}

	/** The open Trash item. */
	const trashItem = $derived(trash && asset ? app.trash.find((x) => x.asset.id === asset.id) : undefined);

	function resetZoom() {
		scale = 1;
		tx = 0;
		ty = 0;
	}

	async function animateTo(update: () => void) {
		animating = true;
		update();
		await new Promise((r) => setTimeout(r, 260));
		animating = false;
	}

	/** Next/previous photo. Swipes slide; keys and buttons switch instantly. */
	async function go(delta: number, slide = false) {
		const next = index + delta;
		if (next < 0 || next >= ids.length) {
			if (dx !== 0) await animateTo(() => (dx = 0));
			return;
		}
		deleteFlow.dismissUndo(); // another photo: the last deletion's Undo goes
		if (slide) await animateTo(() => (dx = -delta * pitch));
		dx = 0;
		resetZoom();
		stopLive();
		onChange(ids[next]);
	}

	/** Rect of the grid thumbnail for this asset, if it is on screen. */
	function thumbRect(assetId: string): DOMRect | null {
		const el = document.querySelector(`[data-asset-id="${assetId}"]`);
		if (!el) return null;
		const r = el.getBoundingClientRect();
		return r.bottom > 0 && r.top < vh ? r : null;
	}

	/** The picture turned ahead of the server's new rendition (rotate), shrunk to fit when on its side. */
	function turnTransform(a: { id: string; ev: number; w: number; h: number }) {
		const n = pendingTurns.get(a.id) ?? 0;
		if (!n) return '';
		const d = dims.get(`${a.id}/${a.ev}`) ?? { w: a.w, h: a.h };
		const fit = Math.min(vw / d.w, vh / d.h);
		const w = d.w * fit;
		const h = d.h * fit;
		const k = n % 2 ? Math.min(vw / h, vh / w) : 1;
		return ` rotate(${n * 90}deg) scale(${k})`;
	}

	// When a rotation's new rendition replaces the picture, the old one (turned on the client) stays on
	// top until the new one is decoded: swapping the <img> source alone shows a black frame first.
	let ghost = $state<{ id: string; src: string; style: string } | null>(null);
	/** Rect the image occupies when fitted into the viewport. */
	function fittedRect(): { x: number; y: number; w: number; h: number } {
		const a = asset;
		if (!a) return { x: 0, y: 0, w: vw, h: vh };
		return fitted(dims.get(`${a.id}/${a.ev}`) ?? { w: a.w, h: a.h }, vw, vh);
	}

	let stage: HTMLDivElement;

	function flip(from: DOMRect, reverse: boolean): Animation | null {
		const img = stage?.querySelector<HTMLElement>('.slide.current .frame');
		if (!img) return null;
		const to = fittedRect();
		const s = Math.max(from.width / to.w, from.height / to.h);
		const fx = from.x + from.width / 2 - (to.x + to.w / 2);
		const fy = from.y + from.height / 2 - (to.y + to.h / 2);
		const frames = [
			{ transform: `translate(${fx}px, ${fy}px) scale(${s})` },
			{ transform: 'translate(0, 0) scale(1)' }
		];
		return img.animate(reverse ? frames.reverse() : frames, {
			duration: 280,
			easing: 'cubic-bezier(0.2, 0.8, 0.2, 1)',
			// Opening must not hold its end state: a finished animation that "fills forwards" keeps
			// overriding the frame's own transform, so pinch/double-tap zoom changed nothing on screen.
			// (It ends at the frame's resting transform, so letting go is seamless.) Closing holds its
			// end state until the viewer is removed.
			fill: reverse ? 'forwards' : 'none'
		});
	}

	async function close() {
		if (closing) return;
		closing = true;
		deleteFlow.dismissUndo();
		stopLive();
		const r = scale === 1 ? thumbRect(id) : null;
		if (r) {
			const anim = flip(r, true);
			await anim?.finished.catch(() => {});
		}
		onClose();
	}

	onMount(() => {
		const r = thumbRect(id);
		if (r) flip(r, false);
		document.documentElement.style.overflow = 'hidden';
		const onResize = () => {
			vw = window.innerWidth;
			vh = window.innerHeight;
		};
		const onKey = (e: KeyboardEvent) => {
			// A sheet or editor on top has the keyboard (the date sheet's time-zone list, the trim bar…).
			if (editing || exporting || adjustingDate || trimming) return;
			// "Delete this photo?" is open: paging behind it would delete the photo paged to
			if (deleteFlow.pending) return;
			const arrow = e.key === 'ArrowRight' || e.key === 'ArrowLeft';
			// a held key pages on, but doesn't delete, archive or rotate photo after photo
			if (e.repeat && !arrow) return;
			// ⌘F, ⌘I… are the browser's; ⌘⌫ / Ctrl+Delete is ours
			if ((e.metaKey || e.ctrlKey || e.altKey) && !arrow && !deleteKey(e)) return;
			// The video scrubber has keyboard focus: its arrow keys seek (Escape still closes).
			if (forField(e, { escape: true })) return;
			if (e.key === 'ArrowRight') go(1);
			else if (e.key === 'ArrowLeft') go(-1);
			else if (e.key === 'Escape' && infoOpen) infoOpen = false;
			else if (e.key === ' ' && isVideo && player) {
				e.preventDefault();
				player.toggle();
			}
			else if (e.key === 'Escape' || e.key === ' ') {
				e.preventDefault();
				close();
			} else if (e.key === 'i') infoOpen = !infoOpen;
			else if (e.key === 'f' && !trash) toggleFavorite();
			else if (e.key === 'a' && !trash && !e.metaKey && !e.ctrlKey && !e.altKey) toggleArchive();
			else if (e.key.toLowerCase() === 's' && !trash && !e.metaKey && !e.ctrlKey && !e.altKey) toggleStill();
			else if (deleteKey(e) && !trash && !questionOpen()) {
				e.preventDefault();
				removeUpload(deleteKey(e) === 'now');
			} else if ((e.key === 'e' || e.key === 'Enter') && !trash && !(e.target as HTMLElement).closest?.('button')) openEditor();
			else if (['[', ']', 'l', 'L', 'r', 'R'].includes(e.key) && !trash && !e.metaKey && !e.ctrlKey && !e.altKey)
				rotate(e.key === ']' || e.key.toLowerCase() === 'r');
		};
		// Leaving the app or window mid-hold (or mid-hover) may never deliver pointerup/leave: stop there.
		const onLeave = () => {
			if (!holding && !livePlaying && !holdTimer) return;
			stopLive();
			pointers.clear();
			axis = null;
			if (dx !== 0 || dy !== 0) animateTo(() => ((dx = 0), (dy = 0)));
		};
		const onVisibility = () => {
			if (document.visibilityState === 'hidden') onLeave();
		};
		window.addEventListener('resize', onResize);
		window.addEventListener('keydown', onKey);
		window.addEventListener('blur', onLeave);
		document.addEventListener('visibilitychange', onVisibility);
		stage.addEventListener('gesturestart', onGestureStart, { passive: false });
		stage.addEventListener('gesturechange', onGestureChange, { passive: false });
		return () => {
			stage.removeEventListener('gesturestart', onGestureStart);
			stage.removeEventListener('gesturechange', onGestureChange);
			document.documentElement.style.overflow = '';
			window.removeEventListener('resize', onResize);
			window.removeEventListener('keydown', onKey);
			window.removeEventListener('blur', onLeave);
			document.removeEventListener('visibilitychange', onVisibility);
		};
	});

	// ---- pointer gestures -------------------------------------------------
	const pointers = new Map<number, { x: number; y: number }>();
	let axis: 'x' | 'y' | 'pan' | 'pinch' | null = null;
	let start = { x: 0, y: 0, t: 0, tx: 0, ty: 0, scale: 1, dist: 1, cx: 0, cy: 0 };
	let lastTap = 0;
	// The grid opens a photo on a click (desktop: on the selected one): a click right after it, landing
	// here, is not a tap.
	const openedAt = performance.now();
	let tapTimer: ReturnType<typeof setTimeout> | undefined;

	// Live Photo: a single press held 300 ms without moving (and not zoomed) plays the motion until
	// release. While it plays, moves don't page; another finger ends it (and starts afresh); the release doesn't
	// toggle the chrome. `livePlaying` is also set by hovering the LIVE badge (LiveOverlay).
	let livePlaying = $state(false);
	let holding = false;
	let holdTimer: ReturnType<typeof setTimeout> | undefined;

	function stopLive() {
		clearTimeout(holdTimer);
		holdTimer = undefined;
		holding = false;
		livePlaying = false;
	}

	function dist() {
		const [a, b] = [...pointers.values()];
		return Math.hypot(a.x - b.x, a.y - b.y);
	}
	function center() {
		const [a, b] = [...pointers.values()];
		return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
	}

	function setView(v: View) {
		({ scale, tx, ty } = v);
	}
	function clampPan() {
		setView(clampPanTo({ scale, tx, ty }, fittedRect(), vw, vh));
	}

	/** Zoom to `next` keeping the screen point (px, py) fixed. */
	function zoomAt(next: number, px: number, py: number) {
		if (isVideo) return;
		setView(zoomAround({ scale, tx, ty }, next, px, py, fittedRect(), vw, vh));
	}

	function onPointerDown(e: PointerEvent) {
		if ((e.target as HTMLElement).closest('button, a, input, .info, .video-controls')) return;
		if (isVideo && pointers.size > 0) return; // videos don't zoom: a second finger is ignored
		if (holding) {
			// The holding pointer is still down (or its pointerup was lost, e.g. the app was backgrounded
			// mid-hold): a new pointer ends the hold and starts afresh, so the stage can never wedge.
			stopLive();
			pointers.clear();
			axis = null;
		}
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
		if (pointers.size === 2) {
			clearTimeout(holdTimer);
			holdTimer = undefined;
			holding = false;
			axis = 'pinch';
			const c = center();
			start = { ...start, scale, dist: dist(), cx: c.x, cy: c.y, tx, ty };
		} else if (pointers.size === 1) {
			axis = null;
			start = { ...start, x: e.clientX, y: e.clientY, t: performance.now(), tx, ty };
			if ((asset?.live || asset?.st) && !isVideo && scale === 1 && e.button === 0) {
				clearTimeout(holdTimer);
				holdTimer = setTimeout(() => {
					holdTimer = undefined;
					// A move (axis set at 8 px), a second finger or a zoom cancels the hold.
					if (pointers.size !== 1 || axis || scale !== 1) return;
					holding = true;
					livePlaying = true;
					// A tap just before the hold must not toggle the chrome (and hide the LIVE badge) mid-play.
					clearTimeout(tapTimer);
					tapTimer = undefined;
					lastTap = 0;
				}, 300);
			}
		}
	}

	function onPointerMove(e: PointerEvent) {
		if (!pointers.has(e.pointerId)) return;
		pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
		if (holding && livePlaying) return; // holding plays; it never pages or closes
		if (axis === 'pinch' && pointers.size === 2) {
			setView(pinch(start, center(), dist(), fittedRect(), vw, vh));
			return;
		}
		const mx = e.clientX - start.x;
		const my = e.clientY - start.y;
		if (!axis) {
			if (Math.hypot(mx, my) < 8) return;
			clearTimeout(holdTimer);
			holdTimer = undefined;
			axis = scale > 1 ? 'pan' : Math.abs(mx) > Math.abs(my) ? 'x' : 'y';
		}
		if (axis === 'pan') {
			tx = start.tx + mx;
			ty = start.ty + my;
			clampPan();
		} else if (axis === 'x') {
			const atEdge = (index === 0 && mx > 0) || (index === ids.length - 1 && mx < 0);
			dx = atEdge ? mx / 3 : mx;
		} else if (axis === 'y') {
			if (infoOpen && narrow()) {
				// with the sheet up, a vertical drag on the photo moves the sheet, not the viewer
				sheetDragging = true;
				sheetY = Math.max(0, my);
			} else dy = my;
		}
	}

	function onPointerUp(e: PointerEvent) {
		if (!pointers.has(e.pointerId)) return;
		pointers.delete(e.pointerId);
		clearTimeout(holdTimer);
		holdTimer = undefined;
		if (holding) {
			// Release ends the motion. A hold is ≥ 300 ms, so it never counts as a tap below.
			const played = livePlaying;
			holding = false;
			livePlaying = false;
			if (played) {
				axis = null;
				return;
			}
		}
		if (axis === 'pinch') {
			if (pointers.size === 0) {
				axis = null;
				if (scale < 1.05) animateTo(resetZoom);
			}
			return;
		}
		const elapsed = performance.now() - start.t;
		if (axis === 'x') {
			const v = dx / Math.max(1, elapsed);
			if (dx < -vw * 0.2 || v < -0.5) go(1, true);
			else if (dx > vw * 0.2 || v > 0.5) go(-1, true);
			else animateTo(() => (dx = 0));
		} else if (axis === 'y') {
			const v = (infoOpen && narrow() ? sheetY : dy) / Math.max(1, elapsed);
			if (infoOpen && narrow()) {
				sheetDragging = false;
				if (sheetY > 90 || v > 0.5) closeSheet();
				else sheetY = 0;
			} else if (dy < -60 || v < -0.4) {
				// swipe up: info
				infoOpen = true;
				animateTo(() => (dy = 0));
			} else if (dy > 120 || v > 0.6) close();
			else animateTo(() => (dy = 0));
		} else if (!axis && elapsed < 300) {
			const now = performance.now();
			if (now - openedAt < 500) {
				/* the rest of the double-click that opened the viewer */
			} else if (isVideo) chrome = !chrome;
			else if (now - lastTap < 300) {
				clearTimeout(tapTimer);
				lastTap = 0;
				animateTo(() => (scale > 1 ? resetZoom() : zoomAt(2.5, e.clientX, e.clientY)));
			} else {
				lastTap = now;
				tapTimer = setTimeout(() => (chrome = !chrome), 300);
			}
		}
		axis = null;
	}

	/** The system took the gesture: snap back, never navigate. */
	function onPointerCancel(e: PointerEvent) {
		pointers.delete(e.pointerId);
		if (holdTimer || holding) stopLive();
		axis = null;
		sheetDragging = false;
		sheetY = 0;
		animateTo(() => {
			dx = 0;
			dy = 0;
		});
	}

	function onWheel(e: WheelEvent) {
		e.stopPropagation();
		if (e.ctrlKey) {
			e.preventDefault();
			zoomAt(scale * Math.exp(-e.deltaY / 100), e.clientX, e.clientY);
		} else if (scale > 1) {
			e.preventDefault();
			tx -= e.deltaX;
			ty -= e.deltaY;
			clampPan();
		}
	}

	/** One-line gesture state for the debug overlay. */
	const debugState = () => {
		// What is actually drawn: the zoomed frame's on-screen width vs the viewport, and the images' state.
		const frame = stage?.querySelector<HTMLElement>('.slide.current .frame');
		const r = frame?.getBoundingClientRect();
		const imgs = [...(frame?.querySelectorAll<HTMLImageElement>('img') ?? [])]
			.map((i) => `${i.classList.contains('low') ? 'low' : i.src.includes('/original') ? 'orig' : 'prev'}:${i.complete ? i.naturalWidth + 'x' + i.naturalHeight : 'loading'}`)
			.join(' ');
		return `ptrs=${pointers.size}[${[...pointers.keys()].join(',')}] axis=${axis ?? '-'} scale=${scale.toFixed(2)}${animating ? ' ANIM' : ''}${fullRes ? ' FULL' : ''}${chrome ? '' : ' nochrome'}${infoOpen ? ' info' : ''} drawn=${r ? (r.width / vw).toFixed(2) : '?'}× ${imgs}`;
	};

	// Safari trackpad pinch
	let gestureStart = 1;
	function onGestureStart(e: Event) {
		e.preventDefault();
		e.stopPropagation();
		gestureStart = scale;
	}
	function onGestureChange(e: Event) {
		e.preventDefault();
		e.stopPropagation();
		// On iPhone the same pinch also arrives as two touch pointers, which zoom around the fingers.
		if (pointers.size >= 2) return;
		const g = e as unknown as { scale: number; clientX: number; clientY: number };
		zoomAt(gestureStart * g.scale, g.clientX ?? vw / 2, g.clientY ?? vh / 2);
	}

	const slides = $derived(
		[-1, 0, 1]
			.map((o) => ({ o, id: ids[index + o] }))
			.filter((s): s is { o: number; id: string } => !!s.id)
	);

</script>

<div
	class="viewer"
	class:chrome
	class:info-open={infoOpen}
	style="--dismiss: {dismissProgress}"
	role="dialog"
	aria-modal="true"
	aria-label="Photo viewer"
	{@attach focusTrap}
>
	<div class="backdrop" style="opacity: {closing ? 0 : 1 - dismissProgress}"></div>

	<div
		class="stage"
		bind:this={stage}
		role="presentation"
		onpointerdown={onPointerDown}
		onpointermove={onPointerMove}
		onpointerup={onPointerUp}
		onpointercancel={onPointerCancel}
		oncontextmenu={(e) => {
			if (holding || holdTimer) e.preventDefault(); // a long press on the photo plays a Live Photo
		}}
		onwheel={onWheel}
	>
		{#each slides as s (s.id)}
			{@const a = app.lookup(s.id)}
			{#if a}
				<div
					class="slide"
					class:current={s.o === 0}
					class:animating
					class:moving
					style="transform: translate({s.o * pitch + dx}px, {s.o === 0 ? (dy < 0 ? dy * 0.35 : dy) : 0}px) scale({s.o === 0
						? 1 - dismissProgress * 0.3
						: 1})"
				>
					<div
						class="frame"
						style={s.o === 0 ? `transform: translate(${tx}px, ${ty}px) scale(${scale})${turnTransform(a)}` : ''}
						class:animating
						class:turning={s.o === 0 && (pendingTurns.get(a.id) ?? 0) !== 0}
					>
						{#if !ready.has(a.id)}
							<img class="low" src={thumbUrl(a.id, a.ev, app.fmt)} alt="" draggable="false" />
						{/if}
						<img
							class="high"
							src={previewUrl(a.id, a.ev, app.fmt)}
							alt={a.name}
							draggable="false"
							onload={(e) => {
								const img = e.currentTarget as HTMLImageElement;
								dims = new Map(dims).set(`${a.id}/${a.ev}`, { w: img.naturalWidth, h: img.naturalHeight });
								// Decode before hiding the placeholder: the neighbouring slides (±1) are decoded
								// while off-screen, so swiping to them paints at once (Safari and desktop alike).
								img.decode()
									.catch(() => {})
									.finally(() => {
										ready = new Set(ready).add(a.id);
										// the old picture leaves once the new one has been painted (two frames later)
										if (ghost?.id === a.id && img.src.endsWith(previewUrl(a.id, a.ev, app.fmt))) {
											const g = ghost;
											requestAnimationFrame(() => requestAnimationFrame(() => ghost === g && (ghost = null)));
										}
									});
							}}
						/>
						{#if s.o === 0 && fullSrc}
							<img class="high" src={fullSrc} alt="" draggable="false" decoding="async" />
						{/if}
						{#if s.o === 0 && a.dur != null}
							<VideoPlayer
								bind:this={player}
								asset={a}
								active={!closing}
								onDownload={() => (exporting = true)}
								trim={trimming ? [trimStart, trimEnd] : (a.tr ?? null)}
								editing={trimming}
							/>
						{/if}
						{#if s.o === 0 && (a.live || a.st) && a.dur == null}
							<LiveOverlay
								asset={a}
								active={!closing}
								zoomed={scale > 1}
								still={dims.get(`${a.id}/${a.ev}`)}
								bind:playing={livePlaying}
								off={a.st ?? false}
								onToggle={!trash ? toggleStill : undefined}
							/>
						{/if}
					</div>
					{#if s.o === 0 && ghost?.id === a.id}
						<div class="frame ghost" style={ghost.style}>
							<img class="high" src={ghost.src} alt="" draggable="false" />
						</div>
					{/if}
				</div>
			{/if}
		{/each}
	</div>

	<header class="bar top">
		<button class="icon-btn" onclick={close} aria-label="Close"><Icon name="back" /></button>
		{#if asset && !isVideo}
			<!-- Desktop: zoom slider (logarithmic, 1×–6×) like Photos on the Mac -->
			<div class="zoom-ctl">
				<button onclick={() => animateTo(() => zoomAt(scale / 1.5, vw / 2, vh / 2))} disabled={scale <= 1}
					aria-label="Zoom out" title="Zoom out">−</button>
				<input type="range" min="0" max="1000" aria-label="Zoom"
					value={Math.round((Math.log(scale) / Math.log(6)) * 1000)}
					oninput={(e) => zoomAt(6 ** (Number((e.currentTarget as HTMLInputElement).value) / 1000), vw / 2, vh / 2)} />
				<button onclick={() => animateTo(() => zoomAt(scale * 1.5, vw / 2, vh / 2))} disabled={scale >= 6}
					aria-label="Zoom in" title="Zoom in">+</button>
			</div>
		{/if}
		<div class="title">
			{#if asset}
				<div class="date">{captureLabel(asset.t, asset.tz)}</div>
				<div class="sub muted">
					{index + 1} of {ids.length}{#if trashItem?.virtual} · hidden (its file is untouched){:else if trashItem} · upload (can be deleted from disk){/if}
				</div>
			{/if}
		</div>
		{#if trash}
			<button class="icon-btn info-btn" class:on={infoOpen} onclick={() => (infoOpen = !infoOpen)} aria-label="Info"
				><Icon name="info" /></button
			>
			{#if net.online}
				{#if app.local && asset}
					<button class="icon-btn" onclick={() => reveal({ asset: asset.id })} title="Reveal in Finder" aria-label="Reveal in Finder"
						><Icon name="finder" /></button>
				{/if}
				<button class="btn" onclick={() => asset && mayChange([asset.id]) && leave((id) => restoreFromTrash([id]))}>Restore</button>
				{#if trashItem && !trashItem.virtual}
					<button class="icon-btn danger" onclick={deletePermanently} title="Delete permanently" aria-label="Delete permanently"
						><Icon name="trash" /></button>
				{/if}
			{/if}
		{:else}
		<button class="icon-btn heart" class:filled={asset?.fav} onclick={toggleFavorite}
			aria-label={asset?.fav ? 'Unfavourite' : 'Favourite'} aria-pressed={asset?.fav ?? false}><Icon name="heart" /></button>
		<button class="icon-btn info-btn" class:on={infoOpen} onclick={() => (infoOpen = !infoOpen)} aria-label="Info"
			><Icon name="info" /></button
		>
		<button class="icon-btn" class:on={asset?.arc} onclick={toggleArchive} title={asset?.arc ? 'Unarchive (A)' : 'Archive (A)'}
			aria-label={asset?.arc ? 'Unarchive' : 'Archive'} aria-pressed={asset?.arc ?? false}><Icon name="archive" /></button>
		{#if net.online && isVideo && !asset?.live}
			<button class="icon-btn" class:on={trimming} onclick={() => (trimming ? (trimming = false) : openTrim())} title="Trim"
				aria-label="Trim"><Icon name="trim" /></button>
		{/if}
		<button class="icon-btn rot" class:busy={changing} onclick={() => rotate(false)} disabled={trimming} title="Rotate left (L)"
			aria-label="Rotate left"><Icon name="rotate" /></button>
		<button class="icon-btn rot right" class:busy={changing} onclick={() => rotate(true)} disabled={trimming} title="Rotate right (R)"
			aria-label="Rotate right"><span class="mirror"><Icon name="rotate" /></span></button>
		{#if net.online}
			{#if !isVideo}
				<button class="icon-btn" onclick={openEditor} disabled={!canEdit}
					title={canEdit ? 'Edit (E)' : "Editing needs WebGPU, which this browser doesn't offer"}
					aria-label="Edit"><Icon name="edit" /></button>
			{/if}
			{#if app.local && asset}
				<button class="icon-btn" onclick={() => reveal({ asset: asset.id })} title="Reveal in Finder" aria-label="Reveal in Finder"
					><Icon name="finder" /></button>
			{/if}
			<button class="icon-btn" onclick={() => (exporting = true)} title="Download / share" aria-label="Download"><Icon name="download" /></button>
		{/if}
		{#if asset}
			<button class="icon-btn" onclick={() => removeUpload()} title="Delete" aria-label="Delete"><Icon name="trash" /></button>
		{/if}
		{/if}
	</header>

	{#if fullStatus}
		<div class="full-status" role="status" aria-live="polite">
			<span class="spin"></span>
			{#if fullStatus.phase === 'fetching'}
				Full resolution · the Mac is getting it from {fullStatus.remote ?? 'the remote'}…
			{:else if fullStatus.phase === 'decoding'}
				Full resolution · decoding…
			{:else if fullStatus.total}
				Full resolution · {formatBytes(fullStatus.received)} of {formatBytes(fullStatus.total)}
			{:else}
				Loading full resolution…
			{/if}
		</div>
	{/if}

	{#if ids.length > 1}
		<button class="nav prev" onclick={() => go(-1)} disabled={index === 0} aria-label="Previous"
			><Icon name="left" size={28} /></button
		>
		<button class="nav next" onclick={() => go(1)} disabled={index === ids.length - 1} aria-label="Next"
			><Icon name="right" size={28} /></button
		>
	{/if}

	{#if editing && asset}
		<Editor {asset} onClose={() => (editing = false)} />
	{/if}
	{#if trimming && asset && isVideo}
		<TrimBar
			{asset}
			bind:start={trimStart}
			bind:end={trimEnd}
			busy={trimBusy}
			onSeek={(t) => player?.seekTo(t)}
			onSave={() => trimCall(() => api.setTrim(asset.id, trimStart, trimEnd))}
			onSaveNew={() =>
				trimCall(
					() => api.trimCopy(asset.id, trimStart, trimEnd),
					(a) => alert(`Saved as a new video in Uploads (${a.name}).`)
				)}
			onRevert={() => trimCall(() => api.revertTrim(asset.id))}
			onCancel={() => (trimming = false)}
		/>
	{/if}

	{#if adjustingDate && asset}
		<AdjustDateSheet ids={[asset.id]} onClose={() => (adjustingDate = false)} />
	{/if}

	{#if exporting && asset}
		<ExportSheet {asset} onClose={() => (exporting = false)} />
	{/if}

	{#if infoOpen && asset}
		<InfoPanel
			{asset}
			bind:detail
			{detailFrom}
			{trash}
			bind:sheetY
			bind:sheetDragging
			bind:sheetEl
			onClose={closeSheet}
			onAdjustDate={() => (adjustingDate = true)}
			onToggleStill={toggleStill}
		/>
	{/if}
	{#if gestureDebug.enabled}<GestureDebug snapshot={debugState} />{/if}
</div>

<style>
	.viewer {
		position: fixed;
		inset: 0;
		z-index: 100;
		touch-action: none;
		overscroll-behavior: contain;
		-webkit-user-select: none;
		user-select: none;
	}
	.backdrop {
		position: absolute;
		inset: 0;
		background: black;
		transition: background 0.25s;
	}
	.viewer.chrome .backdrop {
		background: var(--bg);
	}
	.stage {
		position: absolute;
		inset: 0;
		overflow: hidden;
		/* No iOS long-press callout on the photo (press and hold plays a Live Photo). */
		-webkit-touch-callout: none;
	}
	.slide {
		position: absolute;
		inset: 0;
	}
	.slide.moving {
		will-change: transform;
	}
	.frame {
		position: absolute;
		inset: 0;
		transform-origin: center;
	}
	.animating {
		transition: transform 0.26s cubic-bezier(0.2, 0.8, 0.2, 1);
	}
	.frame img {
		position: absolute;
		inset: 0;
		width: 100%;
		height: 100%;
		object-fit: contain;
		-webkit-user-drag: none;
	}
	.frame img.low {
		filter: blur(6px);
	}
	.bar {
		position: absolute;
		left: 0;
		right: 0;
		display: flex;
		align-items: center;
		gap: 4px;
		padding: calc(env(safe-area-inset-top) + 6px) 8px 6px;
		background: var(--bg-bar);
		backdrop-filter: saturate(180%) blur(20px);
		-webkit-backdrop-filter: saturate(180%) blur(20px);
		transition: opacity 0.2s;
		opacity: calc(1 - var(--dismiss) * 3);
	}
	.viewer:not(.chrome) .bar,
	.viewer:not(.chrome) .nav,
	.viewer:not(.chrome) :global(.video-controls),
	.viewer:not(.chrome) :global(.live-badge) {
		opacity: 0;
		pointer-events: none;
	}
	.top {
		top: 0;
	}
	.title {
		flex: 1;
		text-align: center;
		min-width: 0;
	}
	.date {
		font-weight: 600;
		font-size: 14px;
		white-space: nowrap;
		overflow: hidden;
		text-overflow: ellipsis;
	}
	.sub {
		font-size: 12px;
	}
	.heart.filled :global(path) {
		fill: currentColor;
	}
	/* the rotate icon points counter-clockwise; mirrored it points clockwise */
	.mirror {
		display: inline-flex;
		transform: scaleX(-1);
	}
	.frame.ghost {
		pointer-events: none;
	}
	/* turning ahead of the server; the new rendition replaces it without animating back */
	.frame.turning {
		transition: transform 0.22s ease-out;
	}
	.rot.busy {
		opacity: 0.5;
	}
	/* a phone: rotate left and right instead of Info (swiping the photo up shows its info there) */
	@media (max-width: 480px) {
		.info-btn {
			display: none;
		}
	}
	.icon-btn.on {
		background: rgba(10, 132, 255, 0.15);
	}
	.nav {
		display: none;
	}
	.zoom-ctl {
		display: none;
	}
	@media (hover: hover) and (min-width: 768px) {
		.zoom-ctl {
			display: flex;
			align-items: center;
			gap: 2px;
			height: 30px;
			padding: 0 6px;
			margin-left: 4px;
			border-radius: 999px;
			background: rgba(127, 127, 127, 0.14);
		}
		.zoom-ctl button {
			border: none;
			background: none;
			color: var(--fg-secondary);
			font-size: 17px;
			width: 22px;
			height: 26px;
			padding: 0;
			cursor: pointer;
			border-radius: 50%;
		}
		.zoom-ctl button:disabled {
			opacity: 0.35;
			cursor: default;
		}
		.zoom-ctl input {
			width: 110px;
			accent-color: var(--fg-secondary);
		}
	}
	.full-status {
		position: absolute;
		z-index: 5;
		left: 12px;
		bottom: calc(env(safe-area-inset-bottom) + 12px);
		display: flex;
		align-items: center;
		gap: 7px;
		padding: 5px 10px;
		border-radius: 999px;
		background: rgb(0 0 0 / 0.55);
		color: #fff;
		font-size: 12px;
		pointer-events: none;
		-webkit-backdrop-filter: blur(10px);
		backdrop-filter: blur(10px);
		animation: full-in 0.2s 0.3s both; /* quick loads never flash it */
	}
	.full-status .spin {
		width: 10px;
		height: 10px;
		border: 1.5px solid rgb(255 255 255 / 0.35);
		border-top-color: #fff;
		border-radius: 50%;
		animation: full-spin 0.8s linear infinite;
	}
	@keyframes full-spin {
		to {
			transform: rotate(360deg);
		}
	}
	@keyframes full-in {
		from {
			opacity: 0;
		}
	}
	@media (hover: hover) and (min-width: 768px) {
		.nav {
			display: flex;
			position: absolute;
			top: 50%;
			transform: translateY(-50%);
			border: none;
			border-radius: 50%;
			width: 44px;
			height: 44px;
			align-items: center;
			justify-content: center;
			background: var(--bg-bar);
			cursor: pointer;
			opacity: 0;
			transition: opacity 0.2s;
		}
		/* Shown on hover, but not in immersive mode (controls hidden). */
		.viewer.chrome:hover .nav:not(:disabled) {
			opacity: 1;
		}
		.prev {
			left: 16px;
		}
		.next {
			right: 16px;
		}
		.viewer.info-open .next {
			right: 356px;
		}
	}
</style>

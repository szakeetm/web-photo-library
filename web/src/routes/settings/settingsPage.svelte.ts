// What the Settings page's sections share: the server's settings, the running and recent jobs (polled
// while the page is open), the message line, and the folder pickers the page itself shows (also used
// by the welcome box). Each section keeps the rest of its own state.
import { api, type Job, type JobKind, type Settings } from '#lib/api.ts';
import { app } from '#lib/state.svelte.ts';
import { net } from '#lib/net.svelte.ts';
import { repeat } from '#lib/repeat.ts';

const jobNames: Record<string, string> = {
	'detect-changes': 'Refresh all sources',
	reindex: 'Re-read dates and places',
	'rebuild-caches': 'Rebuild thumbnails and previews',
	'purge-missing': 'Purge missing',
	'import-takeout-albums': 'Import Takeout albums',
	faces: 'Find faces',
	recluster: 'Regroup faces',
	objects: 'Analyse photos',
	'live-analysis': 'Sort Live Photos'
};

const phaseNames: Record<string, string> = {
	scan: 'Scanning library',
	metadata: 'Reading metadata',
	thumbnails: 'Generating thumbnails',
	previews: 'Generating previews',
	images: 'Generating thumbnails and previews',
	faces: 'Looking for faces',
	analyse: 'Analysing photos',
	live: 'Sorting Live Photos',
	remote: 'Fetching from remote sources'
};

export type Picker = 'data' | 'uploads' | 'photos' | 'folder';

export class SettingsPage {
	settings = $state<Settings | null>(null);
	/** The running job, else the next one waiting. */
	current = $state<Job | null>(null);
	recent = $state<Job[]>([]);
	message = $state<{ text: string; error?: boolean } | null>(null);
	/** The folder picker the page shows. */
	picker = $state<Picker | null>(null);
	/** The data location is being moved. */
	moving = $state(false);

	private wasRunning = false;
	private lastFinished = -1;
	private lastSeenJob = 0;

	/** Shows an error in the message line. */
	fail(e: unknown) {
		this.message = { text: e instanceof Error ? e.message : String(e), error: true };
	}

	/** Runs a change, showing its error in the message line. */
	async attempt(work: () => Promise<unknown>) {
		try {
			await work();
		} catch (e) {
			this.fail(e);
		}
	}

	async loadSettings() {
		this.settings = await api.settings();
	}

	/** The jobs, now; a job that just finished refreshes the settings (and the catalog after a scan). */
	async poll() {
		if (!net.online) return;
		try {
			const j = await api.jobs();
			// the page opened while the server was unreachable: its settings come once it answers
			if (!this.settings) await this.loadSettings().catch(() => {});
			this.current = j.current ?? j.recent.find((r) => r.state === 'queued') ?? null;
			this.recent = j.recent;
			const running = !!this.current;
			// a job that just finished (others may follow it, like the analysis after a scan): its
			// photos and the sources' counts are shown now, not when the whole chain is done
			const finished = j.recent.find((r) => r.state === 'done' || r.state === 'failed' || r.state === 'cancelled');
			if (finished && finished.id !== this.lastFinished) {
				if (this.lastFinished !== -1 && running) {
					if (finished.kind === 'detect-changes' || finished.kind === 'reindex') await app.reload();
					await this.loadSettings();
				}
				this.lastFinished = finished.id;
			}
			if (this.wasRunning && !running) {
				await app.reload();
				await this.loadSettings();
				// Surface the outcome of the job that just finished.
				const last = j.recent[0];
				if (last && last.id !== this.lastSeenJob) {
					this.lastSeenJob = last.id;
					if (last.state === 'failed') this.message = { text: last.error ?? 'Job failed', error: true };
					else if (last.state === 'done' && last.message) {
						const [summary, ...problems] = last.message.split('\n');
						this.message = {
							text: problems.length ? `${summary}. ${problems.length} problem(s) — see Recent jobs.` : summary,
							error: problems.length > 0
						};
					}
				}
			}
			this.wasRunning = running;
		} catch {
			/* server restarting */
		}
	}

	/** Polls the jobs once a second, one request at a time (on a slow link the next waits for the last). */
	startPolling(): () => void {
		return repeat(() => this.poll(), 1000, { now: true });
	}

	async start(kind: JobKind) {
		if (
			kind === 'purge-missing' &&
			!confirm(
				'Permanently forget photos whose files are no longer found?\n\nTheir favourites, descriptions and (later) edits, albums and faces are deleted. This cannot be undone.'
			)
		)
			return;
		try {
			await api.startJob(kind);
			this.wasRunning = true;
			this.poll();
		} catch (e) {
			this.fail(e);
		}
	}

	async stopJob(id: number) {
		await this.attempt(() => api.cancelJob(id));
	}

	/** A scan of this source (or of every source, `*`) is waiting or running. */
	scanQueued(root: string) {
		const scans = [this.current, ...this.recent].filter((j) => j && (j.state === 'running' || j.state === 'queued'));
		return scans.some(
			(j) => j!.kind === 'reindex' || j!.kind === 'rebuild-caches' || (j!.kind === 'detect-changes' && (!j!.target || j!.target === root))
		);
	}

	async refreshSource(root: string) {
		try {
			await api.refreshSource(root);
			this.wasRunning = true;
			this.poll();
		} catch (e) {
			this.fail(e);
		}
	}

	/** A source's name by its root, for "Refresh <source>". */
	sourceTitle(root: string): string {
		const s = this.settings;
		if (root === 'uploads') return 'Uploads';
		if (root === 'library') return s?.libraryPath?.split('/').filter(Boolean).pop() ?? 'library folder';
		return (
			s?.localFolders.find((f) => f.root === root)?.title ??
			s?.photosLibraries.find((l) => l.root === root)?.title ??
			s?.remoteSources.find((r) => r.root === root)?.title ??
			root
		);
	}

	/** A job's name: a Refresh says which source. */
	jobName(j: Job) {
		return j.kind === 'detect-changes' && j.target ? `Refresh ${this.sourceTitle(j.target)}` : (jobNames[j.kind] ?? j.kind);
	}

	/** A job's phase in words; a source's scan names the source ("remote:remote-2" → Fetching from Chicago to Seattle). */
	phaseLabel(phase: string | null) {
		const [kind, root] = (phase ?? '').split(':');
		if (root) {
			const src = [...(this.settings?.remoteSources ?? []), ...(this.settings?.photosLibraries ?? [])].find((s) => s.root === root);
			return `${kind === 'photos' ? 'Scanning' : 'Fetching from'} ${src?.title ?? 'a source'}`;
		}
		return phaseNames[kind] ?? phase ?? '';
	}

	/** Why removing or relocating a source has to wait. */
	busyTitle = $derived.by(() => {
		const c = this.current;
		if (!c) return undefined;
		return c.kind === 'faces' || c.kind === 'objects' || c.kind === 'live-analysis'
			? `Wait for ${this.jobName(c)} to finish, or turn it off in Photo analysis.`
			: `Wait for ${this.jobName(c)} to finish (see Server → Activity).`;
	});

	hasSources = $derived(
		!!this.settings?.libraryPath ||
			!!this.settings?.uploadsPath ||
			(this.settings?.localFolders.length ?? 0) > 0 ||
			(this.settings?.remoteSources.length ?? 0) > 0 ||
			(this.settings?.photosLibraries.length ?? 0) > 0
	);

	// ---- what the page's folder pickers do

	async addLocalFolder(path: string) {
		this.picker = null;
		try {
			this.settings = await api.addLocalFolder(path);
			this.message = { text: `${path.split('/').pop()} added. Scanning…` };
			app.libraryConfigured = true;
			this.poll();
		} catch (e) {
			this.fail(e);
		}
	}

	async addPhotosLibrary(path: string) {
		this.picker = null;
		try {
			this.settings = await api.addPhotosLibrary(path);
			this.message = { text: `${path.split('/').pop()} added. Scanning…` };
			app.libraryConfigured = true;
			this.poll();
		} catch (e) {
			this.fail(e);
		}
	}

	async setUploads(path: string) {
		this.picker = null;
		try {
			this.settings = await api.saveSettings({ uploadsPath: path });
			this.message = { text: `Uploads will be saved in ${path}. Scanning…` };
			app.libraryConfigured = true;
			await this.start('detect-changes');
		} catch (e) {
			this.fail(e);
		}
	}

	async moveData(path: string) {
		this.picker = null;
		if (!confirm(`Move the database, caches and face model to\n${path}?\n\nThe server restarts afterwards.`)) return;
		this.moving = true;
		try {
			await api.moveData(path);
			this.message = { text: 'Moved. Waiting for the server to restart…' };
			await waitForServer(30);
			await this.loadSettings();
			await app.reload();
			this.message = { text: `Data location is now ${this.settings?.dataDir}` };
		} catch (e) {
			this.fail(e);
		} finally {
			this.moving = false;
		}
	}
}

/** Waits (up to `seconds`) for the server to answer again after a restart; false if it didn't. */
export async function waitForServer(seconds: number): Promise<boolean> {
	for (let i = 0; i < seconds; i++) {
		await new Promise<void>((r) => setTimeout(r, 1000));
		try {
			// a restarting server can accept the connection and never answer
			await api.health(AbortSignal.timeout(3000));
			return true;
		} catch {
			/* still restarting */
		}
	}
	return false;
}

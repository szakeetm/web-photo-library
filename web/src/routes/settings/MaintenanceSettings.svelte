<script lang="ts">
	// Settings → Maintenance: re-reading, rebuilding, purging, restarting the server.
	import { api, type JobKind } from '#lib/api.ts';
	import { app } from '#lib/state.svelte.ts';
	import { waitForServer, type SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	const hasSources = $derived(page.hasSources);
	const start = (kind: JobKind) => page.start(kind);

	let restartingServer = $state(false);
	async function restartServer() {
		if (
			!confirm(
				'Restart the server?\n\nEvery device loses the connection for a few seconds. Running jobs (scans, analysis, conversions) are interrupted and pick up again afterwards; downloads from remote sources in progress stop.'
			)
		)
			return;
		restartingServer = true;
		page.message = { text: 'Restarting the server…' };
		try {
			await api.restartServer();
			// wait for the old process to go, then for the new one to answer
			await new Promise<void>((r) => setTimeout(r, 1500));
			if (!(await waitForServer(60))) throw new Error("The server didn't come back within a minute. Check the server.");
			await page.loadSettings();
			await app.reload();
			page.message = { text: 'The server restarted.' };
		} catch (e) {
			page.fail(e);
		} finally {
			restartingServer = false;
		}
	}
</script>

<section>
	<h3>Maintenance</h3>
	<div class="row">
		<div class="label">
			<div>Re-read dates and places</div>
			<div class="muted small">Reads the dates, places and other details of every photo in every source again (after a fix in how they are read). Takes a while; files aren't fetched again.</div>
		</div>
		<button class="btn" disabled={!hasSources} onclick={() => start('reindex')}>Re-read</button>
	</div>
	<div class="row">
		<div class="label">
			<div>Rebuild thumbnails and previews</div>
			<div class="muted small">Makes every thumbnail and preview again, e.g. after they were damaged. Missing ones are made by Refresh anyway.</div>
		</div>
		<button class="btn" disabled={!hasSources} onclick={() => start('rebuild-caches')}>Rebuild</button>
	</div>
	<div class="row">
		<div class="label">
			<div>Purge missing</div>
			<div class="muted small">Permanently forgets photos whose files are gone (they are hidden everywhere already), with their thumbnails. Cannot be undone.</div>
		</div>
		<button class="btn danger" onclick={() => start('purge-missing')}>Purge</button>
	</div>
	<div class="row">
		<div class="label">
			<div>Restart server</div>
			<div class="muted small">
				Starts the server again, e.g. when it's stuck. Running jobs carry on afterwards.
			</div>
		</div>
		<button class="btn danger restart" disabled={restartingServer} onclick={restartServer}
			>{restartingServer ? 'Restarting…' : 'Restart'}</button
		>
	</div>
</section>

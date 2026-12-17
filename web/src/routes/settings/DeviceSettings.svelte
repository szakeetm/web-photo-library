<script lang="ts">
	// Settings → This device: what only this browser or app keeps (nothing on the server).
	import { app } from '#lib/state.svelte.ts';
	import { deleteFlow } from '#lib/deleteFlow.svelte.ts';
	import { livePrefetch } from '#lib/livePrefetch.svelte.ts';
	import DeviceStorage from '#lib/components/DeviceStorage.svelte';
	import RecentDownload from '#lib/components/RecentDownload.svelte';
	import { isIOS } from '#lib/download.ts';
	import { installedApp as installed, isAndroid, isFirefox, isSafari } from '#lib/platform.ts';
</script>

{#if app.serverLocal}
	<section>
		<h3>Local mode</h3>
		<div class="row">
			<div class="label">
				<div>Use local mode</div>
				<div class="muted small">
					This browser runs on the same computer as the server, so photos and videos are read straight from its disk:
					nothing is cached or downloaded for offline use here, videos play from the original file when the browser
					can, zooming loads full resolution right away, and photos and folders can be revealed in the Finder.
				</div>
				<div class="muted small">Turn it off to test the app as a remote device (phone, other computer) would see it.</div>
			</div>
			<label class="switch">
				<input type="checkbox" checked={!app.forceRemote} onchange={(e) => app.setForceRemote(!(e.currentTarget as HTMLInputElement).checked)} />
				<span>On</span>
			</label>
		</div>
	</section>
{/if}

<section>
	<h3>Deleting</h3>
	<div class="row">
		<div class="label">
			<div>Ask before deleting</div>
			<div class="muted small">
				Off: photos go to the Trash right away and an Undo button shows for a few seconds. Deleting uploads permanently always
				asks.
			</div>
		</div>
		<label class="switch">
			<input type="checkbox" checked={!deleteFlow.skip} onchange={(e) => deleteFlow.setSkip(!(e.target as HTMLInputElement).checked)} />
			<span>On</span>
		</label>
	</div>
</section>

<section>
	<h3>Live Photos</h3>
	<div class="row" class:unavailable={app.local}>
		<div class="label">
			<div>Load motion in advance</div>
			<div class="muted small">
				Download a Live Photo's motion as soon as the photo is open, so holding it plays at once. Otherwise it loads
				the first time the photo is held. Uses data on mobile networks. Loaded motion is kept in this device's storage.
			</div>
			{#if app.local}
				<div class="muted small">Not available in local mode: motion is read straight from this Mac's disk.</div>
			{/if}
		</div>
		<label class="switch">
			<input type="checkbox" disabled={app.local} checked={livePrefetch.on && !app.local} onchange={(e) => livePrefetch.set((e.target as HTMLInputElement).checked)} />
			<span>On</span>
		</label>
	</div>
</section>

{#if !app.local}
	<section>
		<h3>Offline</h3>
		<RecentDownload />
	</section>
{/if}

<section>
	<h3>Storage</h3>
	<DeviceStorage />
	<div class="row">
		<div class="label">
			{#if installed}
				<div>Installed as an app</div>
			{:else}
				<div>Install Photos as an app</div>
				<div class="muted small">
					{#if isIOS}In Safari, tap Share → <strong>Add to Home Screen</strong>. The app opens full screen and keeps its own storage.
					{:else if isSafari}In Safari, choose File → <strong>Add to Dock</strong> for an app window. (A plain Safari tab may lose cached data after 7 days unused.)
					{:else if isAndroid}In the browser menu, choose <strong>Add to Home screen</strong> or <strong>Install app</strong>.
					{:else if isFirefox}Firefox can't install web apps on a computer: it works in a tab, and photos saved on this device stay
						until you clear them. For an app window, open this page in Chrome or Edge.
					{:else}Click the <strong>Install</strong> button at the right end of the address bar, or find
						<strong>Install</strong> in the browser menu (Chrome: Cast, save and share; Edge: Apps). The app gets its own window,
						and a Start menu, Dock or launcher entry.{/if}
				</div>
			{/if}
		</div>
	</div>
</section>

<style>
	/* a setting that doesn't apply here (local mode): shown greyed out, with a line saying why */
	.unavailable {
		opacity: 0.5;
	}
	.unavailable .switch {
		cursor: default;
	}
</style>

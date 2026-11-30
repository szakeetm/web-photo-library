<script lang="ts">
	// Settings → Access: who may use the server through Tailscale.
	import { api } from '#lib/api.ts';
	import type { SettingsPage } from './settingsPage.svelte.ts';

	let { page }: { page: SettingsPage } = $props();
	let owner = $state('');
	// what the server has, when that changes (not on every reload of the settings: that would wipe what is typed)
	const saved = $derived(page.settings?.ownerLogin ?? '');
	$effect(() => {
		owner = saved;
	});
	async function saveOwner() {
		await page.attempt(async () => {
			page.settings = await api.saveSettings({ ownerLogin: owner.trim() });
			page.message = { text: 'Saved.' };
		});
	}
</script>

<section>
	<h3>Access</h3>
	<div class="row">
		<div class="label">
			<div>Owner Tailscale login</div>
			<div class="muted small">
				If set, other Tailscale users are refused. Empty: every device on your tailnet (shared ones included) gets in,
				except that browsing the server's folders then only works in a browser on the server itself.
			</div>
		</div>
	</div>
	<form
		class="row"
		onsubmit={(e) => {
			e.preventDefault();
			saveOwner();
		}}
	>
		<input class="text" placeholder="you@example.com" bind:value={owner} autocapitalize="off" spellcheck="false" />
		<button class="btn">Save</button>
	</form>
</section>

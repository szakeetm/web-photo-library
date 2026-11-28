// Whether the viewer downloads a Live Photo's motion clip as soon as the photo is shown (so holding it
// plays at once), rather than only on the first hold. A setting of this device, off by default (it uses
// data on mobile networks, and most browsers can't tell Wi-Fi from mobile data). Remembered in localStorage.

const KEY = 'livePrefetch';

class LivePrefetchSetting {
	on = $state(typeof localStorage !== 'undefined' && localStorage.getItem(KEY) === '1');

	set(on: boolean) {
		this.on = on;
		if (on) localStorage.setItem(KEY, '1');
		else localStorage.removeItem(KEY);
	}
}

export const livePrefetch = new LivePrefetchSetting();

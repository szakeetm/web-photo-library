// Whether the viewer downloads a Live Photo's motion clip as soon as the photo is shown (so holding it
// plays at once), rather than only on the first hold. A setting of this device: always, on Wi-Fi only,
// or never (clips load on demand). Remembered in localStorage.
//
// "Wi-Fi only" needs to know the connection type. Chrome on Android tells (Network Information API);
// Safari (iPhone, iPad, Mac) and Firefox don't. When it isn't known: a computer (mouse or trackpad) is
// taken to be on Wi-Fi or a cable, a phone or tablet (touch) to be on mobile data, to be safe. Data
// Saver (when the browser reports it) always counts as not Wi-Fi.

export type LivePrefetch = 'always' | 'wifi' | 'never';

const KEY = 'livePrefetch';

interface NetworkInformation {
	type?: string;
	saveData?: boolean;
}

function connection(): NetworkInformation | undefined {
	return typeof navigator !== 'undefined' ? (navigator as Navigator & { connection?: NetworkInformation }).connection : undefined;
}

/** What the browser says about the connection: 'wifi', 'cellular', or null when it can't tell. */
export function connectionKind(): 'wifi' | 'cellular' | null {
	const c = connection();
	if (c?.saveData) return 'cellular';
	switch (c?.type) {
		case 'wifi':
		case 'ethernet':
			return 'wifi';
		case 'cellular':
		case 'wimax':
		case 'bluetooth':
			return 'cellular';
		default:
			return null;
	}
}

/** The device is taken to be on Wi-Fi (or a cable): known, or guessed from the kind of device. */
export function onWifi(): boolean {
	const kind = connectionKind();
	if (kind) return kind === 'wifi';
	return typeof matchMedia !== 'undefined' && !matchMedia('(pointer: coarse)').matches;
}

class LivePrefetchSetting {
	mode = $state<LivePrefetch>(read());

	set(mode: LivePrefetch) {
		this.mode = mode;
		localStorage.setItem(KEY, mode);
	}

	/** Prefetch now (checked when a photo is shown, so a change of network counts at once). */
	allowed(): boolean {
		return this.mode === 'always' || (this.mode === 'wifi' && onWifi());
	}
}

function read(): LivePrefetch {
	const v = typeof localStorage !== 'undefined' ? localStorage.getItem(KEY) : null;
	return v === 'always' || v === 'never' ? v : 'wifi';
}

export const livePrefetch = new LivePrefetchSetting();

// "Turned still" / "Live again": a short label next to a Live Photo's badge after it was toggled.
// Kept here, not in the badge, because the badge is recreated when the photo's flags change.

const SHOW_MS = 2200;

class LiveNotice {
	/** The photo the label belongs to, and the label; null when none shows. */
	current = $state<{ id: string; text: string; n: number } | null>(null);
	#timer: ReturnType<typeof setTimeout> | undefined;
	#n = 0;

	show(id: string, still: boolean) {
		clearTimeout(this.#timer);
		this.current = { id, text: still ? 'Turned still' : 'Live again', n: ++this.#n };
		this.#timer = setTimeout(() => (this.current = null), SHOW_MS);
	}
}

export const liveNotice = new LiveNotice();

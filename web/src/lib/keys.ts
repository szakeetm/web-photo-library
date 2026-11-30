// Who a key press belongs to, for the page-wide shortcuts (viewer, grid, selection, action bar).

/** The key goes to a form control: a text field, slider (the video scrubber), select or editable
 *  text, or something inside one. With `escape`, Escape from an input still counts as the page's,
 *  so it closes what is open (the viewer) even while its scrubber has the focus. */
export function forField(e: KeyboardEvent, { escape = false } = {}): boolean {
	const field = (e.target as Element | null)?.closest?.('input, select, textarea, [contenteditable]:not([contenteditable=false])');
	if (!field) return false;
	return !(escape && e.key === 'Escape' && field instanceof HTMLInputElement);
}

/** A sheet or a question is open: its keys are its own. */
export function dialogOpen(): boolean {
	return !!document.querySelector('[role=dialog], [role=alertdialog]');
}

/** A question ("Delete this photo?") is open: for the viewer, itself a dialog. */
export function questionOpen(): boolean {
	return !!document.querySelector('[role=alertdialog]');
}

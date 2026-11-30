// Keeps the keyboard inside a dialog or sheet while it is open: Tab and Shift+Tab cycle through its
// controls instead of reaching the page behind it, focus moves into it when it opens and goes back to
// where it was when it closes. Dialogs inside dialogs (the export sheet over the viewer): the newest
// one has the keyboard.
//
//   <div role="dialog" aria-modal="true" {@attach focusTrap}>
//   <div role="dialog" aria-modal="true" {@attach modal(onClose)}>   (Escape closes it too)

const stack: HTMLElement[] = [];

const FOCUSABLE =
	'a[href], button:not([disabled]), input:not([disabled]):not([type="hidden"]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"]), [contenteditable="true"]';

/** The controls Tab can reach inside `root`, in order. */
export function focusables(root: HTMLElement): HTMLElement[] {
	return [...root.querySelectorAll<HTMLElement>(FOCUSABLE)].filter((el) => el.offsetParent !== null || el === document.activeElement);
}

/** `focusTrap`, and Escape calls `onEscape` (only for the topmost dialog: the one under it stays open). */
export function modal(onEscape: () => void) {
	return (node: HTMLElement) => trap(node, onEscape);
}

export function focusTrap(node: HTMLElement) {
	return trap(node);
}

function trap(node: HTMLElement, onEscape?: () => void) {
	const before = document.activeElement instanceof HTMLElement ? document.activeElement : null;
	stack.push(node);
	// The dialog itself takes focus (not its first button: Enter or Space must not press one by surprise).
	if (!node.hasAttribute('tabindex')) node.setAttribute('tabindex', '-1');
	queueMicrotask(() => {
		if (stack.at(-1) === node && !node.contains(document.activeElement)) node.focus({ preventScroll: true });
	});

	const onKey = (e: KeyboardEvent) => {
		if (stack.at(-1) !== node) return;
		if (e.key === 'Escape' && onEscape) {
			e.preventDefault();
			e.stopImmediatePropagation();
			onEscape();
			return;
		}
		if (e.key !== 'Tab') return;
		const list = focusables(node);
		if (!list.length) {
			e.preventDefault();
			node.focus({ preventScroll: true });
			return;
		}
		const first = list[0];
		const last = list[list.length - 1];
		const active = document.activeElement;
		if (e.shiftKey && (active === first || active === node || !node.contains(active))) {
			e.preventDefault();
			last.focus();
		} else if (!e.shiftKey && (active === last || !node.contains(active))) {
			e.preventDefault();
			first.focus();
		}
	};
	// focus that lands outside (a click on the page behind, a screen reader) is brought back
	const onFocusIn = (e: FocusEvent) => {
		if (stack.at(-1) !== node || !(e.target instanceof Node) || node.contains(e.target)) return;
		// a dialog opened on top of this one (rendered elsewhere) gets its own trap first
		if ((e.target as Element).closest?.('[aria-modal="true"]')) return;
		node.focus({ preventScroll: true });
	};
	document.addEventListener('keydown', onKey, true);
	document.addEventListener('focusin', onFocusIn);
	return () => {
		document.removeEventListener('keydown', onKey, true);
		document.removeEventListener('focusin', onFocusIn);
		const i = stack.lastIndexOf(node);
		if (i >= 0) stack.splice(i, 1);
		if (before?.isConnected) before.focus({ preventScroll: true });
	};
}

// Saving files from the app. In an iPhone/iPad Home Screen app a download (an <a download> link or
// a blob URL) replaces the whole app with iOS's file preview, which has no way back: the app has to
// be force-quit. Opening the URL in a new window doesn't help either (same-origin pages open inside
// the app). There, files go through the share sheet instead (Save Image/Video, Save to Files).

/** An iPhone or iPad. iPadOS reports itself as a Mac, and a touch screen doesn't tell them apart
 * (touchscreen Macs exist), but -webkit-touch-callout is only in iOS's WebKit. */
export const isIOS =
	typeof navigator !== 'undefined' &&
	(/iP(hone|ad|od)/.test(navigator.userAgent) ||
		(/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1 && CSS.supports('-webkit-touch-callout', 'none')));

/** Running as an iOS Home Screen app. Not a Mac "Add to Dock" web app: those set navigator.standalone
 * too, but download files normally. */
export const iosStandalone = isIOS && (navigator as Navigator & { standalone?: boolean }).standalone === true;

/** Downloads a file held in memory. Never call it in an iOS Home Screen app (see above). */
export function saveBlob(f: File) {
	const a = document.createElement('a');
	a.href = URL.createObjectURL(f);
	a.download = f.name;
	document.body.appendChild(a);
	a.click();
	a.remove();
	setTimeout(() => URL.revokeObjectURL(a.href), 10_000);
}

/** Downloads a URL (the server sends it as an attachment). Never in an iOS Home Screen app. */
export function downloadUrl(url: string, name = '') {
	const a = document.createElement('a');
	a.href = url;
	a.download = name;
	document.body.appendChild(a);
	a.click();
	a.remove();
}

/** The file name the server gave a download (Content-Disposition `filename*`), else `fallback`. */
export function responseFilename(res: Response, fallback: string): string {
	const m = /filename\*=UTF-8''([^;]+)/i.exec(res.headers.get('content-disposition') ?? '');
	return m ? decodeURIComponent(m[1]) : fallback;
}

/** Throws the server's error message for a failed response. */
export async function ensureOk(res: Response): Promise<Response> {
	if (!res.ok) throw new Error((await res.json().catch(() => null))?.error ?? `HTTP ${res.status}`);
	return res;
}

/** The response's body as a File named as the server says (`keepName`: named `fallback` anyway).
 *  `onBytes` hears the bytes received as they arrive; `beforeJoin` runs before the pieces are joined
 *  into one file (which blocks for a moment with a big video). */
export async function responseFile(
	res: Response,
	fallback: string,
	{ onBytes, keepName = false, beforeJoin }: { onBytes?: (received: number) => void; keepName?: boolean; beforeJoin?: () => Promise<void> } = {}
): Promise<File> {
	const type = res.headers.get('content-type')?.split(';')[0] ?? '';
	const name = keepName ? fallback : responseFilename(res, fallback);
	if (!res.body || !onBytes) {
		const blob = await res.blob();
		return new File([blob], name, { type: blob.type || type });
	}
	const chunks: Uint8Array[] = [];
	let received = 0;
	const reader = res.body.getReader();
	for (;;) {
		const { done, value } = await reader.read();
		if (done) break;
		chunks.push(value);
		received += value.byteLength;
		onBytes(received);
	}
	await beforeJoin?.();
	return new File(chunks as BlobPart[], name, { type });
}

// 8×8 grey HEIC, used to detect whether this browser can decode HEIC images.
const SAMPLE = 'data:image/heic;base64,AAAAJGZ0eXBoZWljAAAAAG1pZjFNaVBybWlhZk1pSEJoZWljAAABhm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAADnBpdG0AAAAAAAEAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABodmMxAAAAAOZpcHJwAAAAxWlwY28AAAATY29scm5jbHgAAgACAAaAAAAADGNsbGkAywBAAAAAFGlzcGUAAAAAAAAACAAAAAgAAAAJaXJvdAAAAAAQcGl4aQAAAAADCAgIAAAAcWh2Y0MBA3AAAACwAAAAAAAe8AD8/fj4AAALA6AAAQAXQAEMAf//A3AAAAMAsAAAAwAAAwAecCShAAEAI0IBAQNwAAADALAAAAMAAAMAHqAUIEHAmw7iHuRZVNwICBgCogABAAlEAcBhcshEU2QAAAAZaXBtYQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAboAAAAaAAAAAW1kYXQAAAAAAAAAKgAAABYoAa+iREgDcNcLlYkegD5hQcFQEpWA';

let cached: Promise<boolean> | undefined;

/** Whether to ask the server for HEIC. Only on Apple devices: elsewhere a browser that decodes HEIC
 *  at all borrows the system's decoder, and Windows' draws the tiles of a tiled HEIC (every preview
 *  is one, in 512-pixel tiles) with faint seams between them, a grid of lines over the photo. */
export function supportsHeic(): Promise<boolean> {
	if (!isApple()) return Promise.resolve(false);
	cached ??= new Promise((resolve) => {
		const img = new Image();
		img.onload = () => resolve(img.naturalWidth === 8);
		img.onerror = () => resolve(false);
		img.src = SAMPLE;
	});
	return cached;
}

function isApple(): boolean {
	if (typeof navigator === 'undefined') return false;
	const ua = navigator.userAgent;
	// iPadOS reports itself as a Mac; Macs and iOS devices are the ones that decode HEIC natively.
	return /Macintosh|iPhone|iPad|iPod/.test(ua);
}

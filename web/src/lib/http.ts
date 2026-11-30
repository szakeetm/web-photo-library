// Small helpers for reading the server's responses.

/** 502–504 without our version header: Tailscale reached the Mac but not the server (it isn't running). */
export function serverDown(res: Response): boolean {
	return res.status >= 502 && res.status <= 504 && !res.headers.get('X-API-Version');
}

/** Reads a response body to the end, telling `onBytes` the bytes received after each piece. */
export async function readBody(body: ReadableStream<Uint8Array>, onBytes: (received: number) => void): Promise<{ chunks: Uint8Array[]; received: number }> {
	const reader = body.getReader();
	const chunks: Uint8Array[] = [];
	let received = 0;
	for (;;) {
		const { done, value } = await reader.read();
		if (done) break;
		chunks.push(value);
		received += value.byteLength;
		onBytes(received);
	}
	return { chunks, received };
}

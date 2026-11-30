// Numbers shown to people, one way everywhere (decimal units, as the Finder and iOS show sizes).

/** "840 KB", "12.4 MB", "1.27 GB". */
export function formatBytes(n: number): string {
	if (n < 1e6) return `${Math.max(1, Math.round(n / 1e3))} KB`;
	if (n < 1e9) return `${(n / 1e6).toFixed(n < 1e8 ? 1 : 0)} MB`;
	if (n < 1e12) return `${(n / 1e9).toFixed(n < 1e11 ? 2 : 0)} GB`;
	return `${(n / 1e12).toFixed(2)} TB`;
}

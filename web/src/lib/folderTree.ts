// Folder totals over the whole tree: photos, size, videos and a cover, subfolders included.
import type { FolderNode } from './api';

export class FolderTree {
	/** Subfolders by parent id, by name. */
	readonly childrenOf = new Map<number, FolderNode[]>();
	constructor(folders: FolderNode[]) {
		for (const f of folders) if (f.parentId != null) this.childrenOf.set(f.parentId, [...(this.childrenOf.get(f.parentId) ?? []), f]);
		for (const l of this.childrenOf.values()) l.sort((a, b) => a.name.localeCompare(b.name));
	}
	private kids(f: FolderNode) {
		return this.childrenOf.get(f.id) ?? [];
	}
	/** Photos and videos. */
	total(f: FolderNode): number {
		return f.count + this.kids(f).reduce((n, c) => n + this.total(c), 0);
	}
	videos(f: FolderNode): number {
		return (f.videos ?? 0) + this.kids(f).reduce((n, c) => n + this.videos(c), 0);
	}
	/** Size on disk (unknown from a server that doesn't send it). */
	bytes(f: FolderNode): number | undefined {
		if (f.bytes == null) return undefined;
		return this.kids(f).reduce((n, c) => n + (this.bytes(c) ?? 0), f.bytes);
	}
	/** Its own cover, else the first subfolder's. */
	cover(f: FolderNode): string | null {
		if (f.coverId) return f.coverId;
		for (const c of this.kids(f)) {
			const id = this.cover(c);
			if (id) return id;
		}
		return null;
	}
}

// What's open in the desktop sidebar: the Filters, Albums and Folders groups, and the folders expanded in the
// Folders tree. Remembered on this device.
const KEY = 'sidebarTree';

interface Saved {
	filters: boolean;
	albums: boolean;
	folders: boolean;
	open: number[];
	/** expanded filter subgroups (e.g. "videos", "videos:codec") */
	sub?: string[];
}

class SidebarTree {
	filters = $state(true);
	albums = $state(true);
	folders = $state(true);
	private open = $state(new Set<number>());
	private sub = $state(new Set<string>());

	constructor() {
		if (typeof localStorage === 'undefined') return;
		try {
			const s = JSON.parse(localStorage.getItem(KEY) ?? 'null') as Saved | null;
			if (s) {
				this.filters = s.filters ?? true;
				this.albums = s.albums ?? true;
				this.folders = s.folders ?? true;
				this.open = new Set(s.open ?? []);
				this.sub = new Set(s.sub ?? []);
			}
		} catch {
			/* start fresh */
		}
	}

	private save() {
		const s: Saved = { filters: this.filters, albums: this.albums, folders: this.folders, open: [...this.open], sub: [...this.sub] };
		localStorage.setItem(KEY, JSON.stringify(s));
	}

	isOpen(folderId: number) {
		return this.open.has(folderId);
	}

	toggle(folderId: number) {
		const next = new Set(this.open);
		if (next.has(folderId)) next.delete(folderId);
		else next.add(folderId);
		this.open = next;
		this.save();
	}

	isSubOpen(key: string) {
		return this.sub.has(key);
	}

	toggleSub(key: string) {
		const next = new Set(this.sub);
		if (next.has(key)) next.delete(key);
		else next.add(key);
		this.sub = next;
		this.save();
	}

	toggleGroup(group: 'filters' | 'albums' | 'folders') {
		this[group] = !this[group];
		this.save();
	}
}

export const sidebarTree = new SidebarTree();

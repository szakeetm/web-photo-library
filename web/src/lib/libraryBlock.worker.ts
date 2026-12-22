// Writes the photo list's block without holding up the page (see libraryBlock.ts).
import { buildBlock } from './libraryBlock';

buildBlock()
	.catch(() => false)
	.then((ok) => postMessage(ok));

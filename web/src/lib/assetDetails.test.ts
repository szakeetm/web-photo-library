import 'fake-indexeddb/auto';
import { expect, it } from 'vitest';
import type { AssetDetail } from './api';
import { keepDetail, keptDetail } from './assetDetails';

const detail = (file: string) => ({ files: [file], faces: [], place: null }) as unknown as AssetDetail;

it('keeps the details of the photos seen last', async () => {
	expect(await keptDetail('a')).toBeNull();
	await keepDetail('a', detail('1'), 2);
	await keepDetail('b', detail('2'), 2);
	await keepDetail('a', detail('1 again'), 2); // seen again: b is now the oldest
	await keepDetail('c', detail('3'), 2);
	expect((await keptDetail('a'))?.files).toEqual(['1 again']);
	expect(await keptDetail('b')).toBeNull();
	expect((await keptDetail('c'))?.files).toEqual(['3']);
});

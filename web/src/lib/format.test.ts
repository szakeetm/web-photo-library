import { describe, expect, it, vi } from 'vitest';
vi.mock('$app/env', () => ({ version: 'test' }));
import { formatBytes } from './format';
import { CACHE_LIMIT_CHOICES, decimalLimit } from './imageCache';

describe('formatBytes', () => {
	it('uses decimal units everywhere', () => {
		expect(formatBytes(840_000)).toBe('840 KB');
		expect(formatBytes(12_400_000)).toBe('12.4 MB');
		expect(formatBytes(412_000_000)).toBe('412 MB');
		expect(formatBytes(1_270_000_000)).toBe('1.27 GB');
		expect(formatBytes(10)).toBe('1 KB');
	});
});

describe('cache limits', () => {
	it('reads a limit chosen in binary units as the same decimal choice', () => {
		expect(decimalLimit(2 * 1024 ** 3)).toBe(2e9);
		expect(decimalLimit(0.5 * 1024 ** 3)).toBe(0.5e9);
		expect(decimalLimit(5e9)).toBe(5e9);
		for (const c of CACHE_LIMIT_CHOICES) expect(decimalLimit(c)).toBe(c);
	});
});

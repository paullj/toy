import { describe, expect, it, vi } from 'vitest';
import { fetchReleases, parseReleases, readReleases } from './releases';

const fixture = 'e2e/fixtures/releases.json';

function respond(status: number, body: unknown) {
	return vi.fn(async () => new Response(JSON.stringify(body), { status }));
}

describe('releases', () => {
	it('lists published releases newest first and skips drafts', () => {
		expect(readReleases(fixture)).toEqual(['v0.2.0', 'v0.1.0']);
	});

	it('lists none when there are no releases', async () => {
		expect(parseReleases([])).toEqual([]);
		expect(await fetchReleases(respond(200, []))).toEqual([]);
	});

	it('asks GitHub with the token when one is set', async () => {
		const fetch = respond(200, [{ tag_name: 'v0.1.0', draft: false, published_at: '2026-12-22T10:00:00Z' }]);
		expect(await fetchReleases(fetch, 'secret')).toEqual(['v0.1.0']);
		const [url, init] = fetch.mock.calls[0] as unknown as [string, RequestInit];
		expect(url).toBe('https://api.github.com/repos/paullj/toy/releases?per_page=100');
		expect((init.headers as Record<string, string>).authorization).toBe('Bearer secret');
	});

	it('lists none rather than failing the build when GitHub errors or is unreachable', async () => {
		const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
		expect(await fetchReleases(respond(403, { message: 'API rate limit exceeded' }))).toEqual([]);
		expect(await fetchReleases(respond(200, { message: 'Not Found' }))).toEqual([]);
		expect(await fetchReleases(vi.fn(async () => Promise.reject(new TypeError('fetch failed'))))).toEqual([]);
		expect(warn).toHaveBeenCalledTimes(3);
		warn.mockRestore();
	});
});

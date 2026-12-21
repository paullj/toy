import { readFileSync } from 'node:fs';

const API = 'https://api.github.com/repos/paullj/toy/releases?per_page=100';

type Release = { tag_name: string; draft: boolean; published_at: string | null };

// The tags of the published releases, newest first. Drafts have no published_at.
export function parseReleases(json: unknown): string[] {
	if (!Array.isArray(json)) throw new Error('releases: expected a JSON array');
	return (json as Release[])
		.filter((r) => !r.draft && r.published_at)
		.sort((a, b) => Date.parse(b.published_at!) - Date.parse(a.published_at!))
		.map((r) => r.tag_name);
}

export function readReleases(path: string): string[] {
	return parseReleases(JSON.parse(readFileSync(path, 'utf8')));
}

// The site must still build when GitHub is down or rate-limits us: the install box then
// offers only the latest release, which install.sh resolves without the API.
export async function fetchReleases(fetch: typeof globalThis.fetch, token?: string): Promise<string[]> {
	const headers: Record<string, string> = { accept: 'application/vnd.github+json' };
	if (token) headers.authorization = `Bearer ${token}`;
	try {
		const res = await fetch(API, { headers, signal: AbortSignal.timeout(10_000) });
		if (!res.ok) throw new Error(`HTTP ${res.status}`);
		return parseReleases(await res.json());
	} catch (e) {
		console.warn(`releases: listing only latest (${e instanceof Error ? e.message : e})`);
		return [];
	}
}

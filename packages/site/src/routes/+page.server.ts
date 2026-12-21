import { resolve } from 'node:path';
import { fetchReleases, readReleases } from '$lib/server/releases';

// Read at build time (the page is prerendered), so publishing a release redeploys the site
// (release.yml). TOY_RELEASES lets the e2e tests build the page from a fixture, offline.
export async function load() {
	const fixture = process.env.TOY_RELEASES;
	return { releases: fixture ? readReleases(resolve(fixture)) : await fetchReleases(fetch, process.env.GITHUB_TOKEN) };
}

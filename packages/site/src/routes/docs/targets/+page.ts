import { renderPage } from '$lib/markdown';
import markdown from '../../../../../docs/targets.md?raw';

export function load() {
	const [heading, ...rest] = markdown.trim().split('\n');
	return { title: heading.replace(/^#\s*/, ''), ...renderPage(rest.join('\n')) };
}

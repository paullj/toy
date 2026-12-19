import { expect, it } from 'vitest';
import { renderPage } from './markdown';
import targets from '../../../docs/targets.md?raw';

it('gives each h2 an id from its text and leaves other headings alone', () => {
	const { html } = renderPage('## Running on Linux\n\n### Notes');
	expect(html).toContain('<h2 id="running-on-linux">Running on Linux</h2>');
	expect(html).toContain('<h3>Notes</h3>');
});

it('lists the h2 headings as sections, as plain text, and nothing inside a code block', () => {
	const { html, sections } = renderPage('```sh\n## not a heading\n```\n\n## The `when` form\n\n### Notes');
	expect(sections).toEqual([{ id: 'the-when-form', title: 'The when form' }]);
	expect(html).toContain('<h2 id="the-when-form">');
});

it('colours toy blocks and leaves every other block plain', () => {
	expect(renderPage('```toy\nfn main() {}\n```').html).toContain('tok-kw');
	expect(renderPage('```sh\nfn main() {}\n```').html).not.toContain('<span');
	expect(renderPage("```\nnote: library 'libfoo.so.1', not here\n```").html).not.toContain('<span');
});

it('colours no block of the targets page but its toy ones', () => {
	const pres = renderPage(targets).html.match(/<pre>[\s\S]*?<\/pre>/g) ?? [];
	const toy = [...targets.matchAll(/```toy\n/g)].length;
	expect(pres.filter((p) => p.includes('<span'))).toHaveLength(toy);
});

it('keeps the text of every code block in the targets page', () => {
	const unescape = (s: string) => s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&amp;/g, '&');
	const text = unescape(renderPage(targets).html.replace(/<[^>]+>/g, ''));
	for (const [, code] of targets.matchAll(/```\w*\n([\s\S]*?)```/g)) expect(text).toContain(code.replace(/\n$/, ''));
});

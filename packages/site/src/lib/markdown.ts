import { Marked, type Token, type Tokens } from 'marked';
import { highlightLines } from './toy-syntax';

const escape = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// The pages mark errors with `//` comments, which toy does not have. Swapping each for
// `# ` (same length) lets the toy tokenizer colour the rest of the line as a comment, and
// the token lengths then slice the original text back out.
export function highlightDoc(code: string): string {
	if (/^(\$ |error\[|warning\[)/.test(code.trimStart())) return escape(code);
	const lines = code.split('\n');
	const tokens = highlightLines(lines.map((l) => l.replace(/\/\/(?=(?:[^"]*"[^"]*")*[^"]*$)/, '# ')).join('\n'));
	return lines
		.map((line, i) => {
			let at = 0;
			return (tokens[i] ?? [])
				.map((t) => {
					const text = escape(line.slice(at, (at += t.text.length)));
					return t.cls ? `<span class="${t.cls}">${text}</span>` : text;
				})
				.join('');
		})
		.join('\n');
}

const slug = (heading: string) =>
	heading
		.toLowerCase()
		.replace(/[^a-z0-9]+/g, '-')
		.replace(/^-|-$/g, '');

const plain = (tokens: Token[]): string =>
	tokens.map((t) => ('tokens' in t && t.tokens ? plain(t.tokens) : 'text' in t ? t.text : '')).join('');

// The explain pages leave their toy blocks unmarked. A docs page marks them, so an
// unmarked block there is compiler output, which the toy tokenizer would colour as code.
export const codeRenderer =
	(unmarked: 'toy' | 'text') =>
	({ text, lang }: { text: string; lang?: string }) =>
		`<pre><code>${(lang || unmarked) === 'toy' ? highlightDoc(text) : escape(text)}</code></pre>\n`;

// A docs page links to its sections; the explain pages share one page, where the same
// heading in two of them would give two elements one id.
const pageMarked = new Marked({
	renderer: {
		code: codeRenderer('text'),
		heading({ tokens, depth }) {
			const inner = this.parser.parseInline(tokens);
			return depth === 2 ? `<h2 id="${slug(plain(tokens))}">${inner}</h2>\n` : `<h${depth}>${inner}</h${depth}>\n`;
		}
	}
});

// One lex gives both the page and its section list, so a nav link always has its heading.
export function renderPage(markdown: string) {
	const tokens = pageMarked.lexer(markdown);
	const sections = tokens
		.filter((t): t is Tokens.Heading => t.type === 'heading' && t.depth === 2)
		.map((t) => ({ id: slug(plain(t.tokens)), title: plain(t.tokens) }));
	return { html: pageMarked.parser(tokens), sections };
}

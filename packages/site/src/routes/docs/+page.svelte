<script lang="ts">
	import { resolve } from '$app/paths';
	import squid from '$lib/images/squid-04-building.webp';

	const pages = [
		{ href: resolve('/docs/targets/'), title: 'Targets', blurb: 'The systems toy builds for, cross-compiling, and what each needs at run time.' },
		{ href: resolve('/docs/errors/'), title: 'Diagnostics', blurb: 'Every error and warning code, with an example and how to fix it.' }
	];

	const colors = ['var(--toy-teal)', 'var(--toy-red)'];
</script>

<svelte:head>
	<title>Reference — toy</title>
</svelte:head>

<div class="mx-auto flex min-h-screen max-w-6xl items-center justify-center border-x px-6" style="border-color: var(--border)">
	<div class="w-full max-w-xl">
		<img src={squid} alt="The toy squid building with blocks" class="mx-auto mb-6 w-32 select-none" />
		<h1 class="text-center text-3xl">Reference</h1>
		<nav class="mt-8 grid gap-3" data-testid="reference-pages">
			{#each pages as p, i (p.href)}
				<a href={p.href} class="toy-card flex flex-col gap-1 p-5" style="--block: {colors[i]}">
					<span class="text-lg font-semibold">{p.title}</span>
					<span class="text-sm" style="color: var(--fg-muted)">{p.blurb}</span>
				</a>
			{/each}
		</nav>
		<p class="mt-8 text-center"><a href={resolve('/')} class="link">← Back home</a></p>
	</div>
</div>

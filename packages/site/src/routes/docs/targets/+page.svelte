<script lang="ts">
	import { resolve } from '$app/paths';
	import icon from '$lib/images/icon.webp';

	let { data } = $props();
</script>

<svelte:head>
	<title>{data.title} — toy</title>
	<meta name="description" content="The targets toy builds for, how to cross-compile, and what each needs at run time." />
</svelte:head>

<div class="mx-auto min-h-screen max-w-6xl border-x" style="border-color: var(--border)">
	<div class="grid md:grid-cols-[240px_minmax(0,1fr)]">
		<aside class="sticky top-0 hidden h-screen flex-col border-r px-7 pt-20 md:flex" style="border-color: var(--border)">
			<a href={resolve('/')} class="mb-8 inline-flex items-center gap-2">
				<img src={icon} alt="toy" width="28" height="28" class="h-7 w-7" />
			</a>
			<nav class="flex flex-col gap-1 text-[0.82rem]" aria-label="Sections" data-testid="page-nav">
				{#each data.sections as s (s.id)}
					<a href="#{s.id}" class="side-link py-0.5">{s.title}</a>
				{/each}
			</nav>
		</aside>

		<main class="min-w-0 px-6 pb-24 pt-20 sm:px-10 md:px-12">
			<a href={resolve('/docs/')} class="link text-[0.82rem]">← Reference</a>
			<h1 class="mt-8 text-4xl">{data.title}</h1>
			<div class="prose-toy mt-6 text-sm leading-relaxed">
				{@html data.html}
			</div>
		</main>
	</div>
</div>

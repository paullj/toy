<script lang="ts">
	type Os = { id: string; label: string; supported: boolean };

	let { releases }: { releases: string[] } = $props();

	const script = 'curl -fsSL https://paullj.github.io/toy/install.sh | sh';

	const systems: Os[] = [
		{ id: 'macos', label: 'macOS', supported: true },
		{ id: 'linux', label: 'Linux', supported: true },
		{ id: 'windows', label: 'Windows', supported: false }
	];

	const fromSource = `git clone https://github.com/paullj/toy
cd toy && zig build -Doptimize=ReleaseFast`;

	const colors = ['var(--toy-red)', 'var(--toy-yellow)', 'var(--toy-teal)'];

	let current = $state(systems[0].id);
	const os = $derived(systems.find((s) => s.id === current)!);

	let version = $state('latest');
	const command = $derived(version === 'latest' ? script : `${script} -s -- ${version}`);

	let copied = $state<string | null>(null);
	async function copy(what: string, text: string) {
		await navigator.clipboard.writeText(text);
		copied = what;
		setTimeout(() => (copied = null), 1500);
	}
</script>

<div id="install" class="mt-8 scroll-mt-8">
	<div role="tablist" aria-label="Operating system" class="flex flex-wrap gap-2.5">
		{#each systems as s, i}
			<button
				role="tab"
				aria-selected={current === s.id}
				class="block-tab"
				class:active={current === s.id}
				style="--block: {colors[i]}"
				onclick={() => (current = s.id)}
			>
				{s.label}
			</button>
		{/each}
	</div>

	<div class="mt-4 rounded-xl border" style="border-color: var(--border); background: var(--code-bg)" role="tabpanel">
		{#if os.supported}
			<div class="flex items-start gap-3 px-4 py-3 font-mono text-[0.75rem] leading-relaxed">
				<span class="select-none" style="color: var(--fg-muted)">$</span>
				<code class="min-w-0 flex-1 [overflow-wrap:anywhere]" data-testid="install-command">{command}</code>
				<select bind:value={version} class="version" aria-label="Version" data-testid="install-version">
					<option value="latest">latest</option>
					{#each releases as tag}
						<option value={tag}>{tag}</option>
					{/each}
				</select>
				<button class="copy-btn" onclick={() => copy('install', command)} aria-label="Copy install command"
					>{copied === 'install' ? 'Copied' : 'Copy'}</button
				>
			</div>

			<div class="border-t px-4 py-3 text-[0.8rem] leading-snug" style="border-color: var(--border); color: var(--fg-muted)">
				<div class="flex items-center justify-between gap-3">
					<span>Or build from source with <a href="https://ziglang.org/download/" class="link">Zig 0.16</a>:</span>
					<button class="copy-btn" onclick={() => copy('source', fromSource)} aria-label="Copy build commands"
						>{copied === 'source' ? 'Copied' : 'Copy'}</button
					>
				</div>
				<pre class="mt-2 whitespace-pre-wrap [overflow-wrap:anywhere] font-mono text-[0.75rem] leading-relaxed" style="color: var(--fg)"><code
						>{fromSource}</code
					></pre>
			</div>
		{:else}
			<div class="px-4 py-3 text-[0.8rem] leading-snug" style="color: var(--fg-muted)">
				<span data-testid="install-unsupported">{os.label} is not supported yet. toy runs on, and builds for, macOS and Linux.</span>
			</div>
		{/if}
	</div>
</div>

<style>
	.version {
		flex-shrink: 0;
		border: 1px solid var(--border);
		border-radius: 999px;
		padding: 0 0.5rem;
		background: transparent;
		font-size: 0.65rem;
		color: var(--fg-muted);
	}
	.copy-btn {
		flex-shrink: 0;
		font-family: var(--font-mono);
		font-size: 0.65rem;
		text-transform: uppercase;
		letter-spacing: 0.1em;
		color: var(--fg-muted);
		transition: color 0.15s;
	}
	.copy-btn:hover {
		color: var(--accent);
	}
</style>

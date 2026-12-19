import { defineConfig } from 'vitest/config';

export default defineConfig({
	test: { include: ['src/**/*.test.ts'] },
	// The reference tests read the compiler's `toy explain` pages and packages/docs, as the
	// site build does.
	server: { fs: { allow: ['.', '../compiler/src/diagnostics/errors', '../docs'] } }
});

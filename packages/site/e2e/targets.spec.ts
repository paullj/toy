import { expect, test } from '@playwright/test';
import { open } from './open';

test('the reference links to the targets page', async ({ page }) => {
	await open(page, '/docs/');
	await page.getByTestId('reference-pages').getByRole('link', { name: /Targets/ }).click();
	await expect(page).toHaveURL(/\/docs\/targets\/$/);
	await expect(page.getByRole('heading', { level: 1 })).toHaveText('Targets');
});

test('the targets page lists its sections and each link lands on its heading', async ({ page }) => {
	await open(page, '/docs/targets/');
	const nav = page.getByTestId('page-nav');
	await expect(nav.getByRole('link')).toHaveCount(await page.locator('main h2[id]').count());
	await nav.getByRole('link', { name: 'Cross-compiling' }).click();
	await expect(page).toHaveURL(/#cross-compiling$/);
	await expect(page.locator('h2#cross-compiling')).toBeInViewport();
});

test('the targets page names every target and colours only toy code', async ({ page }) => {
	await open(page, '/docs/targets/');
	for (const t of ['aarch64-macos', 'aarch64-linux', 'x86_64-linux'])
		await expect(page.locator('main table').first()).toContainText(t);
	await expect(page.locator('main pre').filter({ hasText: 'import core/target' }).locator('.tok-kw').first()).toBeVisible();
	await expect(page.locator('main pre').filter({ hasText: 'docker run' }).locator('span')).toHaveCount(0);
});

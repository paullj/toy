import { expect, test } from '@playwright/test';
import { open } from './open';

const script = 'curl -fsSL https://paullj.github.io/toy/install.sh | sh';

test('the install box offers latest, then each published release newest first', async ({ page }) => {
	await open(page, '/');
	const version = page.getByTestId('install-version');
	await expect(version.locator('option')).toHaveText(['latest', 'v0.2.0', 'v0.1.0']);
	await expect(version).toHaveValue('latest');
	await expect(page.getByTestId('install-command')).toHaveText(script);
	await expect(page.locator('#install')).not.toContainText('Soon');
});

test('picking a version pins the command, and copy copies the command shown', async ({ page, context }) => {
	await context.grantPermissions(['clipboard-read', 'clipboard-write']);
	await open(page, '/');
	await page.getByTestId('install-version').selectOption('v0.1.0');
	await expect(page.getByTestId('install-command')).toHaveText(`${script} -s -- v0.1.0`);
	await page.getByRole('button', { name: 'Copy install command' }).click();
	await expect(page.getByRole('button', { name: 'Copy install command' })).toHaveText('Copied');
	expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`${script} -s -- v0.1.0`);

	await page.getByRole('tab', { name: 'Linux' }).click();
	await expect(page.getByTestId('install-command')).toHaveText(`${script} -s -- v0.1.0`);
});

test('Windows shows no installer', async ({ page }) => {
	await open(page, '/');
	await page.getByRole('tab', { name: 'Windows' }).click();
	await expect(page.getByTestId('install-unsupported')).toBeVisible();
	await expect(page.getByTestId('install-command')).toHaveCount(0);
});

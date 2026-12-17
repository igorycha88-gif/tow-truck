import { test, expect } from '@playwright/test';

// Диагностика Grafana: рендерятся ли timeseries-панели (дашборд бизнес-метрик).
// Логин admin → открыть дашборд → проверить панель «Посетители по часам».

const GRAFANA = process.env.GRAFANA_URL || 'http://localhost:3030/grafana';
const USER = process.env.GRAFANA_USER || 'admin';
const PASS = process.env.GRAFANA_PASS || 'admin';

test('панель «Посетители по часам» рендерится без ошибок', async ({ page }) => {
  await page.goto(`${GRAFANA}/login`);
  await page.getByLabel('Email or username').fill(USER);
  await page.getByLabel('Password').first().fill(PASS);
  await page.getByRole('button', { name: 'Log in' }).click();

  // Grafana при первом входе с дефолтным паролем требует смену — пропускаем.
  const skipBtn = page.getByRole('button', { name: 'Skip' });
  await skipBtn.waitFor({ state: 'visible', timeout: 8000 }).catch(() => {});
  if (await skipBtn.isVisible()) {
    await skipBtn.click();
  }
  await page.waitForURL((url) => !url.pathname.includes('/login'), { timeout: 15000 });

  // Мобильная эмуляция периодически ловит «Frame load interrupted» на редиректах
  // Grafana после логина — ретрай навигации делает тест стабильным.
  // На телефоне Grafana виртуализирует панели ниже экрана. Открываем
  // нужную панель прямо в дашборде и проверяем фактический ответ datasource.
  const query = page.waitForResponse(response =>
    response.url().includes('/api/ds/query') && response.request().method() === 'POST' &&
    response.request().postData()?.includes('Visit') === true);
  const openDashboard = () =>
    page.goto(`${GRAFANA}/d/evakuaciya-business-metrics/business?viewPanel=8`, {
      waitUntil: 'domcontentloaded',
    });
  await openDashboard().catch(() => openDashboard());
  await page.waitForLoadState('networkidle');

  const panel = page.locator('h2, [data-testid*="panel-title"]').filter({
    hasText: 'Посетители по часам',
  });
  await expect(panel).toBeVisible({ timeout: 15000 });

  // Панель не должна показывать ошибку запроса или пустые данные при наличии визитов.
  const response = await query;
  expect(response.ok()).toBe(true);
  const { results } = await response.json();
  expect(results.A.error).toBeUndefined();
  expect(results.A.frames[0].schema.fields).toEqual(expect.arrayContaining([expect.objectContaining({ type: 'time' })]));
  await expect(page.getByRole('region', { name: /Посетители по часам/ })).not.toContainText(/no time column|query error/i);
});

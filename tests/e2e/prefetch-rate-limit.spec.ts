import { test, expect, type Page } from '@playwright/test';

// E2E (TASK-FRT-001, ЧТЗ_Стабилизация_прода): массовые списки ссылок главной
// (Coverage: 10 хабов + 30 локаций, Footer: 16) при prefetch укладываются
// в лимит nginx site_limit (10 r/s, burst 20) — у посетителей больше нет 429.
//
// Осмысленный прогон — за nginx с тем же лимитом, что на проде:
//   PORT=3020 npx next start &            # production-сборка
//   nginx: limit_req_zone $binary_remote_addr zone=site_limit:10m rate=10r/s;
//          location / { limit_req zone=site_limit burst=20 nodelay; proxy_pass http://app; }
//   E2E_BASE_URL=http://localhost:8090 npx playwright test tests/e2e/prefetch-rate-limit.spec.ts --workers=1
// (--workers=1: проекты ПК/мобильный не делят общий лимит nginx во время замера.)
// Без лимитера (CI) спек проверяет отсутствие 429 и сохранность ссылок в HTML.
// EXPECT_NO_429=0 — только собрать статистику (для воспроизведения «до» фикса).

type Hit = { url: string; status: number; rsc: boolean; navigation: boolean; at: number };

function attach(page: Page) {
  const hits: Hit[] = [];
  page.on('response', (res) => {
    const url = res.url();
    hits.push({
      url,
      status: res.status(),
      rsc: /[?&]_rsc=/.test(url),
      navigation: res.request().isNavigationRequest(),
      at: Date.now(),
    });
  });
  return hits;
}

/** Максимальное число ответов за любое окно в 1 секунду (пик всплеска). */
function maxPerSecond(hits: Hit[], pick: (h: Hit) => boolean): number {
  const times = hits.filter(pick).map((h) => h.at).sort((a, b) => a - b);
  let best = 0;
  for (let i = 0, j = 0; i < times.length; i++) {
    while (times[i] - times[j] > 1000) j++;
    best = Math.max(best, i - j + 1);
  }
  return best;
}

/** Плавная прокрутка до низа: ссылки входят в зону видимости и триггерят prefetch. */
async function scrollToBottom(page: Page) {
  await page.evaluate(async () => {
    for (let y = 0; y <= document.body.scrollHeight; y += 300) {
      window.scrollTo(0, y);
      await new Promise((r) => setTimeout(r, 50));
    }
  });
  await page.waitForLoadState('networkidle');
}

test.describe('prefetch массовых списков главной в лимите nginx', () => {
  test('главная: загрузка, прокрутка и 3 прохода по геоссылкам — без 429', async ({ page }) => {
    const strict = process.env.EXPECT_NO_429 !== '0';
    const hits = attach(page);

    await page.goto('/');
    await page.waitForLoadState('networkidle');
    const afterLoad = hits.length;
    await scrollToBottom(page);
    await page.waitForTimeout(2500); // хвост prefetch за пределами burst-окна

    const coverage = page.locator('section[aria-labelledby="coverage-heading"]');
    const coverageAnchorCount = await coverage.locator('a[href^="/"]').count();
    const footerGeoCount = await page.locator('footer nav[aria-label="География работы"] a[href^="/"]').count();

    // Ссылки остаются в HTML (SEO-перелинковка не зависит от prefetch):
    // 10 хабов + топ-локации (у части направлений локаций меньше трёх).
    expect(coverageAnchorCount).toBeGreaterThanOrEqual(30);
    expect(footerGeoCount).toBe(10);

    // 3 прохода: главная → гео-хаб (клик по Coverage) → назад. Клиентский
    // переход Next — RSC-запрос (не document), поэтому статус берём у него.
    const navStatuses: number[] = [];
    for (let pass = 0; pass < 3; pass++) {
      const link = coverage.locator('li > a').nth(pass * 5);
      const href = await link.getAttribute('href');
      expect(href).toMatch(/^\/[a-z0-9-]+$/);
      const navigated = page.waitForResponse(
        (r) => new URL(r.url()).pathname === href && /[?&]_rsc=/.test(r.url()),
      );
      await link.click();
      navStatuses.push((await navigated).status());
      await expect(page).toHaveURL(new RegExp(`${href}$`));
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
      await page.goBack();
      await page.waitForLoadState('networkidle');
      await expect(page).toHaveURL(/\/$/);
      // Темп человека между проходами: трекинг шлёт 2 beacon на навигацию, а
      // 6 навигаций за секунду — только у робота (иначе api_limit режет /api/visit).
      await page.waitForTimeout(700);
    }

    const rsc = hits.filter((h) => h.rsc);
    const rsc429 = rsc.filter((h) => h.status === 429);
    const nav429 = hits.filter((h) => h.navigation && h.status === 429);
    const summary =
      `prefetch (_rsc): ${rsc.length}, из них 429: ${rsc429.length}; ` +
      `пик _rsc/сек: ${maxPerSecond(hits, (h) => h.rsc)} (лимит 10 r/s, burst 20); ` +
      `после загрузки страницы ответов: ${afterLoad}; ` +
      `навигации: [${navStatuses.join(', ')}], 429 на навигации: ${nav429.length}`;
    test.info().annotations.push({ type: 'prefetch-stats', description: summary });
    console.log(`[prefetch-rate-limit] ${summary}`);

    if (strict) {
      expect(navStatuses, 'три прохода по геоссылкам — три клиентских перехода').toHaveLength(3);
      expect(nav429, 'навигация по геоссылкам не должна получать 429').toHaveLength(0);
      expect(rsc429, 'prefetch главной не должен превышать лимит (429)').toHaveLength(0);
      expect(navStatuses.every((s) => s === 200)).toBe(true);
    }
  });

  test('посадочная гео-хаба: блок перелинковки (локации направления) — без 429', async ({ page }) => {
    const strict = process.env.EXPECT_NO_429 !== '0';
    const hits = attach(page);

    // Худшая по перелинковке посадочная: related = 16 карточек (evakuator-yuao-moskvy).
    const hub = '/evakuator-yuao-moskvy';
    await page.goto(hub);
    await page.waitForLoadState('networkidle');
    await scrollToBottom(page);
    await page.waitForTimeout(2500);

    const relatedCount = await page.locator('section[aria-labelledby$="-related"] a[href^="/"]').count();
    expect(relatedCount).toBeGreaterThanOrEqual(10);

    const rsc = hits.filter((h) => h.rsc);
    const rsc429 = rsc.filter((h) => h.status === 429);
    const summary =
      `${hub}: ссылок перелинковки ${relatedCount}, prefetch (_rsc): ${rsc.length}, из них 429: ${rsc429.length}; ` +
      `пик _rsc/сек: ${maxPerSecond(hits, (h) => h.rsc)}`;
    test.info().annotations.push({ type: 'prefetch-stats', description: summary });
    console.log(`[prefetch-rate-limit] ${summary}`);

    // Переход по карточке перелинковки загружается обычным запросом (без prefetch).
    const first = page.locator('section[aria-labelledby$="-related"] a[href^="/"]').first();
    const target = (await first.getAttribute('href')) ?? '';
    expect(target).toMatch(/^\/[a-z0-9-]+$/);
    const navigated = page.waitForResponse(
      (r) => new URL(r.url()).pathname === target && /[?&]_rsc=/.test(r.url()),
    );
    await first.click();
    const navStatus = (await navigated).status();
    await expect(page).toHaveURL(new RegExp(`${target}$`));
    await expect(page.getByRole('heading', { level: 1 })).toBeVisible();

    if (strict) {
      expect(rsc429, 'prefetch посадочной хаба не должен превышать лимит (429)').toHaveLength(0);
      expect(navStatus, 'переход по карточке перелинковки').toBe(200);
    }
  });
});

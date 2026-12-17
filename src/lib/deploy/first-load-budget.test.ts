import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { expect, it } from 'vitest';

it('учитывает gzip и общий layout один раз, а превышение вложенного layout блокирует сборку', () => {
  const cwd = mkdtempSync(join(tmpdir(), 'evk-budget-'));
  const dir = join(cwd, '.next');
  const run = () => spawnSync(process.execPath, [resolve('scripts/check-first-load-budget.mjs')], { cwd, encoding: 'utf8' });
  try {
    expect(run().status).toBe(1);
    mkdirSync(dir);
    writeFileSync(join(dir, 'shared.js'), randomBytes(70 * 1024));
    writeFileSync(join(dir, 'layout.js'), randomBytes(35 * 1024));
    writeFileSync(join(dir, 'page.js'), 'x'.repeat(150 * 1024));
    writeFileSync(join(dir, 'nested.js'), '');
    writeFileSync(join(dir, 'app-build-manifest.json'), JSON.stringify({ pages: {
      '/layout': ['layout.js', 'shared.js', 'ignore.css'],
      '/page': ['shared.js', 'page.js'],
      '/(services)/layout': ['nested.js'],
      '/(services)/[slug]/page': ['shared.js', 'page.js'],
    } }));
    expect(run().status).toBe(0);
    writeFileSync(join(dir, 'nested.js'), randomBytes(20 * 1024));
    const result = run();
    expect(result.status).toBe(1);
    expect(result.stdout).toContain('✓ /:');
    expect(result.stdout).toContain('✗ /evakuator-24-7');
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});

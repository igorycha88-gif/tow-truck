import { describe, it, expect, beforeEach, afterAll, vi } from 'vitest';

vi.mock('@/lib/prisma', () => ({ pingDb: vi.fn() }));
vi.mock('@/lib/redis', () => ({ pingRedis: vi.fn() }));

const { loggerMock } = vi.hoisted(() => ({
  loggerMock: { info: vi.fn(), warn: vi.fn(), error: vi.fn(), debug: vi.fn() },
}));
vi.mock('@/lib/logger', () => ({ logger: loggerMock }));

import { GET } from '@/app/api/health/route';
import { pingDb } from '@/lib/prisma';
import { pingRedis } from '@/lib/redis';

describe('GET /api/health', () => {
  const savedPort = process.env.PORT;

  beforeEach(() => {
    vi.clearAllMocks();
    delete process.env.PORT;
  });

  afterAll(() => {
    if (savedPort === undefined) delete process.env.PORT;
    else process.env.PORT = savedPort;
  });

  it('возвращает 200 когда БД и Redis доступны (happy path)', async () => {
    vi.mocked(pingDb).mockResolvedValue(true);
    vi.mocked(pingRedis).mockResolvedValue(true);

    const res = await GET();
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.status).toBe('ok');
    expect(body.db).toBe('up');
    expect(body.redis).toBe('up');
    expect(body.version).toBeDefined();
    expect(typeof body.version).toBe('string');
    expect(body.version).toMatch(/^\d+\.\d+\.\d+/);
    expect(body.timestamp).toBeDefined();
  });

  it('возвращает 503 когда БД недоступна', async () => {
    vi.mocked(pingDb).mockResolvedValue(false);
    vi.mocked(pingRedis).mockResolvedValue(true);

    const res = await GET();
    expect(res.status).toBe(503);
    const body = await res.json();
    expect(body.status).toBe('degraded');
    expect(body.db).toBe('down');
  });

  it('возвращает 200 даже если Redis упал (фолбэк есть) (edge case)', async () => {
    vi.mocked(pingDb).mockResolvedValue(true);
    vi.mocked(pingRedis).mockResolvedValue(false);

    const res = await GET();
    expect(res.status).toBe(200);
    const body = await res.json();
    expect(body.redis).toBe('down');
  });

  // ADR-017 / TASK-INF-004: Blue-Green сверяет port с портом стороны в nginx upstream.
  it('сообщает порт экземпляра из PORT (BLUE 3001 / GREEN 3003) и логирует его', async () => {
    vi.mocked(pingDb).mockResolvedValue(true);
    vi.mocked(pingRedis).mockResolvedValue(true);

    for (const port of ['3001', '3003']) {
      vi.clearAllMocks();
      vi.mocked(pingDb).mockResolvedValue(true);
      vi.mocked(pingRedis).mockResolvedValue(true);
      process.env.PORT = port;

      const res = await GET();
      expect((await res.json()).port).toBe(Number(port));
      expect(loggerMock.info).toHaveBeenCalledWith(
        'API response /api/health',
        expect.objectContaining({ path: '/api/health', status: 200, port: Number(port) }),
      );
    }
  });

  it('port: PORT не задан → 3000 в ответе (edge case)', async () => {
    vi.mocked(pingDb).mockResolvedValue(true);
    vi.mocked(pingRedis).mockResolvedValue(true);
    delete process.env.PORT;

    expect((await (await GET()).json()).port).toBe(3000);
  });
});

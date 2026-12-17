import { describe, it, expect, beforeEach, vi } from 'vitest';

const {
  clickEventCreate,
  clickCount,
  clickFindMany,
  visitFindMany,
  visitFindUnique,
  visitCreate,
  visitUpdateMany,
} = vi.hoisted(() => ({
  clickEventCreate: vi.fn(),
  clickCount: vi.fn(),
  clickFindMany: vi.fn(),
  visitFindMany: vi.fn(),
  visitFindUnique: vi.fn(),
  visitCreate: vi.fn(),
  visitUpdateMany: vi.fn(),
}));

vi.mock('@/lib/prisma', () => ({
  prisma: {
    clickEvent: {
      create: clickEventCreate,
      count: clickCount,
      findMany: clickFindMany,
    },
    visit: {
      create: visitCreate,
      findMany: visitFindMany,
      findUnique: visitFindUnique,
      updateMany: visitUpdateMany,
    },
  },
  pingDb: vi.fn(),
}));

const { loggerMock } = vi.hoisted(() => ({
  loggerMock: {
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
    debug: vi.fn(),
  },
}));
vi.mock('@/lib/logger', () => ({ logger: loggerMock }));

import { metricsService, isViewIdUniqueConflict, getUniqueConflictTarget } from '@/services/metricsService';

describe('metricsService.createClickEvent', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('v2: клик по телефону с sessionId сохраняет связку с сессией и device (ADR-014)', async () => {
    clickEventCreate.mockResolvedValue({ id: 'clk-sid', createdAt: new Date() });

    await metricsService.createClickEvent({
      eventType: 'click_phone',
      page: 'contacts',
      sessionId: 'sid-12345678',
      userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0) Mobile Safari',
    });

    expect(clickEventCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({
          eventType: 'click_phone',
          page: 'contacts',
          sessionId: 'sid-12345678',
          device: 'mobile',
        }),
      }),
    );
  });

  it('создаёт клик по телефону и логирует начало/конец (happy path)', async () => {
    const fake = { id: 'clk1', createdAt: new Date() };
    clickEventCreate.mockResolvedValue(fake);

    const result = await metricsService.createClickEvent({
      eventType: 'click_phone',
      page: 'home',
      referrer: 'yandex.ru',
      ip: '1.1.1.1',
      userAgent: 'Mozilla/5.0',
      city: 'Moscow',
    });

    expect(result).toEqual(fake);
    expect(clickEventCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({
          eventType: 'click_phone',
          page: 'home',
          service: null,
          referer: 'yandex.ru',
          city: 'Moscow',
          ip: '1.1.1.1',
          userAgent: 'Mozilla/5.0',
        }),
      }),
    );
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Creating click event',
      expect.objectContaining({ operation: 'metricsService.createClickEvent' }),
    );
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Click event created',
      expect.objectContaining({ eventId: 'clk1' }),
    );
  });

  it('создаёт service_click со slug услуги (ЧТЗ §2.4)', async () => {
    clickEventCreate.mockResolvedValue({ id: 'clk2', createdAt: new Date() });

    await metricsService.createClickEvent({
      eventType: 'service_click',
      page: 'home',
      service: 'light_vehicle',
      referrer: '(direct)',
    });

    expect(clickEventCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({
          eventType: 'service_click',
          service: 'light_vehicle',
          referer: '(direct)',
        }),
      }),
    );
  });

  it('referrer отсутствует → referer=null; источник-мусор санитизируется в (direct) (edge case)', async () => {
    clickEventCreate.mockResolvedValue({ id: 'clk3', createdAt: new Date() });

    await metricsService.createClickEvent({ eventType: 'click_phone', page: 'contacts' });
    expect(clickEventCreate).toHaveBeenLastCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ referer: null, city: null, service: null }),
      }),
    );

    await metricsService.createClickEvent({
      eventType: 'click_phone',
      page: 'home',
      referrer: 'https://www.GOOGLE.ru/search',
    });
    expect(clickEventCreate).toHaveBeenLastCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ referer: 'google.ru' }),
      }),
    );
  });

  it('подставляет null для ip/userAgent, если их нет (edge case)', async () => {
    clickEventCreate.mockResolvedValue({ id: 'x', createdAt: new Date() });
    await metricsService.createClickEvent({ eventType: 'click_phone', page: 'contacts' });
    expect(clickEventCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ page: 'contacts', ip: null, userAgent: null }),
      }),
    );
  });

  it('бросает и логирует ошибку при сбое БД (error case)', async () => {
    clickEventCreate.mockRejectedValue(new Error('DB down'));
    await expect(
      metricsService.createClickEvent({ eventType: 'click_phone', page: 'home' }),
    ).rejects.toThrow('DB down');
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Failed to create click event',
      expect.objectContaining({ operation: 'metricsService.createClickEvent' }),
    );
  });
});

describe('metricsService.createVisit', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('создаёт визит с источником и гео, логирует начало/конец (happy path)', async () => {
    const fake = { id: 'vis1', createdAt: new Date() };
    visitCreate.mockResolvedValue(fake);

    const result = await metricsService.createVisit({
      page: 'home',
      referrer: 'yandex.ru',
      ip: '1.1.1.1',
      userAgent: 'Mozilla/5.0',
      city: 'Moscow',
    });

    expect(result).toEqual({ outcome: 'created', visit: fake });
    expect(visitCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({
          page: 'home',
          referer: 'yandex.ru',
          city: 'Moscow',
          ip: '1.1.1.1',
          userAgent: 'Mozilla/5.0',
        }),
      }),
    );
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Creating visit',
      expect.objectContaining({ operation: 'metricsService.createVisit' }),
    );
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Visit created',
      expect.objectContaining({ visitId: 'vis1' }),
    );
  });

  it('не-входной визит (без referrer) → referer=null (ЧТЗ §2.2, edge case)', async () => {
    visitCreate.mockResolvedValue({ id: 'x', createdAt: new Date() });
    await metricsService.createVisit({ page: 'politika' });
    expect(visitCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ page: 'politika', referer: null, city: null, ip: null, userAgent: null }),
      }),
    );
  });

  it('входной визит с прямым заходом → referer=(direct)', async () => {
    visitCreate.mockResolvedValue({ id: 'y', createdAt: new Date() });
    await metricsService.createVisit({ page: 'home', referrer: '(direct)' });
    expect(visitCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ referer: '(direct)' }),
      }),
    );
  });

  it('бросает и логирует ошибку при сбое БД (error case)', async () => {
    visitCreate.mockRejectedValue(new Error('DB down'));
    await expect(metricsService.createVisit({ page: 'home' })).rejects.toThrow('DB down');
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Failed to create visit',
      expect.objectContaining({ operation: 'metricsService.createVisit' }),
    );
  });

  // ── v2 (ADR-014): полный путь клиента ────────────────────────────────

  it('v2: пишет from/sessionId/visitorId/viewId/UTM и device из UA (happy path)', async () => {
    visitCreate.mockResolvedValue({ id: 'vis-v2', createdAt: new Date() });

    await metricsService.createVisit({
      page: 'uslugi/a',
      from: 'home',
      sessionId: 'sid-12345678',
      visitorId: 'vid-87654321',
      viewId: 'view-abcdef01',
      utmSource: 'yandex',
      utmMedium: 'cpc',
      utmCampaign: 'summer',
      userAgent: 'Mozilla/5.0 (Linux; Android 14) Mobile Safari',
    });

    expect(visitCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({
          page: 'uslugi/a',
          fromPage: 'home',
          sessionId: 'sid-12345678',
          visitorId: 'vid-87654321',
          viewId: 'view-abcdef01',
          utmSource: 'yandex',
          utmMedium: 'cpc',
          utmCampaign: 'summer',
          device: 'mobile',
        }),
      }),
    );
  });

  it('v2: пустой from → fromPage=null (edge case)', async () => {
    visitCreate.mockResolvedValue({ id: 'v3', createdAt: new Date() });
    await metricsService.createVisit({ page: 'home', from: '' });
    expect(visitCreate).toHaveBeenCalledWith(
      expect.objectContaining({
        data: expect.objectContaining({ fromPage: null }),
      }),
    );
  });
});

// ── Идемпотентность (ADR-017, TASK-BCK-003) ─────────────────────────────
// Арбитр гонки — уникальный Visit.viewId на уровне БД (P2002). Повторный
// enter — ожидаемое событие: 200 без данных первого посетителя, без 500.

/** Объект с формой ошибки Prisma P2002 (как в runtime; без instanceof). */
function p2002(target?: string[]) {
  const err = Object.assign(new Error('Invalid `prisma.visit.create()` invocation'), {
    name: 'PrismaClientKnownRequestError',
    code: 'P2002',
    meta: target === undefined ? undefined : { target },
  });
  return err;
}

describe('metricsService.createVisit — идемпотентность по viewId (ADR-017)', () => {
  const VIEW = 'view-abcdef01';

  beforeEach(() => {
    vi.clearAllMocks();
    visitCreate.mockReset();
    visitFindUnique.mockReset();
  });

  it('повторный enter (P2002 по viewId) → duplicate, без error-лога (happy path)', async () => {
    visitCreate.mockRejectedValue(p2002(['viewId']));

    const result = await metricsService.createVisit({
      page: 'home',
      viewId: VIEW,
      sessionId: 'sid-12345678',
      referrer: 'yandex.ru',
      ip: '1.2.3.0',
      userAgent: 'Mozilla/5.0',
    });

    expect(result).toEqual({ outcome: 'duplicate' });
    // Одна попытка вставки: без ретраев и перезаписи атрибуции первого события.
    expect(visitCreate).toHaveBeenCalledTimes(1);
    expect(visitFindUnique).not.toHaveBeenCalled();
    expect(loggerMock.error).not.toHaveBeenCalled();
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Duplicate visit ignored',
      expect.objectContaining({
        operation: 'metricsService.createVisit',
        confirmedBy: 'target',
      }),
    );
  });

  it('повтор не раскрывает и не логирует ПД: в записи лога нет referrer/ip/UA', async () => {
    visitCreate.mockRejectedValue(p2002(['viewId']));

    await metricsService.createVisit({
      page: 'home',
      viewId: VIEW,
      referrer: 'https://secret.example/?token=1',
      ip: '1.2.3.0',
      userAgent: 'Mozilla/5.0 (secret)',
      city: 'Secretville',
    });

    const call = loggerMock.info.mock.calls.find((c) => c[0] === 'Duplicate visit ignored');
    expect(call).toBeDefined();
    const logged = JSON.stringify(call?.[1] ?? {});
    for (const forbidden of ['secret', 'token', '1.2.3', 'Mozilla', 'Secretville']) {
      expect(logged, `лог содержит «${forbidden}»`).not.toContain(forbidden);
    }
  });

  it('P2002 по другому полю (id) — НЕ повтор: пробрасывает и логирует ошибку (error case)', async () => {
    visitCreate.mockRejectedValue(p2002(['id']));

    await expect(metricsService.createVisit({ page: 'home', viewId: VIEW })).rejects.toThrow();
    expect(visitFindUnique).not.toHaveBeenCalled();
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Failed to create visit',
      expect.objectContaining({ operation: 'metricsService.createVisit' }),
    );
    expect(loggerMock.info).not.toHaveBeenCalledWith('Duplicate visit ignored', expect.anything());
  });

  it('P2002 без имени поля + строка существует → duplicate, подтверждено чтением', async () => {
    visitCreate.mockRejectedValue(p2002(undefined));
    visitFindUnique.mockResolvedValue({ id: 'existing-id' });

    const result = await metricsService.createVisit({ page: 'home', viewId: VIEW });

    expect(result).toEqual({ outcome: 'duplicate' });
    expect(visitFindUnique).toHaveBeenCalledWith({
      where: { viewId: VIEW },
      select: { id: true },
    });
    expect(loggerMock.error).not.toHaveBeenCalled();
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Duplicate visit ignored',
      expect.objectContaining({ confirmedBy: 'read' }),
    );
  });

  it('P2002 без имени поля + строки нет → не подтверждено: пробрасывает (error case)', async () => {
    visitCreate.mockRejectedValue(p2002(undefined));
    visitFindUnique.mockResolvedValue(null);

    await expect(metricsService.createVisit({ page: 'home', viewId: VIEW })).rejects.toThrow();
    expect(loggerMock.error).toHaveBeenCalledWith('Failed to create visit', expect.anything());
    expect(loggerMock.info).not.toHaveBeenCalledWith('Duplicate visit ignored', expect.anything());
  });

  it('P2002 без имени поля + проверочное чтение упало → пробрасывает исходную ошибку (error case)', async () => {
    visitCreate.mockRejectedValue(p2002(undefined));
    visitFindUnique.mockRejectedValue(new Error('read failed'));

    await expect(metricsService.createVisit({ page: 'home', viewId: VIEW })).rejects.toThrow(
      /prisma\.visit\.create/,
    );
    expect(loggerMock.error).toHaveBeenCalledWith('Failed to create visit', expect.anything());
  });

  it('конфликт по viewId, но в параметрах viewId нет → не классифицируется как повтор (edge case)', async () => {
    visitCreate.mockRejectedValue(p2002(['viewId']));

    await expect(metricsService.createVisit({ page: 'home' })).rejects.toThrow();
    expect(loggerMock.error).toHaveBeenCalledWith('Failed to create visit', expect.anything());
  });

  it('не-P2002 ошибка БД → пробрасывает, без попыток подтверждения (error case)', async () => {
    visitCreate.mockRejectedValue(
      Object.assign(new Error('Can\'t reach database'), { code: 'P1001' }),
    );

    await expect(metricsService.createVisit({ page: 'home', viewId: VIEW })).rejects.toThrow(
      /reach database/,
    );
    expect(visitFindUnique).not.toHaveBeenCalled();
    expect(loggerMock.error).toHaveBeenCalledWith('Failed to create visit', expect.anything());
  });

  it('гонка: 10 одновременных enter с одним viewId → 1 created и 9 duplicate, без ошибок', async () => {
    let attempts = 0;
    visitCreate.mockImplementation(
      () =>
        new Promise((resolve, reject) => {
          attempts += 1;
          const mine = attempts;
          // Все 10 вызовов стартуют до первого разрешения — как реальная гонка INSERT.
          setTimeout(() => {
            if (mine === 1) resolve({ id: 'vis-winner', createdAt: new Date() });
            else reject(p2002(['viewId']));
          }, 5);
        }),
    );

    const results = await Promise.all(
      Array.from({ length: 10 }, () => metricsService.createVisit({ page: 'home', viewId: VIEW })),
    );

    expect(visitCreate).toHaveBeenCalledTimes(10);
    expect(results.filter((r) => r.outcome === 'created')).toHaveLength(1);
    expect(results.filter((r) => r.outcome === 'duplicate')).toHaveLength(9);
    expect(loggerMock.error).not.toHaveBeenCalled();
  });

  it('старый формат без viewId: два enter → две независимые записи (без дедупликации)', async () => {
    visitCreate
      .mockResolvedValueOnce({ id: 'legacy-1', createdAt: new Date() })
      .mockResolvedValueOnce({ id: 'legacy-2', createdAt: new Date() });

    const [a, b] = await Promise.all([
      metricsService.createVisit({ page: 'home' }),
      metricsService.createVisit({ page: 'home' }),
    ]);

    expect(a).toEqual({
      outcome: 'created',
      visit: { id: 'legacy-1', createdAt: expect.any(Date) },
    });
    expect(b).toEqual({
      outcome: 'created',
      visit: { id: 'legacy-2', createdAt: expect.any(Date) },
    });
    expect(visitCreate).toHaveBeenCalledTimes(2);
  });
});

describe('признаки ошибки уникальности (чистые функции)', () => {
  it('isViewIdUniqueConflict: true только для P2002 ровно по viewId', () => {
    expect(isViewIdUniqueConflict(p2002(['viewId']))).toBe(true);
    expect(isViewIdUniqueConflict(p2002(['id']))).toBe(false);
    expect(isViewIdUniqueConflict(p2002(['sessionId', 'viewId']))).toBe(false);
    expect(isViewIdUniqueConflict(p2002([]))).toBe(false);
    expect(isViewIdUniqueConflict(p2002(undefined))).toBe(false);
    expect(isViewIdUniqueConflict(new Error('Unique constraint failed'))).toBe(false);
    expect(isViewIdUniqueConflict(null)).toBe(false);
    expect(isViewIdUniqueConflict('P2002')).toBe(false);
    expect(isViewIdUniqueConflict(undefined)).toBe(false);
  });

  it('getUniqueConflictTarget: null — не P2002, undefined — поле неизвестно', () => {
    expect(getUniqueConflictTarget(p2002(['viewId']))).toEqual(['viewId']);
    expect(getUniqueConflictTarget(p2002(undefined))).toBeUndefined();
    expect(getUniqueConflictTarget({ code: 'P2002', meta: {} })).toBeUndefined();
    expect(getUniqueConflictTarget({ code: 'P2002', meta: null })).toBeUndefined();
    expect(getUniqueConflictTarget({ code: 'P2002', meta: { target: 'viewId' } })).toBeNull();
    expect(getUniqueConflictTarget({ code: 'P2002' })).toBeUndefined();
    expect(getUniqueConflictTarget({ code: 'P1001', meta: { target: ['viewId'] } })).toBeNull();
    expect(getUniqueConflictTarget(42)).toBeNull();
    expect(getUniqueConflictTarget({ code: 'P2002', meta: { target: ['a', 7] } })).toEqual(['a', '7']);
  });
});

describe('metricsService.applyLeave (ADR-014)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('обновляет dwellMs по viewId и логирует (happy path)', async () => {
    visitUpdateMany.mockResolvedValue({ count: 1 });

    await metricsService.applyLeave({ viewId: 'view-abcdef01', dwellMs: 15_000 });

    expect(visitUpdateMany).toHaveBeenCalledWith({
      where: { viewId: 'view-abcdef01' },
      data: { dwellMs: 15_000 },
    });
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Visit leave applied',
      expect.objectContaining({ operation: 'metricsService.applyLeave', updated: 1 }),
    );
  });

  it('viewId не найден → не ошибка, 0 обновлений (edge case)', async () => {
    visitUpdateMany.mockResolvedValue({ count: 0 });

    await expect(
      metricsService.applyLeave({ viewId: 'view-none123', dwellMs: 1000 }),
    ).resolves.toBeUndefined();
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Visit leave applied',
      expect.objectContaining({ updated: 0 }),
    );
  });

  it('бросает и логирует ошибку при сбое БД (error case)', async () => {
    visitUpdateMany.mockRejectedValue(new Error('DB down'));
    await expect(
      metricsService.applyLeave({ viewId: 'view-abcdef01', dwellMs: 1000 }),
    ).rejects.toThrow('DB down');
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Failed to apply visit leave',
      expect.objectContaining({ operation: 'metricsService.applyLeave' }),
    );
  });
});

describe('metricsService.getMetrics', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('агрегирует метрики сегодня/неделя/месяц без заявок (happy path)', async () => {
    visitFindMany.mockResolvedValue([{ ip: '1.1.1.1' }, { ip: '2.2.2.2' }]);
    clickCount.mockResolvedValue(5);

    const result = await metricsService.getMetrics();

    expect(result.visitors).toEqual({ today: 2, week: 2, month: 2 });
    expect(result.clicks.today).toBe(5);
    // Метрики заявок удалены из ответа (форма заявки скрыта).
    expect(result).not.toHaveProperty('orders');
    expect(clickCount).toHaveBeenCalledTimes(3);
    expect(clickCount).toHaveBeenCalledTimes(3);
    expect(visitFindMany).toHaveBeenCalledTimes(3);
    expect(clickFindMany).not.toHaveBeenCalled();
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Business metrics aggregated',
      expect.objectContaining({ operation: 'metricsService.getMetrics', visitorsToday: 2 }),
    );
  });

  it('исключает ip "unknown" из посетителей (edge case)', async () => {
    visitFindMany.mockResolvedValue([{ ip: 'unknown' }, { ip: '9.9.9.9' }]);
    clickCount.mockResolvedValue(0);

    const result = await metricsService.getMetrics();
    expect(result.visitors.today).toBe(1);
  });

  it('посетители считаются из Visit даже при 0 заявок и 0 кликов (регрессия ADR-002)', async () => {
    visitFindMany.mockResolvedValue([{ ip: '3.3.3.3' }]);
    clickCount.mockResolvedValue(0);

    const result = await metricsService.getMetrics();
    expect(result.visitors.today).toBe(1);
    expect(result.clicks.today).toBe(0);
  });

  it('бросает и логирует ошибку при сбое БД (error case)', async () => {
    clickCount.mockRejectedValue(new Error('DB down'));
    await expect(metricsService.getMetrics()).rejects.toThrow('DB down');
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Failed to aggregate business metrics',
      expect.objectContaining({ operation: 'metricsService.getMetrics' }),
    );
  });
});
import { describe, it, expect } from 'vitest';
import { getInstancePort, DEFAULT_INSTANCE_PORT } from '@/lib/instance-port';

describe('getInstancePort (порт экземпляра для /api/health, ADR-017)', () => {
  it('возвращает PORT из окружения (happy path)', () => {
    expect(getInstancePort({ PORT: '3001' })).toBe(3001);
    expect(getInstancePort({ PORT: '3003' })).toBe(3003);
    expect(getInstancePort({ PORT: '3000' })).toBe(3000);
  });

  it('границы диапазона портов (edge case)', () => {
    expect(getInstancePort({ PORT: '1' })).toBe(1);
    expect(getInstancePort({ PORT: '65535' })).toBe(65535);
    expect(getInstancePort({ PORT: '0' })).toBe(DEFAULT_INSTANCE_PORT);
    expect(getInstancePort({ PORT: '65536' })).toBe(DEFAULT_INSTANCE_PORT);
  });

  it('обрезает пробелы вокруг числа (edge case)', () => {
    expect(getInstancePort({ PORT: ' 3001 ' })).toBe(3001);
  });

  it('некорректные значения → дефолт 3000 (error cases)', () => {
    for (const bad of ['', '  ', 'abc', '-5', '3001.5', '3001abc', '0x10', '1e3', 'Infinity', 'NaN']) {
      expect(getInstancePort({ PORT: bad }), `PORT=${JSON.stringify(bad)}`).toBe(DEFAULT_INSTANCE_PORT);
    }
  });

  it('PORT не задан → дефолт 3000 (edge case)', () => {
    expect(getInstancePort({})).toBe(DEFAULT_INSTANCE_PORT);
    expect(DEFAULT_INSTANCE_PORT).toBe(3000);
  });
});

import { describe, it, expect, beforeEach, vi } from 'vitest';
import { orderSchema, type OrderSchemaInput } from '@/lib/validators/order';

describe('orderSchema', () => {
  const valid = {
    name: 'Иван',
    phone: '+7 (999) 123-45-67',
    addressFrom: 'МКАД 50 км',
    addressTo: 'Москва, ул. Тверская, 1',
    serviceType: 'light_vehicle' as const,
    consent: true as const,
  };

  it('проходит для валидных данных и нормализует телефон (happy path)', () => {
    const res = orderSchema.parse(valid);
    expect(res.phone).toBe('+79991234567');
    expect(res.consent).toBe(true);
    expect(res.addressFrom).toBe('МКАД 50 км');
    expect(res.addressTo).toBe('Москва, ул. Тверская, 1');
  });

  it('проходит без addressTo — доставка необязательна (happy path)', () => {
    const { addressTo: _omit, ...withoutTo } = valid;
    const res = orderSchema.parse(withoutTo);
    expect(res.addressTo).toBeUndefined();
  });

  it('пустая строка addressTo превращается в undefined (edge case)', () => {
    const res = orderSchema.parse({ ...valid, addressTo: '   ' });
    expect(res.addressTo).toBeUndefined();
  });

  it('тип: addressTo — НЕобязательный ключ объекта (регрессия zod 4)', () => {
    // Проверяется на этапе `tsc`: объект без addressTo должен быть присваиваем
    // типу вывода схемы. Если `.optional()` снова окажется до `.transform()`,
    // ключ станет обязательным и tsc (а с ним next build) упадёт на этой строке.
    const value: OrderSchemaInput = {
      name: 'Иван',
      phone: '+79991234567',
      addressFrom: 'МКАД 50 км',
      serviceType: 'light_vehicle',
      consent: true,
    };
    expect(value.addressTo).toBeUndefined();
    const parsed = orderSchema.parse(value);
    expect(parsed).toEqual({ ...value, addressTo: undefined });
  });

  // Проектные сообщения попадают в тело 400-ответа API (details[].message) —
  // формулировки обязаны сохраняться при смене версии zod.
  it('сохраняет проектные сообщения валидации (контракт 400-ответа)', () => {
    const cases: Array<[Partial<typeof valid>, RegExp]> = [
      [{ phone: '12345' }, /неверный формат российского номера/i],
      [{ serviceType: 'unknown' as unknown as 'light_vehicle' }, /выберите тип услуги/i],
      [{ consent: false as unknown as true }, /согласие на обработку персональных данных/i],
      [{ addressTo: 'а'.repeat(201) }, /слишком длинный адрес/i],
      [{ name: 'И' }, /минимум 2 символа/i],
    ];
    for (const [patch, expected] of cases) {
      const r = orderSchema.safeParse({ ...valid, ...patch });
      expect(r.success, `ожидалась ошибка для ${JSON.stringify(patch)}`).toBe(false);
      if (!r.success) {
        expect(
          r.error.issues.some((i) => expected.test(i.message)),
          `сообщение ${expected} для ${JSON.stringify(patch)}`,
        ).toBe(true);
      }
    }
  });

  it('отвергает короткое имя', () => {
    const r = orderSchema.safeParse({ ...valid, name: 'И' });
    expect(r.success).toBe(false);
  });

  it('отвергает слишком длинное имя (edge case)', () => {
    const r = orderSchema.safeParse({ ...valid, name: 'а'.repeat(101) });
    expect(r.success).toBe(false);
  });

  it('отвергает невалидный телефон', () => {
    const r = orderSchema.safeParse({ ...valid, phone: '12345' });
    expect(r.success).toBe(false);
  });

  it('отвергает пустой адрес «Откуда забрать»', () => {
    const r = orderSchema.safeParse({ ...valid, addressFrom: '' });
    expect(r.success).toBe(false);
  });

  it('отвергает короткий адрес «Откуда забрать» (edge case)', () => {
    const r = orderSchema.safeParse({ ...valid, addressFrom: 'МК' });
    expect(r.success).toBe(false);
  });

  it('отвергает слишком длинный addressTo (edge case)', () => {
    const r = orderSchema.safeParse({ ...valid, addressTo: 'а'.repeat(201) });
    expect(r.success).toBe(false);
  });

  it('отвергает неизвестный serviceType', () => {
    const r = orderSchema.safeParse({ ...valid, serviceType: 'unknown' });
    expect(r.success).toBe(false);
  });

  it('отвергает удалённый serviceType «fuel» (регрессия)', () => {
    const r = orderSchema.safeParse({ ...valid, serviceType: 'fuel' });
    expect(r.success).toBe(false);
  });

  it('отвергает отсутствие согласия (152-ФЗ)', () => {
    const r = orderSchema.safeParse({ ...valid, consent: false });
    expect(r.success).toBe(false);
  });

  it('обрезает пробелы в полях', () => {
    const res = orderSchema.parse({
      ...valid,
      name: '  Иван  ',
      addressFrom: '  МКАД  ',
      addressTo: '  Тверская 1  ',
    });
    expect(res.name).toBe('Иван');
    expect(res.addressFrom).toBe('МКАД');
    expect(res.addressTo).toBe('Тверская 1');
  });

  it('даёт понятное сообщение для адреса «Откуда забрать»', () => {
    const r = orderSchema.safeParse({
      name: 'Иван',
      phone: '+7 (999) 123-45-67',
      addressFrom: '',
      serviceType: 'light_vehicle',
      consent: true,
    });
    expect(r.success).toBe(false);
    if (!r.success) {
      const addrIssue = r.error.issues.find((i) => i.path[0] === 'addressFrom');
      expect(addrIssue?.message).toMatch(/откуда забрать/i);
    }
  });
});

describe('orderSchema — сообщения об ошибках', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('даёт понятное сообщение для имени', () => {
    const r = orderSchema.safeParse({ name: '', phone: '', addressFrom: '', serviceType: 'light_vehicle', consent: true });
    expect(r.success).toBe(false);
    if (!r.success) {
      const nameIssue = r.error.issues.find((i) => i.path[0] === 'name');
      expect(nameIssue?.message).toMatch(/имя/i);
    }
  });
});

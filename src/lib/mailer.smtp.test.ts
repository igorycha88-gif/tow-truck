import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import net from 'node:net';

// Интеграционный тест отправки почты через НАСТОЯЩИЙ nodemailer (TASK-BCK-002):
// письмо уходит по сокету в локальный SMTP-приёмник. Проверяем то, что мок
// transport'а в mailer.test.ts проверить не может: конверт (MAIL FROM / RCPT TO),
// что получатели — только NOTIFY_EMAIL (поля заявки не могут добавить адресата),
// содержимое письма и обработку ошибок SMTP.

const { loggerMock } = vi.hoisted(() => ({
  loggerMock: {
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
    debug: vi.fn(),
  },
}));

vi.mock('@/lib/logger', () => ({ logger: loggerMock }));

import { sendOrderEmail } from '@/lib/mailer';
import { formatPhone } from '@/lib/utils';

const ENV_KEYS = ['SMTP_HOST', 'SMTP_PORT', 'SMTP_USER', 'SMTP_PASSWORD', 'SMTP_FROM', 'NOTIFY_EMAIL'] as const;
const savedEnv: Record<string, string | undefined> = {};

type Captured = { mailFrom?: string; rcptTo: string[]; data: string };

/** Минимальный SMTP-сервер: EHLO/HELO, MAIL, RCPT, DATA, QUIT/RSET/NOOP. */
function startSmtpSink(opts: { rejectRcpt?: boolean } = {}): Promise<{ port: number; received: Captured[]; close: () => Promise<void> }> {
  const received: Captured[] = [];
  const sockets = new Set<net.Socket>();
  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => undefined);
    // latin1: байты письма 1:1 → конверт и заголовки читаются как есть.
    socket.setEncoding('latin1');
    let current: Captured = { rcptTo: [], data: '' };
    let inData = false;
    let buffer = '';

    socket.write('220 sink ESMTP\r\n');
    socket.on('data', (chunk: string) => {
      buffer += chunk;
      for (;;) {
        if (inData) {
          const end = buffer.indexOf('\r\n.\r\n');
          if (end === -1) return;
          current.data += buffer.slice(0, end + 2);
          buffer = buffer.slice(end + 5);
          inData = false;
          received.push(current);
          current = { rcptTo: [], data: '' };
          socket.write('250 2.0.0 OK: queued\r\n');
          continue;
        }
        const idx = buffer.indexOf('\r\n');
        if (idx === -1) return;
        const line = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);
        const cmd = line.toUpperCase();
        if (cmd.startsWith('EHLO') || cmd.startsWith('HELO')) {
          // Без STARTTLS и AUTH: nodemailer не пытается шифровать/логиниться.
          socket.write('250-sink\r\n250-SIZE 10485760\r\n250 HELP\r\n');
        } else if (cmd.startsWith('MAIL FROM')) {
          current.mailFrom = line.slice(10).trim();
          socket.write('250 2.1.0 OK\r\n');
        } else if (cmd.startsWith('RCPT TO')) {
          if (opts.rejectRcpt) {
            socket.write('550 5.1.1 User unknown\r\n');
          } else {
            current.rcptTo.push(line.slice(8).trim());
            socket.write('250 2.1.5 OK\r\n');
          }
        } else if (cmd.startsWith('DATA')) {
          socket.write('354 End data with <CR><LF>.<CR><LF>\r\n');
          inData = true;
        } else if (cmd.startsWith('QUIT')) {
          socket.write('221 Bye\r\n');
          socket.end();
          return;
        } else {
          socket.write('250 OK\r\n');
        }
      }
    });
  });

  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const address = server.address();
      const port = typeof address === 'object' && address ? address.port : 0;
      resolve({
        port,
        received,
        close: () =>
          new Promise<void>((done) => {
            for (const s of sockets) s.destroy();
            server.close(() => done());
          }),
      });
    });
  });
}

/** Декодирует encoded-words в заголовках (=?UTF-8?B?…?= / ?Q?…?=). */
function decodeEncodedWords(text: string): string {
  return text.replace(/=\?UTF-8\?([BQ])\?([^?]*)\?=/gi, (_m, enc: string, payload: string) => {
    if (enc.toUpperCase() === 'B') return Buffer.from(payload, 'base64').toString('utf8');
    return Buffer.from(
      payload.replace(/_/g, ' ').replace(/=([0-9A-F]{2})/gi, (_s, h: string) => String.fromCharCode(parseInt(h, 16))),
      'latin1',
    ).toString('utf8');
  });
}

/** Читаемый блок заголовков: unfold (RFC 5322) + склейка соседних encoded-words
 *  (RFC 2047: пробел между парой encoded-words игнорируется) + декодирование. */
function decodeHeaderBlock(block: string): string {
  const unfolded = block.replace(/\r\n[ \t]+/g, ' ');
  const joined = unfolded.replace(/\?=(\s+)=\?UTF-8\?/gi, '?==?UTF-8?');
  return decodeEncodedWords(joined);
}

function rawHeaders(data: string): string {
  return data.slice(0, data.indexOf('\r\n\r\n'));
}

/** Декодирует тело письма с учётом Content-Transfer-Encoding каждой части. */
function decodeBody(raw: string): string {
  let out = '';
  let encoding: '7bit' | 'qp' | 'base64' = '7bit';
  let inHeaders = true;
  let body: string[] = [];
  const flush = () => {
    const text = body.join(encoding === 'base64' ? '' : '\n');
    if (encoding === 'base64') out += Buffer.from(text, 'base64').toString('utf8');
    else if (encoding === 'qp') {
      out += Buffer.from(
        text.replace(/=\n/g, '').replace(/=([0-9A-F]{2})/gi, (_s, h: string) => String.fromCharCode(parseInt(h, 16))),
        'latin1',
      ).toString('utf8');
    } else out += text;
    out += '\n';
    body = [];
  };
  for (const line of raw.split('\r\n')) {
    if (/^--[-\w]+(--)?$/.test(line.trim()) || line.startsWith('--')) {
      if (!inHeaders) flush();
      inHeaders = true;
      encoding = '7bit';
      continue;
    }
    if (inHeaders) {
      if (line === '') {
        inHeaders = false;
        continue;
      }
      const m = /^Content-Transfer-Encoding:\s*(\S+)/i.exec(line);
      if (m) {
        const value = m[1].toLowerCase();
        if (value === 'quoted-printable') encoding = 'qp';
        else if (value === 'base64') encoding = 'base64';
        else encoding = '7bit';
      }
      continue;
    }
    body.push(line);
  }
  if (!inHeaders) flush();
  return out;
}

const order = {
  orderId: 'cmd-smtp-1',
  number: '20261217-3',
  name: 'Иван',
  phone: '+79991234567',
  addressFrom: 'МКАД 50 км',
  addressTo: 'Москва, ул. Тверская, 1',
  serviceType: 'light_vehicle',
  consent: true,
} as const;

describe('sendOrderEmail — реальный SMTP-сеанс (nodemailer 10)', () => {
  let sink: Awaited<ReturnType<typeof startSmtpSink>> | null = null;

  function setEnv(port: number) {
    process.env.SMTP_HOST = '127.0.0.1';
    process.env.SMTP_PORT = String(port);
    process.env.SMTP_USER = 'robot@example.com';
    process.env.SMTP_PASSWORD = 'secret-pass';
    process.env.SMTP_FROM = 'Эвакуация <orders@example.com>';
    process.env.NOTIFY_EMAIL = 'ops1@example.com, ops2@example.com';
  }

  beforeEach(() => {
    for (const k of ENV_KEYS) {
      savedEnv[k] = process.env[k];
      delete process.env[k];
    }
    vi.clearAllMocks();
  });

  afterEach(async () => {
    if (sink) await sink.close();
    sink = null;
    for (const k of ENV_KEYS) {
      if (savedEnv[k] === undefined) delete process.env[k];
      else process.env[k] = savedEnv[k];
    }
  });

  it('доставляет письмо: конверт и получатели — ровно NOTIFY_EMAIL (happy path)', async () => {
    sink = await startSmtpSink();
    setEnv(sink.port);

    const result = await sendOrderEmail(order);

    expect(result).toEqual({ ok: true });
    expect(sink.received).toHaveLength(1);
    const mail = sink.received[0];
    // Конверт: отправитель — SMTP_FROM, получатели — оба адреса NOTIFY_EMAIL.
    expect(mail.mailFrom).toContain('orders@example.com');
    expect(mail.rcptTo).toHaveLength(2);
    expect(mail.rcptTo[0]).toBe('<ops1@example.com>');
    expect(mail.rcptTo[1]).toBe('<ops2@example.com>');
    expect(loggerMock.error).not.toHaveBeenCalled();
    expect(loggerMock.info).toHaveBeenCalledWith(
      'Order email sent',
      expect.objectContaining({ operation: 'mailer.send', orderId: 'cmd-smtp-1', recipients: 2 }),
    );
  });

  it('содержимое письма: номер, телефон, адреса, услуга (happy path)', async () => {
    sink = await startSmtpSink();
    setEnv(sink.port);

    await sendOrderEmail(order);

    const raw = sink.received[0].data;
    const headers = decodeHeaderBlock(rawHeaders(raw));
    const body = decodeBody(raw);
    expect(headers).toContain('Новая заявка на эвакуацию №20261217-3');
    expect(headers).toContain('ops1@example.com');
    expect(headers).toContain('ops2@example.com');
    for (const expected of ['Иван', formatPhone(order.phone), 'МКАД 50 км', 'Москва, ул. Тверская, 1', 'cmd-smtp-1']) {
      expect(body, `тело содержит «${expected}»`).toContain(expected);
    }
  });

  it('поля заявки не могут добавить получателя: в конверте только NOTIFY_EMAIL (инъекция)', async () => {
    sink = await startSmtpSink();
    setEnv(sink.port);

    const result = await sendOrderEmail({
      ...order,
      name: 'Evil <attacker@evil.example>',
      addressFrom: 'a@evil.example, x@evil.example',
      addressTo: 'Cc: hidden@evil.example',
    });

    expect(result).toEqual({ ok: true });
    const mail = sink.received[0];
    expect(mail.rcptTo).toEqual(['<ops1@example.com>', '<ops2@example.com>']);
    // В заголовках письма нет добавленных Cc/Bcc и чужого адреса в поле To.
    const headerBlock = decodeHeaderBlock(rawHeaders(mail.data));
    expect(headerBlock).not.toMatch(/^Cc:/im);
    expect(headerBlock).not.toMatch(/^Bcc:/im);
    expect(headerBlock.match(/^To:.*$/m)?.[0]).toBe('To: ops1@example.com, ops2@example.com');
  });

  it('SMTP отклоняет получателя (550) → {ok:false, SMTP_ERROR}, без исключения (error case)', async () => {
    sink = await startSmtpSink({ rejectRcpt: true });
    setEnv(sink.port);

    const result = await sendOrderEmail(order);

    expect(result).toEqual({ ok: false, reason: 'SMTP_ERROR' });
    expect(sink.received).toHaveLength(0);
    expect(loggerMock.error).toHaveBeenCalledWith(
      'Order email failed',
      expect.objectContaining({ operation: 'mailer.send', orderId: 'cmd-smtp-1' }),
    );
  });

  it('SMTP-сервер недоступен (соединение отклонено) → {ok:false, SMTP_ERROR} (error case)', async () => {
    // Освобождаем порт: приёмник закрыт, соединение будет отклонено ядром.
    const probe = net.createServer();
    const port: number = await new Promise((resolve) => probe.listen(0, '127.0.0.1', () => resolve((probe.address() as net.AddressInfo).port)));
    await new Promise<void>((done) => probe.close(() => done()));
    setEnv(port);

    const result = await sendOrderEmail(order);

    expect(result).toEqual({ ok: false, reason: 'SMTP_ERROR' });
    expect(loggerMock.error).toHaveBeenCalledWith('Order email failed', expect.anything());
  });

  it('SMTP не настроен → письмо не отправляется, причина NOT_CONFIGURED (edge case)', async () => {
    sink = await startSmtpSink();
    // Только host: user/pass/from/to отсутствуют.
    process.env.SMTP_HOST = '127.0.0.1';
    process.env.SMTP_PORT = String(sink.port);

    const result = await sendOrderEmail(order);

    expect(result).toEqual({ ok: false, reason: 'NOT_CONFIGURED' });
    expect(sink.received).toHaveLength(0);
    expect(loggerMock.warn).toHaveBeenCalledWith('SMTP not configured, skipping email', expect.anything());
  });
});

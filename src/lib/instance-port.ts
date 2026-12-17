// Порт, на котором работает ЭТОТ экземпляр приложения (ADR-017, TASK-INF-004).
// Blue-Green деплой запускает BLUE на 3001 и GREEN на 3003; /api/health
// отдаёт port, чтобы скрипт сверил: nginx обслуживает именно ту сторону,
// на которую он переключился (см. deploy/blue-green-deploy.sh → smoke).
//
// Экспорт не из route-файла: Next.js разрешает в route.ts только HTTP-методы.

export const DEFAULT_INSTANCE_PORT = 3000;

/** PORT из окружения → целое 1..65535; иначе (нет, мусор, вне диапазона) — 3000. */
export function getInstancePort(env: Record<string, string | undefined> = process.env): number {
  const raw = env.PORT?.trim();
  if (!raw || !/^\d+$/.test(raw)) return DEFAULT_INSTANCE_PORT;
  const parsed = Number(raw);
  return Number.isInteger(parsed) && parsed >= 1 && parsed <= 65535 ? parsed : DEFAULT_INSTANCE_PORT;
}

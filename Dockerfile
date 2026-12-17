# ─── deps ───
# Используем slim (debian) вместо alpine: Prisma engine требует совместимый OpenSSL,
# а alpine 3.19+ имеет openssl 3.x, под который Prisma генерирует неподходящий engine.
FROM node:20-slim AS deps
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates wget && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY package.json package-lock.json* ./
COPY prisma ./prisma
RUN npm ci --include=dev

# ─── dev (локальная разработка через docker-compose.dev.yml) ───
FROM node:20-slim AS dev
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates wget && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY --from=deps /app/package.json ./package.json
COPY . .
RUN npx prisma generate
EXPOSE 3000
CMD ["npm", "run", "dev"]

# ─── builder (production-сборка) ───
FROM node:20-slim AS builder
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
ENV NEXT_TELEMETRY_DISABLED=1
# NEXT_PUBLIC_* переменные инлайнятся в код при `next build` (недоступны в рантайме
# для статически прендеренных страниц). Пробрасываем как build-arg (см.
# docker-publish.yml). Дефолты — для локальной сборки.
ARG NEXT_PUBLIC_SITE_URL=http://localhost:3000
ENV NEXT_PUBLIC_SITE_URL=$NEXT_PUBLIC_SITE_URL
# ID Яндекс.Метрики: без него статический HTML главной не содержит счётчик
# (ЧТЗ_Метрика_прод_и_WAF_боты; runtime env не влияет на прендер из сборки).
ARG NEXT_PUBLIC_METRIKA_ID=
ENV NEXT_PUBLIC_METRIKA_ID=$NEXT_PUBLIC_METRIKA_ID
RUN npx prisma generate && npm run build

# ─── runner (production-образ) ───
FROM node:20-slim AS runner
RUN apt-get update && apt-get install -y --no-install-recommends openssl ca-certificates && rm -rf /var/lib/apt/lists/*
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
RUN addgroup --system --gid 1001 nodejs && adduser --system --uid 1001 nextjs
# Healthcheck (ADR-017, TASK-INF-004): Docker переводит контейнер в healthy/unhealthy,
# Blue-Green скрипт ждёт healthy перед переключением трафика и оповещает об
# unhealthy (restart-политика сама зависший процесс не перезапускает). Порт — из
# PORT (3001 BLUE / 3003 GREEN); node уже есть в образе — без доп. пакетов.
HEALTHCHECK --interval=15s --timeout=5s --start-period=40s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
COPY --from=builder /app/public ./public
COPY --from=builder --chown=nextjs:nodejs /app/.next ./.next
COPY --from=builder /app/node_modules ./node_modules
COPY --from=builder /app/package.json ./package.json
COPY --from=builder /app/prisma ./prisma
# Production entrypoint: prisma migrate deploy → next start (PIPELINE_PROD.js → DP4)
COPY --from=builder /app/deploy/docker-entrypoint.sh /app/docker-entrypoint.sh
RUN chmod +x /app/docker-entrypoint.sh
USER nextjs
EXPOSE 3000
ENTRYPOINT ["/app/docker-entrypoint.sh"]

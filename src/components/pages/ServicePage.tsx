import Link from 'next/link';
import { CheckCircle2, Phone, ArrowRight } from 'lucide-react';
import { Card } from '@/components/ui/card';
import { buttonVariants } from '@/components/ui/button';
import { Breadcrumbs } from '@/components/seo/Breadcrumbs';
import { JsonLd } from '@/components/seo/JsonLd';
import { servicePageGraphLd } from '@/lib/seo/json-ld';
import { breadcrumbItemsFor, breadcrumbGraphItemsFor } from '@/lib/seo/breadcrumbs';
import { getLandingPage } from '@/config/geo';
import { servicePagePriceLabel } from '@/config/service-pages';
import { company, trustStats } from '@/config/company';
import { cn } from '@/lib/utils';
import type { BreadcrumbItem } from '@/types';
import type { ServicePageConfig } from '@/types/service-page';

// Универсальный шаблон посадочной SEO-страницы (ЧТЗ_SEO_Рост_позиций, ЭПИК-2; ADR-003 — гео).
// Server Component (SSG). Разметка одна, контент — из конфига страницы.
// Структура: H1 → лид → «Что входит» → цена → шаги → FAQ → CTA → перелинковка.
// Клики по телефону/услугам трекаются делегированно (ClickEventsTracker).
// EV-T8: один @graph (WebPage + Service + FAQPage + BreadcrumbList) вместо
// отдельных скриптов; сквозные Organization/WebSite/LocalBusiness — в layout.

export function ServicePage({ page }: { page: ServicePageConfig }) {
  const relatedPages = page.related
    .map((slug) => getLandingPage(slug))
    .filter((p): p is ServicePageConfig => Boolean(p));
  const priceLabel = servicePagePriceLabel(page.price);

  // Хлебные крошки по требованиям Яндекса (TASK-Я-02): короткие имена
  // (breadcrumbName ≤40 симв.), единый построитель для видимых и JSON-LD.
  const breadcrumbItems: BreadcrumbItem[] = breadcrumbItemsFor(page);
  const breadcrumbGraphItems: BreadcrumbItem[] = breadcrumbGraphItemsFor(page);

  return (
    <article>
      {/* JSON-LD (EV-T8): WebPage + Service (Offer из единого источника) + FAQPage + BreadcrumbList */}
      <JsonLd data={servicePageGraphLd(page, breadcrumbGraphItems)} />

      <Breadcrumbs items={breadcrumbItems} />

      {/* H1 + лид-абзацы с УТП */}
      <header className="container pb-4 pt-2">
        <h1 className="max-w-3xl text-3xl font-extrabold tracking-tight sm:text-4xl">
          {page.h1}
        </h1>
        <p className="mt-3 flex flex-wrap items-center gap-2 text-sm text-muted-foreground">
          <span className="rounded-full bg-accent/10 px-3 py-1 font-semibold text-accent">
            Подача {trustStats.responseMinutes} минут
          </span>
          <span className="rounded-full bg-accent/10 px-3 py-1 font-semibold text-accent">
            Работаем 24/7
          </span>
          <span className="rounded-full bg-accent/10 px-3 py-1 font-semibold text-accent">
            {priceLabel}
          </span>
        </p>
        <div className="mt-5 max-w-3xl space-y-4 text-lg leading-relaxed text-muted-foreground">
          {page.lead.map((paragraph) => (
            <p key={paragraph.slice(0, 40)}>{paragraph}</p>
          ))}
        </div>
        <div className="mt-6 flex flex-col gap-3 sm:flex-row">
          <a
            href={company.phoneHref}
            data-page="service_page"
            className={cn(buttonVariants({ size: 'lg' }), 'gap-2')}
          >
            <Phone className="h-5 w-5" /> Заказать эвакуатор
          </a>
          <a
            href={company.phoneHref}
            data-page="service_page"
            className={cn(buttonVariants({ variant: 'secondary', size: 'lg' }))}
          >
            {company.phone}
          </a>
        </div>
      </header>

      {/* Доп. H2-секции спецформата (EV-07 цены, EV-08 сравнение): таблицы, списки, CTA */}
      {page.sections?.map((section) => (
        <section
          key={section.id}
          className="py-12 md:py-16"
          aria-labelledby={`${page.slug}-${section.id}`}
        >
          <div className="container">
            <h2
              id={`${page.slug}-${section.id}`}
              className="text-2xl font-bold tracking-tight sm:text-3xl"
            >
              {section.title}
            </h2>
            {section.paragraphs && (
              <div className="mt-5 max-w-3xl space-y-4 leading-relaxed text-muted-foreground">
                {section.paragraphs.map((p) => (
                  <p key={p.slice(0, 40)}>{p}</p>
                ))}
              </div>
            )}
            {section.bullets && (
              <ul className="mt-6 max-w-3xl space-y-3" aria-label={section.title}>
                {section.bullets.map((b) => (
                  <li key={b} className="flex gap-2.5 leading-relaxed text-muted-foreground">
                    <CheckCircle2
                      className="mt-0.5 h-5 w-5 shrink-0 text-accent"
                      aria-hidden="true"
                    />
                    <span>{b}</span>
                  </li>
                ))}
              </ul>
            )}
            {section.table && (
              <>
                <div className="mt-8 max-w-4xl overflow-x-auto rounded-xl border border-border bg-card">
                  <table className="w-full min-w-[560px] text-left text-sm">
                    <thead className="bg-muted/60">
                      <tr>
                        {section.table.head.map((h) => (
                          <th key={h} scope="col" className="px-4 py-3 font-semibold text-foreground">
                            {h}
                          </th>
                        ))}
                      </tr>
                    </thead>
                    <tbody>
                      {section.table.rows.map((row) => (
                        <tr key={row.join('|')} className="border-t border-border">
                          {row.map((cell) => (
                            <td key={cell} className="px-4 py-3 text-muted-foreground">
                              {cell}
                            </td>
                          ))}
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
                {section.table.note && (
                  <p className="mt-3 max-w-3xl text-sm leading-relaxed text-muted-foreground">
                    {section.table.note}
                  </p>
                )}
              </>
            )}
            {section.cta && (
              <div className="mt-6">
                <a
                  href={company.phoneHref}
                  data-page="service_page"
                  className={cn(buttonVariants({ size: 'lg' }), 'inline-flex gap-2')}
                >
                  <Phone className="h-5 w-5" /> {company.phone}
                </a>
                <p className="mt-3 text-sm text-muted-foreground">
                  Диспетчер на линии 24/7 — сумма и время подачи фиксируются при заказе.
                </p>
              </div>
            )}
          </div>
        </section>
      ))}

      {/* Что входит в услугу */}
      <section className="py-12 md:py-16" aria-labelledby={`${page.slug}-included`}>
        <div className="container">
          <h2 id={`${page.slug}-included`} className="text-2xl font-bold tracking-tight sm:text-3xl">
            {page.includedTitle ?? 'Что входит в услугу'}
          </h2>
          <ul className="mt-8 grid gap-4 sm:grid-cols-2 lg:grid-cols-3" aria-label="Состав услуги">
            {page.included.map((item) => (
              <li key={item.title}>
                <Card className="h-full p-5">
                  <div className="flex items-start gap-3">
                    <CheckCircle2 className="mt-0.5 h-5 w-5 shrink-0 text-accent" aria-hidden="true" />
                    <div>
                      <h3 className="font-semibold text-foreground">{item.title}</h3>
                      <p className="mt-1.5 text-sm leading-relaxed text-muted-foreground">{item.text}</p>
                    </div>
                  </div>
                </Card>
              </li>
            ))}
          </ul>
        </div>
      </section>

      {/* Цена */}
      <section className="py-6 md:py-10" aria-labelledby={`${page.slug}-price`}>
        <div className="container">
          <Card className="mx-auto max-w-3xl border-accent/30 bg-accent/5 p-6 sm:p-8">
            <h2 id={`${page.slug}-price`} className="text-xl font-bold tracking-tight sm:text-2xl">
              Стоимость услуги
            </h2>
            <p className="mt-3 text-3xl font-extrabold text-accent" data-testid="price-label">
              {priceLabel}
            </p>
            {page.priceNote && (
              <p className="mt-4 text-sm leading-relaxed text-muted-foreground">{page.priceNote}</p>
            )}
            <p className="mt-4 text-sm text-muted-foreground">
              Точную стоимость по вашим адресам назовёт оператор — до выезда, без доплат «на месте».
            </p>
          </Card>
        </div>
      </section>

      {/* Как проходит эвакуация */}
      <section className="py-12 md:py-16" aria-labelledby={`${page.slug}-steps`}>
        <div className="container">
          <h2 id={`${page.slug}-steps`} className="text-2xl font-bold tracking-tight sm:text-3xl">
            {page.stepsTitle ?? 'Как проходит эвакуация'}
          </h2>
          <ol className="mt-8 grid gap-4 md:grid-cols-2" aria-label="Этапы выполнения">
            {page.steps.map((step, i) => (
              <li key={step.title}>
                <Card className="h-full p-5">
                  <div className="flex items-start gap-4">
                    <span
                      className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-accent text-base font-bold text-accent-foreground"
                      aria-hidden="true"
                    >
                      {i + 1}
                    </span>
                    <div>
                      <h3 className="font-semibold text-foreground">{step.title}</h3>
                      <p className="mt-1.5 text-sm leading-relaxed text-muted-foreground">{step.text}</p>
                    </div>
                  </div>
                </Card>
              </li>
            ))}
          </ol>
        </div>
      </section>

      {/* FAQ (нативный details, без client JS) */}
      <section className="py-12 md:py-16" aria-labelledby={`${page.slug}-faq`}>
        <div className="container">
          <h2 id={`${page.slug}-faq`} className="text-2xl font-bold tracking-tight sm:text-3xl">
            Частые вопросы
          </h2>
          <ul className="mt-8 max-w-3xl space-y-3" aria-label="Вопросы и ответы">
            {page.faq.map((item) => (
              <li key={item.question}>
                <details className="group rounded-xl border border-border bg-card p-5 [&_summary::-webkit-details-marker]:hidden">
                  <summary className="flex cursor-pointer list-none items-center justify-between gap-4">
                    <h3 className="font-semibold text-foreground">{item.question}</h3>
                    <span
                      className="ml-auto inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-accent/10 text-accent transition-transform group-open:rotate-45"
                      aria-hidden="true"
                    >
                      +
                    </span>
                  </summary>
                  <p className="mt-3 text-sm leading-relaxed text-muted-foreground">{item.answer}</p>
                </details>
              </li>
            ))}
          </ul>
        </div>
      </section>

      {/* CTA заказа (id="order-service" — якорь). Форма заявки убрана: конверсия
          переведена на прямой звонок (tel:). Трекается делегированно (ClickEventsTracker). */}
      <section id="order-service" className="py-12 md:py-16" aria-labelledby={`${page.slug}-order`}>
        <div className="container">
          <div className="mx-auto max-w-3xl text-center">
            <h2 id={`${page.slug}-order`} className="text-2xl font-bold tracking-tight sm:text-3xl">
              Заказать: {page.h1.toLowerCase()}
            </h2>
            <p className="mt-4 text-lg text-muted-foreground">
              Позвоните — оператор назовёт точную стоимость и время подачи.
              Работаем 24/7, без выходных.
            </p>
            <a
              href={company.phoneHref}
              data-page="service_page"
              className={cn(buttonVariants({ size: 'lg' }), 'mt-6 inline-flex gap-2')}
            >
              <Phone className="h-5 w-5" /> {company.phone}
            </a>
            <ul className="mx-auto mt-8 grid max-w-xl gap-2 text-left text-sm text-muted-foreground">
              <li>✓ Подача {trustStats.responseMinutes} минут по Москве и МО</li>
              <li>✓ Фиксированная цена, без скрытых платежей</li>
              <li>✓ Работаем 24/7, без выходных</li>
            </ul>
          </div>
        </div>
      </section>

      {/* Перелинковка: смежные услуги / районы и города направления (гео-хабы, ADR-003) */}
      {relatedPages.length > 0 && (
        <section className="py-12 md:py-16" aria-labelledby={`${page.slug}-related`}>
          <div className="container">
            <h2 id={`${page.slug}-related`} className="text-2xl font-bold tracking-tight sm:text-3xl">
              {page.relatedTitle ?? 'Смежные услуги'}
            </h2>
            <ul className="mt-8 grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
              {relatedPages.map((rel) => (
                <li key={rel.slug}>
                  <Link
                    href={`/${rel.slug}`}
                    // TASK-FRT-001: до 16 карточек входят в зону видимости пачкой —
                    // prefetch-всплеск превышал nginx site_limit (429). Ссылки в HTML остаются.
                    prefetch={false}
                    data-service={rel.slug}
                    className="group block h-full rounded-xl border border-border bg-card p-5 transition-shadow hover:shadow-md"
                  >
                    <div className="flex items-center justify-between gap-3">
                      <h3 className="font-semibold text-foreground">{rel.h1}</h3>
                      <ArrowRight
                        className="h-5 w-5 shrink-0 text-muted-foreground transition-transform group-hover:translate-x-1 group-hover:text-accent"
                        aria-hidden="true"
                      />
                    </div>
                    <p className="mt-2 text-sm leading-relaxed text-muted-foreground">
                      {rel.lead[0]?.slice(0, 140)}…
                    </p>
                  </Link>
                </li>
              ))}
            </ul>
          </div>
        </section>
      )}
    </article>
  );
}

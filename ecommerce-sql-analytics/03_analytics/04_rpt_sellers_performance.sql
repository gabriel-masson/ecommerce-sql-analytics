-- =============================================================================
-- SCRIPT  : 04_rpt_sellers_performance.sql
-- SCHEMA  : analytics
-- ORIGEM  : warehouse.dim_sellers + fct_order_items + fct_orders + dim_products
-- OBJETIVO: Relatório completo de performance de sellers com ranking,
--           evolução temporal, análise de mix de produtos e benchmarks.
--
-- TIPO: VIEW — combina dados atualizados de múltiplas tabelas do warehouse
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — VIEW PRINCIPAL: performance consolidada por seller
-- =============================================================================

DROP VIEW IF EXISTS analytics.rpt_sellers_performance CASCADE;

CREATE VIEW analytics.rpt_sellers_performance AS

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: seller_financials — métricas financeiras do seller via itens
-- -----------------------------------------------------------------------------
seller_financials AS (
    SELECT
        fi.seller_sk,
        COUNT(DISTINCT fo.order_id)                                 AS total_orders,
        COUNT(*)                                                    AS total_items_sold,
        ROUND(SUM(fi.price)::NUMERIC, 2)                            AS total_product_revenue,
        ROUND(SUM(fi.freight_value)::NUMERIC, 2)                    AS total_freight_collected,
        ROUND(SUM(fi.total_amount)::NUMERIC, 2)                     AS total_gross_revenue,
        ROUND(AVG(fi.price)::NUMERIC, 2)                            AS avg_price,
        ROUND(AVG(fi.freight_ratio)::NUMERIC, 4)                    AS avg_freight_ratio,
        -- Ticket médio por pedido
        ROUND(
            SUM(fi.total_amount)
            / NULLIF(COUNT(DISTINCT fo.order_id), 0)
        ::NUMERIC, 2)                                               AS avg_ticket
    FROM warehouse.fct_order_items fi
    JOIN warehouse.fct_orders fo ON fi.order_sk = fo.order_sk
    WHERE fo.order_status  = 'delivered'
      AND fi.is_valid_item = TRUE
    GROUP BY fi.seller_sk
),

-- -----------------------------------------------------------------------------
-- CTE 2: seller_logistics — métricas de entrega e atraso
-- -----------------------------------------------------------------------------
seller_logistics AS (
    SELECT
        fi.seller_sk,
        COUNT(DISTINCT fo.order_id)                                 AS delivered_orders,
        COUNT(DISTINCT fo.order_id)
            FILTER (WHERE fo.is_late = TRUE)                        AS late_orders,
        ROUND(
            COUNT(DISTINCT fo.order_id) FILTER (WHERE fo.is_late = TRUE)
            * 100.0 / NULLIF(COUNT(DISTINCT fo.order_id), 0)
        , 2)                                                        AS late_rate_pct,
        ROUND(AVG(fo.delivery_time_days)
            FILTER (WHERE fo.is_logistics_reliable)::NUMERIC, 1)   AS avg_delivery_days,
        ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY fo.delivery_time_days
        ) FILTER (WHERE fo.is_logistics_reliable)::NUMERIC, 1)     AS median_delivery_days,
        ROUND(AVG(fo.days_late)
            FILTER (WHERE fo.is_late)::NUMERIC, 1)                 AS avg_days_late
    FROM warehouse.fct_order_items fi
    JOIN warehouse.fct_orders fo ON fi.order_sk = fo.order_sk
    WHERE fo.order_status = 'delivered'
      AND fi.is_valid_item = TRUE
    GROUP BY fi.seller_sk
),

-- -----------------------------------------------------------------------------
-- CTE 3: seller_satisfaction — métricas de reviews por seller
-- -----------------------------------------------------------------------------
seller_satisfaction AS (
    SELECT
        fi.seller_sk,
        COUNT(DISTINCT fo.order_id)
            FILTER (WHERE fo.review_score IS NOT NULL)              AS reviewed_orders,
        ROUND(AVG(fo.review_score)::NUMERIC, 2)                     AS avg_review_score,
        ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY fo.review_score
        )::NUMERIC, 1)                                              AS median_review_score,
        COUNT(*) FILTER (WHERE fo.review_score >= 4)                AS positive_reviews,
        COUNT(*) FILTER (WHERE fo.review_score <= 2)                AS negative_reviews,
        ROUND(
            COUNT(*) FILTER (WHERE fo.review_score >= 4) * 100.0
            / NULLIF(COUNT(*) FILTER (WHERE fo.review_score IS NOT NULL), 0)
        , 2)                                                        AS positive_review_pct,
        -- NPS simplificado: % promotores (5) - % detratores (1-2)
        ROUND(
            (COUNT(*) FILTER (WHERE fo.review_score = 5) * 100.0
            / NULLIF(COUNT(*) FILTER (WHERE fo.review_score IS NOT NULL), 0))
            -
            (COUNT(*) FILTER (WHERE fo.review_score <= 2) * 100.0
            / NULLIF(COUNT(*) FILTER (WHERE fo.review_score IS NOT NULL), 0))
        , 1)                                                        AS simple_nps
    FROM warehouse.fct_order_items fi
    JOIN warehouse.fct_orders fo ON fi.order_sk = fo.order_sk
    WHERE fo.order_status  = 'delivered'
      AND fi.is_valid_item = TRUE
    GROUP BY fi.seller_sk
),

-- -----------------------------------------------------------------------------
-- CTE 4: seller_categories — quantas e quais categorias o seller vende
-- -----------------------------------------------------------------------------
seller_category_revenue AS (
    SELECT
        seller_sk,
        product_macro_category,
        product_category,
        SUM(total_amount) AS category_revenue
    FROM warehouse.fct_order_items
    WHERE is_valid_item = TRUE
    GROUP BY
        seller_sk,
        product_macro_category,
        product_category
),

seller_totals AS (
    SELECT
        seller_sk,
        SUM(category_revenue) AS total_revenue
    FROM seller_category_revenue
    GROUP BY seller_sk
),

seller_categories AS (
    SELECT
        scr.seller_sk,

        COUNT(DISTINCT scr.product_macro_category) AS macro_categories_count,
        COUNT(DISTINCT scr.product_category)       AS categories_count,

        -- Top macro category por receita
        (ARRAY_AGG(scr.product_macro_category
            ORDER BY scr.category_revenue DESC))[1] AS top_macro_category,

        -- Top category por receita
        (ARRAY_AGG(scr.product_category
            ORDER BY scr.category_revenue DESC))[1] AS top_category,

        -- % receita na categoria principal
        ROUND(
            MAX(scr.category_revenue) * 100.0
            / NULLIF(st.total_revenue, 0)
        , 1) AS top_category_revenue_pct

    FROM seller_category_revenue scr
    JOIN seller_totals st
        ON scr.seller_sk = st.seller_sk

    GROUP BY
        scr.seller_sk,
        st.total_revenue
),
-- -----------------------------------------------------------------------------
-- CTE 5: seller_benchmarks — médias globais para comparação
-- -----------------------------------------------------------------------------
seller_benchmarks AS (
    SELECT
        AVG(sf.avg_ticket)                                          AS global_avg_ticket,
        AVG(sl.late_rate_pct)                                       AS global_avg_late_rate,
        AVG(sl.avg_delivery_days)                                   AS global_avg_delivery_days,
        AVG(ss.avg_review_score)                                    AS global_avg_review_score
    FROM seller_financials sf
    JOIN seller_logistics    sl ON sf.seller_sk = sl.seller_sk
    JOIN seller_satisfaction ss ON sf.seller_sk = ss.seller_sk
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL — une todas as CTEs com dim_sellers
-- -----------------------------------------------------------------------------
SELECT
    ds.seller_sk,
    ds.seller_id,
    ds.city,
    ds.state,
    ds.region,
    ds.seller_segment,
    ds.maturity_level,
    ds.geographic_coverage,
    ds.revenue_percentile,

    -- Financeiro
    COALESCE(sf.total_orders, 0)                                    AS total_orders,
    COALESCE(sf.total_items_sold, 0)                                AS total_items_sold,
    COALESCE(sf.total_gross_revenue, 0)                             AS total_gross_revenue,
    sf.avg_ticket,
    sf.avg_price,
    sf.avg_freight_ratio,
    sf.total_product_revenue,
    sf.total_freight_collected,

    -- Logística
    COALESCE(sl.delivered_orders, 0)                                AS delivered_orders,
    COALESCE(sl.late_orders, 0)                                     AS late_orders,
    COALESCE(sl.late_rate_pct, 0)                                   AS late_rate_pct,
    sl.avg_delivery_days,
    sl.median_delivery_days,
    sl.avg_days_late,

    -- Satisfação
    COALESCE(ss.reviewed_orders, 0)                                 AS reviewed_orders,
    ss.avg_review_score,
    ss.median_review_score,
    COALESCE(ss.positive_reviews, 0)                                AS positive_reviews,
    COALESCE(ss.negative_reviews, 0)                                AS negative_reviews,
    COALESCE(ss.positive_review_pct, 0)                             AS positive_review_pct,
    ss.simple_nps,

    -- Mix de produtos
    COALESCE(sc.macro_categories_count, 0)                          AS macro_categories_count,
    COALESCE(sc.categories_count, 0)                                AS categories_count,
    sc.top_macro_category,
    sc.top_category,
    sc.top_category_revenue_pct,

    -- Performance vs benchmark global
    ROUND((sf.avg_ticket - bm.global_avg_ticket)
        ::NUMERIC, 2)                                               AS ticket_vs_global_avg,
    ROUND((sl.late_rate_pct - bm.global_avg_late_rate)
        ::NUMERIC, 2)                                               AS late_rate_vs_global_avg,
    ROUND((ss.avg_review_score - bm.global_avg_review_score)
        ::NUMERIC, 2)                                               AS review_vs_global_avg,

    -- Score composto de performance (0-100)
    -- Combina receita (40%), satisfação (30%), pontualidade (30%)
    ROUND(LEAST(100, GREATEST(0,
        -- Receita: percentil de receita (já calculado na dim)
        ds.revenue_percentile * 0.40
        -- Satisfação: score 1-5 normalizado para 0-100
        + COALESCE(ss.avg_review_score, 3) * 20 * 0.30
        -- Pontualidade: (100 - taxa de atraso) * peso
        + (100 - COALESCE(sl.late_rate_pct, 10)) * 0.30
    ))::NUMERIC, 1)                                                 AS performance_score

FROM warehouse.dim_sellers ds
LEFT JOIN seller_financials   sf ON ds.seller_sk = sf.seller_sk
LEFT JOIN seller_logistics    sl ON ds.seller_sk = sl.seller_sk
LEFT JOIN seller_satisfaction ss ON ds.seller_sk = ss.seller_sk
LEFT JOIN seller_categories   sc ON ds.seller_sk = sc.seller_sk
CROSS JOIN seller_benchmarks  bm;

COMMENT ON VIEW analytics.rpt_sellers_performance IS 'Performance consolidada de sellers com métricas financeiras, logísticas, de satisfação e score composto.';




-- =============================================================================
-- PASSO 2 — VIEW TEMPORAL: evolução mensal por seller
-- Permite análise de tendência individual de cada seller
-- =============================================================================

DROP VIEW IF EXISTS analytics.rpt_sellers_monthly CASCADE;

CREATE VIEW analytics.rpt_sellers_monthly AS

WITH monthly_base AS (
    SELECT
        fi.seller_sk,
        ds.seller_segment,
        ds.state,
        ds.region,
        dd.year,
        dd.year_month,
        DATE_TRUNC('month', dd.full_date)::date AS month_date,

        COUNT(DISTINCT fo.order_id)             AS monthly_orders,
        SUM(fi.total_amount)                    AS monthly_revenue,
        AVG(fo.review_score)                    AS monthly_avg_score,
        COUNT(*) FILTER (WHERE fo.is_late) * 100.0
            / NULLIF(COUNT(*), 0)               AS monthly_late_rate

    FROM warehouse.fct_order_items fi
    JOIN warehouse.fct_orders   fo ON fi.order_sk         = fo.order_sk
    JOIN warehouse.dim_sellers  ds ON fi.seller_sk        = ds.seller_sk
    JOIN warehouse.dim_date     dd ON fo.purchase_date_sk = dd.date_sk

    WHERE fo.order_status  = 'delivered'
      AND fi.is_valid_item = TRUE

    GROUP BY
        fi.seller_sk,
        ds.seller_segment,
        ds.state,
        ds.region,
        dd.year,
        dd.year_month,
        DATE_TRUNC('month', dd.full_date)
)

SELECT
    *,
    
    -- Receita acumulada
    SUM(monthly_revenue) OVER (
        PARTITION BY seller_sk
        ORDER BY month_date
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS cumulative_revenue,

    -- Crescimento MoM
    ROUND(
        (monthly_revenue
         - LAG(monthly_revenue) OVER (
             PARTITION BY seller_sk
             ORDER BY month_date
         )
        ) * 100.0
        /
        NULLIF(
            LAG(monthly_revenue) OVER (
                PARTITION BY seller_sk
                ORDER BY month_date
            ),
        0)
    , 1) AS revenue_growth_mom_pct

FROM monthly_base;

-- =============================================================================
-- PASSO 3 — ANÁLISES SOBRE AS VIEWS
-- =============================================================================

-- 3.1 Ranking geral de sellers por performance score
SELECT
    seller_segment,
    maturity_level,
    state,
    total_orders,
    ROUND(total_gross_revenue::NUMERIC, 2)                          AS receita_total,
    avg_ticket,
    late_rate_pct,
    avg_review_score,
    simple_nps,
    performance_score,
    top_macro_category,
    categories_count,
    RANK() OVER (ORDER BY performance_score DESC)                   AS ranking_geral,
    RANK() OVER (
        PARTITION BY seller_segment
        ORDER BY performance_score DESC
    )                                                               AS ranking_no_segmento
FROM analytics.rpt_sellers_performance
WHERE total_orders >= 10   -- filtra sellers com volume mínimo para análise
ORDER BY performance_score DESC
LIMIT 20;

-- 3.2 Benchmark por segmento
SELECT
    seller_segment,
    COUNT(*)                                                        AS sellers,
    ROUND(AVG(total_gross_revenue)::NUMERIC, 2)                     AS receita_media,
    ROUND(AVG(avg_ticket)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(late_rate_pct)::NUMERIC, 2)                           AS atraso_medio_pct,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS score_medio,
    ROUND(AVG(simple_nps)::NUMERIC, 1)                              AS nps_medio,
    ROUND(AVG(performance_score)::NUMERIC, 1)                       AS perf_score_medio,
    ROUND(AVG(categories_count)::NUMERIC, 1)                        AS categorias_media
FROM analytics.rpt_sellers_performance
WHERE total_orders > 0
GROUP BY seller_segment
ORDER BY
    CASE seller_segment
        WHEN 'PLATINUM' THEN 1 WHEN 'GOLD'   THEN 2
        WHEN 'SILVER'   THEN 3 WHEN 'BRONZE' THEN 4
    END;

-- 3.3 Matriz de performance: satisfação vs pontualidade
-- Quadrantes: Alta satisfação / Alta pontualidade = ideal
SELECT
    CASE
        WHEN avg_review_score >= 4 AND late_rate_pct <= 5   THEN 'Excelente: Alta Satisfação + Alta Pontualidade'
        WHEN avg_review_score >= 4 AND late_rate_pct >  5   THEN 'Misto: Alta Satisfação + Baixa Pontualidade'
        WHEN avg_review_score <  4 AND late_rate_pct <= 5   THEN 'Misto: Baixa Satisfação + Alta Pontualidade'
        ELSE                                                     'Crítico: Baixa Satisfação + Baixa Pontualidade'
    END                                                             AS quadrante,
    COUNT(*)                                                        AS sellers,
    ROUND(AVG(total_gross_revenue)::NUMERIC, 2)                     AS receita_media,
    ROUND(AVG(performance_score)::NUMERIC, 1)                       AS perf_score_medio,
    STRING_AGG(DISTINCT seller_segment, ', ')                       AS segmentos_presentes
FROM analytics.rpt_sellers_performance
WHERE reviewed_orders >= 5
  AND delivered_orders >= 10
GROUP BY quadrante
ORDER BY receita_media DESC;

-- 3.4 Sellers em risco: alta receita + métricas de qualidade deteriorando
SELECT
    seller_id,
    seller_segment,
    state,
    ROUND(total_gross_revenue::NUMERIC, 2)                          AS receita_total,
    revenue_percentile,
    late_rate_pct,
    avg_review_score,
    simple_nps,
    late_rate_vs_global_avg,
    review_vs_global_avg,
    performance_score
FROM analytics.rpt_sellers_performance
WHERE revenue_percentile >= 70          -- alto valor
  AND (
      late_rate_pct > 15                -- atraso acima de 15%
      OR avg_review_score < 3.5         -- satisfação baixa
      OR simple_nps < -10              -- NPS negativo
  )
ORDER BY total_gross_revenue DESC
LIMIT 15;

-- 3.5 Mix de produtos: sellers generalistas vs especialistas
SELECT
    CASE
        WHEN categories_count = 1   THEN 'Ultra Especialista (1 categoria)'
        WHEN categories_count <= 3  THEN 'Especialista (2-3 categorias)'
        WHEN categories_count <= 7  THEN 'Diversificado (4-7 categorias)'
        ELSE                             'Generalista (8+ categorias)'
    END                                                             AS perfil_mix,
    COUNT(*)                                                        AS sellers,
    ROUND(AVG(total_gross_revenue)::NUMERIC, 2)                     AS receita_media,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS score_medio,
    ROUND(AVG(late_rate_pct)::NUMERIC, 2)                           AS atraso_medio,
    ROUND(AVG(performance_score)::NUMERIC, 1)                       AS perf_score_medio
FROM analytics.rpt_sellers_performance
WHERE total_orders >= 5
GROUP BY perfil_mix
ORDER BY receita_media DESC;

-- 3.6 Top categorias por segmento de seller
SELECT
    seller_segment,
    top_macro_category,
    COUNT(*)                                                        AS sellers,
    ROUND(SUM(total_gross_revenue)::NUMERIC, 2)                     AS receita_total,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS score_medio
FROM analytics.rpt_sellers_performance
WHERE total_orders > 0
GROUP BY seller_segment, top_macro_category
ORDER BY
    CASE seller_segment
        WHEN 'PLATINUM' THEN 1 WHEN 'GOLD'   THEN 2
        WHEN 'SILVER'   THEN 3 WHEN 'BRONZE' THEN 4
    END,
    receita_total DESC;
-- =============================================================================
-- SCRIPT  : 03_rpt_revenue.sql
-- SCHEMA  : analytics
-- ORIGEM  : warehouse.fct_orders + fct_order_items + dim_* 
-- OBJETIVO: Relatório completo de receita com múltiplas dimensões de análise:
--           temporal, geográfica, por categoria e por método de pagamento.
--
-- TIPO: VIEW (não Materialized) — receita é consultada frequentemente
--       com filtros variados. View garante dados sempre atualizados.
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — VIEWS DE RECEITA POR DIMENSÃO
-- Criamos views separadas por dimensão de análise para modularidade.
-- A camada de BI pode usar cada view independentemente ou combiná-las.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1A — Receita Mensal (base temporal de todas as análises)
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS analytics.rpt_revenue_monthly CASCADE;

CREATE VIEW analytics.rpt_revenue_monthly AS
WITH monthly AS (
    SELECT
        dd.year,
        dd.quarter,
        dd.quarter_name,
        dd.month,
        dd.month_name,
        dd.year_month,
        dd.first_day_of_month                                       AS month_date,

        -- Volume
        COUNT(DISTINCT fo.order_id)                                 AS total_orders,
        COUNT(DISTINCT fo.customer_sk)                              AS unique_customers,

        -- Receita
        ROUND(SUM(fo.total_paid)::NUMERIC, 2)                       AS gross_revenue,
        ROUND(SUM(fo.total_product_value)::NUMERIC, 2)              AS product_revenue,
        ROUND(SUM(fo.total_freight_value)::NUMERIC, 2)              AS freight_revenue,

        -- Ticket
        ROUND(AVG(fo.total_paid)::NUMERIC, 2)                       AS avg_ticket,
        ROUND(PERCENTILE_CONT(0.5)
            WITHIN GROUP (ORDER BY fo.total_paid)::NUMERIC, 2)     AS median_ticket,

        -- Satisfação
        ROUND(AVG(fo.review_score)::NUMERIC, 2)                     AS avg_review_score,

        -- Logística
        ROUND(AVG(fo.delivery_time_days)
            FILTER (WHERE fo.is_logistics_reliable)::NUMERIC, 1)   AS avg_delivery_days,
        ROUND(
            COUNT(*) FILTER (WHERE fo.is_late) * 100.0
            / NULLIF(COUNT(*) FILTER (WHERE fo.is_late IS NOT NULL), 0)
        , 2)                                                        AS late_rate_pct

    FROM warehouse.fct_orders fo
    JOIN warehouse.dim_date dd ON fo.purchase_date_sk = dd.date_sk
    WHERE fo.order_status = 'delivered'
      AND fo.total_paid   IS NOT NULL
    GROUP BY
        dd.year, dd.quarter, dd.quarter_name,
        dd.month, dd.month_name, dd.year_month,
        dd.first_day_of_month
)
SELECT
    *,
    -- Crescimento MoM (month over month)
    ROUND(
        (gross_revenue - LAG(gross_revenue) OVER (ORDER BY month_date))
        * 100.0
        / NULLIF(LAG(gross_revenue) OVER (ORDER BY month_date), 0)
    , 1)                                                            AS revenue_growth_mom_pct,

    -- Crescimento YoY (year over year) — compara com mesmo mês do ano anterior
    ROUND(
        (gross_revenue - LAG(gross_revenue, 12) OVER (ORDER BY month_date))
        * 100.0
        / NULLIF(LAG(gross_revenue, 12) OVER (ORDER BY month_date), 0)
    , 1)                                                            AS revenue_growth_yoy_pct,

    -- Receita acumulada no ano (YTD — Year to Date)
    SUM(gross_revenue) OVER (
        PARTITION BY year
        ORDER BY month_date
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )                                                               AS revenue_ytd,

    -- Participação no total geral
    ROUND(
        gross_revenue * 100.0
        / SUM(gross_revenue) OVER ()
    , 2)                                                            AS pct_of_total_revenue,

    -- Média móvel de 3 meses (suaviza sazonalidade)
    ROUND(AVG(gross_revenue) OVER (
        ORDER BY month_date
        ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
    ), 2)                                                           AS revenue_3m_moving_avg

FROM monthly;

COMMENT ON VIEW analytics.rpt_revenue_monthly IS 'Receita mensal com crescimento MoM, YoY, YTD e média móvel de 3 meses.';


-- -----------------------------------------------------------------------------
-- 1B — Receita por Estado e Região
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS analytics.rpt_revenue_by_geography CASCADE;

CREATE VIEW analytics.rpt_revenue_by_geography AS
SELECT
    dc.region,
    dc.state,
    dd.year,
    dd.year_month,

    COUNT(DISTINCT fo.order_id)                                     AS total_orders,
    COUNT(DISTINCT fo.customer_sk)                                  AS unique_customers,
    ROUND(SUM(fo.total_paid)::NUMERIC, 2)                           AS gross_revenue,
    ROUND(AVG(fo.total_paid)::NUMERIC, 2)                           AS avg_ticket,
    ROUND(AVG(fo.review_score)::NUMERIC, 2)                         AS avg_review_score,
    ROUND(AVG(fo.delivery_time_days)
        FILTER (WHERE fo.is_logistics_reliable)::NUMERIC, 1)       AS avg_delivery_days,

    -- Participação da região no total
    ROUND(
        SUM(fo.total_paid) * 100.0
        / SUM(SUM(fo.total_paid)) OVER (PARTITION BY dd.year)
    , 2)                                                            AS pct_of_year_revenue,

    -- Ranking do estado no ano
    RANK() OVER (
        PARTITION BY dd.year
        ORDER BY SUM(fo.total_paid) DESC
    )                                                               AS state_rank_in_year

FROM warehouse.fct_orders fo
JOIN warehouse.dim_customers dc ON fo.customer_sk      = dc.customer_sk
JOIN warehouse.dim_date      dd ON fo.purchase_date_sk = dd.date_sk
WHERE fo.order_status = 'delivered'
  AND fo.total_paid   IS NOT NULL
GROUP BY dc.region, dc.state, dd.year, dd.year_month;

COMMENT ON VIEW analytics.rpt_revenue_by_geography IS 'Receita por estado e região com ranking e participação percentual anual.';


-- -----------------------------------------------------------------------------
-- 1C — Receita por Categoria de Produto
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS analytics.rpt_revenue_by_category CASCADE;

CREATE VIEW analytics.rpt_revenue_by_category AS
SELECT
    fi.product_macro_category,
    fi.product_category,
    dd.year,
    dd.year_month,

    COUNT(DISTINCT fo.order_id)                                     AS total_orders,
    COUNT(*)                                                        AS total_items,
    ROUND(SUM(fi.price)::NUMERIC, 2)                                AS product_revenue,
    ROUND(SUM(fi.freight_value)::NUMERIC, 2)                        AS freight_revenue,
    ROUND(SUM(fi.total_amount)::NUMERIC, 2)                         AS gross_revenue,
    ROUND(AVG(fi.price)::NUMERIC, 2)                                AS avg_price,
    ROUND(AVG(fi.freight_ratio)::NUMERIC, 4)                        AS avg_freight_ratio,

    -- Ranking da categoria no ano por receita
    RANK() OVER (
        PARTITION BY dd.year
        ORDER BY SUM(fi.total_amount) DESC
    )                                                               AS category_rank_in_year,

    -- Participação da categoria no total anual
    ROUND(
        SUM(fi.total_amount) * 100.0
        / SUM(SUM(fi.total_amount)) OVER (PARTITION BY dd.year)
    , 2)                                                            AS pct_of_year_revenue,

    -- Participação da macrocategoria
    ROUND(
        SUM(fi.total_amount) * 100.0
        / SUM(SUM(fi.total_amount)) OVER (
            PARTITION BY dd.year, fi.product_macro_category
        )
    , 2)                                                            AS pct_of_macro_revenue

FROM warehouse.fct_order_items fi
JOIN warehouse.fct_orders fo ON fi.order_sk        = fo.order_sk
JOIN warehouse.dim_date   dd ON fo.purchase_date_sk = dd.date_sk
WHERE fo.order_status  = 'delivered'
  AND fi.is_valid_item = TRUE
GROUP BY
    fi.product_macro_category, fi.product_category,
    dd.year, dd.year_month;

COMMENT ON VIEW analytics.rpt_revenue_by_category IS 'Receita por categoria e macrocategoria com ranking e participação percentual anual.';


-- -----------------------------------------------------------------------------
-- 1D — Receita por Método de Pagamento
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS analytics.rpt_revenue_by_payment CASCADE;

CREATE VIEW analytics.rpt_revenue_by_payment AS
SELECT
    fo.primary_payment_type,
    fo.max_installments,
    dd.year,
    dd.year_month,

    COUNT(DISTINCT fo.order_id)                                     AS total_orders,
    ROUND(SUM(fo.total_paid)::NUMERIC, 2)                           AS gross_revenue,
    ROUND(AVG(fo.total_paid)::NUMERIC, 2)                           AS avg_ticket,
    ROUND(AVG(fo.review_score)::NUMERIC, 2)                         AS avg_review_score,

    -- % de pedidos parcelados
    ROUND(
        COUNT(*) FILTER (WHERE fo.max_installments > 1) * 100.0
        / NULLIF(COUNT(*), 0)
    , 2)                                                            AS pct_installments,

    -- Participação do método no total
    ROUND(
        SUM(fo.total_paid) * 100.0
        / SUM(SUM(fo.total_paid)) OVER (PARTITION BY dd.year)
    , 2)                                                            AS pct_of_year_revenue

FROM warehouse.fct_orders fo
JOIN warehouse.dim_date dd ON fo.purchase_date_sk = dd.date_sk
WHERE fo.order_status        = 'delivered'
  AND fo.total_paid          IS NOT NULL
  AND fo.primary_payment_type IS NOT NULL
GROUP BY
    fo.primary_payment_type, fo.max_installments,
    dd.year, dd.year_month;

COMMENT ON VIEW analytics.rpt_revenue_by_payment IS 'Receita por método de pagamento e parcelamento com participação percentual.';


-- =============================================================================
-- PASSO 2 — ANÁLISES SOBRE AS VIEWS
-- =============================================================================

-- 2.1 Evolução mensal de receita com crescimento
SELECT
    year_month,
    total_orders,
    gross_revenue,
    avg_ticket,
    revenue_growth_mom_pct                                          AS crescimento_mom_pct,
    revenue_growth_yoy_pct                                          AS crescimento_yoy_pct,
    revenue_ytd,
    revenue_3m_moving_avg                                           AS media_movel_3m,
    avg_review_score,
    late_rate_pct
FROM analytics.rpt_revenue_monthly
ORDER BY month_date;

-- 2.2 Receita por região e estado (acumulado total)
SELECT
    region,
    state,
    SUM(total_orders)                                               AS total_orders,
    SUM(unique_customers)                                           AS clientes,
    ROUND(SUM(gross_revenue)::NUMERIC, 2)                           AS receita_total,
    ROUND(AVG(avg_ticket)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS satisfacao_media
FROM analytics.rpt_revenue_by_geography
GROUP BY region, state
ORDER BY receita_total DESC
LIMIT 15;

-- 2.3 Top 10 categorias por receita total
SELECT
    product_macro_category,
    product_category,
    SUM(total_orders)                                               AS pedidos,
    ROUND(SUM(gross_revenue)::NUMERIC, 2)                           AS receita_total,
    ROUND(SUM(gross_revenue) * 100.0
        / SUM(SUM(gross_revenue)) OVER (), 2)                      AS pct_total,
    ROUND(AVG(avg_price)::NUMERIC, 2)                               AS preco_medio,
    ROUND(AVG(avg_freight_ratio)::NUMERIC, 4)                       AS freight_ratio_medio
FROM analytics.rpt_revenue_by_category
GROUP BY product_macro_category, product_category
ORDER BY receita_total DESC
LIMIT 10;

-- 2.4 Análise de sazonalidade — receita por dia da semana e hora
SELECT
    dd.day_name,
    dd.day_of_week_iso,
    COUNT(DISTINCT fo.order_id)                                     AS pedidos,
    ROUND(AVG(fo.total_paid)::NUMERIC, 2)                           AS ticket_medio,
    ROUND(SUM(fo.total_paid)::NUMERIC, 2)                           AS receita_total
FROM warehouse.fct_orders fo
JOIN warehouse.dim_date dd ON fo.purchase_date_sk = dd.date_sk
WHERE fo.order_status = 'delivered'
GROUP BY dd.day_name, dd.day_of_week_iso
ORDER BY dd.day_of_week_iso;

-- 2.5 Receita em feriados vs dias normais
SELECT
    CASE
        WHEN dd.is_holiday_br THEN 'Feriado Nacional'
        WHEN dd.is_weekend    THEN 'Fim de Semana'
        ELSE                       'Dia Útil'
    END                                                             AS tipo_dia,
    COUNT(DISTINCT fo.order_id)                                     AS pedidos,
    ROUND(AVG(fo.total_paid)::NUMERIC, 2)                           AS ticket_medio,
    ROUND(SUM(fo.total_paid)::NUMERIC, 2)                           AS receita_total,
    ROUND(
        AVG(COUNT(DISTINCT fo.order_id)) OVER ()
    , 0)                                                            AS media_pedidos_por_dia_tipo
FROM warehouse.fct_orders fo
JOIN warehouse.dim_date dd ON fo.purchase_date_sk = dd.date_sk
WHERE fo.order_status = 'delivered'
GROUP BY tipo_dia
ORDER BY receita_total DESC;

-- 2.6 Receita por método de pagamento (acumulado)
SELECT
    primary_payment_type                                            AS metodo_pagamento,
    SUM(total_orders)                                               AS pedidos,
    ROUND(SUM(gross_revenue)::NUMERIC, 2)                           AS receita_total,
    ROUND(SUM(gross_revenue) * 100.0
        / SUM(SUM(gross_revenue)) OVER (), 2)                      AS pct_receita,
    ROUND(AVG(avg_ticket)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(pct_installments)::NUMERIC, 1)                        AS pct_parcelado
FROM analytics.rpt_revenue_by_payment
GROUP BY primary_payment_type
ORDER BY receita_total DESC;

-- 2.7 Concentração de receita — curva ABC de clientes
WITH customer_revenue AS (
    SELECT
        fo.customer_sk,
        ROUND(SUM(fo.total_paid)::NUMERIC, 2)                       AS total_spent,
        SUM(SUM(fo.total_paid)) OVER ()                             AS grand_total,
        SUM(fo.total_paid) / SUM(SUM(fo.total_paid)) OVER ()        AS revenue_share,
        PERCENT_RANK() OVER (ORDER BY SUM(fo.total_paid))           AS percentile
    FROM warehouse.fct_orders fo
    WHERE fo.order_status = 'delivered'
      AND fo.total_paid   IS NOT NULL
    GROUP BY fo.customer_sk
)
SELECT
    CASE
        WHEN percentile >= 0.80 THEN 'A — Top 20%'
        WHEN percentile >= 0.50 THEN 'B — Middle 30%'
        ELSE                         'C — Bottom 50%'
    END                                                             AS abc_class,
    COUNT(*)                                                        AS clientes,
    ROUND(SUM(total_spent)::NUMERIC, 2)                             AS receita_total,
    ROUND(SUM(total_spent) * 100.0 / MAX(grand_total), 2)           AS pct_receita,
    ROUND(AVG(total_spent)::NUMERIC, 2)                             AS gasto_medio
FROM customer_revenue
GROUP BY abc_class
ORDER BY abc_class;

-- 2.8 Análise de horário de pico de compras
SELECT
    fo.purchase_hour                                                AS hora,
    COUNT(DISTINCT fo.order_id)                                     AS pedidos,
    ROUND(AVG(fo.total_paid)::NUMERIC, 2)                           AS ticket_medio,
    ROUND(SUM(fo.total_paid)::NUMERIC, 2)                           AS receita_total,
    -- % do total diário médio
    ROUND(
        COUNT(DISTINCT fo.order_id) * 100.0
        / SUM(COUNT(DISTINCT fo.order_id)) OVER ()
    , 2)                                                            AS pct_pedidos
FROM warehouse.fct_orders fo
WHERE fo.order_status = 'delivered'
GROUP BY fo.purchase_hour
ORDER BY fo.purchase_hour;
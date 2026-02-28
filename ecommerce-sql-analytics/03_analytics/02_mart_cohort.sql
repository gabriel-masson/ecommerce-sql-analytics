-- =============================================================================
-- SCRIPT  : 02_mart_cohort.sql
-- SCHEMA  : analytics
-- ORIGEM  : warehouse.fct_orders + warehouse.dim_customers + warehouse.dim_date
-- OBJETIVO: Análise de coorte mensal de retenção de clientes.
--           Responde: "De cada grupo de clientes que entrou em determinado mês,
--           quantos voltaram a comprar nos meses seguintes?"
--
-- METODOLOGIA:
--   1. Cada cliente é atribuído à sua coorte = mês da primeira compra
--   2. Para cada mês subsequente, calculamos quantos compraram novamente
--   3. A taxa de retenção = clientes que voltaram / total da coorte original
--
-- GRANULARIDADE: 1 linha por (cohort_month, period_number)
--   cohort_month  = mês de entrada da coorte (ex: 2017-01)
--   period_number = 0 (mês de entrada), 1 (1 mês depois), 2 (2 meses depois)...
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — MATERIALIZED VIEW DE COORTE
-- =============================================================================

DROP MATERIALIZED VIEW IF EXISTS analytics.mart_cohort;

CREATE MATERIALIZED VIEW analytics.mart_cohort AS

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: customer_first_purchase — mês da primeira compra de cada cliente
-- Esta é a definição da coorte: você pertence à coorte do mês que comprou pela 1ª vez
-- -----------------------------------------------------------------------------
customer_first_purchase AS (
    SELECT
        fo.customer_sk,
        MIN(DATE_TRUNC('month', dd.full_date))::DATE                AS cohort_month
    FROM warehouse.fct_orders fo
    JOIN warehouse.dim_date dd ON fo.purchase_date_sk = dd.date_sk
    WHERE fo.order_status = 'delivered'
    GROUP BY fo.customer_sk
),

-- -----------------------------------------------------------------------------
-- CTE 2: customer_purchases — todas as compras de cada cliente com sua coorte
-- -----------------------------------------------------------------------------
customer_purchases AS (
    SELECT
        fo.customer_sk,
        cfp.cohort_month,
        DATE_TRUNC('month', dd.full_date)::DATE                     AS purchase_month,

        -- Period number: quantos meses após a entrada na coorte
        -- Period 0 = mês de entrada (primeira compra)
        -- Period 1 = 1 mês depois, Period 2 = 2 meses depois...
        (
            EXTRACT(YEAR  FROM DATE_TRUNC('month', dd.full_date)) -
            EXTRACT(YEAR  FROM cfp.cohort_month)
        ) * 12 +
        (
            EXTRACT(MONTH FROM DATE_TRUNC('month', dd.full_date)) -
            EXTRACT(MONTH FROM cfp.cohort_month)
        )                                                           AS period_number,

        fo.total_paid

    FROM warehouse.fct_orders fo
    JOIN warehouse.dim_date          dd  ON fo.purchase_date_sk = dd.date_sk
    JOIN customer_first_purchase     cfp ON fo.customer_sk      = cfp.customer_sk
    WHERE fo.order_status = 'delivered'
      AND fo.total_paid   IS NOT NULL
),

-- -----------------------------------------------------------------------------
-- CTE 3: cohort_size — tamanho de cada coorte (clientes únicos no period 0)
-- -----------------------------------------------------------------------------
cohort_size AS (
    SELECT
        cohort_month,
        COUNT(DISTINCT customer_sk)                                 AS cohort_total_customers
    FROM customer_purchases
    WHERE period_number = 0
    GROUP BY cohort_month
),

-- -----------------------------------------------------------------------------
-- CTE 4: cohort_activity — clientes ativos e receita por coorte e período
-- -----------------------------------------------------------------------------
cohort_activity AS (
    SELECT
        cp.cohort_month,
        cp.period_number,
        COUNT(DISTINCT cp.customer_sk)                              AS active_customers,
        ROUND(SUM(cp.total_paid)::NUMERIC, 2)                       AS period_revenue,
        ROUND(AVG(cp.total_paid)::NUMERIC, 2)                       AS avg_order_value
    FROM customer_purchases cp
    GROUP BY cp.cohort_month, cp.period_number
),

-- -----------------------------------------------------------------------------
-- CTE 5: cohort_metrics — combina tamanho + atividade + calcula taxas
-- -----------------------------------------------------------------------------
cohort_metrics AS (
    SELECT
        ca.cohort_month,
        ca.period_number,
        cs.cohort_total_customers,
        ca.active_customers,
        ca.period_revenue,
        ca.avg_order_value,

        -- Taxa de retenção: % da coorte original que comprou neste período
        ROUND(
            ca.active_customers * 100.0
            / NULLIF(cs.cohort_total_customers, 0)
        , 2)                                                        AS retention_rate,

        -- Receita por cliente da coorte original (incluindo os inativos)
        ROUND(
            ca.period_revenue
            / NULLIF(cs.cohort_total_customers, 0)
        , 2)                                                        AS revenue_per_cohort_customer,

        -- Período em formato legível
        TO_CHAR(ca.cohort_month, 'YYYY-MM')                         AS cohort_month_label,

        -- Mês real da atividade
        (ca.cohort_month + (ca.period_number || ' months')::INTERVAL)::DATE
                                                                    AS activity_month

    FROM cohort_activity ca
    JOIN cohort_size cs ON ca.cohort_month = cs.cohort_month
)

SELECT
    cohort_month,
    cohort_month_label,
    period_number,
    activity_month,
    cohort_total_customers,
    active_customers,
    retention_rate,
    period_revenue,
    avg_order_value,
    revenue_per_cohort_customer
FROM cohort_metrics
ORDER BY cohort_month, period_number;


-- =============================================================================
-- PASSO 2 — ÍNDICES
-- =============================================================================

CREATE INDEX IF NOT EXISTS idx_mart_cohort_month
    ON analytics.mart_cohort (cohort_month);

CREATE INDEX IF NOT EXISTS idx_mart_cohort_period
    ON analytics.mart_cohort (period_number);

CREATE INDEX IF NOT EXISTS idx_mart_cohort_retention
    ON analytics.mart_cohort (cohort_month, period_number, retention_rate);


-- =============================================================================
-- PASSO 3 — ANÁLISES SOBRE O MART COHORT
-- =============================================================================

-- 3.1 Tabela de coorte clássica — formato pivot (linhas = coortes, colunas = períodos)
-- Mostra a retenção de cada coorte mês a mês (o "triângulo de coorte")
SELECT
    cohort_month_label                                              AS coorte,
    cohort_total_customers                                          AS tamanho,
    MAX(retention_rate) FILTER (WHERE period_number = 0)           AS "P0_%",
    MAX(retention_rate) FILTER (WHERE period_number = 1)           AS "P1_%",
    MAX(retention_rate) FILTER (WHERE period_number = 2)           AS "P2_%",
    MAX(retention_rate) FILTER (WHERE period_number = 3)           AS "P3_%",
    MAX(retention_rate) FILTER (WHERE period_number = 4)           AS "P4_%",
    MAX(retention_rate) FILTER (WHERE period_number = 5)           AS "P5_%",
    MAX(retention_rate) FILTER (WHERE period_number = 6)           AS "P6_%",
    MAX(retention_rate) FILTER (WHERE period_number = 12)          AS "P12_%"
FROM analytics.mart_cohort
GROUP BY cohort_month_label, cohort_total_customers
ORDER BY cohort_month_label;

-- 3.2 Retenção média por período (agrega todas as coortes)
-- Responde: "Em média, quantos % dos clientes voltam após N meses?"
SELECT
    period_number                                                   AS periodo_meses,
    COUNT(DISTINCT cohort_month)                                    AS coortes_com_dados,
    ROUND(AVG(retention_rate)::NUMERIC, 2)                          AS retencao_media_pct,
    ROUND(MIN(retention_rate)::NUMERIC, 2)                          AS retencao_minima,
    ROUND(MAX(retention_rate)::NUMERIC, 2)                          AS retencao_maxima,
    ROUND(AVG(avg_order_value)::NUMERIC, 2)                         AS ticket_medio,
    ROUND(SUM(period_revenue)::NUMERIC, 2)                          AS receita_total_periodo
FROM analytics.mart_cohort
WHERE period_number <= 12
GROUP BY period_number
ORDER BY period_number;

-- 3.3 Tamanho das coortes ao longo do tempo
-- Responde: "A Olist estava crescendo sua base de novos clientes?"
SELECT
    cohort_month_label                                              AS mes,
    cohort_total_customers                                          AS novos_clientes,
    SUM(cohort_total_customers) OVER (
        ORDER BY cohort_month
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )                                                               AS clientes_acumulados,
    -- Crescimento MoM (month over month)
    ROUND(
        (cohort_total_customers - LAG(cohort_total_customers) OVER (
            ORDER BY cohort_month
        )) * 100.0
        / NULLIF(LAG(cohort_total_customers) OVER (ORDER BY cohort_month), 0)
    , 1)                                                            AS crescimento_mom_pct
FROM analytics.mart_cohort
WHERE period_number = 0
ORDER BY cohort_month;

-- 3.4 Receita por coorte acumulada
-- Responde: "Qual coorte gerou mais receita ao longo da vida?"
SELECT
    cohort_month_label                                              AS coorte,
    cohort_total_customers                                          AS tamanho,
    ROUND(SUM(period_revenue)::NUMERIC, 2)                          AS ltv_total,
    ROUND(SUM(period_revenue) / cohort_total_customers, 2)          AS ltv_por_cliente,
    MAX(period_number)                                              AS meses_de_dados,
    -- Receita no mês de entrada
    ROUND(MAX(period_revenue)
        FILTER (WHERE period_number = 0)::NUMERIC, 2)              AS receita_entrada,
    -- Receita após o mês de entrada (recompras)
    ROUND(SUM(period_revenue)
        FILTER (WHERE period_number > 0)::NUMERIC, 2)              AS receita_recompras,
    -- % da receita que vem de recompras
    ROUND(
        SUM(period_revenue) FILTER (WHERE period_number > 0)
        * 100.0
        / NULLIF(SUM(period_revenue), 0)
    , 1)                                                            AS pct_receita_recompras
FROM analytics.mart_cohort
GROUP BY cohort_month_label, cohort_total_customers, cohort_month
ORDER BY cohort_month;

-- 3.5 Comparação de retenção entre coortes antigas e novas
-- Responde: "A Olist está melhorando a retenção ao longo do tempo?"
WITH cohort_groups AS (
    SELECT
        cohort_month,
        cohort_month_label,
        CASE
            WHEN cohort_month < '2017-01-01' THEN 'Coortes 2016'
            WHEN cohort_month < '2018-01-01' THEN 'Coortes 2017'
            ELSE                                  'Coortes 2018'
        END                                                         AS cohort_group
    FROM analytics.mart_cohort
    WHERE period_number = 0
    GROUP BY cohort_month, cohort_month_label
)
SELECT
    cg.cohort_group,
    mc.period_number,
    COUNT(DISTINCT mc.cohort_month)                                 AS coortes,
    ROUND(AVG(mc.retention_rate)::NUMERIC, 2)                       AS retencao_media_pct,
    ROUND(AVG(mc.avg_order_value)::NUMERIC, 2)                      AS ticket_medio
FROM analytics.mart_cohort mc
JOIN cohort_groups cg ON mc.cohort_month = cg.cohort_month
WHERE mc.period_number BETWEEN 1 AND 6
GROUP BY cg.cohort_group, mc.period_number
ORDER BY mc.period_number, cg.cohort_group;

-- 3.6 Clientes que compram mais de uma vez — perfil detalhado
-- Foca nos clientes que realmente retornaram (period > 0)
SELECT
    mc.cohort_month_label                                           AS coorte,
    mc.period_number                                                AS meses_para_recompra,
    mc.active_customers                                             AS clientes_que_voltaram,
    mc.retention_rate                                               AS taxa_retencao,
    mc.avg_order_value                                              AS ticket_na_recompra,
    -- Comparação com ticket da entrada
    ROUND(
        mc.avg_order_value - first_purchase.avg_order_value
    , 2)                                                            AS variacao_ticket_vs_entrada
FROM analytics.mart_cohort mc
JOIN analytics.mart_cohort first_purchase
    ON mc.cohort_month  = first_purchase.cohort_month
    AND first_purchase.period_number = 0
WHERE mc.period_number BETWEEN 1 AND 3
  AND mc.active_customers > 0
ORDER BY mc.cohort_month, mc.period_number;
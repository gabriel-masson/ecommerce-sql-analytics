-- =============================================================================
-- SCRIPT  : 06_stg_sellers.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.sellers (raw) + staging.stg_order_items + staging.stg_orders
-- OBJETIVO: Criar staging.stg_sellers enriquecido com métricas completas de
--           performance de vendas, logística e segmentação.
-- DEPENDE : staging.stg_order_items e staging.stg_orders já populados
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_sellers;

CREATE TABLE staging.stg_sellers (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------
    seller_id                   VARCHAR(50)     NOT NULL,
    seller_zip_code_prefix      CHAR(5)         NOT NULL,
    seller_city                 VARCHAR(100)    NOT NULL,
    seller_state                CHAR(2)         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — padronização geográfica
    -- -------------------------------------------------------------------------
    city_normalized             VARCHAR(100)    NOT NULL,
    state_is_valid              BOOLEAN         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Métricas de vendas — calculadas via JOIN com stg_order_items
    -- -------------------------------------------------------------------------

    -- Total de pedidos únicos atendidos pelo seller
    total_orders                INTEGER         NOT NULL DEFAULT 0,

    -- Total de itens vendidos (um pedido pode ter múltiplos itens)
    total_items_sold            INTEGER         NOT NULL DEFAULT 0,

    -- Receita bruta total (price + freight_value de todos os itens)
    total_revenue               NUMERIC(14, 2)  NOT NULL DEFAULT 0,

    -- Ticket médio por pedido
    avg_ticket                  NUMERIC(10, 2),

    -- Proporção média do frete no valor total dos itens deste seller
    avg_freight_ratio           NUMERIC(6, 4),

    -- -------------------------------------------------------------------------
    -- Métricas de logística — calculadas via JOIN com stg_orders
    -- -------------------------------------------------------------------------

    -- Total de pedidos entregues
    total_delivered_orders      INTEGER         NOT NULL DEFAULT 0,

    -- Total de pedidos entregues com atraso
    total_late_orders           INTEGER         NOT NULL DEFAULT 0,

    -- Taxa de atraso: total_late / total_delivered
    late_order_rate             NUMERIC(6, 4),

    -- Média de dias para entrega (purchase → delivered_customer)
    avg_delivery_days           NUMERIC(8, 2),

    -- Mediana de dias para entrega (mais robusta que média para outliers)
    median_delivery_days        NUMERIC(8, 2),

    -- -------------------------------------------------------------------------
    -- Segmentação de performance
    -- -------------------------------------------------------------------------

    -- Percentil de receita do seller (0-100)
    revenue_percentile          NUMERIC(6, 2),

    -- Classificação final de performance
    -- PLATINUM: top 10% receita E atraso abaixo da média
    -- GOLD:     top 10% receita OU atraso abaixo da média
    -- SILVER:   receita acima da mediana
    -- BRONZE:   demais sellers
    seller_segment              VARCHAR(20)     NOT NULL DEFAULT 'BRONZE',

    -- -------------------------------------------------------------------------
    -- Colunas de auditoria e controle de qualidade
    -- -------------------------------------------------------------------------
    is_valid                    BOOLEAN         NOT NULL DEFAULT TRUE,
    invalid_reason              TEXT,
    row_hash                    VARCHAR(32)     NOT NULL,
    loaded_at                   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT stg_sellers_pk PRIMARY KEY (seller_id)
);

-- Comentários
COMMENT ON TABLE  staging.stg_sellers                           IS 'Sellers Olist com dados de cadastro limpos e métricas completas de performance de vendas e logística.';
COMMENT ON COLUMN staging.stg_sellers.total_orders              IS 'Pedidos únicos atendidos pelo seller (COUNT DISTINCT order_id em stg_order_items).';
COMMENT ON COLUMN staging.stg_sellers.total_items_sold          IS 'Total de linhas em stg_order_items para este seller (itens individuais vendidos).';
COMMENT ON COLUMN staging.stg_sellers.total_revenue             IS 'Soma de price + freight_value de todos os itens válidos deste seller.';
COMMENT ON COLUMN staging.stg_sellers.avg_ticket                IS 'Receita total dividida pelo número de pedidos únicos.';
COMMENT ON COLUMN staging.stg_sellers.avg_freight_ratio         IS 'Média do freight_ratio dos itens deste seller. Indica quanto do valor pago é frete.';
COMMENT ON COLUMN staging.stg_sellers.late_order_rate           IS 'Proporção de pedidos entregues com atraso. 0.0 a 1.0.';
COMMENT ON COLUMN staging.stg_sellers.avg_delivery_days         IS 'Média de dias entre purchase_timestamp e delivered_customer_date.';
COMMENT ON COLUMN staging.stg_sellers.median_delivery_days      IS 'Mediana de dias de entrega — mais robusta que média para sellers com poucos pedidos.';
COMMENT ON COLUMN staging.stg_sellers.revenue_percentile        IS 'Percentil de receita total do seller em relação a todos os sellers.';
COMMENT ON COLUMN staging.stg_sellers.seller_segment            IS 'Segmento de performance: PLATINUM / GOLD / SILVER / BRONZE.';
COMMENT ON COLUMN staging.stg_sellers.row_hash                  IS 'MD5 das colunas originais de cadastro para detecção de mudanças (CDC).';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO staging.stg_sellers (
    seller_id,
    seller_zip_code_prefix,
    seller_city,
    seller_state,
    city_normalized,
    state_is_valid,
    total_orders,
    total_items_sold,
    total_revenue,
    avg_ticket,
    avg_freight_ratio,
    total_delivered_orders,
    total_late_orders,
    late_order_rate,
    avg_delivery_days,
    median_delivery_days,
    revenue_percentile,
    seller_segment,
    is_valid,
    invalid_reason,
    row_hash,
    loaded_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casted — limpeza e tipagem do cadastro raw
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(seller_id)                                             AS seller_id,
        LPAD(
            REGEXP_REPLACE(TRIM(seller_zip_code_prefix::TEXT), '[^0-9]', '', 'g'),
            5, '0'
        )                                                           AS seller_zip_code_prefix,
        TRIM(seller_city)                                           AS seller_city,
        UPPER(TRIM(seller_state))                                   AS seller_state
    FROM olist.sellers
    WHERE TRIM(seller_id) IS NOT NULL
      AND TRIM(seller_id) <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: sales_metrics — métricas de vendas por seller
-- JOIN com stg_order_items para agregar receita e volume
-- Usamos apenas itens válidos (is_valid = TRUE) para métricas limpas
-- -----------------------------------------------------------------------------
sales_metrics AS (
    SELECT
        seller_id,
        COUNT(DISTINCT order_id)                                    AS total_orders,
        COUNT(*)                                                    AS total_items_sold,
        ROUND(SUM(total_amount)::NUMERIC, 2)                        AS total_revenue,
        ROUND(
            SUM(total_amount) / NULLIF(COUNT(DISTINCT order_id), 0)
        ::NUMERIC, 2)                                               AS avg_ticket,
        ROUND(AVG(freight_ratio)::NUMERIC, 4)                       AS avg_freight_ratio
    FROM staging.stg_order_items
    WHERE is_valid = TRUE
    GROUP BY seller_id
),

-- -----------------------------------------------------------------------------
-- CTE 3: logistics_metrics — métricas de entrega por seller
-- JOIN com stg_orders para calcular atrasos e tempo de entrega
-- Considera apenas pedidos delivered com dados de logística confiáveis
-- -----------------------------------------------------------------------------
logistics_metrics AS (
    SELECT
        oi.seller_id,
        COUNT(DISTINCT oi.order_id)
            FILTER (WHERE o.order_status = 'delivered')             AS total_delivered_orders,
        COUNT(DISTINCT oi.order_id)
            FILTER (WHERE o.is_late = TRUE)                         AS total_late_orders,
        ROUND(AVG(o.delivery_time_days)
            FILTER (WHERE o.order_status = 'delivered'
                      AND o.is_valid = TRUE)
        ::NUMERIC, 2)                                               AS avg_delivery_days,
        ROUND(
            PERCENTILE_CONT(0.5) WITHIN GROUP (
                ORDER BY o.delivery_time_days
            ) FILTER (WHERE o.order_status = 'delivered'
                        AND o.is_valid = TRUE)
        ::NUMERIC, 2)                                               AS median_delivery_days
    FROM staging.stg_order_items oi
    JOIN staging.stg_orders o ON oi.order_id = o.order_id
    GROUP BY oi.seller_id
),

-- -----------------------------------------------------------------------------
-- CTE 4: combined — une cadastro + métricas de vendas + métricas de logística
-- LEFT JOIN garante que sellers sem vendas ainda aparecem (sellers inativos)
-- -----------------------------------------------------------------------------
combined AS (
    SELECT
        c.seller_id,
        c.seller_zip_code_prefix,
        c.seller_city,
        c.seller_state,

        -- Padronização geográfica
        LOWER(TRIM(c.seller_city))                                  AS city_normalized,
        c.seller_state IN (
            'AC', 'AL', 'AP', 'AM', 'BA', 'CE', 'DF', 'ES', 'GO',
            'MA', 'MT', 'MS', 'MG', 'PA', 'PB', 'PR', 'PE', 'PI',
            'RJ', 'RN', 'RS', 'RO', 'RR', 'SC', 'SP', 'SE', 'TO'
        )                                                           AS state_is_valid,

        -- Métricas de vendas (0 se seller inativo)
        COALESCE(sm.total_orders, 0)                                AS total_orders,
        COALESCE(sm.total_items_sold, 0)                            AS total_items_sold,
        COALESCE(sm.total_revenue, 0)                               AS total_revenue,
        sm.avg_ticket,
        sm.avg_freight_ratio,

        -- Métricas de logística (NULL se sem entregas)
        COALESCE(lm.total_delivered_orders, 0)                      AS total_delivered_orders,
        COALESCE(lm.total_late_orders, 0)                           AS total_late_orders,

        -- Taxa de atraso
        ROUND(
            lm.total_late_orders::NUMERIC
            / NULLIF(lm.total_delivered_orders, 0)
        , 4)                                                        AS late_order_rate,

        lm.avg_delivery_days,
        lm.median_delivery_days

    FROM casted c
    LEFT JOIN sales_metrics   sm ON c.seller_id = sm.seller_id
    LEFT JOIN logistics_metrics lm ON c.seller_id = lm.seller_id
),

-- -----------------------------------------------------------------------------
-- CTE 5: with_percentiles — calcula percentil de receita para segmentação
-- PERCENT_RANK() retorna 0.0 a 1.0, multiplicamos por 100 para legibilidade
-- -----------------------------------------------------------------------------
global_stats AS (
    SELECT
        PERCENTILE_CONT(0.5)
            WITHIN GROUP (ORDER BY total_revenue) AS median_revenue_global,
        AVG(late_order_rate) AS avg_late_rate_global
    FROM combined
),
with_percentiles AS (
    SELECT
        c.*,

        ROUND(
            (PERCENT_RANK() OVER (ORDER BY total_revenue) * 100)::NUMERIC
        , 2) AS revenue_percentile,

        gs.avg_late_rate_global,
        gs.median_revenue_global

    FROM combined c
    CROSS JOIN global_stats gs
),


-- -----------------------------------------------------------------------------
-- CTE 6: validated — regras de qualidade e segmentação final
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        -- Segmentação de performance
        CASE
            -- PLATINUM: top 10% de receita E taxa de atraso abaixo da média global
            WHEN revenue_percentile >= 90
             AND (late_order_rate <= avg_late_rate_global OR late_order_rate IS NULL)
            THEN 'PLATINUM'

            -- GOLD: top 10% de receita OU taxa de atraso abaixo da média global
            WHEN revenue_percentile >= 90
              OR (late_order_rate < avg_late_rate_global AND total_orders >= 10)
            THEN 'GOLD'

            -- SILVER: receita acima da mediana e ao menos 5 pedidos
            WHEN total_revenue >= median_revenue_global
             AND total_orders >= 5
            THEN 'SILVER'

            -- BRONZE: demais (inclui sellers inativos)
            ELSE 'BRONZE'
        END                                                         AS seller_segment,

        -- Regras de qualidade
        CASE
            WHEN seller_zip_code_prefix !~ '^[0-9]{5}$'    THEN FALSE
            WHEN state_is_valid = FALSE                     THEN FALSE
            WHEN total_orders = 0                           THEN FALSE
            ELSE TRUE
        END                                                         AS is_valid,

        CASE
            WHEN seller_zip_code_prefix !~ '^[0-9]{5}$'
            THEN 'R01: CEP inválido: ' || seller_zip_code_prefix

            WHEN state_is_valid = FALSE
            THEN 'R02: UF inválida: ' || seller_state

            WHEN total_orders = 0
            THEN 'R03: seller sem vendas registradas (inativo)'

            ELSE NULL
        END                                                         AS invalid_reason

    FROM with_percentiles
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL
-- -----------------------------------------------------------------------------
SELECT
    seller_id,
    seller_zip_code_prefix,
    seller_city,
    seller_state,
    city_normalized,
    state_is_valid,
    total_orders,
    total_items_sold,
    total_revenue,
    avg_ticket,
    avg_freight_ratio,
    total_delivered_orders,
    total_late_orders,
    late_order_rate,
    avg_delivery_days,
    median_delivery_days,
    revenue_percentile,
    seller_segment,
    is_valid,
    invalid_reason,

    -- Hash CDC apenas das colunas de cadastro originais
    -- Métricas derivadas mudam naturalmente conforme chegam novos pedidos
    MD5(
        COALESCE(seller_id, '')                 || '|' ||
        COALESCE(seller_zip_code_prefix, '')    || '|' ||
        COALESCE(seller_city, '')               || '|' ||
        COALESCE(seller_state, '')
    )                                                               AS row_hash,

    CURRENT_TIMESTAMP                                               AS loaded_at

FROM validated;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Estado: filtros geográficos
CREATE INDEX IF NOT EXISTS idx_stg_sellers_state
    ON staging.stg_sellers (seller_state);

-- CEP: JOIN com geolocation
CREATE INDEX IF NOT EXISTS idx_stg_sellers_zip
    ON staging.stg_sellers (seller_zip_code_prefix);

-- Segmento: filtros de performance
CREATE INDEX IF NOT EXISTS idx_stg_sellers_segment
    ON staging.stg_sellers (seller_segment);

-- Receita: ordenações e filtros de ranking
CREATE INDEX IF NOT EXISTS idx_stg_sellers_revenue
    ON staging.stg_sellers (total_revenue DESC);

-- Índice parcial: apenas sellers ativos (excluindo inativos)
CREATE INDEX IF NOT EXISTS idx_stg_sellers_active
    ON staging.stg_sellers (seller_id, total_revenue)
    WHERE total_orders > 0;

-- Índice parcial para inválidos
CREATE INDEX IF NOT EXISTS idx_stg_sellers_invalid
    ON staging.stg_sellers (is_valid, invalid_reason)
    WHERE is_valid = FALSE;



-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.sellers)            AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_sellers)      AS total_staging,
    (SELECT COUNT(*) FROM olist.sellers)
        - (SELECT COUNT(*) FROM staging.stg_sellers) AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                        AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_sellers
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                        AS ocorrencias
FROM staging.stg_sellers
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Distribuição por segmento de performance
SELECT
    seller_segment,
    COUNT(*)                                                        AS sellers,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(MIN(total_revenue)::NUMERIC, 2)                           AS receita_minima,
    ROUND(MAX(total_revenue)::NUMERIC, 2)                           AS receita_maxima,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS atraso_medio
FROM staging.stg_sellers
GROUP BY seller_segment
ORDER BY receita_media DESC;

-- 4.5 Estatísticas gerais de performance
SELECT
    COUNT(*)                                                        AS total_sellers,
    COUNT(*) FILTER (WHERE total_orders > 0)                        AS sellers_ativos,
    COUNT(*) FILTER (WHERE total_orders = 0)                        AS sellers_inativos,
    ROUND(AVG(total_orders)::NUMERIC, 1)                            AS pedidos_medio_por_seller,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media_por_seller,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY total_revenue)::NUMERIC, 2)         AS receita_mediana_por_seller,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS taxa_atraso_media,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias,
    ROUND(AVG(median_delivery_days)::NUMERIC, 1)                    AS entrega_mediana_dias
FROM staging.stg_sellers
WHERE total_orders > 0;

-- 4.6 Concentração de receita — análise de Pareto (80/20)
WITH ranked AS (
    SELECT
        seller_id,
        total_revenue,
        SUM(total_revenue) OVER ()                                  AS receita_total_geral,
        SUM(total_revenue) OVER (ORDER BY total_revenue DESC)       AS receita_acumulada,
        COUNT(*) OVER ()                                            AS total_sellers,
        ROW_NUMBER() OVER (ORDER BY total_revenue DESC)             AS rank_receita
    FROM staging.stg_sellers
    WHERE total_orders > 0
)
SELECT
    ROUND(rank_receita * 100.0 / total_sellers, 0)                  AS percentual_sellers,
    ROUND(receita_acumulada * 100.0 / receita_total_geral, 1)       AS percentual_receita_acumulada,
    COUNT(*)                                                        AS sellers_no_grupo
FROM ranked
WHERE rank_receita * 100.0 / total_sellers IN (10, 20, 30, 50)
   OR rank_receita = 1
GROUP BY
    ROUND(rank_receita * 100.0 / total_sellers, 0),
    ROUND(receita_acumulada * 100.0 / receita_total_geral, 1),
ORDER BY percentual_sellers;

-- 4.7 Top 10 estados por receita de sellers
SELECT
    seller_state,
    COUNT(DISTINCT seller_id)                                       AS sellers,
    ROUND(SUM(total_revenue)::NUMERIC, 2)                           AS receita_total,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS atraso_medio,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias
FROM staging.stg_sellers
WHERE total_orders > 0
GROUP BY seller_state
ORDER BY receita_total DESC
LIMIT 10;

-- 4.8 Hashes — integridade CDC
SELECT
    COUNT(*)                                                        AS total,
    COUNT(DISTINCT row_hash)                                        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                             AS hashes_duplicados
FROM staging.stg_sellers;

-- 4.6 CORRIGIDA — Concentração de receita (Pareto)
WITH ranked AS (
    SELECT
        seller_id,
        total_revenue,
        SUM(total_revenue) OVER ()                          AS receita_total_geral,
        PERCENT_RANK() OVER (ORDER BY total_revenue DESC)   AS pct_rank
    FROM staging.stg_sellers
    WHERE total_orders > 0
),
faixas AS (
    SELECT
        CASE
            WHEN pct_rank <= 0.10 THEN 'Top 10% sellers'
            WHEN pct_rank <= 0.20 THEN 'Top 20% sellers'
            WHEN pct_rank <= 0.30 THEN 'Top 30% sellers'
            WHEN pct_rank <= 0.50 THEN 'Top 50% sellers'
            ELSE                       'Bottom 50% sellers'
        END                                                 AS faixa,
        CASE
            WHEN pct_rank <= 0.10 THEN 1
            WHEN pct_rank <= 0.20 THEN 2
            WHEN pct_rank <= 0.30 THEN 3
            WHEN pct_rank <= 0.50 THEN 4
            ELSE                       5
        END                                                 AS ordem,
        total_revenue,
        receita_total_geral
    FROM ranked
)
SELECT
    faixa,
    COUNT(*)                                                AS qtd_sellers,
    ROUND(SUM(total_revenue)::NUMERIC, 2)                   AS receita_da_faixa,
    ROUND(
        SUM(total_revenue) * 100.0 / MAX(receita_total_geral)
    , 1)                                                    AS percentual_da_receita
FROM faixas
GROUP BY faixa, ordem
ORDER BY ordem;
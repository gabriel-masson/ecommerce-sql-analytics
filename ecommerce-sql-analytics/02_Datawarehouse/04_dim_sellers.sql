-- =============================================================================
-- SCRIPT  : 04_dim_sellers.sql
-- SCHEMA  : warehouse
-- ORIGEM  : staging.stg_sellers
-- OBJETIVO: Criar a dimensão de sellers com chave surrogate, atributos
--           geográficos, métricas de performance e segmentação.
--
-- GRANULARIDADE: 1 linha por seller_id
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.dim_sellers;

CREATE TABLE warehouse.dim_sellers (

    -- -------------------------------------------------------------------------
    -- Chave surrogate
    -- -------------------------------------------------------------------------
    seller_sk                   SERIAL          NOT NULL,
    seller_id                   VARCHAR(50)     NOT NULL,   -- chave natural

    -- -------------------------------------------------------------------------
    -- Atributos geográficos
    -- -------------------------------------------------------------------------
    zip_code_prefix             CHAR(5)         NOT NULL,
    city                        VARCHAR(100)    NOT NULL,
    city_normalized             VARCHAR(100)    NOT NULL,
    state                       CHAR(2)         NOT NULL,
    region                      VARCHAR(20)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Métricas de vendas — herdadas da staging
    -- -------------------------------------------------------------------------
    total_orders                INTEGER         NOT NULL DEFAULT 0,
    total_items_sold            INTEGER         NOT NULL DEFAULT 0,
    total_revenue               NUMERIC(14, 2)  NOT NULL DEFAULT 0,
    avg_ticket                  NUMERIC(10, 2),
    avg_freight_ratio           NUMERIC(6,  4),

    -- -------------------------------------------------------------------------
    -- Métricas de logística — herdadas da staging
    -- -------------------------------------------------------------------------
    total_delivered_orders      INTEGER         NOT NULL DEFAULT 0,
    total_late_orders           INTEGER         NOT NULL DEFAULT 0,
    late_order_rate             NUMERIC(6,  4),
    avg_delivery_days           NUMERIC(8,  2),
    median_delivery_days        NUMERIC(8,  2),

    -- -------------------------------------------------------------------------
    -- Segmentação e classificação
    -- -------------------------------------------------------------------------

    -- Segmento de performance (da staging): PLATINUM / GOLD / SILVER / BRONZE
    seller_segment              VARCHAR(20)     NOT NULL DEFAULT 'BRONZE',

    -- Percentil de receita (0-100)
    revenue_percentile          NUMERIC(6,  2),

    -- Cobertura geográfica de vendas derivada dos pedidos atendidos
    -- LOCAL:    vende principalmente para seu próprio estado (>70% dos pedidos)
    -- REGIONAL: vende para estados da mesma região (>50% dos pedidos)
    -- NACIONAL: vende para todo o Brasil
    -- Calculado via subquery no INSERT a partir de stg_order_items + stg_customers
    geographic_coverage         VARCHAR(15)     NOT NULL DEFAULT 'NACIONAL',

    -- Classificação de maturidade operacional
    -- STARTER:      < 10 pedidos
    -- GROWING:      10-99 pedidos
    -- ESTABLISHED:  100-499 pedidos
    -- MATURE:       500+ pedidos
    maturity_level              VARCHAR(15)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Metadados de controle
    -- -------------------------------------------------------------------------
    source_system               VARCHAR(20)     NOT NULL DEFAULT 'olist',
    dw_created_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    dw_updated_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT dim_sellers_pk           PRIMARY KEY (seller_sk),
    CONSTRAINT dim_sellers_seller_id    UNIQUE (seller_id)
);

-- Comentários
COMMENT ON TABLE  warehouse.dim_sellers                         IS 'Dimensão de sellers com atributos geográficos, métricas de performance e segmentação. Origem: staging.stg_sellers.';
COMMENT ON COLUMN warehouse.dim_sellers.seller_sk               IS 'Chave surrogate sequencial. Use para todos os JOINs com tabelas fato.';
COMMENT ON COLUMN warehouse.dim_sellers.seller_id               IS 'Chave natural do sistema fonte (hash Olist).';
COMMENT ON COLUMN warehouse.dim_sellers.region                  IS 'Região geográfica brasileira: Norte, Nordeste, Centro-Oeste, Sudeste, Sul.';
COMMENT ON COLUMN warehouse.dim_sellers.seller_segment          IS 'Segmento de performance calculado na staging: PLATINUM / GOLD / SILVER / BRONZE.';
COMMENT ON COLUMN warehouse.dim_sellers.geographic_coverage     IS 'Abrangência geográfica das vendas: LOCAL (>70% no próprio estado), REGIONAL (>50% na região), NACIONAL.';
COMMENT ON COLUMN warehouse.dim_sellers.maturity_level          IS 'Maturidade operacional por volume de pedidos: STARTER / GROWING / ESTABLISHED / MATURE.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO warehouse.dim_sellers (
    seller_id,
    zip_code_prefix,
    city,
    city_normalized,
    state,
    region,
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
    seller_segment,
    revenue_percentile,
    geographic_coverage,
    maturity_level,
    source_system,
    dw_created_at,
    dw_updated_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: base — seleciona sellers válidos e ativos da staging
-- -----------------------------------------------------------------------------
base AS (
    SELECT
        seller_id,
        seller_zip_code_prefix                                      AS zip_code_prefix,
        seller_city                                                 AS city,
        city_normalized,
        seller_state                                                AS state,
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
        seller_segment,
        revenue_percentile
    FROM staging.stg_sellers
    WHERE is_valid = TRUE
),

-- -----------------------------------------------------------------------------
-- CTE 2: seller_geography — calcula cobertura geográfica real de cada seller
--
-- LÓGICA:
-- Conta pedidos do seller por estado do cliente (via stg_order_items + stg_customers)
-- Se >70% dos pedidos são para o próprio estado do seller → LOCAL
-- Se >50% dos pedidos são para estados da mesma região   → REGIONAL
-- Caso contrário                                         → NACIONAL
-- -----------------------------------------------------------------------------
seller_state_distribution AS (
    SELECT
        oi.seller_id,
        c.customer_state,
        COUNT(DISTINCT oi.order_id)                                 AS orders_to_state
    FROM staging.stg_order_items oi
    JOIN staging.stg_orders o      ON oi.order_id  = o.order_id
    JOIN staging.stg_customers c   ON o.customer_id = c.customer_id
    WHERE oi.is_valid = TRUE
      AND o.is_valid  = TRUE
      AND c.is_valid  = TRUE
    GROUP BY oi.seller_id, c.customer_state
),

seller_total_orders AS (
    SELECT
        seller_id,
        SUM(orders_to_state)                                        AS total_orders_geo
    FROM seller_state_distribution
    GROUP BY seller_id
),

seller_geography AS (
    SELECT
        ssd.seller_id,
        -- Percentual de pedidos para o próprio estado do seller
        ROUND(
            SUM(ssd.orders_to_state)
            FILTER (WHERE ssd.customer_state = b.state)
            * 100.0 / NULLIF(sto.total_orders_geo, 0)
        , 2)                                                        AS pct_orders_own_state,

        -- Percentual de pedidos para estados da mesma região
        ROUND(
            SUM(ssd.orders_to_state)
            FILTER (WHERE ssd.customer_state IN (
                SELECT s2.seller_state
                FROM staging.stg_sellers s2
                WHERE
                    -- Mesma região usando o mapeamento inline
                    CASE b.state
                        WHEN 'AC' THEN 'Norte'    WHEN 'AP' THEN 'Norte'
                        WHEN 'AM' THEN 'Norte'    WHEN 'PA' THEN 'Norte'
                        WHEN 'RO' THEN 'Norte'    WHEN 'RR' THEN 'Norte'
                        WHEN 'TO' THEN 'Norte'
                        WHEN 'AL' THEN 'Nordeste' WHEN 'BA' THEN 'Nordeste'
                        WHEN 'CE' THEN 'Nordeste' WHEN 'MA' THEN 'Nordeste'
                        WHEN 'PB' THEN 'Nordeste' WHEN 'PE' THEN 'Nordeste'
                        WHEN 'PI' THEN 'Nordeste' WHEN 'RN' THEN 'Nordeste'
                        WHEN 'SE' THEN 'Nordeste'
                        WHEN 'DF' THEN 'Centro-Oeste' WHEN 'GO' THEN 'Centro-Oeste'
                        WHEN 'MS' THEN 'Centro-Oeste' WHEN 'MT' THEN 'Centro-Oeste'
                        WHEN 'ES' THEN 'Sudeste'  WHEN 'MG' THEN 'Sudeste'
                        WHEN 'RJ' THEN 'Sudeste'  WHEN 'SP' THEN 'Sudeste'
                        WHEN 'PR' THEN 'Sul'      WHEN 'RS' THEN 'Sul'
                        WHEN 'SC' THEN 'Sul'
                        ELSE 'Outro'
                    END
                    =
                    CASE s2.seller_state
                        WHEN 'AC' THEN 'Norte'    WHEN 'AP' THEN 'Norte'
                        WHEN 'AM' THEN 'Norte'    WHEN 'PA' THEN 'Norte'
                        WHEN 'RO' THEN 'Norte'    WHEN 'RR' THEN 'Norte'
                        WHEN 'TO' THEN 'Norte'
                        WHEN 'AL' THEN 'Nordeste' WHEN 'BA' THEN 'Nordeste'
                        WHEN 'CE' THEN 'Nordeste' WHEN 'MA' THEN 'Nordeste'
                        WHEN 'PB' THEN 'Nordeste' WHEN 'PE' THEN 'Nordeste'
                        WHEN 'PI' THEN 'Nordeste' WHEN 'RN' THEN 'Nordeste'
                        WHEN 'SE' THEN 'Nordeste'
                        WHEN 'DF' THEN 'Centro-Oeste' WHEN 'GO' THEN 'Centro-Oeste'
                        WHEN 'MS' THEN 'Centro-Oeste' WHEN 'MT' THEN 'Centro-Oeste'
                        WHEN 'ES' THEN 'Sudeste'  WHEN 'MG' THEN 'Sudeste'
                        WHEN 'RJ' THEN 'Sudeste'  WHEN 'SP' THEN 'Sudeste'
                        WHEN 'PR' THEN 'Sul'      WHEN 'RS' THEN 'Sul'
                        WHEN 'SC' THEN 'Sul'
                        ELSE 'Outro'
                    END
            ))
            * 100.0 / NULLIF(sto.total_orders_geo, 0)
        , 2)                                                        AS pct_orders_own_region

    FROM seller_state_distribution ssd
    JOIN seller_total_orders sto ON ssd.seller_id = sto.seller_id
    JOIN base b                  ON ssd.seller_id = b.seller_id
    GROUP BY ssd.seller_id, sto.total_orders_geo
),

-- -----------------------------------------------------------------------------
-- CTE 3: enriched — une base + geografia + atributos derivados
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        b.*,

        -- Região geográfica do seller
        CASE b.state
            WHEN 'AC' THEN 'Norte'          WHEN 'AP' THEN 'Norte'
            WHEN 'AM' THEN 'Norte'          WHEN 'PA' THEN 'Norte'
            WHEN 'RO' THEN 'Norte'          WHEN 'RR' THEN 'Norte'
            WHEN 'TO' THEN 'Norte'
            WHEN 'AL' THEN 'Nordeste'       WHEN 'BA' THEN 'Nordeste'
            WHEN 'CE' THEN 'Nordeste'       WHEN 'MA' THEN 'Nordeste'
            WHEN 'PB' THEN 'Nordeste'       WHEN 'PE' THEN 'Nordeste'
            WHEN 'PI' THEN 'Nordeste'       WHEN 'RN' THEN 'Nordeste'
            WHEN 'SE' THEN 'Nordeste'
            WHEN 'DF' THEN 'Centro-Oeste'   WHEN 'GO' THEN 'Centro-Oeste'
            WHEN 'MS' THEN 'Centro-Oeste'   WHEN 'MT' THEN 'Centro-Oeste'
            WHEN 'ES' THEN 'Sudeste'        WHEN 'MG' THEN 'Sudeste'
            WHEN 'RJ' THEN 'Sudeste'        WHEN 'SP' THEN 'Sudeste'
            WHEN 'PR' THEN 'Sul'            WHEN 'RS' THEN 'Sul'
            WHEN 'SC' THEN 'Sul'
            ELSE 'Não identificado'
        END                                                         AS region,

        -- Cobertura geográfica baseada na distribuição real de pedidos
        CASE
            WHEN sg.pct_orders_own_state >= 70  THEN 'LOCAL'
            WHEN sg.pct_orders_own_region >= 50 THEN 'REGIONAL'
            ELSE                                     'NACIONAL'
        END                                                         AS geographic_coverage,

        -- Maturidade operacional por volume de pedidos
        CASE
            WHEN b.total_orders < 10    THEN 'STARTER'
            WHEN b.total_orders < 100   THEN 'GROWING'
            WHEN b.total_orders < 500   THEN 'ESTABLISHED'
            ELSE                             'MATURE'
        END                                                         AS maturity_level

    FROM base b
    LEFT JOIN seller_geography sg ON b.seller_id = sg.seller_id
)

SELECT
    seller_id,
    zip_code_prefix,
    city,
    city_normalized,
    state,
    region,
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
    seller_segment,
    revenue_percentile,
    geographic_coverage,
    maturity_level,
    'olist'                                                         AS source_system,
    CURRENT_TIMESTAMP                                               AS dw_created_at,
    CURRENT_TIMESTAMP                                               AS dw_updated_at
FROM enriched;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Lookup por chave natural
CREATE INDEX IF NOT EXISTS idx_dim_sellers_seller_id
    ON warehouse.dim_sellers (seller_id);

-- Filtros geográficos
CREATE INDEX IF NOT EXISTS idx_dim_sellers_state
    ON warehouse.dim_sellers (state);

CREATE INDEX IF NOT EXISTS idx_dim_sellers_region
    ON warehouse.dim_sellers (region);

-- Segmentação e performance
CREATE INDEX IF NOT EXISTS idx_dim_sellers_segment
    ON warehouse.dim_sellers (seller_segment);

CREATE INDEX IF NOT EXISTS idx_dim_sellers_maturity
    ON warehouse.dim_sellers (maturity_level);

-- Cobertura geográfica
CREATE INDEX IF NOT EXISTS idx_dim_sellers_coverage
    ON warehouse.dim_sellers (geographic_coverage);

-- Receita para rankings
CREATE INDEX IF NOT EXISTS idx_dim_sellers_revenue
    ON warehouse.dim_sellers (total_revenue DESC);

-- Índice parcial: apenas sellers MATURE e ESTABLISHED (análises de alto valor)
CREATE INDEX IF NOT EXISTS idx_dim_sellers_mature
    ON warehouse.dim_sellers (seller_sk, total_revenue)
    WHERE maturity_level IN ('MATURE', 'ESTABLISHED');


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem staging vs warehouse
SELECT
    (SELECT COUNT(*) FROM staging.stg_sellers WHERE is_valid = TRUE)  AS validos_staging,
    (SELECT COUNT(*) FROM warehouse.dim_sellers)                       AS total_warehouse,
    (SELECT COUNT(*) FROM staging.stg_sellers WHERE is_valid = TRUE)
    = (SELECT COUNT(*) FROM warehouse.dim_sellers)                     AS contagens_batem;

-- 4.2 Distribuição por segmento e maturidade
SELECT
    seller_segment,
    maturity_level,
    COUNT(*)                                                        AS sellers,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS atraso_medio,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias
FROM warehouse.dim_sellers
GROUP BY seller_segment, maturity_level
ORDER BY
    CASE seller_segment
        WHEN 'PLATINUM' THEN 1 WHEN 'GOLD'   THEN 2
        WHEN 'SILVER'   THEN 3 WHEN 'BRONZE' THEN 4
    END,
    CASE maturity_level
        WHEN 'MATURE'       THEN 1 WHEN 'ESTABLISHED' THEN 2
        WHEN 'GROWING'      THEN 3 WHEN 'STARTER'     THEN 4
    END;

-- 4.3 Distribuição por cobertura geográfica
SELECT
    geographic_coverage,
    COUNT(*)                                                        AS sellers,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media,
    ROUND(AVG(total_orders)::NUMERIC, 1)                            AS pedidos_medio
FROM warehouse.dim_sellers
GROUP BY geographic_coverage
ORDER BY sellers DESC;

-- 4.4 Top 10 estados por receita de sellers
SELECT
    state,
    region,
    COUNT(*)                                                        AS sellers,
    ROUND(SUM(total_revenue)::NUMERIC, 2)                           AS receita_total,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS atraso_medio,
    ROUND(AVG(avg_delivery_days)::NUMERIC, 1)                       AS entrega_media_dias
FROM warehouse.dim_sellers
WHERE total_orders > 0
GROUP BY state, region
ORDER BY receita_total DESC
LIMIT 10;

-- 4.5 Cruzamento segmento x cobertura geográfica
SELECT
    seller_segment,
    geographic_coverage,
    COUNT(*)                                                        AS sellers,
    ROUND(AVG(total_revenue)::NUMERIC, 2)                           AS receita_media
FROM warehouse.dim_sellers
GROUP BY seller_segment, geographic_coverage
ORDER BY
    CASE seller_segment
        WHEN 'PLATINUM' THEN 1 WHEN 'GOLD'   THEN 2
        WHEN 'SILVER'   THEN 3 WHEN 'BRONZE' THEN 4
    END,
    sellers DESC;

-- 4.6 Verificação de surrogate keys
SELECT
    COUNT(*)                                    AS total_registros,
    COUNT(DISTINCT seller_sk)                   AS sks_distintos,
    MIN(seller_sk)                              AS sk_minimo,
    MAX(seller_sk)                              AS sk_maximo,
    COUNT(*) = MAX(seller_sk)                   AS sem_gaps
FROM warehouse.dim_sellers;





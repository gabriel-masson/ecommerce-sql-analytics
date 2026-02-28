-- =============================================================================
-- SCRIPT  : 06_fct_order_items.sql
-- SCHEMA  : warehouse
-- ORIGEM  : staging.stg_order_items + dim_products + dim_sellers + fct_orders
-- OBJETIVO: Criar a tabela fato de itens com 1 linha por item de pedido,
--           conectando dimensões de produto e seller e herdando contexto
--           do pedido via fct_orders.
--
-- GRANULARIDADE: 1 linha por (order_id, order_item_id)
--
-- CONEXÕES:
--   → fct_orders    (order_sk — chave surrogate do pedido pai)
--   → dim_products  (product_sk)
--   → dim_sellers   (seller_sk)
--   → dim_date      (shipping_limit_date_sk)
--
-- APÓS A CARGA:
--   Executa UPDATE em fct_orders para preencher total_product_value
--   e total_freight_value — métricas que dependem dos itens agregados.
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.fct_order_items;

CREATE TABLE warehouse.fct_order_items (

    -- -------------------------------------------------------------------------
    -- Chave surrogate do fato
    -- -------------------------------------------------------------------------
    order_item_sk               SERIAL          NOT NULL,

    -- -------------------------------------------------------------------------
    -- Chaves naturais preservadas para rastreabilidade
    -- -------------------------------------------------------------------------
    order_id                    VARCHAR(50)     NOT NULL,
    order_item_id               SMALLINT        NOT NULL,

    -- -------------------------------------------------------------------------
    -- Chaves estrangeiras para dimensões e fatos relacionados
    -- -------------------------------------------------------------------------

    -- FK → fct_orders (pedido pai)
    order_sk                    INTEGER         NOT NULL,

    -- FK → dim_products
    product_sk                  INTEGER         NOT NULL,

    -- FK → dim_sellers
    seller_sk                   INTEGER         NOT NULL,

    -- FK → dim_date (prazo de envio do seller)
    shipping_limit_date_sk      INTEGER,

    -- -------------------------------------------------------------------------
    -- Métricas financeiras do item
    -- -------------------------------------------------------------------------
    price                       NUMERIC(10, 2)  NOT NULL,
    freight_value               NUMERIC(10, 2)  NOT NULL,
    total_amount                NUMERIC(10, 2)  NOT NULL,

    -- Proporção do frete no valor total do item
    freight_ratio               NUMERIC(6,  4),

    -- -------------------------------------------------------------------------
    -- Contexto do pedido (desnormalizado da staging para performance)
    -- -------------------------------------------------------------------------

    -- Quantidade total de itens no pedido
    items_in_order              SMALLINT        NOT NULL,

    -- Itens do mesmo seller neste pedido
    seller_items_in_order       SMALLINT        NOT NULL,

    -- Pedido com múltiplos sellers
    is_multivendor_order        BOOLEAN         NOT NULL DEFAULT FALSE,

    -- -------------------------------------------------------------------------
    -- Atributos do produto (desnormalizados para análises de frete)
    -- Evita JOINs custosos em queries analíticas de alto volume
    -- -------------------------------------------------------------------------
    product_category            VARCHAR(100),
    product_macro_category      VARCHAR(50),
    product_billable_weight_kg  NUMERIC(8,  4),
    product_size_category       VARCHAR(15),
    is_product_charged_by_volume BOOLEAN,

    -- -------------------------------------------------------------------------
    -- Atributos do seller (desnormalizados para análises de performance)
    -- -------------------------------------------------------------------------
    seller_state                CHAR(2),
    seller_segment              VARCHAR(20),

    -- -------------------------------------------------------------------------
    -- Flags de qualidade
    -- -------------------------------------------------------------------------
    is_valid_item               BOOLEAN         NOT NULL DEFAULT TRUE,

    -- -------------------------------------------------------------------------
    -- Metadados
    -- -------------------------------------------------------------------------
    dw_created_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT fct_order_items_pk          PRIMARY KEY (order_item_sk),
    CONSTRAINT fct_order_items_natural_uq  UNIQUE (order_id, order_item_id),
    CONSTRAINT fct_order_items_order_fk    FOREIGN KEY (order_sk)
                                               REFERENCES warehouse.fct_orders (order_sk),
    CONSTRAINT fct_order_items_product_fk  FOREIGN KEY (product_sk)
                                               REFERENCES warehouse.dim_products (product_sk),
    CONSTRAINT fct_order_items_seller_fk   FOREIGN KEY (seller_sk)
                                               REFERENCES warehouse.dim_sellers (seller_sk)
);

-- Comentários
COMMENT ON TABLE  warehouse.fct_order_items                             IS 'Tabela fato de itens. 1 linha por item de pedido. Grão: (order_id, order_item_id).';
COMMENT ON COLUMN warehouse.fct_order_items.order_item_sk               IS 'Chave surrogate do item. PK da tabela.';
COMMENT ON COLUMN warehouse.fct_order_items.order_sk                    IS 'FK para fct_orders. Liga o item ao seu pedido pai.';
COMMENT ON COLUMN warehouse.fct_order_items.total_amount                IS 'Valor total pago pelo cliente neste item: price + freight_value.';
COMMENT ON COLUMN warehouse.fct_order_items.freight_ratio               IS 'Proporção do frete no valor total do item (0.0 a 1.0).';
COMMENT ON COLUMN warehouse.fct_order_items.product_billable_weight_kg  IS 'Peso faturável desnormalizado de dim_products. Evita JOIN em análises de frete.';
COMMENT ON COLUMN warehouse.fct_order_items.is_multivendor_order        IS 'TRUE se o pedido pai contém produtos de mais de um seller.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO warehouse.fct_order_items (
    order_id,
    order_item_id,
    order_sk,
    product_sk,
    seller_sk,
    shipping_limit_date_sk,
    price,
    freight_value,
    total_amount,
    freight_ratio,
    items_in_order,
    seller_items_in_order,
    is_multivendor_order,
    product_category,
    product_macro_category,
    product_billable_weight_kg,
    product_size_category,
    is_product_charged_by_volume,
    seller_state,
    seller_segment,
    is_valid_item,
    dw_created_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: items_base — itens válidos com lookup de SKs via JOINs
-- -----------------------------------------------------------------------------
items_base AS (
    SELECT
        oi.order_id,
        oi.order_item_id,
        oi.price,
        oi.freight_value,
        oi.total_amount,
        oi.freight_ratio,
        oi.items_in_order,
        oi.seller_items_in_order,
        oi.is_multivendor_order,
        oi.shipping_limit_date,
        oi.is_valid                                                 AS is_valid_item,

        -- Lookup order_id → order_sk
        fo.order_sk,

        -- Lookup product_id → product_sk
        dp.product_sk,
        dp.category_name                                            AS product_category,
        dp.macro_category                                           AS product_macro_category,
        dp.billable_weight_kg                                       AS product_billable_weight_kg,
        dp.size_category                                            AS product_size_category,
        dp.is_charged_by_volume                                     AS is_product_charged_by_volume,

        -- Lookup seller_id → seller_sk
        ds.seller_sk,
        ds.state                                                    AS seller_state,
        ds.seller_segment

    FROM staging.stg_order_items oi

    -- JOIN com fct_orders para obter order_sk
    JOIN warehouse.fct_orders fo
        ON oi.order_id = fo.order_id

    -- JOIN com dim_products para obter product_sk e atributos desnormalizados
    JOIN warehouse.dim_products dp
        ON oi.product_id = dp.product_id

    -- JOIN com dim_sellers para obter seller_sk e atributos desnormalizados
    JOIN warehouse.dim_sellers ds
        ON oi.seller_id = ds.seller_id
),

-- -----------------------------------------------------------------------------
-- CTE 2: with_date_keys — resolve shipping_limit_date para date_sk
-- -----------------------------------------------------------------------------
with_date_keys AS (
    SELECT
        *,
        CASE
            WHEN shipping_limit_date IS NOT NULL
            THEN TO_CHAR(shipping_limit_date, 'YYYYMMDD')::INTEGER
            ELSE NULL
        END                                                         AS shipping_limit_date_sk
    FROM items_base
)

SELECT
    order_id,
    order_item_id,
    order_sk,
    product_sk,
    seller_sk,
    shipping_limit_date_sk,
    price,
    freight_value,
    total_amount,
    freight_ratio,
    items_in_order,
    seller_items_in_order,
    is_multivendor_order,
    product_category,
    product_macro_category,
    product_billable_weight_kg,
    product_size_category,
    is_product_charged_by_volume,
    seller_state,
    seller_segment,
    is_valid_item,
    CURRENT_TIMESTAMP                                               AS dw_created_at
FROM with_date_keys;


-- =============================================================================
-- PASSO 3 — UPDATE EM fct_orders
-- Preenche total_product_value e total_freight_value que dependem dos itens
-- Executa APÓS a carga completa de fct_order_items
-- =============================================================================

UPDATE warehouse.fct_orders fo
SET
    total_product_value = sub.total_product_value,
    total_freight_value = sub.total_freight_value,
    freight_ratio       = sub.freight_ratio
FROM (
    SELECT
        order_id,
        ROUND(SUM(price)::NUMERIC, 2)           AS total_product_value,
        ROUND(SUM(freight_value)::NUMERIC, 2)   AS total_freight_value,
        ROUND(
            SUM(freight_value)
            / NULLIF(SUM(price + freight_value), 0)
        ::NUMERIC, 4)                           AS freight_ratio
    FROM warehouse.fct_order_items
    WHERE is_valid_item = TRUE
    GROUP BY order_id
) sub
WHERE fo.order_id = sub.order_id;


-- =============================================================================
-- PASSO 4 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- FKs para dimensões (JOINs mais frequentes)
CREATE INDEX IF NOT EXISTS idx_fct_items_order_sk
    ON warehouse.fct_order_items (order_sk);

CREATE INDEX IF NOT EXISTS idx_fct_items_product_sk
    ON warehouse.fct_order_items (product_sk);

CREATE INDEX IF NOT EXISTS idx_fct_items_seller_sk
    ON warehouse.fct_order_items (seller_sk);

-- Filtros por categoria (análises de receita por categoria)
CREATE INDEX IF NOT EXISTS idx_fct_items_category
    ON warehouse.fct_order_items (product_macro_category, product_category);

-- Filtros por segmento de seller
CREATE INDEX IF NOT EXISTS idx_fct_items_seller_segment
    ON warehouse.fct_order_items (seller_segment);

-- Análises de frete
CREATE INDEX IF NOT EXISTS idx_fct_items_freight
    ON warehouse.fct_order_items (freight_ratio, product_size_category)
    WHERE is_valid_item = TRUE;

-- Índice parcial: itens válidos (base da maioria das análises)
CREATE INDEX IF NOT EXISTS idx_fct_items_valid
    ON warehouse.fct_order_items (order_sk, total_amount)
    WHERE is_valid_item = TRUE;



-- =============================================================================
-- PASSO 5 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 5.1 Contagem staging vs warehouse
SELECT
    (SELECT COUNT(*) FROM staging.stg_order_items)          AS total_staging,
    (SELECT COUNT(*) FROM warehouse.fct_order_items)        AS total_warehouse,
    (SELECT COUNT(*) FROM staging.stg_order_items)
    = (SELECT COUNT(*) FROM warehouse.fct_order_items)      AS contagens_batem;

-- 5.2 Receita total: fct_order_items vs stg_order_items (deve ser igual)
SELECT
    (SELECT ROUND(SUM(total_amount)::NUMERIC, 2)
     FROM warehouse.fct_order_items
     WHERE is_valid_item = TRUE)                            AS receita_warehouse,
    (SELECT ROUND(SUM(total_amount)::NUMERIC, 2)
     FROM staging.stg_order_items
     WHERE is_valid = TRUE)                                 AS receita_staging,
    (SELECT ROUND(SUM(total_amount)::NUMERIC, 2)
     FROM warehouse.fct_order_items WHERE is_valid_item = TRUE)
    =
    (SELECT ROUND(SUM(total_amount)::NUMERIC, 2)
     FROM staging.stg_order_items WHERE is_valid = TRUE)   AS receitas_batem;

-- 5.3 Verificação do UPDATE em fct_orders
SELECT
    COUNT(*) FILTER (WHERE total_product_value IS NULL
                      AND order_status = 'delivered')       AS delivered_sem_produto_value,
    COUNT(*) FILTER (WHERE total_freight_value IS NULL
                      AND order_status = 'delivered')       AS delivered_sem_freight_value,
    COUNT(*) FILTER (WHERE freight_ratio IS NULL
                      AND order_status = 'delivered')       AS delivered_sem_freight_ratio,
    ROUND(AVG(total_product_value)::NUMERIC, 2)             AS produto_medio,
    ROUND(AVG(total_freight_value)::NUMERIC, 2)             AS frete_medio,
    ROUND(AVG(freight_ratio)::NUMERIC, 4)                   AS freight_ratio_medio
FROM warehouse.fct_orders
WHERE order_status = 'delivered';

-- 5.4 Receita por macrocategoria
SELECT
    product_macro_category,
    COUNT(DISTINCT order_id)                                        AS pedidos,
    COUNT(*)                                                        AS itens,
    ROUND(SUM(price)::NUMERIC, 2)                                   AS receita_produto,
    ROUND(SUM(freight_value)::NUMERIC, 2)                           AS receita_frete,
    ROUND(SUM(total_amount)::NUMERIC, 2)                            AS receita_total,
    ROUND(AVG(freight_ratio)::NUMERIC, 4)                           AS freight_ratio_medio
FROM warehouse.fct_order_items
WHERE is_valid_item = TRUE
GROUP BY product_macro_category
ORDER BY receita_total DESC;

-- 5.5 Receita por segmento de seller
SELECT
    seller_segment,
    COUNT(DISTINCT order_sk)                                        AS pedidos,
    COUNT(*)                                                        AS itens,
    ROUND(SUM(total_amount)::NUMERIC, 2)                            AS receita_total,
    ROUND(AVG(freight_ratio)::NUMERIC, 4)                           AS freight_ratio_medio,
    ROUND(AVG(price)::NUMERIC, 2)                                   AS preco_medio
FROM warehouse.fct_order_items
WHERE is_valid_item = TRUE
GROUP BY seller_segment
ORDER BY
    CASE seller_segment
        WHEN 'PLATINUM' THEN 1 WHEN 'GOLD'   THEN 2
        WHEN 'SILVER'   THEN 3 WHEN 'BRONZE' THEN 4
    END;

-- 5.6 Verificação de integridade referencial das FKs
SELECT
    COUNT(*) FILTER (WHERE fo.order_sk    IS NULL)                  AS fk_order_quebrada,
    COUNT(*) FILTER (WHERE dp.product_sk  IS NULL)                  AS fk_product_quebrada,
    COUNT(*) FILTER (WHERE ds.seller_sk   IS NULL)                  AS fk_seller_quebrada
FROM warehouse.fct_order_items fi
LEFT JOIN warehouse.fct_orders   fo ON fi.order_sk   = fo.order_sk
LEFT JOIN warehouse.dim_products dp ON fi.product_sk = dp.product_sk
LEFT JOIN warehouse.dim_sellers  ds ON fi.seller_sk  = ds.seller_sk;

-- 5.7 Star Schema completo — query de teste integrando todas as tabelas
-- Esta query representa o padrão de uso do warehouse
SELECT
    dd.year,
    dd.month_name,
    dc.region                                                       AS customer_region,
    dp.macro_category,
    ds.seller_segment,
    COUNT(DISTINCT fo.order_id)                                     AS pedidos,
    ROUND(SUM(fi.total_amount)::NUMERIC, 2)                         AS receita_total,
    ROUND(AVG(fo.review_score)::NUMERIC, 2)                         AS satisfaction_score,
    ROUND(AVG(fo.delivery_time_days)::NUMERIC, 1)                   AS entrega_media_dias
FROM warehouse.fct_order_items fi
JOIN warehouse.fct_orders   fo ON fi.order_sk        = fo.order_sk
JOIN warehouse.dim_date     dd ON fo.purchase_date_sk = dd.date_sk
JOIN warehouse.dim_customers dc ON fo.customer_sk     = dc.customer_sk
JOIN warehouse.dim_products  dp ON fi.product_sk      = dp.product_sk
JOIN warehouse.dim_sellers   ds ON fi.seller_sk       = ds.seller_sk
WHERE fo.order_status = 'delivered'
  AND fo.is_logistics_reliable = TRUE
  AND dd.year = 2017
GROUP BY dd.year, dd.month_name, dd.month,
         dc.region, dp.macro_category, ds.seller_segment
ORDER BY dd.month, dc.region, receita_total DESC
LIMIT 20;




-- =============================================================================
-- SCRIPT  : 03_stg_order_items.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.order_items (raw)
-- OBJETIVO: Criar a tabela staging.stg_order_items com dados limpos, tipados,
--           enriquecidos com métricas de item/pedido e validados por linha.
-- DEPENDE : staging.stg_orders (para validação cruzada de datas - R04)
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA COM TIPOS CORRETOS
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_order_items;

CREATE TABLE staging.stg_order_items (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------
    order_id                VARCHAR(50)     NOT NULL,
    order_item_id           SMALLINT        NOT NULL,   -- sequencial do item no pedido
    product_id              VARCHAR(50)     NOT NULL,
    seller_id               VARCHAR(50)     NOT NULL,
    shipping_limit_date     TIMESTAMP       NOT NULL,   -- prazo do seller para envio
    price                   NUMERIC(10, 2)  NOT NULL,
    freight_value           NUMERIC(10, 2)  NOT NULL,

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — métricas de item e pedido
    -- -------------------------------------------------------------------------

    -- Valor total pago pelo cliente neste item (produto + frete)
    total_amount            NUMERIC(10, 2)  NOT NULL,

    -- Proporção do frete no valor total (0.0 a 1.0)
    -- Ex: 0.30 = frete representa 30% do valor pago
    freight_ratio           NUMERIC(6, 4),

    -- Quantidade total de itens no mesmo pedido
    items_in_order          SMALLINT        NOT NULL,

    -- Quantidade de itens do mesmo seller dentro do mesmo pedido
    seller_items_in_order   SMALLINT        NOT NULL,

    -- TRUE se o pedido tem mais de um seller diferente (característica de marketplace)
    is_multivendor_order    BOOLEAN         NOT NULL,

    -- TRUE se o shipping_limit_date é anterior à data de compra (anomalia)
    is_shipping_deadline_valid  BOOLEAN,

    -- -------------------------------------------------------------------------
    -- Colunas de auditoria e controle de qualidade
    -- -------------------------------------------------------------------------
    is_valid                BOOLEAN         NOT NULL DEFAULT TRUE,
    invalid_reason          TEXT,
    row_hash                VARCHAR(32)     NOT NULL,
    loaded_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints — PK composta (um pedido tem vários itens)
    -- -------------------------------------------------------------------------
    CONSTRAINT stg_order_items_pk PRIMARY KEY (order_id, order_item_id)
);

-- Comentários
COMMENT ON TABLE  staging.stg_order_items                           IS 'Itens dos pedidos Olist limpos e enriquecidos com métricas de valor e contexto de pedido. Origem: olist.order_items.';
COMMENT ON COLUMN staging.stg_order_items.order_item_id             IS 'Sequencial do item dentro do pedido. Começa em 1.';
COMMENT ON COLUMN staging.stg_order_items.total_amount              IS 'Valor total pago pelo cliente neste item: price + freight_value.';
COMMENT ON COLUMN staging.stg_order_items.freight_ratio             IS 'Proporção do frete sobre o valor total do item (0.0 a 1.0).';
COMMENT ON COLUMN staging.stg_order_items.items_in_order            IS 'Total de itens (linhas) no mesmo pedido.';
COMMENT ON COLUMN staging.stg_order_items.seller_items_in_order     IS 'Itens do mesmo seller dentro do mesmo pedido.';
COMMENT ON COLUMN staging.stg_order_items.is_multivendor_order      IS 'TRUE se o pedido contém produtos de mais de um seller.';
COMMENT ON COLUMN staging.stg_order_items.is_shipping_deadline_valid IS 'FALSE se o prazo de envio do seller é anterior à data de compra.';
COMMENT ON COLUMN staging.stg_order_items.row_hash                  IS 'MD5 das colunas originais para detecção de mudanças (CDC).';
COMMENT ON COLUMN staging.stg_order_items.loaded_at                 IS 'Timestamp de carga deste registro na camada staging.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO staging.stg_order_items (
    order_id,
    order_item_id,
    product_id,
    seller_id,
    shipping_limit_date,
    price,
    freight_value,
    total_amount,
    freight_ratio,
    items_in_order,
    seller_items_in_order,
    is_multivendor_order,
    is_shipping_deadline_valid,
    is_valid,
    invalid_reason,
    row_hash,
    loaded_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casted — converte tipos e trata strings vazias
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(order_id)                                      AS order_id,
        order_item_id::SMALLINT                             AS order_item_id,
        TRIM(product_id)                                    AS product_id,
        TRIM(seller_id)                                     AS seller_id,
        NULLIF(TRIM(shipping_limit_date), '')::TIMESTAMP    AS shipping_limit_date,
        price::NUMERIC(10, 2)                               AS price,
        freight_value::NUMERIC(10, 2)                       AS freight_value
    FROM olist.order_items
    WHERE TRIM(order_id)    IS NOT NULL AND TRIM(order_id)    <> ''
      AND TRIM(product_id)  IS NOT NULL AND TRIM(product_id)  <> ''
      AND TRIM(seller_id)   IS NOT NULL AND TRIM(seller_id)   <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: order_context — agrega informações no nível do pedido
-- Calculamos aqui tudo que depende de VER O PEDIDO INTEIRO antes de avaliar
-- cada linha individualmente. Window functions são a ferramenta certa aqui.
--
-- NOTA TÉCNICA: O PostgreSQL NÃO suporta COUNT(DISTINCT ...) OVER (PARTITION BY ...).
-- Para contar sellers distintos por pedido usamos a técnica do DENSE_RANK:
--   DENSE_RANK() ASC + DENSE_RANK() DESC - 1 = total de valores distintos
-- Essa é a solução idiomática e performática no PostgreSQL.
-- -----------------------------------------------------------------------------
order_context AS (
    SELECT
        order_id,
        order_item_id,
        product_id,
        seller_id,
        shipping_limit_date,
        price,
        freight_value,

        -- Quantidade total de itens no pedido
        COUNT(*) OVER (
            PARTITION BY order_id
        )::SMALLINT                                         AS items_in_order,

        -- Quantidade de sellers DISTINTOS no pedido
        -- Técnica: DENSE_RANK ASC + DENSE_RANK DESC - 1 = count distinct
        -- Equivale a COUNT(DISTINCT seller_id) mas compatível com window functions
        (
            DENSE_RANK() OVER (PARTITION BY order_id ORDER BY seller_id ASC)
          + DENSE_RANK() OVER (PARTITION BY order_id ORDER BY seller_id DESC)
          - 1
        )                                                   AS distinct_sellers_in_order,

        -- Quantidade de itens do mesmo seller no mesmo pedido
        COUNT(*) OVER (
            PARTITION BY order_id, seller_id
        )::SMALLINT                                         AS seller_items_in_order

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: enriched — calcula métricas de valor e flags derivadas
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        oc.order_id,
        oc.order_item_id,
        oc.product_id,
        oc.seller_id,
        oc.shipping_limit_date,
        oc.price,
        oc.freight_value,

        -- Valor total do item
        ROUND(oc.price + oc.freight_value, 2)               AS total_amount,

        -- Proporção do frete (evita divisão por zero com NULLIF)
        ROUND(
            oc.freight_value / NULLIF(oc.price + oc.freight_value, 0)
        , 4)                                                AS freight_ratio,

        oc.items_in_order,
        oc.seller_items_in_order,

        -- Pedido multivendor se tiver mais de 1 seller distinto
        (oc.distinct_sellers_in_order > 1)                  AS is_multivendor_order,

        -- Validação cruzada com staging.stg_orders (R04)
        -- O prazo de envio não pode ser anterior à data de compra
        CASE
            WHEN oc.shipping_limit_date IS NULL THEN NULL
            WHEN so.order_purchase_timestamp IS NULL THEN NULL
            WHEN oc.shipping_limit_date < so.order_purchase_timestamp THEN FALSE
            ELSE TRUE
        END                                                 AS is_shipping_deadline_valid,

        -- Trazemos o purchase_timestamp para usar na validação R04
        so.order_purchase_timestamp

    FROM order_context oc
    -- JOIN com staging.stg_orders para validação cruzada de datas
    LEFT JOIN staging.stg_orders so ON oc.order_id = so.order_id
),

-- -----------------------------------------------------------------------------
-- CTE 4: validated — aplica regras de qualidade por linha
-- Regras:
--   R01: price deve ser > 0
--   R02: freight_value deve ser >= 0
--   R03: order_item_id deve ser >= 1
--   R04: shipping_limit_date não pode ser anterior à data de compra
--   R05: freight_ratio acima de 95% é suspeito (frete > produto)
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        CASE
            -- R01: preço zerado ou negativo
            WHEN price <= 0
            THEN FALSE

            -- R02: frete negativo
            WHEN freight_value < 0
            THEN FALSE

            -- R03: order_item_id inválido
            WHEN order_item_id < 1
            THEN FALSE

            -- R04: prazo de envio anterior à compra
            WHEN is_shipping_deadline_valid = FALSE
            THEN FALSE

            -- R05: frete representa mais de 95% do valor total (suspeito)
            WHEN freight_ratio > 0.95
            THEN FALSE

            ELSE TRUE
        END                                                 AS is_valid,

        CASE
            WHEN price <= 0
            THEN 'R01: price inválido (' || price || ')'

            WHEN freight_value < 0
            THEN 'R02: freight_value negativo (' || freight_value || ')'

            WHEN order_item_id < 1
            THEN 'R03: order_item_id inválido (' || order_item_id || ')'

            WHEN is_shipping_deadline_valid = FALSE
            THEN 'R04: shipping_limit_date (' || shipping_limit_date || ') anterior à compra (' || order_purchase_timestamp || ')'

            WHEN freight_ratio > 0.95
            THEN 'R05: frete suspeito - representa ' || ROUND(freight_ratio * 100, 1) || '% do valor total'

            ELSE NULL
        END                                                 AS invalid_reason

    FROM enriched
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL — hash e timestamp de carga
-- -----------------------------------------------------------------------------
SELECT
    order_id,
    order_item_id,
    product_id,
    seller_id,
    shipping_limit_date,
    price,
    freight_value,
    total_amount,
    freight_ratio,
    items_in_order,
    seller_items_in_order,
    is_multivendor_order,
    is_shipping_deadline_valid,
    is_valid,
    invalid_reason,

    -- Hash das colunas originais para CDC
    MD5(
        COALESCE(order_id, '')                      || '|' ||
        COALESCE(order_item_id::TEXT, '')           || '|' ||
        COALESCE(product_id, '')                    || '|' ||
        COALESCE(seller_id, '')                     || '|' ||
        COALESCE(shipping_limit_date::TEXT, '')     || '|' ||
        COALESCE(price::TEXT, '')                   || '|' ||
        COALESCE(freight_value::TEXT, '')
    )                                                       AS row_hash,

    CURRENT_TIMESTAMP                                       AS loaded_at

FROM validated;

-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- FK mais usada: JOIN com stg_orders
CREATE INDEX IF NOT EXISTS idx_stg_order_items_order_id
    ON staging.stg_order_items (order_id);

-- FK para dimensão de produtos
CREATE INDEX IF NOT EXISTS idx_stg_order_items_product_id
    ON staging.stg_order_items (product_id);

-- FK para dimensão de sellers
CREATE INDEX IF NOT EXISTS idx_stg_order_items_seller_id
    ON staging.stg_order_items (seller_id);

-- Análise de pedidos multivendor
CREATE INDEX IF NOT EXISTS idx_stg_order_items_multivendor
    ON staging.stg_order_items (is_multivendor_order);

-- Índice parcial para auditoria de inválidos
CREATE INDEX IF NOT EXISTS idx_stg_order_items_invalid
    ON staging.stg_order_items (is_valid, invalid_reason)
    WHERE is_valid = FALSE;

-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.order_items)            AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_order_items)      AS total_staging,
    (SELECT COUNT(*) FROM olist.order_items)
        - (SELECT COUNT(*) FROM staging.stg_order_items) AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                    AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)          AS percentual
FROM staging.stg_order_items
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                    AS ocorrencias
FROM staging.stg_order_items
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Estatísticas de valor
SELECT
    ROUND(MIN(price)::numeric, 2)                               AS preco_minimo,
    ROUND(MAX(price)::numeric, 2)                               AS preco_maximo,
    ROUND(AVG(price)::numeric, 2)                               AS preco_medio,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY price)::numeric, 2)             AS preco_mediana,
    ROUND(MIN(freight_value)::numeric, 2)                       AS frete_minimo,
    ROUND(MAX(freight_value)::numeric, 2)                       AS frete_maximo,
    ROUND(AVG(freight_value)::numeric, 2)                       AS frete_medio,
    ROUND(AVG(freight_ratio)::numeric, 4)                       AS freight_ratio_medio,
    ROUND(SUM(total_amount)::numeric, 2)                        AS receita_total
FROM staging.stg_order_items;

-- 4.5 Distribuição de pedidos por quantidade de itens
SELECT
    items_in_order                                              AS itens_no_pedido,
    COUNT(DISTINCT order_id)                                    AS qtd_pedidos,
    ROUND(COUNT(DISTINCT order_id) * 100.0
        / SUM(COUNT(DISTINCT order_id)) OVER(), 2)             AS percentual
FROM staging.stg_order_items
GROUP BY items_in_order
ORDER BY items_in_order;

-- 4.6 Pedidos multivendor vs single vendor
SELECT
    is_multivendor_order,
    COUNT(DISTINCT order_id)                                    AS qtd_pedidos,
    ROUND(COUNT(DISTINCT order_id) * 100.0
        / SUM(COUNT(DISTINCT order_id)) OVER(), 2)             AS percentual
FROM staging.stg_order_items
GROUP BY is_multivendor_order
ORDER BY is_multivendor_order;

-- 4.7 Top 10 sellers por receita total
SELECT
    seller_id,
    COUNT(DISTINCT order_id)                                    AS pedidos_atendidos,
    COUNT(*)                                                    AS itens_vendidos,
    ROUND(SUM(total_amount)::numeric, 2)                        AS receita_total,
    ROUND(AVG(price)::numeric, 2)                               AS ticket_medio
FROM staging.stg_order_items
WHERE is_valid = TRUE
GROUP BY seller_id
ORDER BY receita_total DESC
LIMIT 10;

-- 4.8 Hashes — integridade do CDC
SELECT
    COUNT(*)                                                    AS total,
    COUNT(DISTINCT row_hash)                                    AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                         AS hashes_duplicados
FROM staging.stg_order_items;
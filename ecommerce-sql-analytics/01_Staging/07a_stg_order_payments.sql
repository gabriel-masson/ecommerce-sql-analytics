-- =============================================================================
-- SCRIPT  : 07a_stg_order_payments.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.order_payments (raw)
-- OBJETIVO: Criar staging.stg_order_payments com dados limpos, enriquecidos
--           com métricas de parcelamento e comportamento de pagamento por pedido.
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- Granularidade: 1 linha por método de pagamento por pedido
-- Um pedido pode ter múltiplos métodos (ex: boleto + voucher)
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_order_payments;

CREATE TABLE staging.stg_order_payments (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------
    order_id                        VARCHAR(50)     NOT NULL,

    -- Sequencial do método de pagamento dentro do pedido (começa em 1)
    payment_sequential              SMALLINT        NOT NULL,

    payment_type                    VARCHAR(30)     NOT NULL,
    payment_installments            SMALLINT        NOT NULL,
    payment_value                   NUMERIC(10, 2)  NOT NULL,

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — métricas de pagamento
    -- -------------------------------------------------------------------------

    -- Tipo de pagamento normalizado (lowercase, sem espaços)
    payment_type_normalized         VARCHAR(30)     NOT NULL,

    -- TRUE se o pagamento foi parcelado (> 1 parcela)
    is_installment                  BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Valor de cada parcela (NULL se pagamento à vista)
    installment_value               NUMERIC(10, 2),

    -- -------------------------------------------------------------------------
    -- Métricas no nível do PEDIDO (calculadas via window functions)
    -- -------------------------------------------------------------------------

    -- Valor total pago no pedido (soma de todos os payment_values do order_id)
    order_total_paid                NUMERIC(12, 2)  NOT NULL,

    -- Quantidade de métodos de pagamento distintos no pedido
    order_payment_methods_count     SMALLINT        NOT NULL DEFAULT 1,

    -- TRUE se o pedido usou mais de um método de pagamento
    is_multimethod_order            BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Número máximo de parcelas entre os métodos do pedido
    order_max_installments          SMALLINT        NOT NULL DEFAULT 1,

    -- -------------------------------------------------------------------------
    -- Colunas de auditoria e controle de qualidade
    -- -------------------------------------------------------------------------
    is_valid                        BOOLEAN         NOT NULL DEFAULT TRUE,
    invalid_reason                  TEXT,
    row_hash                        VARCHAR(32)     NOT NULL,
    loaded_at                       TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints — PK composta (order_id + payment_sequential)
    -- -------------------------------------------------------------------------
    CONSTRAINT stg_order_payments_pk PRIMARY KEY (order_id, payment_sequential)
);

-- Comentários
COMMENT ON TABLE  staging.stg_order_payments                                IS 'Pagamentos dos pedidos Olist limpos e enriquecidos com métricas de parcelamento. Granularidade: 1 linha por método de pagamento por pedido. Origem: olist.order_payments.';
COMMENT ON COLUMN staging.stg_order_payments.payment_sequential             IS 'Sequencial do método de pagamento dentro do pedido. Começa em 1.';
COMMENT ON COLUMN staging.stg_order_payments.payment_type_normalized        IS 'Tipo de pagamento em lowercase sem espaços para consistência em agrupamentos.';
COMMENT ON COLUMN staging.stg_order_payments.is_installment                 IS 'TRUE se o pagamento foi feito em mais de 1 parcela.';
COMMENT ON COLUMN staging.stg_order_payments.installment_value              IS 'Valor de cada parcela = payment_value / payment_installments. NULL se à vista.';
COMMENT ON COLUMN staging.stg_order_payments.order_total_paid               IS 'Soma de todos os payment_values do pedido (todos os métodos combinados).';
COMMENT ON COLUMN staging.stg_order_payments.order_payment_methods_count    IS 'Quantidade de métodos de pagamento distintos usados no pedido.';
COMMENT ON COLUMN staging.stg_order_payments.is_multimethod_order           IS 'TRUE se o pedido combinou mais de um método de pagamento.';
COMMENT ON COLUMN staging.stg_order_payments.order_max_installments         IS 'Maior número de parcelas entre todos os métodos do pedido.';
COMMENT ON COLUMN staging.stg_order_payments.row_hash                       IS 'MD5 das colunas originais para detecção de mudanças (CDC).';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO staging.stg_order_payments (
    order_id,
    payment_sequential,
    payment_type,
    payment_installments,
    payment_value,
    payment_type_normalized,
    is_installment,
    installment_value,
    order_total_paid,
    order_payment_methods_count,
    is_multimethod_order,
    order_max_installments,
    is_valid,
    invalid_reason,
    row_hash,
    loaded_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casted — tipagem e limpeza básica
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(order_id)                                              AS order_id,
        payment_sequential::SMALLINT                                AS payment_sequential,
        LOWER(TRIM(payment_type))                                   AS payment_type,
        payment_installments::SMALLINT                              AS payment_installments,
        payment_value::NUMERIC(10, 2)                               AS payment_value
    FROM olist.order_payments
    WHERE TRIM(order_id) IS NOT NULL
      AND TRIM(order_id) <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched — métricas de pagamento individual e de pedido
-- Window functions calculam os agregados no nível do pedido
-- sem precisar de subqueries ou CTEs adicionais de GROUP BY
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        order_id,
        payment_sequential,
        payment_type,
        payment_installments,
        payment_value,

        -- Normalização do tipo de pagamento
        LOWER(TRIM(payment_type))                                   AS payment_type_normalized,

        -- Flag de parcelamento
        (payment_installments > 1)                                  AS is_installment,

        -- Valor por parcela
        CASE
            WHEN payment_installments > 1
            THEN ROUND(payment_value / payment_installments, 2)
            ELSE NULL
        END                                                         AS installment_value,

        -- Total pago no pedido (soma de todos os métodos)
        ROUND(SUM(payment_value) OVER (
            PARTITION BY order_id
        ), 2)                                                       AS order_total_paid,

        -- Quantidade de métodos de pagamento no pedido
        COUNT(*) OVER (
            PARTITION BY order_id
        )::SMALLINT                                                 AS order_payment_methods_count,

        -- Máximo de parcelas entre os métodos do pedido
        MAX(payment_installments) OVER (
            PARTITION BY order_id
        )::SMALLINT                                                 AS order_max_installments

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: validated — regras de qualidade
--   R01: payment_value deve ser > 0
--   R02: payment_installments deve ser >= 1
--   R03: payment_type deve ser do domínio conhecido
--   R04: payment_sequential deve ser >= 1
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        -- Flag de pedido com múltiplos métodos
        (order_payment_methods_count > 1)                           AS is_multimethod_order,

        CASE
            WHEN payment_value <= 0
            THEN FALSE

            WHEN payment_installments < 1
            THEN FALSE

            WHEN payment_type NOT IN (
                'credit_card', 'boleto', 'voucher',
                'debit_card', 'not_defined'
            )
            THEN FALSE

            WHEN payment_sequential < 1
            THEN FALSE

            ELSE TRUE
        END                                                         AS is_valid,

        CASE
            WHEN payment_value <= 0
            THEN 'R01: payment_value inválido (' || payment_value || ')'

            WHEN payment_installments < 1
            THEN 'R02: payment_installments inválido (' || payment_installments || ')'

            WHEN payment_type NOT IN (
                'credit_card', 'boleto', 'voucher',
                'debit_card', 'not_defined'
            )
            THEN 'R03: payment_type desconhecido: ' || payment_type

            WHEN payment_sequential < 1
            THEN 'R04: payment_sequential inválido (' || payment_sequential || ')'

            ELSE NULL
        END                                                         AS invalid_reason

    FROM enriched
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL
-- -----------------------------------------------------------------------------
SELECT
    order_id,
    payment_sequential,
    payment_type,
    payment_installments,
    payment_value,
    payment_type_normalized,
    is_installment,
    installment_value,
    order_total_paid,
    order_payment_methods_count,
    is_multimethod_order,
    order_max_installments,
    is_valid,
    invalid_reason,

    MD5(
        COALESCE(order_id, '')                      || '|' ||
        COALESCE(payment_sequential::TEXT, '')      || '|' ||
        COALESCE(payment_type, '')                  || '|' ||
        COALESCE(payment_installments::TEXT, '')    || '|' ||
        COALESCE(payment_value::TEXT, '')
    )                                                               AS row_hash,

    CURRENT_TIMESTAMP                                               AS loaded_at

FROM validated;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- JOIN com stg_orders (mais frequente)
CREATE INDEX IF NOT EXISTS idx_stg_payments_order_id
    ON staging.stg_order_payments (order_id);

-- Filtros por tipo de pagamento
CREATE INDEX IF NOT EXISTS idx_stg_payments_type
    ON staging.stg_order_payments (payment_type_normalized);

-- Análises de parcelamento
CREATE INDEX IF NOT EXISTS idx_stg_payments_installments
    ON staging.stg_order_payments (payment_installments);

-- Índice parcial: apenas pagamentos parcelados
CREATE INDEX IF NOT EXISTS idx_stg_payments_installment_orders
    ON staging.stg_order_payments (order_id, payment_installments)
    WHERE is_installment = TRUE;

-- Índice parcial para inválidos
CREATE INDEX IF NOT EXISTS idx_stg_payments_invalid
    ON staging.stg_order_payments (is_valid, invalid_reason)
    WHERE is_valid = FALSE;


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.order_payments)             AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_order_payments)       AS total_staging,
    (SELECT COUNT(*) FROM olist.order_payments)
        - (SELECT COUNT(*) FROM staging.stg_order_payments) AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                        AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_order_payments
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                        AS ocorrencias
FROM staging.stg_order_payments
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Distribuição por tipo de pagamento
SELECT
    payment_type_normalized                                         AS tipo_pagamento,
    COUNT(*)                                                        AS transacoes,
    COUNT(DISTINCT order_id)                                        AS pedidos,
    ROUND(COUNT(DISTINCT order_id) * 100.0
        / SUM(COUNT(DISTINCT order_id)) OVER(), 2)                 AS percentual_pedidos,
    ROUND(SUM(payment_value)::NUMERIC, 2)                           AS valor_total,
    ROUND(AVG(payment_value)::NUMERIC, 2)                           AS valor_medio
FROM staging.stg_order_payments
WHERE is_valid = TRUE
GROUP BY payment_type_normalized
ORDER BY pedidos DESC;

-- 4.5 Análise de parcelamento (apenas credit_card)
SELECT
    payment_installments                                            AS parcelas,
    COUNT(*)                                                        AS transacoes,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(payment_value)::NUMERIC, 2)                           AS valor_medio,
    ROUND(AVG(installment_value)::NUMERIC, 2)                       AS parcela_media
FROM staging.stg_order_payments
WHERE payment_type_normalized = 'credit_card'
  AND is_valid = TRUE
GROUP BY payment_installments
ORDER BY payment_installments;

-- 4.6 Pedidos com múltiplos métodos de pagamento
SELECT
    order_payment_methods_count                                     AS metodos_no_pedido,
    COUNT(DISTINCT order_id)                                        AS pedidos,
    ROUND(COUNT(DISTINCT order_id) * 100.0
        / SUM(COUNT(DISTINCT order_id)) OVER(), 2)                 AS percentual
FROM staging.stg_order_payments
GROUP BY order_payment_methods_count
ORDER BY order_payment_methods_count;

-- 4.7 Distribuição do valor total pago por pedido
SELECT
    ROUND(MIN(order_total_paid)::NUMERIC, 2)                        AS minimo,
    ROUND(MAX(order_total_paid)::NUMERIC, 2)                        AS maximo,
    ROUND(AVG(order_total_paid)::NUMERIC, 2)                        AS media,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY order_total_paid)::NUMERIC, 2)      AS mediana,
    ROUND(PERCENTILE_CONT(0.9)
        WITHIN GROUP (ORDER BY order_total_paid)::NUMERIC, 2)      AS percentil_90
FROM (
    SELECT DISTINCT order_id, order_total_paid
    FROM staging.stg_order_payments
    WHERE is_valid = TRUE
) AS pedidos_unicos;

-- 4.8 Hashes — integridade CDC
SELECT
    COUNT(*)                                                        AS total,
    COUNT(DISTINCT row_hash)                                        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                             AS hashes_duplicados
FROM staging.stg_order_payments;
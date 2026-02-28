
-- =============================================================================
-- SCRIPT  : 05_fct_orders.sql
-- SCHEMA  : warehouse
-- ORIGEM  : staging.stg_orders + stg_order_payments + stg_order_reviews
--           + dim_customers + dim_date
-- OBJETIVO: Criar a tabela fato central do Star Schema com 1 linha por pedido,
--           conectando todas as dimensões e consolidando métricas de pagamento
--           e satisfação no nível do pedido.
--
-- GRANULARIDADE: 1 linha por order_id
--
-- CONEXÕES:
--   → dim_date      (purchase_date_sk, approved_date_sk, delivered_date_sk)
--   → dim_customers (customer_sk)
--   ← fct_order_items (order_id — chave natural preservada para JOIN)
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.fct_orders;

CREATE TABLE warehouse.fct_orders (

    -- -------------------------------------------------------------------------
    -- Chave surrogate do fato
    -- -------------------------------------------------------------------------
    order_sk                        SERIAL          NOT NULL,

    -- Chave natural — preservada para JOIN com fct_order_items
    order_id                        VARCHAR(50)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Chaves estrangeiras para dimensões (surrogate keys)
    -- -------------------------------------------------------------------------

    -- FK → dim_customers
    customer_sk                     INTEGER         NOT NULL,

    -- FK → dim_date (data da compra)
    purchase_date_sk                INTEGER         NOT NULL,

    -- FK → dim_date (data de aprovação — NULL se não aprovado)
    approved_date_sk                INTEGER,

    -- FK → dim_date (data de entrega — NULL se não entregue)
    delivered_date_sk               INTEGER,

    -- FK → dim_date (data estimada de entrega)
    estimated_delivery_date_sk      INTEGER         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos degenerados do pedido (ficam na fato, não em dimensão)
    -- -------------------------------------------------------------------------
    order_status                    VARCHAR(30)     NOT NULL,
    purchase_month                  DATE            NOT NULL,
    purchase_day_of_week            SMALLINT        NOT NULL,
    purchase_hour                   SMALLINT        NOT NULL,

    -- -------------------------------------------------------------------------
    -- Métricas de tempo (degenerate dimensions / métricas de fato)
    -- -------------------------------------------------------------------------
    delivery_time_days              NUMERIC(8,  2),
    processing_time_days            NUMERIC(8,  2),
    shipping_time_days              NUMERIC(8,  2),
    days_late                       NUMERIC(8,  2),
    is_late                         BOOLEAN,

    -- -------------------------------------------------------------------------
    -- Métricas financeiras — consolidadas de stg_order_payments
    -- -------------------------------------------------------------------------

    -- Valor total pago pelo cliente (todos os métodos de pagamento)
    total_paid                      NUMERIC(12, 2),

    -- Valor em produtos (sem frete) — calculado na fct_order_items
    -- Preenchido via UPDATE após carga da fct_order_items
    total_product_value             NUMERIC(12, 2),

    -- Valor total de frete
    total_freight_value             NUMERIC(12, 2),

    -- Proporção do frete no total pago
    freight_ratio                   NUMERIC(6,  4),

    -- Método de pagamento principal (maior valor)
    primary_payment_type            VARCHAR(30),

    -- Número máximo de parcelas no pedido
    max_installments                SMALLINT,

    -- TRUE se o pedido usou mais de um método de pagamento
    is_multimethod_payment          BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Quantidade de métodos de pagamento distintos
    payment_methods_count           SMALLINT        NOT NULL DEFAULT 1,

    -- -------------------------------------------------------------------------
    -- Métricas de satisfação — consolidadas de stg_order_reviews
    -- -------------------------------------------------------------------------

    -- Score do review mais recente (1-5)
    review_score                    SMALLINT,

    -- Sentimento: negative / neutral / positive
    review_sentiment                VARCHAR(10),

    -- TRUE se o cliente escreveu comentário
    review_has_comment              BOOLEAN,

    -- Horas para resposta da Olist ao review
    review_response_time_hours      NUMERIC(10, 2),

    -- TRUE se score baixo (1-2) e entrega no prazo → problema de produto
    is_product_issue                BOOLEAN,

    -- TRUE se score alto (4-5) e pedido atrasado → cliente resiliente
    is_satisfied_despite_late       BOOLEAN,

    -- -------------------------------------------------------------------------
    -- Flags de qualidade e controle
    -- -------------------------------------------------------------------------

    -- FALSE se o pedido tem anomalia de dados (herdado de stg_orders)
    is_valid_order                  BOOLEAN         NOT NULL DEFAULT TRUE,

    -- FALSE se os dados de logística são confiáveis (exclui R03 da staging)
    is_logistics_reliable           BOOLEAN         NOT NULL DEFAULT TRUE,

    -- -------------------------------------------------------------------------
    -- Metadados de controle
    -- -------------------------------------------------------------------------
    dw_created_at                   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT fct_orders_pk            PRIMARY KEY (order_sk),
    CONSTRAINT fct_orders_order_id      UNIQUE (order_id),
    CONSTRAINT fct_orders_customer_fk   FOREIGN KEY (customer_sk)
                                            REFERENCES warehouse.dim_customers (customer_sk),
    CONSTRAINT fct_orders_purchase_fk   FOREIGN KEY (purchase_date_sk)
                                            REFERENCES warehouse.dim_date (date_sk),
    CONSTRAINT fct_orders_delivered_fk  FOREIGN KEY (delivered_date_sk)
                                            REFERENCES warehouse.dim_date (date_sk),
    CONSTRAINT fct_orders_estimated_fk  FOREIGN KEY (estimated_delivery_date_sk)
                                            REFERENCES warehouse.dim_date (date_sk)
);

-- Comentários
COMMENT ON TABLE  warehouse.fct_orders                              IS 'Tabela fato central. 1 linha por pedido com métricas financeiras, logísticas e de satisfação. Grão: order_id.';
COMMENT ON COLUMN warehouse.fct_orders.order_sk                     IS 'Chave surrogate do fato. PK da tabela.';
COMMENT ON COLUMN warehouse.fct_orders.order_id                     IS 'Chave natural preservada para JOIN com fct_order_items.';
COMMENT ON COLUMN warehouse.fct_orders.customer_sk                  IS 'FK para dim_customers. Representa o customer_unique_id do cliente.';
COMMENT ON COLUMN warehouse.fct_orders.purchase_date_sk             IS 'FK para dim_date no formato YYYYMMDD. Data da compra.';
COMMENT ON COLUMN warehouse.fct_orders.total_paid                   IS 'Soma de todos os pagamentos do pedido (todos os métodos).';
COMMENT ON COLUMN warehouse.fct_orders.primary_payment_type         IS 'Método de pagamento com maior valor no pedido.';
COMMENT ON COLUMN warehouse.fct_orders.is_logistics_reliable        IS 'FALSE para pedidos com anomalia R03 (entrega antes do envio). Exclua estes de métricas logísticas.';
COMMENT ON COLUMN warehouse.fct_orders.is_product_issue             IS 'TRUE se score 1-2 e entrega no prazo. Indica problema de produto, não logística.';
COMMENT ON COLUMN warehouse.fct_orders.is_satisfied_despite_late    IS 'TRUE se score 4-5 e pedido atrasado. Indica resiliência de satisfação.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO warehouse.fct_orders (
    order_id,
    customer_sk,
    purchase_date_sk,
    approved_date_sk,
    delivered_date_sk,
    estimated_delivery_date_sk,
    order_status,
    purchase_month,
    purchase_day_of_week,
    purchase_hour,
    delivery_time_days,
    processing_time_days,
    shipping_time_days,
    days_late,
    is_late,
    total_paid,
    primary_payment_type,
    max_installments,
    is_multimethod_payment,
    payment_methods_count,
    review_score,
    review_sentiment,
    review_has_comment,
    review_response_time_hours,
    is_product_issue,
    is_satisfied_despite_late,
    is_valid_order,
    is_logistics_reliable,
    dw_created_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: orders_base — pedidos da staging com lookup de customer_sk
-- Resolve customer_id → customer_unique_id → customer_sk
-- -----------------------------------------------------------------------------
orders_base AS (
    SELECT
        o.order_id,
        o.customer_id,
        o.order_status,
        o.order_purchase_timestamp,
        o.order_approved_at,
        o.order_delivered_customer_date,
        o.order_estimated_delivery_date,
        o.delivery_time_days,
        o.processing_time_days,
        o.shipping_time_days,
        o.days_late,
        o.is_late,
        o.purchase_month,
        o.purchase_day_of_week,
        o.purchase_hour,
        o.is_valid                                                  AS is_valid_order,
        -- Logística confiável: exclui R03 (entrega antes do envio)
        CASE
            WHEN o.invalid_reason LIKE 'R03%' THEN FALSE
            ELSE TRUE
        END                                                         AS is_logistics_reliable,

        -- Lookup: customer_id → customer_unique_id → customer_sk
        dc.customer_sk

    FROM staging.stg_orders o

    -- Resolve customer_id para customer_unique_id
    JOIN staging.stg_customers sc
        ON o.customer_id = sc.customer_id
        AND sc.is_valid = TRUE

    -- Resolve customer_unique_id para customer_sk no warehouse
    JOIN warehouse.dim_customers dc
        ON sc.customer_unique_id = dc.customer_unique_id
),

-- -----------------------------------------------------------------------------
-- CTE 2: date_keys — resolve timestamps para date_sk (formato YYYYMMDD)
-- -----------------------------------------------------------------------------
date_keys AS (
    SELECT
        order_id,
        customer_id,
        customer_sk,
        order_status,
        order_purchase_timestamp,
        delivery_time_days,
        processing_time_days,
        shipping_time_days,
        days_late,
        is_late,
        purchase_month,
        purchase_day_of_week,
        purchase_hour,
        is_valid_order,
        is_logistics_reliable,

        -- purchase_date_sk: sempre preenchido
        TO_CHAR(order_purchase_timestamp, 'YYYYMMDD')::INTEGER      AS purchase_date_sk,

        -- approved_date_sk: NULL se pedido não foi aprovado
        CASE
            WHEN order_approved_at IS NOT NULL
            THEN TO_CHAR(order_approved_at, 'YYYYMMDD')::INTEGER
            ELSE NULL
        END                                                         AS approved_date_sk,

        -- delivered_date_sk: NULL se não entregue ainda
        CASE
            WHEN order_delivered_customer_date IS NOT NULL
            THEN TO_CHAR(order_delivered_customer_date, 'YYYYMMDD')::INTEGER
            ELSE NULL
        END                                                         AS delivered_date_sk,

        -- estimated_delivery_date_sk: sempre preenchido
        TO_CHAR(order_estimated_delivery_date, 'YYYYMMDD')::INTEGER AS estimated_delivery_date_sk

    FROM orders_base
),

-- -----------------------------------------------------------------------------
-- CTE 3: payments_consolidated — agrega pagamentos no nível do pedido
-- Um pedido pode ter múltiplos métodos → consolida em 1 linha
-- -----------------------------------------------------------------------------
payments_consolidated AS (
    SELECT
        order_id,
        -- Valor total pago (soma de todos os métodos)
        ROUND(SUM(payment_value)::NUMERIC, 2)                       AS total_paid,

        -- Método principal: maior valor individual no pedido
        (ARRAY_AGG(
            payment_type_normalized
            ORDER BY payment_value DESC
        ))[1]                                                       AS primary_payment_type,

        -- Máximo de parcelas
        MAX(payment_installments)::SMALLINT                         AS max_installments,

        -- Múltiplos métodos
        (COUNT(*) > 1)                                              AS is_multimethod_payment,
        COUNT(*)::SMALLINT                                          AS payment_methods_count

    FROM staging.stg_order_payments
    WHERE is_valid = TRUE
    GROUP BY order_id
),

-- -----------------------------------------------------------------------------
-- CTE 4: reviews_consolidated — pega o review mais recente por pedido
-- Um pedido pode ter múltiplos reviews → usa is_most_recent_review
-- -----------------------------------------------------------------------------
reviews_consolidated AS (
    SELECT
        order_id,
        review_score,
        sentiment_flag                                              AS review_sentiment,
        has_comment                                                 AS review_has_comment,
        response_time_hours                                         AS review_response_time_hours,
        is_product_issue_flag                                       AS is_product_issue,
        is_satisfied_despite_late
    FROM staging.stg_order_reviews
    WHERE is_valid = TRUE
      AND is_most_recent_review = TRUE
),

-- -----------------------------------------------------------------------------
-- CTE 5: final — une tudo em 1 linha por pedido
-- LEFT JOINs para payments e reviews pois nem todo pedido tem ambos
-- -----------------------------------------------------------------------------
final AS (
    SELECT
        dk.order_id,
        dk.customer_sk,
        dk.purchase_date_sk,
        dk.approved_date_sk,
        dk.delivered_date_sk,
        dk.estimated_delivery_date_sk,
        dk.order_status,
        dk.purchase_month,
        dk.purchase_day_of_week,
        dk.purchase_hour,
        dk.delivery_time_days,
        dk.processing_time_days,
        dk.shipping_time_days,
        dk.days_late,
        dk.is_late,
        dk.is_valid_order,
        dk.is_logistics_reliable,

        -- Pagamentos (LEFT JOIN: pedidos cancelados podem não ter pagamento)
        p.total_paid,
        p.primary_payment_type,
        p.max_installments,
        COALESCE(p.is_multimethod_payment, FALSE)                   AS is_multimethod_payment,
        COALESCE(p.payment_methods_count, 0)::SMALLINT              AS payment_methods_count,

        -- Reviews (LEFT JOIN: nem todo pedido tem review)
        r.review_score,
        r.review_sentiment,
        r.review_has_comment,
        r.review_response_time_hours,
        r.is_product_issue,
        r.is_satisfied_despite_late

    FROM date_keys dk
    LEFT JOIN payments_consolidated p ON dk.order_id = p.order_id
    LEFT JOIN reviews_consolidated  r ON dk.order_id = r.order_id
)

SELECT
    order_id,
    customer_sk,
    purchase_date_sk,
    approved_date_sk,
    delivered_date_sk,
    estimated_delivery_date_sk,
    order_status,
    purchase_month,
    purchase_day_of_week,
    purchase_hour,
    delivery_time_days,
    processing_time_days,
    shipping_time_days,
    days_late,
    is_late,
    total_paid,
    primary_payment_type,
    max_installments,
    is_multimethod_payment,
    payment_methods_count,
    review_score,
    review_sentiment,
    review_has_comment,
    review_response_time_hours,
    is_product_issue,
    is_satisfied_despite_late,
    is_valid_order,
    is_logistics_reliable,
    CURRENT_TIMESTAMP                                               AS dw_created_at
FROM final;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- FKs para dimensões (JOINs mais frequentes)
CREATE INDEX IF NOT EXISTS idx_fct_orders_customer_sk
    ON warehouse.fct_orders (customer_sk);

CREATE INDEX IF NOT EXISTS idx_fct_orders_purchase_date_sk
    ON warehouse.fct_orders (purchase_date_sk);

CREATE INDEX IF NOT EXISTS idx_fct_orders_delivered_date_sk
    ON warehouse.fct_orders (delivered_date_sk);

-- Filtros operacionais mais frequentes
CREATE INDEX IF NOT EXISTS idx_fct_orders_status
    ON warehouse.fct_orders (order_status);

CREATE INDEX IF NOT EXISTS idx_fct_orders_purchase_month
    ON warehouse.fct_orders (purchase_month);

-- Análises de satisfação
CREATE INDEX IF NOT EXISTS idx_fct_orders_review_score
    ON warehouse.fct_orders (review_score)
    WHERE review_score IS NOT NULL;

-- Análises financeiras
CREATE INDEX IF NOT EXISTS idx_fct_orders_total_paid
    ON warehouse.fct_orders (total_paid DESC)
    WHERE total_paid IS NOT NULL;

-- Índice parcial: pedidos entregues (base da maioria das análises)
CREATE INDEX IF NOT EXISTS idx_fct_orders_delivered
    ON warehouse.fct_orders (order_id, purchase_month, total_paid)
    WHERE order_status = 'delivered';

-- Índice parcial: pedidos com logística confiável
CREATE INDEX IF NOT EXISTS idx_fct_orders_logistics
    ON warehouse.fct_orders (delivery_time_days, is_late)
    WHERE is_logistics_reliable = TRUE
      AND order_status = 'delivered';




-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem staging vs warehouse
SELECT
    (SELECT COUNT(*) FROM staging.stg_orders)           AS total_staging,
    (SELECT COUNT(*) FROM warehouse.fct_orders)         AS total_warehouse,
    (SELECT COUNT(*) FROM staging.stg_orders)
    = (SELECT COUNT(*) FROM warehouse.fct_orders)       AS contagens_batem;

-- 4.2 Distribuição por status de pedido
SELECT
    order_status,
    COUNT(*)                                                        AS pedidos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(total_paid)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(review_score)::NUMERIC, 2)                            AS score_medio
FROM warehouse.fct_orders
GROUP BY order_status
ORDER BY pedidos DESC;

-- 4.3 Métricas financeiras consolidadas
SELECT
    ROUND(SUM(total_paid)::NUMERIC, 2)                              AS receita_total,
    ROUND(AVG(total_paid)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY total_paid)::NUMERIC, 2)            AS ticket_mediano,
    ROUND(MIN(total_paid)::NUMERIC, 2)                              AS ticket_minimo,
    ROUND(MAX(total_paid)::NUMERIC, 2)                              AS ticket_maximo,
    COUNT(*) FILTER (WHERE total_paid IS NULL)                      AS sem_pagamento
FROM warehouse.fct_orders
WHERE order_status = 'delivered';

-- 4.4 Distribuição por método de pagamento principal
SELECT
    primary_payment_type,
    COUNT(*)                                                        AS pedidos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(total_paid)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(max_installments)::NUMERIC, 1)                        AS parcelas_media
FROM warehouse.fct_orders
WHERE primary_payment_type IS NOT NULL
GROUP BY primary_payment_type
ORDER BY pedidos DESC;

-- 4.5 Métricas de satisfação
SELECT
    review_sentiment,
    COUNT(*)                                                        AS pedidos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(review_score)::NUMERIC, 2)                            AS score_medio,
    ROUND(AVG(total_paid)::NUMERIC, 2)                              AS ticket_medio,
    ROUND(AVG(delivery_time_days)::NUMERIC, 1)                      AS entrega_media_dias
FROM warehouse.fct_orders
WHERE review_sentiment IS NOT NULL
GROUP BY review_sentiment
ORDER BY score_medio DESC;

-- 4.6 Flags analíticas cruzadas
SELECT
    COUNT(*)                                                        AS total_pedidos,
    COUNT(*) FILTER (WHERE is_late = TRUE)                          AS atrasados,
    COUNT(*) FILTER (WHERE is_product_issue = TRUE)                 AS problema_produto,
    COUNT(*) FILTER (WHERE is_satisfied_despite_late = TRUE)        AS satisfeito_mesmo_atrasado,
    COUNT(*) FILTER (WHERE is_multimethod_payment = TRUE)           AS multiplos_pagamentos,
    COUNT(*) FILTER (WHERE is_logistics_reliable = FALSE)           AS logistica_nao_confiavel,
    ROUND(AVG(review_score)
        FILTER (WHERE is_late = FALSE)::NUMERIC, 2)                AS score_medio_no_prazo,
    ROUND(AVG(review_score)
        FILTER (WHERE is_late = TRUE)::NUMERIC, 2)                 AS score_medio_atrasado
FROM warehouse.fct_orders
WHERE order_status = 'delivered';

-- 4.7 Receita mensal (sanity check temporal)
SELECT
    purchase_month,
    COUNT(*)                                                        AS pedidos,
    ROUND(SUM(total_paid)::NUMERIC, 2)                              AS receita_total,
    ROUND(AVG(total_paid)::NUMERIC, 2)                              AS ticket_medio
FROM warehouse.fct_orders
WHERE order_status = 'delivered'
GROUP BY purchase_month
ORDER BY purchase_month;

-- 4.8 Verificação de integridade referencial das FKs
SELECT
    COUNT(*) FILTER (WHERE dc.customer_sk IS NULL)                  AS fk_customer_quebrada,
    COUNT(*) FILTER (WHERE dd_p.date_sk   IS NULL)                  AS fk_purchase_date_quebrada,
    COUNT(*) FILTER (WHERE dd_d.date_sk   IS NULL
                      AND fo.delivered_date_sk IS NOT NULL)         AS fk_delivered_date_quebrada
FROM warehouse.fct_orders fo
LEFT JOIN warehouse.dim_customers dc ON fo.customer_sk       = dc.customer_sk
LEFT JOIN warehouse.dim_date      dd_p ON fo.purchase_date_sk  = dd_p.date_sk
LEFT JOIN warehouse.dim_date      dd_d ON fo.delivered_date_sk = dd_d.date_sk;
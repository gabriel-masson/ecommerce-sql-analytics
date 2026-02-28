-- =============================================================================
-- SCRIPT  : 07b_stg_order_reviews.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.order_reviews (raw) + staging.stg_orders
-- OBJETIVO: Criar staging.stg_order_reviews com dados limpos, enriquecidos
--           com métricas de sentimento, tempo de resposta e contexto de entrega.
-- DEPENDE : staging.stg_orders já populado
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- Granularidade: 1 linha por review
-- ATENÇÃO: Um pedido pode ter múltiplos reviews (cliente reavaliu)
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_order_reviews;

CREATE TABLE staging.stg_order_reviews (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------
    review_id                   VARCHAR(50)     NOT NULL,
    order_id                    VARCHAR(50)     NOT NULL,
    review_score                SMALLINT        NOT NULL,
    review_comment_title        TEXT,
    review_comment_message      TEXT,
    review_creation_date        TIMESTAMP       NOT NULL,
    review_answer_timestamp     TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — tempo e engajamento
    -- -------------------------------------------------------------------------

    -- Horas entre a criação do review e a resposta da Olist
    -- Mede o SLA de atendimento pós-venda
    response_time_hours         NUMERIC(10, 2),

    -- TRUE se o cliente escreveu título ou mensagem (review engajado)
    has_comment                 BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Comprimento da mensagem em caracteres (proxy de engajamento)
    comment_length              SMALLINT,

    -- Classificação de sentimento baseada no score
    -- negative: 1-2  |  neutral: 3  |  positive: 4-5
    sentiment_flag              VARCHAR(10)     NOT NULL,

    -- TRUE se este é o review mais recente para este order_id
    -- (usado para deduplicar quando há múltiplos reviews por pedido)
    is_most_recent_review       BOOLEAN         NOT NULL DEFAULT TRUE,

    -- -------------------------------------------------------------------------
    -- Métricas cruzadas com stg_orders (contexto de entrega)
    -- -------------------------------------------------------------------------

    -- TRUE se o pedido associado a este review foi entregue com atraso
    is_late_order               BOOLEAN,

    -- Dias de atraso do pedido associado (negativo = adiantado)
    order_days_late             NUMERIC(8, 2),

    -- Tempo de entrega do pedido em dias
    order_delivery_days         NUMERIC(8, 2),

    -- Flag analítica: score baixo (1-2) MAS pedido entregue no prazo
    -- Indica problema de produto/qualidade, NÃO de logística
    is_product_issue_flag       BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Flag analítica: score alto (4-5) com pedido atrasado
    -- Cliente satisfeito apesar do atraso — resiliência de satisfação
    is_satisfied_despite_late   BOOLEAN         NOT NULL DEFAULT FALSE,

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
    CONSTRAINT stg_order_reviews_pk PRIMARY KEY (review_id)
);

-- Comentários
COMMENT ON TABLE  staging.stg_order_reviews                             IS 'Reviews dos pedidos Olist limpos e enriquecidos com análise de sentimento e contexto de entrega. Granularidade: 1 linha por review_id. Origem: olist.order_reviews + staging.stg_orders.';
COMMENT ON COLUMN staging.stg_order_reviews.response_time_hours        IS 'Horas entre review_creation_date e review_answer_timestamp. Mede SLA de resposta da Olist.';
COMMENT ON COLUMN staging.stg_order_reviews.has_comment                IS 'TRUE se o cliente preencheu título ou mensagem do review.';
COMMENT ON COLUMN staging.stg_order_reviews.comment_length             IS 'Número de caracteres na mensagem do review. Proxy de engajamento.';
COMMENT ON COLUMN staging.stg_order_reviews.sentiment_flag             IS 'Classificação: negative (1-2), neutral (3), positive (4-5).';
COMMENT ON COLUMN staging.stg_order_reviews.is_most_recent_review      IS 'TRUE se este é o review mais recente para o order_id. Use para deduplicar análises.';
COMMENT ON COLUMN staging.stg_order_reviews.is_late_order              IS 'TRUE se o pedido associado foi entregue após a data estimada.';
COMMENT ON COLUMN staging.stg_order_reviews.is_product_issue_flag      IS 'TRUE se score 1-2 E pedido entregue no prazo. Indica problema de produto, não logística.';
COMMENT ON COLUMN staging.stg_order_reviews.is_satisfied_despite_late  IS 'TRUE se score 4-5 E pedido atrasado. Indica resiliência de satisfação do cliente.';
COMMENT ON COLUMN staging.stg_order_reviews.row_hash                   IS 'MD5 das colunas originais para detecção de mudanças (CDC).';

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casted
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(review_id)                                     AS review_id,
        TRIM(order_id)                                      AS order_id,
        review_score::SMALLINT                               AS review_score,
        NULLIF(TRIM(review_comment_title), '')               AS review_comment_title,
        NULLIF(TRIM(review_comment_message), '')             AS review_comment_message,
        review_creation_date::TIMESTAMP                      AS review_creation_date,
        NULLIF(TRIM(review_answer_timestamp::TEXT), '')
            ::TIMESTAMP                                      AS review_answer_timestamp
    FROM olist.order_reviews
    WHERE TRIM(review_id) IS NOT NULL AND TRIM(review_id) <> ''
      AND TRIM(order_id)  IS NOT NULL AND TRIM(order_id)  <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        review_id,
        order_id,
        review_score,
        review_comment_title,
        review_comment_message,
        review_creation_date,
        review_answer_timestamp,

        -- Tempo de resposta em horas
        CASE
            WHEN review_answer_timestamp IS NOT NULL
            THEN ROUND(
                (
                    EXTRACT(EPOCH FROM (
                        review_answer_timestamp - review_creation_date
                    )) / 3600.0
                )::NUMERIC
            , 2)
            ELSE NULL
        END AS response_time_hours,

        (review_comment_title IS NOT NULL
         OR review_comment_message IS NOT NULL)              AS has_comment,

        LENGTH(COALESCE(review_comment_message, ''))::SMALLINT
                                                             AS comment_length,

        CASE
            WHEN review_score IN (1, 2) THEN 'negative'
            WHEN review_score = 3       THEN 'neutral'
            WHEN review_score IN (4, 5) THEN 'positive'
        END                                                  AS sentiment_flag,

        ROW_NUMBER() OVER (
            PARTITION BY order_id
            ORDER BY review_creation_date DESC, review_id DESC
        ) = 1                                                AS is_most_recent_review

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: with_order_context
-- -----------------------------------------------------------------------------
with_order_context AS (
    SELECT
        r.*,

        o.is_late                                            AS is_late_order,
        o.days_late                                          AS order_days_late,
        o.delivery_time_days                                 AS order_delivery_days,

        -- Score baixo + entrega no prazo
        COALESCE(
            (
                r.review_score <= 2
                AND o.is_late = FALSE
                AND o.order_status = 'delivered'
            ),
            FALSE
        )                                                    AS is_product_issue_flag,

        -- Score alto + pedido atrasado
        COALESCE(
            (
                r.review_score >= 4
                AND o.is_late = TRUE
            ),
            FALSE
        )                                                    AS is_satisfied_despite_late,

        (o.order_id IS NULL)                                 AS order_not_found

    FROM enriched r
    LEFT JOIN staging.stg_orders o
           ON r.order_id = o.order_id
),

-- -----------------------------------------------------------------------------
-- CTE 4: validated
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        CASE
            WHEN review_score NOT BETWEEN 1 AND 5 THEN FALSE

            WHEN review_answer_timestamp IS NOT NULL
             AND review_answer_timestamp < review_creation_date
            THEN FALSE

            WHEN order_not_found THEN FALSE

            WHEN response_time_hours IS NOT NULL
             AND response_time_hours < 0
            THEN FALSE

            ELSE TRUE
        END AS is_valid,

        CASE
            WHEN review_score NOT BETWEEN 1 AND 5
            THEN 'R01: review_score inválido (' || review_score || ')'

            WHEN review_answer_timestamp IS NOT NULL
             AND review_answer_timestamp < review_creation_date
            THEN 'R02: resposta anterior à criação do review'

            WHEN order_not_found
            THEN 'R03: order_id não encontrado em stg_orders: ' || order_id

            WHEN response_time_hours IS NOT NULL
             AND response_time_hours < 0
            THEN 'R04: response_time negativo (' ||
                 response_time_hours::TEXT || 'h)'

            ELSE NULL
        END AS invalid_reason

    FROM with_order_context
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL
-- -----------------------------------------------------------------------------
SELECT
    review_id,
    order_id,
    review_score,
    review_comment_title,
    review_comment_message,
    review_creation_date,
    review_answer_timestamp,
    response_time_hours,
    has_comment,
    comment_length,
    sentiment_flag,
    is_most_recent_review,
    is_late_order,
    order_days_late,
    order_delivery_days,
    is_product_issue_flag,
    is_satisfied_despite_late,
    is_valid,
    invalid_reason,

    MD5(
        COALESCE(review_id, '')                  || '|' ||
        COALESCE(order_id, '')                   || '|' ||
        COALESCE(review_score::TEXT, '')         || '|' ||
        COALESCE(review_comment_title, '')       || '|' ||
        COALESCE(review_comment_message, '')     || '|' ||
        COALESCE(review_creation_date::TEXT, '') || '|' ||
        COALESCE(review_answer_timestamp::TEXT, '')
    ) AS row_hash,

    CURRENT_TIMESTAMP AS loaded_at

FROM validated;

-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- JOIN com stg_orders (mais frequente)
CREATE INDEX IF NOT EXISTS idx_stg_reviews_order_id
    ON staging.stg_order_reviews (order_id);

-- Filtros por score (análises de satisfação)
CREATE INDEX IF NOT EXISTS idx_stg_reviews_score
    ON staging.stg_order_reviews (review_score);

-- Sentimento: filtros em análises de NPS e satisfação
CREATE INDEX IF NOT EXISTS idx_stg_reviews_sentiment
    ON staging.stg_order_reviews (sentiment_flag);

-- Data de criação: análises temporais de satisfação
CREATE INDEX IF NOT EXISTS idx_stg_reviews_creation_date
    ON staging.stg_order_reviews (review_creation_date);

-- Índice parcial: apenas o review mais recente por pedido
CREATE INDEX IF NOT EXISTS idx_stg_reviews_most_recent
    ON staging.stg_order_reviews (order_id, review_score)
    WHERE is_most_recent_review = TRUE;

-- Índice parcial: flags analíticas de cruzamento
CREATE INDEX IF NOT EXISTS idx_stg_reviews_product_issue
    ON staging.stg_order_reviews (is_product_issue_flag, review_score)
    WHERE is_product_issue_flag = TRUE;

-- Índice parcial para inválidos
CREATE INDEX IF NOT EXISTS idx_stg_reviews_invalid
    ON staging.stg_order_reviews (is_valid, invalid_reason)
    WHERE is_valid = FALSE;


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.order_reviews)              AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_order_reviews)        AS total_staging,
    (SELECT COUNT(*) FROM olist.order_reviews)
        - (SELECT COUNT(*) FROM staging.stg_order_reviews)  AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                        AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_order_reviews
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                        AS ocorrencias
FROM staging.stg_order_reviews
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Distribuição de scores e sentimento
SELECT
    review_score,
    sentiment_flag,
    COUNT(*)                                                        AS reviews,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    COUNT(*) FILTER (WHERE has_comment = TRUE)                      AS com_comentario,
    ROUND(AVG(comment_length)::NUMERIC, 0)                          AS tamanho_medio_comentario
FROM staging.stg_order_reviews
WHERE is_valid = TRUE
GROUP BY review_score, sentiment_flag
ORDER BY review_score;

-- 4.5 SLA de resposta da Olist
SELECT
    ROUND(MIN(response_time_hours)::NUMERIC, 1)                     AS resposta_minima_h,
    ROUND(MAX(response_time_hours)::NUMERIC, 1)                     AS resposta_maxima_h,
    ROUND(AVG(response_time_hours)::NUMERIC, 1)                     AS resposta_media_h,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY response_time_hours)::NUMERIC, 1)   AS resposta_mediana_h,
    ROUND(PERCENTILE_CONT(0.9)
        WITHIN GROUP (ORDER BY response_time_hours)::NUMERIC, 1)   AS resposta_p90_h,
    COUNT(*) FILTER (WHERE response_time_hours <= 24)               AS respondidos_em_24h,
    COUNT(*) FILTER (WHERE response_time_hours <= 48)               AS respondidos_em_48h,
    COUNT(*) FILTER (WHERE response_time_hours IS NULL)             AS sem_resposta
FROM staging.stg_order_reviews
WHERE is_valid = TRUE;

-- 4.6 Análise cruzada: score vs atraso (o insight mais importante)
SELECT
    sentiment_flag,
    is_late_order,
    COUNT(*)                                                        AS reviews,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(review_score)::NUMERIC, 2)                            AS score_medio
FROM staging.stg_order_reviews
WHERE is_valid = TRUE
  AND is_most_recent_review = TRUE
  AND is_late_order IS NOT NULL
GROUP BY sentiment_flag, is_late_order
ORDER BY sentiment_flag, is_late_order;

-- 4.7 Flags analíticas — product issue vs satisfied despite late
SELECT
    COUNT(*) FILTER (WHERE is_product_issue_flag = TRUE)            AS problema_de_produto,
    COUNT(*) FILTER (WHERE is_satisfied_despite_late = TRUE)        AS satisfeito_mesmo_atrasado,
    COUNT(*) FILTER (WHERE is_late_order = TRUE)                    AS total_pedidos_atrasados,
    ROUND(
        COUNT(*) FILTER (WHERE is_product_issue_flag = TRUE)
        * 100.0 / NULLIF(COUNT(*) FILTER (WHERE review_score <= 2), 0)
    , 1)                                                            AS pct_notas_baixas_por_produto,
    ROUND(
        COUNT(*) FILTER (WHERE is_satisfied_despite_late = TRUE)
        * 100.0 / NULLIF(COUNT(*) FILTER (WHERE is_late_order = TRUE), 0)
    , 1)                                                            AS pct_satisfeitos_mesmo_atrasado
FROM staging.stg_order_reviews
WHERE is_valid = TRUE
  AND is_most_recent_review = TRUE;

-- 4.8 Pedidos com múltiplos reviews (duplicatas esperadas no dataset)
SELECT
    COUNT(DISTINCT order_id)                                        AS pedidos_com_multiplos_reviews,
    MAX(review_count)                                               AS maximo_reviews_por_pedido
FROM (
    SELECT order_id, COUNT(*) AS review_count
    FROM staging.stg_order_reviews
    WHERE is_valid = TRUE
    GROUP BY order_id
    HAVING COUNT(*) > 1
) AS duplicados;

-- 4.9 Hashes — integridade CDC
SELECT
    COUNT(*)                                                        AS total,
    COUNT(DISTINCT row_hash)                                        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                             AS hashes_duplicados
FROM staging.stg_order_reviews;
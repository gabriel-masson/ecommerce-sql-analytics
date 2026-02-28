-- =============================================================================
-- SCRIPT  : 02_stg_orders.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.orders (raw)
-- OBJETIVO: Criar a tabela staging.stg_orders com dados limpos, tipados,
--           enriquecidos com métricas de negócio e auditados por linha.
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA COM TIPOS CORRETOS
-- Boa prática: definir a estrutura explicitamente antes do INSERT.
-- Evita surpresas de inferência de tipo que um CREATE TABLE AS pode causar.
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_orders;

CREATE TABLE staging.stg_orders(
-- -------------------------------------------------------------------------
    -- Colunas originais — com tipos corretos (raw usa TEXT/VARCHAR)
    -- -------------------------------------------------------------------------
    order_id                        VARCHAR(50)     NOT NULL,
    customer_id                     VARCHAR(50)     NOT NULL,
    order_status                    VARCHAR(30)     NOT NULL,

    order_purchase_timestamp        TIMESTAMP       NOT NULL,
    order_approved_at               TIMESTAMP,          -- pode ser NULL (pedidos cancelados)
    order_delivered_carrier_date    TIMESTAMP,          -- NULL enquanto não enviado
    order_delivered_customer_date   TIMESTAMP,          -- NULL enquanto não entregue
    order_estimated_delivery_date   TIMESTAMP       NOT NULL,
  -- -------------------------------------------------------------------------
    -- Colunas derivadas — métricas de negócio calculadas na ingestão
    -- -------------------------------------------------------------------------
		
	 -- Tempo total do ciclo do pedido (compra → entrega ao cliente)
    delivery_time_days              NUMERIC(8, 2),
	
-- Tempo entre compra e aprovação do pagamento
    processing_time_days            NUMERIC(8, 2),

    -- Tempo entre envio ao carrier e entrega ao cliente
    shipping_time_days              NUMERIC(8, 2),

    -- Quantos dias o pedido atrasou (positivo = atrasado, negativo = adiantado)
    days_late                       NUMERIC(8, 2),

    -- Flag booleana de atraso
    is_late                         BOOLEAN,

    -- Mês/ano da compra para facilitar agrupamentos no warehouse
    purchase_month                  DATE,

    -- Dia da semana da compra (0=domingo ... 6=sábado) para análise de padrões
    purchase_day_of_week            SMALLINT,

    -- Hora da compra para análise de horário de pico
    purchase_hour                   SMALLINT,

    -- -------------------------------------------------------------------------
    -- Colunas de auditoria e controle de qualidade
    -- -------------------------------------------------------------------------

    -- TRUE = registro passou em todas as validações críticas
    is_valid                        BOOLEAN         NOT NULL DEFAULT TRUE,

    -- Descrição do problema se is_valid = FALSE (NULL se válido)
    invalid_reason                  TEXT,

    -- Hash MD5 das colunas-chave para detectar mudanças futuras (change data capture)
    row_hash                        VARCHAR(32)     NOT NULL,

    -- Timestamp de quando esse registro foi carregado na staging
    loaded_at                       TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT stg_orders_pk PRIMARY KEY (order_id)
	
);


 -- Comentários na tabela e colunas (boa prática de documentação no banco)
COMMENT ON TABLE  staging.stg_orders                        IS 'Pedidos da Olist limpos, tipados e enriquecidos com métricas de negócio. Origem: olist.orders.';
COMMENT ON COLUMN staging.stg_orders.delivery_time_days     IS 'Dias corridos entre purchase_timestamp e delivered_customer_date.';
COMMENT ON COLUMN staging.stg_orders.processing_time_days   IS 'Dias corridos entre purchase_timestamp e approved_at.';
COMMENT ON COLUMN staging.stg_orders.shipping_time_days     IS 'Dias corridos entre delivered_carrier_date e delivered_customer_date.';
COMMENT ON COLUMN staging.stg_orders.days_late              IS 'Diferença em dias entre a data de entrega real e a estimada. Positivo = atrasado.';
COMMENT ON COLUMN staging.stg_orders.is_late                IS 'TRUE se o pedido foi entregue após a data estimada.';
COMMENT ON COLUMN staging.stg_orders.is_valid               IS 'FALSE se o registro apresentar anomalia crítica de dados.';
COMMENT ON COLUMN staging.stg_orders.invalid_reason         IS 'Descrição da anomalia que tornou o registro inválido.';
COMMENT ON COLUMN staging.stg_orders.row_hash               IS 'MD5 das colunas originais para detecção de mudanças (CDC).';
COMMENT ON COLUMN staging.stg_orders.loaded_at              IS 'Timestamp de carga deste registro na camada staging.';

-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- Toda a lógica de limpeza e enriquecimento acontece aqui.
-- =============================================================================

INSERT INTO staging.stg_orders (
    order_id,
    customer_id,
    order_status,
    order_purchase_timestamp,
    order_approved_at,
    order_delivered_carrier_date,
    order_delivered_customer_date,
    order_estimated_delivery_date,
    delivery_time_days,
    processing_time_days,
    shipping_time_days,
    days_late,
    is_late,
    purchase_month,
    purchase_day_of_week,
    purchase_hour,
    is_valid,
    invalid_reason,
    row_hash,
    loaded_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casting — converte todos os tipos de TEXT para os tipos corretos
-- Isolamos o casting em uma CTE para não repetir CAST() nas etapas seguintes
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(order_id)                                  AS order_id,
        TRIM(customer_id)                               AS customer_id,
        LOWER(TRIM(order_status))                       AS order_status,

        -- Timestamps: o dataset usa formato 'YYYY-MM-DD HH:MI:SS'
        order_purchase_timestamp::TIMESTAMP             AS order_purchase_timestamp,

        -- Campos que podem ser NULL legítimos — usamos NULLIF para tratar strings vazias
        NULLIF(TRIM(order_approved_at), '')::TIMESTAMP              AS order_approved_at,
        NULLIF(TRIM(order_delivered_carrier_date), '')::TIMESTAMP   AS order_delivered_carrier_date,
        NULLIF(TRIM(order_delivered_customer_date), '')::TIMESTAMP  AS order_delivered_customer_date,
        order_estimated_delivery_date::TIMESTAMP        AS order_estimated_delivery_date

    FROM olist.orders

    -- Remove registros sem order_id ou customer_id (sem chave = sem recuperação)
    WHERE TRIM(order_id) IS NOT NULL
      AND TRIM(order_id) <> ''
      AND TRIM(customer_id) IS NOT NULL
      AND TRIM(customer_id) <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched — calcula todas as métricas de negócio sobre os dados castados
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        order_id,
        customer_id,
        order_status,
        order_purchase_timestamp,
        order_approved_at,
        order_delivered_carrier_date,
        order_delivered_customer_date,
        order_estimated_delivery_date,

        -- Tempo total do pedido (compra até entrega) em dias com decimal
        ROUND(
            EXTRACT(EPOCH FROM (order_delivered_customer_date - order_purchase_timestamp))
            / 86400.0
        , 2) AS delivery_time_days,

        -- Tempo de processamento (compra até aprovação)
        ROUND(
            EXTRACT(EPOCH FROM (order_approved_at - order_purchase_timestamp))
            / 86400.0
        , 2) AS processing_time_days,

        -- Tempo de transporte (envio ao carrier até entrega ao cliente)
        ROUND(
            EXTRACT(EPOCH FROM (order_delivered_customer_date - order_delivered_carrier_date))
            / 86400.0
        , 2) AS shipping_time_days,

        -- Atraso: positivo = atrasado, negativo = adiantado, NULL = não entregue ainda
        ROUND(
            EXTRACT(EPOCH FROM (order_delivered_customer_date - order_estimated_delivery_date))
            / 86400.0
        , 2) AS days_late,

        -- Flag de atraso
        CASE
            WHEN order_delivered_customer_date IS NULL THEN NULL   -- ainda não entregue
            WHEN order_delivered_customer_date > order_estimated_delivery_date THEN TRUE
            ELSE FALSE
        END AS is_late,

        -- Primeiro dia do mês da compra (facilita JOIN com dim_date e agrupamentos)
        DATE_TRUNC('month', order_purchase_timestamp)::DATE AS purchase_month,

        -- 0 = domingo, 1 = segunda, ..., 6 = sábado
        EXTRACT(DOW FROM order_purchase_timestamp)::SMALLINT AS purchase_day_of_week,

        -- Hora da compra (0-23)
        EXTRACT(HOUR FROM order_purchase_timestamp)::SMALLINT AS purchase_hour

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: validated — aplica as regras de qualidade e classifica cada registro
-- Regras de negócio documentadas:
--   R01: status deve ser um valor conhecido do domínio
--   R02: aprovação não pode ser anterior à compra
--   R03: entrega não pode ser anterior ao envio
--   R04: tempo de entrega não pode ser negativo
--   R05: tempo de entrega não pode ultrapassar 180 dias (dado suspeito)
--   R06: tempo de processamento não pode ser negativo
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        CASE
            -- R01: status fora do domínio conhecido
            WHEN order_status NOT IN (
                'delivered', 'shipped', 'canceled', 'unavailable',
                'invoiced', 'processing', 'created', 'approved'
            )
            THEN FALSE

            -- R02: aprovação antes da compra (impossível)
            WHEN order_approved_at IS NOT NULL
             AND order_approved_at < order_purchase_timestamp
            THEN FALSE

            -- R03: entrega ao cliente antes do envio ao carrier (impossível)
            WHEN order_delivered_customer_date IS NOT NULL
             AND order_delivered_carrier_date IS NOT NULL
             AND order_delivered_customer_date < order_delivered_carrier_date
            THEN FALSE

            -- R04: tempo de entrega negativo
            WHEN delivery_time_days IS NOT NULL
             AND delivery_time_days < 0
            THEN FALSE

            -- R05: tempo de entrega acima de 180 dias (suspeito)
            WHEN delivery_time_days IS NOT NULL
             AND delivery_time_days > 180
            THEN FALSE

            -- R06: processamento negativo
            WHEN processing_time_days IS NOT NULL
             AND processing_time_days < 0
            THEN FALSE

            ELSE TRUE
        END AS is_valid,

        -- Descrição da primeira violação encontrada (para rastreabilidade)
        CASE
            WHEN order_status NOT IN (
                'delivered', 'shipped', 'canceled', 'unavailable',
                'invoiced', 'processing', 'created', 'approved'
            )
            THEN 'R01: status desconhecido: ' || order_status

            WHEN order_approved_at IS NOT NULL
             AND order_approved_at < order_purchase_timestamp
            THEN 'R02: aprovação (' || order_approved_at || ') anterior à compra (' || order_purchase_timestamp || ')'

            WHEN order_delivered_customer_date IS NOT NULL
             AND order_delivered_carrier_date IS NOT NULL
             AND order_delivered_customer_date < order_delivered_carrier_date
            THEN 'R03: entrega ao cliente anterior ao envio ao carrier'

            WHEN delivery_time_days IS NOT NULL AND delivery_time_days < 0
            THEN 'R04: tempo de entrega negativo (' || delivery_time_days || ' dias)'

            WHEN delivery_time_days IS NOT NULL AND delivery_time_days > 180
            THEN 'R05: tempo de entrega suspeito (' || delivery_time_days || ' dias)'

            WHEN processing_time_days IS NOT NULL AND processing_time_days < 0
            THEN 'R06: tempo de processamento negativo (' || processing_time_days || ' dias)'

            ELSE NULL
        END AS invalid_reason

    FROM enriched
)

-----------------------------------------------------------------------------
-- SELECT FINAL: adiciona hash e timestamp de carga
-- MD5 calculado sobre as colunas originais (não as derivadas)
-- para detectar se o registro mudou em uma recarga futura
-- -----------------------------------------------------------------------------
SELECT
    order_id,
    customer_id,
    order_status,
    order_purchase_timestamp,
    order_approved_at,
    order_delivered_carrier_date,
    order_delivered_customer_date,
    order_estimated_delivery_date,
    delivery_time_days,
    processing_time_days,
    shipping_time_days,
    days_late,
    is_late,
    purchase_month,
    purchase_day_of_week,
    purchase_hour,
    is_valid,
    invalid_reason,

    -- Hash MD5 das colunas originais para CDC (Change Data Capture)
    MD5(
        COALESCE(order_id, '')              || '|' ||
        COALESCE(customer_id, '')           || '|' ||
        COALESCE(order_status, '')          || '|' ||
        COALESCE(order_purchase_timestamp::TEXT, '')        || '|' ||
        COALESCE(order_approved_at::TEXT, '')               || '|' ||
        COALESCE(order_delivered_carrier_date::TEXT, '')    || '|' ||
        COALESCE(order_delivered_customer_date::TEXT, '')   || '|' ||
        COALESCE(order_estimated_delivery_date::TEXT, '')
    ) AS row_hash,

    CURRENT_TIMESTAMP AS loaded_at

FROM validated;


--SELECT * FROM staging.stg_orders

--  =============================================================================
-- PASSO 3 — ÍNDICES PARA PERFORMANCE
-- Criados APÓS o INSERT para não penalizar a carga inicial
-- =============================================================================

-- Índice no customer_id (JOIN frequente com dim_customers)
CREATE INDEX IF NOT EXISTS idx_stg_orders_customer_id
    ON staging.stg_orders (customer_id);

-- Índice no status (filtros frequentes por status)
CREATE INDEX IF NOT EXISTS idx_stg_orders_status
    ON staging.stg_orders (order_status);

-- Índice no mês de compra (agrupamentos temporais)
CREATE INDEX IF NOT EXISTS idx_stg_orders_purchase_month
    ON staging.stg_orders (purchase_month);

-- Índice parcial: apenas pedidos inválidos (auditoria eficiente)
CREATE INDEX IF NOT EXISTS idx_stg_orders_invalid
    ON staging.stg_orders (is_valid, invalid_reason)
    WHERE is_valid = FALSE;

-- Índice no timestamp de compra (range queries temporais)
CREATE INDEX IF NOT EXISTS idx_stg_orders_purchase_ts
    ON staging.stg_orders (order_purchase_timestamp);

-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- Rode estas queries após o INSERT para confirmar a qualidade da carga
-- =============================================================================

-- 4.1 Contagem geral vs origem
SELECT
    (SELECT COUNT(*) FROM olist.orders)         AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_orders)   AS total_staging,
    (SELECT COUNT(*) FROM olist.orders)
        - (SELECT COUNT(*) FROM staging.stg_orders) AS diferenca;
    -- Diferença esperada: registros descartados por order_id ou customer_id nulos

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                            AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)  AS percentual
FROM staging.stg_orders
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação (ranking)
SELECT
    invalid_reason,
    COUNT(*) AS ocorrencias
FROM staging.stg_orders
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Estatísticas das métricas calculadas (sanity check)
SELECT
    ROUND(MIN(delivery_time_days)::numeric, 1)      AS entrega_min_dias,
    ROUND(MAX(delivery_time_days)::numeric, 1)      AS entrega_max_dias,
    ROUND(AVG(delivery_time_days)::numeric, 1)      AS entrega_media_dias,
    ROUND(PERCENTILE_CONT(0.5)
        WITHIN GROUP (ORDER BY delivery_time_days)
        ::numeric, 1)                               AS entrega_mediana_dias,
    COUNT(*) FILTER (WHERE is_late = TRUE)          AS pedidos_atrasados,
    COUNT(*) FILTER (WHERE is_late = FALSE)         AS pedidos_no_prazo,
    ROUND(
        COUNT(*) FILTER (WHERE is_late = TRUE) * 100.0
        / NULLIF(COUNT(*) FILTER (WHERE is_late IS NOT NULL), 0)
    , 2)                                            AS percentual_atraso
FROM staging.stg_orders;

4.5 Amostra dos registros inválidos para revisão manual
SELECT
    order_id,
    order_status,
    order_purchase_timestamp,
    order_approved_at,
    order_delivered_carrier_date,
    order_delivered_customer_date,
    invalid_reason
FROM staging.stg_orders
WHERE is_valid = FALSE
LIMIT 20;

4.6 Confirmar que o row_hash está populado e sem duplicatas
SELECT
    COUNT(*)                        AS total,
    COUNT(DISTINCT row_hash)        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash) AS hashes_duplicados
FROM staging.stg_orders;

















































































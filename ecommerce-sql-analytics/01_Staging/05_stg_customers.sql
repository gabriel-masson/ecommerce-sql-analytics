-- =============================================================================
-- SCRIPT  : 05_stg_customers.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.customers (raw)
-- OBJETIVO: Criar staging.stg_customers com dados limpos, padronizados e
--           enriquecidos com métricas de comportamento de recompra.
--
-- ATENÇÃO — DISTINÇÃO FUNDAMENTAL DO DATASET:
--   customer_id        → identificador do cliente NAQUELE pedido (muda por pedido)
--   customer_unique_id → identificador real da pessoa (constante entre pedidos)
--   Sempre use customer_unique_id para análises de retenção e recompra.
--
-- AUTOR   : Seu Nome
-- DATA    : 2026
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_customers;

CREATE TABLE staging.stg_customers (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------

    -- Identificador do cliente NESTE pedido (PK desta tabela)
    customer_id                 VARCHAR(50)     NOT NULL,

    -- Identificador real e permanente do cliente (use este para análises!)
    customer_unique_id          VARCHAR(50)     NOT NULL,

    -- CEP com 5 dígitos (prefixo — não o CEP completo por privacidade)
    customer_zip_code_prefix    CHAR(5)         NOT NULL,

    customer_city               VARCHAR(100)    NOT NULL,
    customer_state              CHAR(2)         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — padronização e comportamento
    -- -------------------------------------------------------------------------

    -- Cidade normalizada: lowercase e sem espaços extras
    -- Necessário para JOIN confiável com a tabela de geolocation
    city_normalized             VARCHAR(100)    NOT NULL,

    -- TRUE se customer_state é uma UF brasileira válida
    state_is_valid              BOOLEAN         NOT NULL,

    -- Quantidade de pedidos feitos por este customer_unique_id
    -- Calculado via window function sobre a própria tabela de customers
    order_count                 SMALLINT        NOT NULL DEFAULT 1,

    -- TRUE se o cliente fez mais de 1 pedido (cliente recorrente)
    -- Métrica fundamental para análises de retenção e LTV
    is_returning_customer       BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Ranking do pedido deste customer_id para este cliente único
    -- Ex: 1 = primeiro pedido, 2 = segunda compra, etc.
    customer_order_rank         SMALLINT        NOT NULL DEFAULT 1,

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
    CONSTRAINT stg_customers_pk PRIMARY KEY (customer_id)
);

-- Comentários
COMMENT ON TABLE  staging.stg_customers                             IS 'Clientes Olist limpos e enriquecidos com métricas de recompra. Origem: olist.customers.';
COMMENT ON COLUMN staging.stg_customers.customer_id                 IS 'Identificador do cliente neste pedido específico. Muda a cada pedido. NÃO use para contar clientes únicos.';
COMMENT ON COLUMN staging.stg_customers.customer_unique_id          IS 'Identificador real e permanente da pessoa. Use SEMPRE este para análises de retenção, LTV e segmentação.';
COMMENT ON COLUMN staging.stg_customers.customer_zip_code_prefix    IS 'Prefixo do CEP com 5 dígitos. Não é o CEP completo (privacidade).';
COMMENT ON COLUMN staging.stg_customers.city_normalized             IS 'Cidade em lowercase sem espaços extras. Use para JOIN com geolocation.';
COMMENT ON COLUMN staging.stg_customers.state_is_valid              IS 'TRUE se customer_state é uma UF brasileira reconhecida.';
COMMENT ON COLUMN staging.stg_customers.order_count                 IS 'Total de pedidos feitos por este customer_unique_id no dataset.';
COMMENT ON COLUMN staging.stg_customers.is_returning_customer       IS 'TRUE se o cliente fez mais de 1 pedido. Base para análise de retenção.';
COMMENT ON COLUMN staging.stg_customers.customer_order_rank         IS 'Posição deste pedido na sequência de compras do cliente. 1 = primeira compra.';
COMMENT ON COLUMN staging.stg_customers.row_hash                    IS 'MD5 das colunas originais para detecção de mudanças (CDC).';
COMMENT ON COLUMN staging.stg_customers.loaded_at                   IS 'Timestamp de carga deste registro na camada staging.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO staging.stg_customers (
    customer_id,
    customer_unique_id,
    customer_zip_code_prefix,
    customer_city,
    customer_state,
    city_normalized,
    state_is_valid,
    order_count,
    is_returning_customer,
    customer_order_rank,
    is_valid,
    invalid_reason,
    row_hash,
    loaded_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: casted — limpeza e tipagem básica
-- -----------------------------------------------------------------------------
casted AS (
    SELECT
        TRIM(customer_id)                                           AS customer_id,
        TRIM(customer_unique_id)                                    AS customer_unique_id,

        -- CEP: mantém apenas dígitos e garante 5 caracteres com zero-padding à esquerda
        -- Ex: '1310' → '01310' (bairro de SP com CEP começando em 0)
        LPAD(
            REGEXP_REPLACE(TRIM(customer_zip_code_prefix::TEXT), '[^0-9]', '', 'g'),
            5, '0'
        )                                                           AS customer_zip_code_prefix,

        -- Cidade: trim básico (normalização mais profunda na CTE enriched)
        TRIM(customer_city)                                         AS customer_city,

        -- Estado: uppercase e trim (deve ser uma UF de 2 letras)
        UPPER(TRIM(customer_state))                                 AS customer_state

    FROM olist.customers
    WHERE TRIM(customer_id)        IS NOT NULL AND TRIM(customer_id)        <> ''
      AND TRIM(customer_unique_id) IS NOT NULL AND TRIM(customer_unique_id) <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched — padronização e métricas de comportamento
--
-- TÉCNICA: Usamos window functions para calcular order_count e customer_order_rank
-- sem precisar de subqueries correlacionadas ou self-joins custosos.
-- A tabela customers tem 1 linha por customer_id (por pedido),
-- então COUNT(*) OVER (PARTITION BY customer_unique_id) nos dá
-- quantos pedidos esse cliente único fez.
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        customer_id,
        customer_unique_id,
        customer_zip_code_prefix,
        customer_city,
        customer_state,

        -- Cidade normalizada para JOIN com geolocation
        -- Remove acentos não é possível nativamente no PostgreSQL sem extensão
        -- Fazemos o que é possível: lowercase + trim
        LOWER(TRIM(customer_city))                                  AS city_normalized,

        -- Validação de UF: lista completa dos 26 estados + DF
        customer_state IN (
            'AC', 'AL', 'AP', 'AM', 'BA', 'CE', 'DF', 'ES', 'GO',
            'MA', 'MT', 'MS', 'MG', 'PA', 'PB', 'PR', 'PE', 'PI',
            'RJ', 'RN', 'RS', 'RO', 'RR', 'SC', 'SP', 'SE', 'TO'
        )                                                           AS state_is_valid,

        -- Total de pedidos por cliente único (window function)
        COUNT(*) OVER (
            PARTITION BY customer_unique_id
        )::SMALLINT                                                 AS order_count,

        -- Ranking do pedido na sequência de compras do cliente
        -- Requer JOIN com orders para ordenar por data — fazemos aqui via subquery
        -- Usamos customer_id como proxy de ordem (limitação do dataset: não há data aqui)
        -- A ordem real por data será calculada no warehouse com JOIN em orders
        ROW_NUMBER() OVER (
            PARTITION BY customer_unique_id
            ORDER BY customer_id        -- proxy: sem data nesta tabela
        )::SMALLINT                                                 AS customer_order_rank

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: validated — regras de qualidade
--   R01: CEP deve ter exatamente 5 dígitos numéricos após limpeza
--   R02: estado deve ser uma UF brasileira válida
--   R03: cidade não pode ser nula ou vazia após trim
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        CASE
            -- R01: CEP inválido (não tem 5 dígitos numéricos)
            WHEN customer_zip_code_prefix !~ '^[0-9]{5}$'
            THEN FALSE

            -- R02: UF inválida
            WHEN state_is_valid = FALSE
            THEN FALSE

            -- R03: cidade vazia
            WHEN TRIM(customer_city) = '' OR customer_city IS NULL
            THEN FALSE

            ELSE TRUE
        END                                                         AS is_valid,

        CASE
            WHEN customer_zip_code_prefix !~ '^[0-9]{5}$'
            THEN 'R01: CEP inválido após limpeza: ' || customer_zip_code_prefix

            WHEN state_is_valid = FALSE
            THEN 'R02: UF inválida: ' || customer_state

            WHEN TRIM(customer_city) = '' OR customer_city IS NULL
            THEN 'R03: cidade ausente ou vazia'

            ELSE NULL
        END                                                         AS invalid_reason

    FROM enriched
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL
-- -----------------------------------------------------------------------------
SELECT
    customer_id,
    customer_unique_id,
    customer_zip_code_prefix,
    customer_city,
    customer_state,
    city_normalized,
    state_is_valid,
    order_count,

    -- Cliente recorrente: mais de 1 pedido no histórico
    (order_count > 1)                                               AS is_returning_customer,

    customer_order_rank,
    is_valid,
    invalid_reason,

    -- Hash CDC das colunas originais
    MD5(
        COALESCE(customer_id, '')                   || '|' ||
        COALESCE(customer_unique_id, '')            || '|' ||
        COALESCE(customer_zip_code_prefix, '')      || '|' ||
        COALESCE(customer_city, '')                 || '|' ||
        COALESCE(customer_state, '')
    )                                                               AS row_hash,

    CURRENT_TIMESTAMP                                               AS loaded_at

FROM validated;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- O índice mais importante: customer_unique_id é a chave real de análise
CREATE INDEX IF NOT EXISTS idx_stg_customers_unique_id
    ON staging.stg_customers (customer_unique_id);

-- Estado: filtros geográficos frequentes
CREATE INDEX IF NOT EXISTS idx_stg_customers_state
    ON staging.stg_customers (customer_state);

-- CEP: JOIN com geolocation
CREATE INDEX IF NOT EXISTS idx_stg_customers_zip
    ON staging.stg_customers (customer_zip_code_prefix);

-- Clientes recorrentes: filtro frequente em análises de retenção
CREATE INDEX IF NOT EXISTS idx_stg_customers_returning
    ON staging.stg_customers (is_returning_customer)
    WHERE is_returning_customer = TRUE;

-- Índice parcial para inválidos
CREATE INDEX IF NOT EXISTS idx_stg_customers_invalid
    ON staging.stg_customers (is_valid, invalid_reason)
    WHERE is_valid = FALSE;


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.customers)          AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_customers)    AS total_staging,
    (SELECT COUNT(*) FROM olist.customers)
        - (SELECT COUNT(*) FROM staging.stg_customers) AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                        AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_customers
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                        AS ocorrencias
FROM staging.stg_customers
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Análise CRÍTICA: customer_id vs customer_unique_id
-- Esta query demonstra a diferença fundamental do dataset
SELECT
    COUNT(*)                                AS total_registros,
    COUNT(DISTINCT customer_id)             AS customer_ids_distintos,
    COUNT(DISTINCT customer_unique_id)      AS clientes_unicos_reais,
    COUNT(*) - COUNT(DISTINCT customer_unique_id) AS ids_duplicados_por_recompra,
    ROUND(
        (COUNT(*) - COUNT(DISTINCT customer_unique_id))
        * 100.0 / COUNT(*), 2
    )                                       AS percentual_recompra
FROM staging.stg_customers;

-- 4.5 Distribuição de clientes por número de pedidos
SELECT
    order_count                                                     AS pedidos_feitos,
    COUNT(DISTINCT customer_unique_id)                              AS clientes_unicos,
    ROUND(
        COUNT(DISTINCT customer_unique_id) * 100.0
        / SUM(COUNT(DISTINCT customer_unique_id)) OVER()
    , 2)                                                            AS percentual
FROM staging.stg_customers
GROUP BY order_count
ORDER BY order_count;

-- 4.6 Taxa de recompra geral
SELECT
    is_returning_customer,
    COUNT(DISTINCT customer_unique_id)                              AS clientes_unicos,
    ROUND(
        COUNT(DISTINCT customer_unique_id) * 100.0
        / SUM(COUNT(DISTINCT customer_unique_id)) OVER()
    , 2)                                                            AS percentual
FROM staging.stg_customers
GROUP BY is_returning_customer
ORDER BY is_returning_customer DESC;

-- 4.7 Top 10 estados por volume de clientes únicos
SELECT
    customer_state,
    COUNT(DISTINCT customer_unique_id)                              AS clientes_unicos,
    COUNT(*)                                                        AS total_registros,
    ROUND(
        COUNT(DISTINCT customer_unique_id) * 100.0
        / SUM(COUNT(DISTINCT customer_unique_id)) OVER()
    , 2)                                                            AS percentual,
    ROUND(
        COUNT(*) * 1.0
        / COUNT(DISTINCT customer_unique_id)
    , 2)                                                            AS pedidos_por_cliente
FROM staging.stg_customers
GROUP BY customer_state
ORDER BY clientes_unicos DESC
LIMIT 10;

-- 4.8 Top 10 cidades por clientes únicos
SELECT
    customer_state,
    customer_city,
    COUNT(DISTINCT customer_unique_id)                              AS clientes_unicos
FROM staging.stg_customers
WHERE is_valid = TRUE
GROUP BY customer_state, customer_city
ORDER BY clientes_unicos DESC
LIMIT 10;

-- 4.9 Hashes — integridade CDC
SELECT
    COUNT(*)                                                        AS total,
    COUNT(DISTINCT row_hash)                                        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                             AS hashes_duplicados
FROM staging.stg_customers;
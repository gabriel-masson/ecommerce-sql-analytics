-- =============================================================================
-- SCRIPT  : 02_dim_customers.sql
-- SCHEMA  : warehouse
-- ORIGEM  : staging.stg_customers
-- OBJETIVO: Criar a dimensão de clientes com chave surrogate, atributos
--           geográficos e métricas de comportamento de recompra.
--
-- GRANULARIDADE: 1 linha por customer_unique_id (cliente real)
--
-- DECISÃO DE DESIGN:
--   A staging tem 1 linha por customer_id (por pedido).
--   A dimensão consolida no nível do cliente real (customer_unique_id),
--   preservando apenas o registro mais recente de cada cliente.
--   O mapeamento customer_id → customer_sk fica na fct_orders.
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.dim_customers;

CREATE TABLE warehouse.dim_customers (

    -- -------------------------------------------------------------------------
    -- Chave surrogate — inteiro sequencial gerado pelo warehouse
    -- Substitui o customer_unique_id (hash) como chave de JOIN
    -- -------------------------------------------------------------------------
    customer_sk                 SERIAL          NOT NULL,

    -- Chave natural — mantida para rastreabilidade e lookup reverso
    customer_unique_id          VARCHAR(50)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos geográficos
    -- -------------------------------------------------------------------------
    zip_code_prefix             CHAR(5)         NOT NULL,
    city                        VARCHAR(100)    NOT NULL,
    city_normalized             VARCHAR(100)    NOT NULL,
    state                       CHAR(2)         NOT NULL,

    -- Região geográfica do Brasil derivada do estado
    region                      VARCHAR(20)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos de comportamento — consolidados do nível do cliente único
    -- -------------------------------------------------------------------------

    -- Total de pedidos feitos por este cliente no dataset
    total_orders                SMALLINT        NOT NULL DEFAULT 1,

    -- Cliente que fez mais de 1 pedido
    is_returning_customer       BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Segmento baseado no número de pedidos
    -- 'Single'    → 1 pedido
    -- 'Occasional' → 2-3 pedidos
    -- 'Frequent'  → 4+ pedidos
    purchase_frequency_segment  VARCHAR(15)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Metadados de controle
    -- -------------------------------------------------------------------------

    -- Data do primeiro pedido deste cliente (definida na fct_orders depois)
    -- Aqui mantemos NULL — será atualizado via VIEW ou no processo de carga
    -- Nota: calculamos via subquery no INSERT para aproveitamento imediato

    -- Fonte da chave natural
    source_system               VARCHAR(20)     NOT NULL DEFAULT 'olist',

    -- Data em que este registro entrou no warehouse
    dw_created_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- Data da última atualização (útil para SCD futura)
    dw_updated_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT dim_customers_pk         PRIMARY KEY (customer_sk),
    CONSTRAINT dim_customers_unique_id  UNIQUE (customer_unique_id)
);

-- Comentários
COMMENT ON TABLE  warehouse.dim_customers                               IS 'Dimensão de clientes consolidada no nível do cliente único (customer_unique_id). 1 linha por pessoa real.';
COMMENT ON COLUMN warehouse.dim_customers.customer_sk                  IS 'Chave surrogate sequencial. Use esta coluna para todos os JOINs com fatos.';
COMMENT ON COLUMN warehouse.dim_customers.customer_unique_id           IS 'Chave natural do sistema fonte. Identificador real e permanente do cliente.';
COMMENT ON COLUMN warehouse.dim_customers.region                       IS 'Região geográfica brasileira derivada do estado: Norte, Nordeste, Centro-Oeste, Sudeste, Sul.';
COMMENT ON COLUMN warehouse.dim_customers.total_orders                 IS 'Total de pedidos feitos por este customer_unique_id no dataset completo.';
COMMENT ON COLUMN warehouse.dim_customers.purchase_frequency_segment   IS 'Segmento por frequência: Single (1 pedido), Occasional (2-3), Frequent (4+).';
COMMENT ON COLUMN warehouse.dim_customers.dw_created_at                IS 'Timestamp de inserção deste registro no warehouse.';
COMMENT ON COLUMN warehouse.dim_customers.dw_updated_at                IS 'Timestamp da última atualização. Base para implementação futura de SCD Type 2.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================



WITH deduplicated AS (
    SELECT
        customer_unique_id,
        customer_zip_code_prefix,
        customer_city,
        city_normalized,
        customer_state,
        COUNT(*) OVER (PARTITION BY customer_unique_id) AS total_orders,
		(COUNT(*) OVER (PARTITION BY customer_unique_id) > 1)
            AS is_returning_customer,
        ROW_NUMBER() OVER (
            PARTITION BY customer_unique_id
            ORDER BY customer_order_rank DESC, customer_id DESC
        ) AS rn
    FROM staging.stg_customers
    WHERE is_valid = TRUE
),

base AS (
    SELECT
        customer_unique_id,
        customer_zip_code_prefix AS zip_code_prefix,
        customer_city            AS city,
        city_normalized,
        customer_state           AS state,
        total_orders::SMALLINT   AS total_orders,
        is_returning_customer
    FROM deduplicated
    WHERE rn = 1
),

enriched AS (
    SELECT
        customer_unique_id,
        zip_code_prefix,
        city,
        city_normalized,
        state,

        CASE state
            WHEN 'AC' THEN 'Norte' WHEN 'AP' THEN 'Norte'
            WHEN 'AM' THEN 'Norte' WHEN 'PA' THEN 'Norte'
            WHEN 'RO' THEN 'Norte' WHEN 'RR' THEN 'Norte'
            WHEN 'TO' THEN 'Norte'
            WHEN 'AL' THEN 'Nordeste' WHEN 'BA' THEN 'Nordeste'
            WHEN 'CE' THEN 'Nordeste' WHEN 'MA' THEN 'Nordeste'
            WHEN 'PB' THEN 'Nordeste' WHEN 'PE' THEN 'Nordeste'
            WHEN 'PI' THEN 'Nordeste' WHEN 'RN' THEN 'Nordeste'
            WHEN 'SE' THEN 'Nordeste'
            WHEN 'DF' THEN 'Centro-Oeste' WHEN 'GO' THEN 'Centro-Oeste'
            WHEN 'MS' THEN 'Centro-Oeste' WHEN 'MT' THEN 'Centro-Oeste'
            WHEN 'ES' THEN 'Sudeste' WHEN 'MG' THEN 'Sudeste'
            WHEN 'RJ' THEN 'Sudeste' WHEN 'SP' THEN 'Sudeste'
            WHEN 'PR' THEN 'Sul' WHEN 'RS' THEN 'Sul'
            WHEN 'SC' THEN 'Sul'
            ELSE 'Não identificado'
        END AS region,

        total_orders,
        is_returning_customer,

        CASE
            WHEN total_orders = 1  THEN 'Single'
            WHEN total_orders <= 3 THEN 'Occasional'
            ELSE 'Frequent'
        END AS purchase_frequency_segment

    FROM base
)
INSERT INTO warehouse.dim_customers (
    customer_unique_id,
    zip_code_prefix,
    city,
    city_normalized,
    state,
    region,
    total_orders,
    is_returning_customer,
    purchase_frequency_segment,
    source_system,
    dw_created_at,
    dw_updated_at
)
SELECT
    e.customer_unique_id,
    e.zip_code_prefix,
    e.city,
    e.city_normalized,
    e.state,
    e.region,
    e.total_orders,
    e.is_returning_customer,
    e.purchase_frequency_segment,
    'olist'           AS source_system,
    CURRENT_TIMESTAMP AS dw_created_at,
    CURRENT_TIMESTAMP AS dw_updated_at
FROM enriched e;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Lookup por chave natural (staging → warehouse)
CREATE INDEX IF NOT EXISTS idx_dim_customers_unique_id
    ON warehouse.dim_customers (customer_unique_id);

-- Filtros geográficos frequentes
CREATE INDEX IF NOT EXISTS idx_dim_customers_state
    ON warehouse.dim_customers (state);

CREATE INDEX IF NOT EXISTS idx_dim_customers_region
    ON warehouse.dim_customers (region);

-- CEP para JOIN com geolocation
CREATE INDEX IF NOT EXISTS idx_dim_customers_zip
    ON warehouse.dim_customers (zip_code_prefix);

-- Segmento de frequência para análises de retenção
CREATE INDEX IF NOT EXISTS idx_dim_customers_segment
    ON warehouse.dim_customers (purchase_frequency_segment);

-- Índice parcial: apenas clientes recorrentes
CREATE INDEX IF NOT EXISTS idx_dim_customers_returning
    ON warehouse.dim_customers (customer_sk, total_orders)
    WHERE is_returning_customer = TRUE;



-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem: deve ter 1 linha por customer_unique_id
SELECT
    (SELECT COUNT(DISTINCT customer_unique_id)
     FROM staging.stg_customers
     WHERE is_valid = TRUE)                     AS unicos_na_staging,
    (SELECT COUNT(*) FROM warehouse.dim_customers) AS total_no_warehouse,
    (SELECT COUNT(DISTINCT customer_unique_id)
     FROM staging.stg_customers
     WHERE is_valid = TRUE)
    = (SELECT COUNT(*) FROM warehouse.dim_customers) AS contagens_batem;

-- 4.2 Distribuição por região
SELECT
    region,
    COUNT(*)                                                        AS clientes,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    COUNT(*) FILTER (WHERE is_returning_customer)                   AS recorrentes,
    ROUND(
        COUNT(*) FILTER (WHERE is_returning_customer) * 100.0
        / COUNT(*), 2)                                              AS taxa_recorrencia
FROM warehouse.dim_customers
GROUP BY region
ORDER BY clientes DESC;

-- 4.3 Distribuição por segmento de frequência
SELECT
    purchase_frequency_segment,
    COUNT(*)                                                        AS clientes,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(total_orders)::NUMERIC, 2)                            AS pedidos_medio
FROM warehouse.dim_customers
GROUP BY purchase_frequency_segment
ORDER BY pedidos_medio DESC;

-- 4.4 Top 10 estados por volume de clientes
SELECT
    state,
    region,
    COUNT(*)                                                        AS clientes,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM warehouse.dim_customers
GROUP BY state, region
ORDER BY clientes DESC
LIMIT 10;

-- 4.5 Verificação de surrogate keys — sem gaps, sem duplicatas
SELECT
    COUNT(*)                                    AS total_registros,
    COUNT(DISTINCT customer_sk)                 AS sks_distintos,
    MIN(customer_sk)                            AS sk_minimo,
    MAX(customer_sk)                            AS sk_maximo,
    MAX(customer_sk) - MIN(customer_sk) + 1     AS range_esperado,
    COUNT(*) = MAX(customer_sk) - MIN(customer_sk) + 1 AS sem_gaps
FROM warehouse.dim_customers;

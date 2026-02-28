-- =============================================================================
-- SCRIPT  : 04_stg_products.sql
-- SCHEMA  : staging
-- ORIGEM  : olist.products + olist.product_category_name_translation (raw)
-- OBJETIVO: Criar staging.stg_products com dados limpos, tradução de categoria,
--           métricas físicas de produto e score de qualidade de anúncio.
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS staging.stg_products;

CREATE TABLE staging.stg_products (

    -- -------------------------------------------------------------------------
    -- Colunas originais — tipadas corretamente
    -- -------------------------------------------------------------------------
    product_id                  VARCHAR(50)     NOT NULL,
    product_category_name       VARCHAR(100),               -- pode ser NULL
    product_name_length         SMALLINT,                   -- proxy do nome (sem nome real)
    product_description_length  SMALLINT,
    product_photos_qty          SMALLINT,
    product_weight_g            NUMERIC(10, 2),
    product_length_cm           NUMERIC(8, 2),
    product_height_cm           NUMERIC(8, 2),
    product_width_cm            NUMERIC(8, 2),

    -- -------------------------------------------------------------------------
    -- Colunas derivadas — tradução e métricas físicas
    -- -------------------------------------------------------------------------

    -- Nome da categoria em inglês (via JOIN com tabela de tradução)
    -- NULL se não houver tradução disponível
    category_name_english       VARCHAR(100),

    -- Categoria padronizada: inglês se disponível, português como fallback
    category_name_clean         VARCHAR(100),

    -- Volume do produto em centímetros cúbicos (L × A × C)
    volume_cm3                  NUMERIC(12, 2),

    -- Peso em kg (mais legível que gramas para relatórios)
    weight_kg                   NUMERIC(8, 4),

    -- Peso cubado em kg — padrão transportadoras BR: volume_cm3 / 6000
    -- Se o produto for grande e leve, a transportadora cobra pelo volume
    cubic_weight_kg             NUMERIC(8, 4),

    -- Peso faturável: o MAIOR entre peso real e peso cubado
    -- É exatamente o que a transportadora vai cobrar
    billable_weight_kg          NUMERIC(8, 4),

    -- TRUE se TODAS as dimensões físicas estão preenchidas
    has_complete_dimensions     BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Score de qualidade do anúncio (0 a 100)
    -- Baseado em: fotos, tamanho da descrição e tamanho do nome
    -- Simula o que plataformas de e-commerce calculam para rankear produtos
    listing_quality_score       SMALLINT,

    -- Classificação textual do score
    listing_quality_label       VARCHAR(20),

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
    CONSTRAINT stg_products_pk PRIMARY KEY (product_id)
);

-- Comentários
COMMENT ON TABLE  staging.stg_products                              IS 'Produtos Olist limpos, com tradução de categoria, métricas físicas e score de qualidade. Origem: olist.products + olist.product_category_name_translation.';
COMMENT ON COLUMN staging.stg_products.category_name_english       IS 'Nome da categoria em inglês. NULL se não houver tradução.';
COMMENT ON COLUMN staging.stg_products.category_name_clean         IS 'Categoria padronizada: inglês se disponível, português como fallback, ''uncategorized'' se ambos nulos.';
COMMENT ON COLUMN staging.stg_products.volume_cm3                  IS 'Volume do produto em cm³ (length × height × width). NULL se alguma dimensão estiver ausente.';
COMMENT ON COLUMN staging.stg_products.weight_kg                   IS 'Peso do produto convertido para kg.';
COMMENT ON COLUMN staging.stg_products.cubic_weight_kg             IS 'Peso cubado em kg = volume_cm3 / 6000. Padrão de precificação das transportadoras brasileiras.';
COMMENT ON COLUMN staging.stg_products.billable_weight_kg          IS 'Peso faturável = MAX(weight_kg, cubic_weight_kg). É o peso que a transportadora efetivamente cobra.';
COMMENT ON COLUMN staging.stg_products.has_complete_dimensions     IS 'TRUE se peso, comprimento, altura e largura estão todos preenchidos.';
COMMENT ON COLUMN staging.stg_products.listing_quality_score       IS 'Score de qualidade do anúncio de 0 a 100. Baseado em fotos, tamanho do nome e da descrição.';
COMMENT ON COLUMN staging.stg_products.listing_quality_label       IS 'Classificação do score: Excelente / Bom / Regular / Fraco.';
COMMENT ON COLUMN staging.stg_products.row_hash                    IS 'MD5 das colunas originais para detecção de mudanças (CDC).';
COMMENT ON COLUMN staging.stg_products.loaded_at                   IS 'Timestamp de carga deste registro na camada staging.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO staging.stg_products (
    product_id,
    product_category_name,
    product_name_length,
    product_description_length,
    product_photos_qty,
    product_weight_g,
    product_length_cm,
    product_height_cm,
    product_width_cm,
    category_name_english,
    category_name_clean,
    volume_cm3,
    weight_kg,
    cubic_weight_kg,
    billable_weight_kg,
    has_complete_dimensions,
    listing_quality_score,
    listing_quality_label,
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
        TRIM(p.product_id)                                          AS product_id,
        NULLIF(TRIM(p.product_category_name), '')                   AS product_category_name,
        NULLIF(p.product_name_lenght, 0)::SMALLINT                  AS product_name_length,
        NULLIF(p.product_description_lenght, 0)::SMALLINT           AS product_description_length,
        NULLIF(p.product_photos_qty, 0)::SMALLINT                   AS product_photos_qty,

        -- Dimensões físicas: zero é fisicamente impossível, tratamos como NULL
        NULLIF(p.product_weight_g::NUMERIC, 0)                      AS product_weight_g,
        NULLIF(p.product_length_cm::NUMERIC, 0)                     AS product_length_cm,
        NULLIF(p.product_height_cm::NUMERIC, 0)                     AS product_height_cm,
        NULLIF(p.product_width_cm::NUMERIC, 0)                      AS product_width_cm,

        -- Tradução da categoria via LEFT JOIN (mantém o produto mesmo sem tradução)
        NULLIF(TRIM(t.product_category_name_english), '')           AS category_name_english

    FROM olist.products p
    LEFT JOIN olist.product_category_name_translation t
           ON TRIM(p.product_category_name) = TRIM(t.product_category_name)

    WHERE TRIM(p.product_id) IS NOT NULL
      AND TRIM(p.product_id) <> ''
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched — métricas físicas e score de qualidade
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        product_id,
        product_category_name,
        product_name_length,
        product_description_length,
        product_photos_qty,
        product_weight_g,
        product_length_cm,
        product_height_cm,
        product_width_cm,
        category_name_english,

        -- Categoria padronizada com fallback em cascata
        COALESCE(
            category_name_english,
            product_category_name,
            'uncategorized'
        )                                                           AS category_name_clean,

        -- Volume cúbico: NULL se qualquer dimensão estiver ausente
        CASE
            WHEN product_length_cm IS NOT NULL
             AND product_height_cm IS NOT NULL
             AND product_width_cm  IS NOT NULL
            THEN ROUND(product_length_cm * product_height_cm * product_width_cm, 2)
            ELSE NULL
        END                                                         AS volume_cm3,

        -- Peso em kg
        CASE
            WHEN product_weight_g IS NOT NULL
            THEN ROUND(product_weight_g / 1000.0, 4)
            ELSE NULL
        END                                                         AS weight_kg,

        -- Flag de dimensões completas
        (
            product_weight_g  IS NOT NULL AND
            product_length_cm IS NOT NULL AND
            product_height_cm IS NOT NULL AND
            product_width_cm  IS NOT NULL
        )                                                           AS has_complete_dimensions

    FROM casted
),

-- -----------------------------------------------------------------------------
-- CTE 3: with_freight_metrics — calcula peso cubado e faturável
-- Separado do enriched porque depende de volume_cm3 e weight_kg calculados acima
-- -----------------------------------------------------------------------------
with_freight_metrics AS (
    SELECT
        *,

        -- Peso cubado: padrão das transportadoras brasileiras
        CASE
            WHEN volume_cm3 IS NOT NULL
            THEN ROUND(volume_cm3 / 6000.0, 4)
            ELSE NULL
        END                                                         AS cubic_weight_kg,

        -- Peso faturável: o maior entre peso real e cubado
        CASE
            WHEN weight_kg IS NOT NULL AND volume_cm3 IS NOT NULL
            THEN GREATEST(
                    ROUND(weight_kg, 4),
                    ROUND(volume_cm3 / 6000.0, 4)
                 )
            WHEN weight_kg IS NOT NULL THEN ROUND(weight_kg, 4)
            WHEN volume_cm3 IS NOT NULL THEN ROUND(volume_cm3 / 6000.0, 4)
            ELSE NULL
        END                                                         AS billable_weight_kg

    FROM enriched
),

-- -----------------------------------------------------------------------------
-- CTE 4: with_quality_score — calcula score de qualidade do anúncio
--
-- Metodologia (total: 100 pontos):
--   Fotos      → até 40 pts  (cada foto vale 10pts, máx 4 fotos consideradas)
--   Descrição  → até 40 pts  (baseado no comprimento: >500 chars = 40pts)
--   Nome       → até 20 pts  (baseado no comprimento: >30 chars = 20pts)
--
-- Essa lógica simula o quality score de plataformas como Mercado Livre e Amazon
-- -----------------------------------------------------------------------------
with_quality_score AS (
    SELECT
        *,

        -- Score composto (0-100)
        LEAST(100,
            -- Componente fotos: 10 pts por foto, máx 40 pts
            COALESCE(LEAST(product_photos_qty, 4) * 10, 0)

            -- Componente descrição: escalonado por faixas de tamanho
          + CASE
                WHEN product_description_length >= 500 THEN 40
                WHEN product_description_length >= 200 THEN 25
                WHEN product_description_length >= 50  THEN 10
                ELSE 0
            END

            -- Componente nome: escalonado por tamanho
          + CASE
                WHEN product_name_length >= 50 THEN 20
                WHEN product_name_length >= 30 THEN 15
                WHEN product_name_length >= 15 THEN 8
                ELSE 0
            END
        )::SMALLINT                                                 AS listing_quality_score

    FROM with_freight_metrics
),

-- -----------------------------------------------------------------------------
-- CTE 5: validated — regras de qualidade
--   R01: dimensões físicas não podem ser negativas (já tratamos zero como NULL)
--   R02: product_photos_qty não pode ser negativo
--   R03: produto sem NENHUMA informação física (peso e dimensões todos nulos)
--   R04: volume calculável mas peso ausente (inconsistência para frete)
-- -----------------------------------------------------------------------------
validated AS (
    SELECT
        *,

        CASE
            -- R01: dimensões negativas (não deveriam existir após NULLIF, mas defensivo)
            WHEN product_weight_g  < 0
              OR product_length_cm < 0
              OR product_height_cm < 0
              OR product_width_cm  < 0
            THEN FALSE

            -- R02: fotos negativas
            WHEN product_photos_qty < 0
            THEN FALSE

            -- R03: produto sem nenhuma informação física
            WHEN product_weight_g  IS NULL
             AND product_length_cm IS NULL
             AND product_height_cm IS NULL
             AND product_width_cm  IS NULL
            THEN FALSE

            -- R04: tem dimensões para calcular volume mas não tem peso
            -- Impossível calcular billable_weight sem os dois
            WHEN volume_cm3  IS NOT NULL
             AND weight_kg   IS NULL
            THEN FALSE

            ELSE TRUE
        END                                                         AS is_valid,

        CASE
            WHEN product_weight_g  < 0
              OR product_length_cm < 0
              OR product_height_cm < 0
              OR product_width_cm  < 0
            THEN 'R01: dimensão física negativa detectada'

            WHEN product_photos_qty < 0
            THEN 'R02: product_photos_qty negativo (' || product_photos_qty || ')'

            WHEN product_weight_g  IS NULL
             AND product_length_cm IS NULL
             AND product_height_cm IS NULL
             AND product_width_cm  IS NULL
            THEN 'R03: produto sem nenhuma informação física (peso e dimensões ausentes)'

            WHEN volume_cm3 IS NOT NULL AND weight_kg IS NULL
            THEN 'R04: dimensões preenchidas mas peso ausente — billable_weight incalculável'

            ELSE NULL
        END                                                         AS invalid_reason

    FROM with_quality_score
)

-- -----------------------------------------------------------------------------
-- SELECT FINAL
-- -----------------------------------------------------------------------------
SELECT
    product_id,
    product_category_name,
    product_name_length,
    product_description_length,
    product_photos_qty,
    product_weight_g,
    product_length_cm,
    product_height_cm,
    product_width_cm,
    category_name_english,
    category_name_clean,
    volume_cm3,
    weight_kg,
    cubic_weight_kg,
    billable_weight_kg,
    has_complete_dimensions,
    listing_quality_score,

    -- Label baseada no score final
    CASE
        WHEN listing_quality_score >= 80 THEN 'Excelente'
        WHEN listing_quality_score >= 50 THEN 'Bom'
        WHEN listing_quality_score >= 20 THEN 'Regular'
        ELSE                                  'Fraco'
    END                                                             AS listing_quality_label,

    is_valid,
    invalid_reason,

    -- Hash CDC das colunas originais
    MD5(
        COALESCE(product_id, '')                        || '|' ||
        COALESCE(product_category_name, '')             || '|' ||
        COALESCE(product_name_length::TEXT, '')         || '|' ||
        COALESCE(product_description_length::TEXT, '')  || '|' ||
        COALESCE(product_photos_qty::TEXT, '')          || '|' ||
        COALESCE(product_weight_g::TEXT, '')            || '|' ||
        COALESCE(product_length_cm::TEXT, '')           || '|' ||
        COALESCE(product_height_cm::TEXT, '')           || '|' ||
        COALESCE(product_width_cm::TEXT, '')
    )                                                               AS row_hash,

    CURRENT_TIMESTAMP                                               AS loaded_at

FROM validated;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Categoria (filtros e agrupamentos mais frequentes em análises)
CREATE INDEX IF NOT EXISTS idx_stg_products_category
    ON staging.stg_products (category_name_clean);

-- Flag de dimensões completas (filtragem para análises de frete)
CREATE INDEX IF NOT EXISTS idx_stg_products_dimensions
    ON staging.stg_products (has_complete_dimensions);

-- Score de qualidade (análises de catálogo)
CREATE INDEX IF NOT EXISTS idx_stg_products_quality_score
    ON staging.stg_products (listing_quality_score);

-- Índice parcial para inválidos
CREATE INDEX IF NOT EXISTS idx_stg_products_invalid
    ON staging.stg_products (is_valid, invalid_reason)
    WHERE is_valid = FALSE;


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem raw vs staging
SELECT
    (SELECT COUNT(*) FROM olist.products)           AS total_raw,
    (SELECT COUNT(*) FROM staging.stg_products)     AS total_staging,
    (SELECT COUNT(*) FROM olist.products)
        - (SELECT COUNT(*) FROM staging.stg_products) AS diferenca;

-- 4.2 Distribuição de validade
SELECT
    is_valid,
    COUNT(*)                                                        AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_products
GROUP BY is_valid
ORDER BY is_valid DESC;

-- 4.3 Motivos de invalidação
SELECT
    invalid_reason,
    COUNT(*)                                                        AS ocorrencias
FROM staging.stg_products
WHERE is_valid = FALSE
GROUP BY invalid_reason
ORDER BY ocorrencias DESC;

-- 4.4 Cobertura de tradução de categorias
SELECT
    COUNT(*)                                                        AS total_produtos,
    COUNT(category_name_english)                                    AS com_traducao,
    COUNT(*) - COUNT(category_name_english)                         AS sem_traducao,
    COUNT(*) FILTER (WHERE product_category_name IS NULL)           AS sem_categoria,
    ROUND(COUNT(category_name_english) * 100.0 / COUNT(*), 2)      AS percentual_traduzido
FROM staging.stg_products;

-- 4.5 Cobertura de dimensões físicas
SELECT
    has_complete_dimensions,
    COUNT(*)                                                        AS produtos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual
FROM staging.stg_products
GROUP BY has_complete_dimensions
ORDER BY has_complete_dimensions DESC;

-- 4.6 Estatísticas físicas (apenas produtos com dimensões completas)
SELECT
    ROUND(MIN(weight_kg)::numeric, 3)                               AS peso_min_kg,
    ROUND(MAX(weight_kg)::numeric, 3)                               AS peso_max_kg,
    ROUND(AVG(weight_kg)::numeric, 3)                               AS peso_medio_kg,
    ROUND(MIN(volume_cm3)::numeric, 0)                              AS volume_min_cm3,
    ROUND(MAX(volume_cm3)::numeric, 0)                              AS volume_max_cm3,
    ROUND(AVG(volume_cm3)::numeric, 0)                              AS volume_medio_cm3,
    ROUND(AVG(billable_weight_kg)::numeric, 3)                      AS billable_weight_medio_kg,
    COUNT(*) FILTER (WHERE cubic_weight_kg > weight_kg)             AS cobra_por_volume,
    COUNT(*) FILTER (WHERE weight_kg >= cubic_weight_kg)            AS cobra_por_peso
FROM staging.stg_products
WHERE has_complete_dimensions = TRUE;

-- 4.7 Distribuição do listing quality score
SELECT
    listing_quality_label,
    COUNT(*)                                                        AS produtos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(listing_quality_score)::numeric, 1)                   AS score_medio
FROM staging.stg_products
GROUP BY listing_quality_label
ORDER BY score_medio DESC;

-- 4.8 Top 10 categorias por número de produtos
SELECT
    category_name_clean,
    COUNT(*)                                                        AS total_produtos,
    ROUND(AVG(listing_quality_score)::numeric, 1)                   AS quality_score_medio,
    COUNT(*) FILTER (WHERE has_complete_dimensions = TRUE)          AS com_dimensoes,
    ROUND(
        COUNT(*) FILTER (WHERE has_complete_dimensions = TRUE)
        * 100.0 / COUNT(*), 1
    )                                                               AS pct_com_dimensoes
FROM staging.stg_products
GROUP BY category_name_clean
ORDER BY total_produtos DESC
LIMIT 10;

-- 4.9 Hashes — integridade CDC
SELECT
    COUNT(*)                                                        AS total,
    COUNT(DISTINCT row_hash)                                        AS hashes_unicos,
    COUNT(*) - COUNT(DISTINCT row_hash)                             AS hashes_duplicados
FROM staging.stg_products;
-- =============================================================================
-- SCRIPT  : 03_dim_products.sql
-- SCHEMA  : warehouse
-- ORIGEM  : staging.stg_products
-- OBJETIVO: Criar a dimensão de produtos com chave surrogate, hierarquia de
--           categorias, métricas físicas e score de qualidade de anúncio.
--
-- GRANULARIDADE: 1 linha por product_id
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.dim_products;

CREATE TABLE warehouse.dim_products (

    -- -------------------------------------------------------------------------
    -- Chave surrogate
    -- -------------------------------------------------------------------------
    product_sk                  SERIAL          NOT NULL,
    product_id                  VARCHAR(50)     NOT NULL,   -- chave natural

    -- -------------------------------------------------------------------------
    -- Hierarquia de categorias
    -- -------------------------------------------------------------------------

    -- Categoria original em português (pode ser NULL)
    category_name_pt            VARCHAR(100),

    -- Categoria em inglês (traduzida na staging)
    category_name_en            VARCHAR(100),

    -- Categoria limpa com fallback: inglês → português → 'uncategorized'
    category_name               VARCHAR(100)    NOT NULL,

    -- Macrocategoria: agrupamento de alto nível para análises executivas
    -- Ex: 'Electronics', 'Fashion', 'Home & Garden', etc.
    macro_category              VARCHAR(50)     NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos descritivos
    -- -------------------------------------------------------------------------
    name_length                 SMALLINT,
    description_length          SMALLINT,
    photos_qty                  SMALLINT,

    -- Score de qualidade do anúncio (0-100) calculado na staging
    listing_quality_score       SMALLINT,
    listing_quality_label       VARCHAR(20),

    -- -------------------------------------------------------------------------
    -- Atributos físicos — fundamentais para análise de frete
    -- -------------------------------------------------------------------------
    weight_g                    NUMERIC(10, 2),
    weight_kg                   NUMERIC(8,  4),
    length_cm                   NUMERIC(8,  2),
    height_cm                   NUMERIC(8,  2),
    width_cm                    NUMERIC(8,  2),
    volume_cm3                  NUMERIC(12, 2),

    -- Peso cubado — padrão transportadoras BR: volume_cm3 / 6000
    cubic_weight_kg             NUMERIC(8,  4),

    -- Peso faturável: MAX(peso_real, peso_cubado)
    billable_weight_kg          NUMERIC(8,  4),

    -- TRUE se produto é cobrado pelo volume (cubado > real)
    is_charged_by_volume        BOOLEAN,

    -- TRUE se todas as dimensões físicas estão preenchidas
    has_complete_dimensions     BOOLEAN         NOT NULL DEFAULT FALSE,

    -- Classificação de tamanho do produto baseada no volume
    size_category               VARCHAR(15),

    -- -------------------------------------------------------------------------
    -- Metadados de controle
    -- -------------------------------------------------------------------------
    source_system               VARCHAR(20)     NOT NULL DEFAULT 'olist',
    dw_created_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    dw_updated_at               TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT dim_products_pk          PRIMARY KEY (product_sk),
    CONSTRAINT dim_products_product_id  UNIQUE (product_id)
);

-- Comentários
COMMENT ON TABLE  warehouse.dim_products                        IS 'Dimensão de produtos com hierarquia de categorias, atributos físicos e score de qualidade. Origem: staging.stg_products.';
COMMENT ON COLUMN warehouse.dim_products.product_sk             IS 'Chave surrogate sequencial. Use para todos os JOINs com tabelas fato.';
COMMENT ON COLUMN warehouse.dim_products.product_id             IS 'Chave natural do sistema fonte (hash Olist).';
COMMENT ON COLUMN warehouse.dim_products.category_name          IS 'Categoria limpa com fallback: inglês → português → uncategorized.';
COMMENT ON COLUMN warehouse.dim_products.macro_category         IS 'Agrupamento de alto nível de categorias para análises executivas.';
COMMENT ON COLUMN warehouse.dim_products.billable_weight_kg     IS 'Peso que a transportadora efetivamente cobra: MAX(peso_real, peso_cubado).';
COMMENT ON COLUMN warehouse.dim_products.is_charged_by_volume   IS 'TRUE se o peso cubado supera o peso real — produto volumoso mas leve.';
COMMENT ON COLUMN warehouse.dim_products.size_category          IS 'Classificação de tamanho baseada no volume: Micro, Pequeno, Médio, Grande, Extra Grande.';


-- =============================================================================
-- PASSO 2 — INSERÇÃO COM TRANSFORMAÇÕES
-- =============================================================================

INSERT INTO warehouse.dim_products (
    product_id,
    category_name_pt,
    category_name_en,
    category_name,
    macro_category,
    name_length,
    description_length,
    photos_qty,
    listing_quality_score,
    listing_quality_label,
    weight_g,
    weight_kg,
    length_cm,
    height_cm,
    width_cm,
    volume_cm3,
    cubic_weight_kg,
    billable_weight_kg,
    is_charged_by_volume,
    has_complete_dimensions,
    size_category,
    source_system,
    dw_created_at,
    dw_updated_at
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: base — seleciona apenas produtos válidos da staging
-- -----------------------------------------------------------------------------
base AS (
    SELECT
        product_id,
        product_category_name                                       AS category_name_pt,
        category_name_english                                       AS category_name_en,
        category_name_clean                                         AS category_name,
        product_name_length                                         AS name_length,
        product_description_length                                  AS description_length,
        product_photos_qty                                          AS photos_qty,
        listing_quality_score,
        listing_quality_label,
        product_weight_g                                            AS weight_g,
        weight_kg,
        product_length_cm                                           AS length_cm,
        product_height_cm                                           AS height_cm,
        product_width_cm                                            AS width_cm,
        volume_cm3,
        cubic_weight_kg,
        billable_weight_kg,
        has_complete_dimensions
    FROM staging.stg_products
    WHERE is_valid = TRUE
),

-- -----------------------------------------------------------------------------
-- CTE 2: enriched — adiciona macrocategoria, size_category e flags derivadas
--
-- MACROCATEGORIAS: agrupamento de negócio das 74 categorias do dataset
-- em 12 grupos de alto nível para análises executivas
-- -----------------------------------------------------------------------------
enriched AS (
    SELECT
        product_id,
        category_name_pt,
        category_name_en,
        category_name,

        -- Macrocategoria: agrupamento estratégico das categorias
        CASE category_name
            -- Eletrônicos e Tecnologia
            WHEN 'computers_accessories'        THEN 'Electronics & Tech'
            WHEN 'computers'                    THEN 'Electronics & Tech'
            WHEN 'electronics'                  THEN 'Electronics & Tech'
            WHEN 'telephony'                    THEN 'Electronics & Tech'
            WHEN 'tablets_printing_image'       THEN 'Electronics & Tech'
            WHEN 'fixed_telephony'              THEN 'Electronics & Tech'
            WHEN 'audio'                        THEN 'Electronics & Tech'
            WHEN 'signaling_and_security'       THEN 'Electronics & Tech'
            WHEN 'pc_gamer'                     THEN 'Electronics & Tech'
            WHEN 'small_appliances'             THEN 'Electronics & Tech'
            WHEN 'small_appliances_home_oven_and_coffee' THEN 'Electronics & Tech'

            -- Casa e Decoração
            WHEN 'bed_bath_table'               THEN 'Home & Living'
            WHEN 'furniture_decor'              THEN 'Home & Living'
            WHEN 'housewares'                   THEN 'Home & Living'
            WHEN 'home_confort'                 THEN 'Home & Living'
            WHEN 'home_construction'            THEN 'Home & Living'
            WHEN 'garden_tools'                 THEN 'Home & Living'
            WHEN 'furniture_living_room'        THEN 'Home & Living'
            WHEN 'furniture_bedroom'            THEN 'Home & Living'
            WHEN 'furniture_mattress_and_upholstery' THEN 'Home & Living'
            WHEN 'kitchen_dining_laundry_garden_furniture' THEN 'Home & Living'
            WHEN 'home_comfort_2'               THEN 'Home & Living'
            WHEN 'office_furniture'             THEN 'Home & Living'

            -- Moda e Acessórios
            WHEN 'watches_gifts'                THEN 'Fashion & Accessories'
            WHEN 'fashion_bags_accessories'     THEN 'Fashion & Accessories'
            WHEN 'fashion_male_clothing'        THEN 'Fashion & Accessories'
            WHEN 'fashion_female_clothing'      THEN 'Fashion & Accessories'
            WHEN 'fashion_shoes'                THEN 'Fashion & Accessories'
            WHEN 'fashion_underwear_beach'      THEN 'Fashion & Accessories'
            WHEN 'fashion_sport'                THEN 'Fashion & Accessories'
            WHEN 'fashion_childrens_clothes'    THEN 'Fashion & Accessories'
            WHEN 'luggage_accessories'          THEN 'Fashion & Accessories'
            WHEN 'jewelry'                      THEN 'Fashion & Accessories'

            -- Saúde e Beleza
            WHEN 'health_beauty'                THEN 'Health & Beauty'
            WHEN 'perfumery'                    THEN 'Health & Beauty'
            WHEN 'diapers_and_hygiene'          THEN 'Health & Beauty'
            WHEN 'food_drink'                   THEN 'Health & Beauty'
            WHEN 'food'                         THEN 'Health & Beauty'
            WHEN 'drinks'                       THEN 'Health & Beauty'

            -- Esporte e Lazer
            WHEN 'sports_leisure'               THEN 'Sports & Leisure'
            WHEN 'toys'                         THEN 'Sports & Leisure'
            WHEN 'baby'                         THEN 'Sports & Leisure'
            WHEN 'musical_instruments'          THEN 'Sports & Leisure'
            WHEN 'christmas_supplies'           THEN 'Sports & Leisure'
            WHEN 'party_supplies'               THEN 'Sports & Leisure'

            -- Auto e Industrial
            WHEN 'auto'                         THEN 'Auto & Industrial'
            WHEN 'industry_commerce_and_business' THEN 'Auto & Industrial'
            WHEN 'construction_tools_lights'    THEN 'Auto & Industrial'
            WHEN 'construction_tools_safety'    THEN 'Auto & Industrial'
            WHEN 'construction_tools_tools'     THEN 'Auto & Industrial'
            WHEN 'agro_industry_and_commerce'   THEN 'Auto & Industrial'

            -- Livros e Educação
            WHEN 'books_general_interest'       THEN 'Books & Education'
            WHEN 'books_technical'              THEN 'Books & Education'
            WHEN 'books_imported'               THEN 'Books & Education'
            WHEN 'arts_and_craftmanship'        THEN 'Books & Education'
            WHEN 'art'                          THEN 'Books & Education'
            WHEN 'stationery'                   THEN 'Books & Education'

            -- Serviços e Outros
            WHEN 'cool_stuff'                   THEN 'Gifts & Novelty'
            WHEN 'costumes_accessories'         THEN 'Gifts & Novelty'
            WHEN 'flowers'                      THEN 'Gifts & Novelty'
            WHEN 'la_cuisine'                   THEN 'Gifts & Novelty'

            -- Sem categoria
            WHEN 'uncategorized'                THEN 'Uncategorized'

            -- Qualquer outra não mapeada
            ELSE 'Other'
        END                                                         AS macro_category,

        name_length,
        description_length,
        photos_qty,
        listing_quality_score,
        listing_quality_label,
        weight_g,
        weight_kg,
        length_cm,
        height_cm,
        width_cm,
        volume_cm3,
        cubic_weight_kg,
        billable_weight_kg,
        has_complete_dimensions,

        -- Flag: cobrado por volume (cubado > real)
        CASE
            WHEN cubic_weight_kg IS NOT NULL AND weight_kg IS NOT NULL
            THEN cubic_weight_kg > weight_kg
            ELSE NULL
        END                                                         AS is_charged_by_volume,

        -- Classificação de tamanho baseada no volume em cm³
        -- Referência: padrões aproximados de e-commerce/logística
        CASE
            WHEN volume_cm3 IS NULL             THEN NULL
            WHEN volume_cm3 <= 500              THEN 'Micro'       -- até 500cm³  ex: batom, anel
            WHEN volume_cm3 <= 5000             THEN 'Pequeno'     -- até 5L      ex: livro, tênis
            WHEN volume_cm3 <= 30000            THEN 'Médio'       -- até 30L     ex: mochila, TV 32"
            WHEN volume_cm3 <= 100000           THEN 'Grande'      -- até 100L    ex: bicicleta, TV 55"
            ELSE                                     'Extra Grande' -- acima 100L  ex: sofá, geladeira
        END                                                         AS size_category

    FROM base
)

SELECT
    product_id,
    category_name_pt,
    category_name_en,
    category_name,
    macro_category,
    name_length,
    description_length,
    photos_qty,
    listing_quality_score,
    listing_quality_label,
    weight_g,
    weight_kg,
    length_cm,
    height_cm,
    width_cm,
    volume_cm3,
    cubic_weight_kg,
    billable_weight_kg,
    is_charged_by_volume,
    has_complete_dimensions,
    size_category,
    'olist'                                                         AS source_system,
    CURRENT_TIMESTAMP                                               AS dw_created_at,
    CURRENT_TIMESTAMP                                               AS dw_updated_at
FROM enriched;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Lookup por chave natural
CREATE INDEX IF NOT EXISTS idx_dim_products_product_id
    ON warehouse.dim_products (product_id);

-- Filtros por categoria (mais frequente em análises)
CREATE INDEX IF NOT EXISTS idx_dim_products_category
    ON warehouse.dim_products (category_name);

-- Filtros por macrocategoria (análises executivas)
CREATE INDEX IF NOT EXISTS idx_dim_products_macro_category
    ON warehouse.dim_products (macro_category);

-- Análises de qualidade de anúncio
CREATE INDEX IF NOT EXISTS idx_dim_products_quality
    ON warehouse.dim_products (listing_quality_score, listing_quality_label);

-- Análises de frete e logística
CREATE INDEX IF NOT EXISTS idx_dim_products_billable_weight
    ON warehouse.dim_products (billable_weight_kg)
    WHERE has_complete_dimensions = TRUE;

-- Índice parcial: produtos cobrados por volume
CREATE INDEX IF NOT EXISTS idx_dim_products_volume_charged
    ON warehouse.dim_products (product_sk, cubic_weight_kg)
    WHERE is_charged_by_volume = TRUE;


-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem staging vs warehouse
SELECT
    (SELECT COUNT(*) FROM staging.stg_products WHERE is_valid = TRUE) AS validos_staging,
    (SELECT COUNT(*) FROM warehouse.dim_products)                      AS total_warehouse,
    (SELECT COUNT(*) FROM staging.stg_products WHERE is_valid = TRUE)
    = (SELECT COUNT(*) FROM warehouse.dim_products)                    AS contagens_batem;

-- 4.2 Distribuição por macrocategoria
SELECT
    macro_category,
    COUNT(*)                                                        AS produtos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(listing_quality_score)::NUMERIC, 1)                   AS quality_score_medio,
    COUNT(*) FILTER (WHERE has_complete_dimensions)                 AS com_dimensoes,
    ROUND(AVG(billable_weight_kg)::NUMERIC, 3)                      AS billable_weight_medio
FROM warehouse.dim_products
GROUP BY macro_category
ORDER BY produtos DESC;

-- 4.3 Distribuição por size_category
SELECT
    COALESCE(size_category, 'Sem dimensões')                        AS size_category,
    COUNT(*)                                                        AS produtos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(weight_kg)::NUMERIC, 3)                               AS peso_medio_kg,
    ROUND(AVG(volume_cm3)::NUMERIC, 0)                              AS volume_medio_cm3,
    ROUND(AVG(billable_weight_kg)::NUMERIC, 3)                      AS billable_medio_kg
FROM warehouse.dim_products
GROUP BY size_category
ORDER BY volume_medio_cm3 NULLS LAST;

-- 4.4 Cobrado por peso vs volume
SELECT
    is_charged_by_volume,
    COUNT(*)                                                        AS produtos,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS percentual,
    ROUND(AVG(weight_kg)::NUMERIC, 3)                               AS peso_real_medio,
    ROUND(AVG(cubic_weight_kg)::NUMERIC, 3)                         AS peso_cubado_medio,
    ROUND(AVG(billable_weight_kg)::NUMERIC, 3)                      AS billable_medio
FROM warehouse.dim_products
WHERE is_charged_by_volume IS NOT NULL
GROUP BY is_charged_by_volume
ORDER BY is_charged_by_volume;

-- 4.5 Quality score por macrocategoria (top 5 e bottom 5)
WITH ranked AS (
    SELECT
        macro_category,
        ROUND(AVG(listing_quality_score)::NUMERIC, 1)               AS score_medio,
        COUNT(*)                                                    AS produtos,
        RANK() OVER (ORDER BY AVG(listing_quality_score) DESC)      AS rank_score
    FROM warehouse.dim_products
    WHERE macro_category NOT IN ('Uncategorized', 'Other')
    GROUP BY macro_category
    HAVING COUNT(*) >= 10
)
SELECT rank_score, macro_category, score_medio, produtos
FROM ranked
WHERE rank_score <= 5
   OR rank_score > (SELECT MAX(rank_score) FROM ranked) - 5
ORDER BY rank_score;

-- 4.6 Verificação de surrogate keys
SELECT
    COUNT(*)                                    AS total_registros,
    COUNT(DISTINCT product_sk)                  AS sks_distintos,
    MIN(product_sk)                             AS sk_minimo,
    MAX(product_sk)                             AS sk_maximo,
    COUNT(*) = MAX(product_sk)                  AS sem_gaps
FROM warehouse.dim_products;
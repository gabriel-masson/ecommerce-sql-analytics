-- =============================================================================
-- SCRIPT  : 01_dim_date.sql
-- SCHEMA  : warehouse
-- OBJETIVO: Criar a tabela dimensão calendário com atributos temporais completos
--           incluindo feriados nacionais brasileiros.
--           Gerada puramente via SQL — sem dependência de dados externos.
-- PERÍODO : 2016-01-01 até 2018-12-31 (cobre todo o dataset Olist)
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — CRIAÇÃO DA TABELA
-- =============================================================================

DROP TABLE IF EXISTS warehouse.dim_date;

CREATE TABLE warehouse.dim_date (

    -- -------------------------------------------------------------------------
    -- Chave surrogate no formato YYYYMMDD (inteiro)
    -- Ex: 20161004 = 4 de outubro de 2016
    -- Vantagem sobre DATE como PK: joins com inteiros são mais rápidos
    -- e o valor é legível sem precisar de cast
    -- -------------------------------------------------------------------------
    date_sk                     INTEGER         NOT NULL,

    -- Data completa (tipo DATE)
    full_date                   DATE            NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos de ano
    -- -------------------------------------------------------------------------
    year                        SMALLINT        NOT NULL,
    is_leap_year                BOOLEAN         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos de trimestre
    -- -------------------------------------------------------------------------
    quarter                     SMALLINT        NOT NULL,   -- 1 a 4
    quarter_name                VARCHAR(6)      NOT NULL,   -- 'Q1' a 'Q4'
    first_day_of_quarter        DATE            NOT NULL,
    last_day_of_quarter         DATE            NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos de mês
    -- -------------------------------------------------------------------------
    month                       SMALLINT        NOT NULL,   -- 1 a 12
    month_name                  VARCHAR(20)     NOT NULL,   -- 'Janeiro' a 'Dezembro'
    month_name_short            VARCHAR(3)      NOT NULL,   -- 'Jan' a 'Dez'
    month_name_en               VARCHAR(20)     NOT NULL,   -- 'January' a 'December'
    days_in_month               SMALLINT        NOT NULL,
    first_day_of_month          DATE            NOT NULL,
    last_day_of_month           DATE            NOT NULL,
    is_last_day_of_month        BOOLEAN         NOT NULL,

    -- Mês/ano no formato YYYY-MM (útil para agrupamentos)
    year_month                  CHAR(7)         NOT NULL,   -- '2016-10'

    -- -------------------------------------------------------------------------
    -- Atributos de semana
    -- -------------------------------------------------------------------------
    week_of_year                SMALLINT        NOT NULL,   -- 1 a 53 (ISO)
    week_of_month               SMALLINT        NOT NULL,   -- 1 a 5
    first_day_of_week           DATE            NOT NULL,   -- segunda-feira (ISO)
    last_day_of_week            DATE            NOT NULL,   -- domingo (ISO)
    year_week                   CHAR(8)         NOT NULL,   -- '2016-W40'

    -- -------------------------------------------------------------------------
    -- Atributos de dia
    -- -------------------------------------------------------------------------
    day_of_month                SMALLINT        NOT NULL,   -- 1 a 31
    day_of_year                 SMALLINT        NOT NULL,   -- 1 a 366
    day_of_week_iso             SMALLINT        NOT NULL,   -- 1=segunda a 7=domingo (ISO)
    day_of_week_us              SMALLINT        NOT NULL,   -- 0=domingo a 6=sábado
    day_name                    VARCHAR(15)     NOT NULL,   -- 'Segunda-feira' etc
    day_name_short              VARCHAR(3)      NOT NULL,   -- 'Seg' etc
    day_name_en                 VARCHAR(10)     NOT NULL,   -- 'Monday' etc

    -- -------------------------------------------------------------------------
    -- Flags de fim de semana e dias úteis
    -- -------------------------------------------------------------------------
    is_weekend                  BOOLEAN         NOT NULL,
    is_weekday                  BOOLEAN         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Feriados nacionais brasileiros (fixos e móveis até 2018)
    -- Inclui apenas feriados NACIONAIS — não estaduais ou municipais
    -- -------------------------------------------------------------------------
    is_holiday_br               BOOLEAN         NOT NULL DEFAULT FALSE,
    holiday_name                VARCHAR(50),                -- nome do feriado se is_holiday = TRUE

    -- -------------------------------------------------------------------------
    -- Flag de dia útil (weekday E não é feriado nacional)
    -- -------------------------------------------------------------------------
    is_business_day             BOOLEAN         NOT NULL,

    -- -------------------------------------------------------------------------
    -- Atributos relativos — úteis para filtros de "últimos N dias/meses"
    -- -------------------------------------------------------------------------

    -- Diferença em dias em relação ao dia de referência do dataset (2018-12-31)
    days_since_dataset_start    SMALLINT,       -- dias desde 2016-01-01

    -- -------------------------------------------------------------------------
    -- Constraints
    -- -------------------------------------------------------------------------
    CONSTRAINT dim_date_pk PRIMARY KEY (date_sk),
    CONSTRAINT dim_date_full_date_uq UNIQUE (full_date)
);

-- Comentários
COMMENT ON TABLE  warehouse.dim_date                    IS 'Dimensão calendário com atributos temporais completos e feriados nacionais brasileiros. Cobre 2016-01-01 a 2018-12-31.';
COMMENT ON COLUMN warehouse.dim_date.date_sk            IS 'Chave surrogate no formato YYYYMMDD. Ex: 20161004 para 04/10/2016.';
COMMENT ON COLUMN warehouse.dim_date.is_holiday_br      IS 'TRUE se a data é feriado nacional brasileiro. Não inclui feriados estaduais ou municipais.';
COMMENT ON COLUMN warehouse.dim_date.is_business_day    IS 'TRUE se é dia útil: dia de semana E não é feriado nacional.';
COMMENT ON COLUMN warehouse.dim_date.week_of_month      IS 'Semana do mês: quantas vezes a segunda-feira apareceu até esta data no mês.';

-- =============================================================================
-- PASSO 2 — GERAÇÃO DO CALENDÁRIO VIA SÉRIE DE DATAS
-- =============================================================================

INSERT INTO warehouse.dim_date (
    date_sk,
    full_date,
    year,
    is_leap_year,
    quarter,
    quarter_name,
    first_day_of_quarter,
    last_day_of_quarter,
    month,
    month_name,
    month_name_short,
    month_name_en,
    days_in_month,
    first_day_of_month,
    last_day_of_month,
    is_last_day_of_month,
    year_month,
    week_of_year,
    week_of_month,
    first_day_of_week,
    last_day_of_week,
    year_week,
    day_of_month,
    day_of_year,
    day_of_week_iso,
    day_of_week_us,
    day_name,
    day_name_short,
    day_name_en,
    is_weekend,
    is_weekday,
    is_holiday_br,
    holiday_name,
    is_business_day,
    days_since_dataset_start
)

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: date_series — gera uma linha para cada dia do período
-- GENERATE_SERIES é a função nativa do PostgreSQL para isso
-- -----------------------------------------------------------------------------
date_series AS (
    SELECT
        d::DATE AS full_date
    FROM GENERATE_SERIES(
        '2016-01-01'::DATE,
        '2018-12-31'::DATE,
        '1 day'::INTERVAL
    ) AS d
),

-- -----------------------------------------------------------------------------
-- CTE 2: date_attributes — calcula todos os atributos temporais
-- -----------------------------------------------------------------------------
date_attributes AS (
    SELECT
        full_date,

        -- Chave surrogate YYYYMMDD
        TO_CHAR(full_date, 'YYYYMMDD')::INTEGER                     AS date_sk,

        -- Ano
        EXTRACT(YEAR FROM full_date)::SMALLINT                      AS year,

        -- Ano bissexto
        (
            EXTRACT(YEAR FROM full_date)::INTEGER % 4 = 0 AND (
                EXTRACT(YEAR FROM full_date)::INTEGER % 100 <> 0 OR
                EXTRACT(YEAR FROM full_date)::INTEGER % 400 = 0
            )
        )                                                           AS is_leap_year,

        -- Trimestre
        EXTRACT(QUARTER FROM full_date)::SMALLINT                   AS quarter,
        'Q' || EXTRACT(QUARTER FROM full_date)::TEXT                AS quarter_name,

        DATE_TRUNC('quarter', full_date)::DATE                      AS first_day_of_quarter,
        (DATE_TRUNC('quarter', full_date) + INTERVAL '3 months - 1 day')::DATE
                                                                    AS last_day_of_quarter,

        -- Mês
        EXTRACT(MONTH FROM full_date)::SMALLINT                     AS month,

        TO_CHAR(full_date, 'TMMonth')                               AS month_name_raw,

        CASE EXTRACT(MONTH FROM full_date)::INTEGER
            WHEN 1  THEN 'Janeiro'    WHEN 2  THEN 'Fevereiro'
            WHEN 3  THEN 'Março'      WHEN 4  THEN 'Abril'
            WHEN 5  THEN 'Maio'       WHEN 6  THEN 'Junho'
            WHEN 7  THEN 'Julho'      WHEN 8  THEN 'Agosto'
            WHEN 9  THEN 'Setembro'   WHEN 10 THEN 'Outubro'
            WHEN 11 THEN 'Novembro'   WHEN 12 THEN 'Dezembro'
        END                                                         AS month_name,

        CASE EXTRACT(MONTH FROM full_date)::INTEGER
            WHEN 1  THEN 'Jan'  WHEN 2  THEN 'Fev'  WHEN 3  THEN 'Mar'
            WHEN 4  THEN 'Abr'  WHEN 5  THEN 'Mai'  WHEN 6  THEN 'Jun'
            WHEN 7  THEN 'Jul'  WHEN 8  THEN 'Ago'  WHEN 9  THEN 'Set'
            WHEN 10 THEN 'Out'  WHEN 11 THEN 'Nov'  WHEN 12 THEN 'Dez'
        END                                                         AS month_name_short,

        TO_CHAR(full_date, 'Month')                                 AS month_name_en,

        -- Dias no mês
        EXTRACT(DAY FROM (
            DATE_TRUNC('month', full_date) + INTERVAL '1 month - 1 day'
        ))::SMALLINT                                                AS days_in_month,

        DATE_TRUNC('month', full_date)::DATE                        AS first_day_of_month,

        (DATE_TRUNC('month', full_date) + INTERVAL '1 month - 1 day')::DATE
                                                                    AS last_day_of_month,

        TO_CHAR(full_date, 'YYYY-MM')                               AS year_month,

        -- Semana
        EXTRACT(WEEK FROM full_date)::SMALLINT                      AS week_of_year,

        -- Semana do mês: quantas segundas-feiras já passaram neste mês até esta data
        CEIL(
            (EXTRACT(DAY FROM full_date) +
             EXTRACT(DOW FROM DATE_TRUNC('month', full_date))) / 7.0
        )::SMALLINT                                                 AS week_of_month,

        -- Primeira e última dia da semana ISO (segunda a domingo)
        DATE_TRUNC('week', full_date)::DATE                         AS first_day_of_week,
        (DATE_TRUNC('week', full_date) + INTERVAL '6 days')::DATE  AS last_day_of_week,

        'W' || TO_CHAR(full_date, 'IW')                             AS year_week_suffix,
        TO_CHAR(full_date, 'IYYY')                                  AS iso_year,

        -- Dia
        EXTRACT(DAY FROM full_date)::SMALLINT                       AS day_of_month,
        EXTRACT(DOY FROM full_date)::SMALLINT                       AS day_of_year,

        -- Dia da semana ISO: 1=segunda a 7=domingo
        EXTRACT(ISODOW FROM full_date)::SMALLINT                    AS day_of_week_iso,

        -- Dia da semana US: 0=domingo a 6=sábado
        EXTRACT(DOW FROM full_date)::SMALLINT                       AS day_of_week_us,

        CASE EXTRACT(ISODOW FROM full_date)::INTEGER
            WHEN 1 THEN 'Segunda-feira'  WHEN 2 THEN 'Terça-feira'
            WHEN 3 THEN 'Quarta-feira'   WHEN 4 THEN 'Quinta-feira'
            WHEN 5 THEN 'Sexta-feira'    WHEN 6 THEN 'Sábado'
            WHEN 7 THEN 'Domingo'
        END                                                         AS day_name,

        CASE EXTRACT(ISODOW FROM full_date)::INTEGER
            WHEN 1 THEN 'Seg'  WHEN 2 THEN 'Ter'  WHEN 3 THEN 'Qua'
            WHEN 4 THEN 'Qui'  WHEN 5 THEN 'Sex'  WHEN 6 THEN 'Sáb'
            WHEN 7 THEN 'Dom'
        END                                                         AS day_name_short,

        CASE EXTRACT(ISODOW FROM full_date)::INTEGER
            WHEN 1 THEN 'Monday'    WHEN 2 THEN 'Tuesday'
            WHEN 3 THEN 'Wednesday' WHEN 4 THEN 'Thursday'
            WHEN 5 THEN 'Friday'    WHEN 6 THEN 'Saturday'
            WHEN 7 THEN 'Sunday'
        END                                                         AS day_name_en,

        -- Fim de semana e dia útil base
        EXTRACT(ISODOW FROM full_date) IN (6, 7)                    AS is_weekend,
        EXTRACT(ISODOW FROM full_date) NOT IN (6, 7)                AS is_weekday,

        -- Dias desde o início do dataset
        (full_date - '2016-01-01'::DATE)::SMALLINT                  AS days_since_dataset_start

    FROM date_series
),

-- -----------------------------------------------------------------------------
-- CTE 3: holidays — feriados nacionais brasileiros 2016-2018
-- Feriados fixos + móveis (Carnaval, Páscoa, Corpus Christi calculados)
--
-- FERIADOS FIXOS NACIONAIS:
--   01/01 Confraternização Universal
--   21/04 Tiradentes
--   01/05 Dia do Trabalhador
--   07/09 Independência do Brasil
--   12/10 Nossa Senhora Aparecida
--   02/11 Finados
--   15/11 Proclamação da República
--   25/12 Natal
--
-- FERIADOS MÓVEIS (variam por ano):
--   Carnaval (segunda e terça) — 47 dias antes da Páscoa
--   Sexta-feira Santa          — 2 dias antes da Páscoa
--   Páscoa                     — calculado pelo algoritmo de Gauss
--   Corpus Christi             — 60 dias após a Páscoa
-- -----------------------------------------------------------------------------
holidays AS (
    SELECT full_date, holiday_name
    FROM (VALUES
        -- 2016 — Feriados fixos
        ('2016-01-01'::DATE, 'Confraternização Universal'),
        ('2016-04-21'::DATE, 'Tiradentes'),
        ('2016-05-01'::DATE, 'Dia do Trabalhador'),
        ('2016-09-07'::DATE, 'Independência do Brasil'),
        ('2016-10-12'::DATE, 'Nossa Senhora Aparecida'),
        ('2016-11-02'::DATE, 'Finados'),
        ('2016-11-15'::DATE, 'Proclamação da República'),
        ('2016-12-25'::DATE, 'Natal'),
        -- 2016 — Feriados móveis (Páscoa: 27/03/2016)
        ('2016-02-08'::DATE, 'Carnaval — Segunda-feira'),
        ('2016-02-09'::DATE, 'Carnaval — Terça-feira'),
        ('2016-03-25'::DATE, 'Sexta-feira Santa'),
        ('2016-03-27'::DATE, 'Páscoa'),
        ('2016-05-26'::DATE, 'Corpus Christi'),

        -- 2017 — Feriados fixos
        ('2017-01-01'::DATE, 'Confraternização Universal'),
        ('2017-04-21'::DATE, 'Tiradentes'),
        ('2017-05-01'::DATE, 'Dia do Trabalhador'),
        ('2017-09-07'::DATE, 'Independência do Brasil'),
        ('2017-10-12'::DATE, 'Nossa Senhora Aparecida'),
        ('2017-11-02'::DATE, 'Finados'),
        ('2017-11-15'::DATE, 'Proclamação da República'),
        ('2017-12-25'::DATE, 'Natal'),
        -- 2017 — Feriados móveis (Páscoa: 16/04/2017)
        ('2017-02-27'::DATE, 'Carnaval — Segunda-feira'),
        ('2017-02-28'::DATE, 'Carnaval — Terça-feira'),
        ('2017-04-14'::DATE, 'Sexta-feira Santa'),
        ('2017-04-16'::DATE, 'Páscoa'),
        ('2017-06-15'::DATE, 'Corpus Christi'),

        -- 2018 — Feriados fixos
        ('2018-01-01'::DATE, 'Confraternização Universal'),
        ('2018-04-21'::DATE, 'Tiradentes'),
        ('2018-05-01'::DATE, 'Dia do Trabalhador'),
        ('2018-09-07'::DATE, 'Independência do Brasil'),
        ('2018-10-12'::DATE, 'Nossa Senhora Aparecida'),
        ('2018-11-02'::DATE, 'Finados'),
        ('2018-11-15'::DATE, 'Proclamação da República'),
        ('2018-12-25'::DATE, 'Natal'),
        -- 2018 — Feriados móveis (Páscoa: 01/04/2018)
        ('2018-02-12'::DATE, 'Carnaval — Segunda-feira'),
        ('2018-02-13'::DATE, 'Carnaval — Terça-feira'),
        ('2018-03-30'::DATE, 'Sexta-feira Santa'),
        ('2018-04-01'::DATE, 'Páscoa'),
        ('2018-05-31'::DATE, 'Corpus Christi')

    ) AS h(full_date, holiday_name)
),

-- -----------------------------------------------------------------------------
-- CTE 4: final — une atributos + feriados e calcula is_business_day
-- -----------------------------------------------------------------------------
final AS (
    SELECT
        da.*,
        COALESCE(h.holiday_name IS NOT NULL, FALSE)                 AS is_holiday_br,
        h.holiday_name,
        -- Dia útil = dia de semana E não é feriado nacional
        (da.is_weekday AND h.holiday_name IS NULL)                  AS is_business_day
    FROM date_attributes da
    LEFT JOIN holidays h ON da.full_date = h.full_date
)

SELECT
    date_sk,
    full_date,
    year,
    is_leap_year,
    quarter,
    quarter_name,
    first_day_of_quarter,
    last_day_of_quarter,
    month,
    month_name,
    month_name_short,
    month_name_en,
    days_in_month,
    first_day_of_month,
    last_day_of_month,
    -- Último dia do mês
    (full_date = last_day_of_month)                                 AS is_last_day_of_month,
    year_month,
    week_of_year,
    week_of_month,
    first_day_of_week,
    last_day_of_week,
    iso_year || '-' || year_week_suffix                             AS year_week,
    day_of_month,
    day_of_year,
    day_of_week_iso,
    day_of_week_us,
    day_name,
    day_name_short,
    day_name_en,
    is_weekend,
    is_weekday,
    is_holiday_br,
    holiday_name,
    is_business_day,
    days_since_dataset_start
FROM final;


-- =============================================================================
-- PASSO 3 — ÍNDICES PÓS-CARGA
-- =============================================================================

-- Data completa: lookup mais comum
CREATE INDEX IF NOT EXISTS idx_dim_date_full_date
    ON warehouse.dim_date (full_date);

-- Agrupamentos temporais mais frequentes
CREATE INDEX IF NOT EXISTS idx_dim_date_year_month
    ON warehouse.dim_date (year, month);

CREATE INDEX IF NOT EXISTS idx_dim_date_year_quarter
    ON warehouse.dim_date (year, quarter);

-- Filtros de dia útil e feriado
CREATE INDEX IF NOT EXISTS idx_dim_date_business_day
    ON warehouse.dim_date (is_business_day, full_date);

-- Índice parcial: apenas feriados (tabela pequena mas consulta frequente)
CREATE INDEX IF NOT EXISTS idx_dim_date_holidays
    ON warehouse.dim_date (full_date, holiday_name)
    WHERE is_holiday_br = TRUE;

-- =============================================================================
-- PASSO 4 — VALIDAÇÃO PÓS-CARGA
-- =============================================================================

-- 4.1 Contagem e range de datas
SELECT
    COUNT(*)                                    AS total_dias,
    MIN(full_date)                              AS primeiro_dia,
    MAX(full_date)                              AS ultimo_dia,
    COUNT(*) FILTER (WHERE is_weekend)          AS fins_de_semana,
    COUNT(*) FILTER (WHERE is_weekday)          AS dias_de_semana,
    COUNT(*) FILTER (WHERE is_holiday_br)       AS feriados_nacionais,
    COUNT(*) FILTER (WHERE is_business_day)     AS dias_uteis
FROM warehouse.dim_date;

-- 4.2 Feriados cadastrados por ano
SELECT
    year,
    COUNT(*) FILTER (WHERE is_holiday_br)       AS feriados,
    STRING_AGG(holiday_name, ', '
        ORDER BY full_date)
        FILTER (WHERE is_holiday_br)            AS lista_feriados
FROM warehouse.dim_date
GROUP BY year
ORDER BY year;

-- 4.3 Distribuição por dia da semana
SELECT
    day_name,
    day_of_week_iso,
    COUNT(*)                                    AS total_dias,
    COUNT(*) FILTER (WHERE is_holiday_br)       AS feriados
FROM warehouse.dim_date
GROUP BY day_name, day_of_week_iso
ORDER BY day_of_week_iso;

-- 4.4 Sanity check: sem buracos na sequência de datas
SELECT
    COUNT(*)                                    AS total_dias,
    (MAX(full_date) - MIN(full_date) + 1)       AS dias_esperados,
    COUNT(*) = (MAX(full_date) - MIN(full_date) + 1)
                                                AS sequencia_continua
FROM warehouse.dim_date;

-- 4.5 Exemplo de uso: como fazer JOIN com fatos
-- (referência para as próximas tabelas)
SELECT
    d.year,
    d.month_name,
    d.quarter_name,
    d.is_business_day,
    d.holiday_name
FROM warehouse.dim_date d
WHERE d.full_date BETWEEN '2017-01-01' AND '2017-01-31'
ORDER BY d.full_date
LIMIT 10;

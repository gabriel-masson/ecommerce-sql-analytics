-- =============================================================================
-- SCRIPT  : 01_mart_rfm.sql
-- SCHEMA  : analytics
-- ORIGEM  : warehouse.fct_orders + warehouse.dim_customers + warehouse.dim_date
-- OBJETIVO: Segmentação RFM (Recência, Frequência, Monetário) de clientes
--           usando Materialized View para performance de consulta.
--
-- METODOLOGIA RFM:
--   R — Recência:   dias desde a última compra (menor = melhor)
--   F — Frequência: número de pedidos no período (maior = melhor)
--   M — Monetário:  valor total gasto no período (maior = melhor)
--
--   Cada dimensão é pontuada de 1 a 5 via NTILE(5)
--   Score final = combinação R + F + M (ex: "555" = cliente perfeito)
--
-- SEGMENTOS (baseados no framework RFM da Harvard Business School):
--   Champions        → R=5, F≥4, M≥4  | Compraram recentemente, muito e muito valor
--   Loyal            → F≥4, M≥4        | Frequentes e de alto valor
--   Potential Loyal  → R≥4, F=2-3      | Recentes, começando a ganhar frequência
--   Recent           → R=5, F=1        | Compraram pela primeira vez recentemente
--   Promising        → R=4, F=1        | Relativamente recentes, primeira compra
--   Need Attention   → R=3, F≥2, M≥3  | Acima da média mas sem compra recente
--   About to Sleep   → R=2-3, F≤2     | Começando a ficar inativos
--   At Risk          → R≤2, F≥3, M≥3  | Costumavam comprar mas sumiram
--   Cannot Lose Them → R≤2, F≥4, M≥4  | Eram grandes clientes, agora inativos
--   Lost             → R=1, F=1, M=1  | Inativos há muito tempo, baixo valor
--
-- DATA DE REFERÊNCIA: MAX(order_purchase_timestamp) do dataset
--
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- PASSO 1 — MATERIALIZED VIEW
-- Usamos Materialized View porque:
--   1. RFM envolve múltiplas passagens sobre a tabela fato (custoso)
--   2. O resultado é estável — só muda quando novos pedidos chegam
--   3. Permite criar índices sobre o resultado (impossível em views simples)
-- =============================================================================

DROP MATERIALIZED VIEW IF EXISTS analytics.mart_rfm;

CREATE MATERIALIZED VIEW analytics.mart_rfm AS

WITH

-- -----------------------------------------------------------------------------
-- CTE 1: reference_date — data de referência para cálculo de recência
-- Usamos o MAX do dataset em vez de CURRENT_DATE para resultados reproduzíveis
-- -----------------------------------------------------------------------------
reference_date AS (
    SELECT MAX(d.full_date) AS ref_date
    FROM warehouse.fct_orders f
    JOIN warehouse.dim_date d
        ON f.purchase_date_sk = d.date_sk
    WHERE f.order_status = 'delivered'
),

-- -----------------------------------------------------------------------------
-- CTE 2: customer_orders — agrega métricas brutas por cliente
-- Considera apenas pedidos delivered com pagamento válido
-- -----------------------------------------------------------------------------
customer_orders AS (
    SELECT
        fo.customer_sk,
        dc.customer_unique_id,
        dc.city,
        dc.state,
        dc.region,
        dc.purchase_frequency_segment,

        -- Recência: dias desde a última compra
        (rd.ref_date - MAX(dd.full_date))                           AS recency_days,

        -- Frequência: total de pedidos delivered
        COUNT(DISTINCT fo.order_id)                                 AS frequency,

        -- Monetário: valor total gasto
        ROUND(SUM(fo.total_paid)::NUMERIC, 2)                       AS monetary,

        -- Ticket médio
        ROUND(AVG(fo.total_paid)::NUMERIC, 2)                       AS avg_ticket,

        -- Data da primeira e última compra
        MIN(dd.full_date)                                           AS first_purchase_date,
        MAX(dd.full_date)                                           AS last_purchase_date,

        -- Score médio de satisfação
        ROUND(AVG(fo.review_score)::NUMERIC, 2)                     AS avg_review_score,

        -- Proporção de pedidos atrasados
        ROUND(
            COUNT(*) FILTER (WHERE fo.is_late = TRUE)::NUMERIC
            / NULLIF(COUNT(*), 0)
        , 4)                                                        AS late_order_rate

    FROM warehouse.fct_orders fo
    JOIN warehouse.dim_customers dc ON fo.customer_sk     = dc.customer_sk
    JOIN warehouse.dim_date      dd ON fo.purchase_date_sk = dd.date_sk
    CROSS JOIN reference_date rd
    WHERE fo.order_status = 'delivered'
      AND fo.total_paid   IS NOT NULL
    GROUP BY
        fo.customer_sk,
        dc.customer_unique_id,
        dc.city,
        dc.state,
        dc.region,
        dc.purchase_frequency_segment,
        rd.ref_date
),

-- -----------------------------------------------------------------------------
-- CTE 3: rfm_scores — pontua cada dimensão de 1 a 5 via NTILE
--
-- NTILE(5): divide os clientes em 5 grupos iguais
--
-- ATENÇÃO à direção do score:
--   Recência:   menor recency_days = melhor = score 5
--               usamos ORDER BY recency_days DESC para inverter
--   Frequência: maior frequency = melhor = score 5
--   Monetário:  maior monetary = melhor = score 5
-- -----------------------------------------------------------------------------
rfm_scores AS (
    SELECT
        *,

        -- R Score: 5 = comprou mais recentemente
        NTILE(5) OVER (
            ORDER BY recency_days DESC    -- DESC: quem comprou há menos tempo ganha score maior
        )                                                           AS r_score,

        -- F Score: 5 = comprou mais vezes
        NTILE(5) OVER (
            ORDER BY frequency ASC, monetary ASC
        )                                                           AS f_score,

        -- M Score: 5 = gastou mais
        NTILE(5) OVER (
            ORDER BY monetary ASC
        )                                                           AS m_score

    FROM customer_orders
),

-- -----------------------------------------------------------------------------
-- CTE 4: rfm_segments — classifica em segmentos de negócio
-- Baseado no framework RFM padrão adaptado para o contexto Olist
-- -----------------------------------------------------------------------------
rfm_segments AS (
    SELECT
        *,

        -- Score combinado como string (ex: "554") para análise
        r_score::TEXT || f_score::TEXT || m_score::TEXT             AS rfm_score,

        -- Score total numérico (3 a 15)
        (r_score + f_score + m_score)                               AS rfm_total_score,

        -- Segmentação de negócio
        CASE
            -- Champions: comprou recentemente, muito e com alto valor
            WHEN r_score = 5 AND f_score >= 4 AND m_score >= 4
            THEN 'Champions'

            -- Cannot Lose Them: eram grandes clientes, agora inativos
            WHEN r_score <= 2 AND f_score >= 4 AND m_score >= 4
            THEN 'Cannot Lose Them'

            -- At Risk: costumavam comprar bem mas sumiram
            WHEN r_score <= 2 AND f_score >= 3 AND m_score >= 3
            THEN 'At Risk'

            -- Loyal: frequentes e de alto valor (independente da recência)
            WHEN f_score >= 4 AND m_score >= 4
            THEN 'Loyal'

            -- Potential Loyal: recentes com frequência crescente
            WHEN r_score >= 4 AND f_score BETWEEN 2 AND 3
            THEN 'Potential Loyal'

            -- Recent: primeira compra recente
            WHEN r_score = 5 AND f_score = 1
            THEN 'Recent'

            -- Promising: relativamente recente, primeira compra
            WHEN r_score = 4 AND f_score = 1
            THEN 'Promising'

            -- Need Attention: acima da média mas sem compra recente
            WHEN r_score = 3 AND f_score >= 2 AND m_score >= 3
            THEN 'Need Attention'

            -- About to Sleep: começando a ficar inativos
            WHEN r_score BETWEEN 2 AND 3 AND f_score <= 2
            THEN 'About to Sleep'

            -- Lost: inativos, baixo valor e frequência
            WHEN r_score = 1 AND f_score <= 2 AND m_score <= 2
            THEN 'Lost'

            -- Hibernating: demais casos de baixa recência
            ELSE 'Hibernating'
        END                                                         AS rfm_segment,

        -- Prioridade de ação (para ordenação em dashboards)
        CASE
            WHEN r_score = 5 AND f_score >= 4 AND m_score >= 4     THEN 1  -- Champions
            WHEN r_score <= 2 AND f_score >= 4 AND m_score >= 4    THEN 2  -- Cannot Lose Them
            WHEN r_score <= 2 AND f_score >= 3 AND m_score >= 3    THEN 3  -- At Risk
            WHEN f_score >= 4 AND m_score >= 4                     THEN 4  -- Loyal
            WHEN r_score >= 4 AND f_score BETWEEN 2 AND 3          THEN 5  -- Potential Loyal
            WHEN r_score = 3 AND f_score >= 2 AND m_score >= 3     THEN 6  -- Need Attention
            WHEN r_score = 5 AND f_score = 1                       THEN 7  -- Recent
            WHEN r_score = 4 AND f_score = 1                       THEN 8  -- Promising
            WHEN r_score BETWEEN 2 AND 3 AND f_score <= 2          THEN 9  -- About to Sleep
            WHEN r_score = 1 AND f_score <= 2 AND m_score <= 2     THEN 10 -- Lost
            ELSE                                                        11  -- Hibernating
        END                                                         AS segment_priority

    FROM rfm_scores
)

-- SELECT FINAL
SELECT
    customer_sk,
    customer_unique_id,
    city,
    state,
    region,
    purchase_frequency_segment,
    recency_days,
    frequency,
    monetary,
    avg_ticket,
    first_purchase_date,
    last_purchase_date,
    avg_review_score,
    late_order_rate,
    r_score,
    f_score,
    m_score,
    rfm_score,
    rfm_total_score,
    rfm_segment,
    segment_priority
FROM rfm_segments

-- Ordenação padrão: segmentos mais prioritários primeiro, depois por valor
ORDER BY segment_priority, monetary DESC;


-- =============================================================================
-- PASSO 2 — ÍNDICES NA MATERIALIZED VIEW
-- Materialized Views suportam índices — grande vantagem sobre views simples
-- =============================================================================

CREATE INDEX IF NOT EXISTS idx_mart_rfm_customer_sk
    ON analytics.mart_rfm (customer_sk);

CREATE INDEX IF NOT EXISTS idx_mart_rfm_segment
    ON analytics.mart_rfm (rfm_segment, segment_priority);

CREATE INDEX IF NOT EXISTS idx_mart_rfm_scores
    ON analytics.mart_rfm (r_score, f_score, m_score);

CREATE INDEX IF NOT EXISTS idx_mart_rfm_region
    ON analytics.mart_rfm (region, rfm_segment);

CREATE INDEX IF NOT EXISTS idx_mart_rfm_monetary
    ON analytics.mart_rfm (monetary DESC);


-- =============================================================================
-- =============================================================================
-- PASSO 3 — ANÁLISES SOBRE O MART RFM
-- =============================================================================

-- 3.1 Distribuição de clientes por segmento (visão executiva)
SELECT
    segment_priority                                                AS prioridade,
    rfm_segment                                                     AS segmento,
    COUNT(*)                                                        AS clientes,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)              AS pct_clientes,
    ROUND(SUM(monetary)::NUMERIC, 2)                                AS receita_total,
    ROUND(SUM(monetary) * 100.0
        / SUM(SUM(monetary)) OVER(), 2)                            AS pct_receita,
    ROUND(AVG(monetary)::NUMERIC, 2)                                AS monetary_medio,
    ROUND(AVG(frequency)::NUMERIC, 2)                               AS frequency_media,
    ROUND(AVG(recency_days)::NUMERIC, 0)                            AS recencia_media_dias,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS satisfaction_medio
FROM analytics.mart_rfm
GROUP BY rfm_segment, segment_priority
ORDER BY segment_priority;

-- 3.2 Distribuição de scores RFM (heatmap de scores)
SELECT
    r_score,
    f_score,
    m_score,
    COUNT(*)                                                        AS clientes,
    ROUND(AVG(monetary)::NUMERIC, 2)                                AS monetary_medio,
    rfm_segment                                                     AS segmento_predominante
FROM analytics.mart_rfm
GROUP BY r_score, f_score, m_score, rfm_segment
ORDER BY r_score DESC, f_score DESC, m_score DESC
LIMIT 20;

-- 3.3 Champions vs Lost — comparação dos extremos
SELECT
    rfm_segment,
    COUNT(*)                                                        AS clientes,
    ROUND(AVG(recency_days)::NUMERIC, 0)                            AS recencia_media,
    ROUND(AVG(frequency)::NUMERIC, 2)                               AS frequencia_media,
    ROUND(AVG(monetary)::NUMERIC, 2)                                AS monetario_medio,
    ROUND(AVG(avg_review_score)::NUMERIC, 2)                        AS satisfaction_medio,
    ROUND(AVG(late_order_rate)::NUMERIC, 4)                         AS taxa_atraso_media
FROM analytics.mart_rfm
WHERE rfm_segment IN ('Champions', 'Cannot Lose Them', 'At Risk', 'Lost', 'Loyal')
GROUP BY rfm_segment
ORDER BY segment_priority;

-- 3.4 Segmentos por região — onde estão os melhores clientes?
SELECT
    region,
    rfm_segment,
    COUNT(*)                                                        AS clientes,
    ROUND(AVG(monetary)::NUMERIC, 2)                                AS monetary_medio
FROM analytics.mart_rfm
GROUP BY region, rfm_segment
ORDER BY region,
    CASE rfm_segment
        WHEN 'Champions'        THEN 1
        WHEN 'Loyal'            THEN 2
        WHEN 'Cannot Lose Them' THEN 3
        ELSE 99
    END
LIMIT 30;

-- 3.5 Potencial de receita por segmento
-- Quanto de receita está "em risco" nos segmentos At Risk e Cannot Lose Them?
SELECT
    rfm_segment,
    COUNT(*)                                                        AS clientes,
    ROUND(SUM(monetary)::NUMERIC, 2)                                AS receita_historica,
    ROUND(AVG(monetary)::NUMERIC, 2)                                AS receita_media_por_cliente,
    -- Estimativa de receita recuperável se reconquistarem a frequência média dos Loyal
    ROUND(
        COUNT(*) * AVG(
            SELECT AVG(monetary) FROM analytics.mart_rfm
            WHERE rfm_segment = 'Loyal'
        )
    ::NUMERIC, 2)                                                   AS receita_potencial_estimada
FROM analytics.mart_rfm
WHERE rfm_segment IN ('At Risk', 'Cannot Lose Them', 'About to Sleep')
GROUP BY rfm_segment
ORDER BY receita_historica DESC;


-- =============================================================================
-- PASSO 4 — REFRESH DA MATERIALIZED VIEW
-- Comando para atualizar quando novos dados chegarem no warehouse
-- Em produção, isso seria agendado via cron job ou orquestrador (Airflow, dbt)
-- =============================================================================

-- REFRESH MATERIALIZED VIEW CONCURRENTLY analytics.mart_rfm;
-- (CONCURRENTLY permite leitura durante o refresh — requer índice UNIQUE)
-- Para usar CONCURRENTLY, adicione: CREATE UNIQUE INDEX ON analytics.mart_rfm (customer_sk);

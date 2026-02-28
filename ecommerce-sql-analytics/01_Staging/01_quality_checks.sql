-- =============================================================================
-- SCRIPT  : 01_data_quality_checks.sql
-- SCHEMA  : olist (raw)
-- OBJETIVO: Auditar a qualidade dos dados brutos ANTES de qualquer transformação
--           Esse script NÃO altera nenhum dado. Apenas lê e reporta.
-- AUTOR   : Seu Nome
-- DATA    : 2025
-- =============================================================================

-- =============================================================================
-- SEÇÃO 1 — VISÃO GERAL: CONTAGEM DE REGISTROS POR TABELA
-- Objetivo: Confirmar que a importação trouxe o volume esperado de dados
-- =============================================================================

SELECT 'olist.customers'            AS tabela, COUNT(*) AS total_registros FROM olist.customers
UNION ALL
SELECT 'olist.orders',                          COUNT(*) FROM olist.orders
UNION ALL
SELECT 'olist.order_items',                     COUNT(*) FROM olist.order_items
UNION ALL
SELECT 'olist.order_payments',                  COUNT(*) FROM olist.order_payments
UNION ALL
SELECT 'olist.order_reviews',                   COUNT(*) FROM olist.order_reviews
UNION ALL
SELECT 'olist.products',                        COUNT(*) FROM olist.products
UNION ALL
SELECT 'olist.sellers',                         COUNT(*) FROM olist.sellers
UNION ALL
SELECT 'olist.geolocation',                     COUNT(*) FROM olist.geolocation
UNION ALL
SELECT 'olist.product_category_translation',    COUNT(*) FROM olist.product_category_name_translation
ORDER BY total_registros DESC;


-- =============================================================================
-- SEÇÃO 2 — ANÁLISE DE NULOS POR TABELA
-- Objetivo: Identificar campos críticos com valores ausentes
-- =============================================================================

-- 2.1 Nulos em CUSTOMERS
SELECT
    'customers'                                                     AS tabela,
    COUNT(*)                                                        AS total,
    COUNT(*) FILTER (WHERE customer_id IS NULL)                     AS nulos_customer_id,
    COUNT(*) FILTER (WHERE customer_unique_id IS NULL)              AS nulos_customer_unique_id,
    COUNT(*) FILTER (WHERE customer_zip_code_prefix IS NULL)        AS nulos_zip_code,
    COUNT(*) FILTER (WHERE customer_city IS NULL)                   AS nulos_city,
    COUNT(*) FILTER (WHERE customer_state IS NULL)                  AS nulos_state
FROM olist.customers;

-- 2.2 Nulos em ORDERS
SELECT
    'orders'                                                               AS tabela,
    COUNT(*)                                                               AS total,
    COUNT(*) FILTER (WHERE order_id IS NULL)                               AS nulos_order_id,
    COUNT(*) FILTER (WHERE customer_id IS NULL)                            AS nulos_customer_id,
    COUNT(*) FILTER (WHERE order_status IS NULL)                           AS nulos_status,
    COUNT(*) FILTER (WHERE order_purchase_timestamp IS NULL)               AS nulos_purchase_ts,
    COUNT(*) FILTER (WHERE order_approved_at IS NULL)                      AS nulos_approved_at,
    COUNT(*) FILTER (WHERE order_delivered_carrier_date IS NULL)           AS nulos_carrier_date,
    COUNT(*) FILTER (WHERE order_delivered_customer_date IS NULL)          AS nulos_delivered_date,
    COUNT(*) FILTER (WHERE order_estimated_delivery_date IS NULL)          AS nulos_estimated_date
FROM olist.orders;

-- 2.3 Nulos em ORDER_ITEMS
SELECT
    'order_items'                                                    AS tabela,
    COUNT(*)                                                         AS total,
    COUNT(*) FILTER (WHERE order_id IS NULL)                         AS nulos_order_id,
    COUNT(*) FILTER (WHERE product_id IS NULL)                       AS nulos_product_id,
    COUNT(*) FILTER (WHERE seller_id IS NULL)                        AS nulos_seller_id,
    COUNT(*) FILTER (WHERE price IS NULL)                            AS nulos_price,
    COUNT(*) FILTER (WHERE freight_value IS NULL)                    AS nulos_freight
FROM olist.order_items;

-- 2.4 Nulos em PRODUCTS
SELECT
    'products'                                                              AS tabela,
    COUNT(*)                                                                AS total,
    COUNT(*) FILTER (WHERE product_id IS NULL)                              AS nulos_product_id,
    COUNT(*) FILTER (WHERE product_category_name IS NULL)                   AS nulos_category,
    COUNT(*) FILTER (WHERE product_name_lenght IS NULL)                     AS nulos_name_length,
    COUNT(*) FILTER (WHERE product_description_lenght IS NULL)              AS nulos_desc_length,
    COUNT(*) FILTER (WHERE product_photos_qty IS NULL)                      AS nulos_photos_qty,
    COUNT(*) FILTER (WHERE product_weight_g IS NULL)                        AS nulos_weight,
    COUNT(*) FILTER (WHERE product_length_cm IS NULL)                       AS nulos_length,
    COUNT(*) FILTER (WHERE product_height_cm IS NULL)                       AS nulos_height,
    COUNT(*) FILTER (WHERE product_width_cm IS NULL)                        AS nulos_width
FROM olist.products;

-- 2.5 Nulos em ORDER_REVIEWS
SELECT
    'order_reviews'                                                         AS tabela,
    COUNT(*)                                                                AS total,
    COUNT(*) FILTER (WHERE review_id IS NULL)                               AS nulos_review_id,
    COUNT(*) FILTER (WHERE order_id IS NULL)                                AS nulos_order_id,
    COUNT(*) FILTER (WHERE review_score IS NULL)                            AS nulos_score,
    COUNT(*) FILTER (WHERE review_comment_title IS NULL)                    AS nulos_title,
    COUNT(*) FILTER (WHERE review_comment_message IS NULL)                  AS nulos_message,
    COUNT(*) FILTER (WHERE review_creation_date IS NULL)                    AS nulos_creation_date,
    COUNT(*) FILTER (WHERE review_answer_timestamp IS NULL)                 AS nulos_answer_ts
FROM olist.order_reviews;


-- =============================================================================
-- SEÇÃO 3 — DUPLICATAS
-- Objetivo: Garantir unicidade nas PKs antes de criar constraints
-- =============================================================================

-- 3.1 Duplicatas por tabela (visão consolidada)
SELECT 'customers'      AS tabela, customer_id         AS chave, COUNT(*) AS ocorrencias FROM olist.customers      GROUP BY customer_id      HAVING COUNT(*) > 1
UNION ALL
SELECT 'orders',                   order_id,                      COUNT(*) FROM olist.orders         GROUP BY order_id          HAVING COUNT(*) > 1
UNION ALL
SELECT 'products',                 product_id,                    COUNT(*) FROM olist.products        GROUP BY product_id        HAVING COUNT(*) > 1
UNION ALL
SELECT 'sellers',                  seller_id,                     COUNT(*) FROM olist.sellers         GROUP BY seller_id         HAVING COUNT(*) > 1
ORDER BY ocorrencias DESC;

-- 3.2 Duplicatas em order_items (PK composta: order_id + order_item_id)
SELECT
    order_id,
    order_item_id,
    COUNT(*) AS ocorrencias
FROM olist.order_items
GROUP BY order_id, order_item_id
HAVING COUNT(*) > 1
ORDER BY ocorrencias DESC;

-- 3.3 Duplicatas em order_reviews (um pedido pode ter múltiplos reviews?)
SELECT
    order_id,
    COUNT(DISTINCT review_id) AS qtd_reviews
FROM olist.order_reviews
GROUP BY order_id
HAVING COUNT(DISTINCT review_id) > 1
ORDER BY qtd_reviews DESC
LIMIT 20;

-- 3.4 Clientes únicos vs registros (customer_id vs customer_unique_id)
-- Um mesmo cliente pode ter múltiplos customer_ids (comportamento esperado no Olist)
SELECT
    COUNT(*)                    AS total_registros,
    COUNT(DISTINCT customer_id) AS customer_ids_distintos,
    COUNT(DISTINCT customer_unique_id) AS clientes_unicos_reais
FROM olist.customers;


-- =============================================================================
-- SEÇÃO 4 — INTEGRIDADE REFERENCIAL
-- Objetivo: Encontrar registros órfãos entre as tabelas (dados sem pai)
-- =============================================================================

-- 4.1 Pedidos sem customer correspondente
SELECT COUNT(*) AS pedidos_sem_customer
FROM olist.orders o
LEFT JOIN olist.customers c ON o.customer_id = c.customer_id
WHERE c.customer_id IS NULL;

-- 4.2 Itens de pedido sem order correspondente
SELECT COUNT(*) AS itens_sem_order
FROM olist.order_items oi
LEFT JOIN olist.orders o ON oi.order_id = o.order_id
WHERE o.order_id IS NULL;

-- 4.3 Itens de pedido sem produto correspondente
SELECT COUNT(*) AS itens_sem_produto
FROM olist.order_items oi
LEFT JOIN olist.products p ON oi.product_id = p.product_id
WHERE p.product_id IS NULL;

-- 4.4 Itens de pedido sem seller correspondente
SELECT COUNT(*) AS itens_sem_seller
FROM olist.order_items oi
LEFT JOIN olist.sellers s ON oi.seller_id = s.seller_id
WHERE s.seller_id IS NULL;

-- 4.5 Pagamentos sem pedido correspondente
SELECT COUNT(*) AS pagamentos_sem_order
FROM olist.order_payments op
LEFT JOIN olist.orders o ON op.order_id = o.order_id
WHERE o.order_id IS NULL;

-- 4.6 Reviews sem pedido correspondente
SELECT COUNT(*) AS reviews_sem_order
FROM olist.order_reviews r
LEFT JOIN olist.orders o ON r.order_id = o.order_id
WHERE o.order_id IS NULL;

-- 4.7 Pedidos SEM nenhum item (anomalia grave)
SELECT COUNT(*) AS pedidos_sem_itens
FROM olist.orders o
LEFT JOIN olist.order_items oi ON o.order_id = oi.order_id
WHERE oi.order_id IS NULL;

-- 4.8 Pedidos SEM pagamento
SELECT COUNT(*) AS pedidos_sem_pagamento
FROM olist.orders o
LEFT JOIN olist.order_payments op ON o.order_id = op.order_id
WHERE op.order_id IS NULL;


-- =============================================================================
-- SEÇÃO 5 — ANÁLISE DE DOMÍNIO
-- Objetivo: Verificar se os valores categóricos fazem sentido
-- =============================================================================

-- 5.1 Distribuição de status dos pedidos
SELECT
    order_status,
    COUNT(*)                                    AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2) AS percentual
FROM olist.orders
GROUP BY order_status
ORDER BY quantidade DESC;

-- 5.2 Distribuição de scores de review
SELECT
    review_score,
    COUNT(*)                                              AS quantidade,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2)    AS percentual
FROM olist.order_reviews
GROUP BY review_score
ORDER BY review_score;

-- 5.3 Tipos de pagamento
SELECT
    payment_type,
    COUNT(*)                                              AS quantidade,
    ROUND(SUM(payment_value)::numeric, 2)                 AS valor_total,
    ROUND(AVG(payment_value)::numeric, 2)                 AS ticket_medio
FROM olist.order_payments
GROUP BY payment_type
ORDER BY quantidade DESC;

-- 5.4 Distribuição por estado (UFs válidas?)
SELECT
    customer_state,
    COUNT(*) AS clientes
FROM olist.customers
GROUP BY customer_state
ORDER BY clientes DESC;

-- 5.5 Categorias de produto (tem categorias nulas ou desconhecidas?)
SELECT
    COALESCE(product_category_name, '*** NULO ***') AS categoria,
    COUNT(*) AS produtos
FROM olist.products
GROUP BY product_category_name
ORDER BY produtos DESC
LIMIT 30;


-- =============================================================================
-- SEÇÃO 6 — ANÁLISE TEMPORAL
-- Objetivo: Entender o range das datas e detectar anomalias temporais
-- =============================================================================

-- 6.1 Range geral dos pedidos
SELECT
    MIN(order_purchase_timestamp::timestamp)        AS primeiro_pedido,
    MAX(order_purchase_timestamp::timestamp)        AS ultimo_pedido,
    MAX(order_purchase_timestamp::timestamp)
        - MIN(order_purchase_timestamp::timestamp)  AS periodo_total
FROM olist.orders;

-- 6.2 Volume de pedidos por mês (detecta sazonalidade e gaps)
SELECT
    DATE_TRUNC('month', order_purchase_timestamp::timestamp)    AS mes,
    COUNT(*)                                                    AS total_pedidos
FROM olist.orders
GROUP BY 1
ORDER BY 1;

-- 6.3 Anomalias de datas: aprovação ANTES da compra (impossível)
SELECT COUNT(*) AS aprovacao_antes_da_compra
FROM olist.orders
WHERE order_approved_at::timestamp < order_purchase_timestamp::timestamp;

-- 6.4 Anomalias: entrega ANTES do envio
SELECT COUNT(*) AS entrega_antes_do_envio
FROM olist.orders
WHERE order_delivered_customer_date::timestamp < order_delivered_carrier_date::timestamp;

-- 6.5 Anomalias: entrega ANTES da compra
SELECT COUNT(*) AS entrega_antes_da_compra
FROM olist.orders
WHERE order_delivered_customer_date::timestamp < order_purchase_timestamp::timestamp;

-- 6.6 Pedidos com tempo de entrega negativo ou absurdo (> 6 meses)
SELECT
    order_id,
    order_purchase_timestamp,
    order_delivered_customer_date,
    ROUND(
        EXTRACT(EPOCH FROM (
            order_delivered_customer_date::timestamp - order_purchase_timestamp::timestamp
        )) / 86400
    , 1) AS dias_para_entregar
FROM olist.orders
WHERE order_delivered_customer_date IS NOT NULL
  AND (
        order_delivered_customer_date::timestamp < order_purchase_timestamp::timestamp
     OR order_delivered_customer_date::timestamp > order_purchase_timestamp::timestamp + INTERVAL '180 days'
  )
ORDER BY dias_para_entregar;


-- =============================================================================
-- SEÇÃO 7 — ANÁLISE DE VALORES NUMÉRICOS
-- Objetivo: Detectar preços zerados, negativos ou absurdos
-- =============================================================================

-- 7.1 Estatísticas de preço e frete nos itens
SELECT
    ROUND(MIN(price)::numeric, 2)           AS preco_minimo,
    ROUND(MAX(price)::numeric, 2)           AS preco_maximo,
    ROUND(AVG(price)::numeric, 2)           AS preco_medio,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY price)::numeric, 2) AS mediana_preco,
    ROUND(MIN(freight_value)::numeric, 2)   AS frete_minimo,
    ROUND(MAX(freight_value)::numeric, 2)   AS frete_maximo,
    ROUND(AVG(freight_value)::numeric, 2)   AS frete_medio,
    COUNT(*) FILTER (WHERE price <= 0)      AS preco_zerado_ou_negativo,
    COUNT(*) FILTER (WHERE freight_value < 0) AS frete_negativo
FROM olist.order_items;

-- 7.2 Estatísticas de dimensões de produto
SELECT
    ROUND(MIN(product_weight_g)::numeric, 2)    AS peso_min,
    ROUND(MAX(product_weight_g)::numeric, 2)    AS peso_max,
    COUNT(*) FILTER (WHERE product_weight_g <= 0)   AS peso_invalido,
    COUNT(*) FILTER (WHERE product_length_cm <= 0
                        OR product_height_cm <= 0
                        OR product_width_cm <= 0)   AS dimensoes_invalidas
FROM olist.products;

-- 7.3 Pagamentos com valor zero
SELECT COUNT(*) AS pagamentos_valor_zero
FROM olist.order_payments
WHERE payment_value <= 0;


-- =============================================================================
-- SEÇÃO 8 — SUMÁRIO EXECUTIVO DE QUALIDADE
-- Objetivo: Visão consolidada para documentar no README
-- =============================================================================

WITH checks AS (
    SELECT 'Pedidos sem customer'           AS problema, COUNT(*) AS ocorrencias FROM olist.orders o LEFT JOIN olist.customers c ON o.customer_id = c.customer_id WHERE c.customer_id IS NULL
    UNION ALL
    SELECT 'Itens sem order',                             COUNT(*) FROM olist.order_items oi LEFT JOIN olist.orders o ON oi.order_id = o.order_id WHERE o.order_id IS NULL
    UNION ALL
    SELECT 'Itens sem produto',                           COUNT(*) FROM olist.order_items oi LEFT JOIN olist.products p ON oi.product_id = p.product_id WHERE p.product_id IS NULL
    UNION ALL
    SELECT 'Pedidos sem itens',                           COUNT(*) FROM olist.orders o LEFT JOIN olist.order_items oi ON o.order_id = oi.order_id WHERE oi.order_id IS NULL
    UNION ALL
    SELECT 'Pedidos sem pagamento',                       COUNT(*) FROM olist.orders o LEFT JOIN olist.order_payments op ON o.order_id = op.order_id WHERE op.order_id IS NULL
    UNION ALL
    SELECT 'Aprovação antes da compra',                   COUNT(*) FROM olist.orders WHERE order_approved_at::timestamp < order_purchase_timestamp::timestamp
    UNION ALL
    SELECT 'Entrega antes do envio',                      COUNT(*) FROM olist.orders WHERE order_delivered_customer_date::timestamp < order_delivered_carrier_date::timestamp
    UNION ALL
    SELECT 'Produtos sem categoria',                      COUNT(*) FROM olist.products WHERE product_category_name IS NULL
    UNION ALL
    SELECT 'Preços zerados ou negativos',                 COUNT(*) FROM olist.order_items WHERE price <= 0
)
SELECT
    problema,
    ocorrencias,
    CASE
        WHEN ocorrencias = 0 THEN '✅ OK'
        WHEN ocorrencias < 10 THEN '⚠️  BAIXO'
        WHEN ocorrencias < 100 THEN '🔶 MÉDIO'
        ELSE '🔴 ALTO'
    END AS severidade
FROM checks
ORDER BY ocorrencias DESC;
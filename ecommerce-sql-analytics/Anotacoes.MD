O que cada camada deve fazer
olist — Raw (Fonte da Verdade)
Dados exatamente como vieram do CSV. Nunca transformados, nunca deletados. É o seu "backup histórico" dentro do banco.

Tipos de dado simples (muito TEXT e VARCHAR)
Sem FKs forçadas por ora (dados reais têm inconsistências)
Ninguém consome daqui diretamente, exceto o pipeline

staging — Limpeza e Validação
Dados limpos, tipados corretamente e auditados. É aqui que você trata NULLs, duplicatas, formatos de data, encoding etc.

Prefixo stg_ nas tabelas (ex: stg_orders)
Adiciona colunas de controle: loaded_at, is_valid, row_hash
Regras de qualidade aplicadas aqui

warehouse — Modelagem Dimensional
Modelo Star Schema ou Snowflake pronto para análise. Tabelas Fato e Dimensão.

Prefixo dim_ e fct_ (ex: dim_customers, fct_orders)
Chaves surrogate (SERIAL ou UUID) em vez das chaves naturais
Granularidade definida e documentada

analytics — Camada de Consumo
Views, Materialized Views e tabelas agregadas para consumo final por ferramentas de BI (Metabase, Power BI, etc.) ou stakeholders.

Prefixo rpt_ (report) ou mart_ (ex: mart_rfm, rpt_revenue_by_state)
Nunca tem lógica pesada — apenas lê do warehouse;
Nomes de colunas em português se o time de negócio preferir

Aprendi sobre a função FILTER que é muito útil para ser usada em conjunto com função de agregação COUNT. Por exemplo, quero contar o numero de nulos da coluna Cliente, o código ficaria:
COUNT(*) FILTER (WHERE xxx IS NULL)

Também aprendi sobre o DISDINCT que seleciona os valores únicos de uma coluna.

Para o calculo de probabilidade aprendi essa seguinte query:
ROUND(COUNT(*) * 100.0/ SUM(COUNT(*)) OVER(), 2)
Sem o OVER(function Windows) realizaríamos a contagem de cada linha individualmente, com o OVER, somamos tudo e assim teremos o calculo real. Vale destacar que deve ser aninhado com um GROUP BY

Outro ponto de destaque, é o tratamento temporal, fazer pergunta sobre anomalias de tempo como entrega antes do envio, tempo de entrega absurdo e etc.

Na segunda fase do staging, iniciamos o processo de criar novas tabelas com os dados tratados. Nessa nova tabela, adicionamos informações novas como atributos sobre autidoria e KPIs relacionado a área de negócio em que estamos trabalhando.

Na questão dos insert usamos CTEs, no qual, cria sub-consultas mais organizadas e legíveis e a partir dos resultados delas, usamos como insert na tabela.
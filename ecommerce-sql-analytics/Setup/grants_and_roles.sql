CREATE ROLE role_raw_reader;
CREATE ROLE role_analyst;
CREATE ROLE role_engineer;

-- RAW - leitura apenas para o engeinheiro
GRANT USAGE ON SCHEMA olist TO role_engineer;
GRANT SELECT ON ALL TABLES IN SCHEMA olist TO role_engineer;
-- STAGING - leitura para analista e engenheiro
GRANT USAGE ON SCHEMA staging  TO role_engineer;
GRANT SELECT ON ALL TABLES IN SCHEMA staging  TO role_engineer;

--Warehouse: analistas e engenheiros leem
GRANT USAGE ON SCHEMA warehouse TO role_analyst, role_engineer;
GRANT SELECT ON ALL TABLES IN SCHEMA warehouse TO role_analyst, role_engineer;

-- Analytics: todos os roles consomem
GRANT USAGE ON SCHEMA analytics TO role_analyst, role_engineer;
GRANT SELECT ON ALL TABLES IN SCHEMA analytics TO role_analyst, role_engineer;

-- Garante que todos os novos objetos criados nas schemas tenham as permissões de leitura para os roles
ALTER DEFAULT PRIVILEGES IN SCHEMA analytics
    GRANT SELECT ON TABLES TO role_analyst;
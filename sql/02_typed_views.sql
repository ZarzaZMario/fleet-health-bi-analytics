-- =====================================================================
-- 02_typed_views.sql  |  Fleet Health & Collections BI  |  Vistas "limpias" con tipos correctos
-- =====================================================================
-- Requiere haber corrido antes 01_load_raw.sql (tablas crudas en el esquema fleet).
-- Las tablas crudas NO se modifican: estas vistas solo leen y convierten.
--
-- REGLAS QUE APLICAMOS EN TODAS LAS VISTAS (aprenderlas = entender el análisis):
--   1) NULLIF(TRIM(col), '')  -> quita espacios y convierte el texto vacío en NULL.
--      (En el CSV el campo vacío queda como '', no como NULL; ej. category vacía = 5,201 vehículos).
--   2) Fechas: se convierten a timestamp/date. Las que terminan en "Z" están en UTC y se
--      restan 6 horas para dejar todo en hora local de México (wall time).
--   3) Años imposibles (año < 2000, ej. 0002-02-07, o formatos raros como +12025) -> NULL.
--   4) Números: dpd -> entero, due_balance y km -> numeric.
--   5) true/false en texto -> boolean.
-- =====================================================================

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- 1) fleet.v_stock_vehicles : maestro de vehículos, 1 fila por stock_vehicles_id
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS fleet.v_stock_vehicles;
CREATE VIEW fleet.v_stock_vehicles AS
SELECT
    stock_vehicles_id,
    vin,
    contract_number,

    -- Etiquetas de texto: sin espacios sobrantes (ej. 'MG3 ' -> 'MG3', '2025 ' -> '2025')
    NULLIF(TRIM(brand), '')                  AS brand,
    NULLIF(TRIM(model), '')                  AS model,
    NULLIF(TRIM(year), '')::INT              AS year,
    NULLIF(TRIM(version), '')                AS version,
    NULLIF(TRIM(owner), '')                  AS owner,

    -- Estatus operativo. category vacía = vehículo sin estatus especial (supuesto: "activo")
    NULLIF(TRIM(category), '')               AS category,
    NULLIF(TRIM(sub_category), '')           AS sub_category,
    (NULLIF(TRIM(status), ''))::BOOLEAN      AS status_flag,      -- OJO: es true/false, NO un estatus operativo
    NULLIF(TRIM(physical_status), '')        AS physical_status,  -- poco confiable
    NULLIF(TRIM(vehicle_state), '')          AS city_code,        -- código de ciudad: cdmx, mty, gdl, tij...

    -- step viene como JSON, ej. {"stepName":"Entregado","stepNumber":5}
    NULLIF(TRIM(step::json ->> 'stepName'), '')                 AS step_name_raw,   -- tal cual viene
    CASE WHEN TRIM(step::json ->> 'stepName') = 'Entergado'     -- corrige el error de dedo
         THEN 'Entregado' ELSE NULLIF(TRIM(step::json ->> 'stepName'), '') END AS step_name,
    (step::json ->> 'stepNumber')::INT                          AS step_number,

    -- Banderas true/false
    (NULLIF(TRIM(gps_installed), ''))::BOOLEAN   AS gps_installed,
    (NULLIF(TRIM(is_electric), ''))::BOOLEAN     AS is_electric,
    NULLIF(TRIM(km), '')::NUMERIC                AS km,

    -- Fechas
    NULLIF(TRIM(created_at), '')::TIMESTAMP      AS created_at,
    CASE WHEN updated_at LIKE '%Z'               -- UTC -> hora local (-6 h)
         THEN REPLACE(updated_at, 'Z', '')::TIMESTAMP - INTERVAL '6 hours'
         ELSE NULLIF(TRIM(updated_at), '')::TIMESTAMP END AS updated_at,
    NULLIF(TRIM(reception_date), '')::DATE       AS reception_date,

    -- delivered_date es un arreglo JSON, ej. ["2025-02-14T16:13","2025-03-01"]
    -- primera entrega = elemento 0; última = el último elemento. Año < 2000 -> NULL.
    CASE WHEN json_array_length(delivered_date::json) > 0
         THEN CASE WHEN EXTRACT(YEAR FROM (delivered_date::json ->> 0)::TIMESTAMP) >= 2000
                   THEN (delivered_date::json ->> 0)::TIMESTAMP END
         END                                                     AS first_delivered_date,
    CASE WHEN json_array_length(delivered_date::json) > 0
         THEN CASE WHEN EXTRACT(YEAR FROM (delivered_date::json ->> (json_array_length(delivered_date::json) - 1))::TIMESTAMP) >= 2000
                   THEN (delivered_date::json ->> (json_array_length(delivered_date::json) - 1))::TIMESTAMP END
         END                                                     AS last_delivered_date,
    COALESCE(json_array_length(delivered_date::json), 0)         AS n_delivered_dates
FROM fleet.stock_vehicles;

-- ---------------------------------------------------------------------
-- 2) fleet.v_vehicle_status_histories : historial de cambios de categoría
-- ---------------------------------------------------------------------
-- Regla de fechas: se toman los primeros 23 caracteres (AAAA-MM-DDTHH:MI:SS.mmm) = hora local;
-- si el año es < 2000 (ej. 0002-02-07 con zona -06:36:36) o el texto es raro (+12025...) -> NULL.
DROP VIEW IF EXISTS fleet.v_vehicle_status_histories;
CREATE VIEW fleet.v_vehicle_status_histories AS
SELECT
    stock_vehicle_status_histories_id,
    stock_vehicle_id            AS stock_vehicles_id,
    NULLIF(TRIM(category), '')          AS category,           -- vacía = regresó a activo
    NULLIF(TRIM(sub_category), '')      AS sub_category,
    NULLIF(TRIM(previous_category), '') AS previous_category,
    NULLIF(TRIM(previous_sub_category), '') AS previous_sub_category,
    NULLIF(TRIM(previous_status), '')   AS previous_status,    -- 'active' / 'inactive'
    (NULLIF(TRIM(status), ''))::BOOLEAN AS status_flag,
    NULLIF(TRIM(step), '')              AS step,
    (NULLIF(TRIM(is_canceled), ''))::BOOLEAN  AS is_canceled,
    (NULLIF(TRIM(is_completed), ''))::BOOLEAN AS is_completed,
    CASE WHEN created_at ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
         THEN SUBSTRING(created_at, 1, 23)::TIMESTAMP END AS created_at,
    CASE WHEN date_in ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
         THEN CASE WHEN SUBSTRING(date_in, 1, 4)::INT >= 2000 THEN SUBSTRING(date_in, 1, 23)::TIMESTAMP END
         END                                              AS date_in,   -- años malos (0002, +12025) -> NULL
    CASE WHEN date_out ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
         THEN CASE WHEN SUBSTRING(date_out, 1, 4)::INT >= 2000 THEN SUBSTRING(date_out, 1, 23)::TIMESTAMP END
         END                                              AS date_out,
    CASE WHEN canceled_at ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
         THEN SUBSTRING(canceled_at, 1, 23)::TIMESTAMP END AS canceled_at,
    CASE WHEN date_in IS NULL THEN FALSE                  -- sin fecha: no cuenta como "inválida"
         WHEN date_in ~ '^\d{4}-\d{2}-\d{2}T' THEN SUBSTRING(date_in, 1, 4)::INT < 2000
         ELSE TRUE END                                    AS date_in_invalid  -- TRUE = traía fecha pero con año malo
FROM fleet.vehicle_status_histories;

-- ---------------------------------------------------------------------
-- 3) fleet.v_stock_update_history : bitácora de eventos
-- ---------------------------------------------------------------------
-- Ojo: history_id se repite 426 veces (mismo evento copiado con otro VIN/contrato). Para quitar
-- repetidos usa: SELECT DISTINCT ON (history_id) * FROM fleet.v_stock_update_history ORDER BY history_id, event_time;
DROP VIEW IF EXISTS fleet.v_stock_update_history;
CREATE VIEW fleet.v_stock_update_history AS
SELECT
    history_id,
    stock_vehicles_id,
    contract_number,
    vin,
    NULLIF(TRIM(step), '')        AS step,               -- tipo de evento (ej. CONDUCTOR ASIGNADO, GPS instalado)
    CASE WHEN "time" LIKE '%Z'                            -- UTC -> hora local (-6 h)
         THEN REPLACE("time", 'Z', '')::TIMESTAMP - INTERVAL '6 hours'
         ELSE "time"::TIMESTAMP END AS event_time,       -- acepta también '2024-11-1T15:52:07.342'
    user_id,
    NULLIF(TRIM(description), '') AS description
FROM fleet.stock_update_history;

-- ---------------------------------------------------------------------
-- 4) fleet.v_collections_daily : cobranza, una foto por día y vehículo
-- ---------------------------------------------------------------------
-- ADVERTENCIA: last_payment_received_date es un valor único por vehículo (el de la última extracción);
-- en días pasados queda "en el futuro". Úsalo solo con business_date = 2026-08-12.
DROP VIEW IF EXISTS fleet.v_collections_daily;
CREATE VIEW fleet.v_collections_daily AS
SELECT
    business_date::DATE                           AS business_date,
    stock_vehicles_id,
    contract_number,
    vin,
    dpd::INT                                       AS dpd,              -- días de atraso
    due_balance::NUMERIC                           AS due_balance,      -- saldo vencido (MXN)
    NULLIF(TRIM(last_payment_received_date), '')::DATE AS last_payment_received_date,
    CASE WHEN dpd::INT = 0 THEN '0'
         WHEN dpd::INT <= 7 THEN '1-7'
         WHEN dpd::INT <= 15 THEN '8-15'
         WHEN dpd::INT <= 30 THEN '16-30'
         WHEN dpd::INT <= 60 THEN '31-60'
         WHEN dpd::INT <= 90 THEN '61-90'
         ELSE '90+' END                            AS dpd_bucket
FROM fleet.collections_daily;

-- ---------------------------------------------------------------------
-- VERIFICACIÓN: conteos esperados (si no coinciden, avísale al doc)
-- ---------------------------------------------------------------------
SELECT 'v_stock_vehicles' AS vista, COUNT(*) AS filas, 7554 AS esperadas FROM fleet.v_stock_vehicles
UNION ALL SELECT 'v_vehicle_status_histories', COUNT(*), 9880 FROM fleet.v_vehicle_status_histories
UNION ALL SELECT 'v_stock_update_history', COUNT(*), 187982 FROM fleet.v_stock_update_history
UNION ALL SELECT 'v_collections_daily', COUNT(*), 656581 FROM fleet.v_collections_daily;

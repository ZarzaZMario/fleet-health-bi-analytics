
-- =====================================================================
-- 04_build_model.sql  |  Fleet Health & Collections BI  |  Modelo semántico limpio para Power BI (DuckDB)
-- =====================================================================
-- Salida  : esquema "model" en la misma base
-- Fecha de corte (as-of) de los datos: 2026-08-12 (última fecha en las 4 fuentes)
--
-- ÍNDICE DE TABLAS (todas se exportan a CSV):
--   dim_city, dim_category_map, dim_date, dim_vehicle,
--   fact_vehicle_events, fact_status_history,
--   fact_collections_daily, fact_collections_latest,
--   kpi_monthly, early_warning
--
-- SUPUESTOS CLAVE (explícalos en la presentación):
--   S1) category vacía (NULL) = vehículo "activo" (sin estatus especial).
--   S2) fleet_status_group: ver tabla dim_category_map (abajo).
--   S3) % Improductiva = (Idle + Workshop + Withdrawn) / total de vehículos del maestro.
--   S4) "Días a listo" = fecha de recepción -> primer evento CONDUCTOR ASIGNADO (se descartan negativos).
--   S5) Los nombres de ciudad se infieren de los códigos (no vienen en los datos).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) Vistas tipadas sobre las tablas crudas (sv = maestro, hv = historial de estatus, uv = bitácora, cv = cobranza)
-- ---------------------------------------------------------------------

-- ===== 0. TYPED VIEWS (clean layer used by all later queries) =====
-- Raw tables are all VARCHAR (literal 'null' and empty strings were loaded as NULL).
-- Timestamps are normalised to naive America/Mexico_City wall-clock time. Values ending in 'Z' are UTC and shifted -6h.
CREATE OR REPLACE VIEW sv AS
SELECT s.*,
  TRY_CAST(created_at AS TIMESTAMP) AS created_ts,
  CASE WHEN updated_at LIKE '%Z' THEN TRY_CAST(REPLACE(updated_at,'Z','') AS TIMESTAMP) - INTERVAL 6 HOUR ELSE TRY_CAST(updated_at AS TIMESTAMP) END AS updated_ts,
  TRY_CAST(reception_date AS DATE) AS reception_d,
  TRY_CAST(readmission_date AS TIMESTAMP) AS readmission_ts,
  json_extract_string(step,'$.stepName') AS step_name,
  TRY_CAST(json_extract_string(step,'$.stepNumber') AS INT) AS step_num,
  TRY_CAST(delivered_date AS VARCHAR[]) AS delivered_list,
  COALESCE(json_array_length(delivered_date),0)::INT AS n_delivered,
  TRY_CAST(json_extract_string(delivered_date,'$[0]') AS TIMESTAMP) AS delivered_first,
  TRY_CAST(json_extract_string(delivered_date,'$[' || (json_array_length(delivered_date)::INT-1) || ']') AS TIMESTAMP) AS delivered_last
FROM stock_vehicles s;

CREATE OR REPLACE VIEW hv AS
SELECT h.*,
  TRY_CAST(SUBSTR(created_at,1,23) AS TIMESTAMP) AS created_ts,
  TRY_CAST(SUBSTR(date_in,1,23) AS TIMESTAMP) AS date_in_ts,
  TRY_CAST(SUBSTR(date_out,1,23) AS TIMESTAMP) AS date_out_ts
FROM vehicle_status_histories h;

CREATE OR REPLACE VIEW uv AS
SELECT u.*,
  CASE WHEN time LIKE '%Z' THEN TRY_CAST(REPLACE(time,'Z','') AS TIMESTAMP) - INTERVAL 6 HOUR ELSE TRY_CAST(time AS TIMESTAMP) END AS time_ts
FROM stock_update_history u;

CREATE OR REPLACE VIEW cv AS
SELECT c.business_date::DATE AS bdate, c.contract_number, c.vin, c.stock_vehicles_id,
  TRY_CAST(dpd AS INT) AS dpd, TRY_CAST(due_balance AS DOUBLE) AS due_balance,
  TRY_CAST(last_payment_received_date AS DATE) AS last_pay_d
FROM collections_daily c;

-- Per-vehicle event milestones from the audit log (event-level -> vehicle-level)
CREATE OR REPLACE VIEW ev AS
SELECT stock_vehicles_id AS id,
 MIN(time_ts) FILTER (WHERE step='CONDUCTOR ASIGNADO') AS asg_first,
 MAX(time_ts) FILTER (WHERE step='CONDUCTOR ASIGNADO') AS asg_last,
 COUNT(*) FILTER (WHERE step='CONDUCTOR ASIGNADO') AS n_asg,
 MIN(time_ts) FILTER (WHERE step='VEHICULO ENTREGADO') AS ent_first,
 COUNT(*) FILTER (WHERE step='VEHICULO ENTREGADO') AS n_ent,
 MIN(time_ts) FILTER (WHERE step='GPS instalado') AS gps_first,
 COUNT(*) FILTER (WHERE step='GPS instalado') AS n_gps,
 MIN(time_ts) FILTER (WHERE step='VEHICULO CREADO') AS created_ev,
 MIN(time_ts) FILTER (WHERE lower(step)='vehiculo enviado a stock') AS stock_first
FROM uv GROUP BY 1;

CREATE SCHEMA IF NOT EXISTS model;

-- ---------------------------------------------------------------------
-- A) Tablas pequeñas de catálogo
-- ---------------------------------------------------------------------
-- A1) Ciudades: código del dato -> nombre legible (SUPUESTO S5; el código "pbe" lo leímos como Puebla)
CREATE OR REPLACE TABLE model.dim_city AS
SELECT * FROM (VALUES
  ('cdmx','Ciudad de México'),('mty','Monterrey'),('tij','Tijuana'),('gdl','Guadalajara'),
  ('pbe','Puebla'),('qro','Querétaro'),('sal','Saltillo'),('mxli','Mexicali'),
  ('mer','Mérida'),('ptv','Puerto Vallarta'),('torr','Torreón'),('leo','León'),
  ('her','Hermosillo'),('ags','Aguascalientes'),('chi','Chihuahua'),('slp','San Luis Potosí')
) t(city_code, city_name);

-- A2) Mapeo de categorías: categoría original -> categoría estándar -> grupo de flota
-- Productive = genera ingreso | Idle = parado en inventario | Workshop = en taller
-- Withdrawn = dado de baja | Sold = vendido (desflote) | Legal / Insurance = proceso legal / seguro
-- Other = gestorías (trámites) y cobranza ("collection")
CREATE OR REPLACE TABLE model.dim_category_map AS
SELECT * FROM (VALUES
  ('<NULL>'        ,'active'        ,'Productive', 0, 'Sin estatus especial: se asume vehículo activo (S1)'),
  ('assigned'      ,'assigned'      ,'Productive', 0, 'Contrato generado / asignado'),
  ('stock'         ,'in_stock'      ,'Idle'      , 1, 'En inventario, listo para asignar'),
  ('in-preparation','in_preparation','Idle'      , 1, 'En preparación (recibido/facturado)'),
  ('revision'      ,'in_review'     ,'Idle'      , 1, 'En revisión'),
  ('workshop'      ,'in_maintenance','Workshop'  , 1, 'Taller (mecánico, eléctrico, estético, correctivo)'),
  ('withdrawn'     ,'withdrawn'     ,'Withdrawn' , 1, 'Dado de baja (pérdida total completada)'),
  ('sold'          ,'sold'          ,'Sold'      , 0, 'Vendido / desflote'),
  ('legal'         ,'legal'         ,'Legal'     , 0, 'Proceso legal (denuncia, corralón, MP, etc.)'),
  ('insurance'     ,'insurance'     ,'Insurance' , 0, 'Aseguradora (reparación, valuación, pérdida total)'),
  ('gestorias'     ,'gestorias'     ,'Other'     , 0, 'Gestorías / trámites'),
  ('collection'    ,'collection'    ,'Other'     , 0, 'Cobranza (in-recovery)'),
  ('adendum'       ,'adendum'       ,'Other'     , 0, 'Adendum (solo aparece en el historial de estatus)')
) t(category_raw, category_clean, fleet_status_group, counts_as_unproductive, descripcion);
-- (counts_as_unproductive = 1 solo para Idle, Workshop y Withdrawn: así se define el KPI estricto, S3)


-- A3) Calendario del 2023-08-01 al 2026-08-31
CREATE OR REPLACE TABLE model.dim_date AS
SELECT
  strftime(d,'%Y%m%d')::INT AS date_key,
  d AS date,
  year(d) AS year,
  month(d) AS month_num,
  CASE month(d) WHEN 1 THEN 'Enero' WHEN 2 THEN 'Febrero' WHEN 3 THEN 'Marzo' WHEN 4 THEN 'Abril' WHEN 5 THEN 'Mayo' WHEN 6 THEN 'Junio'
    WHEN 7 THEN 'Julio' WHEN 8 THEN 'Agosto' WHEN 9 THEN 'Septiembre' WHEN 10 THEN 'Octubre' WHEN 11 THEN 'Noviembre' ELSE 'Diciembre' END AS month_name,
  strftime(d,'%Y-%m') AS year_month,
  date_trunc('month', d)::DATE AS month_start,
  'T' || quarter(d) AS quarter,
  date_trunc('week', d)::DATE AS week_start_monday,
  isodow(d) AS day_of_week_iso,          -- 1 = lunes ... 7 = domingo
  (isodow(d) >= 6)::INT AS is_weekend,
  (d <= DATE '2026-08-12')::INT AS is_on_or_before_cutoff
FROM (SELECT UNNEST(generate_series(DATE '2023-08-01', DATE '2026-08-31', INTERVAL 1 DAY))::DATE AS d);

-- ---------------------------------------------------------------------
-- B) fact_vehicle_events : bitácora normalizada y SIN repetidos
-- ---------------------------------------------------------------------
-- Pasos: (1) normalizar el tipo de evento (mayúsculas, sin acentos, sin "}" ni ":" finales, ESPERO->ESPERA);
-- (2) clasificar en event_group; (3) state_group_after = grupo de flota al que pasa el vehículo con ese evento
-- (sirve para reconstruir el estado de cualquier mes); (4) quitar los history_id repetidos conservando la copia
-- cuyo VIN coincide con el del maestro. Las 44 filas sin history_id (ACTUALIZACIÓN MASIVA) se conservan todas.
CREATE OR REPLACE TABLE model.fact_vehicle_events AS
WITH base AS (
  SELECT u.*, ROW_NUMBER() OVER () AS rid,
         s.vin AS master_vin, s.contract_number AS master_contract,
         COALESCE(NULLIF(strip_accents(upper(trim(regexp_replace(COALESCE(u.step,'SIN TIPO'), '[}:.\s]+$', '')))), ''), 'SIN TIPO') AS t0
  FROM uv u JOIN sv s USING (stock_vehicles_id)
), norm AS (
  SELECT *,
    CASE WHEN t0 LIKE 'CAMBIO DE AUTO%' THEN 'CAMBIO DE AUTO'
         WHEN t0 LIKE 'VEHICULO INTERCAMBIADO%' OR t0 LIKE 'INTERCAMBIO DE VEHICULO%' THEN 'INTERCAMBIO DE VEHICULO'
         ELSE replace(t0, 'ESPERO DE SEGURO', 'ESPERA DE SEGURO') END AS event_type_clean
  FROM base
), dedup AS (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY COALESCE(history_id, 'NOHID-' || rid)
                               ORDER BY (vin = master_vin) DESC, time_ts, rid) AS rn_dup
  FROM norm
)
SELECT
  COALESCE(history_id, 'NOHID-' || rid) AS event_id,
  stock_vehicles_id,
  step AS event_type_raw,
  event_type_clean,
  CASE
    WHEN event_type_clean IN ('VEHICULO CREADO') THEN 'Creacion'
    WHEN event_type_clean IN ('CONDUCTOR ASIGNADO','VEHICULO REGRESADO A ASIGNADO','CONDUCTOR ACTUALIZADO') THEN 'Asignacion'
    WHEN event_type_clean IN ('VEHICULO ENTREGADO','IMAGENES DE ENTREGA ACTUALIZADAS','ENTREGADO') THEN 'Entrega'
    WHEN event_type_clean IN ('GPS INSTALADO','GPS') THEN 'GPS'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A SERVICIO','VEHICULO ENVIADO A TALLER','VEHICULO ENVIADO A REVISION','REVISION FINALIZADA') THEN 'Taller'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A STOCK','VEHICULO REINGRESADO A STOCK','VEHICULO REGRESADO A LISTO','VEHICULO LISTO','SOLICITUD DE REINGRESO','VEHICULO ENVIADO PARA PREPARACION') THEN 'Inventario'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A PROCESO LEGAL') THEN 'Legal'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A ESPERA DE SEGURO') THEN 'Seguro'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A PROCESO GESTORIAS') THEN 'Gestorias'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A VENDIDO','VEHICULO DADO DE BAJA','ACTUALIZACION DE ESTATUS - DESFLOTE','VEHICULO ENVIADO A ENTREGADO') THEN 'Venta_Baja'
    WHEN event_type_clean IN ('VEHICULO REGRESADO A ACTIVO','CANCELACION DE ESTATUS, VEHICULO REGRESADO A ACTIVO') THEN 'Regreso_Activo'
    WHEN event_type_clean LIKE 'CONTRATO%' OR event_type_clean LIKE 'DOCUMENTOS FIRMADOS%' OR event_type_clean LIKE 'ADENDUM%' OR event_type_clean = 'VEHICULO ENVIADO A ADENDUM' THEN 'Contrato'
    WHEN event_type_clean IN ('DOCUMENTACION','DOCUMENTO FIRMADO DEL CONDUCTOR ACTUALIZADO','OTHERS-UPLOAD') OR event_type_clean LIKE '%-UPLOAD' OR event_type_clean LIKE '%-UPDATE' THEN 'Documentos'
    ELSE 'Otros' END AS event_group,
  -- Grupo de flota al que pasa el vehículo con este evento (NULL = el evento no cambia el estado)
  CASE
    WHEN event_type_clean IN ('VEHICULO CREADO','VEHICULO ENVIADO A STOCK','VEHICULO REINGRESADO A STOCK','VEHICULO REGRESADO A LISTO','VEHICULO ENVIADO A REVISION','VEHICULO ENVIADO PARA PREPARACION') THEN 'Idle'
    WHEN event_type_clean IN ('CONDUCTOR ASIGNADO','VEHICULO REGRESADO A ASIGNADO','VEHICULO ENTREGADO','VEHICULO REGRESADO A ACTIVO','CANCELACION DE ESTATUS, VEHICULO REGRESADO A ACTIVO') THEN 'Productive'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A SERVICIO','VEHICULO ENVIADO A TALLER') THEN 'Workshop'
    WHEN event_type_clean = 'VEHICULO ENVIADO A PROCESO LEGAL' THEN 'Legal'
    WHEN event_type_clean = 'VEHICULO ENVIADO A ESPERA DE SEGURO' THEN 'Insurance'
    WHEN event_type_clean IN ('VEHICULO ENVIADO A PROCESO GESTORIAS','VEHICULO ENVIADO A ADENDUM') THEN 'Other'
    WHEN event_type_clean = 'VEHICULO ENVIADO A VENDIDO' THEN 'Sold'
    WHEN event_type_clean = 'VEHICULO DADO DE BAJA' THEN 'Withdrawn'
    END AS state_group_after,
  time_ts AS event_ts,
  time_ts::DATE AS event_date,
  user_id,
  (vin = master_vin)::INT AS vin_matches_master,
  rid
FROM dedup WHERE rn_dup = 1;

-- ---------------------------------------------------------------------
-- C) fact_status_history : historial de estatus con episodios y duraciones
-- ---------------------------------------------------------------------
-- Idea: por vehículo se ordenan las filas NO canceladas por created_at (la única fecha completa;
-- date_in es NULL en 2,133 filas y trae años malos). Filas seguidas con la misma categoría forman un
-- "episodio"; el episodio termina en el created_at de la siguiente fila (categoría distinta o regreso a activo).
-- Si no hay fila siguiente el episodio sigue ABIERTO a la fecha de corte.
CREATE OR REPLACE TABLE model.fact_status_history AS
WITH h AS (
  SELECT stock_vehicle_status_histories_id AS history_id, stock_vehicle_id AS stock_vehicles_id,
         category, sub_category, previous_category, status, step,
         (is_canceled = 'true') AS is_canceled, (is_completed = 'true') AS is_completed,
         created_ts,
         CASE WHEN year(date_in_ts) >= 2000 THEN date_in_ts END AS date_in_valid,
         CASE WHEN year(date_out_ts) >= 2000 THEN date_out_ts END AS date_out_valid,
         (date_in IS NOT NULL AND (date_in_ts IS NULL OR year(date_in_ts) < 2000))::INT AS dq_date_in_invalid,
         ROW_NUMBER() OVER (PARTITION BY stock_vehicle_id ORDER BY created_ts, stock_vehicle_status_histories_id) AS seq_all
  FROM hv
), tl AS (   -- línea de tiempo sin filas canceladas
  SELECT *,
    ROW_NUMBER() OVER (PARTITION BY stock_vehicles_id ORDER BY created_ts, history_id) AS seq,
    LEAD(created_ts) OVER (PARTITION BY stock_vehicles_id ORDER BY created_ts, history_id) AS next_created
  FROM h WHERE NOT is_canceled
), tl2 AS (
  SELECT *, LAG(category) OVER (PARTITION BY stock_vehicles_id ORDER BY seq) AS prev_cat FROM tl
), isl AS (   -- cada vez que cambia la categoría empieza una "isla" nueva (episodio)
  SELECT *,
    SUM(CASE WHEN category IS NOT NULL AND category IS NOT DISTINCT FROM prev_cat THEN 0 ELSE 1 END)
      OVER (PARTITION BY stock_vehicles_id ORDER BY seq) AS island
  FROM tl2
), ep AS (
  SELECT stock_vehicles_id, island, MIN(created_ts) AS episode_start_ts,
         arg_max(next_created, seq) AS episode_end_ts, MIN(seq) AS first_seq
  FROM isl WHERE category IS NOT NULL GROUP BY 1,2
)
SELECT
  h.history_id, h.stock_vehicles_id, h.seq_all AS seq_in_vehicle,
  CASE WHEN h.is_canceled THEN 'canceled' WHEN h.category IS NULL THEN 'exit_to_active' ELSE 'enter' END AS row_type,
  h.category AS category_raw, cm.category_clean AS category_clean, cm.fleet_status_group AS fleet_status_group,
  h.sub_category, COALESCE(pm.category_clean, h.previous_category) AS previous_category_clean,
  (h.status = 'true')::INT AS status_flag, h.step, h.is_canceled::INT AS is_canceled, h.is_completed::INT AS is_completed,
  h.created_ts AS created_at, h.date_in_valid, h.date_out_valid, h.dq_date_in_invalid,
  CASE WHEN e.island IS NOT NULL THEN h.stock_vehicles_id || '-' || e.island END AS episode_id,
  e.episode_start_ts, e.episode_end_ts,
  CASE WHEN e.island IS NULL THEN NULL WHEN e.episode_end_ts IS NULL THEN 'open' ELSE 'closed' END AS episode_status,
  CASE WHEN e.episode_end_ts IS NOT NULL THEN round(date_diff('minute', e.episode_start_ts, e.episode_end_ts) / 1440.0, 1) END AS episode_days,
  CASE WHEN e.island IS NOT NULL AND e.episode_end_ts IS NULL THEN date_diff('day', e.episode_start_ts::DATE, DATE '2026-08-12') END AS days_open_asof,
  (e.island IS NOT NULL AND i.seq = e.first_seq)::INT AS is_first_row_of_episode,
  (e.island IS NOT NULL AND e.episode_end_ts IS NULL AND h.category IS NOT DISTINCT FROM s.category)::INT AS is_current_in_master
FROM h
LEFT JOIN isl i ON i.history_id = h.history_id
LEFT JOIN ep e ON e.stock_vehicles_id = i.stock_vehicles_id AND e.island = i.island AND i.category IS NOT NULL
LEFT JOIN model.dim_category_map cm ON cm.category_raw = COALESCE(h.category,'<NULL>')
LEFT JOIN model.dim_category_map pm ON pm.category_raw = COALESCE(h.previous_category,'<NULL>')
LEFT JOIN sv s ON s.stock_vehicles_id = h.stock_vehicles_id;


-- ---------------------------------------------------------------------
-- D) dim_vehicle : 1 fila por vehículo (7,554)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE model._dim_vehicle0 AS
WITH ev AS (   -- hitos por vehículo tomados de la bitácora limpia
  SELECT stock_vehicles_id,
    MIN(event_ts) FILTER (WHERE event_type_clean = 'CONDUCTOR ASIGNADO') AS first_driver_assigned_ts,
    COUNT(*)      FILTER (WHERE event_type_clean = 'CONDUCTOR ASIGNADO') AS n_asg,
    MIN(event_ts) FILTER (WHERE event_type_clean = 'GPS INSTALADO')      AS first_gps_installed_ts,
    COUNT(*)      FILTER (WHERE event_type_clean = 'GPS INSTALADO')      AS n_gps,
    COUNT(*)      FILTER (WHERE event_type_clean = 'VEHICULO ENTREGADO') AS n_ent,
    arg_max(state_group_after, (event_ts, rid)) FILTER (WHERE state_group_after IS NOT NULL) AS last_state_group
  FROM model.fact_vehicle_events GROUP BY 1
), rawf AS (  -- banderas calculadas sobre la bitácora CRUDA (antes de quitar repetidos)
  SELECT u.stock_vehicles_id, MAX((u.vin <> s2.vin)::INT) AS has_other_vin_events,
         COUNT(*) FILTER (WHERE u.step = 'VEHICULO CREADO') AS n_created_events
  FROM uv u JOIN sv s2 USING (stock_vehicles_id) GROUP BY 1
), st AS (     -- fecha del ÚLTIMO evento que cambia el estado
  SELECT stock_vehicles_id, arg_max(event_ts, (event_ts, rid)) AS last_state_ts
  FROM model.fact_vehicle_events WHERE state_group_after IS NOT NULL GROUP BY 1
), lh AS (     -- última fila del historial (para detectar conflicto con el maestro)
  SELECT stock_vehicle_id AS id, arg_max(category, created_ts) AS last_hist_category FROM hv GROUP BY 1
), hopen AS (  -- episodio abierto del historial que coincide con la categoría actual del maestro
  SELECT stock_vehicles_id, MIN(episode_start_ts) AS hist_start_ts
  FROM model.fact_status_history WHERE is_current_in_master = 1 AND is_first_row_of_episode = 1 GROUP BY 1
), d AS (
  SELECT
    s.stock_vehicles_id, s.vin, s.contract_number,
    s.brand, trim(s.model) AS model, TRY_CAST(trim(s.year) AS INT) AS year,
    s.vehicle_state AS city_code, c.city_name,
    (s.is_electric = 'true')::INT AS is_electric,
    (s.gps_installed = 'true')::INT AS gps_installed,
    s.reception_d AS reception_date,
    s.created_ts AS created_at,
    CASE WHEN year(s.delivered_first) >= 2000 THEN s.delivered_first::DATE END AS first_delivered_date,
    s.n_delivered AS n_delivered_dates,
    e.first_driver_assigned_ts, e.first_gps_installed_ts,
    s.category AS category_raw, s.sub_category,
    cm.category_clean, cm.fleet_status_group,
    (s.status = 'true')::INT AS status_flag,
    CASE WHEN s.step_name = 'Entergado' THEN 'Entregado' ELSE s.step_name END AS step_name_clean,
    s.physical_status,
    -- Días a listo: recepción -> primer conductor asignado (solo si >= 0) (S4)
    CASE WHEN e.first_driver_assigned_ts IS NOT NULL AND s.reception_d IS NOT NULL
          AND date_diff('day', s.reception_d, e.first_driver_assigned_ts::DATE) >= 0
         THEN date_diff('day', s.reception_d, e.first_driver_assigned_ts::DATE) END AS days_to_ready,
    -- Negativo = el GPS se instaló ANTES de asignar conductor; positivo = DESPUÉS
    CASE WHEN e.first_driver_assigned_ts IS NOT NULL AND e.first_gps_installed_ts IS NOT NULL
         THEN round(date_diff('minute', e.first_driver_assigned_ts, e.first_gps_installed_ts) / 1440.0, 3) END AS gps_vs_assignment_days,
    e.last_state_group AS fleet_status_group_event_based,
    st.last_state_ts,
    date_diff('day', COALESCE(s.reception_d, s.created_ts::DATE), DATE '2026-08-12') AS days_since_reception,
    -- Días en el estado actual: 1) bitácora si su último estado coincide con el grupo del maestro; 2) historial; 3) NULL
    CASE WHEN e.last_state_group = cm.fleet_status_group THEN date_diff('day', st.last_state_ts::DATE, DATE '2026-08-12')
         WHEN h.hist_start_ts IS NOT NULL THEN date_diff('day', h.hist_start_ts::DATE, DATE '2026-08-12') END AS days_in_current_status,
    CASE WHEN e.last_state_group = cm.fleet_status_group THEN 'event_log'
         WHEN h.hist_start_ts IS NOT NULL THEN 'status_history' ELSE 'none' END AS days_in_status_source,
    e.n_asg, e.n_gps, e.n_ent, rf.n_created_events, rf.has_other_vin_events,
    lh.last_hist_category, (lh.id IS NOT NULL) AS has_history,
    s.delivered_first, (s.model <> trim(s.model))::INT AS f_model_ws, (s.year <> trim(s.year))::INT AS f_year_ws,
    (TRY_CAST(trim(s.year) AS INT) > 2026)::INT AS f_year_gt_2026, (s.step_name = 'Entergado')::INT AS f_step_typo
  FROM sv s
  LEFT JOIN model.dim_city c ON c.city_code = s.vehicle_state
  LEFT JOIN model.dim_category_map cm ON cm.category_raw = COALESCE(s.category, '<NULL>')
  LEFT JOIN ev e ON e.stock_vehicles_id = s.stock_vehicles_id
  LEFT JOIN rawf rf ON rf.stock_vehicles_id = s.stock_vehicles_id
  LEFT JOIN st ON st.stock_vehicles_id = s.stock_vehicles_id
  LEFT JOIN lh ON lh.id = s.stock_vehicles_id
  LEFT JOIN hopen h ON h.stock_vehicles_id = s.stock_vehicles_id
)
SELECT
  stock_vehicles_id, vin, contract_number, brand, model, year, city_code, city_name,
  is_electric, gps_installed, reception_date, created_at, first_delivered_date,
  first_driver_assigned_ts, first_gps_installed_ts,
  category_raw, sub_category, category_clean, fleet_status_group,
  fleet_status_group_event_based, status_flag, step_name_clean, physical_status,
  days_to_ready, gps_vs_assignment_days, days_since_reception, days_in_current_status, days_in_status_source,
  -- ===== Banderas de calidad de datos (1 = el problema existe) =====
  (days_to_ready IS NULL AND first_driver_assigned_ts IS NOT NULL AND reception_date IS NOT NULL)::INT AS dq_assigned_before_reception,
  (reception_date IS NULL)::INT                                   AS dq_reception_missing,
  (reception_date < created_at::DATE)::INT                        AS dq_reception_before_record_created,
  (delivered_first::DATE < created_at::DATE)::INT                 AS dq_delivered_before_created,
  (delivered_first::DATE < reception_date)::INT                   AS dq_delivered_before_reception,
  (year(delivered_first) < 2000)::INT                             AS dq_delivered_bad_year,
  (n_delivered_dates = 0)::INT                                    AS dq_delivered_empty,
  (n_delivered_dates > 1)::INT                                    AS dq_delivered_multiple,
  (first_driver_assigned_ts IS NOT NULL AND year(delivered_first) > 2000
     AND abs(date_diff('minute', first_driver_assigned_ts, delivered_first) / 1440.0) > 30)::INT AS dq_delivered_vs_assignment_gt30d,
  (step_name_clean = 'Entregado' AND n_delivered_dates = 0)::INT  AS dq_entregado_without_delivered_date,
  (step_name_clean <> 'Entregado' AND n_delivered_dates > 0)::INT AS dq_delivered_date_but_not_entregado,
  (COALESCE(n_asg,0) = 0)::INT                                    AS dq_no_assignment_event,
  (COALESCE(n_gps,0) = 0)::INT                                    AS dq_no_gps_event,
  (gps_installed = 1 AND COALESCE(n_gps,0) = 0)::INT              AS dq_gps_flag_without_event,
  (has_history AND last_hist_category IS DISTINCT FROM category_raw)::INT AS dq_category_conflict_with_history,
  (COALESCE(has_other_vin_events,0) = 1)::INT                     AS dq_vin_swap_in_event_log,
  (COALESCE(n_created_events,0) > 1)::INT                         AS dq_multiple_created_events,
  (physical_status = 'AWAITING_RECEIPT' AND step_name_clean = 'Entregado')::INT AS dq_physical_status_stale,
  (category_clean = 'sold' AND step_name_clean = 'Vehiculo listo')::INT AS dq_sold_but_ready_step,
  f_model_ws AS dq_model_has_whitespace,
  f_year_ws AS dq_year_has_whitespace,
  f_year_gt_2026 AS dq_year_gt_2026,
  f_step_typo AS dq_step_typo_entergado
FROM d;

-- Los NULL de las banderas se vuelven 0 y se suma el total de banderas "principales" (dq_flags_total)
CREATE OR REPLACE TABLE model.dim_vehicle AS
SELECT * REPLACE (COALESCE(dq_assigned_before_reception,0) AS dq_assigned_before_reception, COALESCE(dq_reception_missing,0) AS dq_reception_missing, COALESCE(dq_reception_before_record_created,0) AS dq_reception_before_record_created, COALESCE(dq_delivered_before_created,0) AS dq_delivered_before_created, COALESCE(dq_delivered_before_reception,0) AS dq_delivered_before_reception, COALESCE(dq_delivered_bad_year,0) AS dq_delivered_bad_year, COALESCE(dq_delivered_empty,0) AS dq_delivered_empty, COALESCE(dq_delivered_multiple,0) AS dq_delivered_multiple, COALESCE(dq_delivered_vs_assignment_gt30d,0) AS dq_delivered_vs_assignment_gt30d, COALESCE(dq_entregado_without_delivered_date,0) AS dq_entregado_without_delivered_date, COALESCE(dq_delivered_date_but_not_entregado,0) AS dq_delivered_date_but_not_entregado, COALESCE(dq_no_assignment_event,0) AS dq_no_assignment_event, COALESCE(dq_no_gps_event,0) AS dq_no_gps_event, COALESCE(dq_gps_flag_without_event,0) AS dq_gps_flag_without_event, COALESCE(dq_category_conflict_with_history,0) AS dq_category_conflict_with_history, COALESCE(dq_vin_swap_in_event_log,0) AS dq_vin_swap_in_event_log, COALESCE(dq_multiple_created_events,0) AS dq_multiple_created_events, COALESCE(dq_physical_status_stale,0) AS dq_physical_status_stale, COALESCE(dq_sold_but_ready_step,0) AS dq_sold_but_ready_step, COALESCE(dq_model_has_whitespace,0) AS dq_model_has_whitespace, COALESCE(dq_year_has_whitespace,0) AS dq_year_has_whitespace, COALESCE(dq_year_gt_2026,0) AS dq_year_gt_2026, COALESCE(dq_step_typo_entergado,0) AS dq_step_typo_entergado),
       COALESCE(dq_assigned_before_reception,0) + COALESCE(dq_reception_missing,0) + COALESCE(dq_delivered_before_created,0) + COALESCE(dq_delivered_before_reception,0) + COALESCE(dq_delivered_bad_year,0) + COALESCE(dq_delivered_vs_assignment_gt30d,0) + COALESCE(dq_entregado_without_delivered_date,0) + COALESCE(dq_delivered_date_but_not_entregado,0) + COALESCE(dq_no_assignment_event,0) + COALESCE(dq_gps_flag_without_event,0) + COALESCE(dq_category_conflict_with_history,0) + COALESCE(dq_vin_swap_in_event_log,0) + COALESCE(dq_multiple_created_events,0) + COALESCE(dq_physical_status_stale,0) + COALESCE(dq_sold_but_ready_step,0) AS dq_flags_total
FROM model._dim_vehicle0;
DROP TABLE model._dim_vehicle0;


-- ---------------------------------------------------------------------
-- E) Cobranza
-- ---------------------------------------------------------------------
-- E1) fact_collections_daily : los 104 días (2026-05-01 a 2026-08-12). SIN last_payment_received_date
-- (ese campo trae el valor de la última extracción en todos los días: "fuga" de datos al pasado).
-- dpd_bucket_order sirve para ordenar los rangos en Power BI. default_risk_flag = dpd > 7.
CREATE OR REPLACE TABLE model.fact_collections_daily AS
SELECT bdate AS business_date, stock_vehicles_id, dpd, due_balance,
  CASE WHEN dpd = 0 THEN '0' WHEN dpd <= 7 THEN '1-7' WHEN dpd <= 15 THEN '8-15' WHEN dpd <= 30 THEN '16-30'
       WHEN dpd <= 60 THEN '31-60' WHEN dpd <= 90 THEN '61-90' ELSE '90+' END AS dpd_bucket,
  CASE WHEN dpd = 0 THEN 1 WHEN dpd <= 7 THEN 2 WHEN dpd <= 15 THEN 3 WHEN dpd <= 30 THEN 4
       WHEN dpd <= 60 THEN 5 WHEN dpd <= 90 THEN 6 ELSE 7 END AS dpd_bucket_order,
  (dpd > 7)::INT AS default_risk_flag
FROM cv;

-- E2) fact_collections_latest : foto del 2026-08-12 (única fecha donde last_payment_received_date es válido)
CREATE OR REPLACE TABLE model.fact_collections_latest AS
SELECT f.business_date, f.stock_vehicles_id, f.dpd, f.due_balance, f.dpd_bucket, f.dpd_bucket_order,
  (f.dpd > 7)::INT AS default_risk_flag,
  c.last_pay_d AS last_payment_received_date,
  date_diff('day', c.last_pay_d, c.bdate) AS days_since_last_payment,
  (date_diff('day', c.last_pay_d, c.bdate) > 7)::INT AS no_payment_7d_flag,
  (date_diff('day', c.last_pay_d, c.bdate) > 30)::INT AS no_payment_30d_flag
FROM model.fact_collections_daily f JOIN cv c ON c.bdate = f.business_date AND c.stock_vehicles_id = f.stock_vehicles_id
WHERE f.business_date = DATE '2026-08-12';

-- ---------------------------------------------------------------------
-- F) kpi_monthly : KPIs por mes (2025-01 a 2026-08)
-- ---------------------------------------------------------------------
-- fleet_total      = vehículos creados hasta fin de mes.
-- Estado a fin de mes = grupo de flota del ÚLTIMO evento que cambia el estado (columna state_group_after).
-- unproductive_pct = (Idle + Workshop + Withdrawn) / fleet_total  (reconstruido con la bitácora, S3), sin contar como
--    improductivos a los vehículos que hoy figuran como vendidos (se les llama sold_or_pending_sale_count).
-- unproductive_pct_raw_events = lo mismo pero SIN ese ajuste (bitácora pura).
-- unproductive_pct_master_snapshot = misma fórmula con la categoría del maestro (solo existe para el corte 2026-08-12).
-- avg_stock_unassigned / turnover = definición del perfilado: vehículo "en stock" desde su recepción hasta su
--    primera asignación de conductor; turnover = primeras asignaciones del mes / promedio diario de stock.
-- avg_days_to_ready = promedio de días a listo de los vehículos cuya primera asignación cae en ese mes.
CREATE OR REPLACE TABLE model.kpi_monthly AS
WITH months AS (
  SELECT m::DATE AS month_start,
         LEAST((m + INTERVAL 1 MONTH - INTERVAL 1 DAY)::DATE, DATE '2026-08-12') AS month_end,
         ((m + INTERVAL 1 MONTH - INTERVAL 1 DAY)::DATE > DATE '2026-08-12')::INT AS is_partial_month
  FROM (SELECT UNNEST(generate_series(DATE '2025-01-01', DATE '2026-08-01', INTERVAL 1 MONTH)) AS m)
), snap AS (   -- estado de cada vehículo a fin de cada mes
  SELECT m.month_start, v.stock_vehicles_id, e.state_group_after AS grp, v.fleet_status_group AS final_grp
  FROM months m
  JOIN model.dim_vehicle v ON v.created_at::DATE <= m.month_end
  ASOF LEFT JOIN (SELECT stock_vehicles_id, event_ts, state_group_after FROM model.fact_vehicle_events WHERE state_group_after IS NOT NULL) e
    ON e.stock_vehicles_id = v.stock_vehicles_id AND (m.month_end + INTERVAL 1 DAY) >= e.event_ts
), fleet AS (
  SELECT month_start, COUNT(*) AS fleet_total,
    COUNT(*) FILTER (WHERE grp = 'Productive') AS productive_count,
    COUNT(*) FILTER (WHERE grp = 'Idle' AND final_grp <> 'Sold')     AS idle_count,       -- sin contar vehículos que hoy están vendidos
    COUNT(*) FILTER (WHERE grp = 'Workshop' AND final_grp <> 'Sold') AS workshop_count,
    COUNT(*) FILTER (WHERE grp = 'Withdrawn')  AS withdrawn_count,
    COUNT(*) FILTER (WHERE grp = 'Sold' OR (grp IN ('Idle','Workshop') AND final_grp = 'Sold')) AS sold_or_pending_sale_count,
    COUNT(*) FILTER (WHERE grp IN ('Idle','Workshop','Withdrawn')) AS unproductive_raw_events_count,
    COUNT(*) FILTER (WHERE grp IN ('Legal','Insurance','Other')) AS legal_insurance_other_count
  FROM snap GROUP BY 1
), cal AS (SELECT UNNEST(generate_series(DATE '2025-01-01', DATE '2026-08-12', INTERVAL 1 DAY))::DATE AS d),
st AS (  -- periodo "en stock" por vehículo (definición del perfilado)
  SELECT stock_vehicles_id,
         LEAST(reception_date, COALESCE(first_driver_assigned_ts::DATE, DATE '2026-08-12')) AS a,
         COALESCE(first_driver_assigned_ts::DATE, DATE '2026-08-13') AS b
  FROM model.dim_vehicle WHERE reception_date IS NOT NULL
), daily AS (SELECT cal.d, COUNT(st.stock_vehicles_id) AS stock_cnt FROM cal LEFT JOIN st ON cal.d >= st.a AND cal.d < st.b GROUP BY 1),
stk AS (SELECT date_trunc('month', d)::DATE AS month_start, AVG(stock_cnt) AS avg_stock FROM daily GROUP BY 1),
asg AS (
  SELECT date_trunc('month', first_driver_assigned_ts)::DATE AS month_start, COUNT(*) AS first_assignments,
         COUNT(days_to_ready) AS n_days_to_ready, AVG(days_to_ready) AS avg_days_to_ready, MEDIAN(days_to_ready) AS median_days_to_ready
  FROM model.dim_vehicle WHERE first_driver_assigned_ts IS NOT NULL GROUP BY 1
), evm AS (
  SELECT date_trunc('month', event_ts)::DATE AS month_start, COUNT(*) AS events_total,
    COUNT(*) FILTER (WHERE event_type_clean = 'GPS INSTALADO') AS gps_install_events,
    COUNT(*) FILTER (WHERE event_type_clean = 'CONDUCTOR ASIGNADO') AS driver_assigned_events
  FROM model.fact_vehicle_events GROUP BY 1
), col AS (
  SELECT date_trunc('month', business_date)::DATE AS month_start, AVG(default_risk_flag) * 100 AS dpd_gt7_pct_avg_daily
  FROM model.fact_collections_daily GROUP BY 1
), snapmaster AS (
  SELECT 100.0 * SUM(counts_as_unproductive) / COUNT(*) AS pct
  FROM model.dim_vehicle v JOIN model.dim_category_map cm ON cm.category_raw = COALESCE(v.category_raw,'<NULL>')
)
SELECT
  strftime(m.month_start, '%Y-%m') AS year_month, m.month_start, m.month_end AS cutoff_date, m.is_partial_month,
  f.fleet_total, f.productive_count AS active_fleet, f.idle_count, f.workshop_count, f.withdrawn_count, f.sold_or_pending_sale_count, f.legal_insurance_other_count,
  f.idle_count + f.workshop_count + f.withdrawn_count AS unproductive_count,
  round(100.0 * (f.idle_count + f.workshop_count + f.withdrawn_count) / f.fleet_total, 2) AS unproductive_pct,
  round(100.0 * f.unproductive_raw_events_count / f.fleet_total, 2) AS unproductive_pct_raw_events,
  CASE WHEN m.month_start = DATE '2026-08-01' THEN round(sm.pct, 2) END AS unproductive_pct_master_snapshot,
  COALESCE(a.first_assignments, 0) AS first_assignments,
  round(k.avg_stock, 1) AS avg_stock_unassigned,
  round(COALESCE(a.first_assignments, 0) / k.avg_stock, 2) AS turnover,
  a.n_days_to_ready, round(a.avg_days_to_ready, 1) AS avg_days_to_ready, round(a.median_days_to_ready, 1) AS median_days_to_ready,
  e.events_total, e.gps_install_events, e.driver_assigned_events,
  round(c.dpd_gt7_pct_avg_daily, 2) AS dpd_gt7_pct_avg_daily,
  CASE WHEN m.month_start >= DATE '2026-07-01' THEN 'LOW' ELSE 'OK' END AS reliability_flag,
  CASE WHEN m.month_start >= DATE '2026-07-01' THEN 'Jul-Ago 2026: la bitacora se adelgaza (eventos GPS instalado: ver gps_install_events) y ago es parcial (1-12); no usar para tendencia'
       ELSE '' END AS reliability_note
FROM months m
JOIN fleet f ON f.month_start = m.month_start
LEFT JOIN stk k ON k.month_start = m.month_start
LEFT JOIN asg a ON a.month_start = m.month_start
LEFT JOIN evm e ON e.month_start = m.month_start
LEFT JOIN col c ON c.month_start = m.month_start
CROSS JOIN snapmaster sm
ORDER BY m.month_start;

-- ---------------------------------------------------------------------
-- G) early_warning : lista de alertas (una fila por vehículo y motivo)
-- ---------------------------------------------------------------------
-- Umbrales: taller abierto > 30 días | stock (Idle) > 45 días | legal/seguro/gestoría > 90 días | dpd > 30 en vehículo activo
-- severity: 1 = baja, 2 = media, 3 = alta (cortes explicados en cada motivo)
CREATE OR REPLACE TABLE model.early_warning AS
WITH v AS (
  SELECT d.*, l.dpd AS latest_dpd, l.due_balance AS latest_due_balance,
         CASE WHEN d.fleet_status_group = 'Idle' THEN COALESCE(d.days_in_current_status, d.days_since_reception) END AS idle_days,
         CASE WHEN d.fleet_status_group = 'Idle' AND d.days_in_current_status IS NULL THEN 'dias_desde_recepcion' ELSE d.days_in_status_source END AS idle_days_source
  FROM model.dim_vehicle d LEFT JOIN model.fact_collections_latest l USING (stock_vehicles_id)
), r AS (
  SELECT stock_vehicles_id, 'WORKSHOP_GT30D' AS reason_code, 'En taller más de 30 días' AS reason_es,
         CASE WHEN days_in_current_status > 90 THEN 3 WHEN days_in_current_status > 60 THEN 2 ELSE 1 END AS severity,
         days_in_current_status::DOUBLE AS metric_value, 'dias' AS metric_unit
  FROM v WHERE fleet_status_group = 'Workshop' AND days_in_current_status > 30
  UNION ALL
  SELECT stock_vehicles_id, 'IDLE_GT45D', 'Parado en inventario más de 45 días',
         CASE WHEN idle_days > 180 THEN 3 WHEN idle_days > 90 THEN 2 ELSE 1 END, idle_days::DOUBLE, 'dias'
  FROM v WHERE fleet_status_group = 'Idle' AND idle_days > 45
  UNION ALL
  SELECT stock_vehicles_id, 'ASSIGNED_NO_GPS', 'Conductor asignado y sin GPS instalado', 3, NULL, NULL
  FROM v WHERE first_driver_assigned_ts IS NOT NULL AND gps_installed = 0 AND fleet_status_group = 'Productive'
  UNION ALL
  SELECT stock_vehicles_id, 'GPS_LATE_GT7D', 'GPS instalado más de 7 días después de asignar conductor (histórico)', 1, gps_vs_assignment_days::DOUBLE, 'dias'
  FROM v WHERE gps_vs_assignment_days > 7
  UNION ALL
  SELECT stock_vehicles_id, 'DPD_GT30_ACTIVE', 'Vehículo activo con más de 30 días de atraso',
         CASE WHEN latest_dpd > 90 THEN 3 WHEN latest_dpd > 60 THEN 2 ELSE 1 END, latest_dpd::DOUBLE, 'dias_atraso'
  FROM v WHERE category_clean IN ('active','assigned') AND latest_dpd > 30
  UNION ALL
  SELECT stock_vehicles_id, 'STATUS_OPEN_GT90D', 'Estatus legal/seguro/gestoría sin resolver más de 90 días',
         CASE WHEN days_in_current_status > 365 THEN 3 WHEN days_in_current_status > 180 THEN 2 ELSE 1 END, days_in_current_status::DOUBLE, 'dias'
  FROM v WHERE (fleet_status_group IN ('Legal','Insurance') OR category_clean = 'gestorias') AND days_in_current_status > 90
)
SELECT r.stock_vehicles_id, r.reason_code, r.reason_es, r.severity, r.metric_value, r.metric_unit,
       v.category_clean, v.sub_category, v.fleet_status_group, v.city_code, v.city_name, v.brand, v.model,
       v.days_in_current_status, v.days_in_status_source, v.latest_dpd AS dpd, v.latest_due_balance AS due_balance,
       DATE '2026-08-12' AS as_of_date
FROM r JOIN v USING (stock_vehicles_id);

-- ---------------------------------------------------------------------
-- H) Exportar a CSV para Power BI (UTF-8, encabezado, coma)
-- ---------------------------------------------------------------------
COPY model.dim_city TO 'data/model/dim_city.csv' (HEADER, DELIMITER ',');
COPY model.dim_category_map TO 'data/model/dim_category_map.csv' (HEADER, DELIMITER ',');
COPY model.dim_date TO 'data/model/dim_date.csv' (HEADER, DELIMITER ',');
COPY model.dim_vehicle TO 'data/model/dim_vehicle.csv' (HEADER, DELIMITER ',');
COPY (SELECT * EXCLUDE (rid) FROM model.fact_vehicle_events ORDER BY event_ts, event_id) TO 'data/model/fact_vehicle_events.csv' (HEADER, DELIMITER ',');
COPY (SELECT * FROM model.fact_status_history ORDER BY stock_vehicles_id, seq_in_vehicle) TO 'data/model/fact_status_history.csv' (HEADER, DELIMITER ',');
COPY (SELECT * FROM model.fact_collections_daily ORDER BY business_date, stock_vehicles_id) TO 'data/model/fact_collections_daily.csv' (HEADER, DELIMITER ',');
COPY model.fact_collections_latest TO 'data/model/fact_collections_latest.csv' (HEADER, DELIMITER ',');
COPY model.kpi_monthly TO 'data/model/kpi_monthly.csv' (HEADER, DELIMITER ',');
COPY (SELECT * FROM model.early_warning ORDER BY severity DESC, reason_code, stock_vehicles_id) TO 'data/model/early_warning.csv' (HEADER, DELIMITER ',');

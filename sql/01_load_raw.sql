-- =====================================================================
-- 01_load_raw.sql  |  Fleet Health & Collections BI  |  Carga de los 4 CSV "crudos" a PostgreSQL
-- =====================================================================
-- QUÉ HACE:
--   1) Crea el esquema "fleet".
--   2) Crea 4 tablas crudas. TODAS las columnas son TEXT a propósito:
--      "crudo" = tal como viene en el CSV. La conversión a fecha/número
--      se hace después, en 02_typed_views.sql.
--   3) Carga los CSV con \copy desde data/raw/  (usa diagonal normal "/", también en Windows).
--
-- CÓMO CORRERLO:
--   psql -U postgres -d TU_BASE -f 01_load_raw.sql
--   (o desde pgAdmin: Tools > PSQL Tool, y pega/ejecuta el archivo con \i)
--
-- NOTAS IMPORTANTES:
--   * El CSV escribe la palabra null (sin comillas) cuando no hay dato: NULL 'null' lo convierte en NULL real.
--   * Un campo vacío (,,) NO se vuelve NULL: queda como texto vacío ''.
--     Por eso en 02_typed_views.sql usamos NULLIF(TRIM(col), '').
--   * Los campos con comas o comillas (por ejemplo el JSON de "step" y "delivered_date")
--     vienen entre comillas dobles; FORMAT csv ya los maneja bien.
--   * Cada \copy debe ir en UNA SOLA LÍNEA (regla de psql).
--   * Se puede correr varias veces: borra y vuelve a crear las tablas.
-- =====================================================================

\set ON_ERROR_STOP on
\encoding UTF8

CREATE SCHEMA IF NOT EXISTS fleet;

-- ---------------------------------------------------------------------
-- Maestro de vehículos (1 fila por vehículo)  ->  archivo stock_vehicles.csv  (55 columnas, 7,554 filas esperadas)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS fleet.stock_vehicles CASCADE;
CREATE TABLE fleet.stock_vehicles (
    schema_version TEXT,
    stock_vehicles_id TEXT,
    adendum_service_count TEXT,
    agency_payment_date TEXT,
    bill TEXT,
    bill_amount TEXT,
    bill_date TEXT,
    bill_number TEXT,
    brand TEXT,
    can_finish_process TEXT,
    car_number TEXT,
    category TEXT,
    color TEXT,
    contract TEXT,
    country TEXT,
    created_at TEXT,
    delivered_date TEXT,
    delivery_confirmation TEXT,
    extension_car_number TEXT,
    gps_installed TEXT,
    gps_number TEXT,
    gps_serie TEXT,
    is_blocked TEXT,
    is_electric TEXT,
    km TEXT,
    maintenance_history TEXT,
    mi TEXT,
    model TEXT,
    motor_number TEXT,
    new_car TEXT,
    owner TEXT,
    payment_count TEXT,
    physical_status TEXT,
    platform TEXT,
    qr_code TEXT,
    readmission_date TEXT,
    readmission_reason TEXT,
    ready_to_deliver TEXT,
    reception_date TEXT,
    state TEXT,
    status TEXT,
    step TEXT,
    sub_category TEXT,
    transferred_to TEXT,
    updated_at TEXT,
    vehicle_docs_complete TEXT,
    vehicle_physically_received TEXT,
    vehicle_state TEXT,
    version TEXT,
    vin TEXT,
    vin_number_validated TEXT,
    year TEXT,
    contract_number TEXT,
    last_driver_index TEXT,
    last_driver_id TEXT
);

\copy fleet.stock_vehicles FROM 'data/raw/stock_vehicles.csv' WITH (FORMAT csv, HEADER true, NULL 'null', ENCODING 'UTF8')

-- ---------------------------------------------------------------------
-- Historial de cambios de categoría/estatus  ->  archivo vehicle_status_histories.csv  (22 columnas, 9,880 filas esperadas)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS fleet.vehicle_status_histories CASCADE;
CREATE TABLE fleet.vehicle_status_histories (
    contract_number TEXT,
    vin TEXT,
    schema_version TEXT,
    stock_vehicle_status_histories_id TEXT,
    associate_id TEXT,
    canceled_at TEXT,
    category TEXT,
    commments TEXT,
    created_at TEXT,
    date_in TEXT,
    date_out TEXT,
    is_canceled TEXT,
    is_completed TEXT,
    sub_category TEXT,
    previous_category TEXT,
    previous_status TEXT,
    previous_step TEXT,
    previous_sub_category TEXT,
    status TEXT,
    step TEXT,
    stock_vehicle_id TEXT,
    user_id TEXT
);

\copy fleet.vehicle_status_histories FROM 'data/raw/vehicle_status_histories.csv' WITH (FORMAT csv, HEADER true, NULL 'null', ENCODING 'UTF8')

-- ---------------------------------------------------------------------
-- Bitácora de eventos (auditoría)  ->  archivo stock_update_history.csv  (8 columnas, 187,982 filas esperadas)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS fleet.stock_update_history CASCADE;
CREATE TABLE fleet.stock_update_history (
    contract_number TEXT,
    vin TEXT,
    stock_vehicles_id TEXT,
    history_id TEXT,
    step TEXT,
    time TEXT,
    user_id TEXT,
    description TEXT
);

\copy fleet.stock_update_history FROM 'data/raw/stock_update_history.csv' WITH (FORMAT csv, HEADER true, NULL 'null', ENCODING 'UTF8')

-- ---------------------------------------------------------------------
-- Cobranza: foto diaria por vehículo  ->  archivo collections_daily.csv  (7 columnas, 656,581 filas esperadas)
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS fleet.collections_daily CASCADE;
CREATE TABLE fleet.collections_daily (
    business_date TEXT,
    contract_number TEXT,
    vin TEXT,
    stock_vehicles_id TEXT,
    dpd TEXT,
    due_balance TEXT,
    last_payment_received_date TEXT
);

\copy fleet.collections_daily FROM 'data/raw/collections_daily.csv' WITH (FORMAT csv, HEADER true, NULL 'null', ENCODING 'UTF8')

-- ---------------------------------------------------------------------
-- VERIFICACIÓN: las filas cargadas deben coincidir con las esperadas
-- ---------------------------------------------------------------------
SELECT 'stock_vehicles' AS tabla, COUNT(*) AS filas, 7554 AS esperadas FROM fleet.stock_vehicles
UNION ALL SELECT 'vehicle_status_histories', COUNT(*), 9880 FROM fleet.vehicle_status_histories
UNION ALL SELECT 'stock_update_history', COUNT(*), 187982 FROM fleet.stock_update_history
UNION ALL SELECT 'collections_daily', COUNT(*), 656581 FROM fleet.collections_daily;

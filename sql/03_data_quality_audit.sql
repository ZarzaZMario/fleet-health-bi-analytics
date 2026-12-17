SELECT
    COUNT(*) AS filas_totales,
    COUNT(DISTINCT history_id) AS history_ids_distintos
FROM
    fleet.stock_update_history;


SELECT
    history_id,
    COUNT(history_id) AS total_history_id
FROM
    fleet.stock_update_history
GROUP BY
    history_id
HAVING
    COUNT(history_id) > 1
ORDER BY
    total_history_id DESC;


SELECT
    model,
    LOWER(TRIM(model)) AS model_normalizado,
    COUNT(*) AS total_models
FROM
    fleet.stock_vehicles
WHERE
    model IS NOT NULL
    AND model <> TRIM(model)
GROUP BY
    model,
    LOWER(TRIM(model))
ORDER BY
    total_models DESC;


SELECT
    stock_vehicles_id,
    COUNT(DISTINCT business_date) AS dias,
    COUNT(DISTINCT last_payment_received_date) AS fechas_pago
FROM
    fleet.v_collections_daily
WHERE
    last_payment_received_date IS NOT NULL
GROUP BY
    stock_vehicles_id
HAVING
    COUNT(DISTINCT last_payment_received_date) > 1
ORDER BY
    fechas_pago DESC;


SELECT
    DATE_TRUNC('month', event_time)::date AS mes,
    COUNT(*) AS events_per_month
FROM
    fleet.v_stock_update_history
WHERE
    event_time IS NOT NULL
GROUP BY
    DATE_TRUNC('month', event_time)::date
ORDER BY
    mes DESC;


SELECT
    category,
    COUNT(*) AS total_de_vehiculos
FROM
    fleet.v_stock_vehicles
GROUP BY
    category
ORDER BY
    total_de_vehiculos DESC;


SELECT
    category,
    COUNT(*) AS total_de_vehiculos,
    ROUND(
        100.0 * COUNT(*) / NULLIF(SUM(COUNT(*)) OVER (), 0),
        2
    ) AS pct_vehicles
FROM
    fleet.v_stock_vehicles
GROUP BY
    category
ORDER BY
    total_de_vehiculos DESC;


SELECT
    COUNT(*) AS total_de_vehiculos,
    COUNT(*) FILTER (
        WHERE category IN ('stock', 'in-preparation', 'revision', 'workshop', 'withdrawn')
    ) AS vehiculos_improductivos,
    ROUND(
        100.0 * COUNT(*) FILTER (
            WHERE category IN ('stock', 'in-preparation', 'revision', 'workshop', 'withdrawn')
        ) / NULLIF(COUNT(*), 0),
        2
    ) AS pct_no_productivo
FROM
    fleet.v_stock_vehicles;

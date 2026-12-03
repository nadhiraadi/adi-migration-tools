-- Medallion pipeline driven by PL/SQL stored procedures (bronze → silver → gold),
-- for step 7 "Convert Procedures". Built from the TPC-H orders seeded in 01.
--
--   BRONZE_ORDERS_RAW   raw landing table: everything VARCHAR2, messy values,
--                       duplicate/updated versions of orders, a few bad rows
--   SILVER_ORDERS       cleaned + deduplicated, maintained by MERGE with a
--                       watermark (LOAD_SILVER_ORDERS)
--   GOLD_DAILY_SALES    daily revenue per status, full rebuild (BUILD_GOLD_DAILY_SALES)
--   GOLD_CUSTOMER_LTV   lifetime value per customer, full rebuild (BUILD_GOLD_CUSTOMER_LTV)
--   RUN_MEDALLION       orchestrator: runs the three in order, logs each step to
--                       ETL_RUN_LOG, rolls back + re-raises on error
--   NIGHTLY_MEDALLION   DBMS_SCHEDULER job, daily at 02:00
--
-- Runs on first start (gvenzl init) as SYS; safe to run by hand on an
-- existing database too.

WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SESSION SET CONTAINER = FREEPDB1;
GRANT CREATE PROCEDURE, CREATE JOB TO tpch;
ALTER SESSION SET CURRENT_SCHEMA = tpch;

CREATE TABLE bronze_orders_raw (
  order_id      VARCHAR2(20),
  customer_id   VARCHAR2(20),
  amount        VARCHAR2(30),
  status        VARCHAR2(20),
  order_ts      VARCHAR2(30),
  source_system VARCHAR2(10)  NOT NULL,
  ingested_at   TIMESTAMP(6)  NOT NULL
);

CREATE TABLE silver_orders (
  order_id    NUMBER(12)    PRIMARY KEY,
  customer_id NUMBER(10)    NOT NULL,
  amount      NUMBER(15,2)  NOT NULL,
  status      VARCHAR2(20)  NOT NULL,
  order_ts    DATE          NOT NULL,
  updated_at  TIMESTAMP(6)  NOT NULL
);

CREATE TABLE gold_daily_sales (
  sales_day   DATE          NOT NULL,
  status      VARCHAR2(20)  NOT NULL,
  order_count NUMBER(10)    NOT NULL,
  revenue     NUMBER(18,2)  NOT NULL,
  CONSTRAINT gold_daily_sales_pk PRIMARY KEY (sales_day, status)
);

CREATE TABLE gold_customer_ltv (
  customer_id    NUMBER(10)    PRIMARY KEY,
  customer_name  VARCHAR2(25)  NOT NULL,
  nation         VARCHAR2(25)  NOT NULL,
  order_count    NUMBER(10)    NOT NULL,
  lifetime_value NUMBER(18,2)  NOT NULL,
  first_order    DATE          NOT NULL,
  last_order     DATE          NOT NULL
);

CREATE TABLE etl_watermark (
  pipeline   VARCHAR2(30) PRIMARY KEY,
  last_value TIMESTAMP(6) NOT NULL
);
INSERT INTO etl_watermark VALUES ('silver_orders', TIMESTAMP '1900-01-01 00:00:00');

CREATE TABLE etl_run_log (
  log_id        NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  step_name     VARCHAR2(40)  NOT NULL,
  status        VARCHAR2(10)  NOT NULL,
  rows_affected NUMBER,
  started_at    TIMESTAMP(6)  NOT NULL,
  finished_at   TIMESTAMP(6),
  error_msg     VARCHAR2(4000)
);

-- ── Bronze data ──────────────────────────────────────────────────────
-- First version of every order, with messy formatting.
INSERT /*+ APPEND */ INTO bronze_orders_raw
SELECT TO_CHAR(o_orderkey),
       TO_CHAR(o_custkey),
       CASE MOD(o_orderkey / 4, 5) WHEN 0 THEN ' ' || TO_CHAR(o_totalprice, 'FM999999990.00') || ' '
                                    ELSE TO_CHAR(o_totalprice) END,
       CASE o_orderstatus WHEN 'F' THEN 'shipped' WHEN 'O' THEN ' Open' ELSE 'PENDING ' END,
       TO_CHAR(o_orderdate, 'YYYY-MM-DD HH24:MI:SS'),
       'erp',
       TIMESTAMP '2024-01-01 00:00:00' + NUMTODSINTERVAL(MOD(o_orderkey, 2000000), 'SECOND')
FROM orders;
COMMIT;

-- Later updates for 10% of the orders: status moves on, amount corrected.
INSERT /*+ APPEND */ INTO bronze_orders_raw
SELECT TO_CHAR(o_orderkey),
       TO_CHAR(o_custkey),
       TO_CHAR(ROUND(o_totalprice * 1.05, 2)),
       'Delivered',
       TO_CHAR(o_orderdate, 'YYYY-MM-DD HH24:MI:SS'),
       'erp',
       TIMESTAMP '2024-02-01 00:00:00' + NUMTODSINTERVAL(MOD(o_orderkey, 2000000), 'SECOND')
FROM orders
WHERE MOD(o_orderkey / 4, 10) = 3;
COMMIT;

-- Rows the pipeline must reject: missing key, unparsable amount.
INSERT INTO bronze_orders_raw
SELECT CASE WHEN MOD(level, 2) = 0 THEN NULL ELSE TO_CHAR(900000000 + level) END,
       TO_CHAR(MOD(level, 15000) + 1),
       CASE WHEN MOD(level, 2) = 0 THEN '100.00' ELSE 'N/A' END,
       'shipped',
       '1998-01-01 00:00:00',
       'web',
       TIMESTAMP '2024-03-01 00:00:00' + NUMTODSINTERVAL(level, 'SECOND')
FROM dual CONNECT BY level <= 400;
COMMIT;

-- ── Procedures ───────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE load_silver_orders (p_rows OUT NUMBER) AS
  v_since TIMESTAMP(6);
  v_until TIMESTAMP(6);
BEGIN
  SELECT last_value INTO v_since FROM etl_watermark WHERE pipeline = 'silver_orders' FOR UPDATE;
  SELECT NVL(MAX(ingested_at), v_since) INTO v_until FROM bronze_orders_raw WHERE ingested_at > v_since;

  MERGE INTO silver_orders s
  USING (
    SELECT order_id, customer_id, amount, status, order_ts, updated_at
    FROM (
      SELECT TO_NUMBER(TRIM(order_id))                                 AS order_id,
             TO_NUMBER(TRIM(customer_id))                              AS customer_id,
             ROUND(TO_NUMBER(TRIM(amount)), 2)                         AS amount,
             UPPER(TRIM(status))                                       AS status,
             TO_DATE(order_ts, 'YYYY-MM-DD HH24:MI:SS')                AS order_ts,
             ingested_at                                               AS updated_at,
             ROW_NUMBER() OVER (PARTITION BY TRIM(order_id) ORDER BY ingested_at DESC) AS rn
      FROM bronze_orders_raw
      WHERE ingested_at > v_since
        AND ingested_at <= v_until
        AND order_id IS NOT NULL
        AND VALIDATE_CONVERSION(TRIM(amount) AS NUMBER) = 1
    )
    WHERE rn = 1
  ) b
  ON (s.order_id = b.order_id)
  WHEN MATCHED THEN UPDATE SET
       s.customer_id = b.customer_id, s.amount = b.amount, s.status = b.status,
       s.order_ts = b.order_ts, s.updated_at = b.updated_at
       WHERE b.updated_at > s.updated_at
  WHEN NOT MATCHED THEN INSERT (order_id, customer_id, amount, status, order_ts, updated_at)
       VALUES (b.order_id, b.customer_id, b.amount, b.status, b.order_ts, b.updated_at);
  p_rows := SQL%ROWCOUNT;

  UPDATE etl_watermark SET last_value = v_until WHERE pipeline = 'silver_orders';
END load_silver_orders;
/

CREATE OR REPLACE PROCEDURE build_gold_daily_sales (p_rows OUT NUMBER) AS
BEGIN
  DELETE FROM gold_daily_sales;
  INSERT INTO gold_daily_sales (sales_day, status, order_count, revenue)
  SELECT TRUNC(order_ts), status, COUNT(*), SUM(amount)
  FROM silver_orders
  GROUP BY TRUNC(order_ts), status;
  p_rows := SQL%ROWCOUNT;
END build_gold_daily_sales;
/

CREATE OR REPLACE PROCEDURE build_gold_customer_ltv (p_rows OUT NUMBER) AS
BEGIN
  DELETE FROM gold_customer_ltv;
  INSERT INTO gold_customer_ltv
    (customer_id, customer_name, nation, order_count, lifetime_value, first_order, last_order)
  SELECT s.customer_id, c.c_name, TRIM(n.n_name), COUNT(*), SUM(s.amount),
         MIN(TRUNC(s.order_ts)), MAX(TRUNC(s.order_ts))
  FROM silver_orders s
  JOIN customer c ON c.c_custkey = s.customer_id
  JOIN nation   n ON n.n_nationkey = c.c_nationkey
  WHERE s.status <> 'PENDING'
  GROUP BY s.customer_id, c.c_name, n.n_name;
  p_rows := SQL%ROWCOUNT;
END build_gold_customer_ltv;
/

CREATE OR REPLACE PROCEDURE run_medallion AS
  v_rows  NUMBER;
  v_log   NUMBER;
  v_step  VARCHAR2(40);
  v_err   VARCHAR2(4000);

  PROCEDURE log_start(p_step VARCHAR2) IS
  BEGIN
    v_step := p_step;
    INSERT INTO etl_run_log (step_name, status, started_at)
    VALUES (p_step, 'RUNNING', SYSTIMESTAMP)
    RETURNING log_id INTO v_log;
  END;

  PROCEDURE log_done(p_rows NUMBER) IS
  BEGIN
    UPDATE etl_run_log SET status = 'OK', rows_affected = p_rows, finished_at = SYSTIMESTAMP
    WHERE log_id = v_log;
    COMMIT;
  END;
BEGIN
  log_start('load_silver_orders');      load_silver_orders(v_rows);      log_done(v_rows);
  log_start('build_gold_daily_sales');  build_gold_daily_sales(v_rows);  log_done(v_rows);
  log_start('build_gold_customer_ltv'); build_gold_customer_ltv(v_rows); log_done(v_rows);
EXCEPTION
  WHEN OTHERS THEN
    v_err := SUBSTR(SQLERRM, 1, 4000);   -- SQLERRM can't be used inside SQL
    ROLLBACK;
    INSERT INTO etl_run_log (step_name, status, started_at, finished_at, error_msg)
    VALUES (v_step, 'FAILED', SYSTIMESTAMP, SYSTIMESTAMP, v_err);
    COMMIT;
    RAISE;
END run_medallion;
/

-- First run populates silver and gold.
BEGIN
  run_medallion;
END;
/

BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => 'TPCH.NIGHTLY_MEDALLION',
    job_type        => 'STORED_PROCEDURE',
    job_action      => 'TPCH.RUN_MEDALLION',
    repeat_interval => 'FREQ=DAILY;BYHOUR=2;BYMINUTE=0',
    enabled         => TRUE,
    comments        => 'Nightly bronze -> silver -> gold refresh');
END;
/

COMMENT ON TABLE bronze_orders_raw IS 'Raw order feed from ERP/web, append-only, all text';
COMMENT ON TABLE silver_orders IS 'Cleaned orders, latest version per order (RUN_MEDALLION)';
COMMENT ON TABLE gold_daily_sales IS 'Daily revenue per status, rebuilt nightly (RUN_MEDALLION)';
COMMENT ON TABLE gold_customer_ltv IS 'Customer lifetime value excl. pending orders, rebuilt nightly';

BEGIN
  DBMS_STATS.GATHER_SCHEMA_STATS('TPCH');
END;
/

EXIT;

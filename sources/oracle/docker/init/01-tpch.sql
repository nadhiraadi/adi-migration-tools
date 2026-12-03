-- Oracle source seed: TPC-H-shaped `TPCH` schema (~SF0.1, ~790k rows)
-- plus Oracle-specific features the migration agent has to decide on:
--   * NUMBER without precision (o_orderkey)        -> Int64? Decimal? Float?
--   * DATE that carries a time part (o_orderdate)  -> Date vs DateTime
--   * TIMESTAMP WITH TIME ZONE (c_created_at)      -> DateTime64(.., 'UTC')
--   * CLOB holding JSON, IS JSON constraint        -> JSON vs String
--   * CHAR(n) blank padding                        -> trimming
--   * VIRTUAL column (o_orderyear)                 -> MATERIALIZED / ALIAS
--   * interval range partitioning                  -> PARTITION BY
--   * materialized view                            -> ClickHouse MV
--   * '' is NULL in Oracle (c_comment)             -> Nullable decisions
--
-- Data is generated deterministically with ORA_HASH, so every rebuild
-- produces the same rows (stable row counts for validation).
--
-- Run once by gvenzl/oracle-free on first start, as SYS in the CDB.

WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SESSION SET CONTAINER = FREEPDB1;

CREATE USER tpch IDENTIFIED BY playground
  DEFAULT TABLESPACE users QUOTA UNLIMITED ON users;
GRANT CREATE SESSION, CREATE TABLE, CREATE VIEW, CREATE MATERIALIZED VIEW TO tpch;
-- Server-side timings for the benchmark step (OracleSource.execute_and_count).
GRANT SELECT ON sys.v_$sql TO tpch;
GRANT SELECT ON sys.v_$session TO tpch;

ALTER SESSION SET CURRENT_SCHEMA = tpch;

CREATE TABLE region (
  r_regionkey NUMBER(10)    PRIMARY KEY,
  r_name      CHAR(25)      NOT NULL,
  r_comment   VARCHAR2(152)
);

CREATE TABLE nation (
  n_nationkey NUMBER(10)    PRIMARY KEY,
  n_name      CHAR(25)      NOT NULL,
  n_regionkey NUMBER(10)    NOT NULL REFERENCES region,
  n_comment   VARCHAR2(152)
);

CREATE TABLE supplier (
  s_suppkey   NUMBER(10)    PRIMARY KEY,
  s_name      CHAR(25)      NOT NULL,
  s_address   VARCHAR2(40)  NOT NULL,
  s_nationkey NUMBER(10)    NOT NULL REFERENCES nation,
  s_phone     CHAR(15)      NOT NULL,
  s_acctbal   NUMBER(15,2)  NOT NULL,
  s_comment   VARCHAR2(101)
);

CREATE TABLE part (
  p_partkey     NUMBER(10)   PRIMARY KEY,
  p_name        VARCHAR2(55) NOT NULL,
  p_mfgr        CHAR(25)     NOT NULL,
  p_brand       CHAR(10)     NOT NULL,
  p_type        VARCHAR2(25) NOT NULL,
  p_size        NUMBER(10)   NOT NULL,
  p_container   CHAR(10)     NOT NULL,
  p_retailprice NUMBER(15,2) NOT NULL,
  p_comment     VARCHAR2(23)
);

CREATE TABLE customer (
  c_custkey    NUMBER(10)    PRIMARY KEY,
  c_name       VARCHAR2(25)  NOT NULL,
  c_address    VARCHAR2(40)  NOT NULL,
  c_nationkey  NUMBER(10)    NOT NULL REFERENCES nation,
  c_phone      CHAR(15)      NOT NULL,
  c_acctbal    NUMBER(15,2)  NOT NULL,
  c_mktsegment CHAR(10)      NOT NULL,
  c_comment    VARCHAR2(117),
  c_created_at TIMESTAMP(6) WITH TIME ZONE NOT NULL
);

CREATE TABLE orders (
  o_orderkey      NUMBER        PRIMARY KEY,
  o_custkey       NUMBER(10)    NOT NULL REFERENCES customer,
  o_orderstatus   CHAR(1)       NOT NULL,
  o_totalprice    NUMBER(15,2)  NOT NULL,
  o_orderdate     DATE          NOT NULL,
  o_orderpriority CHAR(15)      NOT NULL,
  o_clerk         CHAR(15)      NOT NULL,
  o_shippriority  NUMBER(10)    NOT NULL,
  o_comment       VARCHAR2(79),
  o_metadata      CLOB CONSTRAINT orders_metadata_json CHECK (o_metadata IS JSON),
  o_orderyear     NUMBER(4) GENERATED ALWAYS AS (EXTRACT(YEAR FROM o_orderdate)) VIRTUAL
)
PARTITION BY RANGE (o_orderdate) INTERVAL (NUMTOYMINTERVAL(1, 'YEAR'))
  (PARTITION p_before_1993 VALUES LESS THAN (DATE '1993-01-01'));

CREATE TABLE lineitem (
  l_orderkey      NUMBER        NOT NULL REFERENCES orders,
  l_partkey       NUMBER(10)    NOT NULL REFERENCES part,
  l_suppkey       NUMBER(10)    NOT NULL REFERENCES supplier,
  l_linenumber    NUMBER(10)    NOT NULL,
  l_quantity      NUMBER(15,2)  NOT NULL,
  l_extendedprice NUMBER(15,2)  NOT NULL,
  l_discount      NUMBER(15,2)  NOT NULL,
  l_tax           NUMBER(15,2)  NOT NULL,
  l_returnflag    CHAR(1)       NOT NULL,
  l_linestatus    CHAR(1)       NOT NULL,
  l_shipdate      DATE          NOT NULL,
  l_commitdate    DATE          NOT NULL,
  l_receiptdate   DATE          NOT NULL,
  l_shipinstruct  CHAR(25)      NOT NULL,
  l_shipmode      CHAR(10)      NOT NULL,
  l_comment       VARCHAR2(44),
  CONSTRAINT lineitem_pk PRIMARY KEY (l_orderkey, l_linenumber)
)
PARTITION BY RANGE (l_shipdate) INTERVAL (NUMTOYMINTERVAL(1, 'YEAR'))
  (PARTITION p_before_1993 VALUES LESS THAN (DATE '1993-01-01'));

-- ── Data ──────────────────────────────────────────────────────────────
INSERT INTO region
SELECT level - 1,
       CASE level WHEN 1 THEN 'AFRICA' WHEN 2 THEN 'AMERICA' WHEN 3 THEN 'ASIA'
                  WHEN 4 THEN 'EUROPE' ELSE 'MIDDLE EAST' END,
       'region ' || (level - 1)
FROM dual CONNECT BY level <= 5;

INSERT INTO nation
SELECT n - 1, name, rk, 'nation ' || (n - 1)
FROM (
  SELECT level AS n,
         REGEXP_SUBSTR('ALGERIA,ARGENTINA,BRAZIL,CANADA,EGYPT,ETHIOPIA,FRANCE,GERMANY,INDIA,INDONESIA,IRAN,IRAQ,JAPAN,JORDAN,KENYA,MOROCCO,MOZAMBIQUE,PERU,CHINA,ROMANIA,SAUDI ARABIA,VIETNAM,RUSSIA,UNITED KINGDOM,UNITED STATES',
                       '[^,]+', 1, level) AS name,
         TO_NUMBER(SUBSTR('0111403322442400012342331', level, 1)) AS rk
  FROM dual CONNECT BY level <= 25
);

INSERT INTO supplier
SELECT level,
       'Supplier#' || LPAD(level, 9, '0'),
       'Addr ' || ORA_HASH(level, 999999),
       MOD(level, 25),
       LPAD(MOD(level, 25) + 10, 2, '0') || '-' || LPAD(ORA_HASH(level, 999, 1), 3, '0') || '-' || LPAD(ORA_HASH(level, 9999, 2), 4, '0'),
       ROUND(ORA_HASH(level, 1099998, 3) / 100 - 999.99, 2),
       'supplier comment ' || level
FROM dual CONNECT BY level <= 1000;

INSERT INTO part
SELECT level,
       'part ' || level,
       'Manufacturer#' || (MOD(level, 5) + 1),
       'Brand#' || (MOD(level, 5) + 1) || (MOD(level, 5) + 1),
       CASE MOD(level, 6) WHEN 0 THEN 'STANDARD ' WHEN 1 THEN 'SMALL ' WHEN 2 THEN 'MEDIUM '
                          WHEN 3 THEN 'LARGE ' WHEN 4 THEN 'ECONOMY ' ELSE 'PROMO ' END
         || CASE MOD(level, 5) WHEN 0 THEN 'POLISHED TIN' WHEN 1 THEN 'BRUSHED BRASS'
                               WHEN 2 THEN 'PLATED STEEL' WHEN 3 THEN 'ANODIZED COPPER' ELSE 'BURNISHED NICKEL' END,
       ORA_HASH(level, 49, 4) + 1,
       CASE MOD(level, 4) WHEN 0 THEN 'SM BOX' WHEN 1 THEN 'MED PACK' WHEN 2 THEN 'LG CASE' ELSE 'JUMBO JAR' END,
       ROUND(900 + MOD(level, 1000) + MOD(level, 100) / 100, 2),
       'part comment'
FROM dual CONNECT BY level <= 20000;

INSERT INTO customer
SELECT level,
       'Customer#' || LPAD(level, 9, '0'),
       'Addr ' || ORA_HASH(level, 999999, 5),
       MOD(level, 25),
       LPAD(MOD(level, 25) + 10, 2, '0') || '-' || LPAD(ORA_HASH(level, 999, 6), 3, '0') || '-' || LPAD(ORA_HASH(level, 9999, 7), 4, '0'),
       ROUND(ORA_HASH(level, 1099998, 8) / 100 - 999.99, 2),
       CASE MOD(level, 5) WHEN 0 THEN 'AUTOMOBILE' WHEN 1 THEN 'BUILDING' WHEN 2 THEN 'FURNITURE'
                          WHEN 3 THEN 'HOUSEHOLD' ELSE 'MACHINERY' END,
       -- every 10th customer gets '' which Oracle silently stores as NULL
       CASE WHEN MOD(level, 10) = 0 THEN '' ELSE 'customer comment ' || level END,
       -- offset zones, not region names: python-oracledb thin mode cannot
       -- decode named zones (DPY-3022)
       FROM_TZ(CAST(DATE '2015-01-01' + ORA_HASH(level, 3000, 9) + ORA_HASH(level, 86399, 10) / 86400 AS TIMESTAMP),
               CASE MOD(level, 3) WHEN 0 THEN '+07:00' WHEN 1 THEN '+00:00' ELSE '-05:00' END)
FROM dual CONNECT BY level <= 15000;
COMMIT;

INSERT /*+ APPEND */ INTO orders
  (o_orderkey, o_custkey, o_orderstatus, o_totalprice, o_orderdate, o_orderpriority,
   o_clerk, o_shippriority, o_comment, o_metadata)
SELECT level * 4,
       ORA_HASH(level, 14999, 11) + 1,
       CASE MOD(level, 3) WHEN 0 THEN 'F' WHEN 1 THEN 'O' ELSE 'P' END,
       ROUND(1000 + ORA_HASH(level, 50000000, 12) / 100, 2),
       -- DATE with a time-of-day part: Oracle DATE is really a datetime
       DATE '1992-01-01' + ORA_HASH(level, 2405, 13) + ORA_HASH(level, 23, 14) / 24,
       CASE MOD(level, 5) WHEN 0 THEN '1-URGENT' WHEN 1 THEN '2-HIGH' WHEN 2 THEN '3-MEDIUM'
                          WHEN 3 THEN '4-NOT SPECIFIED' ELSE '5-LOW' END,
       'Clerk#' || LPAD(ORA_HASH(level, 999, 15) + 1, 9, '0'),
       0,
       'order comment ' || level,
       CASE WHEN MOD(level, 20) = 0 THEN NULL ELSE
         '{"channel":"' || CASE MOD(ORA_HASH(level, 99, 16), 4) WHEN 0 THEN 'web' WHEN 1 THEN 'mobile'
                                                                WHEN 2 THEN 'store' ELSE 'partner' END
         || '","fulfilment":{"warehouse":"WH-' || (MOD(level, 5) + 1)
         || '","express":' || CASE WHEN MOD(level, 7) = 0 THEN 'true' ELSE 'false' END || '}}'
       END
FROM dual CONNECT BY level <= 150000;
COMMIT;

INSERT /*+ APPEND */ INTO lineitem
SELECT o.o_orderkey,
       ORA_HASH(o.o_orderkey * 10 + g.n, 19999, 17) + 1,
       ORA_HASH(o.o_orderkey * 10 + g.n, 999, 18) + 1,
       g.n,
       ORA_HASH(o.o_orderkey * 10 + g.n, 49, 19) + 1,
       ROUND((ORA_HASH(o.o_orderkey * 10 + g.n, 49, 19) + 1) * (900 + MOD(o.o_orderkey + g.n, 1000)), 2),
       MOD(o.o_orderkey + g.n, 11) / 100,
       MOD(o.o_orderkey + g.n, 9) / 100,
       CASE WHEN TRUNC(o.o_orderdate) + g.n > DATE '1995-06-17' THEN 'N'
            WHEN MOD(o.o_orderkey + g.n, 2) = 0 THEN 'R' ELSE 'A' END,
       CASE WHEN TRUNC(o.o_orderdate) + g.n > DATE '1995-06-17' THEN 'O' ELSE 'F' END,
       TRUNC(o.o_orderdate) + 1 + ORA_HASH(o.o_orderkey * 10 + g.n, 120, 20),
       TRUNC(o.o_orderdate) + 30 + ORA_HASH(o.o_orderkey * 10 + g.n, 60, 21),
       TRUNC(o.o_orderdate) + 2 + ORA_HASH(o.o_orderkey * 10 + g.n, 150, 22),
       CASE MOD(o.o_orderkey + g.n, 4) WHEN 0 THEN 'DELIVER IN PERSON' WHEN 1 THEN 'COLLECT COD'
                                       WHEN 2 THEN 'NONE' ELSE 'TAKE BACK RETURN' END,
       CASE MOD(o.o_orderkey + g.n, 7) WHEN 0 THEN 'AIR' WHEN 1 THEN 'REG AIR' WHEN 2 THEN 'RAIL'
                                       WHEN 3 THEN 'SHIP' WHEN 4 THEN 'TRUCK' WHEN 5 THEN 'MAIL' ELSE 'FOB' END,
       'lineitem comment'
FROM orders o
JOIN (SELECT level AS n FROM dual CONNECT BY level <= 7) g
  ON g.n <= MOD(o.o_orderkey / 4, 7) + 1;
COMMIT;

CREATE MATERIALIZED VIEW daily_order_summary
  BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND AS
SELECT TRUNC(o_orderdate) AS order_day,
       o_orderpriority,
       COUNT(*)          AS order_count,
       SUM(o_totalprice) AS daily_revenue
FROM orders
GROUP BY TRUNC(o_orderdate), o_orderpriority;

COMMENT ON TABLE orders IS 'Customer orders. o_metadata is JSON (channel, fulfilment).';
COMMENT ON COLUMN orders.o_orderyear IS 'Virtual column derived from o_orderdate';

BEGIN
  DBMS_STATS.GATHER_SCHEMA_STATS('TPCH');
END;
/

EXIT;

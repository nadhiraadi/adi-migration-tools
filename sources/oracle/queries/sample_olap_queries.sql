-- Sample OLAP queries for the Oracle TPCH schema (Oracle SQL dialect).
-- Classic TPC-H patterns plus queries that hit Oracle-specific features
-- (DATE with time part, JSON in a CLOB, virtual column, materialized view,
-- CHAR padding, ROWNUM / FETCH FIRST, NVL / DECODE).
--
-- The dashboard substitutes this file into the step-1 prompt, where the
-- agent uses it to choose ORDER BY keys, partitioning, and codecs.

-- 1. Revenue by ship date and priority — the bread-and-butter rollup.
SELECT l.l_shipdate,
       o.o_orderpriority,
       COUNT(*)                                   AS line_count,
       SUM(l.l_extendedprice * (1 - l.l_discount)) AS revenue
FROM lineitem l
JOIN orders o ON l.l_orderkey = o.o_orderkey
WHERE l.l_shipdate BETWEEN DATE '1994-01-01' AND DATE '1994-12-31'
GROUP BY l.l_shipdate, o.o_orderpriority
ORDER BY l.l_shipdate, o.o_orderpriority;

-- 2. Top customers by lifetime revenue — Oracle FETCH FIRST, TRIM on CHAR.
SELECT c.c_custkey,
       c.c_name,
       TRIM(n.n_name)       AS nation,
       COUNT(o.o_orderkey)  AS order_count,
       SUM(o.o_totalprice)  AS lifetime_revenue
FROM orders o
JOIN customer c ON o.o_custkey = c.c_custkey
JOIN nation   n ON c.c_nationkey = n.n_nationkey
GROUP BY c.c_custkey, c.c_name, n.n_name
ORDER BY lifetime_revenue DESC
FETCH FIRST 50 ROWS ONLY;

-- 3. JSON extraction from a CLOB — JSON_VALUE becomes JSONExtract* or a
--    typed column if the agent extracted hot keys.
SELECT JSON_VALUE(o_metadata, '$.channel')              AS channel,
       JSON_VALUE(o_metadata, '$.fulfilment.warehouse') AS warehouse,
       COUNT(*)                                         AS order_count,
       SUM(o_totalprice)                                AS revenue
FROM orders
WHERE o_orderdate >= DATE '1995-01-01'
GROUP BY JSON_VALUE(o_metadata, '$.channel'), JSON_VALUE(o_metadata, '$.fulfilment.warehouse')
ORDER BY revenue DESC;

-- 4. Hourly order pattern — Oracle DATE carries a time; TO_CHAR / TRUNC.
SELECT TO_CHAR(o_orderdate, 'HH24')  AS order_hour,
       TRUNC(o_orderdate, 'MM')      AS order_month,
       COUNT(*)                      AS orders
FROM orders
WHERE o_orderdate >= DATE '1996-01-01' AND o_orderdate < DATE '1996-04-01'
GROUP BY TO_CHAR(o_orderdate, 'HH24'), TRUNC(o_orderdate, 'MM')
ORDER BY order_month, order_hour;

-- 5. Top 3 priorities per year — reads the VIRTUAL column o_orderyear and
--    filters an analytic function via an inline view.
SELECT o_orderyear, o_orderpriority, revenue, revenue_rank
FROM (
  SELECT o_orderyear,
         o_orderpriority,
         SUM(o_totalprice) AS revenue,
         RANK() OVER (PARTITION BY o_orderyear ORDER BY SUM(o_totalprice) DESC) AS revenue_rank
  FROM orders
  GROUP BY o_orderyear, o_orderpriority
)
WHERE revenue_rank <= 3
ORDER BY o_orderyear, revenue_rank;

-- 6. Shipping mode mix with DECODE / NVL — Oracle-only functions.
SELECT TRIM(l_shipmode)                                AS ship_mode,
       DECODE(l_returnflag, 'R', 'returned', 'A', 'accepted', 'open') AS return_status,
       COUNT(*)                                        AS line_count,
       NVL(AVG(l_discount), 0)                         AS avg_discount
FROM lineitem
WHERE l_shipdate >= ADD_MONTHS(DATE '1997-01-01', -12)
GROUP BY TRIM(l_shipmode), DECODE(l_returnflag, 'R', 'returned', 'A', 'accepted', 'open')
ORDER BY line_count DESC;

-- 7. Pre-aggregated read against the materialized view.
SELECT order_day, o_orderpriority, order_count, daily_revenue
FROM daily_order_summary
WHERE order_day BETWEEN DATE '1995-01-01' AND DATE '1995-12-31'
ORDER BY order_day, o_orderpriority;

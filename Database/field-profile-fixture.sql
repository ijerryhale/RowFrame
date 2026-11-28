-- The East-only members exercise the sample cap and pagination without
-- changing the restricted West fixtures.
SET SESSION cte_max_recursion_depth = 1300;

INSERT INTO rowframe_fixture.order_event_types (event_type_id, event_type_name)
WITH RECURSIVE sample_numbers (n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM sample_numbers WHERE n < 1250
)
SELECT 18446744073709550000 + n,
       CASE WHEN n <= 2 THEN 'Shared hidden label' ELSE CONCAT('Hidden type ', LPAD(n, 4, '0')) END
FROM sample_numbers;

INSERT INTO rowframe_fixture.order_events (event_id, territory_id, event_type_id)
SELECT 10000 + (event_type_id - 18446744073709550000), 9007199254740995, event_type_id
FROM rowframe_fixture.order_event_types
WHERE event_type_id BETWEEN 18446744073709550001 AND 18446744073709551250;

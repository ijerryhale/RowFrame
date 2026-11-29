-- The extra statuses for customer 145 exercise the sample cap and pagination
-- outside the restricted analyst's assigned customers.
SET SESSION cte_max_recursion_depth = 1300;

INSERT INTO rowframe_fixture_cases.order_statuses (status_id, status_name)
WITH RECURSIVE sample_numbers (n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM sample_numbers WHERE n < 1250
)
SELECT 18446744073709550000 + n,
       CASE WHEN n <= 2 THEN 'Shared hidden label' ELSE CONCAT('Hidden type ', LPAD(n, 4, '0')) END
FROM sample_numbers;

INSERT INTO rowframe_fixture_cases.orders (order_number, customer_number, status_id)
SELECT 10000 + (status_id - 18446744073709550000), 145, status_id
FROM rowframe_fixture_cases.order_statuses
WHERE status_id BETWEEN 18446744073709550001 AND 18446744073709551250;

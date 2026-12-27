-- Run one with: npx wrangler d1 execute graphcode-usage --remote --command "SELECT ..."

-- name: daily
-- Installs whose app was open that day, and those that had created a loop since their last report.
SELECT day, SUM(active) AS active, SUM(creating) AS creating
FROM daily_installs GROUP BY day ORDER BY day DESC LIMIT 30;

-- name: weekly
-- ISO weeks, Monday to Sunday in UTC.
SELECT date(day, 'weekday 0', '-6 days') AS week_starting, SUM(first_this_week) AS active
FROM daily_installs GROUP BY week_starting ORDER BY week_starting DESC LIMIT 12;

-- name: monthly
SELECT substr(day, 1, 7) AS month, SUM(first_this_month) AS active
FROM daily_installs GROUP BY month ORDER BY month DESC LIMIT 12;

-- name: loops
SELECT day, backend, loops, installs
FROM daily_loops ORDER BY day DESC, loops DESC LIMIT 100;

-- name: versions
SELECT day, version, os, channel, active
FROM daily_installs ORDER BY day DESC, active DESC LIMIT 100;

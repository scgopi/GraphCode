# Usage counts Worker

Adds GraphCode's anonymous daily reports to daily totals in a D1 database. What is sent, and
what is never sent, is on the public page: [docs/usage-counts.md](../../docs/usage-counts.md).

`POST /v1/report` is the only thing it answers. There is no way to read anything out over HTTP.

| Rule | Where |
| --- | --- |
| Only the six agreed fields, with allowed values; anything else is refused whole | `src/report.js` |
| At most 1024 bytes a report, and 1000 loops per backend | `src/report.js`, `src/index.js` |
| Totals only, per UTC day; no row stands for one install | `migrations/` |
| No logs, and the sender's address is never read | `src/index.js`, `wrangler.toml` |
| 300 reports a minute per Cloudflare location, all senders together | `wrangler.toml` |

The limit is shared because one per sender would need the sender's address. Someone flooding a
location can therefore delay the reports of others there; those are sent again an hour later.

An answer of 204 means counted. Any other answer means that nothing was counted: the app tries
again an hour later after 429 or 5xx, and on the next day after anything else.

## Tests

```sh
cd Tools/usage-worker
node --test          # Node 22.13 or later, nothing to install
```

They run the real SQL and the example queries against SQLite. To try it in Cloudflare's own
runtime, without an account:

```sh
npx wrangler@4 d1 migrations apply graphcode-usage --local
npx wrangler@4 dev --local --port 8799
curl -i -H 'content-type: application/json' -d @test/report.json localhost:8799/v1/report
```

## Deploy

Everything fits the Workers Free plan: 100,000 requests and 100,000 written D1 rows a day. A
report writes one row, and one more per backend it names. Cloudflare's documents do not say
whether the rate limit binding is part of the free plan. If step 3 refuses it, delete the two
`ratelimits` blocks: the Worker runs without them.

1. Sign in and create the database. Put the `database_id` it prints into `wrangler.toml`.

   ```sh
   cd Tools/usage-worker
   npx wrangler@4 login
   npx wrangler@4 d1 create graphcode-usage
   ```

2. Create the tables.

   ```sh
   npx wrangler@4 d1 migrations apply graphcode-usage --remote
   ```

3. Deploy. This also creates the DNS record and the certificate of `usage.graphcode.app`, which
   must not have a record yet.

   ```sh
   npx wrangler@4 deploy
   ```

4. Check it. The first must answer 204 and the second 400. Then take the test report out again.

   ```sh
   U=https://usage.graphcode.app/v1/report
   curl -i -H 'content-type: application/json' -d @test/report.json $U
   curl -i -H 'content-type: application/json' -d '{"path":"/x"}' $U
   npx wrangler@4 d1 execute graphcode-usage --remote \
     --command "DELETE FROM daily_installs; DELETE FROM daily_loops"
   ```

5. In the Cloudflare dashboard, look at the Worker's Settings › Observability: logs must be off.

6. Switch the app on, in a pull request of its own:
   - set `liveEndpoint` in `graphcode/Sources/Features/Usage/UsageReporter.swift` to
     `URL(string: "https://usage.graphcode.app/v1/report")`, and change the test
     `nothingIsOfferedBeforeTheWorkerIsDeployed`;
   - take the "Not switched on yet" paragraph out of `docs/usage-counts.md`;
   - commit the `database_id`. It is not a secret.

   The first release with that change shows the notice, to existing installs too.

A new backend in `CLISessionBackendKind` has to be deployed here before the release that has it.
Until then reports that name it are refused, and the app keeps those counts for the next day.

## Queries

They are in [queries.sql](queries.sql): daily, weekly and monthly active installs, installs
creating loops, loops per backend, and versions in use. For example:

```sh
npx wrangler@4 d1 execute graphcode-usage --remote --command \
  "SELECT day, SUM(active) AS active, SUM(creating) AS creating
   FROM daily_installs GROUP BY day ORDER BY day DESC LIMIT 30"
```

Weekly and monthly numbers are sums of first reports, not of daily numbers. The newest week and
month grow until they end.

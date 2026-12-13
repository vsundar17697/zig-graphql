const path = require("node:path");

const [, , prefix, url] = process.argv;
const { serverAudits } = require(require.resolve("graphql-http", {
  paths: [path.resolve(prefix)],
}));

async function run() {
  const audits = serverAudits({
    url,
    fetchFn(input, init) {
      const headers = new Headers(init?.headers);
      headers.set("x-hasura-admin-secret", process.env.PGGQL_TEST_HTTP_AUDIT_SECRET);
      return fetch(input, { ...init, headers, signal: AbortSignal.timeout(5000) });
    },
  });

  const counts = { ok: 0, notice: 0, warn: 0, error: 0 };
  for (const audit of audits) {
    const result = await audit.fn();
    counts[result.status]++;
    if (result.status !== "ok") {
      console.log(`${result.status}: ${audit.name} — ${result.reason}`);
    }
  }
  console.log("GraphQL HTTP audit", counts);
  if (counts.error > 0) process.exitCode = 1;
}

run().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

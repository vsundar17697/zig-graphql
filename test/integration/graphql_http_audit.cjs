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
  await checkSchema();
}

// graphql-js rebuilds the schema from introspection and validates it, the
// introspection types included, as code generators do.
async function checkSchema() {
  const graphql = require(require.resolve("graphql", { paths: [path.resolve(prefix)] }));
  const response = await fetch(url, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-hasura-admin-secret": process.env.PGGQL_TEST_HTTP_AUDIT_SECRET,
    },
    body: JSON.stringify({ query: graphql.getIntrospectionQuery() }),
    signal: AbortSignal.timeout(5000),
  });
  const { data, errors } = await response.json();
  if (errors) throw new Error("introspection failed: " + errors[0].message);
  const listed = new Set(data.__schema.types.map((type) => type.name));
  for (const name of ["__Schema", "__Type", "__Field", "__TypeKind", "__Directive"]) {
    if (!listed.has(name)) throw new Error("introspection does not list " + name);
  }
  const problems = graphql.validateSchema(graphql.buildClientSchema(data));
  if (problems.length) throw new Error("invalid schema: " + problems[0].message);
  console.log("graphql-js accepted the introspected schema", listed.size, "types");
}

run().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

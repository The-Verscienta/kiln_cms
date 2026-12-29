// @ts-check
// The suite's own database, for what no page can bring about: a table that
// can't be read, a role that ends in a few seconds. The same settings as
// config/e2e.exs.
const { execFileSync, spawn } = require("node:child_process");
const path = require("node:path");

const checkout = path
  .basename(path.resolve(__dirname, "../.."))
  .toLowerCase()
  .replace(/[^a-z0-9_]/g, "_")
  .slice(0, 40);

const env = process.env;
const options = { env: { ...env, PGPASSWORD: env.POSTGRES_PASSWORD || "postgres" } };
const psql = [
  ...["-h", env.POSTGRES_HOST || "localhost", "-U", env.POSTGRES_USER || "postgres"],
  ...["-d", env.POSTGRES_DB || `kiln_cms_e2e_${checkout}`],
  ...["-X", "-q", "-v", "ON_ERROR_STOP=1"],
];

function sql(statement) {
  execFileSync("psql", [...psql, "-c", statement], { ...options, stdio: "pipe" });
}

// Whoever reads `table` waits, until the function this gives is called.
function lock(table) {
  const session = spawn("psql", psql, { ...options, stdio: ["pipe", "ignore", "ignore"] });
  session.stdin.write(`BEGIN; LOCK TABLE ${table} IN ACCESS EXCLUSIVE MODE;\n`);
  return () => session.stdin.end("COMMIT;\n");
}

// Fails unless somebody does.
const expectWaiting = table =>
  sql(`SELECT 1 / count(*) FROM pg_locks
       WHERE NOT granted AND relation = '${table}'::regclass`);

module.exports = { sql, lock, expectWaiting };

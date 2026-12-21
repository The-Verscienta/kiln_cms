// @ts-check
// The suite's own database, for what no page can bring about: a table that
// can't be read, a role that ends in a few seconds. The same settings as
// config/e2e.exs.
const { execFileSync } = require("node:child_process");
const path = require("node:path");

const checkout = path
  .basename(path.resolve(__dirname, "../.."))
  .toLowerCase()
  .replace(/[^a-z0-9_]/g, "_")
  .slice(0, 40);

function sql(statement) {
  const env = process.env;
  execFileSync(
    "psql",
    [
      ...["-h", env.POSTGRES_HOST || "localhost", "-U", env.POSTGRES_USER || "postgres"],
      ...["-d", env.POSTGRES_DB || `kiln_cms_e2e_${checkout}`],
      ...["-X", "-q", "-v", "ON_ERROR_STOP=1", "-c", statement],
    ],
    { env: { ...env, PGPASSWORD: env.POSTGRES_PASSWORD || "postgres" }, stdio: "pipe" },
  );
}

module.exports = { sql };

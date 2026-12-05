// Local test only: runs one SQL file the way the Supabase admin workflow's
// `sql` command does (claude-built-apps platform/supabase-admin.mjs, runFile):
// the whole text as one query on a fresh connection, then only the returned
// rows are printed (at most 50), never NOTICEs; an error is shown cut to 300
// characters, as the workflow's api() cuts the response body.
//
//   node as-runner.mjs <database url> <file.sql>
//
// Exits 1 on an error.
import { createRequire } from "node:module";
import fs from "node:fs";

const [url, file] = process.argv.slice(2);
if (!url || !file) {
  console.error("usage: node as-runner.mjs <database url> <file.sql>");
  process.exit(2);
}
if (!["localhost", "127.0.0.1", "::1"].includes(new URL(url).hostname)) {
  console.error("as-runner runs against a local database only");
  process.exit(2);
}
const require = createRequire(import.meta.url);
const { Client } = require("pg");
const client = new Client({ connectionString: url });
await client.connect();
let code = 0;
try {
  const res = await client.query(fs.readFileSync(file, "utf8"));
  const all = Array.isArray(res) ? res : [res];
  const last = [...all].reverse().find((r) => r.rows && r.rows.length) ?? { rows: [] };
  console.log(`Done. ${last.rows.length} row(s) returned.`);
  for (const row of last.rows.slice(0, 50)) console.log(`  ${Object.values(row).join(" | ")}`);
} catch (e) {
  const message = String(e.message);
  console.log(`ERROR (${message.length} characters): ${message.slice(0, 300)}`);
  code = 1;
} finally {
  await client.end();
}
process.exit(code);

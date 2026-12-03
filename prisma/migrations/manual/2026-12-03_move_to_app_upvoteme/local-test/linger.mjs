// Local test only: a client that runs one read-only file (precheck.sql or
// postcheck.sql) as one query and then keeps its connection open, as a
// runner that pools connections might. The file's transaction is never
// committed, so without its idle timeout the connection would keep shared
// locks on the eight tables and migrate.sql or rollback.sql could not lock.
//
//   node linger.mjs <database url> <file.sql> <keep_ms>
//
// After keep_ms it reports whether the server ended the session.
import { createRequire } from "node:module";
import fs from "node:fs";

const [url, file, keepMs = "8000"] = process.argv.slice(2);
if (!url || !file) {
  console.error("usage: node linger.mjs <database url> <file.sql> <keep_ms>");
  process.exit(2);
}
if (!["localhost", "127.0.0.1", "::1"].includes(new URL(url).hostname)) {
  console.error("linger runs against a local database only");
  process.exit(2);
}
const require = createRequire(import.meta.url);
const { Client } = require("pg");
const client = new Client({ connectionString: url });
let ended = "";
client.on("error", (e) => {
  ended = String(e.message);
});
await client.connect();
await client.query(fs.readFileSync(file, "utf8"));
await new Promise((r) => setTimeout(r, Number(keepMs)));
let state;
try {
  await client.query("select 1");
  state = "still open after " + keepMs + " ms";
} catch (e) {
  state = "ended by the server (" + (ended || String(e.message)).slice(0, 90) + ")";
}
console.log(`linger ${file.split("/").pop()}: ${state}`);
await client.end().catch(() => {});

// Local test only: steady writes from one app client while one of the move's
// SQL files runs, to see what visitors would see during the release.
//
//   node live-check.mjs <generated client dir> <database url> <file.sql>
//
// Four workers repeat what visitors do (create a topic, comment, vote twice,
// a batch that updates the topic and counts its comments, read it, a sign-in
// code row, then delete the topic, which cascades parent first) on one pool
// that stays open across the change, like a running server. After 1.5 s the
// SQL file is sent as one query on its own connection, as the Supabase admin
// workflow sends it; 1.5 s later the workers stop. Prints the file's result
// (or its error) and the app's errors and slowest round; exits 1 if any app
// call failed. Every row it writes is deleted again.
import { createRequire } from "node:module";
import fs from "node:fs";
import path from "node:path";

const [clientDir, url, sqlFile] = process.argv.slice(2);
if (!clientDir || !url || !sqlFile) {
  console.error("usage: node live-check.mjs <generated client dir> <database url> <file.sql>");
  process.exit(2);
}
if (!["localhost", "127.0.0.1", "::1"].includes(new URL(url).hostname)) {
  console.error("live-check runs against a local database only");
  process.exit(2);
}
const require = createRequire(import.meta.url);
const { PrismaClient } = require(path.resolve(clientDir));
const { PrismaPg } = require("@prisma/adapter-pg");
const { Client, Pool } = require("pg");

const pool = new Pool({ connectionString: url, max: 4 });
const prisma = new PrismaClient({ adapter: new PrismaPg(pool) });
let rounds = 0;
let slowest = 0;
let stop = false;
const errors = [];

async function round(k, i) {
  const code = `live${k}x${i}x${Math.random().toString(36).slice(2, 8)}`;
  const t = await prisma.topic.create({ data: { title: "live", shortCode: code, adminCode: `a${code}` } });
  const c = await prisma.comment.create({ data: { topicId: t.id, authorName: "x", body: "y" } });
  const where = { commentId_voterKey: { commentId: c.id, voterKey: "k" } };
  await prisma.vote.upsert({ where, create: { commentId: c.id, voterKey: "k", value: 1 }, update: { value: -1 } });
  await prisma.vote.upsert({ where, create: { commentId: c.id, voterKey: "k", value: 1 }, update: { value: -1 } });
  await prisma.$transaction([
    prisma.topic.update({ where: { id: t.id }, data: { lastActivityAt: new Date() } }),
    prisma.comment.count({ where: { topicId: t.id } }),
  ]);
  await prisma.topic.findUnique({ where: { shortCode: code }, include: { comments: { include: { votes: true } } } });
  const token = { identifier: `Sign-in code live-${code}@example.com b`, token: code, expires: new Date(Date.now() + 60000) };
  await prisma.verificationToken.createMany({ data: [token], skipDuplicates: true });
  await prisma.verificationToken.deleteMany({ where: { identifier: token.identifier } });
  await prisma.topic.delete({ where: { id: t.id } });
}

async function worker(k) {
  for (let i = 0; !stop; i++) {
    const t0 = Date.now();
    try {
      await round(k, i);
      rounds++;
    } catch (e) {
      errors.push(String(e.message).replace(/\s+/g, " ").slice(-200));
    }
    slowest = Math.max(slowest, Date.now() - t0);
  }
}

async function runFile() {
  const c = new Client({ connectionString: url });
  await c.connect();
  try {
    const res = await c.query(fs.readFileSync(sqlFile, "utf8"));
    const all = Array.isArray(res) ? res : [res];
    const last = [...all].reverse().find((r) => r.rows && r.rows.length);
    const first = last ? Object.values(last.rows[0]).join(" | ") : "(no rows)";
    return `ok: ${first.length > 150 ? `${first.slice(0, 55)} ... ${first.slice(-90)}` : first}`;
  } catch (e) {
    return `error: ${String(e.message).slice(0, 160)}`;
  } finally {
    await c.end();
  }
}

const workers = [0, 1, 2, 3].map(worker);
await new Promise((r) => setTimeout(r, 1500));
const sqlResult = await runFile();
await new Promise((r) => setTimeout(r, 1500));
stop = true;
await Promise.all(workers);
await prisma.$disconnect();
await pool.end();
console.log(JSON.stringify({ file: path.basename(sqlFile), sql: sqlResult, rounds, appErrors: errors.length, sample: errors.slice(0, 2), slowestRoundMs: slowest }));
process.exit(errors.length ? 1 : 0);

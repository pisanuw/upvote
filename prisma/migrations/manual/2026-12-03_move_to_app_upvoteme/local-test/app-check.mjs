// Local test only: runs the database calls UpvoteMe makes (NextAuth's Prisma
// adapter, topics, comments, vote upsert and aggregate, attachments,
// sign-in code rows with ON CONFLICT DO NOTHING, cascading deletes) with one
// generated Prisma client against a local database, the way src/lib/prisma.ts
// connects (pg Pool + PrismaPg, no schema option).
//
//   node app-check.mjs <generated client dir> <database url>
//
// Prints the schema the client's SQL names and what each call returned;
// exits 1 on the first failure. It writes and then deletes its own rows only.
import { createRequire } from "node:module";
import path from "node:path";

const [clientDir, url] = process.argv.slice(2);
if (!clientDir || !url) {
  console.error("usage: node app-check.mjs <generated client dir> <database url>");
  process.exit(2);
}
const host = new URL(url).hostname;
if (!["localhost", "127.0.0.1", "::1", ""].includes(host)) {
  console.error(`app-check runs against a local database only, not ${host}`);
  process.exit(2);
}

const require = createRequire(import.meta.url);
const { PrismaClient } = require(path.resolve(clientDir));
const { PrismaPg } = require("@prisma/adapter-pg");
const { PrismaAdapter } = require("@next-auth/prisma-adapter");
const { Pool } = require("pg");

const pool = new Pool({ connectionString: url });
const prisma = new PrismaClient({ adapter: new PrismaPg(pool), log: [{ emit: "event", level: "query" }] });
const tables = new Set();
let onConflict = 0;
prisma.$on("query", (e) => {
  if (/ON CONFLICT/i.test(e.query)) onConflict += 1;
  for (const m of e.query.matchAll(/"([a-z_]+)"\."(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"/g)) {
    tables.add(`${m[1]}.${m[2]}`);
  }
});

const run = Math.random().toString(36).slice(2, 8);
const results = {};
const step = async (name, fn) => {
  try {
    results[name] = await fn();
  } catch (e) {
    console.error(`FAIL ${name}: ${e.message}`);
    await prisma.$disconnect();
    await pool.end();
    process.exit(1);
  }
};

const adapter = PrismaAdapter(prisma);
let user;
await step("adapter.createUser", async () => {
  user = await adapter.createUser({ email: `check-${run}@example.com`, emailVerified: null, name: "Check" });
  return user.id ? "ok" : "no id";
});
await step("adapter.linkAccount", async () => {
  await adapter.linkAccount({ userId: user.id, type: "oauth", provider: "supabase", providerAccountId: `p-${run}` });
  const u = await adapter.getUserByAccount({ provider: "supabase", providerAccountId: `p-${run}` });
  return u?.id === user.id ? "ok" : "not found";
});
await step("adapter.session", async () => {
  await adapter.createSession({ sessionToken: `s-${run}`, userId: user.id, expires: new Date(Date.now() + 86400000) });
  const found = await adapter.getSessionAndUser(`s-${run}`);
  await adapter.deleteSession(`s-${run}`);
  return found?.user.id === user.id ? "ok" : "not found";
});
await step("verificationToken.createMany skipDuplicates", async () => {
  const row = { identifier: `Sign-in code check-${run}@example.com b`, token: `t-${run}`, expires: new Date(Date.now() + 600000) };
  const first = await prisma.verificationToken.createMany({ data: [row], skipDuplicates: true });
  const second = await prisma.verificationToken.createMany({ data: [row], skipDuplicates: true });
  const taken = await prisma.verificationToken.deleteMany({ where: { identifier: row.identifier, token: row.token } });
  return `${first.count} then ${second.count}, deleted ${taken.count}`;
});
let topic;
await step("topic.create", async () => {
  topic = await prisma.topic.create({
    data: { title: `Check ${run}`, shortCode: `s${run}`, adminCode: `a${run}`, adminOwnerUserId: user.id },
  });
  return topic.createdAt instanceof Date ? "ok, createdAt from the database default" : "no createdAt";
});
let comment;
await step("comment.create + reply", async () => {
  comment = await prisma.comment.create({ data: { topicId: topic.id, authorName: "A", body: "first" } });
  await prisma.comment.create({ data: { topicId: topic.id, parentId: comment.id, authorName: "B", body: "reply" } });
  return "ok";
});
await step("vote.upsert twice", async () => {
  const where = { commentId_voterKey: { commentId: comment.id, voterKey: `k-${run}` } };
  await prisma.vote.upsert({ where, update: { value: 1 }, create: { commentId: comment.id, voterKey: `k-${run}`, voterUserId: user.id, value: 1 } });
  await prisma.vote.upsert({ where, update: { value: -1 }, create: { commentId: comment.id, voterKey: `k-${run}`, voterUserId: user.id, value: -1 } });
  await prisma.vote.create({ data: { commentId: comment.id, voterKey: `k2-${run}`, value: 1 } });
  const agg = await prisma.vote.aggregate({ where: { commentId: comment.id }, _sum: { value: true } });
  return `sum ${agg._sum.value}`;
});
await step("attachment.createMany", async () => {
  const r = await prisma.attachment.createMany({
    data: [{ commentId: comment.id, fileName: "f.txt", mimeType: "text/plain", sizeBytes: 3, storageBucket: "b", storagePath: `p/${run}` }],
  });
  return `${r.count}`;
});
await step("topic.update + read with _count", async () => {
  await prisma.topic.update({ where: { id: topic.id }, data: { lastActivityAt: new Date() } });
  const t = await prisma.topic.findUnique({
    where: { shortCode: `s${run}` },
    include: { comments: { include: { _count: { select: { votes: true, attachments: true } }, attachments: true } }, adminOwner: true },
  });
  return `${t.comments.length} comments, counts ${t.comments.map((c) => `${c._count.votes}/${c._count.attachments}`).join(" ")}`;
});
await step("vote.deleteMany", async () => {
  const r = await prisma.vote.deleteMany({ where: { commentId: comment.id, voterKey: `k2-${run}` } });
  return `${r.count}`;
});
await step("topic.deleteMany cascades", async () => {
  const r = await prisma.topic.deleteMany({ where: { id: topic.id } });
  const left = await prisma.comment.count({ where: { topicId: topic.id } });
  const votes = await prisma.vote.count({ where: { commentId: comment.id } });
  const files = await prisma.attachment.count({ where: { commentId: comment.id } });
  return `${r.count} topic, left: ${left} comments, ${votes} votes, ${files} attachments`;
});
await step("adapter.deleteUser cascades", async () => {
  await adapter.deleteUser(user.id);
  const accounts = await prisma.account.count({ where: { userId: user.id } });
  return `left: ${accounts} accounts`;
});

console.log(JSON.stringify({ sqlNames: [...tables].sort(), onConflictStatements: onConflict, results }, null, 2));
await prisma.$disconnect();
await pool.end();

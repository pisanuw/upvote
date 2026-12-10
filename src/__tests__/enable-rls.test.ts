// Every table Prisma creates for UpvoteMe gets row level security and loses
// the Data API's grants through prisma/migrations/manual/enable_rls.sql
// (docs/schema-move.md, "Afterwards"). `prisma db push` creates a new table
// with row level security off, so a model added without a line there would
// go unnoticed: this test fails instead.
import { describe, it, expect } from "vitest";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { Prisma } from "@prisma/client";

const root = resolve(__dirname, "../..");
const SCHEMA = readFileSync(join(root, "prisma/schema.prisma"), "utf8");
const RLS_SQL = readFileSync(join(root, "prisma/migrations/manual/enable_rls.sql"), "utf8");
const APP_SCHEMA = "app_upvoteme";
const DATA_API_ROLES = ["public", "anon", "authenticated", "service_role"];

type Table = { model: string; schema: string | null; table: string };

/** Each model in a Prisma schema with its table: @@map's name, else the model's. */
function modelTables(prismaSchema: string): Table[] {
  const text = prismaSchema.replace(/\/\/.*$/gm, "");
  return [...text.matchAll(/^\s*model\s+(\w+)\s*\{([\s\S]*?)^\s*\}/gm)].map(([, model, body]) => ({
    model,
    schema: body.match(/@@schema\(\s*"([^"]+)"\s*\)/)?.[1] ?? null,
    table: body.match(/@@map\(\s*"([^"]+)"\s*\)/)?.[1] ?? model,
  }));
}

/** The statements of an SQL file, without -- comments, whitespace folded. */
function statements(sql: string): string[] {
  return sql
    .replace(/--.*$/gm, "")
    .split(";")
    .map((s) => s.replace(/\s+/g, " ").trim())
    .filter(Boolean);
}

const ident = (s: string) => (s.startsWith('"') ? s.slice(1, -1) : s.toLowerCase());

/** "schema.table" for each `alter table ... enable row level security`. */
function rlsTables(sql: string): Set<string> {
  const found = new Set<string>();
  for (const st of statements(sql)) {
    const m = st.match(/^alter table (?:only )?("[^"]+"|\w+)\.("[^"]+"|\w+) enable row level security$/i);
    if (m) found.add(`${ident(m[1])}.${ident(m[2])}`);
  }
  return found;
}

/** The models whose table has no row level security statement. */
function missingRls(prismaSchema: string, sql: string): string[] {
  const rls = rlsTables(sql);
  return modelTables(prismaSchema)
    .filter((t) => !rls.has(`${t.schema ?? "public"}.${t.table}`))
    .map((t) => t.model);
}

/** True when the file revokes every table and the schema itself from each Data API role. */
function revokesAll(sql: string, schema: string): boolean {
  const sts = statements(sql).map((s) => s.toLowerCase());
  const has = (prefix: string) =>
    sts.some((s) => {
      if (!s.startsWith(prefix)) return false;
      const roles = s.slice(prefix.length).split(",").map((r) => r.trim());
      return DATA_API_ROLES.every((r) => roles.includes(r));
    });
  return (
    has(`revoke all on all tables in schema ${schema} from `) && has(`revoke all on schema ${schema} from `)
  );
}

describe("enable_rls.sql covers every Prisma model", () => {
  const tables = modelTables(SCHEMA);

  it("reads the same models as the generated Prisma client", () => {
    const fromClient = Prisma.dmmf.datamodel.models.map((m) => ({
      model: m.name,
      schema: m.schema ?? null,
      table: m.dbName ?? m.name,
    }));
    expect(tables).toEqual(fromClient);
    expect(tables.length).toBeGreaterThanOrEqual(8);
  });

  it("every model is in app_upvoteme", () => {
    expect(tables.filter((t) => t.schema !== APP_SCHEMA)).toEqual([]);
  });

  it("every model's table has row level security in enable_rls.sql", () => {
    expect(missingRls(SCHEMA, RLS_SQL)).toEqual([]);
  });

  it("every row level security line names a model's table (none left from a removed or renamed one)", () => {
    const expected = new Set(tables.map((t) => `${t.schema}.${t.table}`));
    expect([...rlsTables(RLS_SQL)].filter((t) => !expected.has(t))).toEqual([]);
  });

  it("the file takes all table and schema access from the Data API roles", () => {
    expect(revokesAll(RLS_SQL, APP_SCHEMA)).toBe(true);
  });
});

describe("the check itself", () => {
  const twoModels = `
    model Topic {
      id String @id
      @@schema("app_upvoteme")
    }
    // model Ghost { }
    model Poll {
      id String @id
      @@map("poll_items")
      @@schema("app_upvoteme")
    }
  `;

  it("finds a model added without a line (the case it guards)", () => {
    const sql = 'alter table app_upvoteme."Topic" enable row level security;';
    expect(missingRls(twoModels, sql)).toEqual(["Poll"]);
  });

  it("passes when each table has its line, and follows @@map", () => {
    const sql = `
      alter table app_upvoteme."Topic"      enable row level security;
      ALTER TABLE app_upvoteme."poll_items" ENABLE ROW LEVEL SECURITY;
    `;
    expect(missingRls(twoModels, sql)).toEqual([]);
  });

  it("does not count a commented-out line, another schema, or a disable", () => {
    const sql = `
      -- alter table app_upvoteme."Topic" enable row level security;
      alter table public."poll_items" enable row level security;
      alter table app_upvoteme."Topic" disable row level security;
    `;
    expect(missingRls(twoModels, sql)).toEqual(["Topic", "Poll"]);
  });

  it("names are case-sensitive only when quoted, as in PostgreSQL", () => {
    expect(rlsTables('alter table app_upvoteme."Topic" enable row level security')).toEqual(
      new Set(["app_upvoteme.Topic"]),
    );
    expect(rlsTables("alter table APP_UPVOTEME.Topic enable row level security")).toEqual(
      new Set(["app_upvoteme.topic"]),
    );
  });

  it("a revoke that leaves out a Data API role does not count", () => {
    const partial =
      "revoke all on all tables in schema app_upvoteme from public, anon, authenticated;" +
      "revoke all on schema app_upvoteme from public, anon, authenticated, service_role;";
    expect(revokesAll(partial, APP_SCHEMA)).toBe(false);
  });
});

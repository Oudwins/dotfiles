import { Marked } from "marked";
import { z } from "zod";

export type Pr = {
  owner: string;
  repo: string;
  number: number;
  url: string;
  title: string;
  body: string;
  bodyHTML: string;
  author: string;
  baseRefName: string;
  headRefName: string;
  headOid: string;
  mergeBaseOid: string;
  // sha256 of GitHub's diff without its index lines, as pr-review-server computes it.
  diffHash?: string;
  additions: number;
  deletions: number;
  repoDir: string;
};

export type File = {
  path: string;
  oldPath: string;
  status: "added" | "deleted" | "modified" | "renamed";
  binary: boolean;
  hunks: string[];
};

// o and n are the old and new file line numbers.
export type Line = { t: "+" | "-" | " "; o?: number; n?: number; text: string };

export type Hunk = { id: string; path: string; header: string; context: string; lines: Line[] };

export const escapeHtml = (s: string) =>
  s.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");

// Raw HTML is escaped because tab text can quote PR content.
const marked = new Marked({ renderer: { html: ({ text }) => escapeHtml(text) } });
const markdown = z
  .string()
  .min(1)
  .transform((text) => marked.parse(text, { async: false }));

const text = z.string().min(1);
const changed = z.enum(["added", "modified", "removed", "unchanged"]);
const severity = z.enum(["high", "medium", "low"]);

// Filled by build.ts before parsing, so code references can be checked and
// resolved against the diff.
export const diff = new Map<string, Hunk>();

// A slice of a hunk, by new-file line numbers (old ones for pure deletions).
// Resolves to indices into the hunk's lines.
const ref = z
  .strictObject({ hunk: z.string(), lines: z.tuple([z.number().int(), z.number().int()]).optional() })
  .transform((value, ctx) => {
    const hunk = diff.get(value.hunk);
    if (!hunk) {
      ctx.addIssue({ code: "custom", message: `unknown hunk ${value.hunk}` });
      return z.NEVER;
    }
    if (!value.lines) return { hunk: value.hunk, from: 0, to: hunk.lines.length - 1 };
    const [start, end] = value.lines;
    const pick = (side: "n" | "o") =>
      hunk.lines.flatMap((line, i) => (line[side] != null && line[side] >= start && line[side] <= end ? [i] : []));
    const picked = pick("n").length ? pick("n") : pick("o");
    if (!picked.length) {
      ctx.addIssue({ code: "custom", message: `lines ${start}-${end} are not in ${value.hunk} (${hunk.header})` });
      return z.NEVER;
    }
    // Take the deletions a picked addition replaces.
    let from = picked[0];
    while (from > 0 && hunk.lines[from - 1].t === "-") from--;
    return { hunk: value.hunk, from, to: picked.at(-1)! };
  });
const refs = z.array(ref).default([]);

const hunkId = z.string().refine((id) => diff.has(id), { error: (issue) => `unknown hunk ${issue.input}` });

// Code the PR doesn't change, by line range at the head commit, or at the
// merge base for code the PR removes or replaces.
const excerpt = z.strictObject({
  path: text,
  lines: z.tuple([z.number().int().positive(), z.number().int().positive()]),
  side: z.enum(["head", "base"]).default("head"),
});

const typeField = z.strictObject({ name: text, type: text, ref: text.optional() });
const typeShape = {
  type: text.optional(),
  fields: z.array(typeField).default([]),
};
const typeSource = z.strictObject({
  path: text,
  line: z.number().int().positive(),
  side: z.enum(["head", "base"]).default("head"),
});
const typeDefinition = z.strictObject({
  id: text,
  name: text,
  source: typeSource,
  inline: z.boolean().default(true),
  ...typeShape,
  previous: z.strictObject(typeShape).optional(),
});

// A graph tab; `extra` adds fields to its nodes.
const graph = <Extra extends z.ZodRawShape, Root extends z.ZodRawShape>(extra: Extra, root: Root) =>
  z
    .strictObject({
      summary: markdown.optional(),
      nodes: z
        .array(
          z.strictObject({
            id: text,
            label: text,
            kind: text.optional(),
            group: text.optional(),
            changed,
            description: markdown,
            signature: text.optional(),
            pseudocode: z.array(z.string()).default([]),
            refs,
            ...extra,
          }),
        )
        .min(1),
      edges: z.array(z.strictObject({ from: text, to: text, label: text.optional() })).default([]),
      ...root,
    })
    .superRefine(({ nodes, edges }, ctx) => {
      const ids = new Set(nodes.map((node) => node.id));
      if (ids.size !== nodes.length) ctx.addIssue({ code: "custom", message: "node ids must be unique" });
      for (const edge of edges) {
        for (const end of [edge.from, edge.to]) {
          if (!ids.has(end)) ctx.addIssue({ code: "custom", message: `edge refers to unknown node ${end}` });
        }
      }
    });

const interfaces = graph(
  {
    tier: z.enum(["stored-or-wire", "cross-feature"]),
    previousSignature: text.optional(),
    types: z.array(z.strictObject({ id: text, expanded: z.array(text).default([]) })).default([]),
  },
  { types: z.array(typeDefinition).default([]) },
).superRefine(({ nodes, types }, ctx) => {
  const ids = new Set(types.map(type => type.id));
  if (ids.size !== types.length) ctx.addIssue({ code: "custom", message: "type ids must be unique" });
  for (const type of types) {
    for (const shape of [type, type.previous].filter(shape => shape != null)) {
      if (Boolean(shape.type) === Boolean(shape.fields.length)) {
        ctx.addIssue({ code: "custom", message: `${type.id}: provide either a resolved type or object fields` });
      }
      for (const field of shape.fields) {
        if (field.ref && !ids.has(field.ref)) {
          ctx.addIssue({ code: "custom", message: `${type.id}.${field.name}: unknown type ${field.ref}` });
        }
      }
    }
  }
  for (const node of nodes) {
    for (const ref of node.types) {
      if (!ids.has(ref.id)) ctx.addIssue({ code: "custom", message: `${node.id}: unknown type ${ref.id}` });
    }
  }
});

const findings = <Kind extends z.ZodType>(kind: Kind) =>
  z.strictObject({
    summary: markdown.optional(),
    items: z.array(z.strictObject({ title: text, kind, severity, note: markdown, refs })),
  });

// Tabs in display order. Required tabs must exist; the others appear only
// when their JSON file exists. Tabs without items are left out.
export const tabs = [
  {
    id: "at-a-glance",
    title: "At a glance",
    required: true,
    schema: z.strictObject({
      problem: markdown,
    }),
  },
  {
    id: "quick-view",
    title: "Quick view",
    required: true,
    schema: z.strictObject({
      summary: markdown.optional(),
      items: z.array(
        z.strictObject({
          concern: z.enum(["outside", "endpoints", "data", "security", "performance"]),
          title: text,
          note: markdown,
          flag: markdown.optional(),
          code: z.array(z.union([ref, excerpt])).min(1),
        }),
      ),
    }),
  },
  {
    id: "review",
    title: "Review",
    required: true,
    schema: z.strictObject({
      // Every hunk once, in reading order.
      hunks: z.array(hunkId).min(1),
      // Generated or mechanical hunks that start folded.
      folded: z.array(hunkId).default([]),
    }),
  },
  {
    id: "pseudocode",
    title: "Pseudocode",
    required: false,
    schema: z.strictObject({
      sections: z
        .array(
          z.strictObject({
            title: text,
            why: markdown,
            pseudocode: z.array(z.string()).min(1),
            hunks: z.array(hunkId).min(1),
          }),
        )
        .min(1),
    }),
  },
  { id: "architecture", title: "Architecture", required: false, schema: graph({}, {}) },
  {
    id: "data-model",
    title: "Data model",
    required: false,
    schema: z.strictObject({
      summary: markdown.optional(),
      entities: z
        .array(
          z.strictObject({
            name: text,
            kind: text.optional(),
            changed,
            description: markdown,
            fields: z
              .array(
                z.strictObject({
                  name: text,
                  type: text,
                  previousType: text.optional(),
                  change: changed,
                  note: text.optional(),
                }),
              )
              .default([]),
            usage: markdown.optional(),
            refs,
          }),
        )
        .min(1),
    }),
  },
  {
    id: "interfaces",
    title: "Interfaces",
    required: false,
    schema: interfaces,
  },
  {
    id: "code-smells",
    title: "Code smells",
    required: true,
    schema: findings(
      z.enum(["try-catch", "defensive-code", "loose-types", "indirection", "comments", "verbose", "data-mapping", "client-fetching", "async-waterfall", "other"]),
    ),
  },
  { id: "performance", title: "Performance", required: false, schema: findings(text.optional()) },
  { id: "risks", title: "Risks", required: true, schema: findings(text.optional()) },
] as const;

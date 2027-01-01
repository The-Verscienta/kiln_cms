import { describe, expect, it } from "vitest";

import {
  createClient,
  flattenDocument,
  isKilnError,
  isKilnHttpError,
  KilnConfigError,
  KilnHttpError,
  KilnNetworkError,
  KilnUnexpectedBodyError,
  refKey,
  resolve,
} from "../src/index.js";
import { emptyDoc, stubFetch } from "./helpers.js";

function client(stub: { fetchImpl: typeof globalThis.fetch }, apiKey?: string) {
  return createClient({ baseUrl: "https://cms.example.com", fetch: stub.fetchImpl, apiKey });
}

describe("list", () => {
  it("reads the /published feed by default and flattens the document", async () => {
    const stub = stubFetch({
      body: {
        data: [
          {
            id: "p1",
            type: "post",
            attributes: { title: "Hello" },
            relationships: {
              tags: { data: [{ type: "tag", id: "t1", meta: {} }] },
              category: { links: {} },
            },
          },
        ],
        included: [{ id: "t1", type: "tag", attributes: { name: "Elixir" } }],
        meta: { page: { total: 41 } },
      },
    });

    const { items, included, total } = await client(stub).list("posts");
    const call = stub.calls[0]!;

    expect(call.url.pathname).toBe("/api/json/posts/published");
    expect(call.url.searchParams.get("page[count]")).toBe("true");

    expect(total).toBe(41);
    const item = items[0]!;
    expect(item.id).toBe("p1");
    expect(item.title).toBe("Hello");
    expect(item.relationships.tags).toEqual([{ type: "tag", id: "t1" }]);
    // A relationship without a "data" key flattens to no refs.
    expect(item.relationships.category).toEqual([]);
    expect(included.get(refKey("tag", "t1"))?.name).toBe("Elixir");

    expect(resolve(item, "tags", included).map((tag) => tag.name)).toEqual(["Elixir"]);
  });

  it("published: false reads the plain (credential-widened) index", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    await client(stub).list("posts", { published: false });
    expect(stub.calls[0]!.url.pathname).toBe("/api/json/posts");
  });

  it("encodes filters, operators, nested relationship filters, sorts and pagination", async () => {
    const stub = stubFetch({ body: emptyDoc() });

    const { total } = await client(stub).list("entries", {
      filter: { type_name: "product", id: { in: ["a", "b"] }, tags: { slug: "sale" } },
      customFilter: { price: { lte: 10 } },
      sort: ["-published_at", "title"],
      customSort: ["-price"],
      include: ["tags", "category"],
      fields: { entry: ["title", "slug"] },
      limit: 5,
      offset: 10,
      count: false,
    });

    expect(total).toBeNull();

    const params = stub.calls[0]!.url.searchParams;
    expect(stub.calls[0]!.url.pathname).toBe("/api/json/entries/published");
    expect(params.get("filter[type_name]")).toBe("product");
    expect(params.getAll("filter[id][in][]")).toEqual(["a", "b"]);
    expect(params.get("filter[tags][slug]")).toBe("sale");
    expect(params.get("custom_filter[price][lte]")).toBe("10");
    expect(params.get("sort")).toBe("-published_at,title");
    expect(params.get("custom_sort")).toBe("-price");
    expect(params.get("include")).toBe("tags,category");
    expect(params.get("fields[entry]")).toBe("title,slug");
    expect(params.get("page[limit]")).toBe("5");
    expect(params.get("page[offset]")).toBe("10");
    expect(params.get("page[count]")).toBeNull();
  });
});

describe("one", () => {
  it("returns the first match with the included lookup merged in", async () => {
    const stub = stubFetch({
      body: {
        data: [{ id: "p1", type: "post", attributes: { slug: "hello" } }],
        included: [{ id: "t1", type: "tag", attributes: { name: "News" } }],
      },
    });

    const item = await client(stub).one("posts", { slug: "hello" });
    const params = stub.calls[0]!.url.searchParams;

    expect(params.get("filter[slug]")).toBe("hello");
    expect(params.get("page[limit]")).toBe("1");
    expect(params.get("page[count]")).toBeNull();
    expect(item?.id).toBe("p1");
    expect(item?.included.get(refKey("tag", "t1"))?.name).toBe("News");
  });

  it("resolves null when nothing matches", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    expect(await client(stub).one("posts", { slug: "nope" })).toBeNull();
  });
});

describe("byIds", () => {
  it("makes no request for an empty id list", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    expect(await client(stub).byIds("posts", [])).toEqual([]);
    expect(stub.calls).toHaveLength(0);
  });

  it("fetches in one request and returns items in ids order, dropping misses", async () => {
    const stub = stubFetch({
      body: {
        data: [
          { id: "b", type: "post", attributes: {} },
          { id: "a", type: "post", attributes: {} },
        ],
      },
    });

    const items = await client(stub).byIds("posts", ["a", "missing", "b"]);
    const params = stub.calls[0]!.url.searchParams;

    expect(params.getAll("filter[id][in][]")).toEqual(["a", "missing", "b"]);
    expect(params.get("page[limit]")).toBe("3");
    expect(items.map((item) => item.id)).toEqual(["a", "b"]);
  });

  it("chunks id lists past the server's 100-row page cap", async () => {
    // 150 ids in one request would be clamped to 100 rows server-side, making
    // the last 50 records indistinguishable from misses.
    const ids = Array.from({ length: 150 }, (_, index) => `id-${index}`);
    const stub = stubFetch({
      body: { data: [{ id: "id-149", type: "post", attributes: {} }] },
    });

    const items = await client(stub).byIds("posts", ids);

    expect(stub.calls).toHaveLength(2);
    expect(stub.calls[0]!.url.searchParams.getAll("filter[id][in][]")).toHaveLength(100);
    expect(stub.calls[1]!.url.searchParams.getAll("filter[id][in][]")).toHaveLength(50);
    expect(stub.calls[1]!.url.searchParams.get("page[limit]")).toBe("50");
    // Ordering still follows `ids`, across chunk boundaries.
    expect(items.map((item) => item.id)).toEqual(["id-149"]);
  });
});

describe("per-type search", () => {
  it("textSearch reads the /search/published twin with facets and options", async () => {
    const stub = stubFetch({ body: emptyDoc() });

    await client(stub).textSearch("posts", "hello", {
      locale: "fr",
      tagIds: ["t1", "t2"],
      customFilter: { badge: "sale" },
      sort: ["-published_at"],
      customSort: ["price", "-rating"],
      limit: 5,
      include: ["tags"],
      fields: { post: ["title"] },
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/json/posts/search/published");
    const params = call.url.searchParams;
    expect(params.get("query")).toBe("hello");
    expect(params.get("locale")).toBe("fr");
    expect(params.getAll("tag_ids[]")).toEqual(["t1", "t2"]);
    expect(params.get("custom_filter[badge]")).toBe("sale");
    expect(params.get("sort")).toBe("-published_at");
    expect(params.get("custom_sort")).toBe("price,-rating");
    expect(params.get("page[limit]")).toBe("5");
    expect(params.get("include")).toBe("tags");
    expect(params.get("fields[post]")).toBe("title");
  });

  it("semanticSearch forwards customSort, and omits it when unset", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    const kiln = client(stub);

    await kiln.semanticSearch("posts", "kiln", { customSort: ["-price"] });
    expect(stub.calls[0]!.url.pathname).toBe("/api/json/posts/semantic-search/published");
    expect(stub.calls[0]!.url.searchParams.get("custom_sort")).toBe("-price");

    await kiln.semanticSearch("posts", "kiln");
    expect(stub.calls[1]!.url.searchParams.has("custom_sort")).toBe(false);
  });

  it("published: false searches the base (draft-widened) route", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    await client(stub).textSearch("posts", "hello", { published: false });
    expect(stub.calls[0]!.url.pathname).toBe("/api/json/posts/search");
  });

  it("semanticSearch and autocomplete hit their published twins", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    const kiln = client(stub);

    await kiln.semanticSearch("posts", "how to fire a kiln");
    await kiln.autocomplete("posts", "welc");

    expect(stub.calls[0]!.url.pathname).toBe("/api/json/posts/semantic-search/published");
    expect(stub.calls[0]!.url.searchParams.get("query")).toBe("how to fire a kiln");
    expect(stub.calls[1]!.url.pathname).toBe("/api/json/posts/autocomplete/published");
    expect(stub.calls[1]!.url.searchParams.get("prefix")).toBe("welc");
  });
});

describe("hybrid search", () => {
  it("encodes the /api/search options and returns the raw response", async () => {
    const stub = stubFetch({ body: { results: { posts: [] }, suggestion: "hello" } });

    const result = await client(stub).search("helo", {
      limit: 5,
      locale: "en",
      category: "news",
      facets: true,
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/search");
    expect(call.url.searchParams.get("q")).toBe("helo");
    expect(call.url.searchParams.get("limit")).toBe("5");
    expect(call.url.searchParams.get("category")).toBe("news");
    expect(call.url.searchParams.get("facets")).toBe("true");
    expect(result.suggestion).toBe("hello");
  });
});

describe("artifact", () => {
  it("fetches the fired artifact with surface, locale and as_of", async () => {
    const stub = stubFetch({ body: { type: "post", title: "Hi", slug: "hi", blocks: [] } });

    const doc = await client(stub).artifact("post", "hi", {
      surface: "json_ld",
      locale: "fr",
      asOf: new Date("2026-03-01T09:00:00Z"),
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/content/post/hi");
    expect(call.url.searchParams.get("surface")).toBe("json_ld");
    expect(call.url.searchParams.get("locale")).toBe("fr");
    expect(call.url.searchParams.get("as_of")).toBe("2026-03-01T09:00:00.000Z");
    expect(call.headers.accept).toBe("application/json");
    expect(doc.title).toBe("Hi");
  });

  it("passes a string as_of through verbatim (bare dates mean end of day)", async () => {
    const stub = stubFetch({ body: {} });
    await client(stub).artifact("post", "hi", { asOf: "2026-03-01" });
    expect(stub.calls[0]!.url.searchParams.get("as_of")).toBe("2026-03-01");
  });

  it("retries once on a cold-cache 503", async () => {
    const stub = stubFetch(
      { status: 503, body: { error: "cold" } },
      { body: { type: "post", title: "Warm", slug: "hi", blocks: [] } },
    );

    const doc = await client(stub).artifact("post", "hi", { retryDelayMs: 0 });
    expect(stub.calls).toHaveLength(2);
    expect(doc.title).toBe("Warm");
  });

  it("retry: false fails fast on 503", async () => {
    const stub = stubFetch({ status: 503, body: {} });
    await expect(client(stub).artifact("post", "hi", { retry: false })).rejects.toMatchObject({
      status: 503,
    });
    expect(stub.calls).toHaveLength(1);
  });

  it("does not retry a 404", async () => {
    const stub = stubFetch({ status: 404, body: { error: "not_published" } });
    await expect(client(stub).artifact("post", "gone")).rejects.toMatchObject({ status: 404 });
    expect(stub.calls).toHaveLength(1);
  });

  it("a signal aborting during the retry wait surfaces the 503 without retrying", async () => {
    // A caller-bounded call must not overrun its bound sleeping out the retry
    // delay, and the error it sees should be the server's 503, not the
    // AbortError of a doomed second request.
    const stub = stubFetch({ status: 503, body: { error: "cold" } });
    const controller = new AbortController();

    const pending = client(stub).artifact("post", "hi", {
      signal: controller.signal,
      retryDelayMs: 60_000,
    });
    controller.abort();

    await expect(pending).rejects.toMatchObject({ status: 503 });
    expect(stub.calls).toHaveLength(1);
  });
});

describe("contentAsOf", () => {
  it("reads the point-in-time collection index", async () => {
    const stub = stubFetch({
      body: { as_of: "2026-03-01T23:59:59Z", type: "post", entries: [] },
    });

    const result = await client(stub).contentAsOf("post", "2026-03-01", { limit: 50 });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/content/post");
    expect(call.url.searchParams.get("as_of")).toBe("2026-03-01");
    expect(call.url.searchParams.get("limit")).toBe("50");
    expect(result.entries).toEqual([]);
  });
});

describe("revisions", () => {
  const revision = {
    id: "v2",
    action: "update",
    action_type: "update",
    inserted_at: "2026-09-19T09:14:03.118220Z",
    user_id: "u1",
    changed_fields: ["title"],
  };

  it("lists a document's revisions with limit and cursor, as plain JSON", async () => {
    const stub = stubFetch({
      body: { data: [revision], meta: { limit: 1, next_cursor: "c2" } },
    });

    const page = await client(stub, "editor-key").listRevisions("post", "p/1", {
      limit: 1,
      cursor: "c1",
    });

    const call = stub.calls[0]!;
    expect(call.method).toBe("GET");
    expect(call.url.pathname).toBe("/api/content/post/p%2F1/revisions");
    expect(call.url.searchParams.get("limit")).toBe("1");
    expect(call.url.searchParams.get("cursor")).toBe("c1");
    expect(call.headers.accept).toBe("application/json");
    expect(call.headers.authorization).toBe("Bearer editor-key");
    expect(page.data[0]!.changed_fields).toEqual(["title"]);
    expect(page.meta.next_cursor).toBe("c2");
  });

  it("sends no params for the first page", async () => {
    const stub = stubFetch({ body: { data: [], meta: { limit: 20, next_cursor: null } } });
    await client(stub).listRevisions("page", "p1");
    expect(stub.calls[0]!.url.search).toBe("");
  });

  it("reads one revision and unwraps the {data} envelope", async () => {
    const stub = stubFetch({
      body: { data: { ...revision, changes: { title: "Two" }, snapshot: { title: "Two" } } },
    });

    const detail = await client(stub).revision("page", "p1", "v2");

    expect(stub.calls[0]!.url.pathname).toBe("/api/content/page/p1/revisions/v2");
    expect(detail.changes).toEqual({ title: "Two" });
    expect(detail.snapshot.title).toBe("Two");
  });

  it("restores with a POST and returns the new revision", async () => {
    const stub = stubFetch({
      body: {
        data: {
          id: "p1",
          type: "page",
          state: "draft",
          restored_version_id: "v1",
          revision: { ...revision, id: "v4", action: "restore_version" },
          left_out: [{ field: "size", reason: "invalid", message: "Size: can't be restored" }],
        },
      },
    });

    const result = await client(stub, "rw-key").restoreRevision("page", "p1", "v1");

    const call = stub.calls[0]!;
    expect(call.method).toBe("POST");
    expect(call.url.pathname).toBe("/api/content/page/p1/revisions/v1/restore");
    expect(result.restored_version_id).toBe("v1");
    expect(result.revision.action).toBe("restore_version");
    expect(result.left_out?.map((entry) => entry.field)).toEqual(["size"]);
  });

  it("surfaces a read-only key's refusal as KilnHttpError 403", async () => {
    const stub = stubFetch({ status: 403, body: { errors: [{ code: "forbidden" }] } });
    await expect(
      client(stub, "read-key").restoreRevision("page", "p1", "v1"),
    ).rejects.toMatchObject({
      status: 403,
    });
  });

  it("refuses a restore client-side without a key, sending nothing", async () => {
    for (const apiKey of [undefined, ""]) {
      const stub = stubFetch({ body: { data: {} } });
      const error = await client(stub, apiKey)
        .restoreRevision("page", "p1", "v1")
        .then(
          () => null,
          (caught: unknown) => caught,
        );

      expect(error).toBeInstanceOf(KilnConfigError);
      expect((error as KilnConfigError).code).toBe("missing_api_key");
      expect(stub.calls).toHaveLength(0);
    }
  });
});

describe("releases", () => {
  it("lists releases through the JSON:API index (no /published feed)", async () => {
    const stub = stubFetch({
      body: {
        data: [
          {
            id: "r1",
            type: "release",
            attributes: { name: "Autumn launch", state: "scheduled" },
            relationships: { items: { data: [{ type: "release_item", id: "i1" }] } },
          },
        ],
        included: [
          {
            id: "i1",
            type: "release_item",
            attributes: { content_type: "page", content_id: "p1", action: "publish" },
          },
        ],
      },
    });

    const { items, included } = await client(stub).releases({
      filter: { state: "scheduled" },
      include: ["items"],
      sort: ["scheduled_at"],
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/json/releases");
    expect(call.url.searchParams.get("filter[state]")).toBe("scheduled");
    expect(call.url.searchParams.get("include")).toBe("items");
    expect(call.url.searchParams.get("sort")).toBe("scheduled_at");
    expect(items[0]!.name).toBe("Autumn launch");
    expect(resolve(items[0]!, "items", included)[0]!.content_id).toBe("p1");
  });

  it("fetches one release by id with its included items", async () => {
    const stub = stubFetch({
      body: {
        data: { id: "r1", type: "release", attributes: { name: "Autumn launch" } },
        included: [{ id: "i1", type: "release_item", attributes: { action: "unpublish" } }],
      },
    });

    const release = await client(stub).release("r1", { include: ["items"] });

    expect(stub.calls[0]!.url.pathname).toBe("/api/json/releases/r1");
    expect(stub.calls[0]!.url.searchParams.get("include")).toBe("items");
    expect(release.name).toBe("Autumn launch");
    expect(release.included.get(refKey("release_item", "i1"))?.action).toBe("unpublish");
  });

  it("lists one release's items by filter", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    await client(stub).releaseItems({ filter: { release_id: "r1" } });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/json/release-items");
    expect(call.url.searchParams.get("filter[release_id]")).toBe("r1");
  });
});

describe("preview", () => {
  it("redeems the token at /preview/:token and unwraps the {data} envelope", async () => {
    // The server responds `{"data": {…draft…}}` (preview_controller.ex), not
    // the bare draft — the stub must model that or the test proves nothing.
    const stub = stubFetch({ body: { data: { title: "Draft", blocks: [] } } });

    const draft = await client(stub).preview<{ title: string }>("tok/en+1");

    expect(stub.calls[0]!.url.pathname).toBe("/preview/tok%2Fen%2B1");
    expect(stub.calls[0]!.method).toBe("GET");
    expect(draft.title).toBe("Draft");
  });
});

describe("mintPreview", () => {
  it("POSTs to the document's preview-token route with the key", async () => {
    const minted = {
      token: "tok",
      url: "https://cms.example.com/preview/tok",
      type: "post",
      id: "p 1",
      expires_at: "2026-09-19T14:15:00Z",
      expires_in: 900,
    };
    const stub = stubFetch({ status: 201, body: minted });

    const result = await client(stub, "kiln_key").mintPreview("post", "p 1");

    const call = stub.calls[0]!;
    expect(call.method).toBe("POST");
    expect(call.url.pathname).toBe("/api/content/post/p%201/preview-token");
    expect(call.headers.authorization).toBe("Bearer kiln_key");
    expect(result).toEqual(minted);
  });

  it("throws KilnHttpError on a refusal", async () => {
    const stub = stubFetch({ status: 403, body: { errors: [{ code: "forbidden" }] } });

    await expect(client(stub, "kiln_key").mintPreview("post", "p1")).rejects.toMatchObject({
      status: 403,
    });
  });
});

describe("schema", () => {
  it("fetches /api/schema with type and blocks filters as plain JSON", async () => {
    const stub = stubFetch({ body: { $defs: {} } });

    const doc = await client(stub, "secret-key").schema({
      types: ["post", "page"],
      blocksOnly: true,
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/schema");
    expect(call.url.searchParams.get("type")).toBe("post,page");
    expect(call.url.searchParams.get("blocks")).toBe("only");
    expect(call.headers.accept).toBe("application/json");
    expect(call.headers.authorization).toBe("Bearer secret-key");
    expect(doc.$defs).toEqual({});
  });

  it("sends no params by default", async () => {
    const stub = stubFetch({ body: {} });
    await client(stub).schema();
    expect(stub.calls[0]!.url.search).toBe("");
  });
});

describe("schemaComponents", () => {
  it("fetches /api/schema?format=openapi with the same filters", async () => {
    const body = {
      openapi: "3.1.0",
      info: { title: "KilnCMS delivery schema", version: "4" },
      components: { schemas: { block: { discriminator: { propertyName: "_type" } } } },
    };
    const stub = stubFetch({ body });

    const doc = await client(stub, "secret-key").schemaComponents({
      types: ["post"],
      blocksOnly: true,
    });

    const call = stub.calls[0]!;
    expect(call.url.pathname).toBe("/api/schema");
    expect(call.url.searchParams.get("format")).toBe("openapi");
    expect(call.url.searchParams.get("type")).toBe("post");
    expect(call.url.searchParams.get("blocks")).toBe("only");
    expect(call.headers.accept).toBe("application/json");
    expect(call.headers.authorization).toBe("Bearer secret-key");
    expect(doc.openapi).toBe("3.1.0");
    expect(Object.keys(doc.components.schemas)).toEqual(["block"]);
  });

  it("sends only the format by default", async () => {
    const stub = stubFetch({
      body: { openapi: "3.1.0", info: {}, components: { schemas: {} } },
    });
    await client(stub).schemaComponents();
    expect(stub.calls[0]!.url.search).toBe("?format=openapi");
  });

  it("throws KilnHttpError on a refusal", async () => {
    const stub = stubFetch({ status: 400, body: { errors: [{ code: "invalid_type" }] } });

    await expect(client(stub).schemaComponents({ types: ["nope"] })).rejects.toMatchObject({
      status: 400,
    });
  });
});

describe("flattenDocument", () => {
  it("flattens data: null (empty to-one primary data) to no items", () => {
    // Valid JSON:API for a to-one read with nothing there — must not throw.
    expect(flattenDocument({ data: null })).toEqual({
      items: [],
      included: new Map(),
      total: null,
    });
  });
});

describe("transport", () => {
  it("sends the JSON:API accept header and a bearer key when configured", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    await client(stub, "secret-key").list("posts");

    expect(stub.calls[0]!.headers.accept).toBe("application/vnd.api+json");
    expect(stub.calls[0]!.headers.authorization).toBe("Bearer secret-key");
  });

  it("sends no authorization header without a key", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    await client(stub).list("posts");
    expect(stub.calls[0]!.headers.authorization).toBeUndefined();
  });

  it("trims trailing slashes off the base URL", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    const kiln = createClient({ baseUrl: "https://cms.example.com//", fetch: stub.fetchImpl });
    await kiln.list("posts");
    expect(stub.calls[0]!.url.toString()).toContain(
      "https://cms.example.com/api/json/posts/published",
    );
  });

  it("trims a long run of trailing slashes in linear time", async () => {
    const stub = stubFetch({ body: emptyDoc() });
    const started = Date.now();
    const kiln = createClient({
      baseUrl: "https://cms.example.com" + "/".repeat(200_000),
      fetch: stub.fetchImpl,
    });
    expect(Date.now() - started).toBeLessThan(1_000);
    expect(kiln.baseUrl).toBe("https://cms.example.com");
  });

  it("throws KilnHttpError with the parsed JSON error body", async () => {
    const stub = stubFetch({ status: 422, body: { errors: [{ code: "invalid" }] } });

    const error = await client(stub)
      .list("posts")
      .then(
        () => null,
        (caught: unknown) => caught,
      );

    expect(isKilnHttpError(error)).toBe(true);
    const httpError = error as KilnHttpError;
    expect(httpError.status).toBe(422);
    expect(httpError.body).toEqual({ errors: [{ code: "invalid" }] });
    expect(httpError.url).toContain("/api/json/posts/published");
  });

  it("falls back to raw text for a non-JSON error body", async () => {
    const stub = stubFetch({ status: 500, text: "boom" });
    await expect(client(stub).list("posts")).rejects.toMatchObject({ body: "boom" });
  });

  it("throws KilnUnexpectedBodyError for a 2xx body that is not JSON", async () => {
    const page = `<!doctype html><html><body>Sign in to the Wi-Fi${"x".repeat(4096)}</body></html>`;
    const stub = stubFetch({ text: page, headers: { "content-type": "text/html" } });

    const error = await client(stub)
      .list("posts")
      .then(
        () => null,
        (caught: unknown) => caught,
      );

    expect(error).toBeInstanceOf(KilnUnexpectedBodyError);
    expect(isKilnError(error)).toBe(true);
    expect(error).not.toBeInstanceOf(KilnHttpError);
    expect(isKilnHttpError(error)).toBe(false);
    const unexpected = error as KilnUnexpectedBodyError;
    expect(unexpected.status).toBe(200);
    expect(unexpected.code).toBe("unexpected_body");
    expect(unexpected.url).toContain("https://cms.example.com/api/json/posts/published");
    expect(unexpected.body).toBe(page.slice(0, 1024));
    expect(unexpected.message).not.toContain("<html>");
    expect(unexpected.message).not.toContain("Wi-Fi");
    expect(unexpected.cause).toBeInstanceOf(SyntaxError);
  });

  it("caps the kept body at 1 KiB of UTF-8 without splitting a character", async () => {
    // "é" is two bytes: 1 KiB holds 512 of them, and an odd cut never leaves half.
    const stub = stubFetch({ text: `<${"é".repeat(2000)}` });

    const error = await client(stub)
      .list("posts")
      .catch((caught: unknown) => caught);

    const body = (error as KilnUnexpectedBodyError).body;
    expect(new TextEncoder().encode(body).length).toBeLessThanOrEqual(1024);
    expect(body).toBe(`<${"é".repeat(511)}`);
  });

  // No read route answers an empty 2xx, so an empty body is not Kiln's answer:
  // before, these resolved an empty list, `null`, `{}` or a bogus record, or
  // crashed with a TypeError.
  const emptyReads: [string, (kiln: ReturnType<typeof client>) => Promise<unknown>][] = [
    ["list", (kiln) => kiln.list("posts")],
    ["one", (kiln) => kiln.one("posts", { slug: "hello" })],
    ["search", (kiln) => kiln.search("cats")],
    ["release", (kiln) => kiln.release("r1")],
    ["sync", (kiln) => kiln.sync()],
    ["graphql", (kiln) => kiln.graphql("{ listPosts { id } }")],
    ["restoreRevision", (kiln) => kiln.restoreRevision("page", "p1", "v1")],
    ["mintPreview", (kiln) => kiln.mintPreview("post", "p1")],
    ["submitForm", (kiln) => kiln.submitForm("contact", { email: "a@example.com" })],
  ];

  for (const [name, call] of emptyReads) {
    it(`throws KilnUnexpectedBodyError when ${name} gets an empty 2xx body`, async () => {
      const stub = stubFetch({ status: 200, text: "" });

      const error = await call(client(stub, "rw-key")).then(
        () => null,
        (caught: unknown) => caught,
      );

      expect(error).toBeInstanceOf(KilnUnexpectedBodyError);
      expect(isKilnError(error)).toBe(true);
      const unexpected = error as KilnUnexpectedBodyError;
      expect(unexpected.code).toBe("unexpected_body");
      expect(unexpected.status).toBe(200);
      expect(unexpected.body).toBe("");
      expect(unexpected.url).toBe(stub.calls[0]!.url.toString());
      expect(unexpected.message).toContain("an empty body");
      expect(unexpected.cause).toBeUndefined();
    });
  }

  // JSON, but not the shape the read promises: before, these resolved an
  // empty list, `null`, `{}` or a bogus record, or crashed with a TypeError.
  const notJsonApi = [
    "null",
    "{}",
    "[]",
    '{"data": "x"}',
    '{"data": [1]}',
    '{"data": [], "included": null}',
    '{"data": [], "included": [1]}',
  ];
  const notAnEnvelope = ["null", "{}", "[]", '{"data": null}', '{"data": []}'];
  const notAnObject = ["null", "[]", '"x"', "1"];
  const wrongShapeReads: [
    string,
    (kiln: ReturnType<typeof client>) => Promise<unknown>,
    string[],
  ][] = [
    ["list", (kiln) => kiln.list("posts"), notJsonApi],
    ["one", (kiln) => kiln.one("posts", { slug: "hello" }), notJsonApi],
    ["byIds", (kiln) => kiln.byIds("posts", ["p1"]), notJsonApi],
    ["textSearch", (kiln) => kiln.textSearch("posts", "cats"), notJsonApi],
    ["semanticSearch", (kiln) => kiln.semanticSearch("posts", "cats"), notJsonApi],
    ["autocomplete", (kiln) => kiln.autocomplete("posts", "ca"), notJsonApi],
    ["releases", (kiln) => kiln.releases(), notJsonApi],
    ["releaseItems", (kiln) => kiln.releaseItems(), notJsonApi],
    ["release", (kiln) => kiln.release("r1"), notAnEnvelope],
    ["revision", (kiln) => kiln.revision("page", "p1", "v1"), notAnEnvelope],
    ["restoreRevision", (kiln) => kiln.restoreRevision("page", "p1", "v1"), notAnEnvelope],
    [
      "listRevisions",
      (kiln) => kiln.listRevisions("page", "p1"),
      ["null", "{}", "[]", '{"data": null}', '{"data": {}}'],
    ],
    ["sync", (kiln) => kiln.sync(), ["null", "{}", "[]", '{"items": [], "has_more": false}']],
    [
      "syncPage",
      (kiln) => kiln.syncPage(),
      ["null", "{}", '{"items": null, "cursor": "c1"}', '{"cursor": "c1"}'],
    ],
    ["search", (kiln) => kiln.search("cats"), ["null", "{}", '{"results": []}']],
    ["resolvePath", (kiln) => kiln.resolvePath("/blog/x"), ["null", "{}", "[]"]],
    ["menus", (kiln) => kiln.menus(), notAnObject],
    ["menu", (kiln) => kiln.menu("main"), notAnObject],
    ["locales", (kiln) => kiln.locales(), notAnObject],
    ["related", (kiln) => kiln.related("post", "hello"), notAnObject],
    ["openNow", (kiln) => kiln.openNow("post", "hello"), notAnObject],
    ["form", (kiln) => kiln.form("contact"), notAnObject],
    ["contentAsOf", (kiln) => kiln.contentAsOf("post", "2026-01-01"), notAnObject],
    ["schema", (kiln) => kiln.schema(), notAnObject],
    ["schemaComponents", (kiln) => kiln.schemaComponents(), notAnObject],
    ["artifact", (kiln) => kiln.artifact("post", "hello"), notAnObject],
    ["preview", (kiln) => kiln.preview("tok"), notAnObject],
    [
      "graphql",
      (kiln) => kiln.graphql("{ listPosts { id } }"),
      [
        "null",
        "{}",
        "[]",
        '{"errors": []}',
        '{"data": 1}',
        '{"data": []}',
        '{"errors": [null]}',
        '{"errors": [[]]}',
        '{"errors": ["x"]}',
      ],
    ],
  ];

  for (const [name, call, bodies] of wrongShapeReads) {
    for (const text of bodies) {
      it(`throws KilnUnexpectedBodyError when ${name} gets 200 ${text}`, async () => {
        const stub = stubFetch({ status: 200, text });

        const error = await call(client(stub, "rw-key")).then(
          () => null,
          (caught: unknown) => caught,
        );

        expect(error).toBeInstanceOf(KilnUnexpectedBodyError);
        expect(isKilnHttpError(error)).toBe(false);
        const unexpected = error as KilnUnexpectedBodyError;
        expect(unexpected.code).toBe("unexpected_body");
        expect(unexpected.status).toBe(200);
        expect(unexpected.body).toBe(text);
        expect(unexpected.url).toBe(stub.calls[0]!.url.toString());
        expect(unexpected.message).toBe(
          `Kiln answered 200 ${stub.calls[0]!.url.toString()} with a JSON body of the wrong shape`,
        );
        expect(unexpected.cause).toBeUndefined();
      });
    }
  }

  it("still reads an empty JSON:API document as no results", async () => {
    const stub = stubFetch({ body: { data: [] } });
    const kiln = client(stub);

    await expect(kiln.list("posts")).resolves.toMatchObject({ items: [] });
    await expect(kiln.one("posts", { slug: "nope" })).resolves.toBeNull();
    await expect(kiln.textSearch("posts", "cats")).resolves.toMatchObject({ items: [] });
    await expect(kiln.releases()).resolves.toMatchObject({ items: [] });
  });

  it("still reads data: null (an empty to-one) as no results", async () => {
    const stub = stubFetch({ body: { data: null } });
    await expect(client(stub).list("posts")).resolves.toMatchObject({ items: [] });
  });

  it("throws KilnUnexpectedBodyError on a 204 to a read", async () => {
    const stub = stubFetch({ status: 204, text: "" });
    await expect(client(stub).list("posts")).rejects.toMatchObject({
      name: "KilnUnexpectedBodyError",
      status: 204,
      body: "",
    });
  });

  it("wraps a body stream that fails mid-read as KilnNetworkError", async () => {
    const broken = new Error("socket hang up");
    const kiln = createClient({
      baseUrl: "https://cms.example.com",
      fetch: async () => new Response(failingStream(broken), { status: 200 }),
    });

    const error = await kiln.list("posts").catch((caught: unknown) => caught);

    expect(error).toBeInstanceOf(KilnNetworkError);
    expect((error as KilnNetworkError).url).toContain("/api/json/posts/published");
    expect((error as KilnNetworkError).cause).toBe(broken);
  });

  it("lets an abort while reading the body through unwrapped", async () => {
    const abort = new DOMException("The operation was aborted.", "AbortError");
    const kiln = createClient({
      baseUrl: "https://cms.example.com",
      fetch: async () => new Response(failingStream(abort), { status: 200 }),
    });

    const error = await kiln.list("posts").catch((caught: unknown) => caught);

    expect(error).toBe(abort);
    expect(isKilnError(error)).toBe(false);
  });
});

// A body that sends one chunk of a JSON document, then fails with `reason`.
function failingStream(reason: unknown): ReadableStream<Uint8Array> {
  let sent = false;
  return new ReadableStream({
    pull(controller) {
      if (sent) {
        controller.error(reason);
        return;
      }
      sent = true;
      controller.enqueue(new TextEncoder().encode('{"data": ['));
    },
  });
}

describe("sync", () => {
  const upsert = {
    op: "upsert",
    type: "post",
    id: "p1",
    slug: "hello",
    locale: "en",
    published_at: "2026-09-19T00:00:00Z",
    updated_at: "2026-09-19T00:00:00Z",
    artifact: { type: "post", title: "Hello", slug: "hello", blocks: [] },
  };
  const tombstone = { op: "delete", type: "post", id: "p2" };

  it("starts with initial=true and follows has_more to the stored cursor", async () => {
    const stub = stubFetch(
      { body: { items: [upsert], cursor: "c1", has_more: true } },
      { body: { items: [tombstone], cursor: "c2", has_more: false } },
    );

    const { items, cursor } = await client(stub).sync({ type: "post", limit: 50 });

    const [first, second] = stub.calls;
    expect(first!.url.pathname).toBe("/api/sync");
    expect(first!.url.searchParams.get("initial")).toBe("true");
    expect(first!.url.searchParams.get("type")).toBe("post");
    expect(first!.url.searchParams.get("limit")).toBe("50");
    expect(first!.url.searchParams.get("cursor")).toBeNull();

    // A cursor carries its own scope: the follow-up sends only the cursor.
    expect(second!.url.searchParams.get("cursor")).toBe("c1");
    expect(second!.url.searchParams.get("initial")).toBeNull();
    expect(second!.url.searchParams.get("type")).toBeNull();

    expect(items).toEqual([upsert, tombstone]);
    expect(cursor).toBe("c2");
  });

  it("resumes from a stored cursor", async () => {
    const stub = stubFetch({ body: { items: [], cursor: "c9", has_more: false } });
    const result = await client(stub).sync({ cursor: "c8" });

    expect(stub.calls[0]!.url.searchParams.get("cursor")).toBe("c8");
    expect(result).toEqual({ items: [], cursor: "c9" });
  });

  it("retries a 503 (artifact compiling) on the same cursor", async () => {
    const stub = stubFetch(
      { status: 503, body: { errors: [{ code: "artifact_compiling" }] } },
      { body: { items: [upsert], cursor: "c2", has_more: false } },
    );

    const { items } = await client(stub).sync({ cursor: "c1", retryDelayMs: 0 });

    expect(stub.calls.map((call) => call.url.searchParams.get("cursor"))).toEqual(["c1", "c1"]);
    expect(items).toEqual([upsert]);
  });

  it("surfaces an invalid cursor rather than retrying it", async () => {
    const stub = stubFetch({ status: 400, body: { errors: [{ code: "invalid_cursor" }] } });

    const error = (await client(stub)
      .sync({ cursor: "stale", retryDelayMs: 0 })
      .catch((e: unknown) => e)) as KilnHttpError;

    expect(isKilnHttpError(error)).toBe(true);
    expect(error.status).toBe(400);
    expect(stub.calls).toHaveLength(1);
  });
});

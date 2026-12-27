/**
 * The client's error hierarchy. Every error it throws is a `KilnError`; an
 * HTTP answer outside 2xx is a `KilnHttpError` (unchanged since 0.1 — `status`,
 * `url`, `body`), refined into a subclass by status so callers can branch with
 * `instanceof` instead of re-deriving the mapping at every call site:
 *
 *     KilnError                    base: status?, code?, errors[], retryAfter?
 *     ├─ KilnHttpError             any non-2xx response
 *     │  ├─ KilnAuthError          401 (no/invalid key) · 403 (key lacks the right)
 *     │  ├─ KilnNotFoundError      404
 *     │  ├─ KilnValidationError    400 / 422 — field pointers in `pointers`
 *     │  ├─ KilnConflictError      409 — wrong-state transition or a lost race
 *     │  ├─ KilnRateLimitError     429 — `retryAfter` seconds
 *     │  └─ KilnServerError        5xx
 *     ├─ KilnNetworkError          fetch itself failed (DNS, refused, TLS…), or
 *     │                            the body stream broke off mid-read
 *     ├─ KilnUnexpectedBodyError   a 2xx whose body is not JSON, is empty, or is
 *     │                            JSON of the wrong shape (a proxy's or captive
 *     │                            portal's HTML page, an empty answer to a read,
 *     │                            `null` where a document was due) — not an
 *     │                            HTTP error
 *     ├─ KilnGraphQLError          `/gql` answered with `errors`
 *     ├─ KilnConfigError           refused client-side: the client lacks what the
 *     │                            call needs (a write with no API key, a signed
 *     │                            image URL with no transform key, no WebCrypto)
 *     └─ KilnArgumentError         refused client-side: an argument or option is
 *                                  invalid (an image-transform width that is not
 *                                  a positive integer, an unknown `fit`…)
 *
 * Aborts are the one thing deliberately *not* wrapped: a caller's own
 * `AbortSignal` (or the client's timeout) rejects with the platform's
 * `AbortError`/`TimeoutError`, exactly as `fetch` does, so existing
 * `signal`-based cancellation code keeps working.
 *
 * Kiln answers every headless refusal in one envelope (`KilnCMSWeb.ApiError`,
 * and AshJsonApi's own errors on `/api/json`):
 * `{"errors": [{"status": "409", "code": "…", "detail": "…", "source": {"pointer": "…"}, "meta": {…}}]}`.
 * `errors` is that array; `code` is its first entry's code.
 */

/** One JSON:API error object, as Kiln serializes it. */
export interface KilnErrorObject {
  /** HTTP status as a numeric string (`"409"`), per JSON:API. */
  status?: string;
  /** Machine-readable code — branch on this, not on `detail`. */
  code?: string;
  title?: string;
  detail?: string;
  /** `pointer` names the offending field, e.g. `/data/attributes/slug`. */
  source?: { pointer?: string; parameter?: string };
  /** e.g. `{ current_state: "published" }` on an `invalid_state_transition`. */
  meta?: Record<string, unknown>;
  [key: string]: unknown;
}

/** One GraphQL error, as `/gql` returns it under the top-level `errors`. */
export interface GraphQLErrorObject {
  message: string;
  path?: (string | number)[];
  locations?: { line: number; column: number }[];
  /** Ash's GraphQL errors carry a machine-readable `code` here or in `extensions`. */
  code?: string;
  extensions?: Record<string, unknown>;
  [key: string]: unknown;
}

export interface KilnErrorInit {
  status?: number;
  code?: string;
  errors?: KilnErrorObject[];
  retryAfter?: number;
  cause?: unknown;
}

/** Base of every error this client throws. */
export class KilnError extends Error {
  /** HTTP status, when a response was received. */
  readonly status: number | undefined;
  /** First error object's `code` (or the client's own code for local errors). */
  readonly code: string | undefined;
  /** The JSON:API `errors` array (empty when the body carried none). */
  readonly errors: KilnErrorObject[];
  /** Seconds to wait before retrying, from `Retry-After` (429, 503). */
  readonly retryAfter: number | undefined;

  constructor(message: string, init: KilnErrorInit = {}) {
    super(message, init.cause === undefined ? undefined : { cause: init.cause });
    this.name = "KilnError";
    this.status = init.status;
    this.code = init.code;
    this.errors = init.errors ?? [];
    this.retryAfter = init.retryAfter;
  }
}

/** A non-2xx HTTP response from a Kiln surface. */
export class KilnHttpError extends KilnError {
  declare readonly status: number;
  readonly url: string;
  /** Parsed JSON error body when the server sent one, else the raw text. */
  readonly body: unknown;

  constructor(status: number, url: string, body: unknown, retryAfter?: number) {
    const errors = errorObjects(body);
    const detail = errors[0]?.detail;
    super(`Kiln request failed: ${status} ${url}${detail ? ` — ${detail}` : ""}`, {
      status,
      code: errors[0]?.code,
      errors,
      retryAfter,
    });
    this.name = "KilnHttpError";
    this.url = url;
    this.body = body;
  }
}

/**
 * 401 — no credential, or an invalid/expired/revoked `kiln_…` key; 403 — the
 * key's owner lacks the right (a `:read` key writing, an editor publishing).
 */
export class KilnAuthError extends KilnHttpError {
  override name = "KilnAuthError";
}

/** 404 — no such record (or one the credential cannot see). */
export class KilnNotFoundError extends KilnHttpError {
  override name = "KilnNotFoundError";
}

/**
 * 400 / 422 — the request was refused as invalid. AshJsonApi answers most
 * attribute errors with **400**, not 422, so both land here. `pointers` lists
 * the offending fields (`/data/attributes/slug`).
 */
export class KilnValidationError extends KilnHttpError {
  override name = "KilnValidationError";

  /** Every `source.pointer` the server named, in order. */
  get pointers(): string[] {
    return this.errors
      .map((error) => error.source?.pointer)
      .filter((pointer): pointer is string => typeof pointer === "string");
  }

  /**
   * Details grouped by attribute name (`/data/attributes/slug` → `slug`). A
   * refused form submission (`submitForm`) answers
   * `{ ok: false, errors: { email: "is required" } }` rather than the JSON:API
   * error list, and reads the same way: `{ email: ["is required"] }`.
   */
  fieldErrors(): Record<string, string[]> {
    const formErrors = formFieldErrors(this.body);
    if (formErrors !== undefined) return formErrors;

    const byField: Record<string, string[]> = {};
    for (const error of this.errors) {
      const pointer = error.source?.pointer;
      if (typeof pointer !== "string") continue;
      const field = pointer.replace(/^\/data\/attributes\//, "");
      (byField[field] ??= []).push(error.detail ?? error.title ?? error.code ?? "invalid");
    }
    return byField;
  }
}

/**
 * 409 — a workflow transition from the wrong state (`invalid_state_transition`,
 * with the record's actual state in `currentState`), or a write that lost a
 * race to a concurrent one (`conflict`, which reports `currentState` too; a
 * revision restore that loses one keeps `invalid_state_transition`).
 * Reload and decide; retrying blindly repeats it.
 */
export class KilnConflictError extends KilnHttpError {
  override name = "KilnConflictError";

  /** `meta.current_state` of the first error, when the server reported one. */
  get currentState(): string | undefined {
    const state = this.errors[0]?.meta?.current_state;
    return typeof state === "string" ? state : undefined;
  }
}

/** 429 — the per-IP rate limit. Wait `retryAfter` seconds. */
export class KilnRateLimitError extends KilnHttpError {
  override name = "KilnRateLimitError";
}

/** 5xx — a server fault or a cold cache (503, which may carry `retryAfter`). */
export class KilnServerError extends KilnHttpError {
  override name = "KilnServerError";
}

/**
 * The request never produced a response (DNS, connection refused, TLS…), or a
 * 2xx response's body stream failed before it was fully read.
 */
export class KilnNetworkError extends KilnError {
  readonly url: string;

  constructor(url: string, cause: unknown) {
    const reason = cause instanceof Error ? cause.message : String(cause);
    super(`Kiln request failed: ${url} — ${reason}`, { code: "network_error", cause });
    this.name = "KilnNetworkError";
    this.url = url;
  }
}

/**
 * A 2xx response whose body is not JSON: typically a CDN, proxy or captive
 * portal answering `200 text/html` in Kiln's place. It is not a
 * `KilnHttpError` — that class means a non-2xx answer — so `status` is the
 * 2xx status received. `body` holds the start of the raw text (at most 1 KiB),
 * kept out of `message` so an HTML page never lands in a log line whole;
 * `cause` is the `SyntaxError` from parsing it.
 *
 * An empty 2xx body is one too, on every call but a write: no read (nor
 * `graphql`, `submitForm`, `mintPreview`, `restoreRevision`) answers one, so
 * `body` is `""` and there is no `cause`. A write's empty answer (a 204
 * soft-delete) is not an error.
 *
 * So is valid JSON of the wrong shape on a read that promises one (`null` or
 * `{}` where a JSON:API document, a sync page or a `{data: …}` envelope was
 * due), and a `graphql` answer with neither a `data` object (or `null`) nor a
 * non-empty `errors` list (`{}`, `{"errors": []}`): the message says "a JSON
 * body of the wrong shape", `body` is the raw text, and there is no `cause`.
 * Before, those resolved an empty list, `null`, `{}` or a bogus record, or
 * crashed with a `TypeError`.
 */
export class KilnUnexpectedBodyError extends KilnError {
  declare readonly status: number;
  readonly url: string;
  /** The raw body text, truncated to its first 1 KiB (UTF-8). */
  readonly body: string;

  /**
   * `wrongShape` marks a body that parsed as JSON but is not the shape the
   * call expects; it changes only the message.
   */
  constructor(status: number, url: string, body: string, cause: unknown, wrongShape = false) {
    const what = wrongShape
      ? "a JSON body of the wrong shape"
      : body === ""
        ? "an empty body"
        : "a body that is not JSON";
    super(`Kiln answered ${status} ${url} with ${what}`, {
      status,
      code: "unexpected_body",
      cause,
    });
    this.name = "KilnUnexpectedBodyError";
    this.url = url;
    this.body = truncate(body, UNEXPECTED_BODY_LIMIT);
  }
}

const UNEXPECTED_BODY_LIMIT = 1024;

// The first `limit` bytes of `text` as UTF-8, never splitting a character: a
// streaming decode holds back an incomplete trailing sequence instead of
// emitting U+FFFD for it.
function truncate(text: string, limit: number): string {
  const bytes = new TextEncoder().encode(text);
  if (bytes.length <= limit) return text;
  return new TextDecoder().decode(bytes.subarray(0, limit), { stream: true });
}

/**
 * `/gql` answered with a top-level `errors` array (a parse/validation error,
 * or a resolver that failed). `data` is whatever partial result came with it.
 *
 * Ash mutations report their own failures *inside* `data` (the payload's
 * `errors` field) with no top-level `errors` — select that field and check it.
 */
export class KilnGraphQLError extends KilnError {
  readonly graphqlErrors: GraphQLErrorObject[];
  readonly data: unknown;

  constructor(graphqlErrors: GraphQLErrorObject[], data: unknown, status?: number) {
    const first = graphqlErrors[0];
    const code = first?.code ?? stringOrUndefined(first?.extensions?.code);
    super(`Kiln GraphQL request failed: ${first?.message ?? "unknown error"}`, {
      status,
      code,
    });
    this.name = "KilnGraphQLError";
    this.graphqlErrors = graphqlErrors;
    this.data = data;
  }
}

/**
 * Refused before any request was sent — the client is not configured for the
 * call. `code` names what is missing: `missing_api_key` (a write with no
 * `apiKey`), `missing_image_transform_key` (a signed image URL with no
 * `imageTransformKey`, or an empty key passed to a signed builder),
 * `webcrypto_unavailable` (signing an image URL, or `verifyWebhook`, in a
 * runtime without `globalThis.crypto.subtle`).
 */
export class KilnConfigError extends KilnError {
  constructor(message: string, code: string) {
    super(message, { code });
    this.name = "KilnConfigError";
  }
}

/**
 * Refused before any request was sent — an argument or option the caller
 * passed is invalid: the image-transform builders (`transformPath`,
 * `transformSrcset`, their signed twins, `snapTransformSize` and the client's
 * `imageUrl`/`imageSrcset`/`signedImageUrl`/`signedImageSrcset`) reject an
 * empty `media.id`, a width, height or quality out of range, an unknown
 * `fit`/`crop`/`format`, a malformed `aspectRatio`, `height` together with
 * `aspectRatio`, or an empty `sizes` ladder. `code` is `invalid_argument`;
 * `message` names the offending option. It is a `KilnError`, so a caller
 * catching `Error` still catches it.
 */
export class KilnArgumentError extends KilnError {
  constructor(message: string, code = "invalid_argument") {
    super(message, { code });
    this.name = "KilnArgumentError";
  }
}

/** Build the `KilnHttpError` subclass matching `status`. */
export function httpError(
  status: number,
  url: string,
  body: unknown,
  retryAfter?: number,
): KilnHttpError {
  if (status === 401 || status === 403) return new KilnAuthError(status, url, body, retryAfter);
  if (status === 404) return new KilnNotFoundError(status, url, body, retryAfter);
  if (status === 400 || status === 422)
    return new KilnValidationError(status, url, body, retryAfter);
  if (status === 409) return new KilnConflictError(status, url, body, retryAfter);
  if (status === 429) return new KilnRateLimitError(status, url, body, retryAfter);
  if (status >= 500) return new KilnServerError(status, url, body, retryAfter);
  return new KilnHttpError(status, url, body, retryAfter);
}

/**
 * `Retry-After` as seconds: delta-seconds, or an HTTP date (seconds from
 * `now`, floored at 0). `undefined` when absent or unparseable.
 */
export function parseRetryAfter(
  value: string | null,
  now: number = Date.now(),
): number | undefined {
  if (value === null || value.trim() === "") return undefined;
  if (/^\d+$/.test(value.trim())) return Number(value.trim());
  const date = Date.parse(value);
  return Number.isNaN(date) ? undefined : Math.max(0, Math.ceil((date - now) / 1000));
}

/** Narrowing helper: `isKilnError(err) && err.code === "invalid_state_transition"`. */
export function isKilnError(error: unknown): error is KilnError {
  return error instanceof KilnError;
}

/** Narrowing helper: `isKilnHttpError(err) && err.status === 404`. */
export function isKilnHttpError(error: unknown): error is KilnHttpError {
  return error instanceof KilnHttpError;
}

function errorObjects(body: unknown): KilnErrorObject[] {
  if (body === null || typeof body !== "object" || !("errors" in body)) return [];
  const errors = (body as { errors: unknown }).errors;
  if (!Array.isArray(errors)) return [];
  return errors.filter(
    (error): error is KilnErrorObject => error !== null && typeof error === "object",
  );
}

// A form refusal's `errors` is a `{field: message}` object, not the JSON:API
// array; `undefined` for any other body.
function formFieldErrors(body: unknown): Record<string, string[]> | undefined {
  if (body === null || typeof body !== "object" || !("errors" in body)) return undefined;
  const errors = (body as { errors: unknown }).errors;
  if (errors === null || typeof errors !== "object" || Array.isArray(errors)) return undefined;
  const byField: Record<string, string[]> = {};
  for (const [field, messages] of Object.entries(errors as Record<string, unknown>)) {
    byField[field] = (Array.isArray(messages) ? messages : [messages]).map(String);
  }
  return byField;
}

function stringOrUndefined(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

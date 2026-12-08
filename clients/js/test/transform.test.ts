import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { afterEach, describe, expect, it, vi } from "vitest";

import {
  createClient,
  DEFAULT_TRANSFORM_SIZES,
  isKilnError,
  KilnArgumentError,
  KilnConfigError,
  signedTransformPath,
  signedTransformSrcset,
  snapTransformSize,
  transformPath,
  transformSrcset,
  transformVersion,
  type TransformMedia,
  type TransformOptions,
  type TransformSrcsetOptions,
} from "../src/index.js";

/**
 * The shared image-transform vectors, generated from the server's
 * `KilnCMS.Media.ImageTransform` by `scripts/generate_image_transform_vectors.exs`
 * and asserted verbatim by the server, this SDK and the Elixir client — so a
 * grammar change that isn't mirrored in all three turns exactly one side red.
 * Never edit the fixture to make this pass.
 */

type RawOptions = Record<string, unknown>;

interface UrlVector {
  name: string;
  media: string;
  key: string | null;
  options: RawOptions;
  expected: string;
}

interface SrcsetVector extends Omit<UrlVector, "expected"> {
  widths: number[] | null;
  expected: string | null;
}

interface Vectors {
  media: Record<string, TransformMedia>;
  sizes: number[];
  signing_key: string;
  versions: { media: string; expected: string | null }[];
  urls: UrlVector[];
  srcsets: SrcsetVector[];
}

const here = dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(
  readFileSync(join(here, "fixtures", "image_transform_vectors.json"), "utf8"),
) as Vectors;

function media(name: string): TransformMedia {
  const item = vectors.media[name];
  if (item === undefined) throw new Error(`unknown fixture media ${name}`);
  return item;
}

// The fixture's option keys are the Elixir builder's (`aspect_ratio`).
function options(raw: RawOptions): TransformOptions {
  const camel = Object.fromEntries(
    Object.entries(raw).map(([key, value]) => [
      key.replace(/_([a-z])/g, (_, char: string) => char.toUpperCase()),
      value,
    ]),
  );
  return camel as TransformOptions;
}

describe("image transform vectors", () => {
  it("pins the default size ladder to the server's", () => {
    expect(DEFAULT_TRANSFORM_SIZES).toEqual(vectors.sizes);
  });

  it.each(vectors.versions)("version of $media", ({ media: name, expected }) => {
    expect(transformVersion(media(name))).toBe(expected);
  });

  it.each(vectors.urls)("url: $name", async ({ media: name, key, options: raw, expected }) => {
    const path =
      key === null
        ? transformPath(media(name), options(raw))
        : await signedTransformPath(media(name), options(raw), key);
    expect(path).toBe(expected);
  });

  it.each(vectors.srcsets)(
    "srcset: $name",
    async ({ media: name, key, options: raw, widths, expected }) => {
      const opts: TransformSrcsetOptions = {
        ...options(raw),
        ...(widths === null ? {} : { widths }),
      };
      const srcset =
        key === null
          ? transformSrcset(media(name), opts)
          : await signedTransformSrcset(media(name), opts, key);
      expect(srcset).toBe(expected);
    },
  );
});

describe("transform builders", () => {
  const photo = media("photo");

  it("accepts the aspect ratio as a tuple", () => {
    expect(transformPath(photo, { width: 1080, aspectRatio: [16, 9] })).toBe(
      transformPath(photo, { width: 1080, aspectRatio: "16:9" }),
    );
  });

  it("snaps to an operator-configured ladder", () => {
    expect(snapTransformSize(700, [1000, 500])).toBe(1000);
    expect(snapTransformSize(5000, [1000, 500])).toBe(1000);
    expect(transformPath(photo, { width: 700, sizes: [500, 1000] })).toMatch(/\/t\/w_1000,/);
  });

  it("rejects invalid options with a clear error", () => {
    expect(() => transformPath(photo, { width: 800.5 })).toThrow(/width must be a positive/);
    expect(() => transformPath(photo, { width: 0 })).toThrow(/width must be a positive/);
    expect(() => transformPath(photo, { quality: 101 })).toThrow(/quality must be 1-100/);
    expect(() => transformPath(photo, { quality: 0 })).toThrow(/quality must be a positive/);
    expect(() => transformPath(photo, { dpr: 4 as 1 })).toThrow(/dpr must be 1, 2 or 3/);
    expect(() => transformPath(photo, { fit: "fill" as "cover" })).toThrow(
      /fit must be one of/,
    );
    expect(() => transformPath(photo, { crop: "middle" as "top" })).toThrow(/crop must be one/);
    expect(() => transformPath(photo, { format: "gif" as "png" })).toThrow(/format must be/);
    expect(() => transformPath(photo, { aspectRatio: "16x9" })).toThrow(/aspectRatio must/);
    expect(() => transformPath(photo, { aspectRatio: [100, 1] })).toThrow(/aspectRatio must/);
    expect(() => transformPath(photo, { height: 300, aspectRatio: "1:1" })).toThrow(/not both/);
    expect(() => transformSrcset(photo, { widths: [-1] })).toThrow(/widths\[\] must be/);
  });

  it("throws KilnArgumentError invalid_argument from snapTransformSize on an empty ladder", () => {
    expectArgumentError(
      caught(() => snapTransformSize(800, [])),
      "Kiln image transform: sizes must not be empty.",
    );
  });

  it("rejects signing without a key", async () => {
    await expect(signedTransformPath(photo, { width: 800 }, "")).rejects.toThrow(/signing key/);
  });

  it("rejects a missing signing key with KilnConfigError missing_image_transform_key", async () => {
    for (const call of [
      () => signedTransformPath(photo, { width: 800 }, ""),
      () => signedTransformSrcset(photo, { widths: [300] }, ""),
      () => signedTransformPath(photo, { width: 800 }, undefined as unknown as string),
    ]) {
      const error = await call().catch((caught: unknown) => caught);
      expect(error).toBeInstanceOf(KilnConfigError);
      expect(isKilnError(error)).toBe(true);
      expect((error as KilnConfigError).code).toBe("missing_image_transform_key");
      expect((error as KilnConfigError).message).toBe(
        "Kiln image transform: a signing key is required for signed URLs.",
      );
    }
  });

  it("checks the key before the dimensions: unknown size without a key still rejects", async () => {
    const unsized = { id: photo.id };

    for (const key of ["", undefined as unknown as string]) {
      const error = await signedTransformSrcset(unsized, { widths: [300] }, key).catch(
        (caught: unknown) => caught,
      );
      expect(error).toBeInstanceOf(KilnConfigError);
      expect((error as KilnConfigError).code).toBe("missing_image_transform_key");
    }

    await expect(
      signedTransformSrcset(unsized, { widths: [300] }, vectors.signing_key),
    ).resolves.toBeNull();
  });

  describe("without WebCrypto", () => {
    afterEach(() => {
      vi.unstubAllGlobals();
    });

    it("rejects signing with KilnConfigError webcrypto_unavailable", async () => {
      vi.stubGlobal("crypto", undefined);

      const error = await signedTransformPath(photo, { width: 800 }, vectors.signing_key).catch(
        (caught: unknown) => caught,
      );

      expect(error).toBeInstanceOf(KilnConfigError);
      expect(isKilnError(error)).toBe(true);
      expect((error as KilnConfigError).code).toBe("webcrypto_unavailable");
      expect((error as KilnConfigError).message).toBe(
        "Kiln image transform: signing needs WebCrypto (globalThis.crypto.subtle) — " +
          "Node 19+, or Node 18 with --experimental-global-webcrypto.",
      );
    });
  });

  it("ignores a height passed to a srcset by a plain-JS caller", () => {
    const withHeight = { widths: [640], height: 300 } as TransformSrcsetOptions;
    expect(transformSrcset(photo, withHeight)).toBe(transformSrcset(photo, { widths: [640] }));
  });
});

describe("KilnClient image helpers", () => {
  const photo = media("photo");
  const origin = "https://cms.example.com";

  it("builds absolute unsigned URLs from the client's baseUrl", () => {
    const kiln = createClient({ baseUrl: `${origin}/` });

    expect(kiln.imageUrl(photo, { width: 800 })).toBe(
      `${origin}${transformPath(photo, { width: 800 })}`,
    );
    expect(kiln.imageSrcset(photo, { widths: [300, 640] })).toBe(
      `${origin}/media/${photo.id}/t/w_384,v_4b87b277 384w, ` +
        `${origin}/media/${photo.id}/t/w_640,v_4b87b277 640w`,
    );
    expect(kiln.imageSrcset({ id: photo.id })).toBeNull();
  });

  it("signs with the configured imageTransformKey", async () => {
    const kiln = createClient({ baseUrl: origin, imageTransformKey: vectors.signing_key });
    const opts = { width: 801, height: 451 };

    expect(await kiln.signedImageUrl(photo, opts)).toBe(
      origin + (await signedTransformPath(photo, opts, vectors.signing_key)),
    );

    const srcset = await kiln.signedImageSrcset(photo, { widths: [300, 600] });
    expect(srcset).toBe(
      (await signedTransformSrcset(photo, { widths: [300, 600] }, vectors.signing_key))!
        .split(", ")
        .map((candidate) => origin + candidate)
        .join(", "),
    );
  });

  it("refuses to sign without a key", async () => {
    const kiln = createClient({ baseUrl: origin });

    await expect(kiln.signedImageUrl(photo, { width: 800 })).rejects.toThrow(
      /imageTransformKey/,
    );
    await expect(kiln.signedImageSrcset(photo)).rejects.toThrow(/imageTransformKey/);
  });

  it("refuses a missing key with KilnConfigError missing_image_transform_key", async () => {
    const message =
      "Signed image URLs need the imageTransformKey client option (the server's KILN_IMAGE_TRANSFORM_KEY).";

    for (const kiln of [
      createClient({ baseUrl: origin }),
      createClient({ baseUrl: origin, imageTransformKey: "" }),
    ]) {
      for (const call of [
        () => kiln.signedImageUrl(photo, { width: 800 }),
        () => kiln.signedImageSrcset(photo),
      ]) {
        const error = await call().catch((caught: unknown) => caught);
        expect(error).toBeInstanceOf(KilnConfigError);
        expect(isKilnError(error)).toBe(true);
        expect((error as KilnConfigError).code).toBe("missing_image_transform_key");
        expect((error as KilnConfigError).message).toBe(message);
      }
    }
  });
});

/**
 * Every invalid option is a `KilnArgumentError` (code `invalid_argument`),
 * whichever builder reaches it — the standalone exports and the client's
 * helpers, unsigned and signed — with the message the plain `Error` carried
 * before.
 */
describe("invalid options throw KilnArgumentError invalid_argument", () => {
  const photo = media("photo");
  const origin = "https://cms.example.com";
  const key = vectors.signing_key;
  const kiln = createClient({ baseUrl: origin, imageTransformKey: key });
  const prefix = "Kiln image transform: ";

  interface Case {
    name: string;
    media?: TransformMedia;
    options: TransformOptions & TransformSrcsetOptions;
    message: string;
    // `width` and `height` are not srcset options (a srcset sets each
    // candidate's width itself, and refuses a `width`), so a case built on a
    // `width` gives the srcset builders `srcsetOptions` without it, or skips
    // them. Signed builders never snap, so they never read the `sizes` ladder
    // for a single path.
    srcsetOptions?: TransformSrcsetOptions;
    srcset?: boolean;
    signedPath?: boolean;
  }

  const cases: Case[] = [
    {
      name: "an empty media.id",
      media: { ...photo, id: "" },
      options: { width: 800 },
      srcsetOptions: {},
      message: "media.id must be a non-empty string.",
    },
    {
      name: "a fractional width",
      options: { width: 800.5 },
      message: "width must be a positive integer (got 800.5).",
      srcset: false,
    },
    {
      name: "a zero width",
      options: { width: 0 },
      message: "width must be a positive integer (got 0).",
      srcset: false,
    },
    {
      name: "a negative height",
      options: { height: -5 },
      message: "height must be a positive integer (got -5).",
      srcset: false,
    },
    {
      name: "height with aspectRatio",
      options: { height: 300, aspectRatio: "1:1" },
      message: "pass height or aspectRatio, not both.",
      srcset: false,
    },
    {
      name: "quality over 100",
      options: { quality: 101 },
      message: "quality must be 1-100 (got 101).",
    },
    {
      name: "quality 0",
      options: { quality: 0 },
      message: "quality must be a positive integer (got 0).",
    },
    { name: "dpr 4", options: { dpr: 4 as 1 }, message: "dpr must be 1, 2 or 3 (got 4)." },
    {
      name: "an unknown fit",
      options: { fit: "fill" as "cover" },
      message: "fit must be one of cover, contain (got fill).",
    },
    {
      name: "an unknown crop",
      options: { crop: "middle" as "top" },
      message: "crop must be one of focal, center, top, bottom, left, right (got middle).",
    },
    {
      name: "an unknown format",
      options: { format: "gif" as "png" },
      message: "format must be one of auto, jpg, png, webp, avif (got gif).",
    },
    {
      name: "a malformed aspectRatio string",
      options: { aspectRatio: "16x9" },
      message: 'aspectRatio must be "a:b" or [a, b] with integers 1-99 (got "16x9").',
    },
    {
      name: "an out-of-range aspectRatio tuple",
      options: { aspectRatio: [100, 1] },
      message: 'aspectRatio must be "a:b" or [a, b] with integers 1-99 (got [100,1]).',
    },
    {
      name: "an empty sizes ladder",
      options: { width: 800, sizes: [] },
      srcsetOptions: { sizes: [] },
      message: "sizes must not be empty.",
      signedPath: false,
    },
    {
      name: "a non-positive rung in sizes",
      options: { width: 800, sizes: [0] },
      srcsetOptions: { sizes: [0] },
      message: "sizes[] must be a positive integer (got 0).",
      signedPath: false,
    },
  ];

  for (const c of cases) {
    const item = c.media ?? photo;
    const message = prefix + c.message;

    it(`${c.name}: transformPath and imageUrl`, () => {
      expectArgumentError(
        caught(() => transformPath(item, c.options)),
        message,
      );
      expectArgumentError(
        caught(() => kiln.imageUrl(item, c.options)),
        message,
      );
    });

    if (c.signedPath !== false) {
      it(`${c.name}: signedTransformPath and signedImageUrl`, async () => {
        expectArgumentError(
          await rejection(signedTransformPath(item, c.options, key)),
          message,
        );
        expectArgumentError(await rejection(kiln.signedImageUrl(item, c.options)), message);
      });
    }

    if (c.srcset !== false) {
      const options = c.srcsetOptions ?? c.options;

      it(`${c.name}: transformSrcset, imageSrcset and their signed twins`, async () => {
        expectArgumentError(
          caught(() => transformSrcset(item, options)),
          message,
        );
        expectArgumentError(
          caught(() => kiln.imageSrcset(item, options)),
          message,
        );
        expectArgumentError(
          await rejection(signedTransformSrcset(item, options, key)),
          message,
        );
        expectArgumentError(await rejection(kiln.signedImageSrcset(item, options)), message);
      });
    }
  }

  // kiln_cms#3606: a srcset sets each candidate's width, so a `width` (any
  // value, even a valid one, even `null`) is refused rather than dropped.
  describe("a width passed to a srcset", () => {
    const message = prefix + "a srcset sets each candidate's width; pass widths, not width.";
    const unsized: TransformMedia = { id: photo.id, url: photo.url };

    for (const width of [0, -5, 800.5, 800, null]) {
      // A plain-JS caller: the type refuses `width` at compile time.
      const options = { width } as unknown as TransformSrcsetOptions;

      it(`width ${String(width)}: transformSrcset, imageSrcset and their signed twins`, async () => {
        expectArgumentError(
          caught(() => transformSrcset(photo, options)),
          message,
        );
        expectArgumentError(
          caught(() => kiln.imageSrcset(photo, options)),
          message,
        );
        expectArgumentError(
          await rejection(signedTransformSrcset(photo, options, key)),
          message,
        );
        expectArgumentError(await rejection(kiln.signedImageSrcset(photo, options)), message);
      });
    }

    it("throws for media of unknown size, which would otherwise give null", async () => {
      const options = { widths: [640], width: 800 } as unknown as TransformSrcsetOptions;

      expect(transformSrcset(unsized, { widths: [640] })).toBeNull();
      expectArgumentError(
        caught(() => transformSrcset(unsized, options)),
        message,
      );
      expectArgumentError(
        caught(() => kiln.imageSrcset(unsized, options)),
        message,
      );
      expectArgumentError(
        await rejection(signedTransformSrcset(unsized, options, key)),
        message,
      );
      expectArgumentError(await rejection(kiln.signedImageSrcset(unsized, options)), message);
    });

    it("is refused by the type", () => {
      // @ts-expect-error `width` is not a srcset option; pass `widths`.
      const options: TransformSrcsetOptions = { width: 800 };
      expect(options).toEqual({ width: 800 });
    });
  });

  it("a negative srcset width, signed or not", async () => {
    const message = prefix + "widths[] must be a positive integer (got -1).";

    expectArgumentError(
      caught(() => transformSrcset(photo, { widths: [-1] })),
      message,
    );
    expectArgumentError(
      caught(() => kiln.imageSrcset(photo, { widths: [-1] })),
      message,
    );
    expectArgumentError(
      await rejection(signedTransformSrcset(photo, { widths: [-1] }, key)),
      message,
    );
    expectArgumentError(
      await rejection(kiln.signedImageSrcset(photo, { widths: [-1] })),
      message,
    );
  });

  it("is still an Error, so a caller catching Error keeps catching it", () => {
    const error = caught(() => transformPath(photo, { width: 0 }));
    expect(error).toBeInstanceOf(Error);
    expect((error as Error).name).toBe("KilnArgumentError");
  });
});

function caught(call: () => unknown): unknown {
  try {
    call();
  } catch (error) {
    return error;
  }
  throw new Error("expected the call to throw");
}

async function rejection(promise: Promise<unknown>): Promise<unknown> {
  return promise.then(
    () => {
      throw new Error("expected the promise to reject");
    },
    (error: unknown) => error,
  );
}

function expectArgumentError(error: unknown, message: string): void {
  expect(error).toBeInstanceOf(KilnArgumentError);
  expect(isKilnError(error)).toBe(true);
  expect((error as KilnArgumentError).code).toBe("invalid_argument");
  expect((error as KilnArgumentError).message).toBe(message);
}

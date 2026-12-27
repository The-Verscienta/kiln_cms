defmodule KilnCMSWeb.OpenApi do
  @moduledoc """
  Customizes the OpenAPI 3 spec that AshJsonApi generates for the headless
  JSON:API surface (`KilnCMS.CMS`).

  AshJsonApi derives the bulk of the spec — every content path, schema and the
  `bearerAuth` security scheme — from the resources' `json_api` config. This
  module is wired in as the `:modify_open_api` callback on
  `KilnCMSWeb.AshJsonApiRouter` (issue #37) and layers in the bits AshJsonApi
  can't infer from the resources alone:

    * a human-readable `info` block (description, contact, license) that covers
      **authentication** and the wider delivery surface (GraphQL, webhooks,
      preview tokens) which live outside the JSON:API router;
    * concrete `servers` for dev/prod so "Try it out" in Swagger UI targets the
      running host;
    * relaxing the global security requirement so the spec reflects reality —
      published content is world-readable, a bearer token only *widens* access
      to drafts;
    * how to spell `custom_where` in a query string, which OpenAPI has no
      parameter style for (#4012).

  The result is published at `/api/json/open_api` wherever `:api_docs` is on (#567) and is
  the spec backing the Swagger UI at `/api/json/swaggerui`.
  """

  @version Mix.Project.config()[:version]

  @description """
  The [JSON:API](https://jsonapi.org/)-compliant headless surface of
  **KilnCMS**: reads, search and — since #330 — writes, for the core content
  types **Page** and **Post**, admin-defined types through **Entry**
  (`/api/json/entries`, described by `/api/json/type-definitions`), the
  **MediaItem** library, and the taxonomy (**Tag**, **TagGroup**, **Category**)
  plus **Redirect**.

  ## Authentication

  Requests are **anonymous by default** and resolved through each resource's read
  policy, so an unauthenticated caller only ever sees **published** content — no
  credentials are required for the public delivery use case.

  A credential widens that, as far as its account's role allows. Both kinds go
  in the same header:

  ```
  Authorization: Bearer <credential>
  ```

    * **API key** (`kiln_…`, the `apiKeyAuth` scheme) — minted at
      `/editor/api-keys`, acting as the account that minted it and bounded by
      the key's `access` scope. A `read` key reads what its account may read;
      a `read_write` key may also **write**: create and update drafts, submit
      for review, and — on an admin account — publish, unpublish, return to
      draft and soft-delete. A `draft_write` key may only create drafts and
      edit its own drafts (no review, publishing, deletes or media). The key
      for server-to-server use.
    * **User JWT** (the `bearerAuth` scheme) — an AshAuthentication token from
      **`POST /api/auth/sign_in`** (documented below), with that user's role.

  Either credential also authenticates the GraphQL endpoint (`POST /gql`) and
  its WebSocket. See `docs/api.md` and, for the write routes, `docs/json-api.md`
  → "Writing".

  ## Content negotiation

  Every request and response uses the JSON:API media type:

  ```
  Accept: application/vnd.api+json
  Content-Type: application/vnd.api+json
  ```

  ## Filtering, sorting & pagination

  Collection routes accept `filter[<field>]=`, `sort=<field>` (prefix `-` for
  descending) and the `page[...]` family (`page[limit]` defaults to 25, capped
  at 100; `page[offset]`, `page[after]`/`page[before]` keyset cursors,
  `page[count]=true`). Full reference: `docs/json-api.md`.

  ## Beyond JSON:API

  The JSON:API router is one of several headless surfaces. Those with an
  operation below are marked; the rest are in `docs/api.md`.

    * **GraphQL** delivery, search and authoring at `POST /gql`
      (`docs/headless-graphql-api.md`); its schema as SDL at
      `GET /api/graphql/schema.graphql` (operation below).
    * **Fired artifacts** — the rendered block tree — at
      `GET /api/content/:type/:slug` (operation below).
    * **Media upload** at `POST /api/media` (multipart), `POST /api/media/import-url`
      and the presigned direct-upload pair under `/api/media/uploads`
      (`docs/api.md` → "Uploading media"). Metadata edits are the JSON:API
      `PATCH /api/json/media-items/{id}` below.
    * **Site defaults** for link previews at `GET /api/site` (operation
      below): the site's name, X (Twitter) handle and default share image.
    * **Search, resolve, menus, locales, forms, related, ask, provenance** under
      `/api/*`.
    * **Security posture** for monitoring at `GET /api/security/posture`
      (operation below): a site administrator's checks as JSON, behind the
      site's admin allowlist.
    * **Plugin health** for monitoring at `GET /api/security/plugin-health`
      (operation below): the installed plugins' cached health, for a platform
      administrator, behind the site's admin allowlist.
    * **MCP** for LLM authoring clients at `/mcp` (`docs/mcp.md`).
    * **Outbound webhooks** (HMAC-signed) on publish/unpublish/update.
    * **Signed preview URLs** for unpublished content at `GET /preview/:token`
      (operation below).

  ## This document

  A production build serves it only to a caller holding an API key, unless the
  operator turns the public documentation on (`API_DOCS_ENABLED`). The copy
  committed at `docs/api/openapi.json` describes the stock build.
  """

  @doc """
  AshJsonApi `:modify_open_api` callback. Receives the generated
  `%OpenApiSpex.OpenApi{}`, the (optional) `conn` and the router opts, and
  returns the enriched spec.
  """
  def modify(spec, conn, _opts) do
    %{
      spec
      | paths:
          spec.paths
          |> describe_custom_where()
          |> Map.merge(auth_paths())
          |> Map.merge(delivery_paths())
          |> Map.merge(media_paths())
          |> Map.merge(admin_paths()),
        info: %{
          spec.info
          | title: "KilnCMS Headless API",
            version: @version,
            description: @description,
            contact: %OpenApiSpex.Contact{
              name: "KilnCMS",
              url: "https://github.com/The-Verscienta/kiln_cms"
            },
            license: %OpenApiSpex.License{
              name: "MIT",
              url: "https://github.com/The-Verscienta/kiln_cms/blob/main/LICENSE"
            }
        },
        servers: servers(spec, conn),
        components: add_api_key_scheme(spec.components),
        # Published content is world-readable; a credential only widens access.
        # An empty requirement alongside the two schemes marks auth as optional
        # rather than required on every operation.
        security: [%{}, %{"apiKeyAuth" => []}, %{"bearerAuth" => []}]
    }
  end

  # The generated parameter is an array of objects with `style: form`, and
  # OpenAPI defines no query-string spelling for that, so a client generated
  # from the document can't build one. The description says it in words (#4012).
  @custom_where_description """
  Typed conditions on custom fields; a record has to meet all of them. OpenAPI \
  can't express how this array of objects is spelled in a query string, so a \
  generated client has to build it itself: number the conditions from 0, with \
  one bracket per key.

  `custom_where[0][name]=price&custom_where[0][int][gt]=10&custom_where[1][name]=color&custom_where[1][string][in][]=red&custom_where[1][string][in][]=blue`

  Each condition has a `name` and exactly one of `string`, `int`, `float`, \
  `boolean`, `date` or `date_time`, holding the operators; or it is one group, \
  `_or` / `_and` (numbered conditions) or `_not` (one condition). At most 10 \
  conditions at the top. Full reference: `docs/json-api.md`, "Typed conditions".
  """

  defp describe_custom_where(paths) do
    Map.new(paths, fn {path, item} ->
      {path, Map.update!(item, :get, &describe_custom_where_parameter/1)}
    end)
  end

  defp describe_custom_where_parameter(%OpenApiSpex.Operation{parameters: [_ | _]} = operation) do
    parameters =
      Enum.map(operation.parameters, fn
        %OpenApiSpex.Parameter{name: name} = parameter
        when name in [:custom_where, "custom_where", "custom_where[]"] ->
          # AshJsonApi 1.9 names every array parameter `name[]`. That is right for
          # an array of values (`tag_ids[]`), but a condition is an object and
          # needs an index, so this one keeps its plain name.
          %{
            parameter
            | name: :custom_where,
              description: String.trim(@custom_where_description)
          }

        other ->
          other
      end)

    %{operation | parameters: parameters}
  end

  defp describe_custom_where_parameter(operation), do: operation

  # AshJsonApi declares one scheme, the user JWT. API keys ride the same
  # `Authorization: Bearer` header (`KilnCMSWeb.Plugs.ApiKeyAuth` tells them
  # apart by prefix), and they are the credential the write routes are built
  # for, so they get a scheme of their own for clients to generate against.
  defp add_api_key_scheme(components) do
    schemes =
      components
      |> Map.get(:securitySchemes, %{})
      |> Map.put("apiKeyAuth", %OpenApiSpex.SecurityScheme{
        type: "http",
        scheme: "bearer",
        bearerFormat: "kiln_ API key",
        description:
          "An API key minted at `/editor/api-keys`, sent as " <>
            "`Authorization: Bearer kiln_…`. Acts as its owning account, bounded " <>
            "by the key's `access` scope (`read`, `read_write`, or `draft_write`, which " <>
            "may only create drafts and edit its own drafts)."
      })

    Map.put(components, :securitySchemes, schemes)
  end

  # The headless sign-in endpoint lives outside the AshJsonApi domain (it's a
  # plain Phoenix controller), so AshJsonApi can't derive it — describe it here.
  defp auth_paths do
    %{
      "/api/auth/sign_in" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Authentication"],
          operationId: "signIn",
          summary: "Exchange credentials for a bearer token",
          description:
            "Sign in with an editor/admin email + password and receive an " <>
              "AshAuthentication JWT for `Authorization: Bearer <token>`. " <>
              "Public; no authentication required.\n\n" <>
              "If the account has two-factor authentication enabled this " <>
              "answers **200** with `two_factor_required` and a short-lived " <>
              "`pending_token` instead of **201** with a JWT — redeem it at " <>
              "`POST /api/auth/sign_in/verify`. Branch on the status code, not " <>
              "on the presence of `token`.\n\n" <>
              "Where the site requires two-step sign-in of the account: during " <>
              "its grace period the **201** carries `second_factor`; past the " <>
              "deadline with no second factor set up (or with only a passkey, " <>
              "which cannot be used headlessly) this answers **403** " <>
              "`second_factor_required` and issues no token. A token issued " <>
              "during the grace period is refused with the same 403 on every " <>
              "request from the deadline. API keys are not affected.",
          # No bearer requirement — this is how you *get* the bearer token.
          security: [],
          requestBody: %OpenApiSpex.RequestBody{
            required: true,
            content: %{
              "application/json" => %OpenApiSpex.MediaType{
                schema: %OpenApiSpex.Schema{
                  type: :object,
                  required: [:email, :password],
                  properties: %{
                    email: %OpenApiSpex.Schema{type: :string, format: :email},
                    password: %OpenApiSpex.Schema{type: :string, format: :password},
                    challenge_token: %OpenApiSpex.Schema{
                      type: :string,
                      description:
                        "A human-verification token. Only read when the operator " <>
                          "has turned on challenges for this endpoint and the " <>
                          "sign-in needs one (a `challenge_required` 401 says so)."
                    }
                  }
                }
              }
            }
          },
          responses: %{
            200 => %OpenApiSpex.Response{
              description:
                "Two-factor required — no token issued. Redeem `pending_token` " <>
                  "at `POST /api/auth/sign_in/verify`.",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{
                  schema: pending_schema()
                }
              }
            },
            201 => %OpenApiSpex.Response{
              description: "Signed in — bearer token issued",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: token_schema()}
              }
            },
            401 => %OpenApiSpex.Response{
              description:
                "Invalid email or password (`invalid_credentials`). Where the " <>
                  "operator has turned on human verification for this endpoint, " <>
                  "also `challenge_required` or `challenge_failed`, whose `meta` " <>
                  "names the provider, `site_key`, `script_url`, `global`, " <>
                  "`onload_param`, `render_options`, `action` and `action_option`, " <>
                  "`interactive` and `api` to draw the widget with; retry with " <>
                  "`challenge_token`."
            },
            403 => %OpenApiSpex.Response{
              description:
                "`second_factor_required` — the site requires two-step sign-in " <>
                  "of this account and its grace period is over. `meta.setup_url` " <>
                  "is the browser page to set it up, `meta.deadline` when the grace " <>
                  "period ended, and `meta.reason` is `passkey_only` when the " <>
                  "account's only second factor is a passkey. No token is issued.\n\n" <>
                  "`password_reset_required` — the password was right, but it " <>
                  "appears in a known data breach and a site this administrator " <>
                  "runs blocks that at sign-in. No token is issued; a reset link " <>
                  "has been emailed to the account. Choose a new password, then " <>
                  "sign in again."
            },
            422 => %OpenApiSpex.Response{description: "Missing email or password"},
            429 => %OpenApiSpex.Response{
              description:
                "Rate limited — per-IP `auth` bucket, or the per-account " <>
                  "sign-in budget. See `Retry-After`."
            },
            503 => %OpenApiSpex.Response{
              description:
                "`challenge_unavailable` — human verification is required and " <>
                  "its provider is unavailable, or the server could not run the " <>
                  "check. See `Retry-After`. Only where the operator has turned " <>
                  "on human verification for this endpoint."
            }
          }
        }
      },
      "/api/auth/sign_in/verify" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Authentication"],
          operationId: "signInVerify",
          summary: "Complete a two-factor sign-in",
          description:
            "Exchange the `pending_token` from `POST /api/auth/sign_in` plus a " <>
              "TOTP code (or a one-time recovery code) for the bearer token. " <>
              "The pending token is valid for 300 seconds; codes are budgeted " <>
              "per account across this endpoint and the browser prompt, so a " <>
              "429 here is not reset by signing in again. When the password " <>
              "step's breach check warned, the response carries `password_breach`.",
          security: [],
          requestBody: %OpenApiSpex.RequestBody{
            required: true,
            content: %{
              "application/json" => %OpenApiSpex.MediaType{
                schema: %OpenApiSpex.Schema{
                  type: :object,
                  required: [:pending_token, :code],
                  properties: %{
                    pending_token: %OpenApiSpex.Schema{
                      type: :string,
                      description: "The `pending_token` from the sign-in response"
                    },
                    code: %OpenApiSpex.Schema{
                      type: :string,
                      description: "6-digit TOTP code, or a recovery code"
                    }
                  }
                }
              }
            }
          },
          responses: %{
            201 => %OpenApiSpex.Response{
              description: "Signed in — bearer token issued",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: token_schema()}
              }
            },
            401 => %OpenApiSpex.Response{
              description:
                "Invalid code (`invalid_code`), or the pending token has " <>
                  "expired or is no longer usable (`pending_expired`)"
            },
            422 => %OpenApiSpex.Response{description: "Missing pending_token or code"},
            429 => %OpenApiSpex.Response{
              description: "Per-account second-factor budget spent — see `Retry-After`"
            }
          }
        }
      },
      "/api/auth/recovery" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Authentication"],
          operationId: "requestRecovery",
          summary: "Ask for a password-reset, magic sign-in or sign-in unlock email",
          description:
            "Starts an account recovery for a headless front end. `kind` picks the " <>
              "email: `password_reset` (a link to choose a new password), " <>
              "`magic_link` (a one-time sign-in link) or `sign_in_unlock` (a link " <>
              "that lifts the pause sign-in takes after too many attempts; it only " <>
              "opens on the site this request was made on).\n\n" <>
              "Answers **202** with the same body for every address, whether or not " <>
              "it has an account, and without waiting for the lookup: only the " <>
              "mailbox learns whether anything was sent. Each kind keeps its own " <>
              "per-address email limit, which is applied silently. The links open " <>
              "in a browser; there is no API route that redeems one. Public; " <>
              "charged to the per-IP `auth` limit.",
          security: [],
          requestBody: %OpenApiSpex.RequestBody{
            required: true,
            content: %{
              "application/json" => %OpenApiSpex.MediaType{
                schema: %OpenApiSpex.Schema{
                  type: :object,
                  required: [:email, :kind],
                  properties: %{
                    email: %OpenApiSpex.Schema{
                      type: :string,
                      description:
                        "The address to recover. Any non-blank string is accepted; " <>
                          "one with no account is answered the same way."
                    },
                    kind: %OpenApiSpex.Schema{
                      type: :string,
                      enum: ["password_reset", "magic_link", "sign_in_unlock"]
                    }
                  }
                }
              }
            }
          },
          responses: %{
            202 => %OpenApiSpex.Response{
              description:
                "Accepted. The same for every address; an email goes out only " <>
                  "where the account exists and the kind applies to it.",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{
                  schema: %OpenApiSpex.Schema{
                    type: :object,
                    required: [:status],
                    properties: %{
                      status: %OpenApiSpex.Schema{type: :string, enum: ["accepted"]}
                    }
                  }
                }
              }
            },
            422 => %OpenApiSpex.Response{
              description:
                "`missing_parameters` (no `email` or `kind`, or an `email` that is " <>
                  "not a non-empty string) or `invalid_kind`. Says nothing about " <>
                  "any account."
            },
            429 => %OpenApiSpex.Response{
              description: "Rate limited — per-IP `auth` bucket. See `Retry-After`."
            }
          }
        }
      },
      "/api/keys/rotate" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Authentication"],
          operationId: "rotateApiKey",
          summary: "Exchange a drafts-only API key for a fresh one",
          description:
            "A `draft_write` key minted with a rotation window (`rotatable_until`) " <>
              "exchanges itself for a new key with the same owner, scope and name. " <>
              "The new key expires at the draft-write lifetime cap or at " <>
              "`rotatable_until`, whichever is sooner. The presenting key is " <>
              "revoked in the same transaction: store the new key before you stop " <>
              "using the old one, and rotate from one place. Presenting a " <>
              "rotated-away key here again more than 120 seconds after it was " <>
              "rotated revokes the whole rotation chain and alerts the " <>
              "administrators. Empty body. Rate limited by the `auth` bucket.",
          security: [%{"bearerAuth" => []}],
          responses: %{
            201 => %OpenApiSpex.Response{
              description: "Rotated. `api_key` is shown once.",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: rotated_key_schema()}
              }
            },
            401 => %OpenApiSpex.Response{
              description:
                "No `Bearer kiln_…` key, or it is revoked, expired or unknown " <>
                  "(`invalid_api_key`)"
            },
            403 => %OpenApiSpex.Response{
              description: "Not a drafts-only key with an open rotation window (`forbidden`)"
            },
            409 => %OpenApiSpex.Response{
              description:
                "The key was revoked or rotated by a concurrent request, or its " <>
                  "owner may now edit or publish (`not_rotatable`)"
            },
            429 => %OpenApiSpex.Response{description: "Rate limited — see `Retry-After`"},
            500 => %OpenApiSpex.Response{
              description: "Server failure; the key is unchanged, retry later"
            }
          }
        }
      }
    }
  end

  defp rotated_key_schema do
    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        data: %OpenApiSpex.Schema{
          type: :object,
          required: [:id, :api_key, :expires_at, :rotatable_until, :rotated_from_id],
          properties: %{
            id: %OpenApiSpex.Schema{type: :string, format: :uuid},
            api_key: %OpenApiSpex.Schema{
              type: :string,
              description: "The new key's plaintext, `kiln_…`. Shown once."
            },
            expires_at: %OpenApiSpex.Schema{type: :string, format: :"date-time"},
            rotatable_until: %OpenApiSpex.Schema{type: :string, format: :"date-time"},
            rotated_from_id: %OpenApiSpex.Schema{type: :string, format: :uuid}
          }
        }
      }
    }
  end

  defp token_schema do
    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        token: %OpenApiSpex.Schema{type: :string, description: "JWT bearer token"},
        user: %OpenApiSpex.Schema{
          type: :object,
          properties: %{
            id: %OpenApiSpex.Schema{type: :string, format: :uuid},
            email: %OpenApiSpex.Schema{type: :string},
            role: %OpenApiSpex.Schema{type: :string, enum: ["admin", "editor", "viewer"]}
          }
        },
        second_factor: %OpenApiSpex.Schema{
          type: :object,
          description:
            "Present only when the site requires two-step sign-in of this account " <>
              "and it has not set it up yet: from `deadline` on, the token stops " <>
              "working and signing in is refused until it does.",
          properties: %{
            required: %OpenApiSpex.Schema{type: :boolean, enum: [true]},
            deadline: %OpenApiSpex.Schema{type: :string, format: :"date-time"}
          }
        },
        password_breach: %OpenApiSpex.Schema{
          type: :object,
          description:
            "Present only on a sign-in by an administrator whose site checks " <>
              "passwords at sign-in and warns: the password appears in a known data " <>
              "breach. Carried by the one-step sign-in's response, or by " <>
              "`POST /api/auth/sign_in/verify`'s when the password step warned. " <>
              "Signing in still worked; change the password soon.",
          properties: %{
            status: %OpenApiSpex.Schema{type: :string, enum: ["breached"]}
          }
        }
      }
    }
  end

  defp pending_schema do
    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        two_factor_required: %OpenApiSpex.Schema{type: :boolean, enum: [true]},
        pending_token: %OpenApiSpex.Schema{
          type: :string,
          description:
            "Opaque and encrypted. Treat it as a credential: it names the " <>
              "account and carries the sign-in this exchange will complete. " <>
              "Redeemed at most once, and only for `expires_in` seconds."
        },
        expires_in: %OpenApiSpex.Schema{
          type: :integer,
          description: "Seconds the pending token remains valid"
        }
      }
    }
  end

  # Headless surfaces that live outside the AshJsonApi domain — the fired-artifact
  # endpoint and signed preview links — so Swagger documents them as real
  # operations instead of only prose (#191).
  defp delivery_paths do
    %{
      "/api/content/{type}/{slug}" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Delivery"],
          operationId: "getArtifact",
          summary: "Fetch a published document's fired artifact",
          description:
            "Returns the immutable, pre-compiled output for a published page/post " <>
              "(Kiln v2 — D9). `surface` selects `json` (default), `json_ld`, " <>
              "`web`, or `llm` — `llm` responds with raw `text/markdown` (#357), " <>
              "every other surface with JSON. Public; only published content is " <>
              "reachable. A 503 with `Retry-After` means the artifact is still " <>
              "compiling.",
          security: [],
          parameters: [
            path_param(:type, "Content type (e.g. `page`, `post`)"),
            path_param(:slug, "Content slug"),
            query_param(:surface, "Artifact surface", enum: ["json", "json_ld", "web", "llm"]),
            query_param(:locale, "Locale code (defaults to the site default)"),
            query_param(
              :expand,
              "Comma-separated `:reference` custom fields (at most 10) whose targets " <>
                "to add under `expanded`, each with its own `json` artifact. " <>
                "Only targets an anonymous reader may read; `surface=json` only."
            )
          ],
          responses: %{
            200 => %OpenApiSpex.Response{
              description: "The fired artifact for the requested surface"
            },
            400 => %OpenApiSpex.Response{
              description: "`invalid_expand`: a malformed `expand`, or one on another surface"
            },
            404 => %OpenApiSpex.Response{description: "Unknown type/slug or unpublished content"},
            503 => %OpenApiSpex.Response{
              description: "Artifact is compiling — retry after the header delay"
            }
          }
        }
      },
      "/api/site" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Delivery"],
          operationId: "getSite",
          summary: "Fetch the site's link-preview defaults",
          description:
            "The site-level values a headless front end falls back to for its " <>
              "Open Graph and X (Twitter) card tags when a document's own " <>
              "`social` object has none: the values this site's own pages " <>
              "carry. Every key is always present. Public; a credential is " <>
              "accepted and changes nothing, but an invalid one is a 401. " <>
              "Anonymous responses are shared-cacheable for 60 seconds with an " <>
              "ETag, and a branding save purges the site's CDN key. A 503 with " <>
              "`Retry-After` means the site's branding could not be read.",
          security: [],
          responses: %{
            200 => %OpenApiSpex.Response{
              description: "The site's link-preview defaults",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: site_defaults_schema()}
              }
            },
            401 => error_response("An invalid credential (API key or bearer token)"),
            404 => %OpenApiSpex.Response{
              description: "No site serves this host (strict host matching)"
            },
            429 => %OpenApiSpex.Response{description: "Rate limited — see `Retry-After`"},
            503 =>
              error_response(
                "The site's branding could not be read (`temporarily_unavailable`) — " <>
                  "retry after the `Retry-After` delay"
              )
          }
        }
      },
      "/api/graphql/schema.graphql" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Delivery"],
          operationId: "getGraphqlSchema",
          summary: "Fetch the GraphQL schema as SDL",
          description:
            "The running site's GraphQL schema, for codegen where introspection " <>
              "is off. Public wherever GraphQL introspection is enabled; " <>
              "otherwise it needs an API key (`apiKeyAuth`), and anyone else " <>
              "gets a 404.",
          security: [%{}, %{"apiKeyAuth" => []}],
          responses: %{
            200 => %OpenApiSpex.Response{
              description: "The schema in GraphQL SDL",
              content: %{
                "application/graphql" => %OpenApiSpex.MediaType{
                  schema: %OpenApiSpex.Schema{type: :string}
                }
              }
            },
            404 => %OpenApiSpex.Response{
              description: "Introspection is off and the request carried no API key"
            }
          }
        }
      },
      "/preview/{token}" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Delivery"],
          operationId: "getPreview",
          summary: "Fetch an unpublished document via a signed preview token",
          description:
            "Returns a single referenced draft of any content type (curated public fields; " <>
              "a live document's unpublished working copy) " <>
              "for a short-lived signed token. No account needed; the token is the " <>
              "credential.",
          security: [],
          parameters: [path_param(:token, "Signed preview token")],
          responses: %{
            200 => %OpenApiSpex.Response{description: "The draft document"},
            404 => %OpenApiSpex.Response{description: "Invalid or expired preview link"}
          }
        }
      },
      "/api/content/{type}/{id}/preview-token" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Delivery"],
          operationId: "createPreviewToken",
          summary: "Mint a short-lived preview link for one draft",
          description:
            "Returns a signed, read-only token for this one document (redeem it at " <>
              "`GET /preview/{token}`), its shareable `url` on the owning site's host, " <>
              "and when it expires (15 minutes). Requires a caller who sees this " <>
              "document's drafts as an editor; a `:read` API key is enough.",
          security: [%{"bearerAuth" => []}],
          parameters: [
            path_param(:type, "Content type name, e.g. `post`"),
            path_param(:id, "The document's id")
          ],
          responses: %{
            201 => %OpenApiSpex.Response{
              description: "`{token, url, type, id, expires_at, expires_in}`"
            },
            401 => %OpenApiSpex.Response{description: "No (valid) credential"},
            403 => %OpenApiSpex.Response{
              description: "Readable, but not as an editor (e.g. a viewer on a published page)"
            },
            404 => %OpenApiSpex.Response{description: "Unknown type or document"}
          }
        }
      }
    }
  end

  # `GET /api/site` (#2577): `KilnCMSWeb.SiteDefaults`. Every key required, so
  # a typed client never has to tell "absent" from "null".
  defp site_defaults_schema do
    %OpenApiSpex.Schema{
      type: :object,
      required: [:site_name, :twitter_site, :social_image_url],
      properties: %{
        site_name: %OpenApiSpex.Schema{
          type: :string,
          description:
            "The site's name, as its pages' `<title>` carries it. An unbranded " <>
              "site answers the operator's default name, or `KilnCMS`"
        },
        twitter_site: %OpenApiSpex.Schema{
          type: :string,
          nullable: true,
          description: "The site's X (Twitter) handle as `@handle`, or `null`"
        },
        social_image_url: %OpenApiSpex.Schema{
          type: :string,
          format: :uri,
          nullable: true,
          description:
            "The default share image, an absolute http(s) URL on the site's own " <>
              "host (or a CDN's), or `null`"
        }
      }
    }
  end

  # The media upload API (`KilnCMSWeb.MediaUploadController`) — plain Phoenix
  # routes like the two above, so AshJsonApi cannot derive them. Every
  # operation needs a `:read_write` key (or JWT) on an editor/admin account;
  # the refusals share `KilnCMSWeb.ApiError`'s envelope and its `code`s are the
  # ones docs/api.md's "Upload errors" table lists.
  defp media_paths do
    %{
      "/api/media" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Media"],
          operationId: "uploadMedia",
          summary: "Upload a file to the media library",
          description:
            "Multipart upload of one `file`, with optional metadata. The file is " <>
              "byte-sniffed (its name and `Content-Type` are ignored), size-capped " <>
              "per kind (images 10 MB, documents 25 MB, captions 2 MB, audio " <>
              "100 MB, video 500 MB), metadata-stripped, stored and recorded as " <>
              "the credential's user — the media library's own pipeline. The " <>
              "caller is authorized **before** the body is read. Rate limited by " <>
              "the `media_upload` bucket on top of `api`.",
          security: [%{"bearerAuth" => []}],
          requestBody: %OpenApiSpex.RequestBody{
            required: true,
            content: %{
              "multipart/form-data" => %OpenApiSpex.MediaType{
                schema: %OpenApiSpex.Schema{
                  type: :object,
                  required: [:file],
                  properties:
                    Map.merge(media_metadata_properties(), %{
                      file: %OpenApiSpex.Schema{type: :string, format: :binary},
                      "tag_ids[]": %OpenApiSpex.Schema{
                        type: :array,
                        items: %OpenApiSpex.Schema{type: :string, format: :uuid},
                        description: "Tag ids, one repeated field per id"
                      }
                    })
                    |> Map.delete(:tag_ids)
                }
              }
            }
          },
          responses:
            media_created_responses(%{
              413 => error_response("Over the cap for the file's kind (`too_large`)"),
              415 => error_response("Not a kind the library accepts (`unsupported_media_type`)"),
              422 =>
                error_response(
                  "`missing_file`, `invalid_parameter`, `create_failed`, `encrypted`, " <>
                    "`strip_unavailable` or `strip_failed`"
                ),
              502 => error_response("The object store refused the write (`storage_failed`)")
            })
        }
      },
      "/api/media/import-url" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Media"],
          operationId: "importMediaFromUrl",
          summary: "Import a file from a public URL",
          description:
            "The server fetches `url` through its SSRF-guarded fetcher — public " <>
              "http(s) addresses only, resolved once and connected to by address, " <>
              "up to three redirects each re-validated, at most 25 MB, the " <>
              "download limited to 60 seconds — and ingests it exactly like an upload.",
          security: [%{"bearerAuth" => []}],
          requestBody:
            json_body(
              [:url],
              Map.merge(media_metadata_properties(), %{
                url: %OpenApiSpex.Schema{type: :string, format: :uri},
                filename: %OpenApiSpex.Schema{
                  type: :string,
                  description: "Name to record instead of the one the URL's path implies"
                }
              })
            ),
          responses:
            media_created_responses(%{
              413 => error_response("Over the kind's cap, or the 25 MB import cap (`too_large`)"),
              415 => error_response("Not a kind the library accepts (`unsupported_media_type`)"),
              422 =>
                error_response(
                  "`unsafe_url` (not a public address), `fetch_failed` (no 2xx, " <>
                    "or didn't finish downloading in time), `invalid_parameter`, " <>
                    "`create_failed`, or a strip refusal"
                ),
              502 => error_response("The object store refused the write (`storage_failed`)"),
              503 =>
                media_unavailable_response(
                  "`temporarily_unavailable` (no room to start another download — " <>
                    "see `Retry-After`)"
                )
            })
        }
      },
      "/api/media/uploads" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Media"],
          operationId: "beginDirectUpload",
          summary: "Start a direct upload: get a presigned PUT URL",
          description:
            "For files too large to send through the app. Returns a URL to " <>
              "`PUT` exactly `byte_size` bytes to (in the deployment's private " <>
              "bucket, valid 15 minutes, the length signed in — send `headers` as " <>
              "given) and a `token` for `POST /api/media/uploads/complete`, valid " <>
              "one hour for the same user on the same site. Needs S3 storage " <>
              "with a private bucket; otherwise 501.",
          security: [%{"bearerAuth" => []}],
          requestBody:
            json_body([:filename, :byte_size], %{
              filename: %OpenApiSpex.Schema{type: :string},
              byte_size: %OpenApiSpex.Schema{
                type: :integer,
                minimum: 1,
                description: "The file's exact size in bytes"
              }
            }),
          responses:
            auth_error_responses(%{
              201 => %OpenApiSpex.Response{
                description: "Upload issued",
                content: %{
                  "application/json" => %OpenApiSpex.MediaType{schema: direct_upload_schema()}
                }
              },
              413 => error_response("`byte_size` is over the largest upload cap (`too_large`)"),
              422 =>
                error_response("Missing or invalid `filename`/`byte_size` (`invalid_parameter`)"),
              501 =>
                error_response(
                  "This deployment can't presign — no S3 private bucket (`direct_uploads_unavailable`)"
                ),
              502 => error_response("The upload's cleanup couldn't be queued (`storage_failed`)")
            })
        }
      },
      "/api/media/uploads/complete" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Media"],
          operationId: "completeDirectUpload",
          summary: "Finish a direct upload",
          description:
            "Runs the staged object through the same pipeline as " <>
              "`POST /api/media`, then deletes the staged copy whatever the " <>
              "outcome. A token completes once. Metadata is set here.",
          security: [%{"bearerAuth" => []}],
          requestBody:
            json_body(
              [:token],
              Map.put(media_metadata_properties(), :token, %OpenApiSpex.Schema{
                type: :string,
                description: "The `token` from `POST /api/media/uploads`"
              })
            ),
          responses:
            media_created_responses(%{
              413 => error_response("Over the cap for the file's kind (`too_large`)"),
              415 => error_response("Not a kind the library accepts (`unsupported_media_type`)"),
              422 =>
                error_response(
                  "`invalid_upload_token`, `not_uploaded` (nothing staged, already " <>
                    "completed, or being completed by another request), `size_mismatch`, " <>
                    "`invalid_parameter`, `create_failed`, or a strip refusal"
                ),
              501 => error_response("No S3 private bucket (`direct_uploads_unavailable`)"),
              502 =>
                error_response(
                  "The object store refused the write, or the upload was interrupted " <>
                    "and must be started again (`storage_failed`)"
                ),
              503 =>
                media_unavailable_response(
                  "`storage_unavailable` (the object store couldn't be asked whether " <>
                    "the upload is there, or it failed while the upload was being " <>
                    "copied; the token is not spent, so retry this " <>
                    "completion — see `Retry-After`)"
                )
            })
        }
      }
    }
  end

  # The metadata every upload route accepts (JSON spelling; multipart sends the
  # same names as form fields, `tag_ids[]` repeated).
  defp media_metadata_properties do
    %{
      alt: %OpenApiSpex.Schema{type: :string},
      caption: %OpenApiSpex.Schema{type: :string},
      decorative: %OpenApiSpex.Schema{
        type: :boolean,
        description: "A decorative image correctly has no alt text"
      },
      focal_x: %OpenApiSpex.Schema{type: :number, minimum: 0, maximum: 1, default: 0.5},
      focal_y: %OpenApiSpex.Schema{type: :number, minimum: 0, maximum: 1, default: 0.5},
      tag_ids: %OpenApiSpex.Schema{
        type: :array,
        items: %OpenApiSpex.Schema{type: :string, format: :uuid},
        description: "Tags on this site to attach"
      }
    }
  end

  defp json_body(required, properties) do
    %OpenApiSpex.RequestBody{
      required: true,
      content: %{
        "application/json" => %OpenApiSpex.MediaType{
          schema: %OpenApiSpex.Schema{type: :object, required: required, properties: properties}
        }
      }
    }
  end

  # Every upload route can refuse with these two 503s; a route that has one
  # of its own passes `media_unavailable_response/1` instead.
  defp media_created_responses(errors) do
    errors
    |> Map.put_new(503, media_unavailable_response(nil))
    |> Map.put(201, %OpenApiSpex.Response{
      description:
        "Created. `Location` names the item's JSON:API route; the body is the " <>
          "same resource object `GET /api/json/media-items/{id}` serves, plus " <>
          "`kind` and `meta.processing`.",
      headers: %{
        "location" => %OpenApiSpex.Header{
          description: "`/api/json/media-items/{id}`",
          schema: %OpenApiSpex.Schema{type: :string}
        }
      },
      content: %{"application/json" => %OpenApiSpex.MediaType{schema: media_item_schema()}}
    })
    |> auth_error_responses()
  end

  # `insufficient_storage` and `site_storage_unavailable`, plus a route's own
  # 503 code when it has one.
  defp media_unavailable_response(own) do
    shared =
      "`insufficient_storage` (out of temp disk to strip a video — see " <>
        "`Retry-After`) or `site_storage_unavailable` (the site's own object " <>
        "storage can't be used right now)"

    error_response(if own, do: own <> ", " <> shared, else: shared)
  end

  # Admin surfaces for machines (`KilnCMSWeb.SecurityPostureController`,
  # `KilnCMSWeb.PluginHealthController`): a credential is required, so
  # `security` lists no empty requirement. Value sets are open (each JSON
  # module's contract), so no field carries an `enum`; the description lists
  # today's values.
  defp admin_paths do
    %{
      "/api/security/posture" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Monitoring"],
          operationId: "getSecurityPosture",
          summary: "Read the site's security posture",
          description:
            "The Security posture page's checks as JSON, for monitoring (#2521). " <>
              "Needs a bearer JWT or API key of an administrator of the request's site " <>
              "(not a `draft_write` key); a platform administrator also gets the " <>
              "deployment's checks. Behind the site's admin allowlist. Runs the checks " <>
              "at most once per site and scope set every 30 seconds per node, so " <>
              "`generated_at` may be that old. Never includes a check's details. " <>
              "Additive only: read checks by `id`, and tolerate status values and " <>
              "`counts` keys you do not know. Every answer is `Cache-Control: " <>
              "private, no-store`.",
          security: [%{"apiKeyAuth" => []}, %{"bearerAuth" => []}],
          responses: %{
            200 => %OpenApiSpex.Response{
              description: "The site's posture",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: posture_schema()}
              }
            },
            401 =>
              error_response(
                "No credential (`unauthenticated`), or one that does not verify (`invalid_token`)"
              ),
            403 =>
              error_response(
                "Not an administrator of this site, or a `draft_write` key (`forbidden`); " <>
                  "or an address outside the site's admin allowlist (`network_not_allowed`)"
              ),
            429 => error_response("`api` bucket spent — see `Retry-After`"),
            503 =>
              error_response(
                "`temporarily_unavailable`: the site's checks are already running " <>
                  "(`Retry-After: 5`), or its admin allowlist could not be read " <>
                  "(`Retry-After: 30`)"
              )
          }
        }
      },
      "/api/security/plugin-health" => %OpenApiSpex.PathItem{
        get: %OpenApiSpex.Operation{
          tags: ["Monitoring"],
          operationId: "getPluginHealth",
          summary: "Read the installed plugins' cached health",
          description:
            "The installed plugins' health as JSON, for monitoring (#2571): integrity " <>
              "against hex.pm, security notices and abandonment, per plugin. Needs a " <>
              "bearer JWT or API key of a platform administrator (not a `draft_write` " <>
              "key); a site administrator is refused. Behind the host site's admin " <>
              "allowlist. Answers from the answering node's cache only and never asks " <>
              "hex.pm or the notices feed, nor starts a check: a node with no fresh " <>
              "check answers `state: not_checked`. The same body on every site's host. " <>
              "Additive only: read plugins by `id`, read `state` before `plugins`, and " <>
              "tolerate values and `counts` keys you do not know. Every answer is " <>
              "`Cache-Control: private, no-store`.",
          security: [%{"apiKeyAuth" => []}, %{"bearerAuth" => []}],
          responses: %{
            200 => %OpenApiSpex.Response{
              description: "The installed plugins' cached health",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: plugin_health_schema()}
              }
            },
            401 =>
              error_response(
                "No credential (`unauthenticated`), or one that does not verify (`invalid_token`)"
              ),
            403 =>
              error_response(
                "Not a platform administrator, or a `draft_write` key (`forbidden`); " <>
                  "or an address outside the site's admin allowlist (`network_not_allowed`)"
              ),
            429 => error_response("`api` bucket spent — see `Retry-After`"),
            503 =>
              error_response(
                "`temporarily_unavailable`: the site's admin allowlist could not be read " <>
                  "(`Retry-After: 30`)"
              )
          }
        }
      },
      "/api/security/plugin-health/check" => %OpenApiSpex.PathItem{
        post: %OpenApiSpex.Operation{
          tags: ["Monitoring"],
          operationId: "checkPluginHealth",
          summary: "Start a plugin health check on the answering node",
          description:
            "Starts a forced plugin health check on the node that answers, in the " <>
              "background, and answers `202` at once (#3136). This is what asks hex.pm " <>
              "and the security notices feed. Then poll `GET /api/security/plugin-health` " <>
              "on the same node: after `started` or `in_flight`, until `state` is no longer " <>
              "`not_checked` or 90 seconds have passed (a check's time limit is 75); after " <>
              "`floored`, the GET already has this minute's answer. Each node keeps its own " <>
              "cache, so behind a load balancer repeat the call until every node has " <>
              "answered. Floored at one forced check a minute per node, shared with " <>
              "System's **Check plugins now**. Needs a bearer JWT or a `read_write` API " <>
              "key of a platform administrator (not a `read` or `draft_write` key). " <>
              "Behind the host site's admin allowlist. To see whether the check has ended " <>
              "on a node that already had an answer, compare `checked_at` with the one " <>
              "before: a later one is a new answer, but an unchanged one proves nothing, " <>
              "since it is the older of the hex.pm and notices-feed fetch times. " <>
              "`state` is an open set: treat a value you do not know like `started`. " <>
              "Every answer is `Cache-Control: private, no-store`.",
          security: [%{"apiKeyAuth" => []}, %{"bearerAuth" => []}],
          responses: %{
            202 => %OpenApiSpex.Response{
              description: "What the node did",
              content: %{
                "application/json" => %OpenApiSpex.MediaType{schema: plugin_health_check_schema()}
              }
            },
            401 =>
              error_response(
                "No credential (`unauthenticated`), or one that does not verify (`invalid_token`)"
              ),
            403 =>
              error_response(
                "Not a platform administrator, or a `read` or `draft_write` key " <>
                  "(`forbidden`); or an address outside the site's admin allowlist " <>
                  "(`network_not_allowed`)"
              ),
            429 => error_response("`api` bucket spent — see `Retry-After`"),
            503 =>
              error_response(
                "`temporarily_unavailable`: the site's admin allowlist could not be read " <>
                  "(`Retry-After: 30`), or the node had no free task to run a check in and " <>
                  "none is running (`Retry-After: 5`); nothing was started"
              )
          }
        }
      }
    }
  end

  defp plugin_health_check_schema do
    %OpenApiSpex.Schema{
      type: :object,
      required: ["version", "state"],
      properties: %{
        "version" => %OpenApiSpex.Schema{
          type: :integer,
          description: "`1`. Changes only for a change that breaks this shape."
        },
        "state" => %OpenApiSpex.Schema{
          type: :string,
          description:
            "`started`: a check began; poll the GET. `in_flight`: one was already " <>
              "running; poll the GET. `floored`: a forced check ran on this node less " <>
              "than a minute ago, and the GET has its answer; nothing was started. " <>
              "`disabled`: plugin checks are off. `nothing_to_check`: no plugin comes " <>
              "from Hex, git or a path. An open set."
        }
      }
    }
  end

  defp posture_schema do
    string = fn description -> %OpenApiSpex.Schema{type: :string, description: description} end

    nullable_string = fn description ->
      %OpenApiSpex.Schema{type: :string, nullable: true, description: description}
    end

    %OpenApiSpex.Schema{
      type: :object,
      required: [:version, :generated_at, :org_id, :scopes, :status, :counts, :checks],
      properties: %{
        version: %OpenApiSpex.Schema{
          type: :integer,
          description: "`1`. Changes only for a change that breaks this shape."
        },
        generated_at: %OpenApiSpex.Schema{
          type: :string,
          format: :"date-time",
          description: "When the checks ran (up to 30 seconds ago for a cached answer)"
        },
        org_id: string.("The site's id"),
        scopes: %OpenApiSpex.Schema{
          type: :array,
          items: string.("`site`, or `site` and `deployment` for a platform administrator")
        },
        status: string.("The worst status: `pass`, `warn` or `fail` today"),
        counts: %OpenApiSpex.Schema{
          type: :object,
          description:
            "How many checks have each status: `fail`, `warn`, `error`, `unknown`, " <>
              "`pass`, `n_a` today, every one present",
          additionalProperties: %OpenApiSpex.Schema{type: :integer}
        },
        checks: %OpenApiSpex.Schema{
          type: :array,
          description: "One per check, sorted by `id` (not part of the contract)",
          items: %OpenApiSpex.Schema{
            type: :object,
            required: [
              :id,
              :scope,
              :source,
              :plugin,
              :status,
              :title,
              :summary,
              :fix_path,
              :docs_url,
              :facts,
              :error
            ],
            properties: %{
              id: string.("Stable id, e.g. `core.second_factor`"),
              scope: string.("`site` or `deployment` today"),
              source: string.("`core`, `plugin` or `config` today"),
              plugin: nullable_string.("The contributing plugin's name, for `source: plugin`"),
              status: string.("`pass`, `warn`, `fail`, `unknown`, `n_a` or `error` today"),
              title: string.("English, for a person; not stable"),
              summary: nullable_string.("English, for a person; not stable. `null` on an error"),
              fix_path: nullable_string.("A console path, relative to the site's console host"),
              docs_url: nullable_string.("An `https://` page explaining the check"),
              facts: %OpenApiSpex.Schema{
                type: :object,
                description: "Machine-readable values (at most 20); a check's own keys",
                additionalProperties: %OpenApiSpex.Schema{
                  oneOf: [
                    %OpenApiSpex.Schema{type: :string},
                    %OpenApiSpex.Schema{type: :number},
                    %OpenApiSpex.Schema{type: :boolean}
                  ],
                  nullable: true
                }
              },
              error:
                nullable_string.(
                  "Why a check produced no result: `crashed`, `timeout`, " <>
                    "`invalid_result` or `busy` today"
                )
            }
          }
        }
      }
    }
  end

  defp plugin_health_schema do
    string = fn description -> %OpenApiSpex.Schema{type: :string, description: description} end

    nullable_string = fn description ->
      %OpenApiSpex.Schema{type: :string, nullable: true, description: description}
    end

    nullable_time = fn description ->
      %OpenApiSpex.Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: description
      }
    end

    notice = %OpenApiSpex.Schema{
      type: :object,
      required: [:id, :aliases, :severity, :source, :url, :patched],
      properties: %{
        id: string.("The advisory's id"),
        aliases: %OpenApiSpex.Schema{
          type: :array,
          description: "Other ids it is known by (CVE, GHSA)",
          items: %OpenApiSpex.Schema{type: :string}
        },
        severity: string.("`low`, `medium`, `high`, `critical` or `unknown` today"),
        source: string.("`kiln` (kilncms.dev's notices feed) or `hex` today"),
        url: nullable_string.("An `http(s)://` page about the advisory"),
        patched:
          nullable_string.(
            "The versions that fix it, as the notices feed publishes them (e.g. " <>
              "`1.3.2; 1.2.4`, or `unknown`); free text, not a range to parse. " <>
              "`null` when the feed gives none, and always for a `hex` notice"
          )
      }
    }

    reason = %OpenApiSpex.Schema{
      type: :object,
      required: [:kind, :retirement, :last_release_at, :requirement, :bundled],
      properties: %{
        kind: string.("`retired`, `stale`, `sdk_unsupported` or `sdk_requirement_invalid` today"),
        retirement:
          nullable_string.(
            "For `retired`: `security`, `deprecated`, `invalid`, `renamed` or `other` today"
          ),
        last_release_at: nullable_time.("For `stale`: the last release on Hex"),
        requirement:
          nullable_string.(
            "For `sdk_unsupported` and `sdk_requirement_invalid`: the plugin's " <>
              "`kiln_plugin` requirement"
          ),
        bundled: nullable_string.("For `sdk_unsupported`: the `kiln_plugin` this core bundles")
      }
    }

    plugin = %OpenApiSpex.Schema{
      type: :object,
      required: [
        :id,
        :name,
        :source,
        :package,
        :version,
        :latest_version,
        :overall,
        :integrity,
        :notices,
        :abandonment
      ],
      properties: %{
        id: string.("The plugin's module, e.g. `MyApp.MyPlugin`; unique. Key on this"),
        name: string.("The plugin's own name; may repeat"),
        source: string.("`hex`, `git`, `path`, `overlay` or `unknown` today"),
        package: nullable_string.("The Hex package, for `source: hex`"),
        version: nullable_string.("The installed version"),
        latest_version: nullable_string.("The latest version on Hex, when known"),
        overall:
          string.(
            "`fail`, `warn`, `unknown`, `unverifiable`, `not_applicable` or `ok` today; " <>
              "read a value you do not know as unknown"
          ),
        integrity: %OpenApiSpex.Schema{
          type: :object,
          required: [:status, :reason, :locked, :registry],
          properties: %{
            status:
              string.(
                "`ok`, `mismatch`, `not_found`, `unverifiable`, `not_applicable`, " <>
                  "`unknown` or `disabled` today"
              ),
            reason:
              nullable_string.(
                "For `unverifiable`: `git`, `path`, `private_repo`, `no_checksum` or " <>
                  "`unknown_source` today"
              ),
            locked:
              nullable_string.(
                "For `mismatch`: the package checksum this build's `mix.lock` holds; " <>
                  "otherwise `null`"
              ),
            registry:
              nullable_string.(
                "For `mismatch`: the checksum Hex publishes for that version now; " <>
                  "otherwise `null`"
              )
          }
        },
        notices: %OpenApiSpex.Schema{
          type: :object,
          required: [:complete, :items],
          properties: %{
            complete: %OpenApiSpex.Schema{
              type: :boolean,
              description:
                "`false` when a source did not answer: `items` is what was found, not a " <>
                  "clean bill"
            },
            items: %OpenApiSpex.Schema{
              type: :array,
              description: "Security notices covering the installed version",
              items: notice
            }
          }
        },
        abandonment: %OpenApiSpex.Schema{
          type: :object,
          required: [:known, :reasons],
          properties: %{
            known: %OpenApiSpex.Schema{
              type: :boolean,
              description: "`false` when a source it needs was unavailable"
            },
            reasons: %OpenApiSpex.Schema{
              type: :array,
              description: "Every key present on each, `null` where it does not apply",
              items: reason
            }
          }
        }
      }
    }

    %OpenApiSpex.Schema{
      type: :object,
      required: [:version, :state, :checked_at, :notices, :counts, :plugins],
      properties: %{
        version: %OpenApiSpex.Schema{
          type: :integer,
          description: "`1`. Changes only for a change that breaks this shape."
        },
        state:
          string.(
            "`fresh`, `partial`, `disabled`, `nothing_to_check` or `not_checked` today. " <>
              "An empty `plugins` is never a clean bill: read this first"
          ),
        checked_at:
          nullable_time.(
            "When the oldest remote data was fetched, on the answering node; `null` " <>
              "when nothing was"
          ),
        notices:
          nullable_string.(
            "The security notices feed: `ok`, `unknown` or `disabled` today; `null` " <>
              "when `not_checked`"
          ),
        counts: %OpenApiSpex.Schema{
          type: :object,
          description:
            "How many plugins have each `overall`: `fail`, `warn`, `unknown`, " <>
              "`unverifiable`, `not_applicable`, `ok` today, every one present",
          required: [:fail, :warn, :unknown, :unverifiable, :not_applicable, :ok],
          properties:
            Map.new(
              [:fail, :warn, :unknown, :unverifiable, :not_applicable, :ok],
              &{&1, %OpenApiSpex.Schema{type: :integer}}
            ),
          additionalProperties: %OpenApiSpex.Schema{type: :integer}
        },
        plugins: %OpenApiSpex.Schema{
          type: :array,
          description:
            "One per installed plugin, sorted by `name` then `id` (not part of the contract)",
          items: plugin
        }
      }
    }
  end

  # 401/403/429 answer every media route the same way.
  defp auth_error_responses(responses) do
    Map.merge(
      %{
        401 => error_response("No credential (`unauthorized`)"),
        403 =>
          error_response("A read-only key, or an account that can't create media (`forbidden`)"),
        429 => error_response("`media_upload` or `api` bucket spent — see `Retry-After`")
      },
      responses
    )
  end

  defp error_response(description) do
    %OpenApiSpex.Response{
      description: description,
      content: %{"application/json" => %OpenApiSpex.MediaType{schema: error_schema()}}
    }
  end

  # `KilnCMSWeb.ApiError`'s envelope.
  defp error_schema do
    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        errors: %OpenApiSpex.Schema{
          type: :array,
          items: %OpenApiSpex.Schema{
            type: :object,
            properties: %{
              status: %OpenApiSpex.Schema{type: :string, description: "Numeric HTTP status"},
              code: %OpenApiSpex.Schema{type: :string, description: "Stable token to branch on"},
              detail: %OpenApiSpex.Schema{type: :string}
            }
          }
        }
      }
    }
  end

  defp media_item_schema do
    nullable = fn type -> %OpenApiSpex.Schema{type: type, nullable: true} end

    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        data: %OpenApiSpex.Schema{
          type: :object,
          properties: %{
            type: %OpenApiSpex.Schema{type: :string, enum: ["media_item"]},
            id: %OpenApiSpex.Schema{type: :string, format: :uuid},
            attributes: %OpenApiSpex.Schema{
              type: :object,
              properties: %{
                filename: %OpenApiSpex.Schema{type: :string},
                content_type: nullable.(:string),
                kind: %OpenApiSpex.Schema{
                  type: :string,
                  enum: ["image", "video", "audio", "captions", "document"]
                },
                byte_size: nullable.(:integer),
                width: nullable.(:integer),
                height: nullable.(:integer),
                duration_seconds: nullable.(:number),
                url: nullable.(:string),
                variants: %OpenApiSpex.Schema{type: :object},
                alt: nullable.(:string),
                caption: nullable.(:string),
                decorative: %OpenApiSpex.Schema{type: :boolean},
                focal_x: %OpenApiSpex.Schema{type: :number},
                focal_y: %OpenApiSpex.Schema{type: :number},
                audience: %OpenApiSpex.Schema{type: :string},
                download_count: %OpenApiSpex.Schema{type: :integer},
                uploaded_by_id: %OpenApiSpex.Schema{type: :string, format: :uuid, nullable: true}
              }
            },
            relationships: %OpenApiSpex.Schema{type: :object},
            links: %OpenApiSpex.Schema{type: :object},
            meta: %OpenApiSpex.Schema{
              type: :object,
              properties: %{
                processing: %OpenApiSpex.Schema{
                  type: :boolean,
                  description:
                    "`true` while an A/V file's metadata strip is pending — `url` " <>
                      "serves nothing until it finishes"
                }
              }
            }
          }
        }
      }
    }
  end

  defp direct_upload_schema do
    %OpenApiSpex.Schema{
      type: :object,
      properties: %{
        data: %OpenApiSpex.Schema{
          type: :object,
          properties: %{
            token: %OpenApiSpex.Schema{type: :string},
            upload_url: %OpenApiSpex.Schema{type: :string, format: :uri},
            method: %OpenApiSpex.Schema{type: :string, enum: ["PUT"]},
            headers: %OpenApiSpex.Schema{
              type: :object,
              additionalProperties: %OpenApiSpex.Schema{type: :string},
              description: "Signed headers — send exactly these with the PUT"
            },
            expires_at: %OpenApiSpex.Schema{type: :string, format: :"date-time"},
            max_bytes: %OpenApiSpex.Schema{type: :integer}
          }
        }
      }
    }
  end

  defp path_param(name, description) do
    %OpenApiSpex.Parameter{
      name: name,
      in: :path,
      required: true,
      description: description,
      schema: %OpenApiSpex.Schema{type: :string}
    }
  end

  defp query_param(name, description, opts \\ []) do
    %OpenApiSpex.Parameter{
      name: name,
      in: :query,
      required: false,
      description: description,
      schema: %OpenApiSpex.Schema{type: :string, enum: opts[:enum]}
    }
  end

  # Prefer the host the spec is being served from (so Swagger UI's "Try it out"
  # targets the right origin); fall back to the configured endpoint URL.
  defp servers(spec, %Plug.Conn{} = conn) do
    url = "#{conn.scheme}://#{conn.host}#{port_suffix(conn)}"
    [%OpenApiSpex.Server{url: url} | List.wrap(spec.servers)] |> Enum.uniq_by(& &1.url)
  end

  defp servers(spec, _conn) do
    case spec.servers do
      [_ | _] = servers ->
        servers

      _ ->
        [%OpenApiSpex.Server{url: KilnCMSWeb.Endpoint.url()}]
    end
  end

  defp port_suffix(%Plug.Conn{scheme: :http, port: 80}), do: ""
  defp port_suffix(%Plug.Conn{scheme: :https, port: 443}), do: ""
  defp port_suffix(%Plug.Conn{port: port}), do: ":#{port}"
end

<p align="center">
    <a href="https://wippy.ai" target="_blank">
        <picture>
            <source media="(prefers-color-scheme: dark)" srcset="https://github.com/wippyai/.github/blob/main/logo/wippy-text-dark.svg?raw=true">
            <img width="30%" align="center" src="https://github.com/wippyai/.github/blob/main/logo/wippy-text-light.svg?raw=true" alt="Wippy logo">
        </picture>
    </a>
</p>
<h1 align="center">Views Module</h1>
<div align="center">

[![Latest Release](https://img.shields.io/github/v/release/wippyai/module-views?style=flat-square)][releases-page]
[![License](https://img.shields.io/github/license/wippyai/module-views?style=flat-square)](LICENSE)
[![Documentation](https://img.shields.io/badge/Wippy-Documentation-brightgreen.svg?style=flat-square)][wippy-documentation]

</div>

> [!NOTE]
> This repository is read-only.
> The code is generated from the [wippyai/framework][wippy-framework] repository.

[wippy-documentation]: https://docs.wippy.ai
[releases-page]: https://github.com/wippyai/module-views/releases
[wippy-framework]: https://github.com/wippyai/framework

---

## Catalog permissions

`GET /components/list` and `GET /pages/list` include an announced entry only
when the caller has `registry.get` on its registry ID and passes any view access
checks. Grant registry reads on the view declarations that each role should see.

A page can declare `access: namespace:some.endpoint` at the top level of its
registry entry. The caller then needs the `access` action on that resource,
in addition to the `view` permission required by `meta.secure: true`.

## Migrating to 0.4.32: bundled `wippy-meta.json` (Web Host ≥ 1.0.31)

Starting in `wippy/views@0.4.32`, the three view-metadata endpoints
(`/pages/content/{id}`, `/components/list`, `/components/by-tag/{tag}`)
read the consumer build's `wippy-meta.json` as the source for fields the
FE author owns. The YAML registry entry remains the **authoritative
abstraction**: it is read first, field by field, and bundled meta fills
only the gaps. The pre-0.4.32 YAML-only synthesis path stays in place as
a fallback — entries that ship no `wippy-meta.json` continue to work
unchanged.

### Resolution rule

**YAML always wins on a field-by-field basis.** Bundled meta is the
fallback for fields YAML omits. For every field below, the lookup order
is `YAML → bundled wippy-meta.json → legacy default`.

This means you can:
- **Slim a YAML entry** by removing fields the consumer's `package.json`
  already declares — the bundled meta will fill them in transparently.
- **Override any field from YAML** by setting it explicitly in the
  registry entry — operators always retain the last word.
- **Compose a themed variant** by re-pointing a registry entry at an
  existing artifact's URL and adding `meta.config_overrides` for the
  per-variant customization payload — the overlay deep-merges over the
  bundled `wippy.configOverrides`.

### Bundled `wippy-meta.json` — how to produce it

Use [`@wippy-fe/vite-plugin`][wippy-fe-vite-plugin] ≥ 0.0.31 in the
consumer's `vite.config.ts`:

```ts
import { wippyPagePlugin } from '@wippy-fe/vite-plugin'      // for view.page
// OR
import { wippyComponentPlugin } from '@wippy-fe/vite-plugin' // for view.component

export default defineConfig({
  plugins: [/* ... */, wippyPagePlugin()],
})
```

Both plugins emit `dist/wippy-meta.json` — the consumer's `package.json`
with every `file://<relative-path>` reference resolved at build time.
Non-Vite consumers (rollup, esbuild, hand-built) can produce the same
file by any equivalent build step — see
[`web_components.spec.md`][spec] § "Package metadata: source of truth"
for the contract.

[wippy-fe-vite-plugin]: https://www.npmjs.com/package/@wippy-fe/vite-plugin
[spec]: https://github.com/wippyai/gen-2-chat/blob/main/web_components.spec.md

### Field-by-field mapping

#### `view.page` → `GET /pages/content/{id}` (wippy-component-1.0 spec response)

| Response field | YAML source (priority 1) | Bundled meta source (priority 2) | Legacy default (priority 3) |
|---|---|---|---|
| `name` | `meta.name` | `<pkg>.name` (e.g. `@org/my-page`) | entry id |
| `version` | — | `<pkg>.version` | `"1.0.0"` |
| `specification` | — | `<pkg>.specification` | `"wippy-component-1.0"` |
| `title` | `meta.title` | `<pkg>.wippy.title` → `<pkg>.title` | `""` |
| `baseUrl` | (always computed from `meta.url` + `meta.base_path` + `PUBLIC_API_URL` — operator/routing decision) | | |
| `wippy.type` | (always `"page"`) | | |
| `wippy.path` | `meta.entry_point` | `<pkg>.wippy.path` | `"index.html"` |
| `wippy.proxy` | `meta.proxy` (camelCase, deep-merged ON TOP of bundled; YAML wins per nested key) | `<pkg>.wippy.proxy` (whole block) | `synthesize_from_registry` sends `meta.proxy` or a minimal `{enabled=true}` — the **FE** (`proxy.js`) defaults every injection ON |
| `wippy.configOverrides` | `meta.config_overrides` deep-merged ON TOP of bundled (YAML wins per nested key) | `<pkg>.wippy.configOverrides` | `nil` |

#### `view.component` → `GET /components/list` and `GET /components/by-tag/{tag}`

The response is a nested **camelCase** wippy-component-1.0 ESM descriptor (a valid
`PackageJsonESM`) — the FE consumes it directly, no re-assembly. Response keys:

| Response field | YAML source (priority 1) | Bundled meta source (priority 2) | Legacy default (priority 3) |
|---|---|---|---|
| `id` | (always the registry entry id) | | |
| `name` | `meta.name` | `<pkg>.name` | `""` |
| `version`, `specification` | — | `<pkg>.version` / `<pkg>.specification` | `"1.0.0"` / `"wippy-component-1.0"` |
| `title` | `meta.title` | `<pkg>.wippy.title` → `<pkg>.title` | `""` |
| `description` | `meta.description` | `<pkg>.wippy.description` → `<pkg>.description` | `nil` |
| `baseUrl` | (always computed from `meta.url` + `meta.base_path` — operator/routing decision) | | |
| `browser` | `meta.entry_point` | `<pkg>.browser` (the wippy-component-1.0 spec entry for ESM module / component packages) | `"index.js"` |
| `wippy.tagName` | `meta.tag_name` | `<pkg>.wippy.tagName` | `nil` |
| `wippy.props` | `meta.props` | `<pkg>.wippy.props` | `nil` |
| `wippy.events` | `meta.events` | `<pkg>.wippy.events` | `nil` |
| `wippy.css` | `meta.css` (wins per field: `parts` and `properties`) | `<pkg>.wippy.css` | `nil` |
| `wippy.autoRegister` | (always from `meta.auto_register` — deployment policy; bundle `wippy.autoRegister` ignored) | | |

#### The `css` block (CSS parts and custom properties)

A component can declare its CSS API next to `props` and `events`. The block is
documentation for tools and agents. It changes no runtime behavior.

```json
"css": {
  "parts": { "value": "", "delta": "The signed change." },
  "properties": { "--dash-kpi-value-size": "Font size of the value." }
}
```

- `parts` maps a part name to a short purpose. The purpose is an empty string when the name says it all.
- `properties` maps a custom property name (it starts with `--`) to what it changes.
- Both fields are optional.
- Limits: at most 32 parts, 32 properties, and 40 characters in a part name. A part name is one token with no whitespace. A property name has no whitespace.
- `meta.css` in the registry entry wins over the bundle's `wippy.css` field by field. If the registry sets `parts`, it replaces the bundle's `parts` as a whole. If it omits `properties`, the bundle's `properties` stay.
- A block that breaks a rule is dropped as a whole, and views logs a warning once per component, source and reason. The other source still applies, and the component still loads.

### What to keep in YAML vs what to drop

#### YAML MUST keep (registry routing + deployment policy)

These are decisions the operator makes at registration time. They are not
in the consumer build:
- `name:` (the registry entry id — short slug, e.g. `iframe-demo`)
- `kind: registry.entry`
- `meta.type` (`view.page` / `view.component`)
- `meta.url`, `meta.base_path` (where to serve the bundle from)
- `meta.announced`, `meta.secure` (visibility + auth)
- `meta.auto_register` (component-only; deployment policy)
- `meta.mountRoute` (page-only; gen-2-chat routing)
- `meta.icon`, `meta.order`, `meta.group*` (UI metadata)
- `meta.config_overrides` (variant overlay payload — see below)

#### YAML CAN drop (covered by bundled `wippy-meta.json`)

If your build emits `wippy-meta.json`, these YAML fields are redundant
and can be removed:
- `meta.title` → comes from `package.json` `wippy.title` or top-level `title`
- `meta.tag_name` → comes from `package.json` `wippy.tagName`
- `meta.entry_point` → comes from `package.json` `wippy.path` (for `view.page`) or top-level `browser` (for `view.component`). Per [wippy-component-1.0 spec][spec], these are the canonical fields per package kind — `browser` is for ESM module / component entries, `wippy.path` is for HTML page entries. They are NOT interchangeable.
- `meta.props`, `meta.events`, `meta.css` → come from `package.json` `wippy.props` / `wippy.events` / `wippy.css`
- proxy injections → come from `package.json` `wippy.proxy` (camelCase). For a per-entry override, set **`meta.proxy`** (camelCase payload) on the registry entry — it deep-merges ON TOP of the bundle's `wippy.proxy`, YAML winning per nested key (same overlay model as `meta.config_overrides`). `meta.proxy` is the **single** proxy field — the older snake-case `data.proxy` block has been removed. **The FE owns injection defaults:** `proxy.js` (`getProxyConfig`) defaults every injection ON when the field is absent, so an empty/minimal proxy means "all injections on". To DISABLE an injection, set it `false` in `meta.proxy` (or the bundle's `wippy.proxy`) — absence never disables. Server-rendered jet/template pages don't read a descriptor proxy; to override their injections, emit the config server-side in the page's YAML/template.

#### YAML overlay pattern (variants)

To declare a themed variant that reuses an artifact, point the registry
entry at the same `url` + `base_path` and add `meta.config_overrides` with
the per-variant customization. The YAML keys MUST be camelCase to merge
correctly with the bundled `wippy.configOverrides`:

```yaml
- name: iframe-demo-themed
  kind: registry.entry
  meta:
    type: view.page
    name: iframe-demo-themed
    title: Iframe Demo (Custom Palette)
    url: /app
    base_path: app/iframe-demo
    mountRoute: /demo-themed/:part(.*)*
    # Variant overlay — deep-merged ON TOP of bundled wippy.configOverrides.
    # YAML wins per nested key (override-only the colors you care about).
    config_overrides:
      customization:
        cssVariables:
          "--p-primary": "#7c9ed9"
          "--p-secondary": "#b4a7d6"
        customCSS: |
          @import url('https://fonts.googleapis.com/css2?family=Quicksand:wght@400;500;600;700&display=swap');
          :root, body, * { font-family: 'Quicksand', sans-serif !important; }
```

### Deprecation warnings

When the views module finds an entry without a bundled `wippy-meta.json`,
it logs this at most once per hour per entry (deduplicated across
`wippy.views` workers through a shared memory store):

> `[wippy.views] {kind} '{entry-id}' has no wippy-meta.json at {file or url} — falling back to YAML synthesis. Adopt @wippy-fe/vite-plugin so the consumer's package.json wippy block is the canonical source.`

The synthesis fallback is preserved indefinitely for legacy entries,
but the warning is your signal to migrate the consumer.

### Where `wippy-meta.json` is read from

For an entry whose `meta.url` (plus `meta.base_path`) is a path on this server,
the function `wippy.views:read_static_meta` reads the file directly from the
filesystem of the `http.static` mount that serves the path. It picks the mount
the way the HTTP server routes the request:

- only mounts on the HTTP server that serves the views API (the server of the
  `api_router` requirement's router) count;
- the path is cleaned first (`//`, `.` and `..`), and the mount with the
  longest matching `path` wins;
- a plain mount serves the path below the mount from its `fs`, so for
  `meta.url: /app/keeper` and `path: /app/keeper` the file is `wippy-meta.json`
  at the root of the filesystem. A `spa: true` mount serves the whole request
  path from its `fs` (`app/keeper/wippy-meta.json` in that example).

When the file is present, its settings are used. When it is missing under a
mount for that path, the entry has not adopted `wippy-meta.json` yet. It is
served from YAML and the deprecation warning above is logged. This is not an
error.

Views fetches the file over HTTP instead when it cannot be sure the HTTP
server would serve the same file without further checks:

- the entry is remote (`meta.url` is an absolute `http(s)://` URL), so it is
  fetched from that URL;
- the path is URL-encoded, no mount serves it, or two mounts could serve it;
- the mount uses middleware other than `cors`, `compress`, `real_ip`, `metrics`
  and `ratelimit` (for example `token_auth` or `resource_firewall`), so the
  HTTP server must apply it;
- an `http.static` path on the server uses a placeholder such as
  `${env:...}`, or the mount filesystem cannot be opened;
- a GET or method-independent endpoint on the same server could handle the
  metadata URL, including wildcard or subtree routes. Views conservatively
  lets HTTP choose the handler and apply its middleware;
- endpoint/router configuration cannot be resolved safely;
- only the catch-all `/` mount matches and it has no such file, because a
  route on this server may serve the path instead.

A local path is then fetched from `{PUBLIC_API_URL}{path}/wippy-meta.json`.
An HTTP 404 means the entry has no `wippy-meta.json`.

Only `wippy.views:read_static_meta` may open filesystems (policy
`wippy.views:public_metadata_fs_runtime`). The views API handlers call it
(policy `wippy.views:public_metadata_reader_runtime`) and never hold `fs.get`
themselves.

Known limits:

- Endpoint overlap is intentionally conservative: views may use HTTP even
  when the static mount would win. It does not duplicate ServeMux precedence.
- The runtime reports every filesystem error as "not found", so a permission or
  I/O error on the file looks like a missing file.

### When `wippy-meta.json` cannot be read

A read fails when the file in the mount is not a JSON object, is a directory,
is larger than 1 MiB or cannot be read, or when the HTTP fetch gets no answer
or a status outside 200 to 299 other than 404. `PUBLIC_API_URL` is the address
browsers use, so the HTTP fetch fails when the server cannot reach that
address: an empty or relative value, a port mapping, a reverse proxy, a WAF or
bot check, an SSO edge, or a public domain the server cannot resolve. The entry
is then served from its YAML entry. It still renders, but without the settings
in its `package.json` `wippy` block. A page loses `configOverrides` (theme
variables and custom CSS), proxy injections, `renderEngine` and its entry file
(`index.html` when the registry entry sets no `entry_point`). A component
loses its props, events, tag name, title, description and entry file. The
usual symptom is a page in the host's theme instead of its own.

The views module reports each failure:

- as an error in the runtime log, under the `wippy.views` logger, at most once
  per hour per entry and cause. The message names the entry, the file or URL it
  tried, the cause (for example `HTTP 403`), why HTTP was used, and the fix;
- in the page response as `wippy.metaError`, a short message that names the
  page and what it loses and points to the server log. It contains no files,
  URLs or network errors, because the page response can reach anonymous
  visitors. Newer Web Host releases print it in the browser console; Web Host
  1.0.66 and older ignore it.

To fix a failed HTTP fetch, serve the files from an `http.static` mount on this
server, or make `{PUBLIC_API_URL}/<page path>/wippy-meta.json` return HTTP 200
to a request from the server itself: set `PUBLIC_API_URL` to an absolute
http(s) URL that both browsers and the server can reach, or let the server's
requests for `wippy-meta.json` through the proxy or edge in front of it.

### Layer boundaries: who owns what

This is the principle the rest of the migration follows:

- **`package.json` is the FE-author's view. Source-relative, BE/router/FS agnostic.**
  - `wippy.path: "dist/app.html"` (for pages) and `browser: "dist/index.js"` (for components) are CORRECT — they describe where the file lives in the build output, relative to the package root. The consumer doesn't know (and shouldn't need to know) where the operator will serve it.
- **YAML is the operator's view. Deployment-aware.**
  - The operator knows the served layout (e.g. vite's `--outDir static/wc/foo/` flattens away the `dist/` prefix), and YAML's `meta.entry_point` is where the operator declares that adjustment. YAML overrides bundled meta on this field — the typical pattern is `meta.entry_point: app.html` when the package.json says `wippy.path: "dist/app.html"`.

This separation is what lets a single consumer build ship to multiple operator deployments with different served-layout shapes without rebuilding.

### Migration checklist (per registered entry)

1. Update the consumer's `vite.config.ts` to add `wippyPagePlugin()` (page) or `wippyComponentPlugin()` (component).
2. **Leave `package.json` entry paths source-relative** — `wippy.path: "dist/app.html"` for pages, top-level `browser: "dist/index.js"` for components. The FE author shouldn't encode the operator's deployment layout in their package manifest.
3. Build the consumer — confirm `dist/wippy-meta.json` is emitted.
4. Deploy the new build (the published wippy module or the served static dir).
5. **Set `meta.entry_point` in YAML to match the SERVED layout.** If your build pipeline strips the `dist/` prefix (typical with vite's `--outDir <served-path>`), declare it in YAML: `meta.entry_point: app.html` (for pages) or `meta.entry_point: index.js` (for components). YAML wins, bundled meta is the fallback for fields YAML omits — so this works regardless of what `package.json` declared.
6. Restart wippy and observe that the deprecation warning for this entry stops firing.
7. Slim the YAML registry entry — you can drop fields covered by bundled meta (`title`, `props`, `events`). Keep routing + policy fields, and keep `meta.entry_point` for the deployment-aware path adjustment. **`tag_name` for components**: optional — if omitted, views falls back to a scan of bundled meta files matching `wippy.tagName`. Keep it in YAML if you want the O(1) registry index lookup; drop it if the consumer's `wippy.tagName` is the only source of truth you want.
8. Restart wippy. Probe the API endpoint and confirm the response shape is unchanged from before slimming.

### What's NOT in scope for 0.4.32

- **No structural changes to YAML schema.** Existing YAML entries keep working without any edit.
- **No removal of the synthesize fallback.** Legacy entries (no `wippy-meta.json`) render exactly as before.
- **No automatic case conversion.** YAML `meta.config_overrides.*` and bundled `wippy.configOverrides.*` are merged key-for-key; both sides MUST use camelCase for the customization payload (already the convention in both layers).

[releases-page]: https://github.com/wippyai/module-views/releases
[wippy-documentation]: https://docs.wippy.ai
[wippy-framework]: https://github.com/wippyai/framework

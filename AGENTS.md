# Hilo Negro website

## Production and pull requests

- GitHub Pages publishes `main` at `www.hilonegro.com.mx`, as configured in `CNAME`. Merging into `main` deploys the production site. Pages builds the site with Jekyll. `_config.yml` `exclude` keeps internal files off the live site, including `AGENTS.md`, `CLAUDE.md`, `README.md`, and `scripts/`. Do not add `.nojekyll`; that would skip Jekyll and publish those files again. Public pages, assets, PDFs, `CNAME`, and routes stay at the site root. `404.html` is the custom not-found page and must use root-relative paths that start with `/`.
- Every PR is **Red** and requires human review. Agents may merge a PR after JP approves that PR and the verification below and any required CI checks pass. Never push directly to `main` or deploy outside GitHub Pages.
- After merging, verify the published pages at `www.hilonegro.com.mx` and report the result.
- Work on a `codex/<task>` branch and open a draft PR after saving the verification evidence below. State in the PR that it is Red because merging deploys production.
- Keep secrets out of Git, PR text, logs and chat. Never commit credentials, tokens, private keys, or files containing them.

## Site structure and editing

- This is a static Spanish-language site with no package manager. GitHub Pages runs the Jekyll build. The homepage is `index.html`, the full menu is at `menu/index.html`, and unknown URLs use `404.html`.
- The site uses Tailwind 2.2.19 from a CDN, Font Awesome 6, and Montserrat. Use utility classes available in the shipped Tailwind stylesheet. There is no Tailwind config or JIT. Shared styles live in `css/hilo.css`, with additional inline styles on the pages. The mobile navigation and image viewer use `js/nav.js` and `js/visor.js`.
- Preserve the fixed navigation and section anchors when editing the homepage, including `#inicio`, `#promociones`, `#paquetes`, `#menu`, `#sucursales`, `#reservaciones`, and `#reseñas`. The hero background is set in CSS on `.hero-image`. Site images live in `images/`. Follow the existing paths and filename conventions.
- Reuse the markup of an adjacent card or section when editing repeated content. The homepage links to previews in the full menu. The menu page includes images and links to the PDFs in `menu/`.
- When an approved branch change affects multiple sections, check its location card, reservation card, the branch count, and any attributed reviews. Keep the location card’s address, hours, amenities, and map link accurate. Keep the display phone number and its `tel:+52…` link in sync. The link uses digits without spaces after the country code.

## Content rules

- Never leave `[PENDIENTE]` in published site content.
- Get JP’s explicit approval before editing `/privacidad`, `/terminos`, `/eliminar-cuenta`, or any legal text. Responsible party is **HN PIZZERIA VALLE**, RFC `HPV260908IQ0`, Calle Francisco I. Madero 107, C, Tlalpan, C.P. 14000, CDMX.
- Paquetes Navideños 2026 are valid November 23 through December 23, 2026, inclusive. The packages and their navigation links must automatically hide at 00:00 on December 24, 2026 in `America/Mexico_City`.
- Tlalpan abre el domingo de 12:00 PM a 11:00 PM. All other operating branches close Sundays at 9:00 PM. Get JP’s approval before changing any hours.
- Match menu copy and prices to the corresponding menu PDF. Reproduce the PDF’s spelling exactly, including typographical errors.
- Cuernavaca is not operating. If it is listed on a non-legal page, label it as not operating. If you remove the listing from a non-legal page, retain a note on that page stating that Cuernavaca is not operating.

## Proof required before opening a PR

Never invent results; state what was checked and what was not.

1. Serve the repo root locally with `python3 -m http.server 8000 --bind 127.0.0.1` and open `http://127.0.0.1:8000/`.
2. Capture desktop and mobile screenshots of the affected pages. For documentation-only changes, verify that the locally served site renders as it did on the base commit.
3. Check navigation links, downloadable menus, branch hours, and prices against their sources. For holiday packages, check the simulated date boundary on both pages.
4. Run `git grep -n -I -F '[PENDIENTE]' -- . ':(exclude)*.md'` against tracked site files and record the result. Exit status 1 means no matches. Markdown documentation is excluded because it names the marker.
5. Run `scripts/verify.sh` once available and record the result.
6. Save the screenshots and command results. List the changed files and summarize the local serve check, screenshot evidence, link, hour and price checks, and grep output in the draft PR.

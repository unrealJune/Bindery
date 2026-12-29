# Bindery plugin: Readwise shared links

Binds an article someone shared from [Readwise Reader](https://readwise.io/read) into an EPUB.
Paste a link like `https://readwise.io/reader/shared/01abc…` into Bindery. Shared pages are
public, so there is no account or key to set up.

This has nothing to do with Bindery's own Readwise sync, which sends *your* highlights *to*
Readwise. This plugin implements `docs/PLUGIN-PROTOCOL.md` and knows nothing else about Bindery.

## What you get

- The article as one chapter, with its images, working footnotes, and a byline that links to
  the original.
- Title, author, summary, language, site, publication date, and cover, as Reader has them.
- **Tags:** always `Readwise`, then whatever tags the document had in Reader. Many have none.

The page also holds things that are the sharer's rather than the article's: their name, their
highlights and notes, how far they read. None of that goes into the book.

## Updates

A shared page is one request, so nothing is cached and `/work` is only scratch. An update
answers `unchanged` unless the sharer saved the article again or added a tag. The page's own
`updated` field is ignored, because it moves whenever the sharer scrolls. Removing or renaming
a tag in Reader is not noticed.

## Running it

```bash
docker build -t bindery-plugin-readwise:dev plugins/readwise
docker run --rm -p 8080:8080 -e BINDERY_PLUGIN_TOKEN=dev bindery-plugin-readwise:dev
curl -H 'Authorization: Bearer dev' localhost:8080/bindery/v1/manifest
```

Unit tests are stdlib-only and need no network:

```bash
cd plugins/readwise && python -m unittest discover -s tests -t .
```

## Configuration

| Key | Type | Meaning |
|---|---|---|
| `embed_images` | bool | Include the article's images and cover. Default true. |

| Environment | Default | Meaning |
|---|---|---|
| `BINDERY_PLUGIN_TOKEN` | unset | Shared bearer token. Unset means no auth — dev only, and it warns. |
| `BINDERY_PLUGIN_PORT` | `8080` | Listen port. |
| `BINDERY_PLUGIN_WORKDIR` | `/work` | Per-job scratch. |

## Limits and failure codes

- Something shared without article text (a PDF or a video, say) is `unsupported_url`.
- A link that was withdrawn is `not_found`.
- A page without the expected data is `parse`: Readwise changed its shared pages, and
  `app/shared.py` needs to learn the new shape. The format is not a documented API.
- An image that cannot be fetched is left out with a warning; it never fails the book.
- Embedded players and other interactive content are dropped.

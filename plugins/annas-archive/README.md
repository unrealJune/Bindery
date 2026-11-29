# Anna's Archive

Find an EPUB or PDF by title, author, or ISBN in Bindery's **Search**, then choose
**File this**. If you already have an Anna's Archive `/md5/<32 hex digits>` record link,
paste it into **Intake** instead. Each result identifies one file, not every edition of
the book. Use this plugin only for material you have the right to download.

## Enable it

The plugin is opt-in: once enabled, this installation's unified searches send their
query to the configured archive mirror. Searching does not queue a job or spend a fast
download.

- **Compose:** from the repository root, run
  `docker compose -f deploy/docker-compose.yml -f deploy/docker-compose.annas-archive.yml up --build`.
- **Helm:** in your copy of the chart values, enable the `annas-archive` entry in
  `plugins` and set its image repository/tag to the one you publish. Its sidecar port
  is `8084`; `/work` is scratch and needs no persistent claim.
- **Credentials:** in **Settings → Anna's Archive → Your settings**, enter your own
  Anna's Archive account secret key. Downloads require fast-download membership and
  use that account's quota. Search can run without a key on mirrors that allow anonymous
  search; with a key it signs in for that search only. Changing the installation's
  mirror is an admin setting. A pasted URL cannot change where the key is sent.

The plugin requests a signed link from `/dyn/api/fast_download.json` and streams the
original file, up to 512 MiB. It does not convert formats, follow third-party library
links, or automate slow-download queues. A blocked mirror or exhausted quota is
reported as an error. The file's MD5 must match the record; Bindery also receives its
SHA-256 to verify artifact delivery. Since the record identifies immutable bytes,
refreshing an already-filed copy does not spend quota again.

## Test

From `plugins/annas-archive`, in a Python 3.12+ virtual environment:

```sh
python -m pip install -r requirements.txt
python -m unittest discover -s tests -v
```

The tests run a local archive and plugin over HTTP, including the repository's black-box
conformance suite. No live archive, real account, or book download is needed.

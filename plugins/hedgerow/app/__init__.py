"""Hedgerow: a Bindery plugin that adds Discord advance-copy chapters to a web serial.

It is a supplement (protocol §3.9): Bindery downloads the serial through whichever plugin
reads its site and hands the EPUB here, and Hedgerow merges in the advance copies its Discord
bot collected, returning one correctly ordered book. Like every Bindery plugin this is an
HTTP server in a container that shares nothing with the host but `docs/PLUGIN-PROTOCOL.md`.
"""

# Troubleshooting and uninstall

Common problems with a fix for each, and how to remove Ormma.

## Troubleshooting

| Problem | Fix |
|---|---|
| **Models missing.** Search quality is poor, or Settings, Privacy & Index says "Not verified". | Run `scripts/fetch-models.sh` (or `scripts/export-models.sh`), then rebuild with `scripts/build-app.sh --host-only`. `build-app.sh` stops if `Models/` is missing. See [Getting the models](models.md). |
| **Integrity failure.** A file in `Models/` does not match `Models/manifest.json`. | Run `scripts/fetch-models.sh` again to replace the files. It never changes `Models/` if its checks fail. If you exported the models yourself, the export rewrites the manifest, so run the export again. |
| **A local server is not detected.** | Detect only checks `127.0.0.1` on ports 11434, 1234, 8080, 1337 and 8000. If your server uses another port, or runs on another machine, enter its URL by hand. For another machine, switch on **Allow a model server on my local network**. Test the server with `curl http://127.0.0.1:8080/v1/models` (change the port to match). Make sure the server listens on `127.0.0.1` or on your network address. |
| **An MCP client sees no sources.** | The folder is not shared. Run `ormma list`. Folders marked "not shared" are invisible to MCP clients. Share one with `ormma share <folder> on`. Also check that the client's config points at the `ormma-mcp` you built (`ormma mcp-config <client>` prints the right path) and that you restarted the client. |
| **`ormma add` says the index is in use.** | The Ormma app, or another `ormma` command, owns the index. Quit the app, or wait, and run it again. Nothing was changed. |
| **A line starting `E5RT encountered an STL exception` on stderr.** | It comes from Core ML, not from Ormma. `ormma` and `ormma-mcp` send it to stderr, so `--json` output and the MCP stream stay clean. Answers were unaffected in our tests. |
| **Intel Macs are slower.** | On Intel, Core ML runs on the CPU. The first load of the models can take a very long time while Core ML compiles them (more than 15 minutes on one Intel Mac). Later loads were much faster. An answer then takes several seconds. Indexing a large folder takes a long time. |

## Uninstall

Ormma has no installer and no background service. To remove it:

1. **Quit the app**, then delete `Ormma.app`.
2. **Delete the data folder:** `rm -r ~/Library/"Application Support"/Ormma`. It holds the index, the hidden key (`.index.sqlite.key`), the lock, the audit log and the sample library.
3. **Delete saved settings:** `defaults delete app.ormma.mac`.
4. **Delete the Keychain item, only if you saved an API key for a local model server:** `security delete-generic-password -s app.ormma.mac.local-model-server`. It reports an error if there is no such item.
5. **Remove Ormma from your MCP clients.** For Claude Code run `claude mcp remove ormma`. For Cursor and Claude Desktop, delete the `ormma` entry under `mcpServers` in their config files.
6. **If you built from source,** delete the build folders: `rm -r .build dist` in the repository.

Your own files are never changed by Ormma, so there is nothing to restore.

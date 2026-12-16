# Local models

Ormma answers with its built-in on-device engine and needs no model. You can optionally connect a model server that
runs on your own Mac (or, if you opt in, on your local network) to write plain-language answers. Ormma still checks
every claim against a verbatim quote from your files before showing it.

The model is **off by default**. Ormma does not download models: you run one yourself.

## What is sent

The model receives your question and the passages Ormma found for it, nothing else. Settings, file names outside those
passages, and the rest of your library never leave the index.

## Servers

| Server | Kind | Usual address |
|---|---|---|
| Ollama | Ollama | `http://127.0.0.1:11434` |
| LM Studio | OpenAI-compatible | `http://127.0.0.1:1234/v1` |
| llama.cpp `llama-server` | OpenAI-compatible | `http://127.0.0.1:8080/v1` |
| Jan | OpenAI-compatible | `http://127.0.0.1:1337/v1` |
| vLLM, MLX-LM | OpenAI-compatible | `http://127.0.0.1:8000/v1` |

In **Settings, Local model (optional)**, press **Detect** to probe those ports on `127.0.0.1` (300 ms each), or enter the
kind, URL, model name and (rarely needed) API key by hand. The URL may be given with or without `/v1`. The key is stored
in your Keychain and sent only to that server. **Test** sends one short request and shows the time to first token, the
total time, and whether structured JSON worked.

For OpenAI-compatible servers Ormma asks for `json_schema` output. If the server rejects it, Ormma retries once with
`json_object`, then with no format, and remembers which worked.

## Where the server may be

- **Default:** this Mac only (`127.0.0.1`, `::1`, `localhost`).
- **Allow a model server on my local network** (off by default): also private addresses (10/8, 172.16/12, 192.168/16,
  100.64/10, fe80::/10, fc00::/7 and `.local` names). Your question and passages are then sent to that machine.
- **Never:** public addresses, and host names that resolve to a public address. Ormma resolves the name once per request
  and checks the address it will connect to. Redirects, proxies, cookies and caching are off.

For Ollama, Ormma also refuses Ollama cloud models (checked with `/api/show`) before sending anything.

## Model suggestions

Guidance, not a promise. Ormma has no accuracy numbers for any model yet; dev-set numbers will be added once they are
measured on the public dev set.

- **Qwen3-4B-Instruct-2507, Q4_K_M:** about 3 GB of RAM. The model Ormma is tested with.
- **Larger models such as 8B:** for Macs with 16 GB or more. Untested.

## Try it from the command line

```
ormma-eval ask --db <index.sqlite> --questions <q.jsonl> --out <out.jsonl> \
    --generator openai --endpoint http://127.0.0.1:8080 --model qwen3-4b-instruct-2507
```

`ormma-eval devset` takes the same three options. See [eval-ask.md](eval-ask.md).

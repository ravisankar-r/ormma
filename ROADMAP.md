# Ormma Roadmap

Plans, not promises. Ormma is a spare-time project.

- **Bring your own local model.** Connect any OpenAI-compatible local model server (Ollama, LM Studio, llama.cpp, and similar). Done: loopback by default, private local network by opt-in.
- **A new grounded answer step with sentence-level citations.** Every sentence of a generated answer points to the passage that supports it, and unsupported sentences are dropped.
- **Simpler answer rules.** Fewer special cases between retrieval and the final answer, so behaviour is easier to read, test and change.
- **Command-line folder indexing for MCP users.** Done: `ormma add <folder> --share` indexes a folder from the terminal, so people who use only `ormma-mcp` with a coding agent do not need the app window.

# Changelog

## 0.1.0

* Initial release of `Sec9`.
* Linux Bubblewrap + x86_64 seccomp BPF sandbox with `exec -c` and FD 4 clean-env credential transfer.
* Stateless Streamable HTTP MCP server (`Sec9.MCP`) over a `0700` Unix domain socket.
* Pluggable `Sec9.Agent` behaviour with `Sec9.Agents.Goose` and `Sec9.Agents.Goose.Provider`.
* Host-side `Sec9.Tool` behaviour, `Sec9.Tools.WriteResult`, dual call budgets, `JSV` schema validation, streaming secret redaction, and `Sec9.Artifacts` snapshots.

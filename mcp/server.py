"""MCP Server for VictoriaLogs — Phase 3 / Future roadmap.

Exposes VictoriaLogs as MCP resources + tools so Claude Desktop,
Cursor, or Windsurf can investigate logs directly.

Build with: https://github.com/jlowin/fastmcp
"""

# TODO (Phase 3):
#   - Define FastMCP server with name="aiops-victoriaLogs"
#   - Expose tools:  query_logs, get_error_summary, get_log_timeline
#   - Expose resources: latest-errors://{app}, timeline://{domain}/{range}
#   - Stdio transport for local IDE clients; HTTP for remote.
